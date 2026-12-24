#include "NativeSelectionCore.h"

#include <algorithm>
#include <string>

namespace {
constexpr UINT kTimeoutMs = 700;
constexpr DWORD kProcessAccess = PROCESS_VM_OPERATION | PROCESS_VM_READ |
                                 PROCESS_VM_WRITE | PROCESS_QUERY_LIMITED_INFORMATION;
constexpr UINT kEmGetSel = 0x00B0;
constexpr UINT kEmSetSel = 0x00B1;
constexpr UINT kEmExGetSel = 0x0434;
constexpr UINT kEmExSetSel = 0x0437;

enum class Provider { None, Edit, RichEdit, Keyboard };
struct Session {
    Provider provider{Provider::None};
    HWND hwnd{};
    HWND foreground{};
    DWORD pid{};
    LONG anchor{};
    LONG active{};
    int lastVirtualKey{VK_RIGHT};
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
bool send(HWND hwnd, UINT message, WPARAM wp, LPARAM lp, LRESULT* result = nullptr) {
    DWORD_PTR value = 0;
    if (!SendMessageTimeoutW(hwnd, message, wp, lp,
            SMTO_ABORTIFHUNG | SMTO_BLOCK, kTimeoutMs, &value)) return false;
    if (result) *result = static_cast<LRESULT>(value);
    return true;
}
bool sameBitness(HANDLE process) {
    using IsWow64Process2Fn = BOOL(WINAPI*)(HANDLE, USHORT*, USHORT*);
    const auto kernel = GetModuleHandleW(L"kernel32.dll");
    const auto fn = reinterpret_cast<IsWow64Process2Fn>(GetProcAddress(kernel, "IsWow64Process2"));
    if (fn) {
        USHORT selfProcess = 0, selfNative = 0, targetProcess = 0, targetNative = 0;
        if (!fn(GetCurrentProcess(), &selfProcess, &selfNative) ||
            !fn(process, &targetProcess, &targetNative)) return false;
        const USHORT selfMachine = selfProcess == IMAGE_FILE_MACHINE_UNKNOWN ? selfNative : selfProcess;
        const USHORT targetMachine = targetProcess == IMAGE_FILE_MACHINE_UNKNOWN ? targetNative : targetProcess;
        return selfMachine == targetMachine;
    }
    BOOL selfWow = FALSE, targetWow = FALSE;
    if (!IsWow64Process(GetCurrentProcess(), &selfWow) ||
        !IsWow64Process(process, &targetWow)) return false;
    return selfWow == targetWow;
}
class RemoteBuffer {
public:
    explicit RemoteBuffer(DWORD pid, SIZE_T size) {
        process_ = OpenProcess(kProcessAccess, FALSE, pid);
        if (!process_) { error_ = L"OpenProcess 失败（权限/UIPI 或进程已退出）"; return; }
        if (!sameBitness(process_)) {
            error_ = L"目标进程与 NativeSelectionCore 位数不同；拒绝传递远程指针";
            CloseHandle(process_); process_ = nullptr; return;
        }
        address_ = VirtualAllocEx(process_, nullptr, size, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
        if (!address_) {
            error_ = L"VirtualAllocEx 失败，无法分配目标进程缓冲区";
            CloseHandle(process_); process_ = nullptr;
        }
    }
    ~RemoteBuffer() {
        if (address_ && process_) VirtualFreeEx(process_, address_, 0, MEM_RELEASE);
        if (process_) CloseHandle(process_);
    }
    RemoteBuffer(const RemoteBuffer&) = delete;
    RemoteBuffer& operator=(const RemoteBuffer&) = delete;
    explicit operator bool() const { return process_ && address_; }
    void* address() const { return address_; }
    void* at(SIZE_T offset) const { return static_cast<BYTE*>(address_) + offset; }
    const std::wstring& error() const { return error_; }
    bool write(const void* data, SIZE_T bytes) {
        SIZE_T written = 0;
        return WriteProcessMemory(process_, address_, data, bytes, &written) && written == bytes;
    }
    bool read(void* data, SIZE_T bytes) {
        SIZE_T count = 0;
        return ReadProcessMemory(process_, address_, data, bytes, &count) && count == bytes;
    }
    void abandon() { address_ = nullptr; } // Keep memory alive if a timed-out target may still dereference it.
private:
    HANDLE process_{};
    void* address_{};
    std::wstring error_;
};
bool readSelection(LONG& start, LONG& end) {
    if (!g.hwnd || !IsWindow(g.hwnd)) { g_error = L"目标 HWND 已失效"; return false; }
    if (g.provider == Provider::Edit) {
        // EM_GETSEL is below WM_USER; SendMessage performs system message
        // marshalling for cross-process pointer parameters. The API writes
        // DWORD values, not pointer-sized integers.
        DWORD nativeStart = 0, nativeEnd = 0;
        if (!send(g.hwnd, kEmGetSel,
                  reinterpret_cast<WPARAM>(&nativeStart),
                  reinterpret_cast<LPARAM>(&nativeEnd))) {
            g_error = L"EM_GETSEL 超时或目标窗口无响应"; return false;
        }
        start = static_cast<LONG>(nativeStart);
        end = static_cast<LONG>(nativeEnd);
        return true;
    }
    if (g.provider == Provider::RichEdit) {
        RemoteBuffer remote(g.pid, sizeof(DWORD) * 2);
        if (!remote) { g_error = remote.error(); return false; }
        CharRange range{};
        if (!remote.write(&range, sizeof(range))) {
            g_error = L"初始化 RichEdit CHARRANGE 缓冲区失败"; return false;
        }
        if (!send(g.hwnd, kEmExGetSel, 0, reinterpret_cast<LPARAM>(remote.address()))) {
            remote.abandon();
            g_error = L"EM_EXGETSEL 超时；为避免目标线程继续访问时发生悬空指针，保留了远程缓冲区";
            return false;
        }
        if (!remote.read(&range, sizeof(range))) {
            g_error = L"ReadProcessMemory 读取 RichEdit CHARRANGE 失败"; return false;
        }
        start = range.minimum; end = range.maximum;
        return true;
    }
    g_error = L"Keyboard Provider 不提供可读取的选区坐标";
    return false;
}
bool writeSelection(LONG start, LONG end) {
    if (!g.hwnd || !IsWindow(g.hwnd)) { g_error = L"目标 HWND 已失效"; return false; }
    if (g.provider == Provider::Edit)
        return send(g.hwnd, kEmSetSel, static_cast<WPARAM>(start), static_cast<LPARAM>(end));
    if (g.provider == Provider::RichEdit) {
        RemoteBuffer remote(g.pid, sizeof(CharRange));
        if (!remote) { g_error = remote.error(); return false; }
        const CharRange range{start, end};
        if (!remote.write(&range, sizeof(range))) {
            g_error = L"WriteProcessMemory 写入 RichEdit CHARRANGE 失败"; return false;
        }
        if (!send(g.hwnd, kEmExSetSel, 0, reinterpret_cast<LPARAM>(remote.address()))) {
            remote.abandon();
            g_error = L"EM_EXSETSEL 超时；为避免目标线程继续访问时发生悬空指针，保留了远程缓冲区";
            return false;
        }
        return true;
    }
    g_error = L"当前 Provider 不支持直接写入选区";
    return false;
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
    INPUT down[3]{};
    UINT count = 0;
    if (control) { down[count].type = INPUT_KEYBOARD; down[count++].ki.wVk = VK_CONTROL; }
    if (shift) { down[count].type = INPUT_KEYBOARD; down[count++].ki.wVk = VK_SHIFT; }
    down[count].type = INPUT_KEYBOARD; down[count++].ki.wVk = static_cast<WORD>(virtualKey);
    const UINT sentDown = SendInput(count, down, sizeof(INPUT));
    INPUT up[3]{};
    UINT upCount = 0;
    up[upCount].type = INPUT_KEYBOARD; up[upCount].ki.wVk = static_cast<WORD>(virtualKey);
    up[upCount++].ki.dwFlags = KEYEVENTF_KEYUP;
    if (shift) {
        up[upCount].type = INPUT_KEYBOARD; up[upCount].ki.wVk = VK_SHIFT;
        up[upCount++].ki.dwFlags = KEYEVENTF_KEYUP;
    }
    if (control) {
        up[upCount].type = INPUT_KEYBOARD; up[upCount].ki.wVk = VK_CONTROL;
        up[upCount++].ki.dwFlags = KEYEVENTF_KEYUP;
    }
    const UINT sentUp = SendInput(upCount, up, sizeof(INPUT));
    if (sentDown != count || sentUp != upCount) {
        g_error = L"SendInput 按键注入不完整；已尝试释放修饰键（检查 UIPI/完整性级别）";
        return false;
    }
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
    if (start == end) { g.active = g.anchor; return true; }
    if (start == g.anchor) { g.active = end; return true; }
    if (end == g.anchor) { g.active = start; return true; }
    g_error = L"选区端点不再包含本次 Visual 的 Anchor；检测到外部选区修改";
    return false;
}
std::wstring providerName() {
    switch (g.provider) {
        case Provider::Edit: return L"NativeCore.Win32.Edit";
        case Provider::RichEdit: return L"NativeCore.Win32.RichEdit";
        case Provider::Keyboard: return L"NativeCore.Keyboard";
        default: return L"None";
    }
}
bool beginKeyboard(HWND hwnd, HWND foreground, DWORD pid) {
    const DWORD tid = GetWindowThreadProcessId(hwnd, nullptr);
    GUITHREADINFO info{sizeof(info)};
    if (!tid || !GetGUIThreadInfo(tid, &info) || info.hwndCaret != hwnd) {
        g_error = L"未知控件没有可确认的原生 Caret；拒绝猜测 Visual Anchor";
        return false;
    }
    g.provider = Provider::Keyboard;
    g.hwnd = hwnd; g.foreground = foreground; g.pid = pid;
    g.anchor = g.active = 0; g.lastVirtualKey = VK_RIGHT;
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
        } else if (isRichEdit(cls)) {
            g.provider = Provider::RichEdit; g.hwnd = hwnd; g.foreground = foreground; g.pid = pid;
            LONG start = 0, end = 0;
            if (!readSelection(start, end) || !inferSelectionDirection(start, end)) goto fail;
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
    g.lastVirtualKey = command == 9 ? VK_RIGHT : vk;
    if (g.provider != Provider::Keyboard && !refreshActiveFromNativeSelection()) {
        put(error, capacity, g_error); return 0;
    }
    put(error, capacity, L""); return 1;
}
int __stdcall NS_SelectLine(wchar_t* error, int capacity) {
    g_error.clear();
    if (g.provider == Provider::None || !sameFocus()) {
        g_error = L"Visual 会话失效或焦点已变化"; put(error, capacity, g_error); return 0;
    }
    if (g.provider != Provider::Keyboard) {
        if (!writeSelection(g.active, g.active)) { put(error, capacity, g_error); return 0; }
    }
    if (!sendKey(VK_HOME, false)) { put(error, capacity, g_error); return 0; }
    if (g.provider != Provider::Keyboard) {
        LONG start = 0, end = 0;
        if (!readSelection(start, end) || start != end) {
            g_error = L"Home 后无法确认行首 Caret"; put(error, capacity, g_error); return 0;
        }
        g.anchor = g.active = start;
    }
    if (!sendKey(VK_END, true)) { put(error, capacity, g_error); return 0; }
    if (g.provider != Provider::Keyboard && !refreshActiveFromNativeSelection()) {
        put(error, capacity, g_error); return 0;
    }
    g.lastVirtualKey = VK_END;
    put(error, capacity, L""); return 1;
}
int __stdcall NS_Collapse(wchar_t* error, int capacity) {
    g_error.clear();
    if (g.provider == Provider::None || !sameFocus()) {
        g_error = L"Visual 会话失效或焦点已变化"; put(error, capacity, g_error); return 0;
    }
    if (g.provider == Provider::Edit || g.provider == Provider::RichEdit) {
        if (!writeSelection(g.active, g.active)) { put(error, capacity, g_error); return 0; }
        LONG start = -1, end = -1;
        if (!readSelection(start, end) || start != g.active || end != g.active) {
            if (g_error.empty()) g_error = L"折叠选区后回读位置不一致";
            put(error, capacity, g_error); return 0;
        }
        g.anchor = g.active;
    } else if (!sendKey(g.lastVirtualKey, false)) {
        put(error, capacity, g_error); return 0;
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
