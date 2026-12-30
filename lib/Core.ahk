; ============================================================
; lib/Core.ahk
;
;   Modes    当前模式（base / mouse）;   Apps     应用作用域（explorer）+ 排除名单（这些进程里脚本整体让位）
;   Guards   通用条件（只收窄，不参与冲突判定）
;   KB       唯一注册表：动作声明 → 校验 → 排序 → 注册 → 统计 → 错误兜底
;   Config   config.ini（只存与默认值不同的项）
;   Keys     keys.ini（动作 ID → 键，GUI 改这里）
;   Stats    stats.ini（动作 ID → 累计次数）
;   App      启动流程
;
; 三层结构：
;   动作层  KB.Action("explorer.next", "说明", 函数, {key:"j", app:"explorer"})
;   键位层  keys.ini 里一行：explorer.next=j
;   注册层  KB.Apply() 合并两者 → 算分 → 注册，键位表里没有的项用默认键
;
; 冲突判定（启动时静态完成，不靠书写顺序）：
;   优先级得分 = 模式(2) + 应用(1)
;   同键同分且可能同时成立  → 启动报错
;   同键不同分              → 分高者先注册（AHK 先匹配先赢）
; ============================================================

; v1.7.0：Util 提到 Core 的第一位 —— lib 里（Events/WinState/DragWin/Mouse…）到处要用
; Util.Log / Util.Tip，以前靠"宿主记得先 include Util"这条口头约定；一旦宿主漏了，
; #Warn All 会弹"局部变量 Util 可能未赋值"的警告框把脚本卡死（实测于 ws-probe）。
; AHK v2 对同一个文件的重复 #Include 只算一次，所以各入口里原来那行不用删。
#Include Paths.ahk
#Include SettingsStore.ahk
#Include IniText.ahk
#Include Util.ahk
#Include OneShotTimer.ahk
#Include ExitChain.ahk
#Include Keys.ahk
#Include Stats.ahk
#Include ShiftChord.ahk

; v1.7.0：窗口身份（WindowIdentity）+ 统一匹配器（AppMatcher）。
; 放在最前面：Events 的订阅过滤、热的 app 作用域、设置台的"为什么没命中"
; 全部走这一份实现（以前是 Events 一套 + Apps.Active 一套）。
#Include Match.ahk

; v1.7.0（T7）：用鼠标模式搬窗口。放到 Core 里带进来，模块不需要各自 include。
#Include DragWin.ahk

; v1.7.0（T5）：窗口关闭后恢复位置/大小/最大化/模式（winstate.ini）
#Include WinState.ahk

; v1.7.0（T3）：吞键总开关 + 吞键记录（swallow.ini）
#Include SwallowLog.ahk


; v1.4.5：鼠标模式的最低层吞键（WH_KEYBOARD_LL），所有测试都靠 Core 带进来
#Include KeyGuard.ahk

; v1.5：系统窗口/控件事件（SetWinEventHook）。模块想用"切窗口 / 窗口没了"这类信号
; 时直接用 Events.On(...)，不用自己写 SetTimer 轮询。
#Include Events.ahk

; A1：异步收尾调度（Generation ID 防过期）+ 同步段耗时度量
#Include Async.ahk
#Include Perf.ahk

; Rust Bridge（native_runtime.dll）生产绑定：生命周期、FFI 包装和会话通知分发。
; 当前不接管钩子/Tick/注入；失败自动降级，不阻断启动。详见文件头。
#Include NativeRuntime.ahk
#Include NativeSessions.ahk

; 物理分层：Core.ahk 只做装配、App 启动和 ModeBar；类定义在各自的文件。
#Include CoreModes.ahk
#Include CoreContext.ahk
#Include CoreKB.ahk
#Include CoreModules.ahk

; 注意：Array.Has() 在 v2 里是按"索引"判断，不是按"值"。
; 判断某个值是否在列表里必须自己遍历。
InList(list, v) {
    for item in list
        if (item = v)
            return true
    return false
}

class App {
    static Version := "1.9.0"
    static DryRun := false
    static SettingsRequested := false
    static ModuleReport := 0
    static ExitChain := 0

    static Start() {
        ; 菜单掩码键（mask key）。
        ; 带 Alt / Win 的热键（进鼠标模式的 Alt+Space 就是）在"吞掉"按键时，AHK 会额外
        ; 发一个掩码键去取消开始菜单 / 窗口菜单，否则 Windows 会在 Alt 抬起时弹菜单。
        ;  · AHK 默认是 Ctrl        → 每按一次 Alt+Space 凭空多出一对 Ctrl（"按下一堆 Ctrl+Alt"）
        ;  · vk07（v1.5.1 用过）    → 本机上会被 Xbox Game Bar 接走，**直接弹出 Game Bar 覆盖层**，
        ;                            真机全屏像素对比 6/6 复现（详见 开发日志.md v1.5.2）
        ;  · vkE8（现在默认）       → 同样是系统没定义的虚拟键，事件照发、菜单照样取消，且不触发任何程序
        ; 需要时可以改 config.ini 的 [General] MenuMask（比如写成 Ctrl、vk07 或关掉掩码）。
        try A_MenuMaskKey := Config.Get("General", "MenuMask", "vkE8")

        ; 自检模式：只做声明与注册验证，然后把结果写到 A_Temp，立刻退出。
        for a in A_Args {
            if (a = "--selftest")
                App.DryRun := true
            else if (a = "--settings")
                App.SettingsRequested := true
        }

        Stats.Enabled := Config.Bool("General", "StatsEnabled", 1)
        KB.FireLog := Config.Bool("General", "FireLog", 0)
        Util.TipsEnabled := Config.Bool("General", "TipsEnabled", 1)
        Util.SetLogLevel(Config.Get("General", "LogLevel", "INFO"))
        Modes.FocusExit := Config.Bool("General", "FocusExit", 1)
        ModeBar.Configure()
        Perf.Init()                    ; A1：同步段耗时度量（默认关）
        SwallowLog.Init()              ; v1.7.0（T3）：吞键总开关 / 记录开关

        ; 1) 热字串（自检时跳过：它一旦装上就真的会触发）
        if (!App.DryRun && Config.Bool("Text", "Enabled", 1)) {
            try {
                Text.Declare()
            } catch as e {
                KB.Warnings.Push("热字串初始化失败：" e.Message)
            }
        }

        ; 2) 各模块只"声明"，不注册
        ; v1.7.0（T3）：不再在 Core 里手写 Declare 调用清单 ——
        ; 每个模块文件在**自己文件末尾**写一行 Modules.Register(类名)，
        ; Core 按 include 顺序依次调用 Declare()。
        ; 这样新增模块只改两个地方（入口 #Include + 模块自己那一行），
        ; 不需要回到 Core 里加一行，也不会漏。
        App.ModuleReport := Modules.DeclareAll()

        ; 3) 校验：任何冲突都在注册之前报出来
        try {
            KB.Validate()
        } catch as e {
            App.Dump("声明冲突，未注册任何热键：`n" e.Message)
            if (!App.DryRun)
                MsgBox("热键声明有冲突，脚本未启动：`n`n" e.Message, "AutoHotkey64", "Icon!")
            Util.LogError("启动失败：" e.Message)
            ExitApp 2
        }

        if (App.DryRun) {
            KB.Apply()                 ; 真注册一遍，用来验证键名写法是否合法
            probe := KB.ProbePredicates()
            App.Dump(App.BindingTable() "`n条件组探测：" probe.Groups " 组，失败 " probe.Bad " 组"
                   . "`n=== 模块（v" App.Version " 注册表）===`n" Modules.Text())
            App.Report()
            ExitApp
        }

        ; 4) 正常启动
        InstallKeybdHook()             ; 让 GetKeyState(...,"P") 拿到物理键状态
        KB.Apply()
        KB.ProbePredicates()           ; 条件先跑一遍，坏的当场提示，不留给按键
        Mouse.InstallExitHook()
        WinState.Wire()                ; v1.7.0（T5）：窗口状态持久化（事件驱动，无轮询）
        NativeRuntime.Init()           ; Rust Bridge 加载/探活/启动（失败仅降级，不阻断）
        NativeSessions.Start()         ; Rust→AHK 会话通知统一分发（无业务订阅时仅注册通道）
        ; 退出步骤集中在可枚举 ExitChain：顺序固定、异常不中断后续步骤，
        ; 且离线测试可直接 Run()，不必向测试进程注册真实 OnExit。
        App.ExitChain := App.BuildExitChain()
        App.ExitChain.Install()
        App.WatchConfig()
        App.Report()
    }

    ; 先放完异步快照，再依次落盘/停止原生会话/刷日志。
    ; 每一步都用箭头延迟解析静态方法，避免裸 Class.Method 丢失隐式 this。
    static BuildExitChain() {
        chain := ExitChain(Util.ExitError)
        chain.Add("Async 退出收尾失败", (*) => Async.Flush())
        chain.Add("Perf 报告落盘失败", (*) => Perf.FlushToFile(
            Paths.Log("perf-" FormatTime(A_Now, "yyyyMMdd-HHmmss") ".txt")))
        chain.Add("Stats 退出落盘失败", (*) => Stats.FlushSafe())
        chain.Add("WinState 退出落盘失败", (*) => WinState.Save())
        chain.Add("SwallowLog 退出落盘失败", (*) => SwallowLog.FlushSafe())
        chain.Add("NativeSessions 退出清理失败", (*) => NativeSessions.Stop())
        chain.Add("NativeRuntime 退出停止失败", (*) => NativeRuntime.Shutdown())
        chain.Add("日志退出刷盘失败", (*) => Util.FlushLog())
        return chain
    }

    ; ---------- 配置变更自动重载 ----------
    ; 改了 config.ini / keys.ini / hotstrings.txt 就重载脚本（GUI 保存后也走这条，
    ; 静态定时器不能重注册，所以统一用 Reload，2 秒内生效）。
    static Watched := []
    static Stamps := Map()
    static WatchPaused := false
    static WatchActive := false
    static WatchCode := true
    static WatchError := {Count: 0, Message: "", LoggedAt: 0, Interval: 5000}
    static WatchTickFn := (*) => App.SafeWatchTick()

    static WatchConfig() {
        return App.StartWatch()
    }

    ; 重建监视基线。WatchIni 是总开关；关闭时停止唯一轮询定时器并清空旧基线，
    ; 重新开启时按当前文件时间建立基线，避免把停用期间的外部修改误判为一次新变更。
    static StartWatch() {
        try SetTimer(App.WatchTickFn, 0)
        App.Watched := []
        App.Stamps := Map()
        App.WatchActive := false
        App.WatchCode := Config.Bool("General", "WatchCode", 1)

        if (!Config.Bool("General", "WatchIni", 1))
            return false

        for f in [Config.Ini, Keys.File, Paths.ConfigFile("hotstrings.txt")] {
            if (!FileExist(f))
                continue
            App.Watched.Push(f)
            App.Stamps[f] := App.Stamp(f)
        }
        ; 代码也要看：只改 .ahk 而没动 ini 时，旧进程会一直跑旧代码
        ; （v1.4 的"新功能全都不生效"就是这么来的：进程还是上一版）。
        if (App.WatchCode) {
            for f in App.CodeFiles() {
                App.Watched.Push(f)
                App.Stamps[f] := App.Stamp(f)
            }
        }
        if (App.Watched.Length = 0)
            return false
        SetTimer(App.WatchTickFn, 2000)
        App.WatchActive := true
        return true
    }

    static StopWatch() {
        try SetTimer(App.WatchTickFn, 0)
        App.WatchActive := false
        App.Watched := []
        App.Stamps := Map()
        return true
    }

    static ApplyWatchIni(enabled) {
        return enabled ? App.StartWatch() : App.StopWatch()
    }

    ; WatchCode 只是 WatchIni 轮询的文件范围子开关。总开关关闭时保留配置偏好，
    ; 不启动定时器；下次开启 WatchIni 时 StartWatch() 会按当前值重建源码基线。
    static ApplyWatchCode(enabled) {
        App.WatchCode := enabled ? true : false
        if (!Config.Bool("General", "WatchIni", 1))
            return false
        return App.StartWatch()
    }

    ; 参与"改了就重载"的源码：入口 + lib\*.ahk + modules\*.ahk（不含 test\）
    static CodeFiles() {
        out := []
        for f in [A_ScriptFullPath
                , A_ScriptDir . "\lib\*.ahk", A_ScriptDir . "\modules\*.ahk"]
            Loop Files, f
                out.Push(A_LoopFileFullPath)
        return out
    }

    static Stamp(f) {
        t := ""
        try t := FileGetTime(f, "M")
        return t
    }

    ; 返回第一个相对基线发生变化的文件路径，并把其时间戳推进到当前值；
    ; 不直接 Reload，便于离线测试暂停、去抖和基线同步语义。
    static DetectWatchChange() {
        if (App.WatchPaused)
            return ""
        for f in App.Watched {
            s := App.Stamp(f)
            if (s = App.Stamps[f])
                continue
            App.Stamps[f] := s
            return f
        }
        return ""
    }

    static SafeWatchTick(*) {
        Util.GuardTimer(App.WatchError
            , "App.WatchTick 文件监视定时器异常已隔离，未自动停止监视"
            , (*) => App.WatchTick())
    }

    static WatchTick() {
        f := App.DetectWatchChange()
        if (f = "")
            return
        Util.LogInfo("配置文件已修改，自动重载：" f)
        Reload
    }

    ; 设置台保存/回滚会在短时间内连续改文件；调用方在完成最终状态后同步基线，
    ; 避免一次有意的 GUI 保存触发额外的文件监视 Reload。
    static SyncWatchStamps() {
        for f in App.Watched {
            if (FileExist(f))
                App.Stamps[f] := App.Stamp(f)
            else if (App.Stamps.Has(f))
                App.Stamps[f] := ""
        }
    }

    static Dump(text) {
        try FileDelete(A_Temp "\ahk-selftest.txt")
        FileAppend(text "`n", A_Temp "\ahk-selftest.txt", "UTF-8")
    }

    ; ---------- --new-module 名字：生成模块骨架 ----------
    ; 只写文件 + 打印"还差入口这两行"，不注册任何热键，然后退出。
    static ScaffoldCli() {
        name := "", want := false, quiet := false
        for a in A_Args {
            if (want) {
                name := a
                want := false
            } else if (a = "--new-module") {
                want := true
            } else if (a = "--quiet") {
                quiet := true
            }
        }
        if (!want && name = "")
            return false            ; 不是这条命令，照常启动

        if (name = "") {
            App.Say("用法：AutoHotkey64.ahk --new-module 名字`n例：  --new-module printer", "WARN")
            return true
        }
        if (!RegExMatch(name, "^[A-Za-z][A-Za-z0-9]*$")) {
            App.Say("模块名只能用字母和数字、字母开头：" name, "WARN")
            return true
        }

        cls := StrUpper(SubStr(name, 1, 1)) . SubStr(name, 2)
        ns  := StrLower(name)
        path := A_ScriptDir . "\modules\" . cls . ".ahk"
        if (FileExist(path)) {
            App.Say("已存在，没覆盖：" path, "WARN")
            return true
        }

        try FileAppend(App.Template(cls, ns), path, "UTF-8")
        catch as e {
            App.Say("写入失败：" path "`n" e.Message, "ERROR")
            return true
        }

        msg := "已生成 " path
             . "`n`n还差入口这一行（AutoHotkey64.ahk 的 modules 那一段）："
             . "`n    #Include modules\" cls ".ahk"
             . "`n`n不需要再往 App.Start() 里加 " cls ".Declare() ——"
             . "文件末尾的 Modules.Register(" cls ") 会自己进注册表，"
             . "Modules.DeclareAll() 启动时统一调用。"
             . "`n写进表里就能用，改键走 keys.ini；不想用就 [Modules] " cls "=0。"
        App.Say(msg)
        if (!quiet)
            MsgBox(msg, "新模块骨架", "Iconi")
        return true
    }

    ; 同时写到 stdout（有控制台时可见）和运行日志。
    ; level 只影响日志级别；CLI 原文始终输出到 stdout。
    static Say(text, level := "INFO") {
        try FileAppend(text "`n", "*", "UTF-8")
        flat := StrReplace(StrReplace(text, "`r", ""), "`n", " / ")
        if (level = "ERROR")
            Util.LogError(flat)
        else if (level = "WARN")
            Util.LogWarn(flat)
        else
            Util.LogInfo(flat)
    }

    ; 骨架正文：@CLS@ = 类名，@NS@ = 动作 ID 前缀
    ; 用续行段写字面量（v2 里单引号不是字符串定界符，不能拿它写代码模板）
    static Template(cls, ns) {
out := "
(
; ============================================================
; modules/@CLS@.ahk —— （一句话说明这个模块干什么）
;
; 一个键只写一次：下面表里的 key 就是唯一声明点。
;   改键   keys.ini 写 @NS@.pageUp=F9
;   停用   keys.ini 写 @NS@.pageUp=none
;   换名   desc 改这里，设置台与统计都跟着变
;
; 加完只需要在 AutoHotkey64.ahk 里加一行：
;     #Include modules\@CLS@.ahk
; 文件末尾的 Modules.Register 会让它自己进注册表（不用再改 App.Start）
; ============================================================

class @CLS@ {
    static Binds := 0

    static Declare() {
        ; 表头 {} 里的 mode / app / guard 对本模块所有键生效
        ; 例：只想在资源管理器里生效就写 {app: "explorer"}
        @CLS@.Binds := KB.Bind("@NS@", {}, {
            pageUp:   {key: "<#p", desc: "上一页", fn: (*) => @CLS@.PageUp()},
            pageDown: {key: "<#n", desc: "下一页", fn: (*) => @CLS@.PageDown()},
        })
    }

    static PageUp() {
        Send("{PgUp}")
    }

    static PageDown() {
        Send("{PgDn}")
    }
}

Modules.Register(@CLS@)
)"
        return StrReplace(StrReplace(out, "@CLS@", cls), "@NS@", ns)
    }

    ; 注册顺序 = 匹配优先级，打印出来便于对照
    static BindingTable(includeRuntime := true) {
        out := "=== 注册顺序（越靠前优先级越高）===`n分`t[模式/应用]`t键`t说明`n"
        for b in KB.SortDesc(KB.Items)
            out .= b.Score "`t[" b.Mode "/" b.App "]`t" b.Key "`t" b.Desc "`n"
        if includeRuntime
            out .= "=== 共 " KB.Items.Length " 条声明，挂 " KB.Registered " 个热键（其中 "
                 . KB.Merged " 个键是多声明合并），谓词 " KB.Preds.Length " 个 ==="
        else
            out .= "=== 共 " KB.Items.Length " 条声明（仅声明，未注册热键）==="
        return out
    }

    static Report() {
        Util.LogInfo("启动完成 v" App.Version "，" KB.Count() " 条声明 → " KB.Registered " 个热键"
               . (KB.Merged ? "（" KB.Merged " 个键由多条声明合并）" : ""))
        if (!App.DryRun) {
            ; 托盘与提示里都带版本号：改完代码忘了重载时，一眼就能看出来
            ; （v1.4 之前踩过：进程还停在上一版，新功能全都不生效）。
            try A_IconTip := "AutoHotkey64 v" App.Version " · 单击打开设置台"
            Util.Tip("AutoHotkey64 v" App.Version " 已启动 · " KB.Registered " 条热键", 2000)
        }
        if (KB.Warnings.Length = 0)
            return
        msg := "AutoHotkey64 启动提示："
        for w in KB.Warnings {
            msg .= "`n· " w
            Util.LogWarn("启动警告：" w)
        }
        if (!App.DryRun)
            Util.Tip(msg, 8000)
        else
            FileAppend("`n=== 启动警告 ===`n" msg "`n", A_Temp "\ahk-selftest.txt", "UTF-8")
    }
}


; ============================================================
; ModeBar —— 顶部模式条
; ============================================================
class ModeBar {
    static Gui := 0
    static Glow := 0
    static Panel := 0
    static Dot := 0
    static Label := 0
    static State := ""
    static W := 200
    static H := 44
    static Radius := 22
    static Alpha := 236
    static Animate := true
    static X := 0
    static FromY := 0
    static ToY := 0
    static Dir := 0
    static Ticks := 0
    static TickError := {Count: 0, Message: "", LoggedAt: 0, Interval: 5000}
    static TimerFn := (*) => ModeBar.SafeTick()
    static Colors := Map(
        "normal", "35C759",
        "visual", "AF52DE",
        "wt_visual", "AF52DE",
        "hint", "FF9F0A"
    )
    static Captions := Map(
        "normal", "NORMAL",
        "visual", "VISUAL",
        "wt_visual", "WT VISUAL",
        "hint", "HINT"
    )

    static Configure() {
        ModeBar.Animate := Config.Bool("ModeBar", "Animate", 1)
        return ModeBar.Animate
    }

    ; 关闭动画时不能只改标志：当前滑入/淡出定时器仍会按旧轨迹跑完。
    ; 这里立即停表并把可见条收敛到终态；开启只影响下一次 Show/Hide 过渡。
    static ApplyAnimate(enabled) {
        on := enabled ? true : false
        ModeBar.Animate := on
        if (on || !ModeBar.Gui)
            return on

        try SetTimer(ModeBar.TimerFn, 0)
        if (ModeBar.Dir = -1) {
            ModeBar.Dir := 0
            ModeBar.Ticks := 0
            try ModeBar.Gui.Hide()
            try ModeBar.Glow.Hide()
            return on
        }
        if (ModeBar.Dir = 1) {
            ModeBar.Dir := 0
            ModeBar.Ticks := 0
            try {
                ModeBar.Gui.Move(ModeBar.X, ModeBar.ToY)
                ModeBar.Glow.Move(ModeBar.X - 4, ModeBar.ToY - 3)
                WinSetTransparent(ModeBar.Alpha, ModeBar.Gui.Hwnd)
            }
        }
        return on
    }

    ; 一次建窗，之后只改颜色/文字/位置；动画只移动 + 改透明度，不重建控件。
    static Build() {
        if ModeBar.Gui
            return
        ModeBar.Gui := Gui("-Caption +AlwaysOnTop +ToolWindow -DPIScale", "ModeBar")
        g := ModeBar.Gui
        g.MarginX := 0
        g.MarginY := 0
        g.BackColor := "35C759"                 ; 与整块面板同色，避免出现接缝
        ; 整个模式条只由一块面板绘制：颜色、文字都在同一个控件里，
        ; 换状态时不会出现旧色残留（多控件叠色会露边）。
        ModeBar.Label := g.Add("Text", "x0 y0 w" ModeBar.W " h" ModeBar.H " Center 0x200 cFFFFFF Background35C759", "")
        ModeBar.Label.SetFont("s11 bold", "Segoe UI")
        ; 深色光晕：微扩一圈的底层窗，让模式条在浅色/花背景上也能分离出来
        ModeBar.Glow := Gui("-Caption +AlwaysOnTop +ToolWindow -DPIScale", "ModeBarGlow")
        ModeBar.Glow.BackColor := "000000"
        try WinSetRegion("0-0 W" (ModeBar.W + 8) " H" (ModeBar.H + 8) " R" (ModeBar.Radius + 4) "-" (ModeBar.Radius + 4), ModeBar.Glow.Hwnd)
        for hwnd in [ModeBar.Gui.Hwnd, ModeBar.Glow.Hwnd] {
            WinSetExStyle("+0x08000000", hwnd) ; WS_EX_NOACTIVATE
            WinSetExStyle("+0x00000020", hwnd) ; WS_EX_TRANSPARENT
        }
        try WinSetRegion("0-0 W" ModeBar.W " H" ModeBar.H " R" ModeBar.Radius "-" ModeBar.Radius, ModeBar.Gui.Hwnd)
    }

    ; v1.8.8：原来这里写的是 `MonitorGetFromWindow(...)` —— **这个函数根本不存在**，
    ; 因为有 `try` 兜着，运行时静默退回"按主屏宽度居中"，只有 #Warn 会在
    ; `test\logic.ahk` 里把它炸成弹框（2026-12-25 实测：整个回归测试卡在警告框上）。
    ; v2 没有这个内建，按"窗口中心点落在哪个显示器矩形里"自己找。
    static MonitorOfWindow(hwnd) {
        if (!hwnd)
            return MonitorGetPrimary()
        rc := Buffer(16, 0)
        if (!DllCall("GetWindowRect", "Ptr", hwnd, "Ptr", rc))
            return MonitorGetPrimary()
        cx := (NumGet(rc, 0, "Int") + NumGet(rc, 8, "Int")) // 2
        cy := (NumGet(rc, 4, "Int") + NumGet(rc, 12, "Int")) // 2
        loop MonitorGetCount() {
            l := 0, t := 0, r := 0, b := 0
            try MonitorGet(A_Index, &l, &t, &r, &b)
            catch
                continue
            if (cx >= l && cx < r && cy >= t && cy < b)
                return A_Index
        }
        return MonitorGetPrimary()
    }

    ; A1：模式条 GUI 重绘不在模式切换同步段里做；同槽只保留最新一条。
    static Show(state, color := "") => Async.Post(() => ModeBar.ShowInner(state, color), "modebar")

    static ShowInner(state, color := "") {
        c := ModeBar.Colors.Has(state) ? ModeBar.Colors[state] : color
        if (c = "") {
            if (ModeBar.Dir = -1)
                return 1
            return ModeBar.HideInner()
        }

        ModeBar.State := state
        if App.DryRun
            return 1

        ModeBar.Build()
        ModeBar.Gui.BackColor := c
        ModeBar.Label.Opt("Background" c)
        ModeBar.Label.Text := ModeBar.Captions.Has(state) ? ModeBar.Captions[state] : StrUpper(state)
        ; 换色后整窗重绘，避免圆角两端残留上一次的状态色
        try {
            DllCall("InvalidateRect", "Ptr", ModeBar.Gui.Hwnd, "Ptr", 0, "Int", 1)
            DllCall("UpdateWindow", "Ptr", ModeBar.Gui.Hwnd)
        }

        x := (A_ScreenWidth - ModeBar.W) // 2
        y := 12
        try {
            monitor := ModeBar.MonitorOfWindow(WinExist("A"))
            MonitorGet(monitor, &left, &top, &right, &bottom)
            x := left + ((right - left) - ModeBar.W) // 2
            y := top + 12
        }
        ModeBar.X := x
        ModeBar.ToY := y

        ; 已可见时只做“状态切换脉冲”，避免每次都整条重入场
        if (ModeBar.Dir = 0 && DllCall("IsWindowVisible", "Ptr", ModeBar.Gui.Hwnd)) {
            ModeBar.Dir := 1
            ModeBar.FromY := y - 2
            ModeBar.Ticks := -2
            SetTimer(ModeBar.TimerFn, 16)
            return 1
        }

        ModeBar.FromY := y - (ModeBar.Animate ? 10 : 0)
        ModeBar.Dir := 1
        ModeBar.Ticks := 0
        ModeBar.Glow.Show("NA x" (x - 4) " y" (ModeBar.FromY - 3) " w" (ModeBar.W + 8) " h" (ModeBar.H + 8))
        ModeBar.Gui.Show("NA x" x " y" ModeBar.FromY " w" ModeBar.W " h" ModeBar.H)
        try WinSetTransparent(90, ModeBar.Glow.Hwnd)
        if !ModeBar.Animate {
            ModeBar.Gui.Move(x, y)
            ModeBar.Glow.Move(x - 4, y - 3)
            try WinSetTransparent(ModeBar.Alpha, ModeBar.Gui.Hwnd)
            ModeBar.Dir := 0
            return 1
        }
        try WinSetTransparent(70, ModeBar.Gui.Hwnd)
        SetTimer(ModeBar.TimerFn, 16)
        return 1
    }

    ; 16ms 动画定时器边界：GUI 已逐调用 try，但计数/插值/定时器关闭仍可能因状态损坏抛出。
    ; 不自动改 Dir 或强藏窗口，避免异常帧把动画状态机推到与可见窗口不一致的终态。
    static SafeTick(*) {
        Util.GuardTimer(ModeBar.TickError
            , "ModeBar.Tick 动画定时器异常已隔离，未自动停止动画状态"
            , (*) => ModeBar.Tick())
    }

    ; 7 帧滑入 + 淡入；隐藏时 4 帧淡出。定时器每次结束时自关。
    static Tick() {
        ModeBar.Ticks++
        if (ModeBar.Dir = 1) {
            a := Min(1.0, Max(0.0, ModeBar.Ticks / 6))
            e := 1 - (1 - a) * (1 - a)
            y := ModeBar.FromY + Round((ModeBar.ToY - ModeBar.FromY) * e)
            try ModeBar.Gui.Move(ModeBar.X, y)
            try ModeBar.Glow.Move(ModeBar.X - 4, y - 3)
            try WinSetTransparent(Round(70 + (ModeBar.Alpha - 70) * e), ModeBar.Gui.Hwnd)
            if (a >= 1) {
                SetTimer(ModeBar.TimerFn, 0)
                ModeBar.Dir := 0
                try WinSetTransparent(ModeBar.Alpha, ModeBar.Gui.Hwnd)
            }
            return
        }
        if (ModeBar.Dir = -1) {
            a := Min(1.0, ModeBar.Ticks / 4)
            try WinSetTransparent(Round(ModeBar.Alpha * (1 - a)), ModeBar.Gui.Hwnd)
            if (a >= 1) {
                SetTimer(ModeBar.TimerFn, 0)
                ModeBar.Dir := 0
                try ModeBar.Gui.Hide()
                try ModeBar.Glow.Hide()
            }
        }
    }

    static Hide(*) => Async.Post(() => ModeBar.HideInner(), "modebar")

    static HideInner(*) {
        ModeBar.State := ""
        if !ModeBar.Gui
            return 1
        if App.DryRun {
            ModeBar.Dir := 0
            return 1
        }
        if !DllCall("IsWindowVisible", "Ptr", ModeBar.Gui.Hwnd) {
            ModeBar.Dir := 0
            return 1
        }
        if (ModeBar.Dir = -1)
            return 1
        if !ModeBar.Animate {
            ModeBar.Dir := 0
            try ModeBar.Gui.Hide()
            try ModeBar.Glow.Hide()
            return 1
        }
        ModeBar.Dir := -1
        ModeBar.Ticks := 0
        SetTimer(ModeBar.TimerFn, 16)
        return 1
    }
}
