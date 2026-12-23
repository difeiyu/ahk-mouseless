; ============================================================
; lib/Accel.ahk —— acc_model.dll（Rust 版速度模型）的绑定
;
; 模型本身是 rs\acc_model.rs，由 rs\src\lib.rs 包成 C ABI。
; 它内部按**真实经过的时间**积分，所以和 TickMs 无关：
;   起步从 0 速度开始 → 慢慢加速 → 封顶 MaxSpeed
; 这就是用户说的"像 Windows 增强指针精度"的手感（neo 那套是一上来就 400px/s）。
;
; 和 AHK 模型的三处差异，都在这里吸收掉：
;   1) 它没有"初始速度"：松手就是 0，下次按从头加速（StopOnRelease=1 时）
;   2) 它按方向"按下/抬起"驱动，不是每轮给 dirX/dirY → Apply() 负责把
;      "求和后的方向"翻成按下/抬起边沿
;   3) 慢速档（Shift）不是乘位移，而是把加速度基准与上限一起乘 factor 再
;      喂回模型 —— 这样加速曲线在慢速档里还是同一条，只是更缓
;
; 失败就抛给 Model.Init 处理：DLL 不在、位数不对、导出找不到，一律
; Ready=false，Model 自动退回 Motion（旧模型），不会让鼠标模式整体失效。
;
; v1.4.6 实测坑（务必保留 LoadLibrary 那行）：
;   AHK 的 DllCall("x.dll\func") **路径形式**会在调用返回后把 DLL 卸掉，
;   函数返回的指针（比如 acc_version 的字符串常量）立刻悬空 ——
;   接着 StrGet/NumGet 就是 "Critical Error: Invalid memory read/write"，
;   而且这个错 try 抓不住（进程直接判不稳定）。所以 Init 里先自己
;   LoadLibrary 把模块钉住，之后才允许用路径形式调用。
; ============================================================

class Accel {
    static File := "acc_model.dll"
    static Path := ""
    static Lib := 0               ; LoadLibrary 的句柄（钉住模块，别 Free）
    static Ready := false
    static Err := ""
    static Version := ""
    static H := 0                 ; acc_model 的模型句柄

    ; 参数（Init 时定）
    static Ratio := 2000.0        ; 加速度基准：按住 1 秒的位移 ≈ Ratio 像素
    static MaxSpeed := 2000.0     ; px/s 上限
    static StopOnRelease := true  ; 松手立刻停（1 = 和旧模型一致，没惯性）
    static CurFactor := -1.0      ; 上一次喂给模型的 factor，避免每轮都 acc_set

    ; 当前按下状态："L"/"R" 与 "U"/"D" 的组合，如 "RD"；空 = 没按
    static Want := ""

    ; 四个方向编号（和 lib.rs 里的 dir 对齐）
    static DirLeft := 0
    static DirRight := 1
    static DirUp := 2
    static DirDown := 3

    ; ---------- 载入 ----------
    ; ratio/maxSpeed 来自 [Mouse] SpeedRatio / SpeedMax；maxActiveMs 是
    ; 模型自带的"多久没有按键证据就自动停"保护（我们每轮都喂证据，
    ; 所以正常按住不会触发；它挡的是"键抬起事件丢了"那种跑飞）。
    static Init(file, ratio, maxSpeed, stopOnRelease, maxActiveMs := 20000) {
        Accel.Ready := false
        Accel.Err := ""
        Accel.Version := ""

        if (Accel.H) {
            try DllCall(Accel.Path "\acc_free", "Ptr", Accel.H, "Cdecl")
            Accel.H := 0
        }

        ; 找 DLL：先找脚本目录，再找上一级（test\ 里的脚本用得到）
        p := A_ScriptDir "\" file
        if (!FileExist(p) && FileExist(A_ScriptDir "\..\" file))
            p := A_ScriptDir "\..\" file
        Accel.Path := p
        Accel.Ratio := (ratio > 0) ? ratio : 2000.0
        Accel.MaxSpeed := (maxSpeed > 0) ? maxSpeed : Accel.Ratio
        Accel.StopOnRelease := stopOnRelease
        Accel.CurFactor := -1.0
        Accel.Want := ""

        if (!FileExist(p)) {
            Accel.Err := "找不到 " p
            return false
        }
        try {
            ; 先钉住模块（理由见文件头那段"实测坑"）
            Accel.Lib := DllCall("LoadLibrary", "Str", p, "Ptr")
            if (!Accel.Lib)
                throw Error("LoadLibrary 失败（可能是位数不对：需要 64 位 DLL）")

            Accel.Version := StrGet(DllCall(p "\acc_version", "Cdecl Ptr"), "UTF-8")
            Accel.H := DllCall(p "\acc_new"
                             , "Double", Accel.Ratio, "Double", Accel.Ratio
                             , "Double", Accel.MaxSpeed, "Cdecl Ptr")
            if (!Accel.H) {
                Accel.Err := "acc_new 返回空指针"
                return false
            }
            try DllCall(p "\acc_set_max_active_ms", "Ptr", Accel.H, "UInt", maxActiveMs, "Cdecl")
            Accel.Ready := true
            return true
        } catch as e {
            Accel.Err := e.Message
            Accel.H := 0
            Accel.Ready := false
            return false
        }
    }

    static Free() {
        if (Accel.H) {
            try DllCall(Accel.Path "\acc_free", "Ptr", Accel.H, "Cdecl")
            Accel.H := 0
        }
        if (Accel.Lib) {
            try DllCall("FreeLibrary", "Ptr", Accel.Lib)
            Accel.Lib := 0
        }
        Accel.Ready := false
        Accel.Want := ""
    }

    ; ---------- 参数 ----------
    ; 慢速档：加速度基准和上限一起缩，曲线形状不变
    static SetFactor(f) {
        if (!Accel.Ready)
            return
        if (f <= 0)
            f := 1.0
        if (Abs(f - Accel.CurFactor) < 1e-6)
            return
        Accel.CurFactor := f
        try DllCall(Accel.Path "\acc_set", "Ptr", Accel.H
                  , "Double", Accel.Ratio * f
                  , "Double", Accel.Ratio * f
                  , "Double", Accel.MaxSpeed * f, "Cdecl")
    }

    ; ---------- 方向 → 按下/抬起 ----------
    static Press(dir) {
        try DllCall(Accel.Path "\acc_press", "Ptr", Accel.H, "Int", dir, "Cdecl")
    }
    static Release(dir) {
        try DllCall(Accel.Path "\acc_release", "Ptr", Accel.H, "Int", dir, "Cdecl")
    }
    static ReleaseAll() {
        for d in [0, 1, 2, 3]
            Accel.Release(d)
    }
    static Refresh(dir) {
        try DllCall(Accel.Path "\acc_refresh", "Ptr", Accel.H, "Int", dir, "Cdecl")
    }

    ; 把"求和后的方向"翻成按下/抬起。只在组合变化时动，
    ; 同一组合每轮喂一次 refresh（模型靠它判断"键真的还按着"）。
    static Apply(dx, dy) {
        want := (dx > 0 ? "R" : (dx < 0 ? "L" : "")) . (dy > 0 ? "D" : (dy < 0 ? "U" : ""))
        if (want = Accel.Want) {
            if (want != "")
                Accel.RefreshHeld(want)
            return
        }
        Accel.ReleaseAll()
        Accel.Want := want
        if (want = "") {
            if (Accel.StopOnRelease)
                try DllCall(Accel.Path "\acc_stop", "Ptr", Accel.H, "Cdecl")
            return
        }
        if (InStr(want, "L"))
            Accel.Press(Accel.DirLeft)
        if (InStr(want, "R"))
            Accel.Press(Accel.DirRight)
        if (InStr(want, "U"))
            Accel.Press(Accel.DirUp)
        if (InStr(want, "D"))
            Accel.Press(Accel.DirDown)
    }

    static RefreshHeld(want) {
        if (InStr(want, "L"))
            Accel.Refresh(Accel.DirLeft)
        if (InStr(want, "R"))
            Accel.Refresh(Accel.DirRight)
        if (InStr(want, "U"))
            Accel.Refresh(Accel.DirUp)
        if (InStr(want, "D"))
            Accel.Refresh(Accel.DirDown)
    }

    ; ---------- 每轮推进一步 ----------
    ; dt/参数顺序和 Motion.Step 完全一致，调用方可以无脑换。
    ; dt 只用来判断"这轮该不该问"，模型自己按真实时间积分。
    static Step(dt, dirX, dirY, factor, gated) {
        if (!Accel.Ready)
            return {X: 0, Y: 0}
        if (gated)
            dirX := 0, dirY := 0

        Accel.SetFactor(factor)
        Accel.Apply(dirX, dirY)
        if (Accel.Want = "")
            return {X: 0, Y: 0}

        x := 0, y := 0
        try ph := DllCall(Accel.Path "\acc_tick", "Ptr", Accel.H, "Int*", &x, "Int*", &y, "Cdecl Int")
        catch
            return {X: 0, Y: 0}

        ; 3 = 模型自己停了（超时/上限），4/5 = 正反同按的中间态
        ; 停了一定要清 Want，否则下一轮不会重新按下
        if (ph = 3) {
            Accel.Want := ""
            x := 0, y := 0
        }
        return {X: x, Y: y}
    }

    static Stop() {
        if (!Accel.Ready)
            return
        try DllCall(Accel.Path "\acc_stop", "Ptr", Accel.H, "Cdecl")
        Accel.Want := ""
    }

    static Alive() {
        if (!Accel.Ready)
            return 0
        try return DllCall(Accel.Path "\acc_alive", "Ptr", Accel.H, "Cdecl Int")
        catch
            return 0
    }
}
