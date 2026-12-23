; ============================================================
; lib/Wheel.ahk —— 键盘滚动
;
; 对照 neo-mousekeys 的 src/wheels.ahk + src/init-wheels.ahk：
;
;   neo 第 13-14 行  上下同按 / 左右同按 → 不滚
;       → Step 里由调用方给定单个方向，互斥判定在 Mouse.WheelDir()
;   neo 第 17 行     Ctrl/Win/Alt 按下 → 整段不滚
;       → gated（我们按 ModPause 名单，默认 Ctrl+Win）
;   neo 第 22-43 行  档位选择：Normal → Slow → Fast，还有 slowToggle
;       → 我们只有 Normal / Slow（Shift），没有 Fast、没有 toggle
;   neo 第 44 行     Send {Blind}{WheelX up}
;       → 不适用（我们的键不是真滚轮键，是普通字母键）
;   neo 第 45 行     WheelScroll(velocity, direction)
;   init-wheels 7-9  wX := Speed * WHEELTIME/10   （20ms 一轮 → 换算成每轮的单位数）
;   init-wheels 23-30  WheelScroll：Left/Down 取负；Up/Down 用 WHEEL，Left/Right 用 HWHEEL；
;                      DllCall("mouse_event", op, 0, 0, velocity, 0)
;
; 与 neo 的偏离：
;   1) 速度用"格/秒"表示（1 格 = 120 单位 = mouse_event 的 WHEEL_DELTA），
;      再按 dt 折算本轮单位数，并做亚单位累加 —— neo 每轮发固定整数，
;      改循环周期速度就变，且做不到 2 格/秒这种低速。
;   2) 松手后的惯性滑行是 neo 没有的（用户明确要），
;      `WheelInertia=0` 即可退回 neo 的"松手即停"。
; ============================================================

class Wheel {
    static Normal := 20.0        ; 格/秒（≈ neo 的 20.8）
    static Slow   := 2.0         ; 格/秒（≈ neo 的 1.67）
    static Inertia := 1
    static Decay   := 0.85       ; 每 10ms 的衰减倍率
    static StopBelow := 20.0     ; 单位/秒，低于它就直接停，免得无限滑

    static DELTA  := 120         ; 一格
    static MOUSEEVENTF_WHEEL  := 0x0800
    static MOUSEEVENTF_HWHEEL := 0x1000

    static Vel  := 0.0           ; 当前速度，单位/秒（负 = 左/下）
    static Acc  := 0.0           ; 亚单位余量
    static Axis := "v"           ; 惯性滑行要记住轴：v 垂直 / h 水平
    static DryRun := false       ; true = 只算不发（测试用）

    ; 滚轮"发给谁"，三种口径：
    ;   auto（默认，v1.7.4）—— 指针在**前台窗口这棵树**上：交给系统按指针派发
    ;                        （mouse_event，和真滚轮/触控板完全同一条路）；
    ;                        指针不在前台窗口上：投消息给前台窗口（v1.6.2 的做法）。
    ;   window —— 永远 PostMessage 给前台窗口（老行为，留着当逃生门）
    ;   pointer —— 永远 mouse_event（neo 的老行为）
    ; 为什么要有 auto（用户报的 UWP「设置」与资源管理器滚不动）：
    ;   · Win10「设置」是 ApplicationFrameHost 托管的 UWP，WM_MOUSEWHEEL 投给外壳窗口
    ;     `ApplicationFrameWindow` 没人处理（真正的输入窗口是里面那个 CoreWindow / InputSink）；
    ;   · 资源管理器一个窗口里有两个可滚区域（左侧导航树、右侧文件列表），
    ;     投给顶层窗口更不知道该滚哪个。
    ;   真实滚轮不是"投给某个 hwnd"，而是系统按指针位置找到接滚动的那一层再往下发。
    ;   所以指针就在前台窗口上时，直接借用系统这条路 —— 我们不再猜 hwnd。
    static Target := "auto"
    static WM_MOUSEWHEEL  := 0x020A
    static WM_MOUSEHWHEEL := 0x020E

    static Configure(normal, slow, inertia, decay, target := "") {
        if (normal > 0)
            Wheel.Normal := normal
        if (slow > 0)
            Wheel.Slow := slow
        Wheel.Inertia := inertia ? 1 : 0
        if (decay > 0 && decay < 1)
            Wheel.Decay := decay
        if (target = "pointer" || target = "window" || target = "auto")
            Wheel.Target := target
    }

    ; 指针位置：**必须**用 DllCall("GetCursorPos")
    ; v1.7.4 修：原来这里是 MouseGetPos，而 Wheel.Step 跑在 Mouse.Tick 的定时器线程里，
    ; 那个线程的 CoordMode("Mouse") 是默认的 Client —— 拿到的是**活动窗口的客户区坐标**，
    ; 和 WinGetClientPos 给的屏幕坐标永远对不上，于是 Anchor 的"指针在窗口里"判定永远为假，
    ; 永远退回"窗口中部"。也就是"我指着哪儿就滚哪儿"其实从来没生效过（和 DragWin v1.7.1 同一个坑）。
    static Cursor() {
        pt := Buffer(8, 0)
        DllCall("GetCursorPos", "Ptr", pt)
        return {x: NumGet(pt, 0, "Int"), y: NumGet(pt, 4, "Int")}
    }

    ; 落点：指针在客户区内就用指针，否则取 1/2 宽、1/3 高处
    static Anchor(mx, my, cx, cy, cw, ch) {
        inside := (mx >= cx && mx < cx + cw && my >= cy && my < cy + ch)
        return inside ? {x: mx, y: my} : {x: cx + cw // 2, y: cy + ch // 3}
    }

    ; wParam：高 16 位是有符号的滚动量
    static WParam(n) => ((n & 0xFFFF) << 16)
    ; lParam：低 16 位 x、高 16 位 y（屏幕坐标）
    static LParam(x, y) => ((y & 0xFFFF) << 16) | (x & 0xFFFF)

    ; 屏幕上那个点上的窗口；不属于前台窗口就退回前台窗口本身
    static WindowAt(x, y, fg) {
        h := DllCall("WindowFromPoint", "Int64", (y << 32) | (x & 0xFFFFFFFF), "Ptr")
        if (!h)
            return fg
        root := DllCall("GetAncestor", "Ptr", h, "UInt", 2, "Ptr")   ; GA_ROOT
        return (root = fg) ? h : fg
    }

    ; 走哪条路：mouse（系统按指针派发，真滚轮）/ post（投消息给前台窗口）
    static Route() {
        if (Wheel.Target = "pointer")
            return "mouse"
        if (Wheel.Target = "window")
            return "post"
        fg := WinExist("A")
        if (!fg)
            return "mouse"
        p := Wheel.Cursor()
        h := DllCall("WindowFromPoint", "Int64", (p.y << 32) | (p.x & 0xFFFFFFFF), "Ptr")
        if (!h)
            return "post"
        root := DllCall("GetAncestor", "Ptr", h, "UInt", 2, "Ptr")
        return (root = fg) ? "mouse" : "post"
    }

    ; 真正发出去。返回 "post" / "mouse"（走了哪条路，测试用）
    ; route 省略时按 Wheel.Target 现算。
    static Emit(n, horizontal, route := "") {
        if (Wheel.DryRun)
            return "dry"
        if (route = "")
            route := Wheel.Route()
        op := horizontal ? Wheel.MOUSEEVENTF_HWHEEL : Wheel.MOUSEEVENTF_WHEEL
        if (route = "mouse") {
            ; 真滚轮：系统按**当前指针位置**找到该滚的那一层（UWP 的 CoreWindow、
            ; Chromium 的 RenderWidgetHost、资源管理器的文件列表 vs 导航树，全自动）。
            DllCall("mouse_event", "UInt", op, "UInt", 0, "UInt", 0, "Int", n, "UPtr", 0)
            return "mouse"
        }
        h := WinExist("A")
        if (!h) {
            DllCall("mouse_event", "UInt", op, "UInt", 0, "UInt", 0, "Int", n, "UPtr", 0)
            return "mouse"
        }
        WinGetClientPos(&cx, &cy, &cw, &ch, "ahk_id " h)
        if (cw <= 0 || ch <= 0) {
            DllCall("mouse_event", "UInt", op, "UInt", 0, "UInt", 0, "Int", n, "UPtr", 0)
            return "mouse"
        }
        p2 := Wheel.Cursor()                    ; 屏幕坐标（别用 MouseGetPos，见 Cursor）
        p := Wheel.Anchor(p2.x, p2.y, cx, cy, cw, ch)
        ; 落点上真正"接滚轮"的窗口（可能是子控件：Edit、Chrome_RenderWidgetHostHWND…），
        ; 只有它属于前台窗口时才用它 —— 真实的滚轮消息本来也是给指针底下那个窗口的。
        to := Wheel.WindowAt(p.x, p.y, h)
        msg := horizontal ? Wheel.WM_MOUSEHWHEEL : Wheel.WM_MOUSEWHEEL
        PostMessage(msg, Wheel.WParam(n), Wheel.LParam(p.x, p.y), , "ahk_id " to)
        return "post"
    }

    ; 取整到整格（120 单位）：真滚轮只认整格，很多程序对 <120 的增量直接无视。
    ; 返回 0 = 这一帧还不够一格。
    static Whole(n) {
        if (n = 0)
            return 0
        return (n < 0) ? -((-n) // Wheel.DELTA) * Wheel.DELTA
                       : (n // Wheel.DELTA) * Wheel.DELTA
    }

    static Reset() {
        Wheel.Vel := 0.0
        Wheel.Acc := 0.0
        Wheel.Axis := "v"
    }

    ; dir: "" / "up" / "down" / "left" / "right"
    ; 返回本轮发出的单位数（测试用，实际已发出去）
    static Step(dtMs, dir, slow, gated) {
        ; 门控（Ctrl/Win 按住）：立刻停，不留惯性 —— 和 neo 一样"整段不滚"
        if (gated) {
            Wheel.Vel := 0.0
            Wheel.Acc := 0.0
            return 0
        }
        if (dtMs <= 0)
            dtMs := 1

        if (dir != "") {
            target := (slow ? Wheel.Slow : Wheel.Normal) * Wheel.DELTA
            Wheel.Vel := (dir = "left" || dir = "down") ? -target : target
            Wheel.Axis := (dir = "left" || dir = "right") ? "h" : "v"
        } else if (Wheel.Inertia && Wheel.Vel != 0) {
            Wheel.Vel *= Wheel.Decay ** (dtMs / 10.0)
            if (Abs(Wheel.Vel) < Wheel.StopBelow)
                Wheel.Vel := 0.0
        } else {
            Wheel.Vel := 0.0
        }

        if (Wheel.Vel = 0 && Wheel.Acc = 0)
            return 0

        acc := Wheel.Acc + Wheel.Vel * dtMs / 1000.0
        ; 1e-9 余量同上：2.4×5 在浮点里凑不到整 12，会让慢速档系统性少滚
        n := (acc < 0) ? Ceil(acc - 1e-9) : Floor(acc + 1e-9)
        Wheel.Acc := acc - n
        if (n = 0)
            return 0

        route := Wheel.Route()
        if (route = "mouse" && !Wheel.DryRun) {
            whole := Wheel.Whole(n)
            if (whole = 0) {
                Wheel.Acc += n
                return 0
            }
            Wheel.Acc += n - whole
            n := whole
        }
        Wheel.Emit(n, Wheel.Axis = "h", route)
        return n
    }

    static Busy() => (Wheel.Vel != 0)
}
