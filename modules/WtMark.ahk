#Requires AutoHotkey v2.0

; ============================================================
; WtMark —— Windows Terminal 的轻量 mark / wt_visual 桥接
;
; T7 第二版（2026-12-28）：
;   * 不再维护合成 RShift 租约，避免长按/切窗/强杀后的 Shift 生命周期问题。
;   * 只围绕 base / normal 两个宿主模式：进入 WT normal 时用 Ctrl+Shift+M
;     打开 WT 自带 mark；主动退回 base 时再发一次同一快捷键关闭。
;   * v/V 由 Vim 重载到独立的 wt_visual 模式；该模式只提供最基础的
;     hjkl 扩展选择、数字 count、y 复制、Esc 折叠回 normal。
;
; 这里发送的是“每次移动自带 Shift”的离散按键，不长期按住 Shift；
; 因此不存在需要在异常退出时补抬 RShift 的问题。
; ============================================================

class WtMark {
    static Enabled := true
    static VisualKeysEnabled := true
    static Exe := "WindowsTerminal.exe"
    static Key := "^+m"
    static VisualMode := "wt_visual"

    ; WT mark 开关状态只按根窗口记录；Armed=true 表示本模块最近一次发送过打开序列。
    static Armed := false
    static Hwnd := 0
    static VisualHwnd := 0
    static CountText := ""
    static Binds := 0

    ; 离线测试接缝：生产路径全部走真实窗口/SendInput/Sleep。
    static Sender := 0
    static ForegroundReader := 0
    static RootReader := 0
    static WindowChecker := 0
    static IdentityReader := 0
    static Waiter := 0

    static Declare() {
        WtMark.Enabled := Config.Bool("Vim", "MarkMode", 1)
        WtMark.Exe := Config.Get("Vim", "MarkModeExe", "WindowsTerminal.exe")
        WtMark.Key := Config.Get("Vim", "MarkModeKey", "^+m")
        ; 旧配置名 MarkRShift 保留为“是否接管 WT visual 按键”的回滚开关；
        ; 新实现已经不再注入/持有 RShift。
        WtMark.VisualKeysEnabled := Config.Bool("Vim", "MarkVisualKeys"
            , Config.Bool("Vim", "MarkRShift", 1))

        WtMark.RegisterMode()
        WtMark.RegisterKeys()

        ; Vim 只依赖可选传输层的 Begin(kind)；进入 wt_visual 后由本模块自己的 KB 接管。
        try Vim.MarkTransport := WtMark

        ; T7.A 示例：如果确认 WT 中不需要这些全局模式，可在本模块 Declare 中打开：
        Modes.DisableFor(WtMark.Exe, ["mouse", "hint", "visual"])
        ; 若连通用 visual 也禁止，可加入 "visual"；wt_visual 是独立自定义模式，不受影响。
    }

    static RegisterMode() {
        Modes.Allow(WtMark.VisualMode)
        Modes.Keep(WtMark.VisualMode, false)

        Modes.On("normal").Enter((c) => WtMark.OnNormalEnter(c))
        Modes.On("base").Enter((c) => WtMark.OnBaseEnter(c))
        Modes.On(WtMark.VisualMode).Leave((c) => WtMark.OnVisualLeave(c))
    }

    static KeyTable() {
        ; KB.Bind 只枚举普通对象的 OwnProps；AHK v2 普通对象不能用 obj[dynamicName]
        ; 这种 Map 下标写法动态加属性，必须 SetOwnProp。
        keys := {
            h: {key: "h", desc: "WT visual：向左扩展选择", fn: (*) => WtMark.Move("h")},
            j: {key: "j", desc: "WT visual：向下扩展选择", fn: (*) => WtMark.Move("j")},
            k: {key: "k", desc: "WT visual：向上扩展选择", fn: (*) => WtMark.Move("k")},
            l: {key: "l", desc: "WT visual：向右扩展选择", fn: (*) => WtMark.Move("l")},
            y: {key: "y", desc: "WT visual：Enter 复制并回 normal", fn: (*) => WtMark.Yank()},
            cancel: {key: "Esc", desc: "WT visual：折叠选区并回 normal", fn: (*) => WtMark.Cancel()}
        }

        loop 9 {
            digit := A_Index
            keys.DefineProp("count" digit, {Value: {
                key: String(digit),
                desc: "WT visual：count 前缀 " digit,
                fn: (*) => WtMark.PressDigit(digit)
            }})
        }
        keys.DefineProp("count0", {Value: {
            key: "0",
            desc: "WT visual：count 前缀 0",
            fn: (*) => WtMark.PressDigit(0)
        }})
        return keys
    }

    static RegisterKeys() {
        keys := WtMark.KeyTable()

        WtMark.Binds := KB.Bind("wtmark.visual", {
            mode: WtMark.VisualMode,
            app: WtMark.Exe
        }, keys)
    }

    ; ---------- 窗口判定 / IO 接缝 ----------

    static Foreground() {
        if (WtMark.ForegroundReader)
            return WtMark.ForegroundReader.Call()
        try return WinExist("A")
        return 0
    }

    static Root(hwnd := 0) {
        if (!hwnd)
            hwnd := WtMark.Foreground()
        if (!hwnd)
            return 0
        if (WtMark.RootReader)
            return WtMark.RootReader.Call(hwnd)
        try return Modes.Root(hwnd)
        return hwnd
    }

    static IsWt(hwnd) {
        if (!WtMark.Enabled || !hwnd)
            return false
        if (WtMark.WindowChecker)
            return !!WtMark.WindowChecker.Call(hwnd)
        try return AppMatcher.Hit(WtMark.Exe, hwnd)
        return false
    }

    static PolicyTarget(root) {
        if (WtMark.IdentityReader)
            return WtMark.IdentityReader.Call(root)
        return root
    }

    static ForegroundRoot() => WtMark.Root(WtMark.Foreground())

    static Send(keys) {
        if (WtMark.Sender)
            return WtMark.Sender.Call(keys)
        if (App.DryRun)
            return 0
        try SendInput(keys)
        catch as e
            Util.LogWarn("WtMark 发送按键失败：" e.Message)
    }

    static Wait(ms) {
        if (WtMark.Waiter)
            return WtMark.Waiter.Call(ms)
        if (App.DryRun)
            return 0
        Sleep(ms)
    }

    ; ---------- normal <-> WT mark 开关 ----------

    static OnNormalEnter(c := 0) {
        if (!WtMark.Enabled)
            return false
        h := Modes.Field(c, "hwnd")
        if (!h)
            h := WtMark.ForegroundRoot()
        return WtMark.Arm(h, "normal-enter")
    }

    static OnBaseEnter(c := 0) {
        if (!WtMark.Armed)
            return false
        reason := Modes.Field(c, "reason")
        ; 切焦时不能把 Ctrl+Shift+M 发给新窗口；旧 WT 的 mark 状态保留到下次回到该窗口。
        if (reason = "focus") {
            WtMark.Armed := false
            WtMark.Hwnd := 0
            return true
        }
        return WtMark.Disarm("base-enter")
    }

    static Arm(hwnd := 0, reason := "arm") {
        if (!WtMark.Enabled)
            return false
        root := WtMark.Root(hwnd)
        if (!WtMark.IsWt(root))
            return false
        if (WtMark.Armed && WtMark.Hwnd = root)
            return false

        WtMark.Hwnd := root
        WtMark.Armed := true
        WtMark.Send(WtMark.Key)
        try Util.LogDebug("WtMark 打开 WT mark：" reason " hwnd=" root)
        return true
    }

    static Disarm(reason := "disarm") {
        if (!WtMark.Armed)
            return false
        oldHwnd := WtMark.Hwnd
        fgRoot := WtMark.ForegroundRoot()

        ; 只有目标 WT 仍在前台时才发送 toggle，避免热键落入其他应用。
        if (oldHwnd && fgRoot = oldHwnd && WtMark.IsWt(oldHwnd))
            WtMark.Send(WtMark.Key)

        WtMark.Armed := false
        WtMark.Hwnd := 0
        try Util.LogDebug("WtMark 关闭 WT mark：" reason " hwnd=" oldHwnd)
        return true
    }

    static OnDestroy(c := 0) {
        ; 窗口销毁事件会带 ctx；当前 WT 状态只有一个根窗口，直接清空即可。
        WtMark.Armed := false
        WtMark.Hwnd := 0
        WtMark.VisualHwnd := 0
        WtMark.ClearCount()
    }

    ; ---------- wt_visual ----------

    ; Vim.MarkBegin 的入口。kind="char" | "line"。
    static Begin(kind := "char") {
        if (!WtMark.Enabled || !WtMark.VisualKeysEnabled)
            return false
        if (Modes.Current != "normal")
            return false

        root := WtMark.ForegroundRoot()
        if (!WtMark.IsWt(root))
            return false
        if (!Modes.CanEnter(WtMark.VisualMode, WtMark.PolicyTarget(root)))
            return false

        WtMark.VisualHwnd := root
        WtMark.ClearCount()

        ; V 是行选近似：先到行首，再 Shift+End。WT 按终端逻辑行处理，
        ; 自动换行的视觉行与真实换行语义仍可能不同。
        if (kind = "line") {
            WtMark.Send("{Home}")
            WtMark.Send("+{End}")
        }

        if (!Modes.To(WtMark.VisualMode, "vim-" kind)) {
            WtMark.VisualHwnd := 0
            return false
        }
        try ModeBar.Show(WtMark.VisualMode)
        return true
    }

    static OwnsVisual() {
        if (Modes.Current != WtMark.VisualMode || !WtMark.VisualHwnd)
            return false
        return WtMark.ForegroundRoot() = WtMark.VisualHwnd
            && WtMark.IsWt(WtMark.VisualHwnd)
    }

    static PressDigit(digit) {
        if (StrLen(WtMark.CountText) >= 4)
            return
        WtMark.CountText .= String(digit)
    }

    static TakeCount() {
        n := WtMark.CountText = "" ? 1 : Integer(WtMark.CountText)
        WtMark.ClearCount()
        return Max(1, n)
    }

    static ClearCount() {
        WtMark.CountText := ""
    }

    static Move(direction) {
        if (!WtMark.OwnsVisual())
            return false

        keyMap := Map(
            "h", "{Left}",
            "j", "{Down}",
            "k", "{Up}",
            "l", "{Right}"
        )
        if (!keyMap.Has(direction))
            return false

        spec := keyMap[direction]
        count := WtMark.TakeCount()
        loop count
            WtMark.Send("{Blind}+" spec)
        return true
    }

    static Yank() {
        if (!WtMark.OwnsVisual())
            return false

        hwnd := WtMark.VisualHwnd
        WtMark.ClearCount()

        ; WT mark 中 Enter 复制选区；复制后 WT 可能退出 mark，稍等再补一次打开序列，
        ; 使脚本 normal 阶段与 WT mark 状态保持一致。
        WtMark.Send("{Enter}")
        WtMark.ExitToNormal("wt-yank")
        WtMark.Wait(60)

        WtMark.Hwnd := hwnd
        WtMark.Armed := true
        WtMark.Send(WtMark.Key)
        return true
    }

    static Cancel() {
        if (!WtMark.OwnsVisual())
            return false

        WtMark.ClearCount()
        ; 不带 Shift 的方向键会折叠 WT 选区；不主动切换 WT mark 开关。
        WtMark.Send("{Blind}{Right}")
        WtMark.ExitToNormal("wt-esc")
        return true
    }

    static ExitToNormal(reason) {
        if (Modes.Current = WtMark.VisualMode)
            Modes.To("normal", reason)
        try ModeBar.Show("normal")
    }

    static OnVisualLeave(c := 0) {
        WtMark.VisualHwnd := 0
        WtMark.ClearCount()
    }
}

Modules.Register(WtMark)
