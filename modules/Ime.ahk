; ============================================================
; modules/Ime.ahk —— Esc 后把当前窗口输入法切回英文
; 键位与原脚本一致（*Esc，含修饰键时也生效）。
; ============================================================

class Ime {
    static Binds := 0

    static Declare() {
        Ime.Binds := KB.Bind("ime", {}, {
            english: {key: "*Esc", desc: "Esc + 当前窗口输入法切英文", fn: (*) => Ime.EscThenEnglish()},
        })
    }

    static EscThenEnglish(*) {
        Send("{Esc}")

        hwnd := WinActive("A")
        if (!hwnd)
            return

        try {
            hIme := DllCall("Imm32.dll\ImmGetDefaultIMEWnd", "Ptr", hwnd, "Ptr")
            if (hIme)
                ; WM_IME_CONTROL(0x283) + IMC_SETCONVERSIONMODE(0x006)，lParam 0 = 英文
                DllCall("SendMessage", "Ptr", hIme, "UInt", 0x283, "Ptr", 0x006, "Ptr", 0)
        }
    }
}
; v1.7.0：自注册（Core 不再手写 Declare 清单）
Modules.Register(Ime)
