; ============================================================
; modules/Mouse.ahk —— 用键盘控制鼠标（v1.2：移植 neo-mousekeys 的移动/滚轮/指示器）
;
; v1.8.0：v1.4 的两个"隐藏光标"选项（IdleHideSeconds / HideOnLeave）删除，
;   原因见文件末尾 v1.8.0 说明与 lib\Indicator.ahk 文件头 —— 用 idle.cur
;   顶替系统光标本身就是"光标消失"的根因。
;
; 键位：hjkl 移动、Space 按住左键、f 左键、g 右键。v1.2 新增（都在鼠标模式内）：
;   u / n     滚轮上 / 下（按住连续滚）
;   y / i     滚轮左 / 右
;   Shift     减速档（光标 ×SlowFactor，滚轮切到慢速档）
;   Esc       退出（不切输入法；切英文仍然是基础层的 *Esc）
;
; 每轮做的事（顺序照 neo 的 main.ahk）：
;   1. 算 dt（真实毫秒，不是 TickMs）—— 改 TickMs 手感不变
;   2. 修饰键门控（Ctrl/Win 按住 → 当作没有方向，按键照常走系统）
;   3. 方向求和（hjkl 各自 ±1，正反同按自然为 0）
;   4. Model.Step：两个模型二选一（dll 时间积分 / ahk 旧模型）→ 位移
;   5. Wheel.Step：档位 → 单位累加 → 投消息给前台窗口（v1.6.2，不再按指针派发）
;   6. 空闲计时：超时自动退出
;
; v1.8.0 删掉"隐藏态"（idle.cur / HideCursor / 一动就还原 的 120ms 轮询）：
; 它把**系统**箭头和 I 形光标换成 idle.cur —— 实测那是个 7×7 的小圆点
; （37/1024 像素），于是"光标消失"：只有系统解析光标的位置变圆点，应用自带
; 光标的控件（Chromium 的手型等）照常显示，所以表现为"同一窗口里有的地方正常、
; 有的地方没了"；又只靠轮询撤销，切窗口 / 键盘驱动移动任一条错过就永久挂着。
; 详见 lib\Indicator.ahk 文件头的实测记录。
; ============================================================

class Mouse {
    ; ---- 配置 ----
    static TickMs := 10
    static MoveMode := "Cursor"      ; Cursor = SetCursorPos / Send = MouseMove R
    static Dbg := false              ; [Mouse] DragTrace=1：每帧写 mouse-trace.log
    static SlowFactor := 0.2
    static IdleSeconds := 30
    static SlowKey := "Shift"
    static ModPause := ["LCtrl", "RCtrl", "LWin", "RWin"]
    ; v1.8.3：进模式时把光标收进"作用的窗口"。指针已经在窗口客户区里就不动
    ;（用户可能正是把指针放在了那个按钮上，别抢人家的位置）。
    static CenterOnEnter := true
    static CenterLog := ""           ; 上一次居中做了什么（自检/日志用）

    ; ---- 键位：只有一份（动作名 → 生效键名）----
    ; 以前这里是 9 个 static KeyXxx 字段，Declare 里再从 KB.Bind 的返回值一个个赋过去，
    ; 等于同一组键声明两遍（还因此漏过 u/n/y）。v1.5 起只有这张表：
    ;   · 生产路径：Declare 里 Mouse.K := KB.Bind(...)（键名已按 keys.ini 覆盖）
    ;   · 测试路径：Mouse.SetKeys(Map("left","h", ...))，不注册任何热键
    static K := Map()
    static Binds := 0        ; 兼容旧名字：就是 Mouse.K
    static HoldKeys := []    ; 我们"按住"过的键（GuardBlock ∪ GuardWatch），ClearKeys 用

    static Key(name) => (Mouse.K.Has(name) ? Mouse.K[name] : "")
    static SetKeys(pairs) {
        Mouse.K := Map()
        for name, k in pairs
            if (k != "")
                Mouse.K[name] := k
        Mouse.Binds := Mouse.K
        all := []
        for name, k in Mouse.K
            all.Push(k)
        Mouse.HoldKeys := Mouse.Uniq(all, [])
        return Mouse.K
    }

    ; 去重合并两组键名（大小写无关，保留首个写法）
    static Uniq(a, b) {
        seen := Map(), out := []
        for group in [a, b]
            for k in group {
                lk := StrLower(k)
                if (k = "" || seen.Has(lk))
                    continue
                seen[lk] := 1
                out.Push(k)
            }
        return out
    }

    ; ---- 运行状态 ----
    static VX := 0                   ; 兼容旧字段，保留给测试读
    static VY := 0
    static Running := false
    static TickCount := 0
    static LastTick := 0
    static LastMove := 0
    static LastHealth := 0           ; v1.8.1：上一次"光标还在不在"检查的时刻
    static LeftHeld := false
    static RightHeld := false        ; 右键是否是我们按下的（v1.4.1：退出时不再盲发 RIGHTUP）
    static EvLog := 0                ; 非 0 时把 Ev 的参数记进这里，不真发（自检用）
    static NativeWarned := Map()     ; 按决策类别去重 Rust FFI 失败日志
    static TickError := {Count: 0, Message: "", LoggedAt: 0, Interval: 5000}
    static LeaveError := {Count: 0, Message: "", LoggedAt: 0, Interval: 5000}
    static ExitHookInstalled := false
    static TickFn := (*) => Mouse.SafeTick()
    static TickPerfLast := 0       ; Perf QPC 起点：上一次 SafeTick 入口，0 表示不统计间隔

    ; ---- v1.4.5：最低层吞键（KeyGuard） ----
    static UseGuard := true
    static Guard := false            ; 钩子当前是否挂着
    static GuardBlock := []          ; 完全吞掉（纯吞键：移动 / 滚轮 / 补吞的字母）
    static GuardWatch := []          ; 只吞自动重复（要回调的键）
    static Swallowed := 0            ; 补吞了多少个键（Declare 时算出来，日志里能看到）

    ; 按键状态的唯一读取口。
    ; 正常运行时就是物理态 GetKeyState(k,"P")；
    ; 自检时把 TestKeys 设成 Map（k → 0/1），用来在"没有真键盘"的情况下
    ; 跑通整条 Tick → Motion → SetCursorPos 链路
    ; （keybd_event 注入的键物理态为 0，AHK 钩子不认，实测过）。
    static TestKeys := 0
    static Phys(k) {
        if (IsObject(Mouse.TestKeys)) {
            if (Mouse.TestKeys.Has(k))
                return Mouse.TestKeys[k]
            ; "Shift" 这类泛称：左右任一按着都算（真机 GetKeyState 就是这个语义）
            if (k = "Shift" || k = "Ctrl" || k = "Alt" || k = "Win") {
                for side in ["L", "R"]
                    if (Mouse.TestKeys.Has(side . k))
                        return Mouse.TestKeys[side . k]
            }
            return 0
        }
        ; v1.4.5：鼠标模式挂着 KeyGuard 时，被它独占的键 AHK 钩子根本收不到，
        ; GetKeyState 永远是 0 —— 必须问 KeyGuard 要状态，否则光标不动。
        if (KeyGuard.Active) {
            if (k = "Shift" || k = "Ctrl" || k = "Alt" || k = "Win") {
                for side in ["L", "R"] {
                    vk := 0
                    try vk := GetKeyVK(side . k)
                    if (vk && KeyGuard.IsDown(vk))
                        return 1
                }
                return GetKeyState(k, "P") ? 1 : 0
            }
            vk := 0
            try vk := GetKeyVK(k)
            if (vk && KeyGuard.Block.Has(vk))
                return KeyGuard.IsDown(vk)
        }
        return GetKeyState(k, "P") ? 1 : 0
    }

    static Declare() {
        Mouse.TickMs := Mouse.ClampInt(Config.Num("Mouse", "TickMs", 10), 8, 33)
        Mouse.MoveMode := StrLower(Config.Get("Mouse", "MoveMode", "Cursor"))
        Mouse.Dbg := Config.Bool("Mouse", "DragTrace", 0)
        Mouse.SlowFactor := Config.Num("Mouse", "SlowFactor", 0.2)
        Mouse.IdleSeconds := Config.Num("Mouse", "IdleSeconds", 30)
        Mouse.SlowKey := Config.Get("Mouse", "SlowKey", "Shift")
        Mouse.ModPause := Mouse.ParseMods(Config.List("Mouse", "ModPause", "Ctrl,Win"))
        ; v1.4.5：最低层吞键钩子（WH_KEYBOARD_LL）。设 0 就退回"纯热键吞键"，
        ; 万一哪天钩子和别的软件打架，这个是逃生门。
        Mouse.UseGuard := Config.Bool("Mouse", "GuardHook", 1)
        ; v1.8.3：进模式自动把光标收进目标窗口（0 = 关掉，指针完全由用户负责）
        Mouse.CenterOnEnter := Config.Bool("Mouse", "CenterOnEnter", 1)

        ; v1.4.6：位移模型二选一 —— dll（acc_model.dll，按时间积分、慢起步）
        ; 或 ahk（旧 neo 模型）。DLL 载入失败会自动退回 ahk，不会让模式失效。
        MV := Model.Init(Config.Get("Mouse", "Model", "dll")
                       , Config.Get("Mouse", "ModelDll", "acc_model.dll")
                       , Config.Num("Mouse", "SpeedRatio", 2000)
                       , Config.Num("Mouse", "SpeedMax", 2000)
                       , Config.Bool("Mouse", "StopOnRelease", 1)
                       , Config.Num("Mouse", "SpeedInitial", 400)
                       , Config.Num("Mouse", "SpeedAccel", 1.175))
        try Util.LogInfo("位移模型=" MV (MV = "dll" ? "（" Accel.Version "）" : ""))
        Wheel.Configure(Config.Num("Mouse", "WheelNormal", 20)
                      , Config.Num("Mouse", "WheelSlow", 2)
                      , Config.Bool("Mouse", "WheelInertia", 1)
                      , Config.Num("Mouse", "WheelDecay", 0.85)
                      , Config.Get("Mouse", "WheelTarget", "auto"))

        ; v1.4.4：默认**不再**在文本框里让位。
        ; 原来是 1（守卫 nottext）：在记事本 / 地址栏 / 任何输入框里按下 Alt+Space 时，
        ; 热键条件不成立 → 直接落到系统，弹出窗口菜单，用户以为"鼠标模式坏了"
        ; （实测就是记事本里按 Alt+Space 没反应）。要旧行为把 [Mouse] GuardTextInput 设 1。
        guardText := Config.Bool("Mouse", "GuardTextInput", 0)
        KB.Modal := Config.Bool("Mouse", "Modal", 1)

        ; 指示器：自检模式下绝不能碰系统光标
        if (!App.DryRun)
            Indicator.Init(Config.Bool("Mouse", "Indicator", 1)
                         , Config.Get("Mouse", "IndicatorScope", "arrow"))

        ; ---- 声明（一个键只在这里出现一次；键名、Shift 变体、抬起事件全自动派生） ----
        ; Tick / WheelDir / ClearKeys 读的键名来自 Bind 的返回值（Mouse.K），
        ; 所以热键和轮询用的是同一份键名，不存在第二份来源。
        ; shift: 1 = 额外吞掉 Shift+键：Shift 是我们的减速键，不吞掉的话
        ; 按住 Shift 慢速移动时字母会漏进前台程序（neo 的
        ; SystemAllowShiftHotkeys 就是干这个的）。
        tbl := {
            ; ---- 进出 ----
            ; Alt+Space 进（原来是 Home；Home 还给了文本编辑）。
            ; v1.4.4：默认在文本框里也抢（GuardTextInput 默认 0），
            ; 否则在记事本里按 Alt+Space 只会弹窗口菜单、进不了模式。
            enter:      {key: "!Space", desc: "进入鼠标键模式（Alt+Space）", mode: "*"
                       , guard: guardText ? "nottext" : "", fn: (*) => Mouse.Enter()},
            leave:      {key: "End", desc: "退出鼠标键模式（End）", mode: "*"
                       , guard: "inmouse", fn: (*) => Mouse.Leave()},
            exit:       {key: "Esc", desc: "退出鼠标键模式（Esc）", mode: "mouse"
                       , fn: (*) => Mouse.Leave()},

            ; ---- 移动：只吞键，真正位移由 Tick 读物理键完成 ----
            left:       {key: "a", desc: "鼠标键模式：吞键（左）", mode: "mouse", shift: 1},
            down:       {key: "s", desc: "鼠标键模式：吞键（下）", mode: "mouse", shift: 1},
            up:         {key: "w", desc: "鼠标键模式：吞键（上）", mode: "mouse", shift: 1},
            right:      {key: "d", desc: "鼠标键模式：吞键（右）", mode: "mouse", shift: 1},

            ; ---- 滚轮：同样只吞键 ----
            wheelUp:    {key: "k", desc: "鼠标键模式：吞键（上滚）", mode: "mouse", shift: 1},
            wheelDown:  {key: "j", desc: "鼠标键模式：吞键（下滚）", mode: "mouse", shift: 1},
            wheelLeft:  {key: "h", desc: "鼠标键模式：吞键（左滚）", mode: "mouse", shift: 1},
            wheelRight: {key: "l", desc: "鼠标键模式：吞键（右滚）", mode: "mouse", shift: 1},

            ; ---- 点击 ----
            leftDown:   {key: "Space", desc: "鼠标键模式：左键按下", mode: "mouse"
                       , fn: (*) => Mouse.LeftDown()
                       , up: (*) => Mouse.LeftUp(), upDesc: "鼠标键模式：左键松开"},
            click:      {key: "i", desc: "鼠标键模式：左键单击", mode: "mouse"
                       , fn: (*) => Mouse.LeftClick()},
            rightClick: {key: "o", desc: "鼠标键模式：右键单击", mode: "mouse"
                       , fn: (*) => Mouse.RightClick()},
            ; ---- v1.7.0（T7）：抓窗口 ----
            ; p 抓住当前窗口，之后 hjkl/wasd 移动的是光标，窗口按抓住时的偏移跟着走，
            ; 再按 p 放下。最大化窗口会先自动还原。
            drag:       {key: "p", desc: "鼠标键模式：抓住/放下窗口（p）", mode: "mouse"
                       , fn: (*) => Mouse.DragToggle()},
            copy:       {key: "y", desc: "鼠标键模式：发送Ctrl+c", mode: "mouse"
                       , fn: (*) => Mouse.GetCopy()},
        }

        ; 全模态模式里没绑的裸键必须"什么也不做"：Modal=1 只拦得住别的模块的
        ; 绑定，拦不住"字母直接漏进前台程序"（v1.4 用户实测的 26 个字母漏键）。
        ;
        ; v1.4.5：名单不再手写。原来是写死 "abcdemopqrstvwxz"，键位一改
        ; （线下把移动换成 a/s/w/d、滚轮换成 k/j/h/l）名单就漏了 u/n/y，
        ; 于是这三个键在鼠标模式里"既不移动也不吞"，直接漏进前台程序。
        ; SwallowRest 会按**当前键表**算出"没用到的字母/数字"全吞。
        if (KB.Modal && Config.Bool("Mouse", "Swallow", 1))
            Mouse.Swallowed := KB.SwallowRest("mouse", tbl, "鼠标键模式", "mouse")

        ; 键位的唯一来源：KB.Bind 的返回值（键名已按 keys.ini 覆盖）。
        ; 之后 Tick / WheelDir / ClearKeys / 测试全部走 Mouse.Key(name)，不再有第二份字段。
        Mouse.Binds := KB.Bind("mouse", {}, tbl)
        Mouse.K := Mouse.Binds

        ; 切回这个窗口时，Core 用这个入口把 mouse 模式恢复回来
        Modes.SetResume("mouse", () => Mouse.Enter())

        ; ---- v1.4.5：算出"钩子要吞的键" ----
        ; Block：纯吞键（移动 / 滚轮 / 补吞的字母数字）→ 按下就在钩子里扔掉，
        ;        连自动重复一起吞。位移靠 Tick 轮询 KeyGuard.IsDown()。
        ; Watch：要回调的键（Space / f / g / Esc）→ 首次放行给热键，
        ;        只吞自动重复（按住不会变成连击，也不会漏出字母）。
        block := [], watch := []
        for name in tbl.OwnProps() {
            row := tbl.%name%
            eff := Mouse.Binds.Has(name) ? Mouse.Binds[name] : ""
            if (eff = "")
                continue
            pure := !row.HasOwnProp("fn") && !row.HasOwnProp("up")
            for k in StrSplit(eff, "|") {
                k := Trim(k)
                if (k = "" || RegExMatch(k, "[\^!\+#<>]"))
                    continue
                if (pure) {
                    block.Push(k)
                    if (row.HasOwnProp("shift") && row.shift && KB.PlainKey(k))
                        block.Push("+" k)
                } else
                    watch.Push(k)
            }
        }
        ; v1.4.5 实测坑：物理上 f 与 F 是**同一个 VK**（f / shift 变体只差一个字符）。
        ; SwallowRest 会给"没绑的 Tx 的 shift 变体"补一条吞键行，于是同一个 VK
        ; 可能同时出现在 Block（吞）和 Watch（放行给热键）里 —— 钩子先判 Block，
        ; 结果 f 单击彻底没反应。规则：**同一个 VK 以 Watch 为准**，Shift 变体
        ; 交给 AHK 那层去吞（热键 "F" 就是 +f，实测只会命中 +f，不会误触裸键）。
        wset := Map()
        for k in watch {
            vk := 0
            try vk := GetKeyVK(k)
            if (vk)
                wset[vk] := 1
        }
        if (wset.Count) {
            keep := []
            for k in block {
                vk := 0
                try vk := GetKeyVK(k)
                if (!vk || !wset.Has(vk))
                    keep.Push(k)
            }
            block := keep
        }
        Mouse.GuardBlock := block
        Mouse.GuardWatch := watch
        ; ClearKeys 要补抬的键 = 两张表的并集（去重）。不再手写第二份名单。
        Mouse.HoldKeys := Mouse.Uniq(block, watch)

        ; 切窗口自动回主模式：登记"鼠标模式怎么退"
        Modes.OnLeave("mouse", (*) => Mouse.Leave())
    }

    static GetCopy() {
        Send("^{c}")
        Util.Tip("复杂成功!")
    }

    ; ---------- 进模式：把光标收进"作用的窗口" ----------
    ; 用户要的行为：进 mouse 模式时，如果指针不在当前作用的窗口里，就把它放到窗口中心；
    ; 已经在窗口里就什么都不做（不要抢用户刚放好的位置）。
    ;
    ; 判定用**客户区**（WinGetClientPos），不用窗口矩形：标题栏/边框那一条不是"能用
    ; 鼠标操作的地方"，指针停在标题栏上算"不在里面"，会被收进中心 —— 这正是想要的。
    ; 目标是 WindowIdentity.Effective()，不是裸 WinActive：托盘溢出窗那类"前台不换"的
    ; 外壳弹层，用它才认得出真正的操作对象。
    ;
    ; 坐标系（2026-12-23 真机实测，别再靠猜）：本进程里 `WinGetClientPos` / `DllCall("GetCursorPos")`
    ; / `DllCall("SetCursorPos")` 是**同一套坐标**，三方 1:1 对应 —— 客户区 280,64 1182x782 的
    ; 中心算出 871,455，设完之后 GetCursorPos 与 GetPhysicalCursorPos 都读到 871,455。所以这里
    ; 直接传，不要乘 1.25。
    ; 坑在**外部验证**：PowerShell 那边读到的光标是 0.8× 的虚拟化坐标（它自己的 DPI 感知不同），
    ; 用 PS 去核对会得出"偏到左上角 80%"的假结论。要验就用同一个 AHK 进程读。
    static SnapToWindow() {
        Mouse.CenterLog := ""
        h := WindowIdentity.Effective()
        if (!h || !WinExist("ahk_id " h))
            return false
        ; 自己的窗口（设置台、提示条、ModeBar）永远不是"作用的窗口"
        try {
            if (WinGetPID("ahk_id " h) = ProcessExist())
                return false
        }
        cx := 0, cy := 0, cw := 0, ch := 0
        try WinGetClientPos(&cx, &cy, &cw, &ch, "ahk_id " h)
        if (cw <= 0 || ch <= 0)
            try WinGetPos(&cx, &cy, &cw, &ch, "ahk_id " h)   ; 最小化时客户区是 0
        if (cw <= 0 || ch <= 0) {
            Mouse.CenterLog := "目标窗口没有可用矩形，跳过"
            return false
        }
        p := Mouse.CursorXY()
        if (p.X >= cx && p.X < cx + cw && p.Y >= cy && p.Y < cy + ch) {
            Mouse.CenterLog := "已经在窗口内（" p.X "," p.Y "），跳过"
            return false
        }
        tx := cx + cw // 2
        ty := cy + ch // 2
        DllCall("SetCursorPos", "Int", tx, "Int", ty)
        Mouse.LastMove := A_TickCount
        Mouse.CenterLog := "光标 " p.X "," p.Y " 不在窗口 " cx "," cy " " cw "x" ch " 内 → 居中到 " tx "," ty
        try Util.LogDebug("鼠标模式：" Mouse.CenterLog)
        return true
    }

    ; ---------- 模式切换 ----------
    static Enter(*) {
        if (Modes.Current = "mouse")
            return
        if (!Modes.CanEnter("mouse")) {
            Util.LogInfo("当前窗口已禁用 mouse 模式，跳过进入")
            return
        }
        ; 注意：这里**不**补抬任何键。进模式的键（Alt+Space）还按着修饰键，
        ; 乱发一堆 up 只会把 Alt+x 灌进前台窗口。真正的补抬在 Leave 里按
        ; "确实按住过的键"精确做。
        Model.Reset()
        Wheel.Reset()
        Mouse.LeftHeld := false
        Mouse.LastTick := A_TickCount
        Mouse.ResetTickPerf()
        Mouse.LastMove := A_TickCount
        Mouse.LeftHeld := false
        Mouse.RightHeld := false
        Modes.Enter("mouse")            ; v1.6：状态 + 派发 enter 钩子 + 订阅窗口事件
        ModeBar.Hide()
        ; v1.8.3：把光标收进"作用的窗口"（已在里面就不动）。放在皮肤之前：
        ; 某些应用在指针移入时会按位置换系统光标，先落位再上皮肤，少一次来回。
        if (Mouse.CenterOnEnter)
            try Mouse.SnapToWindow()
        ; v1.8.0：**强制**重注入皮肤（Indicator.Skin），不比较"我们记的状态"。
        ; 这条路上来的人可能是：第一次进、切窗口恢复、托盘唤起、刚从崩溃里爬回来，
        ; 系统光标里现在挂着什么都不确定；重注入一次才是确定的。
        useBefore := Indicator.Use
        if (useBefore && !Indicator.Skin("main"))
            Util.LogWarn("进入鼠标模式时皮肤没换上，已还原系统光标（不会留半截光标）")
        ; v1.4.5：进模式就挂最低层吞键钩子（挡"按住/hold 漏原始字母"）
        ; v1.7.0（T3）：吞键总开关关掉时干脆不装钩子（用户明确要"不吞键"）
        ; v1.8.8（B2）：退出键（Esc）作为陷阱键交给钩子 —— 钩子层直接吞掉、Tick 派发。
        ; 热键层那条 exit 声明保留作兜底（钩子没装上时才走它）。
        Mouse.Guard := (Mouse.UseGuard && SwallowLog.Master)
                     ? KeyGuard.Start(Mouse.GuardBlock, Mouse.GuardWatch, Mouse.Key("exit")) : false
        if (Mouse.UseGuard && SwallowLog.Master && !Mouse.Guard)
            Util.LogWarn("KeyGuard 钩子安装失败，退回纯热键吞键（可能漏键）")
        if (!Mouse.Running) {
            Mouse.Running := true
            SetTimer(Mouse.TickFn, Mouse.TickMs)
        }
        Util.LogInfo("进入鼠标键模式")
        ; v1.8.2：提示文字以前是手写的（hjkl / unyi / f,g），改键或改默认键之后
        ; 它就成了"最容易信、也最容易过期"的一份键位表 —— 用户正是按它按键然后
        ; 发现"键位偏移"。现在按**生效键位**拼，永远跟着 Mouse.K 走。
        Util.Tip(Mouse.TipText(), 2400)
    }

    ; 提示条上的键位：一个都不手写，全部取 KB.Bind 返回的生效键名
    static TipText() {
        ; 取键必须容忍"表里没有"：测试/局部装配会用 SetKeys 只塞几个名字
        ; （如 dragwin 只给移动键），直接 k["click"] 会抛 "no value" 并弹错误框。
        return "鼠标键模式：" Mouse.TipKey("left") Mouse.TipKey("down") Mouse.TipKey("up") Mouse.TipKey("right") " 移动 / "
             . Mouse.TipKey("wheelUp") Mouse.TipKey("wheelDown") " 滚动 / Shift 慢速 / "
             . Mouse.TipKey("leftDown") " 按住=左键 / " Mouse.TipKey("click") "/" Mouse.TipKey("rightClick") " 左右键 / "
             . Mouse.TipKey("drag") " 搬窗口 / Esc 退出"
    }
    static TipKey(name) {
        k := Mouse.K
        return (IsObject(k) && k.Has(name)) ? k[name] : ""
    }

    static Leave(*) {
        if (Modes.Current != "mouse")
            return
        Util.GuardCall(Mouse.LeaveError, "Mouse.Leave 停止 Tick 失败", (*) => SetTimer(Mouse.TickFn, 0))
        Mouse.Running := false
        Util.GuardCall(Mouse.LeaveError, "Mouse.Leave 结束窗口拖拽失败", (*) => DragWin.End())
        Mouse.VX := 0
        Mouse.VY := 0
        Mouse.ReleaseInput()
        Util.GuardCall(Mouse.LeaveError, "Mouse.Leave 重置移动模型失败", (*) => Model.Reset())
        Util.GuardCall(Mouse.LeaveError, "Mouse.Leave 重置滚轮状态失败", (*) => Wheel.Reset())
        Util.GuardCall(Mouse.LeaveError, "Mouse.Leave 退出模式状态失败", (*) => Modes.Leave())
        ; v1.8.0：退出一律还原系统光标（幂等，不看 Active）。
        ; 以前这里可以配 HideOnLeave=1 留一个 idle.cur 的"隐藏态"——
        ; 那是个 7×7 小圆点，顶替的是**系统**箭头/I 形光标，看着就是"光标没了"，
        ; 而且只靠 120ms 轮询撤销，切窗口/键盘移动任一条错过就永久挂着。
        Util.GuardCall(Mouse.LeaveError, "Mouse.Leave 还原系统光标失败", (*) => Indicator.Restore())
        Util.LogInfo("退出鼠标键模式")
        Util.GuardCall(Mouse.LeaveError, "Mouse.Leave 关闭提示失败", (*) => Util.Tip(0, 0))
    }

    static CursorXY() {
        pt := Buffer(8, 0)
        DllCall("GetCursorPos", "Ptr", pt)
        return {X: NumGet(pt, 0, "Int"), Y: NumGet(pt, 4, "Int")}
    }

    ; 鼠标模式把 hjkl 吞掉了，万一某次抬起没送到（切窗口、脚本重载、
    ; 按住 Shift 时 Up 事件不匹配），物理状态会一直是"按下"。
    ;
    ; v1.5.1 的三个坑（用户实测"多进几次鼠标模式会按下很多 Ctrl+Alt"）：
    ;  ① 原来把整张吞键名单（46 个键）全部补抬一遍 —— 而进模式的热键是 Alt+Space，
    ;     Alt 还按着，于是这 46 个 {x up} 全变成 **Alt+x** 灌进前台窗口，
    ;     看起来就是"按下了一堆 Ctrl/Alt"。→ 只补抬"此刻真的按住"的键
    ;     （KeyGuard.Down，调用方在 Stop 之前取好传进来）。
    ;  ② 一个键一次 Send（46 次）。AHK 每次 Send 都会把物理按住的修饰键松开再按回去，
    ;     于是额外多出一串修饰键事件 → 改成一次 Send 发完。
    ;  ③ HoldKeys 里的 "+j" / "+i" 是 Shift 变体，物理上就是 j / i，重复发只会顺带按 Shift。
    ;     → 只发基础键名，并去重。
    ; list 为空 = 没有已知按住的键 = 什么都不发（绝大多数情况就是 0 次按键）。
    static ClearKeys(list := 0) {
        if (!IsObject(list))
            return
        seen := Map()
        s := ""
        for k in list {
            k := Trim(k)
            if (k = "" || seen.Has(k))
                continue
            seen[k] := 1
            s .= "{" k " up}"
        }
        if (s != "")
            Send(s)
    }

    ; Leave 与 OnExit 共用的输入收尾。每一步都可能因钩子结构、FFI 或 SendInput 异常失败，
    ; 但不能跳过后续摘钩、鼠标键抬起和已知键盘键补抬；DownNames 必须先于 Stop 读取。
    static ReleaseInput() {
        stuck := []
        Util.GuardCall(Mouse.LeaveError, "Mouse 收尾读取按住键集合失败"
            , (*) => stuck := KeyGuard.DownNames())
        Util.GuardCall(Mouse.LeaveError, "Mouse 收尾卸载键盘钩子失败"
            , (*) => KeyGuard.Stop())
        Util.GuardCall(Mouse.LeaveError, "Mouse 收尾释放鼠标按键失败"
            , (*) => Mouse.Release())
        Util.GuardCall(Mouse.LeaveError, "Mouse 收尾补抬键盘按键失败"
            , (*) => Mouse.ClearKeys(stuck))
    }

    ; ---------- 每轮 ----------
    ; SetTimer 入口只做异常隔离：Tick 是 8~33ms 级高频回调，未捕获异常会弹模态框并
    ; 打断鼠标模式。这里不猜测失败阶段、不自动 Leave，只限流记录并保留计数供测试/诊断。
    static ResetTickPerf() {
        Mouse.TickPerfLast := 0
    }

    static SafeTick(*) {
        ; Perf 默认关闭时 Now() 返回 0，这里只剩两次整数赋值和一次分支。
        ; interval 量的是定时器回调入口间隔，work 量的是 GuardTimer+Tick 同步耗时；
        ; 异常被 GuardTimer 吞掉时 finally 仍记录该帧，不改变异常隔离/不停表语义。
        perfStart := Perf.Now()
        if (perfStart && Mouse.TickPerfLast)
            Perf.Mark("mouse.tick.interval", Mouse.TickPerfLast)
        Mouse.TickPerfLast := perfStart
        try {
            Util.GuardTimer(Mouse.TickError
                , "Mouse.Tick 定时器异常已隔离，未自动退出鼠标模式"
                , (*) => Mouse.Tick())
        } finally {
            Perf.Mark("mouse.tick.work", perfStart)
        }
    }

    static Tick(*) {
        Mouse.TickCount += 1
        ; v1.8.8（B2）：退出键在钩子层被吞了，这里把它兑现成"退出模式"。
        ; 放在模式判断**之前**：哪怕模式已经被别处退掉，也要把这个标记吃掉，
        ; 否则它会留到下一次进模式，一进去就自己退。
        if (KeyGuard.TakeTrap()) {
            if (Modes.Current = "mouse")
                Util.LogDebug("鼠标模式：钩子层接到退出键（陷阱键）→ 退出")
            Mouse.Leave()
            return
        }
        if (Modes.Current != "mouse")
            return

        now := A_TickCount
        rawDt := now - Mouse.LastTick
        Mouse.LastTick := now
        dt := NativeRuntime.ClampDt(rawDt, Mouse.TickMs)
        if (dt = "") {
            Mouse.WarnNative("dt")
            dt := Mouse.TickMs
        }

        ; v1.8.1：光标自愈看门狗（200ms 一次，代价 = 1 次 GetCursorInfo）。
        ; 用户实测：① Windows/应用把光标藏起来后进鼠标模式 —— 光标一直不出现；
        ; ② Chromium 类应用某些控件上光标"消失"（句柄被我们换系统光标时销毁了）。
        ; 两种都在 Indicator.Heal() 里治，这里只负责按节奏看一眼。
        if (now - Mouse.LastHealth > 200) {
            Mouse.LastHealth := now
            Indicator.Heal("鼠标模式")
        }

        ; 全局让位（config 排除名单）：不动、不滚，交给系统
        if (!Apps.Excluded()) {
            ; 左键自愈：物理键已经抬起，但我们没收到 Up 事件 → 主动抬
            kLD := Mouse.Key("leftDown")
            if (Mouse.LeftHeld && kLD != "") {
                ; 仅在原条件会读取 Phys 时取一次态，短路顺序不变；是否补抬由 Rust 判定。
                boundDown := Mouse.Phys(kLD)
                healLD := false
                healDecision := NativeRuntime.ButtonNeedsHeal(true, boundDown)
                if (healDecision = "")
                    Mouse.WarnNative("btn-heal")
                else
                    healLD := healDecision
                if (healLD)
                    Mouse.LeftUp()
            }

            slow := (Mouse.SlowKey != "" && Mouse.Phys(Mouse.SlowKey))
            gated := Mouse.ModDown()
            factor := 1.0

            ; 物理键读取仍在 AHK；四向求和与慢速倍率使用 Rust 纯决策。
            kL := Mouse.Key("left"), kR := Mouse.Key("right")
            kU := Mouse.Key("up"),   kD := Mouse.Key("down")
            pL := (kL != "") ? Mouse.Phys(kL) : 0
            pR := (kR != "") ? Mouse.Phys(kR) : 0
            pU := (kU != "") ? Mouse.Phys(kU) : 0
            pD := (kD != "") ? Mouse.Phys(kD) : 0

            dirX := 0
            dirY := 0
            xy := NativeRuntime.AxisXY(pL, pR, pU, pD)
            if (xy = "") {
                Mouse.WarnNative("axis")
            } else {
                dirX := xy[1]
                dirY := xy[2]
            }

            speedFactor := NativeRuntime.SpeedFactor(slow, Mouse.SlowFactor)
            if (speedFactor = "")
                Mouse.WarnNative("factor")
            else
                factor := speedFactor

            d := Model.Step(dt, dirX, dirY, factor, gated)
            Mouse.VX := d.X
            Mouse.VY := d.Y
            if (d.X != 0 || d.Y != 0) {
                Mouse.MoveBy(d.X, d.Y)
                Mouse.LastMove := now
                if (Mouse.Dbg) {
                    p := Mouse.CursorXY()   ; v1.7.2：以前写成 Mouse.Pos()（不存在），
                                            ; 一开 DragTrace 就抛错弹框，模式当场卡死
                    Util.WriteTrace("mouse-trace.log", A_TickCount "`tdt=" dt "`tdir=" dirX "," dirY "`td=" d.X "," d.Y
                                 . "`tcursor=" p.X "," p.Y "`tmode=" Mouse.MoveMode
                                 . "`tdrag=" (DragWin.Active ? 1 : 0) "`n")
                }
            }

            wheelDir := Mouse.WheelDir(gated)
            Wheel.Step(dt, wheelDir, slow, gated)
            if (Wheel.Busy())
                Mouse.LastMove := now

            ; v1.7.0（T7）：抓住窗口时，窗口跟着光标走（光标由上面的模型驱动）
            if (DragWin.Active)
                DragWin.Step()
        }

        ; 空闲自动退出（M18）；阈值与毫秒比较由 Rust 纯函数判定。
        idleExpired := false
        idleDecision := NativeRuntime.IdleExpired(Mouse.IdleSeconds, now, Mouse.LastMove)
        if (idleDecision = "")
            Mouse.WarnNative("idle")
        else
            idleExpired := idleDecision
        if (idleExpired) {
            Mouse.Leave()
            Util.Tip("鼠标键模式：空闲 " Round(Mouse.IdleSeconds) " 秒，已自动退出", 1800)
            Util.LogInfo("鼠标键模式：空闲超时退出")
        }
    }

    ; neo 的 wheels.ahk：上下同按 / 左右同按 → 不滚；
    ; 多个方向同时按时的优先级照抄 neo 的 axisMap 顺序（Left, Down, Up, Right）
    static WheelDir(gated) {
        if (gated)
            return ""
        up := Mouse.Phys(Mouse.Key("wheelUp"))
        dn := Mouse.Phys(Mouse.Key("wheelDown"))
        lf := Mouse.Phys(Mouse.Key("wheelLeft"))
        rt := Mouse.Phys(Mouse.Key("wheelRight"))
        code := NativeRuntime.WheelResolve(up, dn, lf, rt)
        if (code = "") {
            Mouse.WarnNative("wheel-dir")
            return ""
        }
        names := ["up", "down", "left", "right"]
        return code >= 0 ? names[code + 1] : ""
    }

    static WarnNative(kind) {
        if (Mouse.NativeWarned.Has(kind))
            return
        Mouse.NativeWarned[kind] := true
        try Util.LogWarn("Mouse.Tick Rust 决策不可用[" kind "]，已采用安全空值：" NativeRuntime.Err)
    }

    static ModDown() {
        for k in Mouse.ModPause
            if (Mouse.Phys(k))
                return true
        return false
    }

    ; Ctrl/Win/Alt → 具体左右键名（GetKeyState 读物理状态）
    static ParseMods(list) {
        out := []
        for item in list {
            switch StrLower(Trim(item)) {
                case "ctrl": out.Push("LCtrl", "RCtrl")
                case "win":  out.Push("LWin", "RWin")
                case "alt":  out.Push("LAlt", "RAlt")
                case "shift": out.Push("LShift", "RShift")
            }
        }
        return out.Length ? out : ["LCtrl", "RCtrl", "LWin", "RWin"]
    }

    ; ---------- 移动输出 ----------
    ; Cursor：GetCursorPos + SetCursorPos（neo 的主路径，最跟手；
    ;   但它是"直接改坐标"，对读 Raw Input 的全屏游戏可能无效）
    ; Send：MouseMove R（走真实输入，兼容性最好）
    static MoveBy(dx, dy) {
        if (App.DryRun)                 ; 自检/离线断言里绝不移动真实光标
            return
        if (Mouse.MoveMode = "send") {
            MouseMove(dx, dy, 0, "R")
            return
        }
        pt := Buffer(8, 0)
        DllCall("GetCursorPos", "Ptr", pt)
        x := NumGet(pt, 0, "Int") + dx
        y := NumGet(pt, 4, "Int") + dy
        DllCall("SetCursorPos", "Int", x, "Int", y)
    }

    static ClampInt(v, lo, hi) => (v < lo) ? lo : (v > hi ? hi : v)

    ; ---------- v1.7.0（T7）：抓窗口 ----------
    static DragToggle(*) {
        if (DragWin.Active) {
            DragWin.End()
            Util.Tip("已放下窗口", 900)
            if (Modes.Current = "mouse")
                Indicator.Set("main")
            return
        }
        if (!DragWin.Toggle())
            return
        Indicator.Set("hold")
        Util.Tip("抓住窗口：hjkl/wasd 移动，再按 p 放下", 1600)
    }

    ; ---------- 点击前记下目标窗口（v1.7.0，T6） ----------
    ; 鼠标模式里点别人的窗口 → 前台变了 → "切窗口回 base"会把刚点进去的窗口踢出模式，
    ; 用户点一下就得重进一次。这里在**点击之前**把光标下的顶层窗口交给 Modes 记账，
    ; 焦点真落过去时 Modes.OnFocus 会把这个窗口的记忆写成 mouse，于是自动恢复。
    ; 自检/EvLog 模式不记（那里没真点击）。
    static Aim(*) {
        if (App.DryRun || Modes.Current != "mouse")
            return
        try Modes.ClickWindow("mouse")
    }

    ; ---------- 按键发送 ----------
    ; 保留 mouse_event：游戏里比 SendInput 的兼容性更好。
    ; EvLog 非 0 时只记账不真发（自检里要断言"退出时到底发了什么"）。
    static Ev(flags) {
        if (Mouse.EvLog !== 0) {
            Mouse.EvLog.Push(flags)
            return
        }
        DllCall("mouse_event", "UInt", flags, "UInt", 0
              , "UInt", 0, "UInt", 0, "UPtr", 0)
    }

    static LeftDown(*) {
        Mouse.Aim()                  ; v1.7.0（T6）：先记下"要点到哪个窗口"
        Mouse.Ev(0x0002)
        Mouse.LeftHeld := true
        Indicator.Set("hold")
    }

    static LeftUp(*) {
        ; v1.5.1：没按下过就别补抬起。
        ; 进模式的热键是 Alt+Space，那只 Space 的"抬起"会落在已经进模式之后，
        ; 命中 Space Up 这条绑定 → 无条件 mouse_event(LBUTTONUP) = 一次凭空抬起，
        ; 前台程序（资源管理器之类）会当成一次点击。和 v1.4 修过的右键那处同源。
        ; Phase 3.7-shadow：先用同一表达式得到是否补发，再只读对照（不改注入）。
        physLUp := GetKeyState("LButton", "P")
        emitLUp := NativeRuntime.ButtonShouldUp(Mouse.LeftHeld, physLUp)
        if (emitLUp = 1)
            Mouse.Ev(0x0004)
        else if (emitLUp = "")
            Mouse.WarnNative("left-up")
        Mouse.LeftHeld := false
        if (Modes.Current = "mouse") {
            Indicator.Set("main")
        }
    }

    static RightDown(*) {
        Mouse.Aim()
        Mouse.Ev(0x0008)
        Mouse.RightHeld := true
    }
    static RightUp(*) {
        ; 未迁移到 ButtonShouldUp：此处历史上是无条件 RIGHTUP，而 Rust 守卫是
        ; held || physical；两者差异仍需真机确认右键菜单/拖拽取消语义后再切换。
        Mouse.Ev(0x0010)
        Mouse.RightHeld := false
    }

    static LeftClick(*) {
        Mouse.LeftDown()
        Sleep 20
        Mouse.LeftUp()
    }

    static RightClick(*) {
        Mouse.RightDown()
        Sleep 20
        Mouse.RightUp()
    }

    ; 退出 / 关闭时收尾。
    ; v1.4 的写法是"无条件 mouse_event(RIGHTUP)"，结果每退出一次鼠标模式，
    ; 系统就收到一个没有对应按下的右键抬起 —— 资源管理器之类把它当成一次
    ; 右键点击，于是弹出右键菜单（用户实测："退出后弹出右键效果"）。
    ; 现在只补发"我们确实按下过、或物理上还按着"的键。
    static Release() {
        physLRel := GetKeyState("LButton", "P")
        emitLRel := NativeRuntime.ButtonShouldUp(Mouse.LeftHeld, physLRel)
        if (emitLRel = 1)
            Mouse.Ev(0x0004)
        else if (emitLRel = "")
            Mouse.WarnNative("release-left")
        Mouse.LeftHeld := false

        physRRel := GetKeyState("RButton", "P")
        emitRRel := NativeRuntime.ButtonShouldUp(Mouse.RightHeld, physRRel)
        if (emitRRel = 1)
            Mouse.Ev(0x0010)
        else if (emitRRel = "")
            Mouse.WarnNative("release-right")
        Mouse.RightHeld := false
    }

    ; ---------- 收尾 ----------
    static InstallExitHook() {
        if (Mouse.ExitHookInstalled)
            return
        Mouse.ExitHookInstalled := true
        OnExit((*) => Mouse.OnExit())
    }

    static OnExit(*) {
        Util.GuardCall(Mouse.LeaveError, "Mouse.OnExit 停止 Tick 失败", (*) => SetTimer(Mouse.TickFn, 0))
        Mouse.Running := false
        Mouse.VX := 0
        Mouse.VY := 0
        Mouse.ReleaseInput()
        Util.GuardCall(Mouse.LeaveError, "Mouse.OnExit 还原系统光标失败", (*) => Indicator.Restore())
        ; v1.8.0：**必须显式 return 0**。
        ; OnExit 回调返回非 0 = 取消退出（WinState/SwallowLog 里已经踩过一次）；
        ; Indicator.Restore() 现在恒返回 1（v1.8.0 起它不再看 Active 早退），
        ; 直接把它当返回值会让脚本永远退不掉 —— 实测 cursor.ahk / focus.ahk
        ; 就是在这里卡住，被 run-suite 判成 180s 超时。
        return 0
    }
}
; v1.7.0：自注册（Core 不再手写 Declare 清单）
Modules.Register(Mouse)
