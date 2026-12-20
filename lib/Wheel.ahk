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

    static Configure(normal, slow, inertia, decay) {
        if (normal > 0)
            Wheel.Normal := normal
        if (slow > 0)
            Wheel.Slow := slow
        Wheel.Inertia := inertia ? 1 : 0
        if (decay > 0 && decay < 1)
            Wheel.Decay := decay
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

        op := (Wheel.Axis = "h") ? Wheel.MOUSEEVENTF_HWHEEL : Wheel.MOUSEEVENTF_WHEEL
        if (!Wheel.DryRun)
            DllCall("mouse_event", "UInt", op, "UInt", 0, "UInt", 0, "Int", n, "UPtr", 0)
        return n
    }

    static Busy() => (Wheel.Vel != 0)
}
