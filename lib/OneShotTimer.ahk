; ============================================================
; lib/OneShotTimer.ahk —— 可精确取消的一次性定时器
;
; AHK v2 的 SetTimer 按函数对象身份匹配；SetTimer(fn, -ms) 的返回值不是
; 定时器句柄（v2.0.26 实测返回空字符串）。因此不能保存 SetTimer 返回值后
; 把它当 id 取消，必须始终复用同一个 TimerFn。
; ============================================================

class OneShotTimer {
    static DefaultInterval := {Count: 0, Message: "", LoggedAt: 0, Interval: 5000}

    Fn := 0
    Label := "one-shot timer"
    TimerFn := 0
    Active := false
    Error := 0

    __New(fn, label := "") {
        this.Fn := fn
        if (label != "")
            this.Label := label
        this.Error := {Count: 0, Message: "", LoggedAt: 0, Interval: 5000}
        this.TimerFn := ObjBindMethod(this, "Fire")
    }

    ; 重新 arm 会先取消旧回调，保证连续输入只保留最后一个截止时间。
    Arm(periodMs) {
        this.Cancel()
        this.Active := true
        SetTimer(this.TimerFn, -Integer(periodMs))
        return this
    }

    ; 对从未 arm 或已经触发的同一个 TimerFn 传 0 也是安全的。
    Cancel() {
        try SetTimer(this.TimerFn, 0)
        this.Active := false
        return this
    }

    Fire(*) {
        this.Active := false
        if (IsObject(this.Fn))
            Util.GuardCall(this.Error, this.Label, this.Fn)
    }
}
