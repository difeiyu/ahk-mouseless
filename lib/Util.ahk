; ============================================================
; lib/Util.ahk —— 提示 / 日志 / 剪贴板粘贴 / 按键注入
; ============================================================

class Util {
    static Token := 0
    static Debug := false             ; 排障开关：打开后 SendEx 的每次发送都写进 ahk.log
    static LogFile := A_ScriptDir "\ahk.log"
    static LogQueue := []             ; 待落盘日志行（A1：磁盘 IO 移出输入热路径）
    static LogTimerOn := false
    static LogFlushFn := (*) => Util.FlushLog()

    ; 短暂提示；ms=0 表示立刻清除
    static Tip(text, ms := 1500) {
        if (ms <= 0) {
            ToolTip()
            return
        }
        ToolTip(text)
        SetTimer(() => ToolTip(), -ms)
    }

    ; 日志先入队，120ms 内攒一批再写盘；热键 / 模式切换线程不被 FileAppend 卡住。
    ; 自检（DryRun）下同步写，保持测试可观察。
    static Log(text) {
        line := FormatTime("yyyy-MM-dd HH:mm:ss") "  " text "`n"
        if (App.DryRun) {
            try FileAppend(line, Util.LogFile, "UTF-8")
            return
        }
        Util.LogQueue.Push(line)
        if (!Util.LogTimerOn) {
            Util.LogTimerOn := true
            SetTimer(Util.LogFlushFn, -120)
        }
    }

    static FlushLog(*) {
        Util.LogTimerOn := false
        if (!Util.LogQueue.Length)
            return
        q := Util.LogQueue
        Util.LogQueue := []
        text := ""
        for line in q
            text .= line
        try FileAppend(text, Util.LogFile, "UTF-8")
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

    ; ============================================================
    ; 按键注入：自己调 SendInput，一个事件一次调用，中间留真实间隔
    ;
    ; 为什么不用 AHK 的 Send —— 本机实测（v1.6.1）三条都踩过：
    ;   1) AHK 的 Send 结束时会把"它自己按下的修饰键"还原，所以
    ;        Send("{Shift down}") … Send("{End}") … Send("{Shift up}")
    ;      里 Shift 其实并没有一直按着，目标程序收到的是纯 End / 纯 M；
    ;   2) Send("&{…}") 一次性塞进队列的组合键，Windows Terminal（WinUI）
    ;      会把"同一毫秒按下又抬起"当成文本输入，Ctrl+Shift+M 不触发 mark 模式，
    ;      反而往 shell 里打进一个字母 M；
    ;   3) 中文输入法常驻时，同批次的 Shift 还会被当成中英切换吞掉，
    ;      Send("+{End}") 只移动光标、不建选区。
    ; 所以这里照 test\keys.ps1 验证过的方式发：每个键单独 SendInput，
    ; 修饰键先按（各隔 gap 毫秒）、主键按下→停 gap→抬起、修饰键反序抬起。
    ; ============================================================

    ; 修饰符字符 → 虚拟键
    static ModVK(c) {
        static m := Map("^", 0x11, "+", 0x10, "!", 0x12, "#", 0x5B)
        return m.Has(c) ? m[c] : 0
    }

    ; 键名 / 单字符 → 虚拟键
    static VK(name) {
        static m := Map(
            "LEFT", 0x25, "UP", 0x26, "RIGHT", 0x27, "DOWN", 0x28,
            "HOME", 0x24, "END", 0x23, "PGUP", 0x21, "PGDN", 0x22,
            "ENTER", 0x0D, "TAB", 0x09, "ESC", 0x1B, "SPACE", 0x20,
            "BACKSPACE", 0x08, "DELETE", 0x2E, "INSERT", 0x2D,
            "APPS", 0x5D, "DEAD", 0x00)
        if (m.Has(name))
            return m[name]
        if (StrLen(name) = 1) {
            v := Ord(StrUpper(name))
            if ((v >= 0x41 && v <= 0x5A) || (v >= 0x30 && v <= 0x39))   ; A-Z / 0-9
                return v
        }
        return 0
    }

    ; 单个键盘事件（up=true 为抬起）
    ;
    ; 实测（AHK v2.0.26 / x64）：
    ;   1) 主键（字母、方向键、Home/End…）只给 wVk、wScan=0 最通用；
    ;      给主键补扫描码反而有应用不认（键"发成功了但没效果"）。
    ;   2) 修饰键（Shift/Ctrl/Alt/Win）要带扫描码，否则部分 WinUI 应用
    ;      不把它当"按住了修饰键"。
    static _Key(vk, up := false) {
        static ISZ := (A_PtrSize = 8) ? 40 : 28
        static OFF := (A_PtrSize = 8) ? 8 : 4
        b := Buffer(ISZ, 0)
        NumPut("UInt", 1, b, 0)                          ; INPUT_KEYBOARD
        NumPut("UShort", vk, b, OFF)                     ; wVk
        NumPut("UShort", Util.ModScan(vk), b, OFF + 2)   ; wScan（只有修饰键需要）
        NumPut("UInt", up ? 0x0002 : 0, b, OFF + 4)      ; KEYEVENTF_KEYUP
        DllCall("SendInput", "UInt", 1, "Ptr", b, "Int", ISZ)
    }

    ; 修饰键的扫描码：不带这个，WinUI 应用认不出"按住了 Shift"
    static ModScan(vk) {
        static m := Map(0x10, 0x2A, 0x11, 0x1D, 0x12, 0x38, 0x5B, 0x5B, 0x5C, 0x5C)
        return m.Has(vk) ? m[vk] : 0
    }

    ; 一个组合：先按 mods（VK 数组），再按主键，最后反序松开
    static Chord(mods, vk, gap := 40) {
        n := mods.Length
        for m in mods {
            Util._Key(m)
            Sleep(gap)
        }
        Util._Key(vk)
        Sleep(gap)
        Util._Key(vk, true)
        Sleep(gap)
        i := n
        while (i >= 1) {
            Util._Key(mods[i], true)
            Sleep(gap)
            i -= 1
        }
    }

    ; spec 写法沿用 Send 的简写，可以串多段： "^+M" / "+{End}" / "^{Right}{Left}" / "{Enter}"
    ; 每段前面的修饰符只作用于紧随其后的那一个键。
    static SendEx(spec, gap := 40) {
        rest := spec
        while (rest != "") {
            mods := []
            while (rest != "" && InStr("^+!#", SubStr(rest, 1, 1))) {
                c := SubStr(rest, 1, 1)
                rest := SubStr(rest, 2)
                v := Util.ModVK(c)
                if (v)
                    mods.Push(v)
            }
            if (SubStr(rest, 1, 1) = "{") {
                p := InStr(rest, "}")
                if (!p) {
                    Util.Log("SendEx: spec 缺右花括号：" spec)
                    return
                }
                name := SubStr(rest, 2, p - 2)
                rest := SubStr(rest, p + 1)
            } else {
                name := SubStr(rest, 1, 1)
                rest := SubStr(rest, 2)
            }
            vk := Util.VK(StrUpper(name))
            if (!vk) {
                Util.Log("SendEx: 不认识的键 " name)
                continue
            }
            Util.Chord(mods, vk, gap)
        }
        if (Util.Debug)
            Util.Log("SendEx: " spec "（gap " gap "ms）")
    }
}
