; ============================================================
; lib/Perf.ahk —— 热键 / 模式切换同步段耗时度量（A1，可选开关）
;
; 指标（目标值，不是未经测量的现有结论）：
;   热键同步执行        < 1ms
;   模式切换同步段      < 5ms
;   GUI / 日志          不阻塞输入
;   长按连续操作        不排队
;   快速切窗            不出现模式错乱
;
; 开关：config.ini [General] PerfTrace=1，默认 0（关着时只有一次静态布尔判断，
; 热路径零额外开销）。采集结果留在内存环形表（每标记名最多 Cap 条），
; Perf.Summary() 读取；不写盘、不阻塞输入线程。
; ============================================================

class Perf {
    static Enabled := false
    static QpcFreq := 0
    static Marks := Map()           ; name → [us, ...]
    static Cap := 256

    static Init() {
        Perf.Enabled := Config.Bool("General", "PerfTrace", 0)
        f := 0
        DllCall("QueryPerformanceFrequency", "Int64*", &f)
        Perf.QpcFreq := f
    }

    ; 取一个计时起点；关闭时返回 0，Mark 见到 0 直接跳过。
    static Now() {
        if (!Perf.Enabled)
            return 0
        q := 0
        DllCall("QueryPerformanceCounter", "Int64*", &q)
        return q
    }

    static Mark(name, t0) {
        if (!Perf.Enabled || !t0)
            return
        q := 0
        DllCall("QueryPerformanceCounter", "Int64*", &q)
        us := Round((q - t0) * 1000000 / Perf.QpcFreq)
        if (!Perf.Marks.Has(name))
            Perf.Marks[name] := []
        list := Perf.Marks[name]
        list.Push(us)
        if (list.Length > Perf.Cap)
            list.RemoveAt(1)
    }

    ; 汇总：name → {n, avg, max}（微秒）
    static Summary() {
        out := Map()
        for name, list in Perf.Marks {
            sum := 0, mx := 0
            for v in list {
                sum += v
                if (v > mx)
                    mx := v
            }
            out[name] := {n: list.Length, avg: Round(sum / list.Length), max: mx}
        }
        return out
    }

    static Reset() => Perf.Marks.Clear()
}
