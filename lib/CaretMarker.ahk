; ============================================================
; lib/CaretMarker.ahk —— 文本插入符（caret）浮动标记（v1.8.4）
;
; 做什么：在 normal / visual 模式下，把"文本插入符现在在哪"用一个小色块
;         标出来（normal 绿 / visual 紫，与顶部 ModeBar 同色）。它不是
;         替换系统插入符，而是**贴在插入符左边**的一层浮动窗口 —— 见下面的
;         "为什么不 CreateCaret"。
;
; ------------------------------------------------------------------
; 【与 Cursor 不是一回事】
; lib\Indicator.ahk 管的是**鼠标光标皮肤**（SetSystemCursor 换 .cur）。
; 插入符是另一个对象（系统 caret / 应用自绘 caret），两者机制、坐标系、
; 生命周期都不同，本文件**不碰**光标，Indicator.ahk 也**不碰**插入符。
; 共用的是"模式钩子 + 配置 + 退出清理"这套外壳，绘制与定位各走各的。
;
; ------------------------------------------------------------------
; 【为什么不 CreateCaret/SetCaretPos 直接换掉系统的 caret】
; 那套 API 只作用于**调用线程自己的窗口**：CreateCaret 绑的是本线程的
; caret，对别的进程（Edge / 记事本 / Word）的输入框无效 —— 这是 Win32
; 的既有语义，不是实现技巧问题。参考实现 language-indicator 也没有走这
; 条路，它同样是"浮层标记 + 位置检测"。所以这里选 B 方案（overlay）。
;
; ------------------------------------------------------------------
; 【位置检测：两条链 + 亲和缓存 + 失败就藏】
;   A. GetGUIThreadInfo(0).rcCaret → 经典控件（EDIT / RichEdit / 多数 Win32）
;      实测本机：记事本 Notepad!Edit1 一次 0.00ms（含 15/15 命中），坐标
;      与 UIA 完全一致（514,274,1x27）。
;   B. UIA TextPattern(2) 的 caret range → Chromium / UWP / 自绘文本
;      实测本机：Edge 地址栏 15/15 命中（160,15,2x20），平均 2.07ms/次，
;      记事本同样 15/15（与 A 对齐）。
;
; 【MSAA OBJID_CARET 被**主动排除**，有实测依据】
;   AccessibleObjectFromWindow(hwnd, OBJID_CARET, IID_IAccessible) 在本机
;   Edge（Chromium）窗口上**永久阻塞**（实测：进程卡死 >60s，只能杀）。
;   一旦放进 25ms 的定时器里，整个键盘层会一起冻住。参考实现也把它排在
;   很后面。结论：不做，写在这里免得以后有人"顺手补上"。
;
; 亲和缓存：同一个窗口（进程名&类）记住了哪条链成功过，下一帧先试它，
; 免得 Chromium 每次都白跑一遍 GTI。
;
; 降级：两条链都不给位置（焦点在按钮/空白/没插入符）→ 直接隐藏窗口，
; 不猜、不画在上一帧的位置。
;
; ------------------------------------------------------------------
; 【绘制层】
; 一个 -Caption +AlwaysOnTop +ToolWindow 的小 Gui：
;   WS_EX_NOACTIVATE   不抢焦点（键盘层的前提）
;   WS_EX_TRANSPARENT  鼠标穿透（鼠标模式点得到它下面的窗口）
;   WS_EX_TOOLWINDOW   不进任务栏 / Alt+Tab
; 位置全部走裸 SetWindowPos（SWP_NOACTIVATE|SWP_SHOWWINDOW）。
; 为什么不用 WinMove：本机实测 AHK 的 WinMove 一次 ~110ms，25ms 的帧率
; 会被它拖死（DragWin 早就踩过这个坑，这里同理）。
; 位置/尺寸/颜色都没变时**一次系统调用都不做**，静止时零开销。
;
; 形状：Shape（normal 用）/ ShapeVisual（visual 用，留空 = 跟 Shape 一样）
;   bar    细竖条
;   block  实心方块（vim 的 block 手感）
;   box    空心方框（框体 = SetWindowRgn 挖掉中间，中间是真的"没有窗口"，
;          不是色键抠出来的 —— 见 SetRegion）
;   png    assets\carets\ 下的图片，白底会被 TransColor 抠掉
; 默认 normal=box（绿色空心框）、visual=block（紫色实心块）。
;
; ------------------------------------------------------------------
; 【节流】
; PollMs 默认 25（40Hz）。检测一次 0~2.1ms，也就是最坏 ~8% 单核。
; IdleMs（默认 900ms）内没有任何键鼠输入时，这一帧**只走 GTI**（0.00ms）、
; 跳过 UIA —— 注意不是整帧停摆：插入符还可能被程序自己移动（输入法组词、
; 自动补全、我们自己发的方向键），整帧跳过会让标记停在旧位置。
; 实测（test\caret-smoke.ahk）：静止 5 秒，1000 帧里 UIA 调用 0 次，位置照跟。
;
; 配置（config.ini）：
;   [Caret] Enabled / Modes / Shape / ShapeVisual / Border / Width / Radius
;           OffsetX / OffsetY / Alpha / PollMs / IdleMs / Color / ColorVisual
;           PngDir / Verbose / UseUia
; ============================================================

#Requires AutoHotkey v2.0
#Include ..\vendor\UIA.ahk

class CaretMarker {
    ; ---------- 运行时状态 ----------
    static Gui := 0
    static Hwnd := 0
    static Pic := 0                  ; Shape=png 时的 Picture 控件
    static TimerOn := false
    static TimerFn := 0
    static TickError := {Count: 0, Message: "", LoggedAt: 0, Interval: 5000}
    static State := ""               ; "" / "normal" / "visual"
    static Pos := 0                  ; 最近一次检测结果 {x,y,w,h,method}
    static LastPaint := {x: -99999, y: -99999, w: 0, h: 0, color: "", shape: ""}
    static Affinity := Map()         ; "进程名|类名" → "gti" / "uia"
    static Shown := false            ; 窗口当前是否可见（和 IsWindowVisible 对齐）
    static PicFile := ""             ; Shape=png 时当前素材路径
    static Hollow := false           ; 当前区域是不是空心框（Shape=box）
    static LastMethod := ""
    static LastErr := ""
    static InitDone := false
    static ExitBound := 0

    ; 统计（自检 / 诊断用，不进热路径）
    static Ticks := 0                ; 定时器被叫醒多少次
    static Hit := 0                  ; 其中拿到位置多少次
    static Blanked := 0              ; 因拿不到位置而隐藏多少次
    static Moves := 0                ; 真正挪过窗口多少次
    static Paints := 0               ; 建过几次窗口

    ; ---------- 配置（Init 里从 config.ini 覆盖）----------
    static Enabled := false
    static ActiveModes := ["normal", "visual"]
    static Shape := "box"            ; normal 的形状
    static ShapeVisual := "block"    ; visual 的形状（留空 = 跟 Shape 一样）
    static Border := 2               ; Shape=box 的框体粗细（像素）
    static Width := 3
    static BlockRatio := 0.6
    static MinH := 14
    static Radius := 1
    static OffX := -1
    static OffY := 0
    static Alpha := 240
    static PollMs := 25
    static IdleMs := 900
    static ColorNormal := "35C759"
    static ColorVisual := "AF52DE"
    static PngDir := Paths.Asset("carets", "")
    static UseUia := true            ; 关掉就只走 GTI（见 config [Caret] UseUia）
    static Verbose := false

    ; ============================================================
    ; 初始化（模块 Declare 里调；重复调用是幂等的）
    ; ============================================================
    static Init() {
        if (CaretMarker.InitDone)
            return CaretMarker.Enabled
        CaretMarker.InitDone := true

        CaretMarker.Enabled := Config.Bool("Caret", "Enabled", 1)
        modes := Config.Get("Caret", "Modes", "normal,visual")
        CaretMarker.ActiveModes := []
        for m in StrSplit(modes, ",")
            if (Trim(m) != "")
                CaretMarker.ActiveModes.Push(Trim(m))

        CaretMarker.Shape := Config.Get("Caret", "Shape", "box")
        CaretMarker.ShapeVisual := Config.Get("Caret", "ShapeVisual", "block")
        CaretMarker.Border := Max(1, Config.Num("Caret", "Border", 2))
        CaretMarker.Width := Config.Num("Caret", "Width", 3)
        CaretMarker.BlockRatio := Config.Num("Caret", "BlockRatio", 0.6)
        CaretMarker.MinH := Config.Num("Caret", "MinH", 14)
        CaretMarker.Radius := Config.Num("Caret", "Radius", 1)
        CaretMarker.OffX := Config.Num("Caret", "OffsetX", -1)
        CaretMarker.OffY := Config.Num("Caret", "OffsetY", 0)
        CaretMarker.Alpha := Config.Num("Caret", "Alpha", 240)
        CaretMarker.PollMs := Max(10, Config.Num("Caret", "PollMs", 25))
        CaretMarker.IdleMs := Config.Num("Caret", "IdleMs", 900)
        CaretMarker.ColorNormal := Config.Get("Caret", "Color", "35C759")
        CaretMarker.ColorVisual := Config.Get("Caret", "ColorVisual", "AF52DE")
        pngDir := Config.Get("Caret", "PngDir", "carets")
        if !RegExMatch(pngDir, "i)^[A-Z]:\\|^\\\\")
            pngDir := Paths.AssetDir "\" pngDir
        CaretMarker.PngDir := pngDir
        CaretMarker.UseUia := Config.Bool("Caret", "UseUia", 1)
        CaretMarker.Verbose := Config.Bool("Caret", "Verbose", 0)

        ; OnExit 回调返回非 0 = 取消退出（本项目血泪），所以这里必须 return 0
        CaretMarker.ExitBound := ObjBindMethod(CaretMarker, "OnExit")
        OnExit(CaretMarker.ExitBound)

        modes := ""
        for m in CaretMarker.ActiveModes
            modes .= (modes = "" ? "" : ",") m
        Util.LogInfo("Caret 标记：" (CaretMarker.Enabled ? "已启用" : "已关闭")
               . "（模式 " modes
               . "，形状 normal=" CaretMarker.Shape "/visual=" CaretMarker.ShapeFor("visual")
               . (CaretMarker.ShapeFor("visual") = "box" || CaretMarker.Shape = "box"
                  ? "（框体 " CaretMarker.Border "px）" : "")
               . "，帧率 " Round(1000 / CaretMarker.PollMs) "Hz"
               . "，空闲阈值 " CaretMarker.IdleMs "ms）")
        return CaretMarker.Enabled
    }

    ; 这个模式要不要显示标记
    static Wants(mode) => InList(CaretMarker.ActiveModes, mode)

    ; 某个状态用哪种形状（ShapeVisual 留空 = 跟 Shape 一样）
    static ShapeFor(state) {
        s := (state = "visual") ? CaretMarker.ShapeVisual : CaretMarker.Shape
        return (Trim(s) = "") ? CaretMarker.Shape : s
    }

    ; ============================================================
    ; 对外：显示 / 隐藏 / 开关 / 还原
    ; ============================================================
    static Show(state) {
        if (!CaretMarker.Enabled || App.DryRun)
            return 0
        ; A1：首帧 Detect 可能走 UIA（~2ms），不在模式切换同步段里做；同槽留最新。
        Async.Post(() => CaretMarker.ShowInner(state), "caret")
        return 1
    }

    static ShowInner(state) {
        CaretMarker.State := (state = "visual") ? "visual" : "normal"
        CaretMarker.StartTimer()
        CaretMarker.Tick(true)          ; 进模式这一帧必须画出来（不受空闲判断影响）
        return 1
    }

    static Hide(*) {
        CaretMarker.State := ""
        CaretMarker.StopTimer()
        CaretMarker.Blank()
        return 1
    }

    ; 运行时开关（热键 / 设置台用）
    static Toggle(*) {
        CaretMarker.Enabled := !CaretMarker.Enabled
        if (!CaretMarker.Enabled) {
            CaretMarker.Hide()
            Util.LogInfo("Caret 标记：手动关闭")
            Util.Tip("Caret 标记：关", 1200)
            return 0
        }
        Util.LogInfo("Caret 标记：手动打开")
        Util.Tip("Caret 标记：开", 1200)
        if (CaretMarker.Wants(Modes.Current))
            CaretMarker.Show(Modes.Current)
        return 1
    }

    ; 幂等清理：退出、模块停用、测试收尾都走这里
    static Restore(*) {
        CaretMarker.StopTimer()
        CaretMarker.State := ""
        if (CaretMarker.Gui) {
            try CaretMarker.Gui.Destroy()
        }
        CaretMarker.Gui := 0
        CaretMarker.Hwnd := 0
        CaretMarker.Pic := 0
        CaretMarker.Pos := 0
        CaretMarker.LastPaint := {x: -99999, y: -99999, w: 0, h: 0, color: "", shape: ""}
        return 0
    }

    static OnExit(reason, code) {
        Util.GuardCall(Util.ExitError, "CaretMarker 退出恢复失败"
                     , (*) => CaretMarker.Restore())
        return 0                 ; 非 0 = 取消退出
    }

    ; ============================================================
    ; 定时器
    ; ============================================================
    static StartTimer() {
        if (CaretMarker.TimerOn || App.DryRun)
            return
        if (!CaretMarker.TimerFn)
            CaretMarker.TimerFn := ObjBindMethod(CaretMarker, "SafeTick")
        SetTimer(CaretMarker.TimerFn, CaretMarker.PollMs)
        CaretMarker.TimerOn := true
    }

    static StopTimer() {
        if (!CaretMarker.TimerOn)
            return
        SetTimer(CaretMarker.TimerFn, 0)
        CaretMarker.TimerOn := false
    }

    ; 周期定时器边界：检测/UIA/GDI 绘制异常不能逃出 25ms 定时器线程弹框。
    ; 与 Mouse.SafeTick 共用 Util.GuardTimer 的捕获、计数和限流；这里不自动停表，
    ; 因为下一帧可能由窗口切换/控件变化自行恢复，停表会让插入符标记永久消失。
    static SafeTick(*) {
        Util.GuardTimer(CaretMarker.TickError
            , "CaretMarker.Tick 定时器异常已隔离，未自动停止标记"
            , (*) => CaretMarker.Tick())
    }

    ; 一帧：查位置 → 画；查不到 → 藏
    ; force=true：跳过"空闲就跳过"的判断。进模式那一下必须走这条，
    ; 否则用户静止 1 秒后才进 normal 时，第一帧会被空闲判断直接吞掉，
    ; 标记要等到下一次按键才出现。
    static Tick(force := false) {
        if (!CaretMarker.State || !CaretMarker.Enabled) {
            CaretMarker.StopTimer()
            return
        }
        CaretMarker.Ticks += 1
        ; 用户停手：只保留最便宜的 GetGUIThreadInfo（实测 0.00ms）继续跟随，
        ; 省掉 UIA 那 2ms；不是整帧停摆 —— 插入符仍可能被程序自己移动
        ; （输入法组词、自动补全、我们自己发的方向键）。
        cheap := (!force && CaretMarker.IdleMs > 0 && A_TimeIdle > CaretMarker.IdleMs)

        pos := CaretMarker.Detect(cheap)
        if (!pos) {
            if (!cheap)               ; 便宜那条查不到不算"没插入符"，别闪
                CaretMarker.Blank()
            return
        }
        CaretMarker.Hit += 1
        CaretMarker.Pos := pos
        CaretMarker.Paint(pos)
    }

    ; ============================================================
    ; 位置检测
    ; ============================================================
    ; 返回 {x, y, w, h, method} 或 0。x/y 是**屏幕物理像素**（左上角）。
    ; cheap=true：只走 GetGUIThreadInfo（0.00ms），不碰 UIA（2.07ms）。
    ;             空闲帧用这个，经典控件的标记照样跟着走。
    static Detect(cheap := false) {
        fg := DllCall("GetForegroundWindow", "Ptr")
        if (!fg)
            return 0
        fgPid := CaretMarker.WinPid(fg)
        if (!fgPid)
            return 0

        key := CaretMarker.AffKey(fg)
        prefer := CaretMarker.Affinity.Has(key) ? CaretMarker.Affinity[key] : ""
        order := (prefer = "uia") ? ["uia", "gti"] : ["gti", "uia"]
        if (!CaretMarker.UseUia) {
            ; 只留 GTI：Chromium / UWP 里不会出现标记，但**绝不会**因为 UIA 阻塞而冻住键盘层
            if (prefer = "uia")
                return 0
            order := ["gti"]
        }
        if (cheap) {
            ; 便宜帧只查这一条；亲和记录说"这个窗口只认 UIA"时就不查了
            if (prefer = "uia")
                return 0
            order := ["gti"]
        }

        for m in order {
            r := 0
            try {
                if (m = "gti")
                    r := CaretMarker.PosGti(fg, fgPid)
                else
                    r := CaretMarker.PosUia(fg, fgPid)
            } catch as e {
                CaretMarker.LastErr := m "：" e.Message
                r := 0
            }
            if (r) {
                r.method := m
                if (!cheap && prefer != m) {
                    CaretMarker.Affinity[key] := m
                    if (CaretMarker.Verbose)
                        Util.LogDebug("Caret 亲和：" key " → " m)
                }
                if (m != CaretMarker.LastMethod) {
                    CaretMarker.LastMethod := m
                    if (CaretMarker.Verbose)
                        Util.LogDebug("Caret 检测链：" m "（" key "）")
                }
                return r
            }
        }
        if (cheap)
            return 0                      ; 便宜帧查不到不改亲和、不清空状态
        if (CaretMarker.Affinity.Has(key))
            CaretMarker.Affinity.Delete(key)
        CaretMarker.LastMethod := ""
        return 0
    }

    ; A：GetGUIThreadInfo（前台线程的 caret 矩形，客户区坐标 → 屏幕）
    static PosGti(fg, fgPid) {
        x64 := A_PtrSize = 8
        gti := Buffer(x64 ? 72 : 48, 0)
        NumPut("uint", gti.Size, gti)
        if (!DllCall("GetGUIThreadInfo", "uint", 0, "ptr", gti))
            return 0
        hCaret := NumGet(gti, x64 ? 48 : 28, "ptr")
        if (!hCaret)
            return 0
        ; caret 必须属于前台窗口那个进程，否则是别的程序的残留
        if (CaretMarker.WinPid(hCaret) != fgPid)
            return 0
        off := x64 ? 56 : 32
        l := NumGet(gti, off, "int"), t := NumGet(gti, off + 4, "int")
        r := NumGet(gti, off + 8, "int"), b := NumGet(gti, off + 12, "int")
        if (b - t < 1 && r - l < 1)
            return 0                 ; 退化矩形 = 这个控件根本没给位置

        pt := Buffer(16, 0)
        NumPut("int", l, pt, 0), NumPut("int", t, pt, 4)
        NumPut("int", r, pt, 8), NumPut("int", b, pt, 12)
        DllCall("MapWindowPoints", "ptr", hCaret, "ptr", 0, "ptr", pt, "uint", 2)

        x := NumGet(pt, 0, "int"), y := NumGet(pt, 4, "int")
        x2 := NumGet(pt, 8, "int"), y2 := NumGet(pt, 12, "int")
        w := Max(1, x2 - x), h := y2 - y
        if (h < 1)
            return 0
        if (!CaretMarker.NearWindow(fg, x, y, h))
            return 0
        return {x: x, y: y, w: w, h: h}
    }

    ; B：UIA TextPattern(2) 的 caret range（自绘文本 / Chromium / UWP）
    static PosUia(fg, fgPid) {
        el := UIA.GetFocusedElement()
        if (!el)
            return 0
        ; 焦点元素必须属于前台窗口，否则会把别处的 caret 画过来
        try {
            if (el.ProcessId != fgPid)
                return 0
        } catch
            return 0

        tp := 0
        try tp := el.TextPattern       ; 有 TextPattern2 就返回 2（带 GetCaretRange）
        if (!tp)
            return 0

        rng := 0, active := 0
        try rng := tp.GetCaretRange(&active)
        if (!rng) {
            try rng := tp.SelectionRange
        }
        if (!rng)
            return 0

        ; 退化的 range 要先扩成一个字符，才拿得到矩形
        try rng.ExpandToEnclosingUnit(UIA.TextUnit.Character)
        rects := rng.GetBoundingRectangles()
        if (rects.Length < 1)
            return 0

        rc := rects[1]
        if (rc.h < 1 && rc.w < 1)
            return 0
        ; 选区起点的矩形可能是一整行（w 很大）：只取左边缘那条
        w := (rc.w >= 1 && rc.w <= 4) ? rc.w : 1
        h := rc.h
        if (h < 1)
            return 0
        if (!CaretMarker.NearWindow(fg, rc.x, rc.y, h))
            return 0
        return {x: rc.x, y: rc.y, w: w, h: h}
    }

    ; caret 矩形是否落在前台窗口范围内（±8px 容忍温 border）
    static NearWindow(fg, x, y, h) {
        r := Buffer(16, 0)
        if (!DllCall("GetWindowRect", "ptr", fg, "ptr", r, "int"))
            return false
        l := NumGet(r, 0, "int"), t := NumGet(r, 4, "int")
        rr := NumGet(r, 8, "int"), b := NumGet(r, 12, "int")
        if (x < l - 8 || x > rr + 8)
            return false
        if (y < t - 8 || y + h > b + 8)
            return false
        ; 屏幕外（多显示器负坐标也在这里挡掉明显的脏坐标）
        if (x < -32000 || y < -32000)
            return false
        return true
    }

    ; ============================================================
    ; 绘制
    ; ============================================================
    static Paint(pos) {
        if (App.DryRun)
            return 0
        h := Max(CaretMarker.MinH, pos.h)
        shape := CaretMarker.ShapeFor(CaretMarker.State)
        if (shape = "block" || shape = "box")
            w := Max(2, Round(h * CaretMarker.BlockRatio))
        else if (shape = "png")
            w := Max(2, CaretMarker.Width)
        else
            w := Max(1, CaretMarker.Width)
        if (!CaretMarker.PaintInto(pos, w, h, CaretMarker.State))
            return 0
        return 1
    }

    static PaintInto(pos, w, h, state) {
        x := pos.x + CaretMarker.OffX
        y := pos.y + CaretMarker.OffY
        color := (state = "visual") ? CaretMarker.ColorVisual : CaretMarker.ColorNormal
        shape := CaretMarker.ShapeFor(state)
        last := CaretMarker.LastPaint

        ; 形状也要进缓存键：normal=box / visual=block 时尺寸可能一样、只有形状变，
        ; 少了这一项就会"切了视觉态但画的还是空框"
        if (CaretMarker.Hwnd && x = last.x && y = last.y && w = last.w && h = last.h
                && color = last.color && shape = last.shape && CaretMarker.Shown)
            return 1                 ; 一模一样：一次系统调用都不做

        if (!CaretMarker.EnsureGui())
            return 0

        if (shape != "png" && color != last.color)
            try CaretMarker.Gui.BackColor := color

        if (shape = "png")
            CaretMarker.SyncPicture(state, w, h)

        if (w != last.w || h != last.h || shape != last.shape)
            CaretMarker.SetRegion(shape, w, h)

        ; 裸 SetWindowPos：SWP_NOACTIVATE | SWP_SHOWWINDOW
        ok := DllCall("SetWindowPos", "ptr", CaretMarker.Hwnd, "ptr", -1
                    , "int", x, "int", y, "int", w, "int", h
                    , "uint", 0x0010 | 0x0040, "int")
        if (!ok)
            return 0
        if (x != last.x || y != last.y)
            CaretMarker.Moves += 1
        CaretMarker.Shown := true
        CaretMarker.LastPaint := {x: x, y: y, w: w, h: h, color: color, shape: shape}
        return 1
    }

    static EnsureGui() {
        if (CaretMarker.Gui)
            return 1
        g := Gui("-Caption +AlwaysOnTop +ToolWindow -DPIScale", "CaretMarker")
        g.MarginX := 0
        g.MarginY := 0
        WinSetExStyle("+0x08000000", g)     ; WS_EX_NOACTIVATE：不抢焦点
        WinSetExStyle("+0x00000020", g)     ; WS_EX_TRANSPARENT：鼠标穿透
        WinSetExStyle("+0x00000080", g)     ; WS_EX_TOOLWINDOW：不进任务栏/Alt+Tab
        g.BackColor := CaretMarker.ColorNormal
        CaretMarker.Gui := g
        CaretMarker.Hwnd := g.Hwnd
        ; 先建出来但**不显示**，位置交给第一次 SetWindowPos 一次性放好
        g.Show("NA Hide x0 y0 w1 h1")
        try WinSetTransparent(CaretMarker.Alpha, g)
        if (CaretMarker.Shape = "png")
            CaretMarker.SyncPicture("normal", 3, 20)
        CaretMarker.Paints += 1
        CaretMarker.Shown := false
        return CaretMarker.Hwnd ? 1 : 0
    }

    ; Shape=png：白底图 + TransColor 抠白（assets\carets\ 下的素材就是这个约定）
    static SyncPicture(state, w, h) {
        file := CaretMarker.PngDir . "\" . (state = "visual" ? "visual" : "normal") . ".png"
        if (!FileExist(file))
            file := CaretMarker.PngDir . "\" . (state = "visual" ? "normal" : "visual") . ".png"
        if (!FileExist(file)) {
            ; 没素材就退回 bar，别留一个空窗口
            CaretMarker.LastErr := "png 素材不存在：" CaretMarker.PngDir
            try CaretMarker.Gui.BackColor := (state = "visual") ? CaretMarker.ColorVisual : CaretMarker.ColorNormal
            return 0
        }
        if (CaretMarker.Pic && CaretMarker.PicFile = file) {
            try CaretMarker.Pic.Move(0, 0, w, h)
            return 1
        }
        if (!CaretMarker.Pic) {
            CaretMarker.Pic := CaretMarker.Gui.Add("Picture", "x0 y0 w" w " h" h, file)
            try WinSetTransColor("FFFFFF", CaretMarker.Gui)
        } else {
            try CaretMarker.Pic.Value := file
        }
        CaretMarker.PicFile := file
        return 1
    }

    ; ---------- 工具 ----------
    ; ============================================================
    ; 窗口形状（Shape=box 的空心就是靠这个，不是色键）
    ;
    ; 做法：外层圆角矩形 RGN_DIFF 内层圆角矩形，剩下的**只有框体那几圈像素
    ; 属于这个窗口**。中间不是"被抠成透明"，而是根本不是窗口的一部分：
    ; 底下文字原样透出，鼠标也点得到底下的窗口（和 WS_EX_TRANSPARENT 一个效果）。
    ; 比 TransColor 色键干净：不用担心框色和桌面颜色撞色，也不用内嵌一个
    ; 反色子控件（子控件的 Static 背景在主题下未必听 BkColor 的话）。
    ;
    ; 所有权：SetWindowRgn 成功后区域归系统管，**不要再 DeleteObject**；
    ; 失败要自己删。三个临时 region（outer/inner/ring）的删法见下。
    ; ============================================================
    static SetRegion(shape, w, h) {
        if (!CaretMarker.Hwnd || w < 1 || h < 1)
            return 0
        r := Max(0, CaretMarker.Radius)
        b := (shape = "box") ? Min(CaretMarker.Border, Max(0, (Min(w, h) - 2) // 2)) : 0

        outer := DllCall("CreateRoundRectRgn", "int", 0, "int", 0, "int", w + 1, "int", h + 1
                       , "int", r * 2, "int", r * 2, "ptr")
        if (!outer) {
            CaretMarker.LastErr := "CreateRoundRectRgn 失败"
            return 0
        }
        if (b <= 0) {
            ; 实心：直接用它当窗口区域。SetWindowRgn 接管所有权，不删。
            CaretMarker.Hollow := false
            if (!DllCall("SetWindowRgn", "ptr", CaretMarker.Hwnd, "ptr", outer, "int", 1)) {
                DllCall("DeleteObject", "ptr", outer)
                return 0
            }
            return 1
        }
        ; 空心：内层圆角要比外层小 b，最小 0
        ri := Max(0, r * 2 - b * 2)
        inner := DllCall("CreateRoundRectRgn", "int", b, "int", b
                       , "int", w - b + 1, "int", h - b + 1, "int", ri, "int", ri, "ptr")
        if (!inner) {
            DllCall("DeleteObject", "ptr", outer)
            return 0
        }
        ring := DllCall("CreateRectRgn", "int", 0, "int", 0, "int", 0, "int", 0, "ptr")
        if (!ring) {
            DllCall("DeleteObject", "ptr", outer)
            DllCall("DeleteObject", "ptr", inner)
            return 0
        }
        ; RGN_DIFF = 4
        DllCall("CombineRgn", "ptr", ring, "ptr", outer, "ptr", inner, "int", 4)
        DllCall("DeleteObject", "ptr", outer)
        DllCall("DeleteObject", "ptr", inner)
        CaretMarker.Hollow := true
        if (!DllCall("SetWindowRgn", "ptr", CaretMarker.Hwnd, "ptr", ring, "int", 1)) {
            DllCall("DeleteObject", "ptr", ring)
            return 0
        }
        return 1
    }

    ; 藏窗口但**保留 State/定时器**（降级路径：下一帧可能又有位置了）
    static Blank() {
        if (CaretMarker.Hwnd && CaretMarker.Shown) {
            DllCall("ShowWindow", "ptr", CaretMarker.Hwnd, "int", 0)   ; SW_HIDE
            CaretMarker.Shown := false
            CaretMarker.Blanked += 1
        }
        CaretMarker.LastPaint := {x: -99999, y: -99999, w: 0, h: 0, color: "", shape: ""}
        return 1
    }

    ; ============================================================
    ; 小工具 / 自检用
    ; ============================================================
    static WinPid(hwnd) {
        pid := 0
        if (!hwnd)
            return 0
        DllCall("GetWindowThreadProcessId", "ptr", hwnd, "uint*", &pid)
        return pid
    }

    static AffKey(hwnd) {
        try
            return WinGetProcessName("ahk_id " hwnd) . "|" . WinGetClass("ahk_id " hwnd)
        return "?"
    }

    ; 窗口几何（测试断言用）：{x,y,w,h,visible}
    static Rect() {
        if (!CaretMarker.Hwnd)
            return {x: 0, y: 0, w: 0, h: 0, visible: false}
        r := Buffer(16, 0)
        if (!DllCall("GetWindowRect", "ptr", CaretMarker.Hwnd, "ptr", r, "int"))
            return {x: 0, y: 0, w: 0, h: 0, visible: false}
        return {x: NumGet(r, 0, "int"), y: NumGet(r, 4, "int")
              , w: NumGet(r, 8, "int") - NumGet(r, 0, "int")
              , h: NumGet(r, 12, "int") - NumGet(r, 4, "int")
              , visible: CaretMarker.IsShown()}
    }

    static IsShown() {
        if (!CaretMarker.Hwnd)
            return false
        return DllCall("IsWindowVisible", "ptr", CaretMarker.Hwnd, "int") ? true : false
    }

    static Stats() {
        return "ticks=" CaretMarker.Ticks " hit=" CaretMarker.Hit
             . " blank=" CaretMarker.Blanked " moves=" CaretMarker.Moves
             . " paints=" CaretMarker.Paints " timer=" (CaretMarker.TimerOn ? 1 : 0)
    }
}
