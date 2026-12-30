; ============================================================
; lib/Stats.ahk —— 使用统计（动作 ID → 累计次数）
;
; 文件：stats.ini，随脚本同目录。
;     [Stats]
;     explorer_next_total=137
;     explorer_next_first=2026-12-19 21:04
;     explorer_next_last=2026-12-19 23:41
;
; 口径（用户选定）：只存累计次数 + 首次/最近时间，不记每次按下的流水。
; 计数点：守卫通过之后、动作执行之前（KB.Fire），热字串在 Text.Fire。
; 落盘：内存累加，每 60 秒写一次；退出/重载前再写一次。
;
; 关键点：启动时把整份 stats.ini 读进内存（EnsureLoaded），保存时全量重写，
; 这样"这次没按过的动作"的历史次数不会被覆盖掉。
; ============================================================

class Stats {
    static File := Paths.Ini("stats")
    static Data := Map()        ; id -> {n, first, last}
    static Loaded := false
    static Dirty := false
    static Enabled := true
    static TimerOn := false
    static LastError := ""
    static FlushFn := (*) => Stats.FlushSafe()

    static Key(id) => StrReplace(id, ".", "_")
    ; 反向映射：文件里 ime_english_total → 动作 ID ime.english
    ; （动作 ID 约定是小写点分，不含下划线，所以这个替换是安全的）
    static UnKey(k) => StrReplace(k, "_", ".")

    static EnsureLoaded() {
        if (Stats.Loaded)
            return
        Stats.Loaded := true
        if (!Stats.Enabled)
            return
        src := IniMap.Read(Stats.File, "Stats")
        ids := Map()
        for k, v in src {
            if (SubStr(k, -6) = "_total")
                ids[Stats.UnKey(SubStr(k, 1, StrLen(k) - 6))] := 1
        }
        for id in ids {
            Stats.Data[id] := {n: src[Stats.Key(id) "_total"] + 0
                             , first: src.Has(Stats.Key(id) "_first") ? src[Stats.Key(id) "_first"] : ""
                             , last:  src.Has(Stats.Key(id) "_last")  ? src[Stats.Key(id) "_last"]  : ""}
        }
    }

    static Entry(id) {
        if (!Stats.Data.Has(id)) {
            Stats.EnsureLoaded()
            if (!Stats.Data.Has(id))
                Stats.Data[id] := {n: 0, first: "", last: ""}
        }
        return Stats.Data[id]
    }

    static Total(id) => Stats.Entry(id).n
    static First(id) => Stats.Entry(id).first
    static Last(id)  => Stats.Entry(id).last

    static Hit(id) {
        if (!Stats.Enabled || id = "")
            return
        e := Stats.Entry(id)
        e.n += 1
        now := FormatTime(, "yyyy-MM-dd HH:mm")
        if (e.first = "")
            e.first := now
        e.last := now
        Stats.Dirty := true
        Stats.EnsureTimer()
    }

    static EnsureTimer() {
        if (Stats.TimerOn)
            return
        Stats.TimerOn := true
        SetTimer(Stats.FlushFn, 60000)
    }

    ; 全量重写（条目只有几十条，比逐条 IniWrite 更不容易写坏）
    ; 编码用 UTF-8-RAW：带 BOM 的话 IniRead 会读不出段名。
    ; 原子替换失败时保留 Dirty，由调用方决定提示或延迟重试。
    static Save(*) {
        if (!Stats.Enabled || !Stats.Dirty)
            return true
        Stats.EnsureLoaded()
        txt := "; 自动生成，别手改`n[Stats]`n"
        for id, e in Stats.Data {
            k := Stats.Key(id)
            txt .= k "_total=" . e.n . "`n"
            if (e.first != "")
                txt .= k "_first=" . e.first . "`n"
            if (e.last != "")
                txt .= k "_last=" . e.last . "`n"
        }
        SettingsStore.WriteTextAtomic(Stats.File, txt, "UTF-8-RAW")
        Stats.Dirty := false
        Stats.LastError := ""
        return true
    }

    ; 定时器/退出回调不能让写盘异常变成模态错误；保留 Dirty 并记录 WARN。
    static FlushSafe(*) {
        try {
            Stats.Save()
            return true
        } catch as e {
            Stats.Dirty := true
            Stats.LastError := e.Message
            try Util.LogWarn("统计落盘失败，将保留 Dirty 待下次重试：" e.Message)
            return false
        }
    }

    static Reset(id) {
        Stats.Data[id] := {n: 0, first: "", last: ""}
        Stats.Dirty := true
        Stats.Save()
    }

    static ResetAll() {
        Stats.EnsureLoaded()
        for id, e in Stats.Data
            Stats.Data[id] := {n: 0, first: "", last: ""}
        Stats.Dirty := true
        Stats.Save()
    }
}
