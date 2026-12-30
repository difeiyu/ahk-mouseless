; ============================================================
; lib/Async.ahk —— 输入热路径的异步收尾调度（A1）
;
; 原则（见 模块开发手册.md 第十一节）：
;   热键 / 模式切换的**同步段**只做必须立即完成的操作：
;     · Modes.Current 状态翻转
;     · 吞键表 / KeyGuard 切换
;     · 必要的按键状态清理
;   允许延后的工作全部走这里：
;     · Indicator / ModeBar GUI 重绘
;     · Stats / SwallowLog / 窗口记忆的落盘（内存记账本来就在热路径）
;     · 非必要的窗口状态刷新（WinState 快照、CaretMarker 首帧、WtMark 补发键）
;
; Generation ID（代次）：
;   每次 Modes.To 自增 Async.Gen。每个异步任务入队时记下自己的代次，
;   执行前比对：旧模式遗留的任务直接丢弃，避免"旧模式的异步清理覆盖
;   新模式状态"（快速切窗 / 连续进出模式时的竞争）。
;
; 槽位（slot）：同名任务同槽只保留最新一条。快速 normal↔visual 来回切、
; 连续进/出鼠标模式这类场景，旧的 GUI 刷新直接作废，不排队攒一堆。
; ============================================================

class Async {
    static Gen := 0                  ; 当前代次（Modes.To 自增）
    static Jobs := []                ; {id, gen, slot, fn}
    static Id := 0
    static TimerOn := false
    static Stats := {posted: 0, coalesced: 0, executed: 0, staleDropped: 0
        , errors: 0, pumps: 0, flushes: 0, peakQueued: 0}

    static NewStats() {
        return {posted: 0, coalesced: 0, executed: 0, staleDropped: 0
            , errors: 0, pumps: 0, flushes: 0, peakQueued: 0}
    }

    ; 测试/诊断用：清零生命周期计数，不改变 Jobs/Gen/TimerOn。
    static ResetStats() {
        Async.Stats := Async.NewStats()
    }

    ; 进入一次新的模式切换，代次 +1。返回新代次。
    static Bump() {
        Async.Gen += 1
        return Async.Gen
    }

    ; Post(fn, slot := ""): 延后到当前热键线程退出后执行。
    ; slot 非空：同槽只保留最新一条（旧的入队任务直接摘掉）。
    static Post(fn, slot := "") {
        ; 自检 / 离线测试：不装定时器，同步跑，便于断言
        if (App.DryRun) {
            try fn.Call()
            return
        }
        Async.Id += 1
        Async.Stats.posted += 1
        if (slot != "") {
            for i, j in Async.Jobs
                if (j.slot = slot) {
                    Async.Jobs.RemoveAt(i)
                    Async.Stats.coalesced += 1
                    break
                }
        }
        Async.Jobs.Push({id: Async.Id, gen: Async.Gen, slot: slot, fn: fn})
        if (Async.Jobs.Length > Async.Stats.peakQueued)
            Async.Stats.peakQueued := Async.Jobs.Length
        Async.Arm()
    }

    static Arm() {
        if (Async.TimerOn)
            return
        Async.TimerOn := true
        ; 注意：一次性定时器周期不能写 -0。v2 里 0 表示"禁用定时器"，-0 数值上等于 0，
        ; Pump 永远不会被调度，入队的收尾任务全部静默积压（T5：模式条 / 光标标记不出现）。
        ; 用 -1（1ms 后跑一次），与项目里其余一次性定时器（Util -120 / UIA -1）一致。
        SetTimer(ObjBindMethod(Async, "Pump"), -1)
    }

    ; 定时器回调：一次性取完队列再逐条跑；执行中新 Post 进来的下一轮再排。
    static Pump(*) {
        Async.TimerOn := false
        Async.Stats.pumps += 1
        if (!Async.Jobs.Length)
            return
        jobs := Async.Jobs
        Async.Jobs := []
        for j in jobs {
            if (j.gen != Async.Gen) {       ; 旧代次：任务已过期，丢弃
                Async.Stats.staleDropped += 1
                continue
            }
            Async.Stats.executed += 1
            try j.fn.Call()
            catch as e {
                Async.Stats.errors += 1
                Util.LogError("异步任务异常（slot=" j.slot "）：" e.Message)
            }
        }
        if (Async.Jobs.Length)
            Async.Arm()
    }

    ; 同步放完队列（测试收尾 / 退出脚本前用）。过期任务同样丢弃。
    static Flush(*) {
        Async.TimerOn := false
        Async.Stats.flushes += 1
        jobs := Async.Jobs
        Async.Jobs := []
        for j in jobs {
            if (j.gen != Async.Gen) {
                Async.Stats.staleDropped += 1
                continue
            }
            Async.Stats.executed += 1
            try j.fn.Call()
            catch as e {
                Async.Stats.errors += 1
                Util.LogError("异步收尾异常（slot=" j.slot "）：" e.Message)
            }
        }
    }
}
