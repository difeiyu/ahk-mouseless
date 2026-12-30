; ============================================================
; lib/Model.ahk —— 位移模型的分发层（dll / ahk 二选一）
;
; 调用方（modules\Mouse.ahk）只认 Model.Step(...)，不关心底下是谁：
;   dll  → lib\Accel.ahk + acc_model.dll（Rust，时间积分，慢起步）
;   ahk  → lib\Motion.ahk（旧模型：起步 SpeedInitial，每 10ms ×SpeedAccel）
;
; 选择在 [Mouse] Model 里：dll（默认）/ ahk。
; DLL 载入失败（没编译、位数不对、被杀软删了）**不报错、不空转**，
; 直接退回 ahk 模型并在日志里留一行 —— 鼠标模式绝不能因为一个可选
; 加速模型整体失效。
;
; 这个文件由 lib\Motion.ahk 顶部 #Include 进来，所以凡是 include 了
; Motion.ahk 的地方（含全部测试）都自动拿到 Model 与 Accel。
; ============================================================

#Include Accel.ahk

class Model {
    static Kind := "ahk"          ; 实际在用的模型
    static Wanted := "ahk"        ; 配置想要的模型
    static Configured := false

    ; 统一初始化：两个模型的参数都在这里落地。
    ;   kind        dll / ahk
    ;   dllFile     DLL 文件名（相对脚本目录）
    ;   ratio       dll 模型的加速度基准（≈按住 1 秒的像素）
    ;   maxSpeed    速度上限 px/s（两个模型共用）
    ;   stopOnRelease  dll 模型松手是否立刻停
    ;   initial/accelRate  ahk 模型的起步速度与每 10ms 倍率
    ;   注意形参不能叫 accel：AHK 标识符不区分大小写，会和类名 Accel 撞，
    ;   一撞就变成"Float 没有 Init 方法"（v1.4.6 实测踩到）。
    static Init(kind, dllFile, ratio, maxSpeed, stopOnRelease, initial, accelRate) {
        Model.Wanted := StrLower(kind = "" ? "ahk" : kind)

        ; 旧模型照常配好：它永远是可用的兜底
        Motion.Configure(initial, maxSpeed, accelRate)

        Model.Kind := "ahk"
        if (Model.Wanted = "dll") {
            if (Accel.Init(dllFile, ratio, maxSpeed, stopOnRelease))
                Model.Kind := "dll"
            else
                try Util.LogWarn("acc_model.dll 载入失败（" Accel.Err "），退回 AHK 模型")
        }
        Model.Configured := true
        return Model.Kind
    }

    ; 运行中切换（测试 / 对照用）
    static Use(kind) {
        k := StrLower(kind)
        if (k = "dll" && !Accel.Ready) {
            try Util.LogWarn("Model.Use: DLL 未就绪（" Accel.Err "），忽略")
            return Model.Kind
        }
        Model.Kind := (k = "dll") ? "dll" : "ahk"
        Model.Reset()
        return Model.Kind
    }

    static Step(dt, dirX, dirY, factor, gated) {
        if (Model.Kind = "dll" && Accel.Ready)
            return Accel.Step(dt, dirX, dirY, factor, gated)
        return Motion.Step(dt, dirX, dirY, factor, gated)
    }

    static Reset() {
        Motion.Reset()
        if (Accel.Ready)
            Accel.Stop()
    }
}
