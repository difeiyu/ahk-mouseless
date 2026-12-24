#include "NativeSelectionCore.h"
#include <algorithm>
#include <string>
#include <vector>

namespace {
enum class Provider { None, Win32Edit, Win32RichEdit, Keyboard };
struct Session {
    Provider provider{Provider::None};
    HWND hwnd{};
    HWND foreground{};
    DWORD pid{};
    LONG anchor{};
    LONG active{};
    bool hasKnownSelection{};
};
Session g;
std::wstring g_error;

void put(wchar_t* out, int cap, const std::wstring& value) {
    if (!out || cap <= 0) return;
    wcsncpy_s(out, static_cast<size_t>(cap), value.c_str(), _TRUNCATE);
}
std::wstring className(HWND h) {
    wchar_t b[256]{};
    GetClassNameW(h, b, 255);
    return b;
}
HWND focusedWindow(HWND* foreground, DWORD* pid) {
    HWND fg = GetForegroundWindow();
    if (foreground) *foreground = fg;
    DWORD p = 0;
    DWORD tid = fg ? GetWindowThreadProcessId(fg, &p) : 0;
    if (pid) *pid = p;
    GUITHREADINFO gi{sizeof(gi)};
    if (tid && GetGUIThreadInfo(tid, &gi) && gi.hwndFocus) return gi.hwndFocus;
    return fg;
}
bool isRichEdit(const std::wstring& c) {
    return c.rfind(L"RICHEDIT", 0) == 0 || c.rfind(L"RichEdit", 0) == 0;
}
bool send(HWND h, UINT msg, WPARAM wp, LPARAM lp, LRESULT* result = nullptr) {
    DWORD_PTR r = 0;
    if (!SendMessageTimeoutW(h, msg, wp, lp, SMTO_ABORTIFHUNG | SMTO_BLOCK, 500, &r))
        return false;
    if (result) *result = static_cast<LRESULT>(r);
    return true;
}
bool readSelection(LONG& a, LONG& b) {
    if (!g.hwnd || !IsWindow(g.hwnd)) return false;
    DWORD_PTR start = 0, end = 0;
    if (!SendMessageTimeoutW(g.hwnd, EM_GETSEL,
          reinterpret_cast<WPARAM>(&start), reinterpret_cast<LPARAM>(&end),
          SMTO_ABORTIFHUNG | SMTO_BLOCK, 500, nullptr)) return false;
    a = static_cast<LONG>(start); b = static_cast<LONG>(end);
    return true;
}
bool setSelection(LONG a, LONG b) {
    if (!g.hwnd || !IsWindow(g.hwnd)) return false;
    return send(g.hwnd, EM_SETSEL, static_cast<WPARAM>(a), static_cast<LPARAM>(b));
}
bool sameFocus() {
    HWND fg{};
    DWORD pid{};
    HWND h = focusedWindow(&fg, &pid);
    return h == g.hwnd && fg == g.foreground && pid == g.pid;
}
bool key(int vk, bool shift) {
    if (!sameFocus()) { g_error = L"焦点已离开 Visual 目标控件"; return false; }
    INPUT in[2]{};
    UINT n = 0;
    if (shift) {
        in[n].type = INPUT_KEYBOARD; in[n].ki.wVk = VK_SHIFT; ++n;
    }
    in[n].type = INPUT_KEYBOARD; in[n].ki.wVk = static_cast<WORD>(vk); ++n;
    if (SendInput(n, in, sizeof(INPUT)) != n) {
        g_error = L"SendInput 按下按键失败（可能受 UIPI 完整性级别限制）";
        return false;
    }
    INPUT up[2]{};
    UINT m = 0;
    up[m].type = INPUT_KEYBOARD; up[m].ki.wVk = static_cast<WORD>(vk);
    up[m].ki.dwFlags = KEYEVENTF_KEYUP; ++m;
    if (shift) {
        up[m].type = INPUT_KEYBOARD; up[m].ki.wVk = VK_SHIFT;
        up[m].ki.dwFlags = KEYEVENTF_KEYUP; ++m;
    }
    if (SendInput(m, up, sizeof(INPUT)) != m) {
        g_error = L"SendInput 释放按键失败";
        return false;
    }
    return true;
}
std::wstring providerName() {
    switch (g.provider) {
      case Provider::Win32Edit: return L"Win32.Edit";
      case Provider::Win32RichEdit: return L"Win32.RichEdit";
      case Provider::Keyboard: return L"Keyboard.Native";
      default: return L"None";
    }
}
bool beginKeyboard(HWND h, HWND fg, DWORD pid) {
    // Unknown controls are only safe to attach when Windows exposes a caret
    // owned by the focused HWND. Existing selection direction is unknowable;
    // refuse rather than silently replacing it.
    GUITHREADINFO gi{sizeof(gi)};
    DWORD tid = GetWindowThreadProcessId(fg, nullptr);
    if (!tid || !GetGUIThreadInfo(tid, &gi) || gi.hwndCaret != h) {
        g_error = L"未知控件没有可确认的原生 Caret；拒绝猜测 Visual Anchor";
        return false;
    }
    if (gi.rcCaret.right < gi.rcCaret.left || gi.rcCaret.bottom < gi.rcCaret.top) {
        g_error = L"无法验证目标控件的 Caret 状态";
        return false;
    }
    g.provider = Provider::Keyboard;
    g.hwnd = h; g.foreground = fg; g.pid = pid;
    g.anchor = g.active = 0;
    g.hasKnownSelection = false;
    return true;
}
}

int __stdcall NS_Initialize(wchar_t* error, int cap) {
    g_error.clear();
    put(error, cap, L"");
    return 1;
}
int __stdcall NS_Begin(wchar_t* provider, int providerCap, wchar_t* error, int errorCap) {
    NS_End(); g_error.clear();
    HWND fg{}; DWORD pid{};
    HWND h = focusedWindow(&fg, &pid);
    if (!h || !IsWindow(h)) { g_error = L"没有有效的焦点窗口"; goto fail; }
    {
      const auto cls = className(h);
      if (cls == L"Edit") {
        g.provider = Provider::Win32Edit;
        g.hwnd = h; g.foreground = fg; g.pid = pid;
        if (!readSelection(g.anchor, g.active)) {
          g_error = L"EM_GETSEL 读取失败"; goto fail;
        }
        g.hasKnownSelection = true;
      } else if (isRichEdit(cls)) {
        // RichEdit is not driven through a cross-process pointer. The keyboard
        // provider is safer until remote CHARRANGE marshalling is enabled.
        if (!beginKeyboard(h, fg, pid)) goto fail;
      } else {
        if (!beginKeyboard(h, fg, pid)) goto fail;
      }
    }
    put(provider, providerCap, providerName());
    put(error, errorCap, L"");
    return 1;
fail:
    put(error, errorCap, g_error);
    NS_End();
    return 0;
}
int __stdcall NS_Move(int vk, wchar_t* error, int cap) {
    g_error.clear();
    if (g.provider == Provider::None || !sameFocus()) {
      g_error = L"Visual 会话失效或焦点已变化"; put(error,cap,g_error); return 0;
    }
    if (g.provider == Provider::Win32Edit) {
      LONG a{}, b{};
      if (!readSelection(a,b)) { g_error=L"EM_GETSEL 读取失败"; put(error,cap,g_error); return 0; }
      // Preserve the original anchor. EM_SETSEL accepts start > end.
      LONG next = b;
      switch (vk) {
        case VK_LEFT: next = (std::max)(0L,b-1); break;
        case VK_RIGHT: next = b+1; break;
        case VK_UP: case VK_DOWN: case VK_HOME: case VK_END:
          // Use native shift-navigation for vertical/line semantics. This
          // avoids inventing visual-line geometry from a stale text snapshot.
          if (!key(vk,true)) { put(error,cap,g_error); return 0; }
          if (!readSelection(a,b)) { g_error=L"移动后无法回读 Edit 选区"; put(error,cap,g_error); return 0; }
          put(error,cap,L""); return 1;
        default: g_error=L"不支持的移动键"; put(error,cap,g_error); return 0;
      }
      if (!setSelection(a,next)) { g_error=L"EM_SETSEL 写入失败"; put(error,cap,g_error); return 0; }
      LONG ra{}, rb{};
      if (!readSelection(ra,rb) || (std::min)(ra,rb)!=(std::min)(a,next)
          || (std::max)(ra,rb)!=(std::max)(a,next)) {
        g_error=L"EM_SETSEL 后回读范围不一致"; put(error,cap,g_error); return 0;
      }
      put(error,cap,L""); return 1;
    }
    if (g.provider == Provider::Keyboard) {
      if (!key(vk,true)) { put(error,cap,g_error); return 0; }
      put(error,cap,L""); return 1;
    }
    g_error=L"当前 Provider 不支持移动"; put(error,cap,g_error); return 0;
}
int __stdcall NS_Collapse(wchar_t* error, int cap) {
    g_error.clear();
    if (g.provider == Provider::Win32Edit) {
      LONG a{},b{};
      if (!readSelection(a,b) || !setSelection(b,b)) {
        g_error=L"无法折叠 Edit 选区"; put(error,cap,g_error); return 0;
      }
      put(error,cap,L""); return 1;
    }
    if (g.provider == Provider::Keyboard) {
      if (!key(VK_RIGHT,false)) { put(error,cap,g_error); return 0; }
      put(error,cap,L""); return 1;
    }
    g_error=L"无法折叠当前选区"; put(error,cap,g_error); return 0;
}
int __stdcall NS_Copy(wchar_t* error, int cap) {
    g_error.clear();
    if (!sameFocus()) { g_error=L"焦点已离开 Visual 目标"; put(error,cap,g_error); return 0; }
    INPUT in[4]{};
    in[0].type=INPUT_KEYBOARD; in[0].ki.wVk=VK_CONTROL;
    in[1].type=INPUT_KEYBOARD; in[1].ki.wVk='C';
    in[2].type=INPUT_KEYBOARD; in[2].ki.wVk='C'; in[2].ki.dwFlags=KEYEVENTF_KEYUP;
    in[3].type=INPUT_KEYBOARD; in[3].ki.wVk=VK_CONTROL; in[3].ki.dwFlags=KEYEVENTF_KEYUP;
    if (SendInput(4,in,sizeof(INPUT))!=4) { g_error=L"发送 Ctrl+C 失败"; put(error,cap,g_error); return 0; }
    put(error,cap,L""); return 1;
}
int __stdcall NS_Cut(wchar_t* error, int cap) {
    g_error.clear();
    if (!sameFocus()) { g_error=L"焦点已离开 Visual 目标"; put(error,cap,g_error); return 0; }
    INPUT in[4]{};
    in[0].type=INPUT_KEYBOARD; in[0].ki.wVk=VK_CONTROL;
    in[1].type=INPUT_KEYBOARD; in[1].ki.wVk='X';
    in[2].type=INPUT_KEYBOARD; in[2].ki.wVk='X'; in[2].ki.dwFlags=KEYEVENTF_KEYUP;
    in[3].type=INPUT_KEYBOARD; in[3].ki.wVk=VK_CONTROL; in[3].ki.dwFlags=KEYEVENTF_KEYUP;
    if (SendInput(4,in,sizeof(INPUT))!=4) { g_error=L"发送 Ctrl+X 失败"; put(error,cap,g_error); return 0; }
    put(error,cap,L""); return 1;
}
void __stdcall NS_End() { g = {}; g_error.clear(); }
int __stdcall NS_IsActive() { return g.provider != Provider::None; }
