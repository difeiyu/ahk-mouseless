; ============================================================
; lib/Motion.ahk —— 光标位移核心
;
; 逐行对照 neo-mousekeys 的 src/main.ahk 重写为 v2。对应关系：
;
;   neo 第 16-18 行  moveDisabled := LCtrl or LWin or EdgeModifier
;       → 这里由调用方算好 gated 传进来（我们只管"被门控就当没方向"）
;   neo 第 21-27 行  dx/dy 由 axisMap 求和（Left -1、Right +1、Down +1、Up -1）
;       → 调用方传 dirX/dirY（同样已求和），本类不再重复读键
;   neo 第 29-31 行  dx=0 且 dy=0 → v := Initial
;       → Step 里第一个分支，原样保留（含"被门控也算没方向"）
;   neo 第 32-48 行  选 factor（Jump > Fast > Slow，再叠 toggle）
;       → 我们只有慢速档，factor 由调用方算好传进来
;   neo 第 50-60 行  Legacy 用 MouseMove R，否则 GetCursorPos + SetCursorPos
;       → 这是"怎么移动"，交给 Mouse.MoveBy；本类只产出整数像素
;   neo 第 62-65 行  v := Min(Max, v * Accel)，在移动之后
;       → Step 末尾，原样保留（加速只在按住时发生）
;
; 与 neo 的两处必要偏离（都是"必须做，否则有 bug"）：
;   1) 速度单位换成 px/s。neo 的 v 是"每轮像素"，循环固定 Sleep 10，
;      于是改循环周期手感就变；我们要支持 TickMs 8~33，必须按 dt 归一化。
;      换算：neo 4 px/10ms = 400 px/s，20 px/10ms = 2000 px/s。
;   2) 加速度按 dt 归一化：neo 每 10ms 乘一次 Accel，
;      这里把一轮 dt 切成若干个 ≤10ms 的子步，每个子步乘 Accel ** (sub/10)，
;      所以 30ms 一轮 ≈ 乘 3 次，斜坡时间和位移都不随 TickMs 变。
;   3) 亚像素累加。慢速档 400*0.2 = 80 px/s，10ms 一轮只有 0.8px，
;      neo 用整数 SetCursorPos 会把 0.8 截成 0 → 慢速档完全不动。
;      这里把小数留在 AccX/AccY 里滚到下一次。
;
; v1.4.6：本类现在是**可选的旧模型**。默认走 acc_model.dll（Rust，时间积分），
; 由 lib\Model.ahk 分发；[Mouse] Model=ahk 或 DLL 载入失败时才走这里。
; 这里 #Include Model.ahk，是为了让"凡是 include Motion 的地方"都自动拿到
; Model / Accel —— 不用改十几个测试脚本的 include 列表。
; ============================================================

#Include Model.ahk

class Motion {
    static Initial := 400.0      ; px/s
    static Max     := 2000.0     ; px/s
    static Accel   := 1.175      ; neo 原值：每 10ms 的倍率

    static V    := 400.0         ; 当前速度 px/s
    static AccX := 0.0           ; 亚像素余量
    static AccY := 0.0

    static Configure(initial, maxSpeed, accel) {
        if (initial > 0)
            Motion.Initial := initial
        if (maxSpeed >= Motion.Initial)
            Motion.Max := maxSpeed
        else
            Motion.Max := Motion.Initial
        if (accel >= 1.0)
            Motion.Accel := accel
        Motion.Reset()
    }

    static Reset() {
        Motion.V := Motion.Initial
        Motion.AccX := 0.0
        Motion.AccY := 0.0
    }

    ; 返回 {X, Y}：本轮该移动的整数像素（已扣掉亚像素余量）
    ; dtMs  本轮真实经过的毫秒（调用方算，A_TickCount 差值）
    ; dirX  左右：-1 左 / +1 右 / 0；dirY 上下：-1 上 / +1 下 / 0
    ; factor 慢速倍率（1.0 或 SlowFactor）
    ; gated  修饰键按住：等价于"没有方向"（neo 的 moveDisabled）
    static Step(dtMs, dirX, dirY, factor, gated) {
        if (gated) {
            dirX := 0
            dirY := 0
        }

        ; ---- neo 29-31：没方向就把速度打回初始值 ----
        if (dirX = 0 && dirY = 0) {
            Motion.V := Motion.Initial
            Motion.AccX := 0.0
            Motion.AccY := 0.0
            return {X: 0, Y: 0}
        }

        if (dtMs <= 0)
            dtMs := 1
        if (factor <= 0)
            factor := 1.0

        ; ---- 位移 = 方向 × 速度(px/s) × 时间(s) × 档位 ----
        ; dt 超过 10ms 就切成若干个 ≤10ms 的子步再累加。
        ; 原因：neo 的加速是"每轮乘一次 Accel"，一轮跑 33ms 就等于少乘了两次，
        ; 同样是按住 1 秒，TickMs=33 会比 TickMs=10 慢一截。
        ; 切子步后两种循环周期的位移一致，改 TickMs 只影响顺滑度。
        k := Ceil(dtMs / 10)
        if (k < 1)
            k := 1
        sub := dtMs / k
        outX := 0
        outY := 0
        loop k {
            Motion.AccX += dirX * Motion.V * (sub / 1000.0) * factor
            Motion.AccY += dirY * Motion.V * (sub / 1000.0) * factor
            ax := Motion.AccX, ay := Motion.AccY
            outX += Motion.TakeInt(&ax)
            outY += Motion.TakeInt(&ay)
            Motion.AccX := ax
            Motion.AccY := ay

            ; ---- neo 62-65：移动之后才加速（按子步走，和 10ms 一轮等价）----
            Motion.V := Min(Motion.Max, Motion.V * Motion.Accel ** (sub / 10.0))
        }

        return {X: outX, Y: outY}
    }

    ; 向零取整，并把小数留在 v 里（不做四舍五入，避免慢速档来回抖）
    ; 1e-9 的余量：0.6+2.4 在浮点里是 2.9999999999999996，
    ; 直接 Floor 会少走 1px（真机表现就是慢速档偶尔"漏一步"）
    static TakeInt(&v) {
        n := (v < 0) ? Ceil(v - 1e-9) : Floor(v + 1e-9)
        v -= n
        return n
    }

    ; 仅供测试观察
    static State() => {V: Motion.V, AX: Motion.AccX, AY: Motion.AccY}
}
