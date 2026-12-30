; ============================================================
; lib/SwallowLog.ahk —— 吞键总开关 + 吞键记录（v1.7.0，T3）
;
; 以前"吞键"是散在模块里的：Mouse.Swallowed 只是个数、KeyGuard.Blocked 也只是个数，
; 用户看到"某个键没反应"时，既不知道是不是被吞了，也没有任何地方能关掉/看记录。
;
; 这里提供两件事：
;   1) 总开关 Master（config.ini [Keyboard] Swallow=0）：
;      关掉以后**纯吞键**的绑定（fn 缺省的那些）全部不生效，键原样漏给前台程序。
;      注意：它不等于退出鼠标模式 —— 移动/点击这些"有动作"的键仍然照常工作。
;   2) 记录 Record（[Keyboard] SwallowLog=1）：
;      按「模式 + 键」累计次数 + 最近时间，落盘 swallow.ini。
;      看点：KeyGuard.Proc（钩子层吞掉的）和 KB.Fire（热键层吞掉的）都记到同一张表。
;
; 记账必须在钩子线程里做，所以 Hit() 只做 Map 自增 + 一个时间串，不碰文件；
; 落盘在退出、设置台点"保存"、或每 5 分钟一次的定时器里（有 Dirty 才写）。
; ============================================================

#Include IniText.ahk

class SwallowLog {
    static File := Paths.Ini("swallow")
    static Master := true            ; 是否真的吞键（纯吞键行是否生效）
    static Record := true            ; 是否记账
    static Data := Map()             ; "模式|键" → {n, last}
    static Loaded := false
    static Dirty := false
    static TimerOn := false
    static LastError := ""
    static FlushFn := (*) => SwallowLog.FlushSafe()

    static Init() {
        if (SwallowLog.Loaded)
            return
        SwallowLog.Loaded := true
        SwallowLog.Master := Config.Bool("Keyboard", "Swallow", 1)
        SwallowLog.Record := Config.Bool("Keyboard", "SwallowLog", 1)
        txt := IniText.ReadFile(SwallowLog.File)
        for line in StrSplit(txt, "`n") {
            line := Trim(RTrim(line, "`r"))
            if (line = "" || SubStr(line, 1, 1) = ";")
                continue
            p := InStr(line, "=")
            if (!p)
                continue
            k := SubStr(line, 1, p - 1)
            v := SubStr(line, p + 1)
            q := InStr(v, "|")
            n := q ? SubStr(v, 1, q - 1) : v
            last := q ? SubStr(v, q + 1) : ""
            SwallowLog.Data[k] := {n: n + 0, last: last}
        }
    }

    ; 钩子线程里调用：只做内存自增（别在这里 Save）
    static Hit(mode, key) {
        if (!SwallowLog.Record || key = "")
            return
        if (!SwallowLog.Loaded)
            SwallowLog.Init()
        k := (mode = "" ? "*" : mode) "|" key
        if (SwallowLog.Data.Has(k)) {
            e := SwallowLog.Data[k]
            e.n += 1
            e.last := FormatTime(, "MM-dd HH:mm")
        } else
            SwallowLog.Data[k] := {n: 1, last: FormatTime(, "MM-dd HH:mm")}
        SwallowLog.Dirty := true
        SwallowLog.EnsureTimer()
    }

    static EnsureTimer() {
        if (SwallowLog.TimerOn)
            return
        SwallowLog.TimerOn := true
        SetTimer(SwallowLog.FlushFn, 300000)
    }

    static Total(mode, key) {
        SwallowLog.Init()
        k := mode "|" key
        return SwallowLog.Data.Has(k) ? SwallowLog.Data[k].n : 0
    }

    static Save(*) {
        if (!SwallowLog.Dirty)
            return true
        txt := "; 吞键记录（模式|键=次数|最近），由 SwallowLog 自动生成`n[Swallow]`n"
        for k, e in SwallowLog.Data
            txt .= k "=" e.n "|" e.last "`n"
        try {
            SettingsStore.WriteTextAtomic(SwallowLog.File, txt, "UTF-8")
        } catch as e {
            SwallowLog.Dirty := true
            SwallowLog.LastError := e.Message
            throw Error("吞键记录写入失败：" e.Message)
        }
        SwallowLog.Dirty := false
        SwallowLog.LastError := ""
        return true
    }

    ; 定时器/退出路径不能让写盘异常变成模态错误或阻止退出；保留 Dirty 等待下次重试。
    static FlushSafe(*) {
        try {
            SwallowLog.Save()
            return true
        } catch as e {
            SwallowLog.Dirty := true
            SwallowLog.LastError := e.Message
            try Util.LogWarn("吞键记录落盘失败，将保留 Dirty 待下次重试：" e.Message)
            return false
        }
    }

    static Clear() {
        oldData := SwallowLog.Data
        SwallowLog.Data := Map()
        SwallowLog.Dirty := true
        try {
            SwallowLog.Save()
        } catch as e {
            ; 写盘失败时保留内存列表，避免设置台显示已清空但磁盘旧记录仍在。
            SwallowLog.Data := oldData
            SwallowLog.Dirty := true
            throw e
        }
        return 1
    }

    ; 设置台列表用：按次数倒序
    static List() {
        SwallowLog.Init()
        out := []
        for k, e in SwallowLog.Data {
            p := InStr(k, "|")
            out.Push({Mode: p ? SubStr(k, 1, p - 1) : "*"
                    , Key: p ? SubStr(k, p + 1) : k
                    , N: e.n, Last: e.last})
        }
        ; 简单插入排序（条目很少，Array 没有 Sort）
        i := 0
        while (++i <= out.Length) {
            j := i
            while (j > 1 && out[j - 1].N < out[j].N) {
                tmp := out[j - 1]
                out[j - 1] := out[j]
                out[j] := tmp
                j -= 1
            }
        }
        return out
    }
}
