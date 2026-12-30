; ============================================================
; PowerToys「速览」（Peek）
;
; T8：这是用户自定义窗口适配，不再单独占用 modules/powertoys-peek.ahk。
; 默认用 exe + class 精确匹配：PowerToys.Peek.UI.exe 同进程还有媒体控制、
; IME 等多个顶层窗口，只按 exe 会误伤。规则可在 match.ini 用 peek 覆盖。
; ============================================================
class Peek {
    static Binds := 0

    static DefaultRule => "exe:PowerToys.Peek.UI.exe&class:WinUIDesktopWin32WindowClass"
    static Rule() => MatchRules.Get("peek", Peek.DefaultRule)

    static Declare() {
        if (!Config.Bool("Peek", "Enabled", 1))
            return
        rule := Peek.Rule()
        Peek.Binds := KB.Bind("peek", {app: rule}, {
            close:      {key: "Esc", desc: "速览：关闭", fn: (*) => Peek.Close()},
            quit:       {key: "q",   desc: "速览：关闭（q）", fn: (*) => Peek.Close()},
            scrollDown: {key: "j",   desc: "速览：向下滚动", fn: (*) => Send("{Down}")},
            scrollUp:   {key: "k",   desc: "速览：向上滚动", fn: (*) => Send("{Up}")},
        })
        try Util.Log("Peek 匹配规则=" rule)
    }

    static Close(*) {
        Send("{Esc}")
    }
}

class Custom {

    static Declare() {
        Custom.Binds := KB.Bind("Custom", {}, {
            ;save_clip: {key: "#!s", desc: "#!s 保存剪贴版里的图片", fn: (*) => Custom.SaveClip()},
            english: {key: "*Esc", desc: "Esc + 当前窗口输入法切英文", fn: (*) => Custom.EscThenEnglish()},
        })
    }

    static SaveClip() {
        ps1 := Paths.Bin("clipboard-to-png.ps1")
        code := RunWait('pwsh.exe -NoProfile -STA -ExecutionPolicy Bypass -File "' ps1 '"', , "Hide")
        if (code = 0) {
            Util.Tip("截图已保存")
            Util.LogInfo("Custom.SaveClip：截图已保存")
            return true
        }
        Util.Tip("保存失败")
        Util.LogWarn("Custom.SaveClip：保存失败，退出码=" code)
        return false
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


; Clipvim 已迁移到独立模块 modules/Clipvim.ahk：
; Win+V 剪贴板历史不切换传统前台，旧 explorer/ApplicationFrameWindow 谓词不成立。

; 截图浮层事件模块：
;   1. focus 时立即登记会话，并延迟进入 Mouse 模式；
;   2. blur 但浮层仍可见时不把它当结束（ZoomIt 覆盖层可能不持有前台）；
    ;   3. hide/destroy 或 blur 后窗口已消失时进入结束轮询；
    ;   4. 只有本次会话后出现“新的位图剪贴板序号”才保存，取消时不吃旧图；
;   5. 同一 HWND 的重复结束事件去抖，成功保存一次后删除会话。
;
; 不声明快捷键，不使用 KB.Bind()。
; ============================================================

class ClipCapture {
    static Targets := Map()

    static Rules := [
        { exe: "ScreenClippingHost.exe", class: "Windows.UI.Core.CoreWindow"},
        { exe: "PowerToys.ZoomIt.exe", class: "ZoomitClass"}
    ]

    ; hide/destroy 是明确的浮层结束信号；blur 对非前台覆盖层可能只是前台抖动。
    static TerminalEvents := ["hide", "destroy"]

    static BlurGraceMs := 300
    static WatchIntervalMs := 400
    static PollIntervalMs := 200
    static ImageWaitMs := 2000

    ; 离线测试缝：返回值为对象时替代真实时钟/剪贴板/保存/定时器/窗口/Mouse。
    static NowHook := 0
    static SeqHook := 0
    static ImageHook := 0
    static SaveHook := 0
    static TimerHook := 0
    static AliveHook := 0
    static MouseEnterHook := 0

    static Now() {
        if IsObject(ClipCapture.NowHook)
            return ClipCapture.NowHook.Call()
        return A_TickCount
    }

    static ClipSeq() {
        if IsObject(ClipCapture.SeqHook)
            return ClipCapture.SeqHook.Call()
        return DllCall("GetClipboardSequenceNumber", "UInt")
    }

    static HasImage() {
        if IsObject(ClipCapture.ImageHook)
            return ClipCapture.ImageHook.Call()
        ; CF_BITMAP=2，CF_DIB=8。只判断格式可用，不在这里取图/落盘。
        return DllCall("IsClipboardFormatAvailable", "UInt", 8)
            || DllCall("IsClipboardFormatAvailable", "UInt", 2)
    }

    static SaveImage() {
        if IsObject(ClipCapture.SaveHook)
            return ClipCapture.SaveHook.Call()
        return Custom.SaveClip()
    }

    static IsAlive(hwnd) {
        if IsObject(ClipCapture.AliveHook)
            return ClipCapture.AliveHook.Call(hwnd)
        if (!hwnd || !WinExist("ahk_id " hwnd))
            return false
        if (!DllCall("IsWindowVisible", "Ptr", hwnd))
            return false
        ; UWP 截图浮层关闭时可能仍保留 HWND/WS_VISIBLE，但被 DWM cloak。
        ; DWMWA_CLOAKED=14；非 0 表示 Shell/DWM/继承隐藏，不能当成仍在截图。
        q := ClipCapture.DwmQueryCloaked(hwnd)
        return !(q.hr = 0 && q.cloak > 0)
    }

    static DwmQueryCloaked(hwnd) {
        try {
            cloak := 0
            hr := DllCall("Dwmapi\DwmGetWindowAttribute", "Ptr", hwnd, "UInt", 14
                , "UInt*", cloak, "UInt", 4, "Ptr", 0, "Int")
            return {hr: hr, cloak: cloak}
        } catch as err {
            ; DWM 查询失败时按“未知但未确认隐藏”处理，避免误结束截图会话。
            return {hr: -1, cloak: 0, error: err.Message}
        }
    }

    static Schedule(kind, hwnd, delayMs) {
        if IsObject(ClipCapture.TimerHook)
            return ClipCapture.TimerHook.Call(kind, hwnd, delayMs)
        if (kind = "mouse")
            fn := (*) => ClipCapture.EnterMouse(hwnd)
        else if (kind = "blur-check")
            fn := (*) => ClipCapture.RecheckBlur(hwnd)
        else if (kind = "watch")
            fn := (*) => ClipCapture.WatchSurface(hwnd)
        else
            fn := (*) => ClipCapture.PollFinish(hwnd)
        SetTimer(fn, -delayMs)
        return fn
    }

    static Declare() {
        for rule in ClipCapture.Rules {
            Events.Bind("focus", rule, (e) => ClipCapture.OnFocus(e))
            Events.Bind("blur", rule, (e) => ClipCapture.OnBlur(e))
            for eventName in ClipCapture.TerminalEvents
                ClipCapture.BindTerminal(eventName, rule)
        }
        Util.LogInfo("ClipCapture：截图浮层 focus/blur/hide/destroy 订阅完成")
    }

    ; 每个事件名需要独立的闭包参数；循环里直接捕获 eventName 会被最后一次循环覆盖。
    static BindTerminal(eventName, rule) {
        Events.Bind(eventName, rule, (e) => ClipCapture.OnTerminal(e, eventName))
    }

    static Session(hwnd) {
        if (hwnd && ClipCapture.Targets.Has(hwnd))
            return ClipCapture.Targets[hwnd]
        return 0
    }

    static Begin(hwnd, startSeq, now) {
        old := ClipCapture.Session(hwnd)
        if (old && !old.done) {
            old.startSeq := startSeq
            old.openedAt := now
            old.closeAt := 0
            old.saveFailed := false
            old.terminalEvent := ""
            old.pollArmed := false
            old.blurArmed := false
            old.watchArmed := false
            return old
        }
        s := {
            startSeq: startSeq,
            openedAt: now,
            closeAt: 0,
            terminalEvent: "",
            saved: false,
            done: false,
            saveFailed: false,
            pollArmed: false,
            blurArmed: false,
            watchArmed: false
        }
        ClipCapture.Targets[hwnd] := s
        return s
    }

    static OnFocus(e) {
        hwnd := ClipCapture.EventHwnd(e)
        if (!hwnd)
            return
        now := ClipCapture.Now()
        seq := ClipCapture.ClipSeq()
        ClipCapture.Begin(hwnd, seq, now)
        info := ClipCapture.EventInfo(e)
        Util.LogInfo("ClipCapture：focus 登记截图会话 hwnd=" hwnd " seq=" seq
            " exe=" info.name " class=" info.class)
        ClipCapture.Schedule("mouse", hwnd, 1)
        ClipCapture.ArmWatch(hwnd)
    }

    static EventInfo(e) {
        if (IsObject(e) && e.HasProp("info") && IsObject(e.info))
            return e.info
        if (IsObject(e) && Type(e) = "Map" && e.Has("info") && IsObject(e["info"]))
            return e["info"]
        return {name: "", class: ""}
    }

    static ArmWatch(hwnd) {
        s := ClipCapture.Session(hwnd)
        if (!s || s.done || s.closeAt || s.watchArmed)
            return
        s.watchArmed := true
        ClipCapture.Schedule("watch", hwnd, ClipCapture.WatchIntervalMs)
    }

    static WatchSurface(hwnd) {
        s := ClipCapture.Session(hwnd)
        if (!s || s.done || s.closeAt)
            return "closed"
        s.watchArmed := false
        if (ClipCapture.IsAlive(hwnd)) {
            ClipCapture.ArmWatch(hwnd)
            return "present"
        }
        ClipCapture.MarkClose(hwnd, "watch-hidden")
        return "gone"
    }

    static EventHwnd(e) {
        if (IsObject(e) && e.HasProp("hwnd"))
            return e.hwnd
        if (IsObject(e) && Type(e) = "Map" && e.Has("hwnd"))
            return e["hwnd"]
        return 0
    }

    static EnterMouse(hwnd) {
        s := ClipCapture.Session(hwnd)
        if (!s || s.done || s.closeAt) {
            Util.LogDebug("ClipCapture：跳过进入鼠标模式 hwnd=" hwnd "（会话已结束）")
            return false
        }
        if (!ClipCapture.IsAlive(hwnd)) {
            Util.LogInfo("ClipCapture：跳过进入鼠标模式 hwnd=" hwnd "（窗口不可见或已销毁）")
            return false
        }
        if (Modes.Current = "mouse")
            return true
        if IsObject(ClipCapture.MouseEnterHook)
            return ClipCapture.MouseEnterHook.Call(hwnd)
        Mouse.Enter()
        Util.LogInfo("ClipCapture：进入 Mouse 模式 hwnd=" hwnd)
        return true
    }

    static OnBlur(e) {
        hwnd := ClipCapture.EventHwnd(e)
        s := ClipCapture.Session(hwnd)
        if (!s || s.done)
            return
        if (!ClipCapture.IsAlive(hwnd)) {
            ClipCapture.MarkClose(hwnd, "blur-hidden")
            return
        }
        if (s.blurArmed)
            return
        s.blurArmed := true
        Util.LogInfo("ClipCapture：浮层失焦但仍可见，保留会话并延迟复核 hwnd=" hwnd)
        ClipCapture.Schedule("blur-check", hwnd, ClipCapture.BlurGraceMs)
    }

    static RecheckBlur(hwnd) {
        s := ClipCapture.Session(hwnd)
        if (!s || s.done || s.closeAt)
            return "closed"
        s.blurArmed := false
        if (!ClipCapture.IsAlive(hwnd)) {
            ClipCapture.MarkClose(hwnd, "blur-timeout-hidden")
            return "closed"
        }
        ; ZoomIt 覆盖层可能把前台让给原窗口，但截图会话仍在；不要因一次前台抖动退出接管。
        if (Modes.Current != "mouse")
            ClipCapture.EnterMouse(hwnd)
        return "alive"
    }

    static OnTerminal(e, eventName) {
        hwnd := ClipCapture.EventHwnd(e)
        if (!hwnd || !ClipCapture.Targets.Has(hwnd)) {
            Util.LogDebug("ClipCapture：" eventName " 未匹配活动会话 hwnd=" hwnd)
            return
        }
        ClipCapture.MarkClose(hwnd, eventName)
    }

    static MarkClose(hwnd, eventName) {
        s := ClipCapture.Session(hwnd)
        if (!s || s.done)
            return
        if (!s.closeAt) {
            s.closeAt := ClipCapture.Now()
            s.terminalEvent := eventName
            Util.LogInfo("ClipCapture：结束信号 " eventName " hwnd=" hwnd "，等待剪贴板位图")
        }
        if (!s.pollArmed) {
            s.pollArmed := true
            ClipCapture.Schedule("poll", hwnd, ClipCapture.PollIntervalMs)
        }
    }

    ; 纯决策：
    ;   open    尚未收到结束信号；
    ;   save    本次会话后剪贴板序号增长且当前能看到位图；
    ;   wait    结束后给位图异步提交/保存失败重试留时间；
    ;   timeout 超时仍无新位图，按取消或未复制处理，不能保存旧图。
    static Decide(s, seq, hasImage, now) {
        if (!s || s.done || s.saved)
            return "done"
        if (!s.closeAt)
            return "open"
        elapsed := now - s.closeAt
        if (seq > s.startSeq && hasImage && elapsed <= ClipCapture.ImageWaitMs)
            return "save"
        if (elapsed < ClipCapture.ImageWaitMs)
            return "wait"
        return "timeout"
    }

    static PollFinish(hwnd) {
        s := ClipCapture.Session(hwnd)
        if (!s || s.done)
            return "missing"

        s.pollArmed := false
        now := ClipCapture.Now()
        seq := ClipCapture.ClipSeq()
        hasImage := ClipCapture.HasImage()
        action := ClipCapture.Decide(s, seq, hasImage, now)

        if (action = "open")
            return "open"
        if (action = "done")
            return "done"

        if (action = "save") {
            ok := false
            try ok := ClipCapture.SaveImage()
            catch as err {
                s.saveFailed := true
                Util.LogError("ClipCapture：保存截图异常：" err.Message)
            }
            if (ok) {
                s.saved := true
                s.done := true
                ClipCapture.Targets.Delete(hwnd)
                Util.LogInfo("ClipCapture：截图会话完成并保存 hwnd=" hwnd)
                return "saved"
            }
            s.saveFailed := true
            if (now - s.closeAt < ClipCapture.ImageWaitMs) {
                s.pollArmed := true
                ClipCapture.Schedule("poll", hwnd, ClipCapture.PollIntervalMs)
                return "retry"
            }
        }

        if (action = "wait" || (action = "save" && now - s.closeAt < ClipCapture.ImageWaitMs)) {
            s.pollArmed := true
            ClipCapture.Schedule("poll", hwnd, ClipCapture.PollIntervalMs)
            return "waiting"
        }

        s.done := true
        ClipCapture.Targets.Delete(hwnd)
        if (action = "timeout")
            Util.LogInfo("ClipCapture：结束后未出现本次新位图，按取消/未复制处理 hwnd=" hwnd
                " startSeq=" s.startSeq " seq=" seq " image=" hasImage)
        else
            Util.LogWarn("ClipCapture：位图保存失败且超过等待窗口 hwnd=" hwnd)
        return action
    }
}

Modules.Register(Peek)
Modules.Register(Custom)
Modules.Register(ClipCapture)
