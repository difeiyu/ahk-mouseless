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
; 高频定时器可记录成对标记，例如 mouse.tick.interval（入口间隔）与
; mouse.tick.work（单帧同步耗时）；数值单位均为微秒，只保存在内存环形表。
;
; 开关：config.ini [General] PerfTrace=1，默认 0（关着时只有一次静态布尔判断，
; 热路径零额外开销）。采集结果留在内存环形表（每标记名最多 Cap 条），
; Perf.Summary() 读取；正常退出时导出到 logs/perf-时间.txt，不阻塞输入线程。
; ============================================================

class Perf {
    static Enabled := false
    static QpcFreq := 0
    static Marks := Map()           ; name → [us, ...]
    static Cap := 256

    static Init() {
        Perf.Enabled := Config.Bool("General", "PerfTrace", 0)
        Perf.SetCap(Config.Num("General", "PerfRingCap", Perf.Cap))
        f := 0
        DllCall("QueryPerformanceFrequency", "Int64*", &f)
        Perf.QpcFreq := f
    }

    static SetCap(value) {
        cap := Integer(value)
        if (cap < 64)
            cap := 64
        if (cap > 20000)
            cap := 20000
        Perf.Cap := cap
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
        if (!Perf.Enabled || !t0 || Perf.QpcFreq <= 0)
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

    ; 汇总：name → {n, avg, min, max, p95}（微秒）
    static Summary() {
        out := Map()
        for name, list in Perf.Marks {
            if (list.Length)
                out[name] := Perf.StatsFromList(list)
        }
        return out
    }

    static StatsFromList(list) {
        sum := 0
        mn := list[1]
        mx := list[1]
        sorted := []
        for v in list {
            sum += v
            if (v < mn)
                mn := v
            if (v > mx)
                mx := v
            pos := 1
            while (pos <= sorted.Length && sorted[pos] < v)
                pos += 1
            sorted.InsertAt(pos, v)
        }
        p95Idx := Max(1, Ceil(95 * list.Length / 100))
        return {
            n: list.Length
            , avg: Round(sum / list.Length)
            , min: mn
            , max: mx
            , p95: sorted[p95Idx]
        }
    }

    ; 纯文本报告；只在用户显式导出/退出落盘时调用，不在热路径做字符串拼接。
    static ReportText() {
        names := []
        for name, list in Perf.Marks {
            if (list.Length)
                names.Push(name)
        }
        pos := 1
        while (pos <= names.Length) {
            insertAt := pos
            while (insertAt > 1 && StrCompare(names[insertAt - 1], names[pos]) > 0)
                insertAt -= 1
            if (insertAt != pos) {
                current := names.RemoveAt(pos)
                names.InsertAt(insertAt, current)
            }
            pos += 1
        }

        lines := ["# Perf report " FormatTime(A_Now, "yyyy-MM-dd HH:mm:ss")]
        for name in names {
            s := Perf.StatsFromList(Perf.Marks[name])
            lines.Push(Format("{1}: n={2} avg={3}us p95={4}us min={5}us max={6}us"
                , name, s.n, s.avg, s.p95, s.min, s.max))
        }
        text := ""
        for i, line in lines
            text .= (i = 1 ? "" : "`n") . line
        return text
    }

    ; 显式退出导出：仅 PerfTrace=1 且确有样本时写文件；热路径不调用。
    static FlushToFile(path) {
        if (!Perf.Enabled || Perf.Marks.Count = 0 || path = "")
            return ""
        FileAppend(Perf.ReportText(), path, "UTF-8")
        return path
    }

    static Reset() => Perf.Marks.Clear()
}
