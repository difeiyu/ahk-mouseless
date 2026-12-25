#include "NativeSelectionCore.h"

#include <algorithm>
#include <string>

namespace {
constexpr UINT kTimeoutMs = 700;
constexpr UINT kEmGetSel = 0x00B0;
constexpr UINT kEmSetSel = 0x00B1;
constexpr UINT kEmExGetSel = 0x0434; // EM_EXGETSEL
constexpr UINT kEmExSetSel = 0x0437; // EM_EXSETSEL
constexpr UINT kEmLineFromChar = 0x00C9;
constexpr UINT kEmLineIndex = 0x00BB;
constexpr UINT kEmLineLength = 0x00C1;

enum class Provider { None, Edit, RichEdit, Keyboard, ChromiumKeyboard };
struct Session {
    Provider provider{Provider::None};
    HWND hwnd{};
    HWND foreground{};
    DWORD pid{};
    LONG anchor{};
    LONG active{};
    int lastVirtualKey{VK_RIGHT};
    bool hasSelection{};
    bool keyboardMoved{};
    LONG preferredColumn{-1};
};
Session g;
std::wstring g_error;
struct CharRange { LONG minimum; LONG maximum; };

void put(wchar_t* out, int cap, const std::wstring& value) {
    if (out && cap > 0) wcsncpy_s(out, static_cast<size_t>(cap), value.c_str(), _TRUNCATE);
}
std::wstring className(HWND hwnd) {
    wchar_t buffer[256]{};
    const int count = GetClassNameW(hwnd, buffer, 255);
    return count > 0 ? std::wstring(buffer, static_cast<size_t>(count)) : L"";
}
HWND focusedWindow(HWND* foreground) {
    HWND fg = GetForegroundWindow();
    if (foreground) *foreground = fg;
    if (!fg) return nullptr;
    const DWORD tid = GetWindowThreadProcessId(fg, nullptr);
    GUITHREADINFO info{sizeof(info)};
    if (tid && GetGUIThreadInfo(tid, &info) && info.hwndFocus) return info.hwndFocus;
    return fg;
}
bool isRichEdit(const std::wstring& name) {
    return name.rfind(L"RICHEDIT", 0) == 0 || name.rfind(L"RichEdit", 0) == 0;
}
bool isChromiumRenderer(const std::wstring& name) {
    // Chromium/Edge renderer HWND used by focused input, textarea and
    // contenteditable elements. DOM selection is owned by the renderer;
    // Windows does not expose a matching native hwndCaret consistently.
    return name.rfind(L"Chrome_RenderWidgetHostHWND", 0) == 0;
}
bool isKeyboardProvider() {
    return g.provider == Provider::Keyboard || g.provider == Provider::ChromiumKeyboard;
}
bool send(HWND hwnd, UINT message, WPARAM wp, LPARAM lp, LRESULT* result = nullptr) {
    DWORD_PTR value = 0;
    if (!SendMessageTimeoutW(hwnd, message, wp, lp,
            SMTO_ABORTIFHUNG | SMTO_BLOCK, kTimeoutMs, &value)) return false;
    if (result) *result = static_cast<LRESULT>(value);
    return true;
}
bool readSelection(LONG& start, LONG& end) {
    if (!g.hwnd || !IsWindow(g.hwnd)) { g_error = L"目标 HWND 已失效"; return false; }
    if (g.provider != Provider::Edit && g.provider != Provider::RichEdit) {
        g_error = L"Keyboard Provider 不提供可读取的选区坐标";
        return false;
    }
    if (g.provider == Provider::RichEdit) {
        DWORD pid = 0;
        GetWindowThreadProcessId(g.hwnd, &pid);
        HANDLE process = OpenProcess(PROCESS_VM_OPERATION | PROCESS_VM_READ |
            PROCESS_VM_WRITE | PROCESS_QUERY_INFORMATION, FALSE, pid);
        if (!process) {
            g_error = L"无法打开 RichEdit 进程以读取 EM_EXGETSEL";
            return false;
        }
        auto* remote = static_cast<CharRange*>(VirtualAllocEx(process, nullptr,
            sizeof(CharRange), MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE));
        if (!remote) {
            CloseHandle(process);
            g_error = L"无法为 RichEdit 选区结构分配远程缓冲区";
            return false;
        }
        LRESULT ignored = 0;
        const bool sent = send(g.hwnd, kEmExGetSel, 0,
            reinterpret_cast<LPARAM>(remote), &ignored);
        CharRange range{};
        SIZE_T bytes = 0;
        const bool read = sent && ReadProcessMemory(process, remote, &range,
            sizeof(range), &bytes) && bytes == sizeof(range);
        VirtualFreeEx(process, remote, 0, MEM_RELEASE);
        CloseHandle(process);
        if (!read) {
            g_error = L"EM_EXGETSEL 超时或远程 CHARRANGE 读取失败";
            return false;
        }
        start = range.minimum;
        end = range.maximum;
        return true;
    }
    // Do not pass caller-process pointers through EM_GETSEL to another
    // process. The fact that EM_GETSEL is a system message does not make
    // arbitrary output pointers safe across process boundaries (or bitness).
    // The documented packed return value is sufficient for offsets <= 65535
    // and requires no pointer marshalling at all.
    LRESULT packed = 0;
    if (!send(g.hwnd, kEmGetSel, 0, 0, &packed)) {
        g_error = L"EM_GETSEL 超时或目标窗口无响应";
        return false;
    }
    const DWORD value = static_cast<DWORD>(packed);
    if (value == 0xFFFFFFFFu) {
        g_error = L"EM_GETSEL 返回 -1：选区偏移超过 65535；需要专用远程缓冲区读取";
        return false;
    }
    start = static_cast<LONG>(LOWORD(value));
    end = static_cast<LONG>(HIWORD(value));
    return true;
}
bool setSelection(LONG start, LONG end) {
    if (g.provider == Provider::Edit) {
        return send(g.hwnd, kEmSetSel, static_cast<WPARAM>(start),
            static_cast<LPARAM>(end));
    }
    if (g.provider == Provider::RichEdit) {
        DWORD pid = 0;
        GetWindowThreadProcessId(g.hwnd, &pid);
        HANDLE process = OpenProcess(PROCESS_VM_OPERATION | PROCESS_VM_READ |
            PROCESS_VM_WRITE | PROCESS_QUERY_INFORMATION, FALSE, pid);
        if (!process) { g_error = L"无法打开 RichEdit 进程以设置 EM_EXSETSEL"; return false; }
        auto* remote = static_cast<CharRange*>(VirtualAllocEx(process, nullptr,
            sizeof(CharRange), MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE));
        if (!remote) { CloseHandle(process); g_error = L"无法为 RichEdit 选区分配远程缓冲区"; return false; }
        const CharRange range{start, end};
        SIZE_T bytes = 0;
        const bool written = WriteProcessMemory(process, remote, &range,
            sizeof(range), &bytes) && bytes == sizeof(range);
        LRESULT ignored = 0;
        const bool sent = written && send(g.hwnd, kEmExSetSel, 0,
            reinterpret_cast<LPARAM>(remote), &ignored);
        VirtualFreeEx(process, remote, 0, MEM_RELEASE);
        CloseHandle(process);
        if (!sent) { g_error = L"EM_EXSETSEL 超时或远程 CHARRANGE 写入失败"; return false; }
        return true;
    }
    g_error = L"当前 Provider 不支持原生设置选区";
    return false;
}
bool moveHorizontalNative(bool right) {
    if (g.provider != Provider::Edit && g.provider != Provider::RichEdit) return false;
    const int length = GetWindowTextLengthW(g.hwnd);
    if (length < 0 || length > 16 * 1024 * 1024) {
        g_error = L"无法安全读取编辑控件文本长度";
        return false;
    }
    std::wstring text(static_cast<size_t>(length) + 1, L'\0');
    const int copied = GetWindowTextW(g.hwnd, text.data(), length + 1);
    if (copied < 0) {
        g_error = L"无法读取编辑控件文本";
        return false;
    }
    text.resize(static_cast<size_t>(copied));
    if (g.active < 0 || static_cast<size_t>(g.active) > text.size()) {
        g_error = L"Visual Active 超出编辑控件文本范围";
        return false;
    }

    LONG target = g.active;
    if (right) {
        if (static_cast<size_t>(target) < text.size()) {
            const wchar_t current = text[static_cast<size_t>(target)];
            if (current == L'\r' && static_cast<size_t>(target + 1) < text.size() &&
                text[static_cast<size_t>(target + 1)] == L'\n') {
                target += 2;
            } else if (current >= 0xD800 && current <= 0xDBFF &&
                static_cast<size_t>(target + 1) < text.size() &&
                text[static_cast<size_t>(target + 1)] >= 0xDC00 &&
                text[static_cast<size_t>(target + 1)] <= 0xDFFF) {
                target += 2;
            } else {
                ++target;
            }
        }
    } else if (target > 0) {
        const wchar_t previous = text[static_cast<size_t>(target - 1)];
        if (previous == L'\n' && target >= 2 &&
            text[static_cast<size_t>(target - 2)] == L'\r') {
            target -= 2;
        } else if (previous >= 0xDC00 && previous <= 0xDFFF && target >= 2 &&
            text[static_cast<size_t>(target - 2)] >= 0xD800 &&
            text[static_cast<size_t>(target - 2)] <= 0xDBFF) {
            target -= 2;
        } else {
            --target;
        }
    }

    if (!setSelection(g.anchor, target)) return false;
    LONG start = -1, end = -1;
    if (!readSelection(start, end) ||
        (std::min)(start, end) != (std::min)(g.anchor, target) ||
        (std::max)(start, end) != (std::max)(g.anchor, target)) {
        g_error = L"原生设置选区后回读范围不匹配；拒绝更新 Visual Active";
        return false;
    }
    g.active = target;
    g.hasSelection = target != g.anchor;
    g.lastVirtualKey = right ? VK_RIGHT : VK_LEFT;
    g.preferredColumn = -1;
    return true;
}
bool applyNativeActive(LONG target) {
    if (!setSelection(g.anchor, target)) return false;
    LONG start = -1, end = -1;
    if (!readSelection(start, end) ||
        (std::min)(start, end) != (std::min)(g.anchor, target) ||
        (std::max)(start, end) != (std::max)(g.anchor, target)) {
        g_error = L"原生设置选区后回读范围不匹配；拒绝更新 Visual Active";
        return false;
    }
    g.active = target;
    g.hasSelection = target != g.anchor;
    return true;
}
bool moveVerticalNative(bool down) {
    LRESULT line = -1, lineStart = -1, lineLength = -1;
    if (!send(g.hwnd, kEmLineFromChar, static_cast<WPARAM>(g.active), 0, &line) ||
        !send(g.hwnd, kEmLineIndex, static_cast<WPARAM>(line), 0, &lineStart) ||
        !send(g.hwnd, kEmLineLength, static_cast<WPARAM>(g.active), 0, &lineLength) ||
        lineStart < 0 || lineLength < 0) {
        g_error = L"无法读取 Edit/RichEdit 当前行位置";
        return false;
    }
    if (g.preferredColumn < 0)
        g.preferredColumn = g.active - static_cast<LONG>(lineStart);
    const LRESULT targetLine = line + (down ? 1 : -1);
    if (targetLine < 0) return true;
    LRESULT targetStart = -1;
    if (!send(g.hwnd, kEmLineIndex, static_cast<WPARAM>(targetLine), 0, &targetStart) ||
        targetStart < 0) return true; // document boundary: native no-op
    LRESULT targetLength = -1;
    if (!send(g.hwnd, kEmLineLength, static_cast<WPARAM>(targetStart), 0, &targetLength) ||
        targetLength < 0) {
        g_error = L"无法读取目标行长度";
        return false;
    }
    const LONG target = static_cast<LONG>(targetStart +
        (std::min)(static_cast<LONG>(g.preferredColumn), static_cast<LONG>(targetLength)));
    return applyNativeActive(target);
}
bool moveLineEdgeNative(bool toEnd) {
    LRESULT line = -1, lineStart = -1, lineLength = -1;
    if (!send(g.hwnd, kEmLineFromChar, static_cast<WPARAM>(g.active), 0, &line) ||
        !send(g.hwnd, kEmLineIndex, static_cast<WPARAM>(line), 0, &lineStart) ||
        !send(g.hwnd, kEmLineLength, static_cast<WPARAM>(g.active), 0, &lineLength) ||
        lineStart < 0 || lineLength < 0) {
        g_error = L"无法读取 Edit/RichEdit 当前行边界";
        return false;
    }
    const LONG target = static_cast<LONG>(lineStart + (toEnd ? lineLength : 0));
    if (!applyNativeActive(target)) return false;
    g.preferredColumn = -1;
    return true;
}
bool sameFocus() {
    HWND foreground{};
    const HWND focused = focusedWindow(&foreground);
    DWORD pid = 0;
    if (focused) GetWindowThreadProcessId(focused, &pid);
    return focused == g.hwnd && foreground == g.foreground && pid == g.pid;
}
bool sendKey(int virtualKey, bool shift, bool control = false) {
    if (!sameFocus()) { g_error = L"焦点已离开 Visual 目标控件"; return false; }

    // Inject the complete chord in ONE SendInput call. Splitting key-down and
    // key-up into separate calls permits unrelated physical input to be
    // interleaved between the modifier and navigation key. A single INPUT
    // array is inserted serially as one uninterrupted input stream.
    INPUT events[6]{};
    UINT count = 0;
    auto key = [&](WORD vk, DWORD flags = 0) {
        events[count].type = INPUT_KEYBOARD;
        events[count].ki.wVk = vk;
        events[count].ki.dwFlags = flags;
        ++count;
    };
    if (control) key(VK_CONTROL);
    if (shift) key(VK_SHIFT);
    key(static_cast<WORD>(virtualKey));
    key(static_cast<WORD>(virtualKey), KEYEVENTF_KEYUP);
    if (shift) key(VK_SHIFT, KEYEVENTF_KEYUP);
    if (control) key(VK_CONTROL, KEYEVENTF_KEYUP);

    const UINT sent = SendInput(count, events, sizeof(INPUT));
    if (sent != count) {
        // SendInput may have accepted only a prefix. Release every key that
        // could have been left logically down before returning the failure.
        INPUT release[3]{};
        UINT releaseCount = 0;
        auto releaseKey = [&](WORD vk) {
            release[releaseCount].type = INPUT_KEYBOARD;
            release[releaseCount].ki.wVk = vk;
            release[releaseCount].ki.dwFlags = KEYEVENTF_KEYUP;
            ++releaseCount;
        };
        releaseKey(static_cast<WORD>(virtualKey));
        if (shift) releaseKey(VK_SHIFT);
        if (control) releaseKey(VK_CONTROL);
        SendInput(releaseCount, release, sizeof(INPUT));
        g_error = L"SendInput 注入不完整：已接受 " + std::to_wstring(sent) +
            L"/" + std::to_wstring(count) +
            L" 个事件；已尝试释放按键（检查 UIPI/完整性级别）";
        return false;
    }

    // SendInput queues the input stream; it does not wait for the target
    // window procedure. Keep a scheduling yield before synchronous read-back.
    Sleep(8);
    return true;
}
bool inferSelectionDirection(LONG first, LONG second) {
    const LONG low = (std::min)(first, second);
    const LONG high = (std::max)(first, second);
    if (low == high) { g.anchor = g.active = low; return true; }

    auto restoreAndVerify = [&](int reverseKey) -> bool {
        if (!sendKey(reverseKey, true)) return false;
        LONG restoredStart = 0, restoredEnd = 0;
        if (!readSelection(restoredStart, restoredEnd) ||
            (std::min)(restoredStart, restoredEnd) != low ||
            (std::max)(restoredStart, restoredEnd) != high) {
            g_error = L"方向探测后无法恢复原始选区范围";
            return false;
        }
        return true;
    };

    // EM_GETSEL / CHARRANGE expose the range, not its active-end direction.
    // Probe one native Shift+Arrow step, infer whether the range contracts or
    // expands, then immediately reverse that step and verify restoration.
    if (!sendKey(VK_LEFT, true)) return false;
    LONG probeStart = 0, probeEnd = 0;
    if (!readSelection(probeStart, probeEnd)) return false;
    LONG probeLow = (std::min)(probeStart, probeEnd);
    LONG probeHigh = (std::max)(probeStart, probeEnd);
    if (probeLow != low || probeHigh != high) {
        const bool contracted = probeLow == low && probeHigh < high;
        const bool expanded = probeLow < low && probeHigh == high;
        if (!restoreAndVerify(VK_RIGHT)) return false;
        if (!contracted && !expanded) {
            g_error = L"Shift+Left 方向探测产生了非单步选区变化";
            return false;
        }
        g.anchor = contracted ? low : high;
        g.active = contracted ? high : low;
        return true;
    }

    // Shift+Left was clamped at a boundary; try the opposite direction.
    if (!sendKey(VK_RIGHT, true)) return false;
    if (!readSelection(probeStart, probeEnd)) return false;
    probeLow = (std::min)(probeStart, probeEnd);
    probeHigh = (std::max)(probeStart, probeEnd);
    if (probeLow == low && probeHigh == high) {
        g_error = L"现有选区方向无法通过原生键盘探测确定；拒绝猜测 Anchor/Active";
        return false;
    }
    const bool contracted = probeLow > low && probeHigh == high;
    const bool expanded = probeLow == low && probeHigh > high;
    if (!restoreAndVerify(VK_LEFT)) return false;
    if (!contracted && !expanded) {
        g_error = L"Shift+Right 方向探测产生了非单步选区变化";
        return false;
    }
    g.anchor = contracted ? high : low;
    g.active = contracted ? low : high;
    return true;
}

bool refreshActiveFromNativeSelection() {
    LONG start = 0, end = 0;
    if (!readSelection(start, end)) return false;
    if (start == end) {
        // Shift navigation may collapse only when the active end reaches the
        // anchor (or when movement is clamped at that same caret boundary).
        // A collapsed range elsewhere means the control state diverged; do
        // not silently rewrite Active and conceal the mismatch.
        if (start != g.anchor) {
            g_error = L"Shift 导航后选区折叠到 Anchor 之外：Anchor=" +
                std::to_wstring(g.anchor) + L"，回读 Caret=" +
                std::to_wstring(start) + L"；拒绝伪造选区";
            return false;
        }
        g.active = start;
        g.hasSelection = false;
        return true;
    }
    if (start == g.anchor) { g.active = end; g.hasSelection = true; return true; }
    if (end == g.anchor) { g.active = start; g.hasSelection = true; return true; }
    g_error = L"选区端点不再包含 Visual Anchor：Anchor=" +
        std::to_wstring(g.anchor) + L"，回读范围=[" +
        std::to_wstring(start) + L"," + std::to_wstring(end) + L"]";
    return false;
}
std::wstring providerName() {
    switch (g.provider) {
        case Provider::Edit: return L"NativeCore.Win32.Edit";
        case Provider::RichEdit: return L"NativeCore.Win32.RichEdit";
        case Provider::Keyboard: return L"NativeCore.Keyboard";
        case Provider::ChromiumKeyboard: return L"NativeCore.Chromium.Keyboard";
        default: return L"None";
    }
}
bool beginKeyboard(HWND hwnd, HWND foreground, DWORD pid) {
    const bool chromium = isChromiumRenderer(className(hwnd));
    const DWORD tid = GetWindowThreadProcessId(hwnd, nullptr);
    GUITHREADINFO info{sizeof(info)};
    if (!chromium && (!tid || !GetGUIThreadInfo(tid, &info) || info.hwndCaret != hwnd)) {
        g_error = L"未知控件没有可确认的原生 Caret；拒绝猜测 Visual Anchor";
        return false;
    }
    // Chromium renderer controls do not reliably publish a Win32 caret HWND.
    // Use native keyboard navigation only; never claim DOM-range readback.
    g.provider = chromium ? Provider::ChromiumKeyboard : Provider::Keyboard;
    g.hwnd = hwnd; g.foreground = foreground; g.pid = pid;
    g.anchor = g.active = 0; g.lastVirtualKey = VK_RIGHT;
    g.hasSelection = false; g.keyboardMoved = false;
    return true;
}
bool sendCopyCut(bool cut) {
    if (!sameFocus()) { g_error = L"焦点已离开 Visual 目标控件"; return false; }
    if (g.provider == Provider::Edit || g.provider == Provider::RichEdit) {
        const UINT message = cut ? 0x0300 : 0x0301; // WM_CUT / WM_COPY
        if (!send(g.hwnd, message, 0, 0)) {
            g_error = cut ? L"WM_CUT 超时或目标窗口无响应" : L"WM_COPY 超时或目标窗口无响应";
            return false;
        }
        return true;
    }
    if (!sendKey(cut ? 'X' : 'C', false, true)) return false;
    // SendInput queues keyboard input; allow the target UI thread to process
    // Ctrl+C/X before the caller collapses or ends the Visual session.
    Sleep(40);
    return true;
}
}

int __stdcall NS_Initialize(wchar_t* error, int capacity) {
    g_error.clear(); put(error, capacity, L""); return 1;
}
int __stdcall NS_Begin(wchar_t* provider, int providerCapacity, wchar_t* error, int errorCapacity) {
    NS_End(); g_error.clear();
    HWND foreground{};
    HWND hwnd = focusedWindow(&foreground);
    if (!hwnd || !IsWindow(hwnd)) { g_error = L"没有有效的焦点窗口"; goto fail; }
    {
        DWORD pid = 0;
        GetWindowThreadProcessId(hwnd, &pid);
        const auto cls = className(hwnd);
        if (cls == L"Edit") {
            g.provider = Provider::Edit; g.hwnd = hwnd; g.foreground = foreground; g.pid = pid;
            LONG start = 0, end = 0;
            if (!readSelection(start, end) || !inferSelectionDirection(start, end)) goto fail;
            g.hasSelection = start != end;
            g.lastVirtualKey = g.active >= g.anchor ? VK_RIGHT : VK_LEFT;
        } else if (isRichEdit(cls)) {
            g.provider = Provider::RichEdit; g.hwnd = hwnd; g.foreground = foreground; g.pid = pid;
            LONG start = 0, end = 0;
            if (!readSelection(start, end) || !inferSelectionDirection(start, end)) goto fail;
            g.hasSelection = start != end;
            g.lastVirtualKey = g.active >= g.anchor ? VK_RIGHT : VK_LEFT;
        } else if (!beginKeyboard(hwnd, foreground, pid)) {
            goto fail;
        }
    }
    put(provider, providerCapacity, providerName());
    put(error, errorCapacity, L"");
    return 1;
fail:
    put(error, errorCapacity, g_error); NS_End(); return 0;
}

// Commands: 1 Left, 2 Right, 3 Up, 4 Down, 5 Home, 6 End,
//           7 Ctrl+Left, 8 Ctrl+Right, 9 Ctrl+Right then Left (word end).
int __stdcall NS_Move(int command, wchar_t* error, int capacity) {
    g_error.clear();
    if (g.provider == Provider::None || !sameFocus()) {
        g_error = L"Visual 会话失效或焦点已变化"; put(error, capacity, g_error); return 0;
    }
    if (g.provider == Provider::Edit || g.provider == Provider::RichEdit) {
        bool ok = false;
        switch (command) {
            case 1: case 2: ok = moveHorizontalNative(command == 2); break;
            case 3: case 4: ok = moveVerticalNative(command == 4); break;
            case 5: case 6: ok = moveLineEdgeNative(command == 6); break;
            default: break; // word motions retain native keyboard semantics
        }
        if (command >= 1 && command <= 6) {
            put(error, capacity, ok ? L"" : g_error);
            return ok ? 1 : 0;
        }
    }
    LONG beforeStart = 0, beforeEnd = 0;
    const bool canReadBefore = !isKeyboardProvider() &&
        readSelection(beforeStart, beforeEnd);
    if (!isKeyboardProvider() && !canReadBefore) {
        put(error, capacity, g_error);
        return 0;
    }

    int vk = 0; bool control = false;
    switch (command) {
        case 1: vk = VK_LEFT; break;
        case 2: vk = VK_RIGHT; break;
        case 3: vk = VK_UP; break;
        case 4: vk = VK_DOWN; break;
        case 5: vk = VK_HOME; break;
        case 6: vk = VK_END; break;
        case 7: vk = VK_LEFT; control = true; break;
        case 8: vk = VK_RIGHT; control = true; break;
        case 9:
            if (!sendKey(VK_RIGHT, true, true) || !sendKey(VK_LEFT, true, false)) {
                put(error, capacity, g_error); return 0;
            }
            vk = VK_LEFT; break;
        default:
            g_error = L"未知的 Visual 移动命令"; put(error, capacity, g_error); return 0;
    }
    if (command != 9 && !sendKey(vk, true, control)) {
        put(error, capacity, g_error); return 0;
    }
    // Word-end is Ctrl+Shift+Right followed by Shift+Left; the final
    // active end is therefore on the left side for subsequent collapse.
    g.lastVirtualKey = command == 9 ? VK_LEFT : vk;
    if (isKeyboardProvider()) g.keyboardMoved = true;
    if (!isKeyboardProvider() && !refreshActiveFromNativeSelection()) {
        const std::wstring cause = g_error;
        if (canReadBefore && beforeStart == beforeEnd && sameFocus()) {
            // A failed first movement must not leave the user's caret displaced.
            // Roll back only when the pre-move state was a collapsed caret; do
            // not rewrite a pre-existing selection whose direction may matter.
            const bool sent = setSelection(beforeStart, beforeEnd);
            LONG restoredStart = -1, restoredEnd = -1;
            if (sent && readSelection(restoredStart, restoredEnd) &&
                restoredStart == beforeStart && restoredEnd == beforeEnd) {
                g.anchor = g.active = beforeStart;
                g.hasSelection = false;
                g_error = cause + L"；已将原光标恢复到 " +
                    std::to_wstring(beforeStart);
            } else {
                g_error = cause + L"；尝试恢复原光标失败，移动前范围=[" +
                    std::to_wstring(beforeStart) + L"," +
                    std::to_wstring(beforeEnd) + L"]";
            }
        } else if (canReadBefore) {
            g_error = cause + L"；移动前范围=[" +
                std::to_wstring(beforeStart) + L"," +
                std::to_wstring(beforeEnd) + L"]";
        }
        put(error, capacity, g_error); return 0;
    }
    put(error, capacity, L""); return 1;
}
int __stdcall NS_SelectLine(wchar_t* error, int capacity) {
    g_error.clear();
    if (g.provider == Provider::None || !sameFocus()) {
        g_error = L"Visual 会话失效或焦点已变化"; put(error, capacity, g_error); return 0;
    }
    if (isKeyboardProvider()) {
        if (g.keyboardMoved && !sendKey(g.lastVirtualKey, false)) {
            put(error, capacity, g_error); return 0;
        }
    } else {
        if (g.hasSelection && !setSelection(g.active, g.active)) {
            put(error, capacity, g_error); return 0;
        }
        if (g.provider == Provider::Edit || g.provider == Provider::RichEdit) {
            LRESULT line = 0, lineStart = 0, lineLength = 0;
            if (!send(g.hwnd, kEmLineFromChar, static_cast<WPARAM>(g.active), 0, &line) ||
                !send(g.hwnd, kEmLineIndex, static_cast<WPARAM>(line), 0, &lineStart) ||
                !send(g.hwnd, kEmLineLength, static_cast<WPARAM>(g.active), 0, &lineLength) ||
                lineStart < 0 || lineLength < 0) {
                g_error = L"无法通过原生 Edit/RichEdit 行消息定位当前行";
                put(error, capacity, g_error); return 0;
            }
            const LONG end = static_cast<LONG>(lineStart + lineLength);
            if (!setSelection(static_cast<LONG>(lineStart), end)) {
                put(error, capacity, g_error); return 0;
            }
            LONG start = -1, actualEnd = -1;
            if (!readSelection(start, actualEnd) ||
                (std::min)(start, actualEnd) != lineStart ||
                (std::max)(start, actualEnd) != end) {
                g_error = L"原生整行选区回读不匹配";
                put(error, capacity, g_error); return 0;
            }
            g.anchor = static_cast<LONG>(lineStart);
            g.active = end;
            g.hasSelection = end != g.anchor;
            g.lastVirtualKey = VK_END;
            put(error, capacity, L"");
            return 1;
        }
    }
    if (!sendKey(VK_HOME, false)) { put(error, capacity, g_error); return 0; }
    if (!isKeyboardProvider()) {
        LONG start = 0, end = 0;
        if (!readSelection(start, end) || start != end) {
            g_error = L"Home 后无法确认行首 Caret"; put(error, capacity, g_error); return 0;
        }
        g.anchor = g.active = start;
        g.hasSelection = false;
    }
    if (!sendKey(VK_END, true)) { put(error, capacity, g_error); return 0; }
    if (!isKeyboardProvider() && !refreshActiveFromNativeSelection()) {
        put(error, capacity, g_error); return 0;
    }
    g.lastVirtualKey = VK_END;
    if (isKeyboardProvider()) g.keyboardMoved = true;
    put(error, capacity, L""); return 1;
}
int __stdcall NS_Collapse(wchar_t* error, int capacity) {
    g_error.clear();
    if (g.provider == Provider::None || !sameFocus()) {
        g_error = L"Visual 会话失效或焦点已变化"; put(error, capacity, g_error); return 0;
    }
    if (isKeyboardProvider()) {
        // With no movement, the generic provider cannot know whether an
        // existing selection is present or which endpoint is active.
        if (!g.keyboardMoved) {
            // Visual began without any movement. Do not send an extra arrow:
            // that would move a collapsed caret. A pre-existing DOM selection
            // cannot be inspected by this keyboard-only provider.
            put(error, capacity, L"");
            return 1;
        }
        if (!sendKey(g.lastVirtualKey, false)) {
            put(error, capacity, g_error); return 0;
        }
        g.keyboardMoved = false;
        put(error, capacity, L""); return 1;
    }
    if (g.hasSelection) {
        const LONG expectedActive = g.active;
        if (!setSelection(expectedActive, expectedActive)) {
            put(error, capacity, g_error); return 0;
        }
        LONG start = -1, end = -1;
        if (!readSelection(start, end) || start != end || start != expectedActive) {
            g_error = L"原生折叠后 Caret 未落在已验证的 Active 端";
            put(error, capacity, g_error); return 0;
        }
        g.anchor = g.active = start;
        g.hasSelection = false;
    }
    put(error, capacity, L""); return 1;
}
int __stdcall NS_Copy(wchar_t* error, int capacity) {
    g_error.clear(); const bool ok = sendCopyCut(false);
    put(error, capacity, ok ? L"" : g_error); return ok ? 1 : 0;
}
int __stdcall NS_Cut(wchar_t* error, int capacity) {
    g_error.clear(); const bool ok = sendCopyCut(true);
    put(error, capacity, ok ? L"" : g_error); return ok ? 1 : 0;
}
void __stdcall NS_End() { g = {}; g_error.clear(); }
int __stdcall NS_IsActive() { return g.provider != Provider::None ? 1 : 0; }
