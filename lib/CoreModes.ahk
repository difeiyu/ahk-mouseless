class Modes {
    ; base   = 主模式（就是 vim 的 insert：裸键全部原生，只有 <# 前缀键和热字串在工作）
    ; normal / visual = modules\Vim.ahk 的符号层，进入全靠热键，没有任何自动判断
    ; mouse  = 全模态鼠标模式
    ;
    ; v1.6 起模式的写入只有一个入口：Modes.To / Enter / Leave。
    ; 模块**不许**再直接写 Modes.Current（以前有 7 处裸赋值，谁都不知道
    ; 什么时候变的模式，也就没法挂钩子）。to 的顺序固定：
    ;   (1) 造 ctx（此刻的前台 hwnd / 进程名 / 标题）
    ;   (2) 派发"旧模式 leave"钩子
    ;   (3) 改 Current
    ;   (4) 派发"新模式 enter"钩子
    static Valid := ["base", "normal", "visual", "mouse"]

    ; 模块自定义模式：Declare() 里先 Modes.Allow("scroll")，之后 Modes.Enter("scroll")
    ; 才被接受。名字要去重，重复调用是幂等的（热重载会重复走 Declare）。
    static Allow(name) {
        if (name = "" || InList(Modes.Valid, name))
            return 1
        Modes.Valid.Push(name)
        return 1
    }

    static Current := "base"
    static Is(name) => (name = "*" || Modes.Current = name)

    static Hooks := Map()             ; 模式 → {enter: [fn], leave: [fn]}（观察者）
    static Impl := Map()              ; 模式 → 退出实现（模块自己的 Leave）
    static FocusExit := true          ; [General] FocusExit=0 关掉"切窗口回主模式"
    static MyPid := 0
    static Subscribed := false        ; 是否已订阅窗口事件
    static Reason := "hotkey"         ; 本次切换的原因：hotkey / focus / vis-exit / ...

    ; ---------- v1.6.1：按窗口记模式 ----------
    ; 记的是"这个窗口**最后一次**用的模式"（visual 折回 normal）：
    ;   · 每次模式变化（Modes.To）立刻记账，同一窗口里 normal↔visual↔mouse 来回换，
    ;     记录永远跟到最后一次，不会停在第一次进模式时的旧值；
    ;   · 切走窗口时保留记录，切回来自动恢复；
    ;   · 在某个窗口里主动按 Esc / Ctrl+[ / 编辑键退出 → 删掉该窗口的记录
    ;     （主动退了就说明不想再被拽回去）；窗口销毁也删。
    ; 开关：config.ini [General] RememberMode=0
    static Mem := Map()               ; hwnd → "normal" / "mouse"
    ; v1.8.7（B1）：用户在这个窗口里**主动退出**过某个模式的"墓碑"。
    ; 为什么单靠删 Mem 不够：记忆是挂在 hwnd 上的，而窗口可以被"隐藏再显示"
    ; （Windows Terminal 的自动隐藏 / quake 就是）甚至销毁重建；重建后 hwnd 变了，
    ; 删掉的是旧钥匙，新的那把又能从窗口状态（winstate.ini）里被写回 mouse，
    ; 于是一次主动 Esc 之后，下次回到这个窗口又被拽进鼠标模式。
    ; 键用**窗口身份令牌**（exe 完整路径 | 类 | 标题，见 WindowIdentity）而不是 hwnd，
    ; 所以窗口重建也认得出来同一扇窗。
    ; 规则：主动退出（reason≠focus）就立碑，恢复入口（OnFocus 第 3 步）见碑不恢复；
    ; 用户在这个窗口里主动进任意非 base 模式时拆碑。
    static Exited := Map()            ; 身份令牌 → 主动退出时的 A_TickCount
    static CurHwnd := 0               ; 进非 base 模式时那个前台窗口
    static Remember := true
    ; v1.6.3：有些模式是"临时挂在一个公共窗口上的"，记下来只有坏处。
    ;   tray（任务栏托盘溢出窗）的宿主是任务栏窗口，而任务栏是所有人共用的：
    ;   一旦记成 Mem[任务栏]="tray"，以后任何时候焦点落到任务栏都会自动进托盘模式。
    ;   模块自己声明 Modes.Keep("tray", false) 就能把它排除在"按窗口记模式"之外。
    static NoMem := Map()
    static Trace := false             ; [General] TraceFocus=1：把"事件→派发→处理"耗时写日志
    static Resume := Map()            ; 模式名 → 该模块自己的"进入"函数（模块 Declare 里注册）

    ; T7.A：按窗口身份令牌禁用模式。规则由模块/用户在 Declare 阶段登记，例如：
    ;   Modes.DisableFor("WindowsTerminal.exe", ["mouse", "hint", "visual"])
    ; base 是兜底模式，永远不允许禁用，否则策略命中后会无路可退。
    static WindowBlocks := []

    ; 模块注册"怎么重新进入这个模式"（Core 不认识具体模块）
    static SetResume(name, fn) {
        Modes.Resume[name] := fn
    }

    ; 这个模式要不要参与"按窗口记模式"（false = 不记，见 Modes.NoMem 的说明）
    static Keep(name, flag := true) {
        Modes.NoMem[name] := !flag
    }
    static Remembers(name) => !Modes.NoMem.Has(name) || !Modes.NoMem[name]

    ; ---------- T7.A：窗口级模式禁用 ----------
    ; app 可以是 exe 名、AppMatcher 规则串或规则对象；modes 支持数组或逗号字符串，
    ; "*" 表示禁用除 base 外的全部模式。重复 Declare（热重载）会重复登记同一规则，
    ; 判定是 OR，不影响行为；测试可调用 ClearWindowPolicies() 清空。
    static DisableFor(app, modeNames) {
        if (!IsObject(app) && Trim("" app) = "")
            throw ValueError("Modes.DisableFor 的窗口规则不能为空")
        blocked := Map()
        all := false
        if (!IsObject(modeNames))
            modeNames := StrSplit("" modeNames, ",")
        for m in modeNames {
            name := Trim(StrLower("" m))
            if (name = "*")
                all := true
            else if (name != "" && name != "base")
                blocked[name] := true
        }
        Modes.WindowBlocks.Push({App: app, Modes: blocked, All: all})
        return Modes.WindowBlocks.Length
    }

    static ClearWindowPolicies() {
        Modes.WindowBlocks := []
    }

    ; target 可传 hwnd、"A"、Events/Modes.Ctx 身份对象或 WindowIdentity Map。
    static IsBlocked(name, target := "A") {
        name := Trim(StrLower("" name))
        if (name = "" || name = "base" || Modes.WindowBlocks.Length = 0)
            return false
        id := IsObject(target) ? target : WindowIdentity.Of(target)
        for rule in Modes.WindowBlocks {
            if (!AppMatcher.Hit(rule.App, id))
                continue
            if (rule.All || rule.Modes.Has(name))
                return true
        }
        return false
    }

    static CanEnter(name, target := "A") => !Modes.IsBlocked(name, target)

    ; ---------- v1.7.0：排他模式（T1） ----------
    ; 处于这些模式时，KB.Eligible 只放行"本模式的绑定 + AlwaysOn"。
    ; 语义：这个模式是一个**独占的键盘界面**（托盘导览就是），
    ; 别的模块哪怕按 app 作用域误命中也不许插一脚。
    ; 用法：模块 Declare 里 Modes.Solo("tray")。
    static SoloSet := Map()
    static Solo(name, flag := true) {
        if (!flag) {
            if (Modes.SoloSet.Has(name))
                Modes.SoloSet.Delete(name)
            return
        }
        Modes.SoloSet[name] := 1
    }

    ; ---------- v1.7.0：点击跨窗口（T6） ----------
    ; 鼠标模式里点击会改变前台窗口，而"切窗口回 base"会把用户刚点进去的窗口
    ; 踢出鼠标模式（点一下就得重进，很蠢）。所以点击前记下"光标下那个顶层窗口"，
    ; 焦点真落到它身上时，把这个窗口的记忆写成 mouse —— 于是恢复逻辑
    ; （OnFocus 第 3 步）自然会用 Mouse.Enter() 在新窗口里重新进 mouse。
    ; 只认 800ms 内的点击，避免一次点击很久以后"莫名其妙"进模式。
    static ClickHwnd := 0
    static ClickTick := 0
    static ClickMode := "mouse"
    static ClickWindow(win := "mouse") {
        pt := Buffer(8, 0)
        if (!DllCall("GetCursorPos", "Ptr", pt))
            return 0
        x := NumGet(pt, 0, "Int"), y := NumGet(pt, 4, "Int")
        h := DllCall("WindowFromPoint", "Int64", (y << 32) | (x & 0xFFFFFFFF), "Ptr")
        if (!h)
            return 0
        Modes.ClickHwnd := Modes.Root(h)
        Modes.ClickTick := A_TickCount
        Modes.ClickMode := win
        return Modes.ClickHwnd
    }

    ; 这次焦点变化是不是"我们自己点过去的"
    static ClickedTo(nh) {
        if (!Modes.ClickHwnd || !nh)
            return false
        if (A_TickCount - Modes.ClickTick > 800) {
            Modes.ClickHwnd := 0
            return false
        }
        if (Modes.Root(nh) != Modes.ClickHwnd)
            return false
        Modes.ClickHwnd := 0                 ; 一次点击只兑现一次
        return true
    }

    ; ---------- 声明 ----------
    ; 订阅某个模式的进出：Modes.On("normal").Enter((ctx) => ...)
    static On(mode) => ModeHook(mode)

    ; 兼容 v1.4.5 的写法：登记"这个模式怎么退出"（模块自己的实现，不是观察者）
    static OnLeave(mode, fn) {
        Modes.Impl[mode] := fn
    }

    static Add(mode, kind, fn) {
        if (!Modes.Hooks.Has(mode))
            Modes.Hooks[mode] := Map("enter", [], "leave", [])
        Modes.Hooks[mode][kind].Push(fn)
        return fn
    }

    ; ---------- 唯一的切换原语 ----------
    ; ctx0 仅用于离线测试注入窗口身份；生产路径始终由 Modes.Ctx 取真实前台。
    static To(name, reason := "", ctx0 := 0) {
        if (reason = "")
            reason := Modes.Reason
        old := Modes.Current
        if (old = name)
            return true
        if (!InList(Modes.Valid, name)) {
            Util.LogWarn("未知模式，忽略切换：" name)
            return false
        }
        ctx := IsObject(ctx0) ? ctx0 : Modes.Ctx(old, name, reason)
        ; 测试注入的身份对象可能只含 hwnd/name；补齐钩子约定的切换字段。
        if (Modes.Field(ctx, "reason") = "") {
            if (Type(ctx) = "Map")
                ctx["reason"] := reason
            else
                ctx.reason := reason
        }
        if (Modes.Field(ctx, "from") = "") {
            if (Type(ctx) = "Map")
                ctx["from"] := old
            else
                ctx.from := old
        }
        if (Modes.Field(ctx, "to") = "") {
            if (Type(ctx) = "Map")
                ctx["to"] := name
            else
                ctx.to := name
        }
        if (name != "base" && Modes.IsBlocked(name, ctx)) {
            try Util.LogInfo("窗口策略禁止进入模式 " name "：" Modes.Field(ctx, "name"))
            return false
        }
        Async.Bump()                        ; 新代次：旧模式遗留的异步任务全部过期
        perf0 := Perf.Now()
        Modes.Call(old, "leave", ctx)
        Modes.Current := name
        if (name != "base") {
            ; 记住"是在哪个窗口进的这个模式"，并且**立刻**把这个窗口的最新模式记账：
            ; 同一个窗口里 normal → visual → normal 来回换，记录永远跟到最后一次
            ; （visual 折回 normal，因为切回来时 vim 层重新进 normal 更符合直觉）。
            Modes.CurHwnd := ctx.hwnd
            if (Modes.Remember && ctx.hwnd && Modes.Remembers(name))
                Modes.Mem[ctx.hwnd] := (name = "visual") ? "normal" : name
            ; 用户主动进来了 → 拆掉这个窗口的"墓碑"（见 Modes.Exited 的说明）
            if (ctx.hwnd)
                Modes.ClearTomb(ctx.hwnd)
        } else if (Modes.Remember && old != "base" && reason != "focus" && Modes.CurHwnd) {
            ; 主动退出（Esc / Ctrl+[ / 编辑键 / 鼠标模式 Esc）→ 这个窗口不该再有记忆，
            ; 否则下次切回来又把你拽进刚退掉的模式。只有"切窗口"（reason=focus）保留。
            ; 注意 Map.Delete 删不存在的键会抛 "Key not found"，必须先 Has。
            if (Modes.Mem.Has(Modes.CurHwnd))
                Modes.Mem.Delete(Modes.CurHwnd)
            ; 并且立碑：即使这个窗口后面被隐藏/重建、记忆又从窗口状态里写回来，
            ; 恢复入口见到碑就跳过（B1：WT 自动隐藏窗口时 Esc 后又被拽进鼠标模式）。
            for tombKey in Modes.TombKeys(Modes.CurHwnd)
                Modes.Exited[tombKey] := A_TickCount
        }
        Perf.Mark("mode.sync", perf0)       ; 同步段：状态翻转 + 记账（不含 enter 钩子重活）
        Modes.Call(name, "enter", ctx)
        Perf.Mark("mode.to", perf0)
        Modes.Reason := "hotkey"
        if (name != "base" && Modes.FocusExit)
            Modes.Subscribe()
        return true
    }

    static Enter(name, reason := "hotkey") => Modes.To(name, reason)
    static Leave(reason := "") => Modes.To("base", reason)

    ; 只给测试用：直接把状态拨过去，不派发钩子、不订阅事件
    static Force(name) {
        Modes.Current := name
    }

    static Ctx(from, to, reason) {
        h := Modes.Root(WinExist("A"))
        info := Events.Info(h)
        return {from: from, to: to, mode: to, reason: reason
              , hwnd: h, name: info.name, title: info.title
              , class: info.class, pid: info.pid}
    }

    ; ---------- v1.6.3：窗口的"根拥有者" = 同一个上下文 ----------
    ; 很多程序把弹出层做成独立的顶层窗口（Edge 的下载气泡 / 个人资料气泡 / 收藏气泡，
    ; 都是 ahk_class Chrome_WidgetWin_1 的新 hwnd），但它们都是**被主窗口拥有**的：
    ; GetWindow(hwnd, GW_OWNER) 指回主窗口。用户按 Alt+Tab 回来后模式能恢复，
    ; 但聚焦弹出层时会被当成"切到了另一个窗口"→ 退出鼠标模式 → 光标立刻不可控。
    ; 用 GA_ROOTOWNER 把 owner 链一路走到底，弹出层和主窗口就归并成同一个上下文：
    ; 焦点在家族内部移动不再算切窗口，模式不退出，记忆也记在同一把钥匙上。
    static Root(hwnd) {
        if (!hwnd)
            return 0
        r := DllCall("GetAncestor", "Ptr", hwnd, "UInt", 3, "Ptr")   ; GA_ROOTOWNER
        return r ? r : hwnd
    }

    ; 墓碑不再使用"路径|类|标题"：标题会变，也会被同应用的多个窗口共用。
    ; 运行时实例键始终包含 hwnd；只有"该进程该类只有一个顶层窗口"时，
    ; 才额外登记不含 hwnd 的进程别名，让隐藏/重建但 PID 不变的窗口仍认得出。
    ; 拿不到身份就退回 hwnd（至少比不记强）。只在低频的退出/恢复路径调用。
    static TombKey(hwnd) {
        if (!hwnd)
            return 0
        try {
            id := WindowIdentity.Of(hwnd)
            k := WindowIdentity.RuntimeKey(id)
            return k != "" ? k : hwnd
        }
        return hwnd
    }

    static TombKeys(hwnd) {
        keys := []
        if (!hwnd)
            return keys
        try {
            id := WindowIdentity.Of(hwnd)
            k := WindowIdentity.RuntimeKey(id)
            if (k != "")
                keys.Push(k)
            alias := WindowIdentity.ProcessAlias(id)
            if (alias != "" && alias != k)
                keys.Push(alias)
        }
        if (!keys.Length)
            keys.Push(hwnd)
        return keys
    }

    static HasTomb(hwnd) {
        for k in Modes.TombKeys(hwnd)
            if (Modes.Exited.Has(k))
                return true
        return false
    }

    static ClearTomb(hwnd) {
        for k in Modes.TombKeys(hwnd)
            if (Modes.Exited.Has(k))
                Modes.Exited.Delete(k)
    }

    ; 窗口的客户区是不是空的（0×0）。"幽灵前台"的判据之一，见 OnFocus。
    static EmptyRect(hwnd) {
        r := Buffer(16, 0)
        if (!DllCall("GetWindowRect", "Ptr", hwnd, "Ptr", r, "Int"))
            return true                      ; 拿不到矩形就当它不存在
        w := NumGet(r, 8, "Int") - NumGet(r, 0, "Int")
        h := NumGet(r, 12, "Int") - NumGet(r, 4, "Int")
        return (w <= 0 || h <= 0)
    }

    static Call(mode, kind, ctx) {
        Modes.RunHooks(mode, kind, ctx)
        if (mode != "*")
            Modes.RunHooks("*", kind, ctx)     ; On("*") 是"所有模式"的观察者
    }

    static RunHooks(mode, kind, ctx) {
        if (!Modes.Hooks.Has(mode))
            return
        for fn in Modes.Hooks[mode][kind].Clone() {
            try fn(ctx)
            catch as err
                Util.LogError("模式钩子异常（" mode "." kind "）：" err.Message)
        }
    }

    ; ---------- v1.6：切窗口回主模式 = 窗口事件，零轮询 ----------
    static Subscribe() {
        if (Modes.Subscribed)
            return
        Modes.Remember := Config.Bool("General", "RememberMode", 1)   ; 按窗口记模式
        Modes.Trace := Config.Bool("General", "TraceFocus", 0)         ; 切窗口耗时日志
        ; 必须给一个"顶层具名函数"当回调：
        ;   ① 直接传 Modes.OnFocus（未绑定的静态方法对象）→ 调用时抛
        ;      "Too many parameters passed to function."
        ;   ② 包一层匿名闭包也一样会抛（实测 Build 2.0.26）。
        ; 顶层函数保留完整签名，是唯一稳的写法。
        Events.Bind("focus", "*", FocusHook)
        Events.Bind("destroy", "*", DestroyHook)
        Modes.Subscribed := true
        Util.LogInfo("切窗口检测：已订阅窗口事件（无轮询）"
               . (Modes.Remember ? "，按窗口记模式=开" : "，按窗口记模式=关"))
    }

    ; 读上下文里的字段：新式 Ev 用点取，老式 Map 用下标，都没有就空串
    static Field(c, key) {
        if (!IsObject(c))
            return ""
        if (Type(c) = "Map")
            return c.Has(key) ? c[key] : ""
        if (c.HasProp(key))
            return c.%key%
        return ""
    }

    ; 前台变了 → 先记下旧窗口的模式，让当前模式用它自己的实现退出，再恢复新窗口的模式
    static OnFocus(c) {
        if (!Modes.FocusExit && !Modes.Remember)
            return
        if (!Modes.MyPid)
            Modes.MyPid := DllCall("GetCurrentProcessId", "UInt")
        ; 自己进程里的窗口（模式条 / 提示条 / 指示器）不算切窗口，只有设置台算
        if (p := Modes.Field(c, "pid")) {
            if (p = Modes.MyPid && Modes.Field(c, "title") != "AutoHotkey64 设置")
                return
        }

        ; 弹出菜单（右键菜单 / Menu 键 / Shift+F10）不是"切窗口"：
        ; 它的 ahk_class 一律是 #32768，弹出来会把前台从原窗口挪到自己身上。
        ; v1.6.3 实测：托盘导览里按 o 弹菜单 → 被当成切窗口 → 直接退出 tray 模式；
        ; 同一个道理，normal / visual 里在编辑器里敲 Shift+F10 也会被踢回 base。
        ; 菜单关掉后前台会回到原窗口（同一个 CurHwnd），所以这里直接放行最安全。
        if (Modes.Field(c, "class") = "#32768")
            return

        ; 隐藏且 0×0 的"幽灵前台"不算切窗口：
        ; 网络 / 音量 / 输入法这些 explorer flyout 关掉以后，会留下一个
        ; 尺寸 0×0、IsWindowVisible=0 的窗口占着前台（v1.6.3 实测：
        ; 托盘导览里按 o 打开网络 flyout → 关掉后前台变成
        ; "Network Flyout"（explorer, rect 0,0 0x0）→ 被当成切窗口 → 退出模式）。
        ; 用户眼前什么都没变，就不能算换了窗口。
        ; 只判"真实窗口 + 隐藏 + 0×0"三件事同时成立；不存在的 hwnd（比如测试里
        ; 合成的 ctx）不算幽灵，照常当作切窗口处理。
        nh := Modes.Root(Modes.Field(c, "hwnd"))
        if (nh && DllCall("IsWindow", "Ptr", nh, "Int")
            && !DllCall("IsWindowVisible", "Ptr", nh, "Int") && Modes.EmptyRect(nh))
            return

        ; 同一个窗口内部的焦点抖动（点标签页、切子控件）不算"切窗口"：
        ; 否则会白白退出再进一次模式，还会把模式条闪一下。
        ; v1.6.3：弹出层按"根拥有者"归并（见 Modes.Root），所以 Edge 的下载气泡、
        ; 个人资料气泡这类"主窗口拥有的独立顶层窗口"也走这条短路。
        if (Modes.Current != "base" && Modes.CurHwnd && nh && nh = Modes.CurHwnd)
            return

        ; (1) 记账：visual 折回 normal，其余原样
        ;     （正常路径在 Modes.To 里已经记过了；这里兜住 Modes.Force / 老模块直改状态的情况）
        if (Modes.Remember && Modes.Current != "base" && Modes.CurHwnd
            && Modes.Remembers(Modes.Current)) {
            keep := (Modes.Current = "visual") ? "normal" : Modes.Current
            Modes.Mem[Modes.CurHwnd] := keep
        }

        ; (1.5) v1.7.0（T6）：这次焦点变化如果是"鼠标模式里点过去的"，
        ;       就把目标窗口的记忆写成 mouse，让第 (3) 步用 Mouse.Enter() 恢复。
        if (Modes.Remember && nh && Modes.ClickedTo(nh)) {
            Modes.Mem[nh] := Modes.ClickMode
            Util.LogInfo("点击跨窗口：焦点落到 " nh "，记为 " Modes.ClickMode " 模式")
        }

        ; (2) 退出当前模式（原有行为）
        if (Modes.FocusExit && Modes.Current != "base") {
            Modes.Reason := "focus"
            fn := Modes.Impl.Has(Modes.Current) ? Modes.Impl[Modes.Current] : 0
            Util.LogInfo("前台窗口变了（" Modes.Field(c, "name") "），退出 " Modes.Current " 模式")
            if (fn)
                fn.Call()
            else
                Modes.To("base", "focus")
            Modes.Reason := "hotkey"        ; 别把这个原因漏给下一次热键切换
        }

        ; (3) 恢复新窗口上次的模式（没记录就保持 base）
        if (!Modes.Remember)
            return
        if (!nh)
            return
        want := Modes.Mem.Has(nh) ? Modes.Mem[nh] : "base"
        if (want = "base" || want = Modes.Current)
            return
        ; 用户在**这个窗口**里主动退出过 → 记忆不可信（可能是窗口重建后从窗口状态写回来的），
        ; 直接抹掉这条记忆，不再恢复。见 Modes.Exited 的说明。
        if (Modes.HasTomb(nh)) {
            Util.LogInfo("窗口 " nh " 记的是 " want "，但用户已主动退出过，跳过恢复并抹掉记忆")
            Modes.Mem.Delete(nh)
            Modes.ClearTomb(nh)
            return
        }
        if (!Modes.Resume.Has(want)) {
            Util.LogWarn("窗口 " nh " 记的是 " want "，但没有模块注册恢复入口")
            return
        }
        Util.LogInfo("恢复窗口 " nh " 上次的 " want " 模式")
        try Modes.Resume[want].Call()
        catch as err
            Util.LogError("恢复模式失败（" want "）：" err.Message)
        ; 对齐记忆钥匙：恢复入口里的 Modes.Enter 记的是"此刻的前台窗口"，
        ; 而"隐藏再显示"型窗口（WT 自动隐藏 / quake）在恢复瞬间前台可能还是上一个窗口，
        ; CurHwnd 就会记到别人身上 —— 之后在那个窗口按 Esc 删的是别人的钥匙，
        ; 这个窗口的 mouse 记忆还在，下次回来又被拽进模式（B1 的根因之一）。
        ; 这里一律以"我们正在恢复的那个窗口" nh 为准重新对齐。
        if (Modes.Current != "base" && Modes.CurHwnd != nh) {
            if (Modes.CurHwnd && Modes.Mem.Has(Modes.CurHwnd))
                Modes.Mem.Delete(Modes.CurHwnd)
            Modes.CurHwnd := nh
            if (Modes.Remember && Modes.Remembers(Modes.Current))
                Modes.Mem[nh] := (Modes.Current = "visual") ? "normal" : Modes.Current
            Util.LogDebug("恢复后对齐窗口记忆：CurHwnd → " nh)
        }
    }

    ; 窗口销毁 → 把它那条记忆删掉，别让 hwnd 复用后"继承"上一个窗口的模式
    static OnDestroy(c) {
        if (!Modes.Remember)
            return
        h := Modes.Field(c, "hwnd")
        ; v1.6.3：弹出层销毁时不能删主窗口的记忆（它的根拥有者是主窗口）
        if (h && Modes.Root(h) != h)
            return
        if (h && Modes.Mem.Has(h)) {
            Modes.Mem.Delete(h)
            Util.LogDebug("窗口 " h " 已销毁，删掉它的模式记忆")
        }
        ; 墓碑按身份令牌记，窗口销毁时**不能**跟着删：WT 自动隐藏这类窗口会藏/重建，
        ; 一旦连同墓碑一起清掉，重建后又会被窗口状态里的 mouse 拽回去。
        ; 只在 hwnd 真的被回收给别人时才需要清（这里无从判断，宁可留着：
        ; 用户下次主动进模式会拆碑，见 Modes.To）。
    }
}

; 前台变化事件的"顶层具名"入口（见 Modes.Subscribe 里的说明）
; v1.6.3：Modes.Trace 打开时，把"事件发生 → 派发开始 → 处理结束"三段耗时写进日志
FocusHook(e) {
    t0 := A_TickCount
    Modes.OnFocus(e)
    if (!Modes.Trace)
        return
    evT := Events.Field(e, "time")
    lag := evT ? (t0 - evT) : -1
    Util.LogDebug("切窗口耗时：事件→派发 " lag "ms，处理 " (A_TickCount - t0) "ms"
           . "（当前模式 " Modes.Current "）")
}
; 窗口销毁事件的顶层入口（同上：静态方法对象不能直接当回调）
DestroyHook(e) => Modes.OnDestroy(e)

; Modes.On("normal") 返回的小句柄，只为了让写法读起来像句子
class ModeHook {
    __New(mode) {
        this.Mode := mode
    }
    Enter(fn) => Modes.Add(this.Mode, "enter", fn)
    Leave(fn) => Modes.Add(this.Mode, "leave", fn)
}


