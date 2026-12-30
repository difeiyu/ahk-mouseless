; ============================================================
; lib/Util.ahk —— 提示 / 日志 / 剪贴板粘贴 / 按键注入
; ============================================================

class Util {
    static Token := 0
    static ClipSeqHook := 0
    static ClipWriteHook := 0
    static RestoreError := {Count: 0, Message: "", LoggedAt: 0, Interval: 5000}
    static Debug := false             ; 排障开关：打开后 SendEx 的每次发送都写进 ahk.log
    static LogFile := A_ScriptDir "\ahk.log"
    static LogQueue := []             ; 待落盘日志行（A1：磁盘 IO 移出输入热路径）
    static LogTimerOn := false
    static LogFlushFn := (*) => Util.FlushLog()
    static SourceFile := A_LineFile
    static RootDir := ""
    static LevelName := "INFO"
    static MinLevel := 20
    static LevelRank := Map("DEBUG", 10, "INFO", 20, "WARN", 30, "ERROR", 40)

    ; [General] TipsEnabled=0 时只保留日志，不弹屏幕 ToolTip。
    ; ms=0 的“清除当前提示”请求始终放行，避免关闭开关后旧提示无法主动清除。
    static TipsEnabled := true
    static TipShownCount := 0
    static TipSuppressedCount := 0
    static TipTimer := 0

    ; 短暂提示；ms=0 表示立刻清除。新提示会取消上一条的清除定时器，
    ; 否则旧长提示的定时器可能提前清掉后续短/长提示。
    static Tip(text, ms := 1500) {
        if (ms <= 0) {
            try ToolTip()
            if (IsObject(Util.TipTimer))
                Util.TipTimer.Cancel()
            return
        }
        if (!Util.TipsEnabled) {
            Util.TipSuppressedCount += 1
            return
        }
        Util.TipShownCount += 1
        ToolTip(text)
        if (!IsObject(Util.TipTimer))
            Util.TipTimer := OneShotTimer((*) => ToolTip(), "Util tip clear")
        Util.TipTimer.Arm(ms)
    }

    ; 日志先入队，120ms 内攒一批再写盘；热键 / 模式切换线程不被 FileAppend 卡住。
    ; 自检（DryRun）下同步写，保持测试可观察。
    ;
    ; T12：统一为 “时间 [等级] [相对文件:行 函数] 正文”。level 可显式传
    ; DEBUG/INFO/WARN/ERROR；不传时只根据少量高置信关键词归类，避免把所有
    ; 历史调用点一次性大改。调用位置从 Error.Stack 的第一帧非 Util.ahk 解析。
    static Log(text, level := "") {
        lv := Util.ResolveLevel(text, level)
        if (!Util.LevelRank.Has(lv) || Util.LevelRank[lv] < Util.MinLevel)
            return

        source := Util.CallerInfo()
        stamp := FormatTime(A_Now, "yyyy-MM-dd HH:mm:ss")
        body := Util.IndentLogText(text)
        line := stamp " [" lv "] [" source "] " body "`n"

        if (App.DryRun) {
            Util.AppendText(Util.LogFile, line)
            return
        }
        Util.LogQueue.Push(line)
        if (!Util.LogTimerOn) {
            Util.LogTimerOn := true
            SetTimer(Util.LogFlushFn, -120)
        }
    }

    ; 注意：不能命名为 Debug/Error：Debug 是既有布尔开关，Error 也容易与内置异常类混淆。
    static LogDebug(text) => Util.Log(text, "DEBUG")
    static LogInfo(text)  => Util.Log(text, "INFO")
    static LogWarn(text)  => Util.Log(text, "WARN")
    static LogError(text) => Util.Log(text, "ERROR")

    ; 高频定时器共用的异常计数/限流状态：{Count, Message, LoggedAt, Interval}。
    ; 只负责记录，不决定是否停止定时器或退出业务模式；记录器自身也不能反向抛出。
    static TimerErrorText(e) {
        try {
            if (IsObject(e)) {
                msg := e.HasProp("Message") ? e.Message : ""
                file := e.HasProp("File") ? e.File : ""
                line := e.HasProp("Line") ? e.Line : ""
                if (msg = "")
                    msg := "<non-error exception object>"
                if (file != "")
                    msg .= " @" file ":" line
                return msg
            }
            return String(e)
        } catch {
            return "<unreadable timer exception>"
        }
    }

    static RecordTimerError(state, label, e) {
        try {
            state.Count += 1
            now := A_TickCount
            msg := Util.TimerErrorText(e)
            interval := state.HasProp("Interval") ? state.Interval : 5000
            if (msg != state.Message || now - state.LoggedAt >= interval) {
                state.Message := msg
                state.LoggedAt := now
                Util.LogError(label "（第 " state.Count " 次）：" msg)
            }
            return state.Count
        } catch {
            return 0
        }
    }

    ; 可恢复旁路/清理步骤的统一异常边界：记录失败并返回 false，由调用方决定是否继续。
    ; 不负责重试、回滚或改变业务状态；记录器自身也不能反向抛出。
    static GuardCall(state, label, fn, args*) {
        try {
            fn.Call(args*)
            return true
        } catch as e {
            try Util.RecordTimerError(state, label, e)
            return false
        }
    }

    ; 周期定时器唯一调用边界：业务回调抛出的异常不得逃出 SetTimer 线程。
    ; 不负责停表/降级；是否继续调度由各业务模块按自身状态机决定。
    static GuardTimer(state, label, fn, args*) {
        return Util.GuardCall(state, label, fn, args*)
    }

    ; OnExit 回调专用：无论业务函数返回 true/false 还是抛异常，都必须向 AHK 返回 0。
    ; AHK v2 中 OnExit 回调返回非 0 会中止后续回调并可能取消 ExitApp/Reload。
    static ExitError := {Count: 0, Message: "", LoggedAt: 0, Interval: 5000}

    static GuardExit(state, label, fn, args*) {
        Util.GuardCall(state, label, fn, args*)
        return 0
    }

    ; 低频日志队列和高频诊断 trace 共用最底层 UTF-8 追加；任何 IO 失败都返回 false，
    ; 由调用方决定是否保留状态，绝不让日志写入异常阻断热键/拖拽主流程。
    static AppendText(path, text) {
        try {
            FileAppend(text, path, "UTF-8")
            return true
        }
        return false
    }

    ; 门控诊断文件（fire/drag/mouse/gui trace）的统一入口。fileName 位于 logs/。
    static WriteTrace(fileName, text) {
        try {
            path := Paths.Log(fileName)
            return Util.AppendText(path, text)
        }
        return false
    }

    static SetLogLevel(name) {
        lv := StrUpper(Trim(name))
        if (lv = "WARNING")
            lv := "WARN"
        if (!Util.LevelRank.Has(lv))
            return false
        Util.LevelName := lv
        Util.MinLevel := Util.LevelRank[lv]
        return true
    }

    static ResolveLevel(text, requested := "") {
        if (requested != "") {
            lv := StrUpper(Trim(requested))
            if (lv = "WARNING")
                lv := "WARN"
            if (Util.LevelRank.Has(lv))
                return lv
        }

        ; 已处理的降级优先于“失败”字样：例如“FFI 失败，回退 AHK”是 WARN，
        ; 而不是未恢复的 ERROR。
        if (RegExMatch(text, "i)(降级|回退|fallback|disabled|已禁用)"))
            return "WARN"
        if (RegExMatch(text, "i)(警告|注意|warn|caution)"))
            return "WARN"
        if (RegExMatch(text, "i)(失败|错误|异常|崩溃|无法|超时|拒绝|invalid|error|failed|exception|crash)"))
            return "ERROR"
        return "INFO"
    }

    static IndentLogText(text) {
        parts := StrSplit(text, "`n", "`r")
        if (parts.Length <= 1)
            return text
        out := RTrim(parts[1], "`r")
        loop parts.Length - 1 {
            line := RTrim(parts[A_Index + 1], "`r")
            out .= "`n        | " line
        }
        return out
    }

    static RepoRoot() {
        if (Util.RootDir != "")
            return Util.RootDir
        dir := ""
        try SplitPath(Util.SourceFile, , &dir)
        p := dir = "" ? 0 : InStr(dir, "\", , -1)
        Util.RootDir := p ? SubStr(dir, 1, p - 1) : dir
        return Util.RootDir
    }

    static ShortSourcePath(path) {
        if (path = "")
            return "<unknown>"
        root := Util.RepoRoot()
        if (root != "" && InStr(StrLower(path), StrLower(root)) = 1) {
            rel := SubStr(path, StrLen(root) + 2)
            return StrReplace(rel, "\", "/")
        }
        return StrReplace(path, "\", "/")
    }

    ; AHK v2 栈帧形如：
    ;   D:\path\File.ahk (12) : [ClassName.Method] Throw ...
    ; 路径可能包含括号，因此用贪婪路径匹配最后一个 “(数字) : [函数]”。
    static ParseCaller(stack, ownFile := "") {
        ownKey := StrLower(Trim(ownFile))
        for raw in StrSplit(stack, "`n", "`r") {
            line := Trim(raw)
            if (!RegExMatch(line, "^(.*)\((\d+)\)\s*:\s*\[([^\]]*)\]", &m))
                continue
            file := Trim(m[1])
            if (ownKey != "" && StrLower(file) = ownKey)
                continue
            return {File: file, Line: m[2], Func: Trim(m[3])}
        }
        return ""
    }

    static CallerInfo() {
        stack := ""
        try {
            try throw Error("log-caller")
            catch as e
                stack := e.Stack
        }
        frame := Util.ParseCaller(stack, Util.SourceFile)
        if (!IsObject(frame))
            return "<unknown>"
        src := Util.ShortSourcePath(frame.File) ":" frame.Line
        if (frame.Func != "")
            src .= " " frame.Func
        return src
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
        Util.AppendText(Util.LogFile, text)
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
        seq := Util.ClipboardSequence()
        SetTimer((*) => Util.Restore(old, tk, seq), -250)
    }

    static ClipboardSequence() {
        if (IsObject(Util.ClipSeqHook))
            return Util.ClipSeqHook.Call()
        try
            return DllCall("GetClipboardSequenceNumber", "UInt")
        catch
            return 0
    }

    ; token 防止连续 Paste 的旧恢复覆盖新粘贴链路；剪贴板序列号防止
    ; 用户在 250ms 内手动复制的新内容被旧备份静默覆盖。
    static CanRestore(token, seq := 0) {
        if (token != Util.Token)
            return false
        if (seq != 0 && seq != Util.ClipboardSequence())
            return false
        return true
    }

    static Restore(old, token, seq := 0) {
        if (!Util.CanRestore(token, seq))
            return false
        return Util.GuardCall(Util.RestoreError
            , "延迟恢复剪贴板失败", (*) => Util.WriteClipboard(old))
    }

    ; 单独抽出剪贴板写入点：生产走 AHK 剪贴板，离线测试可注入占用/无效数据异常，
    ; 避免为了测异常而真实清空或覆盖测试进程剪贴板。
    static WriteClipboard(value) {
        if (IsObject(Util.ClipWriteHook))
            return Util.ClipWriteHook.Call(value)
        A_Clipboard := value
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
                    Util.LogWarn("SendEx: spec 缺右花括号：" spec)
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
                Util.LogWarn("SendEx: 不认识的键 " name)
                continue
            }
            Util.Chord(mods, vk, gap)
        }
        if (Util.Debug)
            Util.LogDebug("SendEx: " spec "（gap " gap "ms）")
    }
}
