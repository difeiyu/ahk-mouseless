; ============================================================
; lib/WinState.ahk —— 窗口状态持久化（v1.7.0，T5）
;
; 需求：窗口关掉以后再打开，位置 / 大小 / 最大化状态 / 上次用的模式 都回来。
;
; 身份分三层：
;   Key   旧版展示/兼容键 = 路径 | 类 | 标题
;   Base  稳定家族键 = 路径 | 类（WindowIdentity.PersistKey，不随标题改变）
;   Section 具体槽位 = Base 的稳定哈希（旧记录沿用旧段名，新记录按 #1/#2 分配）
; 标题和几何只用于把"新出现的 hwnd"关联到既有槽位，不再充当身份本身。
; 同一 hwnd 一旦绑定槽位，之后标题怎么变、焦点怎么来回，都沿用同一槽位。
;
; 记什么（每条）：
;   Key   旧版身份三件套（人看 / 兼容）
;   Base  稳定窗口家族键（槽位归属）
;   Title 关联提示（同 Base 多窗口时优先匹配同名，其次按几何最近）
;   Rect  x,y,w,h
;   Max   0/1（最大化）
;   Mode  上次用的模式（base/normal/mouse…，visual 折回 normal，和 Modes 的记忆同口径）
;   When  最后一次写入时间
;
; 什么时候快照：焦点变化前快照上一个窗口、最小化/还原时、进入/退出模式时、
; 我们自己的搬窗口结束时。什么时候落盘：窗口 destroy / 退出脚本 / 设置台点保存。
; 什么时候恢复：焦点落到一个"有记录、且这次会话还没恢复过"的窗口上时，搬一次位置。
;
; 开关（config.ini）：
;   [WinState] Enabled=1     总开关
;   [WinState] Restore=1     是否自动恢复位置（只记不恢复设 0）
;   [WinState] AnyWindow=0   1 = 连"从没进过模式"的普通窗口也记（默认只记用过的）
; ============================================================

#Include IniText.ahk

class WinState {
    static File := Paths.Ini("winstate")
    static Data := 0                  ; section → {Key,Rect,Max,Mode,When}
    static Bound := 0                 ; 根 hwnd → section（本次运行内绑定，标题变化不换槽）
    static Loaded := false
    static Live := 0                  ; hwnd → 快照（进程内，destroy 时落盘用）
    static Applied := 0               ; 本次会话已恢复过的 hwnd（避免反复搬）
    static Wired := false
    static Enabled := true
    static RestoreOn := true
    static AnyWindow := false
    static Verbose := false          ; [WinState] Verbose=1：把快照/跳过原因写日志（排查"记不住"用）
    static LastError := ""

    static Init() {
        if (WinState.Loaded)
            return
        WinState.Loaded := true
        WinState.Live := Map()
        WinState.Applied := Map()
        WinState.Bound := Map()
        WinState.Enabled := Config.Bool("WinState", "Enabled", 1)
        WinState.RestoreOn := Config.Bool("WinState", "Restore", 1)
        WinState.AnyWindow := Config.Bool("WinState", "AnyWindow", 0)
        WinState.Verbose := Config.Bool("WinState", "Verbose", 0)
        WinState.Data := Map()
        txt := IniText.ReadFile(WinState.File)
        cur := ""
        for line in StrSplit(txt, "`n") {
            line := RTrim(line, "`r")
            if (SubStr(line, 1, 1) = "[" && SubStr(line, -1) = "]") {
                cur := SubStr(line, 2, StrLen(line) - 2)
                WinState.Data[cur] := {Key: "", Fam: "", Title: "", Rect: "", Max: 0, Mode: "", When: ""}
                continue
            }
            if (cur = "")
                continue
            p := InStr(line, "=")
            if (!p)
                continue
            k := SubStr(line, 1, p - 1), v := SubStr(line, p + 1)
            if (k = "Max")
                v := v + 0
            ; 注意：v2 的对象字面量**不支持** obj[expr] 这种下标赋值（只有 Map/Array 支持），
            ; 写 Data[cur][k] := v 会抛 "Object has no property named __Item"（v1.7.0 实测，
            ; 结果就是"窗口状态写得出、读不回"）。所以这里逐字段写。
            d := WinState.Data[cur]
            if (k = "Key")
                d.Key := v
            else if (k = "Base")
                d.Fam := v       ; 内部不能叫 Base：对象都继承 .Base 原型，HasProp 会误真
            else if (k = "Title")
                d.Title := v
            else if (k = "Rect")
                d.Rect := v
            else if (k = "Max")
                d.Max := v
            else if (k = "Mode")
                d.Mode := v
            else if (k = "When")
                d.When := v
        }
        ; 旧版只有 Key=路径|类|标题：补出 Base/Title 供新逻辑关联，段名保持不动。
        for sec, d in WinState.Data {
            if (d.Fam = "" && d.Key != "")
                WinState.SplitLegacyKey(d)
        }
    }

    static SplitLegacyKey(d) {
        p1 := InStr(d.Key, "|")
        if (!p1)
            return
        rest := SubStr(d.Key, p1 + 1)
        p2 := InStr(rest, "|")
        if (!p2)
            return
        d.Fam := SubStr(d.Key, 1, p1 - 1) "|" SubStr(rest, 1, p2 - 1)
        if (d.HasProp("Title") && d.Title = "")
            d.Title := SubStr(rest, p2 + 1)
    }

    static BaseOf(d) {
        if (d.HasProp("Fam") && d.Fam != "")
            return d.Fam
        k := d.HasProp("Key") ? d.Key : ""
        p1 := InStr(k, "|")
        if (!p1)
            return ""
        rest := SubStr(k, p1 + 1)
        p2 := InStr(rest, "|")
        return p2 ? SubStr(k, 1, p1 - 1) "|" SubStr(rest, 1, p2 - 1) : ""
    }

    static TitleOf(d) {
        if (d.HasProp("Title") && d.Title != "")
            return d.Title
        k := d.HasProp("Key") ? d.Key : ""
        p1 := InStr(k, "|")
        if (!p1)
            return ""
        rest := SubStr(k, p1 + 1)
        p2 := InStr(rest, "|")
        return p2 ? SubStr(rest, p2 + 1) : ""
    }

    static EnsureBound() {
        if (!IsObject(WinState.Bound))
            WinState.Bound := Map()
    }

    ; 身份 → INI 段名（段名不能有换行/方括号，用哈希最省事）
    static Section(key) {
        h := 2166136261
        i := 0
        while (++i <= StrLen(key)) {
            h := (h ^ Ord(SubStr(key, i, 1))) & 0xFFFFFFFF
            h := (h * 16777619) & 0xFFFFFFFF
        }
        return Format("{:08x}", h)
    }

    static ClaimedByOther(section, rootHwnd) {
        WinState.EnsureBound()
        for h, sec in WinState.Bound
            if (sec = section && h != rootHwnd)
                return true
        return false
    }

    ; 在有记录的槽位里挑一个：同标题优先；仅 Restore 走几何最近回退。
    ; 已被本次运行另一个 hwnd 占用的槽位不抢，保证"同应用同名窗口"各用各的。
    static FindSection(id, rect := 0, allowGeometry := false) {
        WinState.Init()
        baseKey := WindowIdentity.PersistKey(id)
        rootHwnd := id["root"] ? id["root"] : id["hwnd"]
        best := ""
        bestScore := -1
        bestTie := 0
        for sec, d in WinState.Data {
            if (WinState.BaseOf(d) != baseKey)
                continue
            if (WinState.ClaimedByOther(sec, rootHwnd))
                continue
            score := 0
            if (WinState.TitleOf(d) = id["title"])
                score += 1000000000
            else if (!allowGeometry)
                continue
            if (allowGeometry && IsObject(rect)) {
                parts := StrSplit(d.Rect, ",")
                if (parts.Length = 4) {
                    cx := parts[1] / 1 + parts[3] / 2
                    cy := parts[2] / 1 + parts[4] / 2
                    dist := Abs(cx - (rect.X + rect.W / 2)) + Abs(cy - (rect.Y + rect.H / 2))
                    ; 同标题时距离只作同分排序；不同标题时也允许按位置认领。
                    score += (score > 0 ? 0 : 500000000) + Max(0, 400000000 - dist)
                }
            }
            if (score > bestScore || (score = bestScore && d.When > bestTie)) {
                best := sec
                bestScore := score
                bestTie := d.When
            }
        }
        return best
    }

    static NewSection(baseKey, rootHwnd) {
        WinState.Init()
        n := 1
        loop 10000 {
            sec := WinState.Section(baseKey "#" n)
            if (!WinState.Data.Has(sec) && !WinState.ClaimedByOther(sec, rootHwnd))
                return sec
            n += 1
        }
        throw Error("WinState 槽位已满：" baseKey)
    }

    ; ---------- 快照 ----------
    ; 把 hwnd 当前的位置/最大化/模式记进内存（不落盘）
    static Snapshot(hwnd := 0, mode := "") {
        WinState.Init()
        if (!WinState.Enabled)
            return 0
        h := hwnd ? hwnd : WinExist("A")
        if (!h || !WinExist("ahk_id " h)) {
            if (WinState.Verbose)
                Util.LogDebug("窗口状态：跳过快照（没有前台窗口 " h "）")
            return 0
        }
        id := WindowIdentity.Of(h)
        key := WindowIdentity.Key(id)
        baseKey := WindowIdentity.PersistKey(id)
        if (!WinState.AnyWindow && !WinState.Used(h, baseKey)) {
            if (WinState.Verbose)
                Util.LogDebug("窗口状态：跳过快照（这个窗口还没进过模式，" id["name"] "）")
            return 0
        }
        ; v1.8.7：这里原来是 `try pos := WinGetPos("ahk_id " h)` —— AHK v2 的 WinGetPos
        ; **只接受 VarRef 出参**，那种返回值写法会抛 "Parameter #1 requires a VarRef"，
        ; 被 try 吞掉后 pos 恒为 0 → 快照永远跳过 → winstate.ini 永远是空的，
        ; 整个"窗口记忆"功能实际上一直是死的（这也是"记不住"的真正原因）。
        ; 另一个坑：这个 build 里 WinGetPos **没有返回值为真**（实测 `ok := WinGetPos(...)`
        ; 拿到的是空串，但出参已经填好了），所以只能看出参，不能看返回值。
        px := 0, py := 0, pw := 0, ph := 0
        try WinGetPos(&px, &py, &pw, &ph, "ahk_id " h)
        if (pw <= 0 || ph <= 0) {
            if (WinState.Verbose)
                Util.LogDebug("窗口状态：跳过快照（拿不到位置 " h "）")
            return 0
        }
        pos := {X: px, Y: py, W: pw, H: ph}
        mm := 0
        try mm := WinGetMinMax("ahk_id " h)
        if (mode = "")
            mode := WinState.ModeOf(h)
        rootHwnd := Modes.Root(h)
        WinState.EnsureBound()
        sec := WinState.Bound.Has(rootHwnd) ? WinState.Bound[rootHwnd] : ""
        if (sec = "") {
            ; 焦点进入时通常已经 Restore 并绑定；这里只做"同名精确关联"，
            ; 不做几何猜测，避免新开窗口的快照抢走别的窗口的布局。
            sec := WinState.FindSection(id, 0, false)
            if (sec = "")
                sec := WinState.NewSection(baseKey, rootHwnd)
            WinState.Bound[rootHwnd] := sec
        }
        WinState.Live[rootHwnd] := {Sec: sec, Key: key, Fam: baseKey, Title: id["title"]
                                       , Name: id["name"], Class: id["class"]
                                       , X: pos.X, Y: pos.Y, W: pos.W, H: pos.H
                                       , Max: (mm = 1) ? 1 : 0, Mode: mode
                                       , When: FormatTime(, "yyyy-MM-dd HH:mm")}
        if (WinState.Verbose)
            Util.LogDebug("窗口状态：快照 " h "（mode=" mode " rect=" pos.X "," pos.Y "," pos.W "x" pos.H "）")
        return 1
    }

    ; 这个窗口"值得记"吗：进过模式（Modes.Mem）或本来就是当前模式窗口
    static Used(hwnd, baseKey) {
        WinState.EnsureBound()
        r := Modes.Root(hwnd)
        if (Modes.Mem.Has(r))
            return true
        if (WinState.Bound.Has(r))
            return true
        if (Modes.Current != "base" && Modes.CurHwnd && Modes.Root(Modes.CurHwnd) = r)
            return true
        ; 有历史记录（以前用过）也继续记，否则第二次打开就不更新了
        for sec, d in WinState.Data
            if (WinState.BaseOf(d) = baseKey)
                return true
        return false
    }

    static ModeOf(hwnd) {
        r := Modes.Root(hwnd)
        if (Modes.Current != "base" && Modes.CurHwnd && Modes.Root(Modes.CurHwnd) = r)
            m := Modes.Current
        else if (Modes.Mem.Has(r))
            m := Modes.Mem[r]
        else
            m := "base"
        return (m = "visual") ? "normal" : m
    }

    ; ---------- 落盘 ----------
    static Flush(hwnd) {
        WinState.Init()
        if (!WinState.Enabled)
            return 0
        r := Modes.Root(hwnd)
        if (!WinState.Live.Has(r)) {
            if (WinState.Verbose)
                Util.LogDebug("窗口状态：没有快照可落盘（" hwnd "）")
            return 0
        }
        s := WinState.Live[r]
        WinState.Live.Delete(r)
        WinState.EnsureBound()
        sec := (s.HasProp("Sec") && s.Sec != "") ? s.Sec
             : (WinState.Bound.Has(r) ? WinState.Bound[r] : WinState.Section(s.Key))
        WinState.Bound[r] := sec
        WinState.Data[sec] := {Key: s.Key
                             , Fam: s.HasProp("Fam") ? s.Fam : ""
                             , Title: s.HasProp("Title") ? s.Title : ""
                             , Rect: s.X "," s.Y "," s.W "," s.H
                             , Max: s.Max, Mode: s.Mode, When: s.When}
        Util.LogInfo("窗口状态落盘 " hwnd "（mode=" s.Mode " rect=" s.X "," s.Y "," s.W "," s.H "）")
        WinState.Save()
        return 1
    }

    static Save(*) {
        WinState.Init()
        Util.LogDebug("WinState.Save 开始（" WinState.Data.Count " 条）")
        try {
            WinState.Persist()
        } catch as e {
            WinState.LastError := e.Message
            Util.LogError("WinState.Save 写盘失败：" WinState.File "：" e.Message " @ " e.Stack)
            ; 坑（实测 v2.0.26）：OnExit 回调返回**非 0** 会阻止退出 —— 这里只是"顺手存一下"，
            ; 必须返回 0，否则脚本 ExitApp 后就永远退不掉（表现成"测试跑完不退出"）。
            ; WinState.Data 仍保留在内存中，后续 destroy/退出可再次重试。
            return 0
        }
        WinState.LastError := ""
        Util.LogDebug("WinState.Save 结束")
        return 0
    }

    ; 实际序列化 + 原子替换；需要让 GUI 清空动作感知失败时直接调用本方法并处理异常。
    static Persist() {
        txt := "; 自动生成（窗口状态，稳定槽位格式），别手改；设置台「窗口」页可以清空`n"
        for sec, d in WinState.Data {
            txt .= "[" sec "]`n"
            txt .= "Key=" d.Key "`n"
            baseKey := d.HasProp("Fam") ? d.Fam : ""
            title := d.HasProp("Title") ? d.Title : ""
            if (baseKey != "")
                txt .= "Base=" baseKey "`n"
            if (title != "")
                txt .= "Title=" title "`n"
            txt .= "Rect=" d.Rect "`n"
            txt .= "Max=" d.Max "`n"
            txt .= "Mode=" d.Mode "`n"
            txt .= "When=" d.When "`n`n"
        }
        SettingsStore.WriteTextAtomic(WinState.File, txt, "UTF-8")
        return true
    }

    ; ---------- 恢复 ----------
    ; 焦点落到某窗口：有记录、且这次会话没恢复过 → 搬位置 + 最大化 + 写回模式记忆
    static Restore(hwnd) {
        WinState.Init()
        if (!WinState.Enabled || !WinState.RestoreOn)
            return 0
        h := Modes.Root(hwnd)
        if (!h || WinState.Applied.Has(h))
            return 0
        id := WindowIdentity.Of(h)
        WinState.EnsureBound()
        px := 0, py := 0, pw := 0, ph := 0
        try WinGetPos(&px, &py, &pw, &ph, "ahk_id " h)
        rect := {X: px, Y: py, W: pw, H: ph}
        sec := WinState.Bound.Has(h) ? WinState.Bound[h] : ""
        if (sec = "" || !WinState.Data.Has(sec))
            sec := WinState.FindSection(id, rect, true)
        if (!WinState.Data.Has(sec))
            return 0
        WinState.Bound[h] := sec
        d := WinState.Data[sec]
        WinState.Applied[h] := 1
        ; 只在窗口还没被用户摆过的时候搬（最大化窗口不搬位置，交给 WinMaximize）
        if (d.Rect != "") {
            parts := StrSplit(d.Rect, ",")
            if (parts.Length = 4) {
                try WinMove(parts[1] + 0, parts[2] + 0, parts[3] + 0, parts[4] + 0, "ahk_id " h)
            }
        }
        if (d.Max)
            try WinMaximize("ahk_id " h)
        ; 模式记忆：写进 Modes.Mem，让 Modes.OnFocus 的第 3 步按正常路径恢复
        if (d.Mode != "" && d.Mode != "base" && Modes.Remember && Modes.Remembers(d.Mode))
            Modes.Mem[h] := d.Mode
        Util.LogInfo("恢复窗口 " h " 的位置/大小/模式（" id["name"] " " d.Rect " max=" d.Max " mode=" d.Mode "）")
        return 1
    }

    ; ---------- 事件接线 ----------
    static Wire() {
        WinState.Init()
        if (!WinState.Enabled || WinState.Wired)
            return
        WinState.Wired := true
        Events.Bind("focus", "*", WinStateFocusHook)
        Events.Bind("destroy", "*", WinStateDestroyHook)
        Events.Bind("minimize", "*", WinStateSnapshotHook)
        Events.Bind("restore", "*", WinStateSnapshotHook)
        ; 模式进出时也快照一次：用户往往"进 normal 改完就关"，那时位置才是最终的。
        ; 只在 **Enter** 上挂：Modes.To 是先派发旧模式 leave、再改 Current、最后派发
        ; 新模式 enter。挂在 Leave 上，快照里的 Mode 永远是"刚离开的那个模式"
        ; （在鼠标模式里按 Esc 会记成 mouse），窗口一关一开又被恢复成 mouse —— B1 就长这样。
        ; 挂在 Enter 上，记到的是"切换之后"的真实状态（Esc 之后就是 base）。
        ; A1：快照里有 WinGetPos / WinGetMinMax / 身份查询，不在模式切换同步段里做，
        ; 走异步槽延后执行；同槽只留最新一条，旧代次任务由 Async 丢弃。
        Modes.On("*").Enter((ctx) => Async.Post(() => WinState.Snapshot(0, ""), "winstate.snap"))
        Util.LogInfo("窗口状态：已启用（" WinState.File "）")
    }

    ; 焦点变化：先把"上一个窗口"快照下来，再尝试恢复新窗口
    static OnFocus(c) {
        if (WinState.LastHwnd && WinState.LastHwnd != Modes.Field(c, "hwnd"))
            if (WinExist("ahk_id " WinState.LastHwnd))
                WinState.Snapshot(WinState.LastHwnd)
        WinState.LastHwnd := Modes.Field(c, "hwnd")
        h := Modes.Field(c, "hwnd")
        if (h && (p := Modes.Field(c, "pid")) && p != ProcessExist())
            WinState.Restore(h)
    }

    static OnDestroy(c) {
        h := Modes.Field(c, "hwnd")
        if (!h)
            return
        if (Modes.Root(h) != h)
            return                        ; 弹出层销毁不落盘（它的根是主窗口）
        WinState.Flush(h)
        WinState.EnsureBound()
        if (WinState.Bound.Has(h))
            WinState.Bound.Delete(h)
        if (WinState.Applied.Has(h))
            WinState.Applied.Delete(h)
        if (WinState.LastHwnd = h)
            WinState.LastHwnd := 0
    }

    static LastHwnd := 0

    ; ---------- 设置台用 ----------
    static List() {
        WinState.Init()
        out := []
        for sec, d in WinState.Data
            out.Push({Section: sec, Key: d.Key, Rect: d.Rect, Max: d.Max, Mode: d.Mode, When: d.When})
        return out
    }

    ; 设置台“打开文件”前调用：文件尚不存在时先写说明头，避免记事本提示找不到文件。
    ; 已存在（包括空文件/用户手工文件）时绝不覆盖。
    static EnsureFile() {
        WinState.Init()
        if (FileExist(WinState.File))
            return false
        WinState.Persist()
        return true
    }

    static Clear() {
        WinState.Init()
        oldData := WinState.Data
        oldLive := WinState.Live
        oldBound := WinState.Bound
        WinState.Data := Map()
        WinState.Live := Map()
        WinState.Bound := Map()
        try {
            WinState.Persist()
        } catch as e {
            ; 写空文件失败时恢复内存，避免设置台显示已清空但磁盘旧状态仍在。
            WinState.Data := oldData
            WinState.Live := oldLive
            WinState.Bound := oldBound
            WinState.LastError := e.Message
            throw Error("窗口状态清空写入失败：" e.Message)
        }
        WinState.LastError := ""
        return 1
    }
}

; 顶层具名入口（静态方法对象不能直接当事件回调，见 Modes.Subscribe 的说明）
WinStateFocusHook(e) => WinState.OnFocus(e)
WinStateDestroyHook(e) => WinState.OnDestroy(e)
WinStateSnapshotHook(e) {
    h := Events.Field(e, "hwnd")
    if (h)
        WinState.Snapshot(h)
}
