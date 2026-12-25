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
#Include Util.ahk
#Include Keys.ahk
#Include Stats.ahk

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

; 注意：Array.Has() 在 v2 里是按"索引"判断，不是按"值"。
; 判断某个值是否在列表里必须自己遍历。
InList(list, v) {
    for item in list
        if (item = v)
            return true
    return false
}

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

    ; 模块注册"怎么重新进入这个模式"（Core 不认识具体模块）
    static SetResume(name, fn) {
        Modes.Resume[name] := fn
    }

    ; 这个模式要不要参与"按窗口记模式"（false = 不记，见 Modes.NoMem 的说明）
    static Keep(name, flag := true) {
        Modes.NoMem[name] := !flag
    }
    static Remembers(name) => !Modes.NoMem.Has(name) || !Modes.NoMem[name]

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
    static To(name, reason := "") {
        if (reason = "")
            reason := Modes.Reason
        old := Modes.Current
        if (old = name)
            return
        if (!InList(Modes.Valid, name)) {
            Util.Log("未知模式，忽略切换：" name)
            return
        }
        Async.Bump()                        ; 新代次：旧模式遗留的异步任务全部过期
        perf0 := Perf.Now()
        ctx := Modes.Ctx(old, name, reason)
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
            if (ctx.hwnd && Modes.Exited.Has(Modes.TombKey(ctx.hwnd)))
                Modes.Exited.Delete(Modes.TombKey(ctx.hwnd))
        } else if (Modes.Remember && old != "base" && reason != "focus" && Modes.CurHwnd) {
            ; 主动退出（Esc / Ctrl+[ / 编辑键 / 鼠标模式 Esc）→ 这个窗口不该再有记忆，
            ; 否则下次切回来又把你拽进刚退掉的模式。只有"切窗口"（reason=focus）保留。
            ; 注意 Map.Delete 删不存在的键会抛 "Key not found"，必须先 Has。
            if (Modes.Mem.Has(Modes.CurHwnd))
                Modes.Mem.Delete(Modes.CurHwnd)
            ; 并且立碑：即使这个窗口后面被隐藏/重建、记忆又从窗口状态里写回来，
            ; 恢复入口见到碑就跳过（B1：WT 自动隐藏窗口时 Esc 后又被拽进鼠标模式）。
            Modes.Exited[Modes.TombKey(Modes.CurHwnd)] := A_TickCount
        }
        Perf.Mark("mode.sync", perf0)       ; 同步段：状态翻转 + 记账（不含 enter 钩子重活）
        Modes.Call(name, "enter", ctx)
        Perf.Mark("mode.to", perf0)
        Modes.Reason := "hotkey"
        if (name != "base" && Modes.FocusExit)
            Modes.Subscribe()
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

    ; 窗口的"身份令牌"（exe 完整路径 | 类 | 标题）。墓碑用它当键，窗口销毁重建也认得出来。
    ; 拿不到身份就退回 hwnd（至少比不记强）。只在"主动退出 / 恢复前检查"这种低频路径上用。
    static TombKey(hwnd) {
        if (!hwnd)
            return 0
        k := 0
        try k := WindowIdentity.Key(WindowIdentity.Of(hwnd))
        return k ? k : hwnd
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
                Util.Log("模式钩子异常（" mode "." kind "）：" err.Message)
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
        Util.Log("切窗口检测：已订阅窗口事件（无轮询）"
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
            Util.Log("点击跨窗口：焦点落到 " nh "，记为 " Modes.ClickMode " 模式")
        }

        ; (2) 退出当前模式（原有行为）
        if (Modes.FocusExit && Modes.Current != "base") {
            Modes.Reason := "focus"
            fn := Modes.Impl.Has(Modes.Current) ? Modes.Impl[Modes.Current] : 0
            Util.Log("前台窗口变了（" Modes.Field(c, "name") "），退出 " Modes.Current " 模式")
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
        if (Modes.Exited.Has(Modes.TombKey(nh))) {
            Util.Log("窗口 " nh " 记的是 " want "，但用户已主动退出过，跳过恢复并抹掉记忆")
            Modes.Mem.Delete(nh)
            return
        }
        if (!Modes.Resume.Has(want)) {
            Util.Log("窗口 " nh " 记的是 " want "，但没有模块注册恢复入口")
            return
        }
        Util.Log("恢复窗口 " nh " 上次的 " want " 模式")
        try Modes.Resume[want].Call()
        catch as err
            Util.Log("恢复模式失败（" want "）：" err.Message)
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
            Util.Log("恢复后对齐窗口记忆：CurHwnd → " nh)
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
            Util.Log("窗口 " h " 已销毁，删掉它的模式记忆")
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
    Util.Log("切窗口耗时：事件→派发 " lag "ms，处理 " (A_TickCount - t0) "ms"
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

class Apps {
    ; v1.7.0（T1/T2）：
    ;   旧实现 = Apps.Active(name) 里硬编码 explorer，且最后一条是
    ;   WinActive("ahk_exe explorer.exe") —— 任务栏 Shell_TrayWnd 也是 explorer.exe，
    ;   所以"托盘溢出窗打开时（前台=任务栏）"，Explorer 模块的 h/j/k/l/g 和
    ;   Tray 模块的 h/j/k/l 同时生效，一次按键两个动作。
    ;
    ;   现在：
    ;     - 作用域判定统一走 AppMatcher（与事件订阅同一套语义，支持 exe&class 组合）
    ;     - explorer 的别名**收紧到文件资源管理器窗口类**，任务栏/桌面不再算
    ;     - 新别名在这里登记一行就够，模块里不再自己写 WinActive
    static Valid := ["explorer"]

    ; 别名表：name → 规则（AppMatcher 语法）
    static Alias := Map(
        "explorer", "class:CabinetWClass|ExploreWClass"
    )

    static Spec(name) {
        if (Apps.Alias.Has(name))
            return Apps.Alias[name]
        return "exe:" name
    }

    ; 匹配串（KB 里 app 字段）：字符串或对象都行
    static Match(spec, target := "A") {
        if (IsObject(spec))
            return AppMatcher.Hit(spec, target)
        s := Trim("" spec)
        if (s = "" || s = "*")
            return true
        if (InStr(s, ":") || InStr(s, "|") || InStr(s, "&") || InStr(s, "*") || InStr(s, "."))
            return AppMatcher.Hit(s, target)     ; 明显是规则/进程名
        return AppMatcher.Hit(Apps.Spec(s), target)
    }

    ; ---------- 排除名单 ----------
    ; config.ini:  [General]  ExcludeAppByName = ["doubao.exe"]
    ; 语义：前台窗口属于名单里的进程时，脚本整体让位 —— 热键、热字串、
    ;       鼠标模式定时器全部不生效，全部按键走原生。
    ; 按 hwnd 缓存，避免每个按键都去查进程名。
    static ExclList := 0
    static ExclHwnd := 0
    static ExclVal := false

    static Excluded() {
        if (Apps.ExclList = 0)
            Apps.ExclList := Config.List("General", "ExcludeAppByName", "")
        if (Apps.ExclList.Length = 0)
            return false

        h := 0
        try h := WinExist("A")
        if (!h)
            return false
        if (h = Apps.ExclHwnd)
            return Apps.ExclVal

        name := ""
        try name := WinGetProcessName("ahk_id " h)
        v := false
        for n in Apps.ExclList
            if (StrLower(n) = StrLower(name))
                v := true
        Apps.ExclHwnd := h
        Apps.ExclVal := v
        return v
    }

    static ResetExclude() {
        Apps.ExclList := 0
        Apps.ExclHwnd := 0
        Apps.ExclVal := false
    }
}

class Guards {
    ; 焦点是否落在可输入的文本控件上（Win32 控件）
    static TextInput() {
        h := 0
        try h := ControlGetFocus("A")
        if (!h)
            return false
        cls := ""
        try cls := ControlGetClassNN(h)
        if (cls = "")
            return false
        return RegExMatch(cls, "i)^(edit|richedit|scintilla|searchbox|tedit|tdxedit)")
    }

    static NotTextInput() => !Guards.TextInput()
    static InMouseMode() => Modes.Is("mouse")

    ; 只有"干净"地按字母/数字时才吞键：带 Ctrl / Alt / Win 的组合键一律放行。
    ;
    ; 为什么必须加这道门（v1.6.2 实测）：吞键行注册的是裸键热键，而 AHK 的裸键热键
    ; 在按着 Ctrl/Alt/Win 时**照样会命中**并吞掉按键。于是本模块自己注入的
    ; Ctrl+Shift+M（WT 的 mark 模式开关）被自己的吞键热键吃掉，mark 模式打不开；
    ; 同理 normal 模式里的 ^c / ^v / ^z 这类组合键也被吞掉。
    static PlainKey() {
        ; 注意：GetKeyState 不认 "Win"，必须写 LWin/RWin（v1.6.2 实测会抛
        ; "Parameter #1 of GetKeyState is invalid. Specifically: Win"）
        return !(GetKeyState("Ctrl", "P") || GetKeyState("Ctrl")
              || GetKeyState("Alt", "P")  || GetKeyState("Alt")
              || GetKeyState("LWin", "P") || GetKeyState("LWin")
              || GetKeyState("RWin", "P") || GetKeyState("RWin"))
    }
}

class Config {
    static Ini := Paths.Ini("config")
    static Cache := Map()

    static Get(section, key, def) {
        sig := section "." key
        if (Config.Cache.Has(sig))
            return Config.Cache[sig]
        v := def
        try v := IniRead(Config.Ini, section, key, def)
        Config.Cache[sig] := v
        return v
    }
    static Bool(section, key, def) => (Config.Get(section, key, def ? 1 : 0) != 0)
    static Num(section, key, def)  => (Config.Get(section, key, def) + 0)

    ; 写一项（v1.7.0：设置台的开关类选项用；键位仍然只写 keys.ini）
    ;
    ; 为什么不用 IniWrite：实测 v2.0.26 的 IniWrite 会把整个文件改写成 **UTF-16**，
    ; 而 IniRead 读不回来（同一个进程里紧接着读都返回默认值，见 test\tmp-ns 的实验），
    ; config.ini 里的中文注释也会跟着遭殃。所以这里按"读文本 → 改一行 → 写回 UTF-8"。
    static Set(section, key, val) {
        Config.Cache[section "." key] := "" val
        path := Config.Ini
        txt := ""
        try txt := FileRead(path, "UTF-8")
        lines := (txt = "") ? [] : StrSplit(txt, "`n")
        out := []
        inSec := false, done := false, secSeen := false
        for line in lines {
            l := RTrim(line, "`r")
            t := Trim(l)
            if (SubStr(t, 1, 1) = "[" && SubStr(t, -1) = "]") {
                if (inSec && !done) {              ; 本节结束还没这个键 → 补在节尾
                    out.Push(key "=" val)
                    done := true
                }
                name := StrLower(Trim(t, "[] `t"))
                inSec := (name = StrLower(section))
                if (inSec)
                    secSeen := true
                out.Push(l)
                continue
            }
            if (inSec && !done && InStr(t, "=")) {
                k := Trim(SubStr(t, 1, InStr(t, "=") - 1))
                if (StrLower(k) = StrLower(key)) {
                    out.Push(key "=" val)
                    done := true
                    continue
                }
            }
            out.Push(l)
        }
        if (!done) {
            if (!secSeen) {
                out.Push("[" section "]")
                out.Push(key "=" val)
            } else
                out.Push(key "=" val)
        }
        s := ""
        for l in out
            s .= l "`n"
        try FileDelete(path)
        try FileAppend(s, path, "UTF-8")
        return 1
    }

    ; 读列表型配置。两种写法都认：
    ;   ExcludeAppByName = ["doubao.exe", "game.exe"]
    ;   ExcludeAppByName = doubao.exe, game.exe
    static List(section, key, def := "") {
        raw := Config.Get(section, key, def)
        out := []
        pos := 1
        while (pos := RegExMatch(raw, '"([^"]+)"', &m, pos)) {
            out.Push(Trim(m[1]))
            step := StrLen(m[0])
            pos += (step > 0) ? step : 1
        }
        if (out.Length = 0)
            for p in StrSplit(raw, ",") {
                p := Trim(p)
                p := StrReplace(StrReplace(p, "[", ""), "]", "")
                if (p != "")
                    out.Push(p)
            }
        return out
    }
}

class KB {
    static Items := []
    static Warnings := []
    static Registered := 0      ; 真正挂上的热键个数（同一个键的多个声明合并成一个）
    static Merged := 0          ; 其中"多声明合并成 1 个热键"的键有几个
    static Preds := []          ; 每个注册的热键一个 HotIf 谓词，必须持有引用

    ; 声明一条绑定。mode / app 缺省为 "*"（任意）。
    ; 注意：fn / guard 必须是「闭包」，不能是裸方法引用，理由见 AssertCallback。
    ; id 是动作 ID（小写点分，如 explorer.next）。没有 id 的绑定视为匿名绑定，
    ; 不进 GUI、不计数 —— 只有测试代码会这么写。
    static Add(key, fn, desc, mode := "*", app := "*", guard := 0, id := "", defKey := "") {
        KB.AssertCallback(fn, "处理函数", key)
        if (guard != 0)
            KB.AssertCallback(guard, "守卫条件", key)
        ; app 可能是规则串/对象，不能用 app = "*" 直接比（对象比字符串恒为假但语义不清）
        star := !IsObject(app) && (app = "*" || app = "")
        score := (mode = "*" ? 0 : 2) + (star ? 0 : 1)
        ; v1.7.0：纯吞键行（fn 就是 KB.Swallow）打标记，设置台/总开关要认它
        pure := (fn = KB.Swallow)
        KB.Items.Push({Key: key, Fn: fn, Desc: desc, Mode: mode, App: app
                     , Guard: guard, Score: score, Id: id, DefKey: defKey, Pure: pure})
    }

    ; ---------- 动作层 ----------
    ; KB.Action 是模块唯一该用的写法：
    ;   KB.Action("explorer.next", "下移一项", (*) => Explorer.OnJ(), {key: "j", app: "explorer"})
    ; opts 可含 key / mode / app / guard（guard 用名字："text" "nottext" "inmouse"）。
    ; 键位覆盖来自 keys.ini：有值就用它，写 none 表示停用（不注册）。
    static Action(id, desc, fn, opts := {}) {
        if (id = "")
            throw ValueError("动作缺少 ID：" desc)
        defKey := opts.HasOwnProp("key") ? opts.key : ""
        if (defKey = "")
            throw ValueError(id " 缺少默认键（key）")

        if (Keys.Disabled(id))
            return 0

        key := defKey
        ov := Keys.Get(id, "")
        if (ov != "")
            key := ov

        KB.Add(key, fn, desc
             , opts.HasOwnProp("mode")  ? opts.mode  : "*"
             , opts.HasOwnProp("app")   ? opts.app   : "*"
             , KB.GuardByName(opts.HasOwnProp("guard") ? opts.guard : "")
             , id, defKey)
        return 1
    }

    ; ---------- 声明键的唯一入口（模块只用这个） ----------
    ; KB.Bind(ns, 默认值, 表) —— 一个键在表里写一次，其余全部自动派生：
    ;   动作 ID = ns . "." . 名字（设置台/统计/keys.ini 都用这个 ID）
    ;   keys.ini 只查一次：有值用值，写 none 就停用
    ;   fn 缺省 = 只吞键；up / shift 自动补出 "<key> Up"、"<key>+Shift" 变体
    ; 返回 Map(名字 → 生效键名)：轮询类模块（鼠标）直接索引，不再有第二份键名。
    ;
    ; 行内字段：
    ;   key    必填。默认键；写 "h|Left" 表示一个动作绑多个键
    ;   desc   设置台/日志里显示的名字，缺省用名字
    ;   fn     按下时执行；缺省 = 只吞键（不做事）
    ;   up     抬起时执行（自动注册 "<key> Up"），可配 upDesc
    ;   shift  1 = 额外注册 Shift 变体（吞键用；鼠标模式慢速档必需）
    ;   mode / app / guard  覆盖表头默认值；guard 写 "text"/"nottext"/"inmouse"
    static Bind(ns, defaults, table) {
        if (!IsObject(defaults) || !IsObject(table))
            throw ValueError(ns "：Bind 的参数必须是 {…} 对象（没有默认值就传 {}）")

        ; AHK v2 的坑（实测，会静默卡死）：{…} 对象不支持 for-in
        ; （报 "Value not enumerable" 且没 /ErrorStdOut 时连错误都不显示），
        ; 只能 for k in obj.OwnProps()；而且 OwnProps 是**按名字字典序**返回的，
        ; 不是书写顺序 —— 所以表里键的书写顺序不代表注册顺序。
        ; 这不影响匹配：同模块内的键本来就互不相同（重复会冲突），
        ; 跨模块的先后由 App.Start() 里的 Declare 顺序决定。
        out := Map()
        for name in table.OwnProps() {
            row := table.%name%
            id := ns "." name
            if (!row.HasOwnProp("key") || row.key = "")
                throw ValueError(id " 缺少默认键（key）")

            if (Keys.Disabled(id)) {
                out[name] := ""
                continue
            }

            desc  := row.HasOwnProp("desc")  ? row.desc  : name
            mode  := KB.Opt(row, defaults, "mode", "*")
            app   := KB.Opt(row, defaults, "app", "*")
            guardName := KB.Opt(row, defaults, "guard", "")
            fn    := row.HasOwnProp("fn") ? row.fn : KB.Swallow
            doShift := row.HasOwnProp("shift") ? row.shift : false

            ov := Keys.Raw(id)
            eff := (ov != "") ? ov : row.key        ; keys.ini 覆盖只在这里解析一次
            out[name] := eff

            for k in StrSplit(eff, "|") {
                k := Trim(k)
                if (k = "")
                    continue
                KB.Add(k, fn, desc, mode, app, KB.GuardByName(guardName), id, row.key)
                if (doShift && KB.PlainKey(k))
                    KB.Add("+" k, KB.Swallow, desc "（Shift 吞键）"
                         , mode, app, KB.GuardByName(guardName), "", row.key)
            }

            if (row.HasOwnProp("up")) {
                upDesc := row.HasOwnProp("upDesc") ? row.upDesc : desc "（松开）"
                for k in StrSplit(eff, "|") {
                    k := Trim(k)
                    if (k != "")
                        KB.Add(k " Up", row.up, upDesc
                             , mode, app, KB.GuardByName(guardName), "", row.key)
                }
            }
        }
        return out
    }

    ; 只吞键、不做事的回调（Bind 里 fn 缺省时用）
    static Swallow := (*) => 0

    ; 生成一行"只吞键"（app / guard 随表头；mode 不写就随表头）。
    ; 行名必须唯一且大小写不冲突（{…} 对象的属性名不分大小写），所以统一走 SWName。
    static Noop(table, key, label, mode := "") {
        name := KB.SWName(key)
        if (table.HasOwnProp(name))
            throw ValueError("吞键行名重复：" name "（键 " key "）")
        row := {key: key, desc: label "：吞键（" key "）", guard: "plain"}
        if (mode != "")
            row.mode := mode
        table.%name% := row
    }

    ; 吞键行的行名规则：裸小写 sw_l_x / 裸大写 sw_u_X / 裸数字 sw_n_5 / Shift+数字 sw_s_4 / 其它 sw_k_xxx
    static SWName(k) {
        if (RegExMatch(k, "^[a-z]$"))
            return "sw_l_" k
        if (RegExMatch(k, "^[A-Z]$"))
            return "sw_u_" k
        if (RegExMatch(k, "^\d$"))
            return "sw_n_" k
        if (RegExMatch(k, "^\+.$"))
            return "sw_s_" SubStr(k, 2)
        return "sw_k_" k
    }

    ; 批量吞键：letters（"cdfz"）+ 可选数字与 Shift+数字。
    ; skip 里的键跳过（比如 Shift+4 已经绑给"行尾"了）。
    ; mode 一定要给：表头没写 mode 时行会落到 "*"，那就是全局吞键 —— 打字都会坏。
    static SwallowAll(table, label, lower, upper, digits := true, skip := [], mode := "") {
        for ch in StrSplit(lower, "")
            KB.Noop(table, ch, label, mode)
        for ch in StrSplit(upper, "")
            KB.Noop(table, ch, label, mode)
        if (!digits)
            return
        for ch in StrSplit("1234567890", "") {
            if (!InList(skip, ch))
                KB.Noop(table, ch, label, mode)
            if (!InList(skip, "+" ch))
                KB.Noop(table, "+" ch, label, mode)
        }
    }

    ; v1.4.5：**自动**补齐吞键 —— 不再手写"abcdemopqrstvwxz"这种字符串。
    ; 手写名单的坑（v1.4.4 线下就踩了）：改了键位忘了改名单，
    ; 于是 u / n / y 在鼠标模式里既不移动也不吞键，直接漏进前台程序。
    ; 这里改成"表里用到的键全部跳过，其余字母/数字全吞"，换键位不用动它。
    ; 注意：必须和 Bind 用同一套 keys.ini 覆盖规则，否则算出来的"用到"是错的。
    ; mode 可以省：留空 = 只按应用令牌生效（不限模式）。
    ; 托盘模块就是这么用的（tray 已经不是模式了，再传 "tray" 只会造死声明）。
    static SwallowRest(ns, table, label, mode := "", letters := "abcdefghijklmnopqrstuvwxyz", digits := true) {
        used := Map()
        for name in table.OwnProps() {
            row := table.%name%
            if (!row.HasOwnProp("key"))
                continue
            eff := Keys.Raw(ns "." name)
            eff := (eff != "") ? eff : row.key
            for k in StrSplit(eff, "|") {
                k := Trim(k)
                if (k != "")
                    used[KB.NormKey(k)] := 1
            }
            if (row.HasOwnProp("shift") && row.shift) {
                for k in StrSplit(eff, "|") {
                    k := Trim(k)
                    if (k != "" && KB.PlainKey(k))
                        used[KB.NormKey("+" k)] := 1
                }
            }
        }
        n := 0
        for ch in StrSplit(letters, "") {
            if (!used.Has(KB.NormKey(ch))) {
                KB.Noop(table, ch, label, mode)
                n += 1
            }
            up := StrUpper(ch)
            if (!used.Has(KB.NormKey(up))) {
                KB.Noop(table, up, label, mode)
                n += 1
            }
        }
        if (digits) {
            for ch in StrSplit("1234567890", "") {
                if (!used.Has(KB.NormKey(ch))) {
                    KB.Noop(table, ch, label, mode)
                    n += 1
                }
                if (!used.Has(KB.NormKey("+" ch))) {
                    KB.Noop(table, "+" ch, label, mode)
                    n += 1
                }
            }
        }
        return n
    }

    static Opt(row, defaults, name, def) {
        if (row.HasOwnProp(name))
            return row.%name%
        if (defaults.HasOwnProp(name))
            return defaults.%name%
        return def
    }

    ; 能否加 Shift 变体：裸键才行（带修饰键、组合键、抬起事件都不行）
    static PlainKey(k) {
        if (k = "" || InList(["Shift", "Ctrl", "Alt", "Win"], k))
            return false
        if (InStr(k, " & ") || InStr(k, " Up"))
            return false
        return !RegExMatch(k, "[\^!\+#<>]")
    }

    static GuardByName(name) {
        if (name = "" || name = 0)
            return 0
        switch name {
            case "text":    return (*) => Guards.TextInput()
            case "nottext": return (*) => Guards.NotTextInput()
            case "inmouse": return (*) => Guards.InMouseMode()
            case "plain":   return (*) => Guards.PlainKey()
        }
        throw ValueError("未知守卫名：" name "（可用：text / nottext / inmouse / plain）")
    }

    ; AHK v2 的坑：Class.StaticMethod 取到的是「未绑定 this 的方法对象」。
    ; 它存进变量后无论 .Call() 还是 f() 调用，都会抛
    ; "Missing a required parameter"（实测四种写法只有 Bind 和闭包可行）。
    ; 特征：这类回调的 Name 是非空字符串（如 "Mouse.Enter"），
    ;       而 (*) => Mouse.Enter() 这种闭包的 Name 是空字符串。
    ; 所以这里能在「注册时」就把错误拦下来，而不是等到用户按键。
    static AssertCallback(fn, what, key) {
        if (!(fn is Func))
            throw ValueError(key " 的" what "不是函数对象")
        if (fn.Name != "")
            throw ValueError(key " 的" what "是未绑定的方法引用（" fn.Name "）"
                . "，请写成闭包：(* ) => " fn.Name "()")
    }

    ; 启动时把每个条件组跑一遍：只求值条件，不执行动作，安全。
    ; 这一步能抓到「条件里的守卫写错」这类只在按键时才暴露的问题。
    static ProbePredicates() {
        seen := Map(), bad := 0, groups := 0
        for b in KB.Items {
            exempt := KB.Exempt(b)
            sig := b.Mode "|" b.App "|" (exempt ? 1 : 0)
            if (seen.Has(sig))
                continue
            seen[sig] := 1
            groups += 1
            try KB.Eligible(b, exempt)
            catch as e {
                bad += 1
                KB.Warnings.Push("条件执行失败（" b.Key "）：" e.Message)
            }
        }
        return {Groups: groups, Bad: bad}
    }

    ; ---------- 启动校验 ----------
    static Validate() {
        seen := Map()
        for b in KB.Items {
            if (b.Mode != "*" && !InList(Modes.Valid, b.Mode))
                throw ValueError("未知模式“" b.Mode "”，来自 " b.Key "（" b.Desc "）")
            ; v1.7.0：app 作用域允许三种写法 ——
            ;   ① "*"                任意
            ;   ② 登记过的别名        "explorer"
            ;   ③ 完整匹配规则        "exe:foo.exe&class:Bar" / "class:A|B" / {exe:"…", class:"…"}
            ; 以前只允许 ① ②（Valid 名单），所以模块想精确匹配时只能写死 exe，
            ; powertoys-peek 就是这么被放进来的（且只按 exe 判，5 个窗口全中）。
            if (b.App != "*" && !IsObject(b.App) && !KB.IsAlias(b.App) && !KB.IsRule(b.App))
                throw ValueError("未知应用作用域“" b.App "”，来自 " b.Key "（" b.Desc "）"
                               . "；要按规则匹配请写成 exe:… / class:… 的形式")
            sig := KB.NormKey(b.Key) "|" b.Mode "|" KB.AppSig(b.App)
            if (seen.Has(sig))
                throw ValueError("重复绑定：同键 " b.Key "、同模式 " b.Mode "、同应用 " KB.AppSig(b.App) )
            seen[sig] := 1
        }
        ; 同键同分但作用域不同 → 无法静态判定谁该赢
        i := 0
        while (++i <= KB.Items.Length) {
            j := i
            a := KB.Items[i]
            while (++j <= KB.Items.Length) {
                b := KB.Items[j]
                if (KB.NormKey(a.Key) != KB.NormKey(b.Key))
                    continue
                if (a.Score != b.Score)
                    continue
                if (!KB.Overlap(a, b))
                    continue
                throw ValueError("同键同优先级，无法判定先后：" a.Key
                    "（" a.Mode "/" a.App " 与 " b.Mode "/" b.App "）")
            }
        }
    }

    ; 热键名归一化，用于"同名"判定。
    ; 坑：AHK 的热键名基本不分大小写（esc = Esc），但**单个大写字母是 Shift+该字母**
    ; （"A" 就是 Shift+a，和 "a" 是两个不同的热键）。所以不能一律 StrLower ——
    ; 那会把 Vim 的 a 和 A 判成重复绑定（v1.4 踩过）。
    static NormKey(k) {
        k := Trim(k)
        if (StrLen(k) = 1 && RegExMatch(k, "^[A-Z]$"))
            return "+" StrLower(k)
        return StrLower(k)
    }

    ; 注册用的热键名 —— 这是 v1.4.3 找到的"k/w/e/b/u/X/O/C/V 按了没反应"的真凶。
    ;
    ; AHK 的 Hotkey() 对**裸大写字母**的处理是：它不是"Shift+字母"的另一个热键，
    ; 而是和同名小写**共用一个槽**！谁最后注册谁连"要不要 Shift"一起顶替。
    ; 实测（三组，各开一个进程，另开进程发键）：
    ;   注册 k + K        → 只有 +k 命中，裸 k 完全不响应
    ;   注册 K 再 k       → 只有裸 k 命中，+k 不响应
    ;   注册 k + "+k"     → 裸 k 命中 k，+k 命中 +k（两个都对）
    ; 所以：裸大写（X / H / 吞键表里的 K、W、E、B、U…）必须显式写成 "+x"。
    ; 否则它会和同名小写互相顶掉，而"谁赢"取决于注册顺序 —— 顺序又来自
    ; {…} 对象的属性枚举次序（哈希序，不确定），于是同一个版本里
    ; 有的键好用、有的键失灵，改一行代码就换一批失灵。用户报的
    ; k/w/e/b/u/X/O/C/V 全部是"大写和小写抢同一个槽"的受害者。
    static HKName(k) {
        k := Trim(k)
        if (RegExMatch(k, "^([A-Z]) Up$"))
            return "+" StrLower(SubStr(k, 1, 1)) " Up"
        if (RegExMatch(k, "^[A-Z]$"))
            return "+" StrLower(k)
        if (RegExMatch(k, "^\+\s*([A-Za-z])$", &m))     ; "+H" 这种写法也归一成 "+h"
            return "+" StrLower(m[1])
        return k
    }

    static Overlap(a, b) {
        mOK := (a.Mode = b.Mode) || (a.Mode = "*") || (b.Mode = "*")
        aOK := (a.App = b.App)   || (a.App = "*")  || (b.App = "*")
        return mOK && aOK
    }

    ; ---------- 排序 + 注册 ----------
    ;
    ; v1.5.1：**同一个键只注册一次**。
    ; 实测（AHK v2.0.26，本机）：同一个热键组合挂两个"条件同时为真"的变体时，
    ;   两个回调都不会触发 —— 整键失灵；而且哪个变体赢还受注册顺序影响，
    ;   于是表现为"有时候能用、有时候按了没反应"。
    ; 用户报的"进了鼠标模式 Esc 退不出来"就是这个：Esc 同时有
    ;   Ime 的 *Esc（AlwaysOn 豁免，恒真）和 Mouse 的 Esc（mode=mouse，此刻也真）
    ;   两个变体 → 时有失灵。
    ; 现在按注册名分组：一个组合只挂一个热键，按下时按优先级挑"第一个此刻可用的
    ; 声明"去执行。Esc 在 base/normal/visual/mouse 各自含义不同，也全靠这个顺序解决，
    ; 模块里仍然可以各写各的 Esc（声明一次，不用关心别人）。
    static Apply() {
        KB.Validate()
        sorted := KB.SortDesc(KB.Items)

        groups := Map()      ; 键（去掉 * 通配后的名字）→ 声明数组，顺序=优先级降序
        order := []          ; 注册顺序（稳定，便于日志对照）
        wild := Map()        ; 键 → 这一组里有没有人要求 *（带修饰键也触发）
        for b in sorted {
            hk := KB.HKName(b.Key)
            isWild := (SubStr(hk, 1, 1) = "*")
            core := isWild ? SubStr(hk, 2) : hk
            if (!groups.Has(core)) {
                groups[core] := []
                wild[core] := false
                order.Push(core)
            }
            groups[core].Push(b)
            if (isWild)
                wild[core] := true
        }

        ; 每组一个谓词函数（各自持有引用，避免被回收）。
        ; 谓词只回答"这个键此刻该不该被我们接管"：组里没有任何一条可用 → 返回 0，
        ; 键原样透传给系统（这是"没绑的键不能乱吞"的基础）。
        ;
        ; 注意：AHK 把 "*Esc" 和 "Esc" 当成**同一个热键**（* 只是"忽略修饰键"），
        ; 分别注册就成了两个条件同时为真的变体 —— 实测这种状态下谁触发、甚至是否
        ; 触发都随内部顺序变化（"有时候 Esc 退不出来"就是这么来的）。
        ; 所以组里只要有人写了 *，整组就按 * 注册一次，靠 Pick 的优先级区分含义。
        for core in order {
            list := groups[core]
            hk := (wild[core] ? "*" : "") core
            pred := KB.GroupPredicate(list)
            KB.Preds.Push(pred)
            HotIf(pred)
            try {
                Hotkey(hk, KB.GroupHandler(list), "On")
                KB.Registered += 1
                if (list.Length > 1)
                    KB.Merged += 1
            } catch as e {
                for b in list
                    KB.Warnings.Push("热键注册失败：" b.Key "（" b.Desc "）—— " e.Message)
            }
            HotIf()
        }
    }

    ; 组内按优先级挑第一个"此刻可用"的声明；都不可用返回 0。
    static Pick(list) {
        for b in list
            if (KB.Eligible(b, KB.Exempt(b)))
                return b
        return 0
    }
    static GroupPredicate(list) => (*) => KB.Pick(list) ? 1 : 0
    static GroupHandler(list) => (*) => ((b := KB.Pick(list)) ? KB.Fire(b) : 0)

    ; 稳定降序：分高者先注册 → 先匹配先赢 → 具体规则优先
    static SortDesc(list) {
        out := []
        for b in list {
            pos := out.Length + 1
            while (pos > 1 && out[pos - 1].Score < b.Score)
                pos -= 1
            out.InsertAt(pos, b)
        }
        return out
    }

    ; 鼠标模式是全模态层：进入后只有鼠标键与 AlwaysOn 有效，
    ; 其余绑定（导航 / 资源管理器 / 虚拟桌面）一律让位，按键原样透传给系统。
    static Modal := true
    ; 只按"键"判豁免（兼容老写法）；实际判定走 Exempt()，会额外看动作 ID，
    ; 这样把 Alt+Space 改绑到别的键以后，它们仍然在鼠标模式里可用。
    ; v1.4：Home 不再是鼠标模式入口，从这张名单里撤掉了。
    static AlwaysOn := ["End", "*Esc"]
    static AlwaysOnIds := ["mouse.enter", "mouse.leave", "ime.english"]

    static Exempt(b) {
        if (b.Mode = "mouse")
            return true
        if (b.Id != "" && InList(KB.AlwaysOnIds, b.Id))
            return true
        return InList(KB.AlwaysOn, b.Key)
    }

    ; 规则串判断：带字段前缀 / 或 / 与 / 通配 / 点号 → 当作完整规则
    static IsRule(s) => (InStr(s, ":") || InStr(s, "|") || InStr(s, "&")
                      || InStr(s, "*") || InStr(s, "."))

    ; 别名（Apps.Alias 登记过的）或模块自己用 Apps.Alias[...] 注册的名字
    static IsAlias(s) => Apps.Alias.Has(s)

    ; app 作用域的比较签名（对象 → 字段排序后的串）
    static AppSig(a) {
        if (!IsObject(a))
            return "" a
        parts := []
        pairs := (Type(a) = "Map") ? a : a.OwnProps()
        for k, v in pairs
            parts.Push(k "=" v)
        out := ""
        for p in parts
            out .= (out = "" ? "" : "&") p
        return out
    }

    ; 入参是绑定对象（b.Mode/b.App/b.Guard/b.Id/b.Key/b.Pure）。
    static Eligible(b, exempt := false) {
        ; 排除名单最先判：命中就整体让位，连 AlwaysOn 也不例外
        if (Apps.Excluded())
            return false
        ; 排他模式（Modes.Solo）：只放行"本模式的键 + AlwaysOn（Esc/End/入口键）"。
        ; 这是在 app 作用域之上再加一层：托盘导览时哪怕某个模块按进程名误命中，
        ; 它的 h/j/k/l 也进不来（T1 的直接防线；另一层是 explorer 别名收紧）。
        ; 入参统一是"绑定对象"（b.Mode/b.App/b.Guard/b.Id/b.Key），
        ; 这样 exempt 才能按动作 ID 判（AlwaysOnIds）。
        if (Modes.SoloSet.Has(Modes.Current) && b.Mode != Modes.Current && !exempt)
            return false
        if (b.Mode != "*" && Modes.Current != b.Mode)
            return false
        if (b.App != "*" && !Apps.Match(b.App))
            return false
        if (KB.Modal && !exempt && Modes.Current = "mouse")
            return false
        ; v1.7.0（T3）：吞键总开关关掉后，纯吞键行一律不生效（键原样漏给前台）
        ; 用 HasProp 兜底：外部传进来的对象字面量未必带 Pure 字段
        if (b.HasProp("Pure") && b.Pure && !SwallowLog.Master)
            return false
        if (b.HasProp("Guard") && b.Guard && !b.Guard.Call())
            return false
        return true
    }

    ; 所有热键统一兜底：出错只提示，绝不让异常杀死热键线程
    ; [General] FireLog=1 时，每命中一条就把「时间 键 动作ID 说明」追加到 fire.log。
    ; 排查"按了没反应"用它最快：没日志 = 根本没派发；有日志 = 派发了但动作没生效。
    static FireLog := false
    static Fire(b) {
        perf0 := Perf.Now()
        try {
            if (KB.FireLog)
                try FileAppend(FormatTime("HH:mm:ss") "`t" b.Key "`t" b.Id "`t" b.Desc "`n"
                             , Paths.Log("fire.log"), "UTF-8")
            if (b.Id != "")
                Stats.Hit(b.Id)          ; 计数点在"守卫已通过、动作将执行"这一瞬间
            ; v1.7.0（T3）：热键层吞掉的键也进吞键记录（钩子层那份在 KeyGuard 里记）
            if (b.HasProp("Pure") && b.Pure)
                SwallowLog.Hit(b.Mode, b.Key)
            Perf.Mark("kb.fire", perf0)
            b.Fn.Call()
        } catch as e {
            Util.Tip("✘ " b.Desc "：" e.Message, 3000)
            Util.Log("热键异常 " b.Key "（" b.Desc "）：" e.Message " @" e.File ":" e.Line)
        }
    }

    static Count() => KB.Items.Length
}

; ============================================================
; 模块注册表（v1.7.0，T3）
;
; 以前 App.Start() 里手写 8 行 Xxx.Declare()：新增一个模块要记得回来加一行，
; 忘了就是"文件在、include 在、键不生效"，而且没有任何地方能列出"哪些模块活着"。
;
; 现在每个模块文件末尾写一行：
;     Modules.Register(Peek)
; Core 按 include 顺序（= 文件顺序 = 注册顺序）依次 Declare()，并记录每个模块的
; 声明结果（ok / disabled / 失败：原因）。设置台「模块」页读的就是这个 Report。
;
; 说明：AHK 没有"运行时按文件名加载类"，所以 #Include 必须在入口文件里；
; 能被自动发现的只有"已经被 include 进来的类"。设置台会把 modules\ 目录里
; 没注册的 .ahk 也列出来并标注"未加载"，免得写了文件以为生效了。
; ============================================================
class Modules {
    static Reg := []                  ; 按 include 顺序的类对象
    static Names := Map()             ; 类名 → 1（去重）
    static Report := Map()            ; 类名 → "ok" / "disabled" / "失败：…"

    ; 取"类对象"自己的名字。实测（v2.0.26）：对类对象取 cls.__Class 得到的是
    ; 字符串 "Class"（所有类都一样！），真正的类名在 cls.Prototype.__Class 里。
    ; 踩过：用 __Class 去重 → 8 个模块只注册成功 1 个（全被当成 "Class"），
    ; 然后只有 Nav 声明了，normal 模式怎么都进不去。
    static Name(cls) => cls.Prototype.__Class

    static Register(cls) {
        nm := Modules.Name(cls)
        if (Modules.Names.Has(nm))
            return
        Modules.Names[nm] := 1
        Modules.Reg.Push(cls)
    }

    static Enabled(cls) {
        return Config.Bool("Modules", Modules.Name(cls), 1)
    }

    static DeclareAll() {
        Modules.Report := Map()
        for cls in Modules.Reg {
            nm := Modules.Name(cls)
            if (!Modules.Enabled(cls)) {
                Modules.Report[nm] := "disabled"
                continue
            }
            try {
                cls.Declare()
                Modules.Report[nm] := "ok"
            } catch as e {
                Modules.Report[nm] := "失败：" e.Message
                KB.Warnings.Push("模块 " nm " 声明失败：" e.Message)
                Util.Log("模块 " nm " 声明失败：" e.Message " @" e.File ":" e.Line)
            }
        }
        return Modules.Report
    }

    ; 一行摘要（日志/自检用）：Nav ok, Vim ok, …
    static Text() {
        out := ""
        for cls in Modules.Reg {
            nm := Modules.Name(cls)
            st := Modules.Report.Has(nm) ? Modules.Report[nm] : "未声明"
            out .= (out = "" ? "" : " / ") nm " " st
        }
        return out
    }
}

class App {
    static Version := "1.9.0"
    static DryRun := false
    static SettingsRequested := false
    static ModuleReport := 0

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
        Modes.FocusExit := Config.Bool("General", "FocusExit", 1)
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
            Util.Log("启动失败：" e.Message)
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
        OnExit((*) => Stats.Save())    ; 退出/重载前把计数落盘
        OnExit((*) => WinState.Save()) ; 同上：窗口状态
        OnExit((*) => SwallowLog.Save())
        OnExit((*) => Util.FlushLog()) ; A1：缓冲日志落盘
        OnExit((*) => Async.Flush())   ; A1：异步收尾同步放完
        App.WatchConfig()
        App.Report()
    }

    ; ---------- 配置变更自动重载 ----------
    ; 改了 config.ini / keys.ini / hotstrings.txt 就重载脚本（GUI 保存后也走这条，
    ; 静态定时器不能重注册，所以统一用 Reload，2 秒内生效）。
    static Watched := []
    static Stamps := Map()
    static WatchTickFn := (*) => App.WatchTick()

    static WatchConfig() {
        if (!Config.Bool("General", "WatchIni", 1))
            return
        for f in [Config.Ini, Keys.File, Paths.ConfigFile("hotstrings.txt")] {
            if (!FileExist(f))
                continue
            App.Watched.Push(f)
            App.Stamps[f] := App.Stamp(f)
        }
        ; 代码也要看：只改 .ahk 而没动 ini 时，旧进程会一直跑旧代码
        ; （v1.4 的"新功能全都不生效"就是这么来的：进程还是上一版）。
        if (Config.Bool("General", "WatchCode", 1)) {
            for f in App.CodeFiles() {
                App.Watched.Push(f)
                App.Stamps[f] := App.Stamp(f)
            }
        }
        if (App.Watched.Length = 0)
            return
        SetTimer(App.WatchTickFn, 2000)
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

    static WatchTick() {
        for f in App.Watched {
            s := App.Stamp(f)
            if (s = App.Stamps[f])
                continue
            App.Stamps[f] := s
            Util.Log("配置文件已修改，自动重载：" f)
            Reload
            return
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
            App.Say("用法：AutoHotkey64.ahk --new-module 名字`n例：  --new-module printer")
            return true
        }
        if (!RegExMatch(name, "^[A-Za-z][A-Za-z0-9]*$")) {
            App.Say("模块名只能用字母和数字、字母开头：" name)
            return true
        }

        cls := StrUpper(SubStr(name, 1, 1)) . SubStr(name, 2)
        ns  := StrLower(name)
        path := A_ScriptDir . "\modules\" . cls . ".ahk"
        if (FileExist(path)) {
            App.Say("已存在，没覆盖：" path)
            return true
        }

        try FileAppend(App.Template(cls, ns), path, "UTF-8")
        catch as e {
            App.Say("写入失败：" path "`n" e.Message)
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

    ; 同时写到 stdout（有控制台时可见）和运行日志
    static Say(text) {
        try FileAppend(text "`n", "*", "UTF-8")
        Util.Log(StrReplace(StrReplace(text, "`r", ""), "`n", " / "))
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
    static BindingTable() {
        out := "=== 注册顺序（越靠前优先级越高）===`n分`t[模式/应用]`t键`t说明`n"
        for b in KB.SortDesc(KB.Items)
            out .= b.Score "`t[" b.Mode "/" b.App "]`t" b.Key "`t" b.Desc "`n"
        out .= "=== 共 " KB.Items.Length " 条声明，挂 " KB.Registered " 个热键（其中 "
             . KB.Merged " 个键是多声明合并），谓词 " KB.Preds.Length " 个 ==="
        return out
    }

    static Report() {
        Util.Log("启动完成 v" App.Version "，" KB.Count() " 条声明 → " KB.Registered " 个热键"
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
            Util.Log("警告：" w)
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
    static Colors := Map(
        "normal", "35C759",
        "visual", "AF52DE",
        "hint", "FF9F0A"
    )
    static Captions := Map(
        "normal", "NORMAL",
        "visual", "VISUAL",
        "hint", "HINT"
    )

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
            SetTimer(ObjBindMethod(ModeBar, "Tick"), 16)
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
        SetTimer(ObjBindMethod(ModeBar, "Tick"), 16)
        return 1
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
                SetTimer(ObjBindMethod(ModeBar, "Tick"), 0)
                ModeBar.Dir := 0
                try WinSetTransparent(ModeBar.Alpha, ModeBar.Gui.Hwnd)
            }
            return
        }
        if (ModeBar.Dir = -1) {
            a := Min(1.0, ModeBar.Ticks / 4)
            try WinSetTransparent(Round(ModeBar.Alpha * (1 - a)), ModeBar.Gui.Hwnd)
            if (a >= 1) {
                SetTimer(ObjBindMethod(ModeBar, "Tick"), 0)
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
        SetTimer(ObjBindMethod(ModeBar, "Tick"), 16)
        return 1
    }
}

