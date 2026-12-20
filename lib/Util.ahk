; ============================================================
; lib/Util.ahk —— 提示 / 日志 / 剪贴板粘贴
; ============================================================

class Util {
    static Token := 0
    static LogFile := A_ScriptDir "\ahk.log"

    ; 短暂提示；ms=0 表示立刻清除
    static Tip(text, ms := 1500) {
        if (ms <= 0) {
            ToolTip()
            return
        }
        ToolTip(text)
        SetTimer(() => ToolTip(), -ms)
    }

    static Log(text) {
        try FileAppend(FormatTime("yyyy-MM-dd HH:mm:ss") "  " text "`n"
                     , Util.LogFile, "UTF-8")
    }

    static OpenLog(*) {
        if (!FileExist(Util.LogFile))
            FileAppend("", Util.LogFile, "UTF-8")
        Run('notepad.exe "' Util.LogFile '"')
    }

    ; 原 FillText：走剪贴板粘贴，避免长文本逐字发送卡顿
    ; 顺序修正：先写入剪贴板，再 ClipWait（原版在写入前等，等于没等）
    static Paste(text) {
        old := ClipboardAll()
        A_Clipboard := text
        if (!ClipWait(2)) {
            A_Clipboard := old
            Util.Tip("✘ 剪贴板写入超时", 2000)
            return
        }
        Send "^v"

        ; 只在期间没有新的粘贴发生时还原，避免踩掉新的复制内容
        ; 注意：不能写 Util.Restore.Bind(old, token) —— Bind 的第一个参数会被
        ; 填进静态方法的隐性 this，剩下 token 就缺参了（实测 "Missing a required parameter: token"）。
        ; 也不能在闭包里引用 Util.Token：那是"晚求值"，真正执行时 Token 可能已经变了。
        ; 所以先取值存本地，再让闭包捕获它。
        Util.Token += 1
        tk := Util.Token
        SetTimer((*) => Util.Restore(old, tk), -250)
    }

    static Restore(old, token) {
        if (token = Util.Token)
            A_Clipboard := old
    }
}
