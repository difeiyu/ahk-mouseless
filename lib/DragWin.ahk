; ============================================================
; lib/DragWin.ahk —— "用鼠标模式搬窗口"（v1.7.0，T7）
;
; 和 tools\DragAndResizeWindow.ahk 的关系（重要）：
;   tools 里那个 DragWindow() 是**物理拖拽**：按住左键、循环 WinMove 到松开，
;   还带吸附线（CollectSnapBoundaries / FindNearestSnapLine）和系统光标皮肤
;   （CursorManager/SetSystemCursor）。它面向"手在鼠标上"的场景。
;
;   鼠标模式没有"按住左键拖"这回事（左键是 Space 模拟的），所以这里实现的是
;   **切换式**拖拽：p 抓住 → hjkl/wasd 继续用现有位移模型移动**光标**，
;   窗口按"抓住时的相对偏移"跟着光标走 → 再按 p 放下。
;
;   两者共用的只有"WinMove 移动窗口"这一件事；吸附线和光标皮肤属于物理拖拽的
;   交互细节，这里不复制（协议要求：不复制粘贴、差异用参数表达）。
;   如果以后要把吸附线引进来，应该把 CollectSnapBoundaries 抽成一个可注入的
;   策略参数，而不是把 tools 里那份代码再抄一遍。
; ============================================================

; 偏移/目标坐标/软边界等纯几何由 native_runtime.dll 计算；本类只保留窗口 API。
#Include NativeRuntime.ahk

class DragWin {
    static Active := 0        ; 正在拖的窗口 hwnd（0 = 没在拖）
    static OffX := 0          ; 抓住时光标相对窗口左上角的偏移
    static OffY := 0
    static WasMax := 0        ; 抓住前是不是最大化（放下时不还原，位置由用户定）
    static Saved := 0         ; 抓住前的 {x,y,w,h}（自检/还原用）
    static Moves := 0         ; 本次拖拽实际 SetWindowPos 了多少次（测试断言用）
    static LastX := -2147483647   ; 上一帧已经挪到的左上角（哨兵值 = 强制第一帧真的挪）
    static LastY := -2147483647
    static NativeWarned := Map()  ; 按几何操作类别去重 FFI 失败日志
    static Trace := false     ; [Mouse] DragTrace=1：每帧写 drag-trace.log（查"窗口抖动"用）

    ; ---------- 光标位置：只用 DllCall，不用 MouseGetPos ----------
    ; v1.7.1 的真凶（踩坑清单第 90 条）：AHK v2 的 CoordMode 是**按线程**的，
    ; 新起的定时器线程回到默认 "Client"。
    ;   Begin() 在热键线程里跑，那里刚 CoordMode("Mouse","Screen") 过 → 取到的是屏幕坐标；
    ;   Step() 在 Mouse.Tick 的定时器线程里跑 → A_CoordModeMouse = "Client"，
    ;   MouseGetPos 返回的是**活动窗口的客户区坐标**。
    ; 于是"窗口跟着光标走"变成了"窗口跟着客户区坐标走"：窗口一移动，
    ; 同一个屏幕点在新位置上算出的客户区坐标就变了 → 再 WinMove → 再变……
    ; 用户看到的就是"窗口在拖动点和左上角之间疯狂来回移动"。
    ; GetCursorPos 永远返回屏幕坐标，与 CoordMode 无关，所以这里只用它。
    static Cursor() {
        pt := Buffer(8, 0)
        DllCall("GetCursorPos", "Ptr", pt)
        return {X: NumGet(pt, 0, "Int"), Y: NumGet(pt, 4, "Int")}
    }

    ; ---- 帧间隔 / 本帧耗时（毫秒）----
    ; 用户问"拖窗口为什么没有鼠标移动丝滑"，就把这两个量记下来：
    ;   LastGap  = 两帧之间隔了多久（定时器的实际节拍，理想值 = Mouse.TickMs）
    ;   LastMove = 本帧从读光标到 SetWindowPos 返回花了多久（跨进程窗口要等它的 UI 线程）
    ; 两者一比就知道"是掉帧"还是"每帧太贵"。见 Tic() 的日志。
    static LastTS := 0.0
    static LastGap := 0.0
    static LastMove := 0.0
    static QPC() {
        static freq := 0.0
        if (freq = 0.0) {
            v := 0
            DllCall("QueryPerformanceFrequency", "Int64*", &v)
            freq := (v > 0) ? v : 1.0
        }
        c := 0
        DllCall("QueryPerformanceCounter", "Int64*", &c)
        return c / freq * 1000.0
    }

    ; 每帧记一行：光标 / 算出来的左上角 / WinMove 之后窗口真实的左上角。
    ; 三者对不上就是有第二个写窗口的人，或者坐标系不是屏幕坐标。
    static Tic(mx, my, x, y, h) {
        ax := ay := 0
        try WinGetPos(&ax, &ay, , , "ahk_id " h)
        act := ""
        try act := WinGetClass("ahk_id " WinActive("A"))
        Util.WriteTrace("drag-trace.log", A_TickCount "`tcursor=" mx "," my
                     . "`tcoord=" A_CoordModeMouse "`tactive=" act
                     . "`tcalc=" x "," y "`tactual=" ax "," ay "`toff=" DragWin.OffX "," DragWin.OffY
                     . "`tgap=" Round(DragWin.LastGap, 2) "`tmove=" Round(DragWin.LastMove, 2) "`n")
    }

    ; 切换：没拖就开始，正在拖就放下
    static Toggle(hwnd := 0) {
        if (DragWin.Active) {
            DragWin.End()
            return false
        }
        if (!hwnd)
            hwnd := WinExist("A")
        if (!hwnd) 
            return false
        return DragWin.Begin(hwnd)
    }

    static Begin(hwnd) {
        if !WinExist("ahk_id " hwnd)
            return false

        ; 记录原始窗口状态：1=最大化, -1=最小化, 0=普通
        mm := 0
        try {
            mm := WinGetMinMax("ahk_id " hwnd)
        } catch {
            mm := 0
        }
        DragWin.WasMax := (mm = 1) ? 1 : 0
        DragWin.WasMin := (mm = -1) ? 1 : 0

        ; 最大化/最小化时先还原，否则 WinMove 会被系统忽略
        if (mm != 0) {
            try WinRestore("ahk_id " hwnd)
            Sleep 20   ; 给窗口状态一点更新时间，避免立刻取到旧位置
        }

        x := y := w := h := 0
        try {
            WinGetPos(&x, &y, &w, &h, "ahk_id " hwnd)
        } catch {
            Util.Tip("结束抓取", 1600)
            return false
        }

        ; 可选：无效尺寸直接失败
        if (w <= 0 || h <= 0) {
            Util.Tip("结束抓取", 1600)
            return false
        }

        ; 关键：光标一律用屏幕坐标（见 Cursor() 的注释，别换回 MouseGetPos）
        p := DragWin.Cursor()
        mx := p.X, my := p.Y

        off := NativeRuntime.DragOffset(mx, my, x, y)
        if (off = "") {
            Util.LogWarn("DragWin 原生抓取偏移不可用：" NativeRuntime.Err)
            return false
        }
        DragWin.OffX := off[1]
        DragWin.OffY := off[2]
        DragWin.Saved := {x: x, y: y, w: w, h: h}
        DragWin.Active := hwnd
        DragWin.Moves := 0
        DragWin.LastX := -2147483647      ; 哨兵：第一帧一定真的挪一次
        DragWin.LastY := -2147483647
        DragWin.LastTS := 0.0
        DragWin.LastGap := 0.0
        DragWin.LastMove := 0.0
        DragWin.Trace := Config.Bool("Mouse", "DragTrace", 0)
        if (DragWin.Trace) {
            try FileDelete(Paths.Log("drag-trace.log"))
            Util.WriteTrace("drag-trace.log", "begin hwnd=" hwnd " win=" x "," y " cursor=" mx "," my
                     . " off=" DragWin.OffX "," DragWin.OffY
                     . " coord=" A_CoordModeMouse "`n")
        }

        Util.LogInfo("开始搬窗口 " hwnd "（" w "x" h "，偏移 " DragWin.OffX "," DragWin.OffY "）")
        Util.Tip("开始搬窗口", 1600)
        return true
    }
    ; 每帧调用：窗口左上角 = 光标 - 偏移。光标由 Mouse.Tick 的位移模型驱动，
    ; 所以这里不产生任何"自己移动光标"的行为，两者不会互相打架。
    static Step(*) {
        if (!DragWin.Active)
            return
        h := DragWin.Active
        if (!WinExist("ahk_id " h)) {        ; 拖的过程中窗口被关掉了
            DragWin.End()
            return
        }
        t0 := DragWin.QPC()
        if (DragWin.LastTS > 0)
            DragWin.LastGap := t0 - DragWin.LastTS
        DragWin.LastTS := t0
        p := DragWin.Cursor()
        mx := p.X, my := p.Y
        target := NativeRuntime.DragTarget(mx, my, DragWin.OffX, DragWin.OffY)
        if (target = "") {
            DragWin.WarnNative("target")
            return
        }
        x := target[1]
        y := target[2]
        ; 别让窗口整块跑到屏幕外（至少留 80px 的标题条能抓回来）
        b := DragWin.Bounds(x, y)
        if (x != b.X || y != b.Y) {
            ; 光标离开可视区后窗口就停在边上，不再跟 —— 这是有意的"软边界"
            x := b.X
            y := b.Y
        }
        ; v1.7.3：别再用 AHK 的 WinMove —— 本机实测它是 110ms/次（裸 SetWindowPos 0.33ms，
        ; 差 300 倍），拖窗口只有 ~9 帧/秒，用户说的"没有鼠标模式丝滑"就是这个。
        ; 原因不在我们传的参数：WinMove 带不带 w/h、窗口是不是跨进程，都是 ~110ms；
        ; 同样的坐标交给 DllCall("SetWindowPos") 就是 0.3ms。见踩坑清单第 92 条。
        ; 位置没变（方向键没按 / 被修饰键门控）就整帧跳过，省掉一次系统调用。
        if (x = DragWin.LastX && y = DragWin.LastY) {
            DragWin.LastMove := DragWin.QPC() - t0
            if (DragWin.Trace)
                DragWin.Tic(mx, my, x, y, h)
            return
        }
        try {
            ; SWP_NOSIZE(0x1) | SWP_NOZORDER(0x4) | SWP_NOACTIVATE(0x10)
            ; 不加 SWP_ASYNCWINDOWPOS：跨进程也只 0.5ms，同步语义让"1:1 跟随"没有时延差。
            if DllCall("SetWindowPos", "Ptr", h, "Ptr", 0
                      , "Int", x, "Int", y, "Int", 0, "Int", 0
                      , "UInt", 0x0001 | 0x0004 | 0x0010, "Ptr") {
                DragWin.LastX := x
                DragWin.LastY := y
                DragWin.Moves += 1
            }
        }
        DragWin.LastMove := DragWin.QPC() - t0
        if (DragWin.Trace)
            DragWin.Tic(mx, my, x, y, h)
    }

    ; 把"窗口左上角 = 光标 − 偏移"这份账再同步一次（放下时用）。
    ; 中途可能有被跳过的帧（位置没变、或 SetWindowPos 失败），
    ; 所以放手前无条件对齐一次，保证"放下之后窗口就停在光标对应的位置"。
    static Sync() {
        if (!DragWin.Active)
            return false
        h := DragWin.Active
        if !WinExist("ahk_id " h)
            return false
        p := DragWin.Cursor()
        target := NativeRuntime.DragTarget(p.X, p.Y, DragWin.OffX, DragWin.OffY)
        if (target = "") {
            DragWin.WarnNative("sync-target")
            return false
        }
        b := DragWin.Bounds(target[1], target[2])
        ok := DllCall("SetWindowPos", "Ptr", h, "Ptr", 0
                    , "Int", b.X, "Int", b.Y, "Int", 0, "Int", 0
                    , "UInt", 0x0001 | 0x0004 | 0x0010, "Ptr")
        if (ok) {
            DragWin.LastX := b.X
            DragWin.LastY := b.Y
        }
        return ok
    }

    ; 把左上角限制在"虚拟屏幕 + 80px 余量"内；系统度量仍是 Win32 层，钳制由 Rust 计算。
    static Bounds(x, y) {
        vx := DllCall("GetSystemMetrics", "Int", 76, "Int")     ; SM_XVIRTUALSCREEN
        vy := DllCall("GetSystemMetrics", "Int", 77, "Int")     ; SM_YVIRTUALSCREEN
        vw := DllCall("GetSystemMetrics", "Int", 78, "Int")     ; SM_CXVIRTUALSCREEN
        vh := DllCall("GetSystemMetrics", "Int", 79, "Int")     ; SM_CYVIRTUALSCREEN
        if (!vw || !vh)
            return {X: x, Y: y}

        c := NativeRuntime.DragClamp(x, y, vx, vy, vw, vh, 80)
        if (c = "") {
            DragWin.WarnNative("clamp")
            return {X: x, Y: y}
        }
        return {X: c[1], Y: c[2]}
    }

    static WarnNative(kind) {
        if (DragWin.NativeWarned.Has(kind))
            return
        DragWin.NativeWarned[kind] := true
        Util.LogWarn("DragWin 原生几何不可用[" kind "]，本帧跳过窗口移动：" NativeRuntime.Err)
    }

    static End(*) {
        if (!DragWin.Active)
            return

        hwnd := DragWin.Active
        ; v1.7.3：放手前把窗口对齐到"光标 − 偏移"一次。
        ; 中途有跳过的帧（位置没变 / SetWindowPos 失败）时，这一步保证落点精确。
        DragWin.Sync()
        DragWin.Active := 0
        DragWin.LastX := -2147483647
        DragWin.LastY := -2147483647

        if (!WinExist("ahk_id " hwnd))
            return

        x := y := w := hh := 0
        try {
            WinGetPos(&x, &y, &w, &hh, "ahk_id " hwnd)
        } catch {
            return
        }

        if (w > 0 && hh > 0) {
            Util.LogInfo("放下窗口 " hwnd " 于 " x "," y "（本次移动 " DragWin.Moves " 帧）")
        }
    }
}
