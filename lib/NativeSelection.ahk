; ============================================================
; Provider-based Visual selection + compatibility probe.
; 本文件只保留稳定门面与纯文本/选区模型；焦点和具体 Provider 在独立文件中：
;   NSFocus.ahk / NSProviderWin32.ahk / NSProviderUIA.ahk / NSProviderStubs.ahk
; Vim.ahk 只依赖 NativeSelection 门面；Provider 负责平台读取与写入。
; ============================================================

#Include NSFocus.ahk
#Include NSProviderWin32.ahk
#Include NSProviderUIA.ahk
#Include NSProviderStubs.ahk

class NativeSelection {
    static Active := false
    static Hwnd := 0
    static Text := ""
    static Length := 0
    static Lines := []
    static Anchor := 0
    static Cursor := 0
    static PreferredColumn := -1
    ; 字符级 Visual（v）中 Cursor/Anchor 是 Vim 光标 gap，选区同时包含两端的字符；
    ; 行级 Visual（V）中 Cursor/Anchor 保留 Vim 光标列，Apply 时扩展为整行范围。
    ; 操作符临时选区保持排他 gap。
    static CharVisual := false
    static LineVisual := false
    static SnapshotLength := 0
    static Error := ""
    static Provider := 0
    static ProviderName := ""
    static LastProbe := []
    ; 阶段2：normal 进入后的空闲预取。AHK 是单线程伪并发，预取只是把建图成本
    ; 移出按键临界路径，不是并行执行；缓存只在同一焦点目标、同一文档快照且 TTL 内复用。
    static ProbeCache := 0
    static CacheTtlMs := 3000
    static PrewarmFn := (*) => NativeSelection.Prewarm()
    static PrewarmScheduled := false
    static CacheStats := {prewarm: 0, hits: 0, misses: 0, invalid: 0}

    static ResetCacheStats() {
        NativeSelection.CacheStats := {prewarm: 0, hits: 0, misses: 0, invalid: 0}
    }

    static ClearProbeCache() {
        NativeSelection.ProbeCache := 0
    }

    static Begin() {
        ; 先捕获并校验预取缓存，再 End()；End 会清空缓存，但局部引用仍可复用。
        target := NSFocus.Capture()
        cachedEntry := NativeSelection.UsableCache(target)
        cachedProvider := IsObject(cachedEntry) ? cachedEntry.provider : 0
        NativeSelection.End()
        NativeSelection.Error := ""
        chosen := 0, state := 0
        if (IsObject(cachedProvider)) {
            try state := cachedProvider.Begin()
            catch as cacheErr {
                state := 0
            }
            if IsObject(state) {
                chosen := cachedProvider
                NativeSelection.LastProbe := cachedEntry.results
                NativeSelection.CacheStats.hits += 1
            } else {
                NativeSelection.CacheStats.invalid += 1
            }
        }
        if (!chosen) {
            NativeSelection.CacheStats.misses += 1
            results := NativeSelection.ProbeAll(false)
            for result in results {
                if result.runtime_ready {
                    chosen := result.provider
                    break
                }
            }
            if (!chosen) {
                NativeSelection.Error := NativeSelection.BestFailure(results)
                return false
            }
            try state := chosen.Begin()
            catch as err {
                NativeSelection.Error := "Provider 初始化失败：" err.Message
                chosen.End()
                return false
            }
        }
        if !IsObject(state) {
            NativeSelection.Error := "Provider 未返回有效文本状态"
            chosen.End()
            return false
        }
        NativeSelection.Provider := chosen
        NativeSelection.ProviderName := chosen.Name
        NativeSelection.Hwnd := state.hwnd
        NativeSelection.Text := state.text
        NativeSelection.Length := state.length
        NativeSelection.SnapshotLength := state.snapshot_length
        NativeSelection.Anchor := state.anchor
        NativeSelection.Cursor := state.cursor
        NativeSelection.PreferredColumn := -1
        NativeSelection.CharVisual := false
        NativeSelection.LineVisual := false
        NativeSelection.BuildLines()
        NativeSelection.Active := true
        NativeSelection.Error := ""
        return true
    }

    ; 命中条件：同一 HWND/PID/类、TTL 内、Provider 仍能确认其焦点元素与全文快照。
    static UsableCache(target) {
        c := NativeSelection.ProbeCache
        if (!IsObject(c) || !IsObject(c.provider) || !IsObject(target) || !target.hwnd)
            return 0
        if (c.hwnd != target.hwnd || c.pid != target.pid || c.cls != target.class_name)
            return 0
        if (A_TickCount - c.at > NativeSelection.CacheTtlMs)
            return 0
        try {
            if (!c.provider.HasMethod("VerifySnapshot") || !c.provider.VerifySnapshot())
                return 0
        } catch {
            return 0
        }
        return c
    }

    ; normal 进入 / 从 visual 退出时调用；真正执行延后到当前热键线程返回之后。
    static SchedulePrewarm() {
        if (NativeSelection.PrewarmScheduled)
            return
        NativeSelection.PrewarmScheduled := true
        SetTimer(NativeSelection.PrewarmFn, -1)
    }

    static Prewarm(*) {
        NativeSelection.PrewarmScheduled := false
        if (NativeSelection.Active)
            return false
        NativeSelection.CacheStats.prewarm += 1
        target := NSFocus.Capture()
        if (!target.hwnd) {
            NativeSelection.ClearProbeCache()
            return false
        }
        if (IsObject(NativeSelection.UsableCache(target)))
            return true
        results := NativeSelection.ProbeAll(false)
        chosen := 0
        for result in results {
            if result.runtime_ready {
                chosen := result.provider
                break
            }
        }
        after := NSFocus.Capture()
        if (!chosen || after.hwnd != target.hwnd || after.pid != target.pid || after.class_name != target.class_name) {
            NativeSelection.ClearProbeCache()
            return false
        }
        NativeSelection.ProbeCache := {hwnd:target.hwnd, pid:target.pid, cls:target.class_name
            , provider:chosen, results:results, at:A_TickCount}
        return true
    }

    ; 进入字符级 Visual：Vim 的 v 会立即选中光标所在字符（行尾为换行符）。
    static BeginCharVisual() {
        if (!NativeSelection.Begin())
            return false
        NativeSelection.CharVisual := true
        NativeSelection.LineVisual := false
        if (!NativeSelection.Apply())
            return false
        return true
    }

    ; 进入行级 Visual：Anchor/Cursor 保留真实光标列，Apply 时扩展为整行。
    static BeginLineVisual() {
        if (!NativeSelection.Begin())
            return false
        NativeSelection.LineVisual := true
        NativeSelection.CharVisual := false
        NativeSelection.PreferredColumn := -1
        if (!NativeSelection.Apply())
            return false
        return true
    }

    static ProbeAll(allowWrite := false) {
        target := NSFocus.Capture()
        providers := [NSProviderWin32(), NSProviderUIA(), NSProviderIA2(), NSProviderBrowser()]
        results := []
        for provider in providers {
            try result := provider.Probe(target, allowWrite)
            catch as err
                result := NativeSelection.EmptyResult(provider.Name, "探测异常：" err.Message)
            result.provider := provider
            results.Push(result)
        }
        NativeSelection.LastProbe := results
        return results
    }

    static EmptyResult(name, detail) {
        return {name:name, detected:false, read_text:false, read_selection:false,
            set_selection:false, verify_selection:false, runtime_ready:false, drive_ready:false, detail:detail}
    }

    static BestFailure(results) {
        for result in results {
            if result.detected && result.read_text && result.read_selection
                return result.name " 已识别并可读取，但设置/验证选区或坐标映射未达到 Visual 驱动要求。"
                    . (result.detail != "" ? " " result.detail : "")
        }
        for result in results {
            if result.detected && result.detail != ""
                return result.name "：" result.detail
        }
        return "没有 Provider 能完整支持 Visual 选区"
    }

    static ProbeReport() {
        results := NativeSelection.ProbeAll(true)
        target := NSFocus.Capture()
        nl := Chr(13) Chr(10)
        report := "NativeSelection Compatibility Probe" nl
        report .= "Time: " FormatTime(, "yyyy-MM-dd HH:mm:ss") nl
        report .= "Foreground HWND: " Format("0x{:X}", target.foreground) nl
        report .= "Focus HWND: " Format("0x{:X}", target.hwnd) nl
        report .= "Process: " target.process_name " (PID " target.pid ")" nl
        report .= "Class: " target.class_name nl
        report .= "Title: " target.title nl nl
        eligible := "(none)"
        for result in results {
            report .= "[" result.name "]" nl
            report .= "  detected       : " NativeSelection.YesNo(result.detected) nl
            report .= "  read_text      : " NativeSelection.YesNo(result.read_text) nl
            report .= "  read_selection : " NativeSelection.YesNo(result.read_selection) nl
            report .= "  set_selection  : " NativeSelection.YesNo(result.set_selection) nl
            report .= "  verify         : " NativeSelection.YesNo(result.verify_selection) nl
            report .= "  drive_ready    : " NativeSelection.YesNo(result.drive_ready) nl
            if result.drive_ready && eligible = "(none)"
                eligible := result.name
            if result.detail != ""
                report .= "  detail         : " result.detail nl
            report .= nl
        }
        report .= "Eligible provider: " eligible nl
        report .= "IA2 and BrowserBridge are placeholders, not claims about target support."
        return report
    }

    static YesNo(value) => value ? "PASS" : "FAIL"

    static End() {
        if IsObject(NativeSelection.Provider) {
            try {
                if (NativeSelection.Error = "" && NativeSelection.Provider.HasProp("Error")
                    && NativeSelection.Provider.Error != "")
                    NativeSelection.Error := NativeSelection.Provider.Error
            }
            try NativeSelection.Provider.End()
        }
        NativeSelection.Provider := 0
        NativeSelection.ProviderName := ""
        NativeSelection.Active := false
        NativeSelection.Hwnd := 0
        NativeSelection.Text := ""
        NativeSelection.Length := 0
        NativeSelection.Lines := []
        NativeSelection.Anchor := 0
        NativeSelection.Cursor := 0
        NativeSelection.PreferredColumn := -1
        NativeSelection.CharVisual := false
        NativeSelection.LineVisual := false
        NativeSelection.SnapshotLength := 0
        NativeSelection.ClearProbeCache()
    }

    static BuildLineRanges(text, length) {
        ; 大文本下逐字符 SubStr 会产生大量单字符字符串分配；140k 字符实测约
        ; 1.7-2.0s。换行符数量远少于字符数，改用原生正则只扫描换行边界。
        lines := []
        start := 0
        searchPos := 1
        match := 0
        while (searchPos <= length) {
            found := RegExMatch(text, "\r\n|\r|\n", &match, searchPos)
            if (!found || found > length)
                break
            newlineLength := match.Len(0)
            lines.Push({start:start, end:found - 1})
            start := found - 1 + newlineLength
            searchPos := found + newlineLength
        }
        lines.Push({start:start, end:length})
        return lines
    }

    static BuildLines() {
        NativeSelection.Lines := NativeSelection.BuildLineRanges(NativeSelection.Text, NativeSelection.Length)
    }

    static LineIndexAt(pos, lines) {
        lo := 1, hi := lines.Length
        while (lo < hi) {
            mid := (lo + hi + 1) // 2
            if (lines[mid].start <= pos)
                lo := mid
            else
                hi := mid - 1
        }
        return lo
    }

    static LineAt(pos) {
        return NativeSelection.LineIndexAt(pos, NativeSelection.Lines)
    }

    ; Vim 在 nostartofline（本机 headless 默认）下，linewise 删除后尽量保持原显示列，
    ; 并按删除后承接行宽度夹取。PreferredColumn 由 j/k/V 移动维护；一次性操作符会话
    ; 没有纵向移动时，从当前 caret 所在行推导。
    static CurrentColumn() {
        if (NativeSelection.PreferredColumn >= 0)
            return NativeSelection.PreferredColumn
        lineNo := NativeSelection.LineAt(NativeSelection.Cursor)
        ln := NativeSelection.Lines[lineNo]
        return NativeSelection.Cursor - ln.start
    }

    ; G/NG/gg 的逻辑行目标。lineNo<=0 表示末行；wantedCol<0 时沿用 currentPos 所在列。
    ; 本机 Neovim headless 默认 startofline=false：目标列保持，短行夹到行尾 gap。
    static LineJumpPosition(text, length, lineNo := 0, wantedCol := -1, currentPos := 0) {
        lines := NativeSelection.BuildLineRanges(text, length)
        lineCount := lines.Length
        targetLine := Integer(lineNo)
        if (targetLine <= 0)
            targetLine := lineCount
        else
            targetLine := Max(1, Min(lineCount, targetLine))

        ln := lines[targetLine]
        if (wantedCol < 0) {
            safePos := NativeSelection.ClampPosN(currentPos, length)
            currentLineNo := NativeSelection.LineIndexAt(safePos, lines)
            currentLine := lines[currentLineNo]
            column := safePos - currentLine.start
        } else {
            column := Integer(wantedCol)
        }
        column := Max(0, column)
        position := Min(ln.end, ln.start + column)
        return {line: targetLine, position: position, start: ln.start, end: ln.end, column: column}
    }

    ; 字符级 Visual 的包含端点换算：gap 指向光标下方字符，选区包含两端字符。
    ; 光标落在换行 gap 时包含完整换行序列（CRLF 两个字符一起选中）；
    ; 反向选择时锚点侧同样包含其字符。返回可直接交给 provider 的 anchor/cursor
    ; 以及归一化后的排他 start/end（用于纯逻辑断言和复制/删除范围核对）。
    static CharVisualRange(anchor, cursor, text := "", length := -1) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        a := NativeSelection.ClampPosN(Integer(anchor), n)
        c := NativeSelection.ClampPosN(Integer(cursor), n)
        if (a <= c) {
            endPos := NativeSelection.InclusiveCharEnd(s, n, c)
            return {anchor:a, cursor:endPos, start:a, end:endPos, backward:false}
        }
        endPos := NativeSelection.InclusiveCharEnd(s, n, a)
        return {anchor:endPos, cursor:c, start:c, end:endPos, backward:true}
    }

    ; gap 指向的字符及其后的完整换行序列（若有）的排他结束位置。
    static InclusiveCharEnd(text, length, gap) {
        if (gap >= length)
            return length
        endPos := gap + 1
        if (SubStr(text, gap + 1, 1) = "`r" && gap + 1 < length && SubStr(text, gap + 2, 1) = "`n")
            endPos := gap + 2
        return Min(length, endPos)
    }

    ; [N]x/[N]s 的前向字符删除端点：Neovim 按 l 运动在当前逻辑行内夹停，
    ; count 超过行内剩余字符时不吞行尾换行，也不跨到下一行。
    static ForwardLineCharEnd(text, length, gap, count := 1) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        pos := NativeSelection.ClampPosN(gap, n)
        wanted := Max(1, Integer(count))
        lines := NativeSelection.BuildLineRanges(s, n)
        line := lines[NativeSelection.LineIndexAt(pos, lines)]
        return Min(line.end, pos + wanted)
    }

    ; [N]X 的后向字符删除起点：h 运动不跨硬换行，因此夹到当前逻辑行起点；
    ; 行首的换行/CRLF 不纳入 X count 范围。
    static BackwardLineCharStart(text, length, gap, count := 1) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        pos := NativeSelection.ClampPosN(gap, n)
        wanted := Max(1, Integer(count))
        lines := NativeSelection.BuildLineRanges(s, n)
        line := lines[NativeSelection.LineIndexAt(pos, lines)]
        return Max(line.start, pos - wanted)
    }

    ; [N]C 的行级 $ 端点：目标是当前行向下 count-1 行的逻辑行尾。
    ; 到目标行为止的内部换行包含在范围内，但目标行自身的 LF/CRLF 不包含。
    static ForwardLineCountEnd(text, length, gap, count := 1) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        pos := NativeSelection.ClampPosN(gap, n)
        wanted := Max(1, Integer(count))
        lines := NativeSelection.BuildLineRanges(s, n)
        index := NativeSelection.LineIndexAt(pos, lines)
        targetIndex := Min(lines.Length, index + wanted - 1)
        return lines[targetIndex].end
    }

    ; [count]J / [count]gJ 的连接计划（Neovim 校准 temp/hf25-join-calibrate*.lua）：
    ; 从 gap 所在逻辑行起连接 count 行。J 剥掉后续行前导空白；上一行非空、不以
    ; 空格/Tab 结尾且下一行非空白时补一个空格；空行/纯空白行只删除换行。
    ; gJ（rawJoin=true）不剥空白也不补空格。caret 落在最后一次连接点并夹到行内
    ; 最后一个字符（空行为 0）。返回 0 表示当前已是末行、没有可连接的行。
    static JoinPlan(text, length, gap, count := 1, rawJoin := false) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        pos := NativeSelection.ClampPosN(gap, n)
        wanted := Max(1, Integer(count))
        lines := NativeSelection.BuildLineRanges(s, n)
        index := NativeSelection.LineIndexAt(pos, lines)
        ; Vim 的 [count]J 最少连接两行：count=1/2 都是当前行+下一行，3 才是三行。
        lastIndex := Min(lines.Length, index + Max(2, wanted) - 1)
        if (lastIndex <= index)
            return 0
        first := lines[index]
        firstText := SubStr(s, first.start + 1, first.end - first.start)
        acc := firstText
        joinCol := 0
        loop lastIndex - index {
            ln := lines[index + A_Index]
            nextText := SubStr(s, ln.start + 1, ln.end - ln.start)
            accLen := StrLen(acc)
            joinCol := accLen
            if (rawJoin) {
                acc .= nextText
                continue
            }
            tail := LTrim(nextText, " `t")
            if (tail = "") {
                ; 空行/纯空白行：不补空格，连接点停在当前行尾。
            } else if (acc = "") {
                joinCol := 0
                acc := tail
            } else if (SubStr(acc, accLen, 1) = " " || SubStr(acc, accLen, 1) = "`t") {
                acc .= tail
            } else {
                acc .= " " tail
            }
        }
        caretCol := Min(joinCol, Max(0, StrLen(acc) - 1))
        return {start: first.end, end: lines[lastIndex].end
            , text: SubStr(acc, StrLen(firstText) + 1), caret: first.start + caretCol}
    }

    ; gap 前一个字符单元的起始 gap；CRLF 作为一个整体删除，供包含换行的删除范围使用。
    static BackwardCharStart(text, length, gap) {
        pos := NativeSelection.ClampPosN(gap, length)
        if (pos <= 0)
            return 0
        if (pos >= 2 && SubStr(text, pos - 1, 2) = "`r`n")
            return pos - 2
        return pos - 1
    }

    ; 行级 Visual 的整行排他范围。非末行包含行尾 CRLF/LF/CR；末行截至 EOF。
    ; Anchor/Cursor 仍可停留在行内列，返回的 anchor/cursor 保留选择方向。
    static LineVisualRange(anchor, cursor, text := "", length := -1) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        a := NativeSelection.ClampPosN(Integer(anchor), n)
        c := NativeSelection.ClampPosN(Integer(cursor), n)
        lines := NativeSelection.BuildLineRanges(s, n)
        aLine := NativeSelection.LineIndexAt(a, lines)
        cLine := NativeSelection.LineIndexAt(c, lines)
        firstLine := Min(aLine, cLine)
        lastLine := Max(aLine, cLine)
        backward := aLine > cLine
        range := NativeSelection.LinewiseOperatorRange(c, cLine, firstLine, lastLine
            , lines, n, "visual", 0)
        range.backward := backward
        range.lineVisual := true
        range.anchor := backward ? range.end : range.start
        range.cursor := backward ? range.start : range.end
        return range
    }

    ; 行级 visual c 的 change 范围：覆盖行折叠为一个空行，排除末行行尾换行，
    ; 但包含首末行之间的换行；EOF 时不回吞前导换行。语义与 cNj/cG 共用
    ; LinewiseOperatorRange(op="c")，避免 visual 与普通操作符各写一套边界。
    static LineVisualChangeRange(anchor, cursor, text := "", length := -1) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        a := NativeSelection.ClampPosN(Integer(anchor), n)
        c := NativeSelection.ClampPosN(Integer(cursor), n)
        lines := NativeSelection.BuildLineRanges(s, n)
        aLine := NativeSelection.LineIndexAt(a, lines)
        cLine := NativeSelection.LineIndexAt(c, lines)
        firstLine := Min(aLine, cLine)
        lastLine := Max(aLine, cLine)
        backward := aLine > cLine
        range := NativeSelection.LinewiseOperatorRange(c, cLine, firstLine, lastLine
            , lines, n, "c", 0)
        range.backward := backward
        range.lineVisual := true
        return range
    }

    ; Esc 退出 V 时，Vim 块光标不能停在换行 gap：行尾回退到最后一个内容字符，空行落行首。
    static LineVisualCaretPosition(pos, text := "", length := -1) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        p := NativeSelection.ClampPosN(Integer(pos), n)
        lines := NativeSelection.BuildLineRanges(s, n)
        ln := lines[NativeSelection.LineIndexAt(p, lines)]
        width := ln.end - ln.start
        if (width <= 0)
            return ln.start
        if (p >= ln.end)
            return ln.end - 1
        return p
    }

    ; Neovim 实测 visual V y：正向 y 落到首行行首；反向选择 y 落到首行并保持原目标列。
    static LineVisualYankPosition(range, backward, savedColumn, text := "", length := -1) {
        if (!backward)
            return Integer(range.start)
        return NativeSelection.LinewiseYankPosition(range, savedColumn, text, length)
    }

    static Apply(rawExclusive := false) {
        if (!NativeSelection.Active || !IsObject(NativeSelection.Provider))
            return NativeSelection.Fail("Provider 会话已经结束")
        anchor := NativeSelection.Anchor
        cursor := NativeSelection.Cursor
        if (NativeSelection.CharVisual && !rawExclusive) {
            range := NativeSelection.CharVisualRange(anchor, cursor
                , NativeSelection.Text, NativeSelection.Length)
            anchor := range.anchor
            cursor := range.cursor
        } else if (NativeSelection.LineVisual && !rawExclusive) {
            range := NativeSelection.LineVisualRange(anchor, cursor
                , NativeSelection.Text, NativeSelection.Length)
            anchor := range.anchor
            cursor := range.cursor
        }
        try {
            if !NativeSelection.Provider.SetSelection(anchor, cursor)
                return NativeSelection.Fail(NativeSelection.Provider.Error != "" ? NativeSelection.Provider.Error : "Provider 设置选区失败")
        } catch as err {
            return NativeSelection.Fail("Provider 设置选区异常：" err.Message)
        }
        return true
    }

    static Fail(msg) {
        NativeSelection.Error := msg
        NativeSelection.End()
        return false
    }

    static Move(spec, count := 1) {
        if !NativeSelection.Active
            return false
        old := NativeSelection.Cursor
        lineNo := NativeSelection.LineAt(old)
        line := NativeSelection.Lines[lineNo]
        col := old - line.start

        if (spec = "docStart" || spec = "docEnd") {
            wantedCol := NativeSelection.PreferredColumn >= 0 ? NativeSelection.PreferredColumn : col
            targetLine := Integer(count)
            if (spec = "docStart" && targetLine <= 0)
                targetLine := 1
            target := NativeSelection.LineJumpPosition(NativeSelection.Text, NativeSelection.Length
                , targetLine, wantedCol, old)
            NativeSelection.Cursor := target.position
            NativeSelection.PreferredColumn := wantedCol
            return NativeSelection.Apply()
        }

        moveCount := Max(1, Integer(count))
        switch spec {
            case "{Left}":
                ; Neovim visual 实测：h 不跨行，行首夹停在 col0；可离开行尾换行 gap。
                NativeSelection.Cursor := line.start + Max(0, col - moveCount)
                NativeSelection.PreferredColumn := -1
            case "{Right}":
                ; l 不跨行；在最后一个字符后可落到行尾换行 gap（虚拟 NUL 列），再按停在原处。
                NativeSelection.Cursor := line.start + Min(line.end - line.start, col + moveCount)
                NativeSelection.PreferredColumn := -1
            case "{Up}", "{Down}":
                if (NativeSelection.PreferredColumn < 0)
                    NativeSelection.PreferredColumn := col
                direction := spec = "{Down}" ? 1 : -1
                target := lineNo + direction * moveCount
                target := Max(1, Min(NativeSelection.Lines.Length, target))
                if (target >= 1 && target <= NativeSelection.Lines.Length) {
                    ln := NativeSelection.Lines[target]
                    NativeSelection.Cursor := Min(ln.end, ln.start + NativeSelection.PreferredColumn)
                }
            case "{Home}":
                NativeSelection.Cursor := line.start, NativeSelection.PreferredColumn := -1
            case "{End}":
                NativeSelection.Cursor := line.end, NativeSelection.PreferredColumn := -1
            case "^{Right}", "wordStart":
                NativeSelection.Cursor := NativeSelection.VisualWordMotionTarget(old, "w", moveCount
                    , NativeSelection.Text, NativeSelection.Length, false)
                NativeSelection.PreferredColumn := -1
            case "wordBigStart":
                NativeSelection.Cursor := NativeSelection.VisualWordMotionTarget(old, "w", moveCount
                    , NativeSelection.Text, NativeSelection.Length, true)
                NativeSelection.PreferredColumn := -1
            case "^{Left}", "wordLeft":
                NativeSelection.Cursor := NativeSelection.VisualWordMotionTarget(old, "b", moveCount
                    , NativeSelection.Text, NativeSelection.Length, false)
                NativeSelection.PreferredColumn := -1
            case "wordBigLeft":
                NativeSelection.Cursor := NativeSelection.VisualWordMotionTarget(old, "b", moveCount
                    , NativeSelection.Text, NativeSelection.Length, true)
                NativeSelection.PreferredColumn := -1
            case "wordEnd", "^{Right}+{Left}":
                NativeSelection.Cursor := NativeSelection.VisualWordMotionTarget(old, "e", moveCount
                    , NativeSelection.Text, NativeSelection.Length, false)
                NativeSelection.PreferredColumn := -1
            case "wordBigEnd":
                NativeSelection.Cursor := NativeSelection.VisualWordMotionTarget(old, "e", moveCount
                    , NativeSelection.Text, NativeSelection.Length, true)
                NativeSelection.PreferredColumn := -1
            case "wordEndBack":
                NativeSelection.Cursor := NativeSelection.VisualWordMotionTarget(old, "ge", moveCount
                    , NativeSelection.Text, NativeSelection.Length, false)
                NativeSelection.PreferredColumn := -1
            case "wordBigEndBack":
                NativeSelection.Cursor := NativeSelection.VisualWordMotionTarget(old, "ge", moveCount
                    , NativeSelection.Text, NativeSelection.Length, true)
                NativeSelection.PreferredColumn := -1
            default:
                return NativeSelection.Fail("不支持的 Visual 移动：" spec)
        }
        return NativeSelection.Apply()
    }

    static IsWordChar(ch) => ch != "" && RegExMatch(ch, "[\p{L}\p{N}_]")

    ; Vim 的 word 类别：空白=0，字母/数字/下划线=1，其他标点=2。
    ; 标点串与字母数字串分别是独立 word，例如 foo.bar 为 foo / . / bar。
    static CharClass(ch) {
        if (ch = "")
            return 0
        if RegExMatch(ch, "\s")
            return 0
        return NativeSelection.IsWordChar(ch) ? 1 : 2
    }

    static CharClassAt(text, zeroBasedPos) {
        if (zeroBasedPos < 0 || zeroBasedPos >= StrLen(text))
            return 0
        return NativeSelection.CharClass(SubStr(text, zeroBasedPos + 1, 1))
    }

    static TextSlice(text := "", length := -1) {
        if (length >= 0)
            return {text: text, length: length}
        if (text != "")
            return {text: text, length: StrLen(text)}
        return {text: NativeSelection.Text, length: NativeSelection.Length}
    }

    static ClampPosN(pos, n) {
        if (pos < 0)
            return 0
        if (pos > n)
            return n
        return pos
    }

    static SkipSameClass(pos, cls, text := "", length := -1, bigWord := false) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length, p := pos
        while (p < n && NativeSelection.WordClassAt(s, p, bigWord) = cls)
            p += 1
        return p
    }

    static ClampPos(pos) => NativeSelection.ClampPosN(pos, NativeSelection.Length)

    ; 返回 pos 所在同类字符段的排他区间。空白串也按一个 inner word 处理，
    ; 这与 Neovim headless 实测的 diw/viw 行为一致。
    static LineBoundsAt(pos, text, n) {
        p := NativeSelection.ClampPosN(pos, n)
        start := p, end := p
        while (start > 0) {
            ch := NativeSelection.CharClassAt(text, start - 1)
            if (SubStr(text, start, 1) = Chr(13) || SubStr(text, start, 1) = Chr(10))
                break
            start -= 1
        }
        while (end < n) {
            ch := SubStr(text, end + 1, 1)
            if (ch = Chr(13) || ch = Chr(10))
                break
            end += 1
        }
        return {start: start, end: end}
    }

    static WordClassAt(s, pos, bigWord := false) {
        cls := NativeSelection.CharClassAt(s, pos)
        if (bigWord && cls != 0)
            return 1
        return cls
    }

    static WordSpan(pos, text := "", length := -1, bigWord := false) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        p := NativeSelection.ClampPosN(pos, n)
        if (n <= 0)
            return {start: 0, end: 0, cls: 0}

        ; iw/aw 是行内文本对象；CR/LF 只作为行边界，避免 aw 跨行删除换行并拼接两行。
        ; iW/aW（WORD）把标点和普通字符统一视为非空白段。
        line := NativeSelection.LineBoundsAt(p, s, n)
        if (p >= n)
            p := n - 1
        if (p < line.start || p > line.end)
            return {start: line.end, end: line.end, cls: 0}

        cls := NativeSelection.WordClassAt(s, p, bigWord)
        start := p, end := p + 1
        while (start > line.start && NativeSelection.WordClassAt(s, start - 1, bigWord) = cls)
            start -= 1
        while (end < line.end && NativeSelection.WordClassAt(s, end, bigWord) = cls)
            end += 1
        return {start: start, end: end, cls: cls}
    }

    ; Vim iw/aw 文本对象。count 为文本对象后的计数（d2iw / d2aw）。
    ; 普通 word 的 aw 优先包含词后空白；若已到行/文档尾，则包含词前空白。
    ; 光标位于空白段时，aw 选择该空白段和优先的后一个 word；没有后一个 word
    ; 时回退到前一个 word。strictCount 用于 operator-pending：count 无法满足时
    ; 不做部分删除/复制；visual 模式仍保留夹到行尾的选择行为。
    static WordObjectRange(pos, around := false, text := "", length := -1, count := 1
        , strictCount := false, bigWord := false) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        line := NativeSelection.LineBoundsAt(pos, s, n)
        span := NativeSelection.WordSpan(pos, s, n, bigWord)
        objectCount := Max(1, Integer(count))
        remaining := objectCount - 1
        complete := true

        if (!around) {
            start := span.start
            end := span.end
            while (remaining > 0 && end < line.end) {
                nextSpan := NativeSelection.WordSpan(end, s, n, bigWord)
                if (nextSpan.end <= end)
                    break
                end := nextSpan.end
                remaining -= 1
            }
            if (strictCount && remaining > 0)
                complete := false
            return {start: start, end: end, complete: complete}
        }

        if (span.cls = 0) {
            if (span.end < n) {
                nextCls := NativeSelection.CharClassAt(s, span.end)
                if (nextCls != 0) {
                    wordEnd := NativeSelection.SkipSameClass(span.end, nextCls, s, n)
                    expanded := NativeSelection.ExpandAroundObjects(span.start, wordEnd, line, s, n, remaining, bigWord)
                    if (strictCount && expanded.remaining > 0)
                        complete := false
                    return NativeSelection.FinalizeAroundRange(expanded.start, expanded.end, line, s, n
                        , complete && expanded.remaining = 0)
                }
            }
            if (span.start > 0) {
                prevCls := NativeSelection.CharClassAt(s, span.start - 1)
                if (prevCls != 0) {
                    wordStart := span.start
                    while (wordStart > line.start && NativeSelection.CharClassAt(s, wordStart - 1) = prevCls)
                        wordStart -= 1
                    if (remaining > 0)
                        complete := false
                    return {start: wordStart, end: span.end, complete: complete}
                }
            }
            if (remaining > 0)
                complete := false
            return {start: span.start, end: span.end, complete: complete}
        }

        trailingEnd := NativeSelection.SkipSameClass(span.end, 0, s, n)
        if (trailingEnd > line.end)
            trailingEnd := line.end
        if (trailingEnd > span.end) {
            expanded := NativeSelection.ExpandAroundObjects(span.start, trailingEnd, line, s, n, remaining, bigWord)
            if (strictCount && expanded.remaining > 0)
                complete := false
            return NativeSelection.FinalizeAroundRange(expanded.start, expanded.end, line, s, n
                , complete && expanded.remaining = 0)
        }

        leadingStart := span.start
        while (leadingStart > line.start && NativeSelection.CharClassAt(s, leadingStart - 1) = 0)
            leadingStart -= 1
        if (leadingStart < span.start) {
            if (remaining > 0)
                complete := false
            return {start: leadingStart, end: span.end, complete: complete}
        }

        if (remaining > 0)
            complete := false
        return {start: span.start, end: span.end, complete: complete}
    }

    ; 多个 aw 精确延伸到 EOL 且末词没有尾随空白时，Vim 会把首个词前的空白
    ; 作为最后一个 around 单元的前导空白补偿。超量 count 的 visual 夹取不补。
    static FinalizeAroundRange(start, end, line, s, n, countSatisfied) {
        if (countSatisfied && start < end && end >= line.end
            && NativeSelection.CharClassAt(s, end - 1) != 0
            && NativeSelection.CharClassAt(s, start) != 0
            && start > line.start && NativeSelection.CharClassAt(s, start - 1) = 0) {
            while (start > line.start && NativeSelection.CharClassAt(s, start - 1) = 0)
                start -= 1
        }
        return {start: start, end: end, complete: countSatisfied}
    }

    ; 前向追加 aw 对象。每个 aw 单元优先吃掉自己的尾随空白；到达行尾后停止。
    ; 返回尚未满足的额外对象数，供 operator-pending 严格计数判断。
    static ExpandAroundObjects(start, end, line, s, n, extra, bigWord := false) {
        remaining := Max(0, Integer(extra))
        while (remaining > 0 && end < line.end) {
            next := NativeSelection.WordObjectRange(end, true, s, n, 1, false, bigWord)
            if (next.end <= end)
                break
            if (next.start < start)
                start := next.start
            end := next.end
            remaining -= 1
        }
        return {start: start, end: end, remaining: remaining}
    }

    ; w/W：跳到下一个 word/WORD 的起始 gap。位于词中时先结束当前词，再跳过空白。
    static WordRight(pos, text := "", length := -1, bigWord := false) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        p := NativeSelection.ClampPosN(pos, n)
        if (p >= n)
            return n
        cls := NativeSelection.WordClassAt(s, p, bigWord)
        if (cls != 0)
            p := NativeSelection.SkipSameClass(p, cls, s, n, bigWord)
        while (p < n && NativeSelection.WordClassAt(s, p, bigWord) = 0)
            p += 1
        return p
    }

    ; cw 的 count 端点：起始位于非空白 token 时，Vim 按“当前残余 token +
    ; N-1 个后续 word token”计算，token 间空白/标点分隔包含在范围内，但不吞
    ; 最后一个 token 后的空白。不能直接复用普通 e：e 在当前 token 最后字符会
    ; 前进到下一 token 末尾，导致词尾 cw 多删标点或下一词。
    static ChangeWordEnd(pos, count := 1, text := "", length := -1, bigWord := false) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        p := NativeSelection.ClampPosN(pos, n)
        steps := Max(1, Integer(count))
        loop steps {
            if (p >= n)
                break
            cls := NativeSelection.WordClassAt(s, p, bigWord)
            if (cls = 0)
                p := NativeSelection.SkipSameClass(p, 0, s, n, bigWord)
            if (p < n) {
                cls := NativeSelection.WordClassAt(s, p, bigWord)
                p := NativeSelection.SkipSameClass(p, cls, s, n, bigWord)
            }
        }
        return p
    }

    ; 单个 w/e/b/ge motion 的目标 gap/字符索引。cw 的 count 特例在
    ; RepeatedMotionTarget/ChangeWordEnd 中统一处理；dw/yw 使用普通 w motion。
    static MotionStep(pos, motion, op, s, n, bigWord := false) {
        p := NativeSelection.ClampPosN(pos, n)
        if (motion = "w")
            return NativeSelection.WordRight(p, s, n, bigWord)
        if (motion = "e") {
            if (op = "visual")
                return NativeSelection.VisualWordEndCursor(p, s, n, bigWord)
            return NativeSelection.WordEnd(p, s, n, bigWord)
        }
        if (motion = "b")
            return NativeSelection.WordLeft(p, s, n, bigWord)
        if (motion = "ge")
            return NativeSelection.WordEndBack(p, s, n, bigWord)
        return p
    }

    ; count 前缀的重复运动端点；到达行尾/行首后由底层函数自然夹止。
    static RepeatedMotionTarget(pos, motion, count := 1, text := "", length := -1, op := ""
        , bigWord := false) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        p := NativeSelection.ClampPosN(pos, n)
        steps := Max(1, Integer(count))
        if (motion = "w" && op = "c" && p < n
            && NativeSelection.WordClassAt(s, p, bigWord) != 0)
            return NativeSelection.ChangeWordEnd(p, steps, s, n, bigWord)
        loop steps
            p := NativeSelection.MotionStep(p, motion, op, s, n, bigWord)
        return p
    }

    ; 字符级 visual 的 w/e/b/ge count。e 与 normal 操作符不同：光标落在词尾字符，
    ; 超量 count 由 VisualWordEndCursor 在 EOF gap 自然夹停。
    static VisualWordMotionTarget(pos, motion, count := 1, text := "", length := -1
        , bigWord := false) {
        return NativeSelection.RepeatedMotionTarget(pos, motion, count, text, length
            , "visual", bigWord)
    }

    ; j/k 操作符范围是 linewise：包含起始/结束整行及其后的换行。
    ; 到达末行 EOF 时没有额外换行可包含；删除到 EOF 时由 LineDeleteStart 回吞前导分隔符。
    static LineOperatorRange(pos, motion, count := 1, text := "", length := -1, op := "") {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        caret := NativeSelection.ClampPosN(pos, n)
        lines := NativeSelection.BuildLineRanges(s, n)
        currentLine := NativeSelection.LineIndexAt(caret, lines)
        steps := Max(1, Integer(count))

        if (motion = "k") {
            targetLine := Max(1, currentLine - steps)
            startLine := targetLine
            endLine := currentLine
        } else {
            targetLine := Min(lines.Length, currentLine + steps)
            startLine := currentLine
            endLine := targetLine
        }

        return NativeSelection.LinewiseOperatorRange(caret, targetLine, startLine, endLine
            , lines, n, op, steps)
    }

    ; G/gg 的目标是绝对行号；targetLine<=0 表示 G 的默认末行，gg 由调用方传 1。
    static DocumentOperatorRange(pos, targetLine := 0, op := "", text := "", length := -1) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        caret := NativeSelection.ClampPosN(pos, n)
        lines := NativeSelection.BuildLineRanges(s, n)
        currentLine := NativeSelection.LineIndexAt(caret, lines)

        target := Integer(targetLine)
        if (target <= 0)
            target := lines.Length
        else
            target := Max(1, Min(lines.Length, target))

        startLine := Min(currentLine, target)
        endLine := Max(currentLine, target)
        return NativeSelection.LinewiseOperatorRange(caret, target, startLine, endLine
            , lines, n, op, target)
    }

    ; [count]dd/[count]yy 的连续行范围：从当前行起连续 count 行，超出行数时夹到末行。
    ; 删除与复制共用 LinewiseOperatorRange 的换行包含口径；EOF 前导换行回吞只属于
    ; 删除起点修正（LineDeleteStart），yank 不回吞。
    static LineCountRange(pos, count := 1, op := "d", text := "", length := -1) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        caret := NativeSelection.ClampPosN(pos, n)
        lines := NativeSelection.BuildLineRanges(s, n)
        currentLine := NativeSelection.LineIndexAt(caret, lines)
        lineCount := Max(1, Integer(count))
        endLine := Min(lines.Length, currentLine + lineCount - 1)
        return NativeSelection.LinewiseOperatorRange(caret, endLine, currentLine, endLine
            , lines, n, op, lineCount)
    }

    static LineDeleteCountRange(pos, count := 1, text := "", length := -1) {
        return NativeSelection.LineCountRange(pos, count, "d", text, length)
    }

    static LinewiseOperatorRange(caret, targetLine, startLine, endLine, lines, textLength, op, countValue) {
        start := lines[startLine].start
        changeLinewise := (op = "c")
        if (changeLinewise) {
            ; c + 纵向行 motion 把覆盖行折叠为一个空行：删除到末行内容末尾，
            ; 保留末行后的换行；内部换行随内容一起删除。EOF 时保留首行前分隔符。
            end := lines[endLine].end
        } else if (endLine < lines.Length) {
            end := lines[endLine + 1].start ; 下一行起点 = 本行 end + CRLF/LF/CR 长度
        } else {
            end := textLength
        }

        return {
            start: start,
            end: end,
            motion_start: caret,
            motion_end: lines[targetLine].start,
            backward: targetLine < endLine,
            linewise: true,
            changeLinewise: changeLinewise,
            targetLine: targetLine,
            count: countValue
        }
    }

    ; Vim 的 linewise yank 会把光标放到被复制区域的首行，列保持并夹到该行最后一个字符
    ; （normal 块光标口径，空行落行首）。Neovim 实测 yk/y2k/ygg/y3G 均遵循此落点；
    ; 字符级 yank（yw/yiw）则保持原 caret 不动。
    static LinewiseYankPosition(range, savedColumn, text := "", length := -1) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        start := NativeSelection.ClampPosN(range.start, n)
        lines := NativeSelection.BuildLineRanges(s, n)
        ln := lines[NativeSelection.LineIndexAt(start, lines)]
        width := ln.end - ln.start
        if (width <= 0)
            return ln.start
        column := Max(0, Integer(savedColumn))
        return ln.start + Min(column, width - 1)
    }

    ; 删除到 EOF 的整行范围时，行首前的换行也应删除，否则 Edit 文本会留下一个空行。
    ; 复制仍使用不含前导换行的行范围；该修正只用于删除选区起点。
    static LineDeleteStart(range, text := "", length := -1) {
        start := Integer(range.start)
        if (!range.HasOwnProp("linewise") || !range.linewise || start <= 0)
            return start
        if (range.HasOwnProp("changeLinewise") && range.changeLinewise)
            return start

        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        if (Integer(range.end) != n || start > n)
            return start

        ; AHK 字符串位置为 1-based；0-based gap=start 前一个字符位于 SubStr(s,start,1)。
        previous := SubStr(s, start, 1)
        if (previous = "`n" && start >= 2 && SubStr(s, start - 1, 1) = "`r")
            return start - 2
        if (previous = "`n" || previous = "`r")
            return start - 1
        return start
    }

    ; linewise d/x 删除成功后的 caret（返回删除后新文本中的 0-based gap）。
    ; 非 EOF 删除会把 range.end 处的下一行整体平移到 range.start；EOF 回吞前导
    ; 换行时，承接行是 range.start 之前的最后一行。changeLinewise(c) 不使用本函数，
    ; 因为 Vim change 后进入 insert，落点固定在折叠空行行首。
    static LinewiseDeleteCaretPosition(range, deleteStart, savedColumn, text := "", length := -1) {
        if (!range.HasOwnProp("linewise") || !range.linewise)
            return -1
        if (range.HasOwnProp("changeLinewise") && range.changeLinewise)
            return -1

        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        start := NativeSelection.ClampPosN(range.start, n)
        end := NativeSelection.ClampPosN(range.end, n)
        ds := NativeSelection.ClampPosN(deleteStart, n)
        column := Max(0, Integer(savedColumn))
        lines := NativeSelection.BuildLineRanges(s, n)
        clampColumn := (ln) => (ln.end - ln.start <= 0 ? 0 : Min(column, ln.end - ln.start - 1))

        if (end < n) {
            targetLine := NativeSelection.LineIndexAt(end, lines)
            ln := lines[targetLine]
            return start + clampColumn(ln)
        }

        if (ds < start) {
            ln := lines[NativeSelection.LineIndexAt(ds, lines)]
            return ln.start + clampColumn(ln)
        }

        return ds
    }

    ; 操作符 + motion 的范围。count 为 motion 次数；调用方负责把操作符前计数
    ; 与操作符后计数相乘后传入。
    static OperatorMotionRange(pos, motion, op := "", text := "", length := -1, count := 1
        , bigWord := false) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        caret := NativeSelection.ClampPosN(pos, n)

        if (motion = "j" || motion = "k")
            return NativeSelection.LineOperatorRange(caret, motion, count, s, n, op)
        if (motion = "G")
            return NativeSelection.DocumentOperatorRange(caret, count, op, s, n)
        if (motion = "gg")
            return NativeSelection.DocumentOperatorRange(caret, count <= 0 ? 1 : count, op, s, n)

        target := NativeSelection.RepeatedMotionTarget(caret, motion, count, s, n, op
            , bigWord)

        if (motion = "ge") {
            if (target < caret) {
                ; Neovim 实测 ge 对操作符是向后包含 motion：
                ; 从最终目标词尾字符一直包含到原始当前字符，上界为 caret+1。
                upper := Min(n, caret + 1)
                return {
                    start: target,
                    end: upper,
                    motion_start: caret,
                    motion_end: target,
                    backward: true,
                    inclusive: true,
                    count: Max(1, Integer(count))
                }
            }
            return {
                start: caret,
                end: caret,
                motion_start: caret,
                motion_end: target,
                backward: false,
                inclusive: true,
                count: Max(1, Integer(count))
            }
        }

        backward := target < caret
        return {
            start: backward ? target : caret,
            end: backward ? caret : target,
            motion_start: caret,
            motion_end: target,
            backward: backward,
            count: Max(1, Integer(count))
        }
    }

    ; b/B：跳到上一个 word/WORD 的起始 gap。
    static WordLeft(pos, text := "", length := -1, bigWord := false) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        p := NativeSelection.ClampPosN(pos, n)
        while (p > 0 && NativeSelection.WordClassAt(s, p - 1, bigWord) = 0)
            p -= 1
        if (p = 0)
            return 0
        cls := NativeSelection.WordClassAt(s, p - 1, bigWord)
        while (p > 0 && NativeSelection.WordClassAt(s, p - 1, bigWord) = cls)
            p -= 1
        return p
    }

    ; ge/gE：返回前一个 word/WORD 最后字符的 0-based 索引（normal 块光标落点）。
    ; 若当前位于词中，先回退当前词段，再跳过词前空白；行首没有前词时返回 0。
    static WordEndBack(pos, text := "", length := -1, bigWord := false) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        p := NativeSelection.ClampPosN(pos, n)
        if (p <= 0)
            return 0

        if (p < n) {
            clsHere := NativeSelection.WordClassAt(s, p, bigWord)
            clsPrev := NativeSelection.WordClassAt(s, p - 1, bigWord)
            if (clsHere != 0 && clsHere = clsPrev) {
                while (p > 0 && NativeSelection.WordClassAt(s, p - 1, bigWord) = clsHere)
                    p -= 1
            }
        } else {
            clsPrev := NativeSelection.WordClassAt(s, p - 1, bigWord)
            if (clsPrev != 0) {
                while (p > 0 && NativeSelection.WordClassAt(s, p - 1, bigWord) = clsPrev)
                    p -= 1
            }
        }

        while (p > 0 && NativeSelection.WordClassAt(s, p - 1, bigWord) = 0)
            p -= 1

        if (p <= 0)
            return 0
        return p - 1
    }

    ; e：返回当前/下一个 word 的排他结束 gap。
    ; 光标还没到当前 word 最后一个字符时停在当前 word；已在最后字符或空白上时前进。
    static WordEnd(pos, text := "", length := -1, bigWord := false) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        p := NativeSelection.ClampPosN(pos, n)
        if (p >= n)
            return n

        cls := NativeSelection.WordClassAt(s, p, bigWord)
        if (cls != 0) {
            tokenEnd := NativeSelection.SkipSameClass(p, cls, s, n, bigWord)
            if (p < tokenEnd - 1)
                return tokenEnd
            p := tokenEnd
        }

        p := NativeSelection.SkipSameClass(p, 0, s, n, bigWord)
        if (p >= n)
            return n
        nextCls := NativeSelection.WordClassAt(s, p, bigWord)
        return NativeSelection.SkipSameClass(p, nextCls, s, n, bigWord)
    }

    ; visual e：Neovim 实测的光标落到字符索引（含光标字符）。普通 e 的 WordEnd
    ; 返回排他结束 gap；visual 中若还在当前词内则落到当前词最后字符，若已在词尾
    ; 或空白上则前进到下一词最后字符；无下一词时落到缓冲区末尾 gap。
    static VisualWordEndCursor(pos, text := "", length := -1, bigWord := false) {
        slice := NativeSelection.TextSlice(text, length)
        s := slice.text, n := slice.length
        p := NativeSelection.ClampPosN(pos, n)
        if (p >= n)
            return n

        cls := NativeSelection.WordClassAt(s, p, bigWord)
        if (cls != 0) {
            tokenEnd := NativeSelection.SkipSameClass(p, cls, s, n, bigWord)
            if (p < tokenEnd - 1)
                return tokenEnd - 1
            p := tokenEnd
        }
        nextStart := NativeSelection.SkipSameClass(p, 0, s, n, bigWord)
        if (nextStart >= n)
            return n
        nextCls := NativeSelection.WordClassAt(s, nextStart, bigWord)
        return NativeSelection.SkipSameClass(nextStart, nextCls, s, n, bigWord) - 1
    }

    static Collapse() {
        if !NativeSelection.Active
            return false
        ; 字符级 visual 收起回锚点；行级 visual 的 Esc/yank 活动端可能位于行尾换行 gap，
        ; 需夹回最后一个内容字符。两者都绕过包含端点换算，避免重新选中字符/整行。
        if (NativeSelection.LineVisual) {
            exitPos := NativeSelection.LineVisualCaretPosition(NativeSelection.Cursor)
            NativeSelection.Anchor := exitPos
            NativeSelection.Cursor := exitPos
        } else {
            NativeSelection.Cursor := NativeSelection.Anchor
        }
        return NativeSelection.Apply(true)
    }

    static Copy() {
        if (!NativeSelection.Active || !IsObject(NativeSelection.Provider)) {
            NativeSelection.Error := "没有活动的复制选区"
            return false
        }
        if (!NativeSelection.SnapshotStillCurrent("复制"))
            return false
        try {
            if (!NativeSelection.Provider.Copy()) {
                NativeSelection.Error := NativeSelection.Provider.Error != ""
                    ? NativeSelection.Provider.Error : "复制选区失败"
                return false
            }
        } catch as err {
            NativeSelection.Error := "复制选区异常：" err.Message
            return false
        }
        return true
    }

    static Cut(postCaret := -1) {
        if (!NativeSelection.Active || !IsObject(NativeSelection.Provider)) {
            NativeSelection.Error := "没有活动的剪切选区"
            return false
        }
        if (!NativeSelection.SnapshotStillCurrent("剪切"))
            return false
        try {
            if (!NativeSelection.Provider.Cut()) {
                NativeSelection.Error := NativeSelection.Provider.Error != ""
                    ? NativeSelection.Provider.Error : "剪切选区失败"
                return false
            }
            if (postCaret >= 0)
                NativeSelection.TrySetPostDeleteCaret(postCaret)
        } catch as err {
            NativeSelection.Error := "剪切选区异常：" err.Message
            return false
        }
        return true
    }

    static Delete(postCaret := -1) {
        if (!NativeSelection.Active || !IsObject(NativeSelection.Provider))
            return NativeSelection.Fail("没有活动的 Visual 选区")
        if (!NativeSelection.SnapshotStillCurrent("删除"))
            return NativeSelection.Fail(NativeSelection.Error != "" ? NativeSelection.Error : "文档内容已变化")
        try {
            if (!NativeSelection.Provider.Delete())
                return NativeSelection.Fail(NativeSelection.Provider.Error != "" ? NativeSelection.Provider.Error : "删除选区失败")
            if (postCaret >= 0)
                NativeSelection.TrySetPostDeleteCaret(postCaret)
        } catch as err {
            return NativeSelection.Fail("删除选区异常：" err.Message)
        }
        ; 删除成功后旧文本快照和选区都已失效，立即结束会话，避免后续 Move 操作旧长度。
        NativeSelection.End()
        return true
    }

    ; 在已计算好的 gap 处折叠选区并替换为文本。linewise p/P 的插入几何由
    ; VimLineRegister.PastePlan 给出；插入后再把 caret 夹到 Vim 期望的首非空白列。
    static InsertText(text, insertAt, caret := -1) {
        if (!NativeSelection.Active || !IsObject(NativeSelection.Provider))
            return NativeSelection.Fail("没有活动的文本插入会话")
        if (!NativeSelection.SnapshotStillCurrent("插入"))
            return NativeSelection.Fail(NativeSelection.Error != "" ? NativeSelection.Error : "文档内容已变化")
        try {
            insertPos := Integer(insertAt)
            NativeSelection.Anchor := insertPos
            NativeSelection.Cursor := insertPos
            if (!NativeSelection.Apply(true))
                return NativeSelection.Fail("设置插入点失败")
            if (!NativeSelection.Provider.HasMethod("ReplaceText"))
                return NativeSelection.Fail("当前 Provider 不支持文本插入")
            if (!NativeSelection.Provider.ReplaceText(text)) {
                return NativeSelection.Fail(NativeSelection.Provider.Error != ""
                    ? NativeSelection.Provider.Error : "文本插入失败")
            }
            if (caret >= 0)
                NativeSelection.TrySetPostDeleteCaret(Integer(caret))
        } catch as err {
            return NativeSelection.Fail("文本插入异常：" err.Message)
        }
        return true
    }

    ; 用一次 Provider.ReplaceText 替换已算好的非折叠范围（J 连接行等不写寄存器的编辑）。
    ; Win32 EM_REPLACESEL 与 UIA Ctrl+V 都会替换当前选区；替换成功后按 caret 回写折叠光标。
    static ReplaceRange(range, text, caret := -1) {
        if (!NativeSelection.Active || !IsObject(NativeSelection.Provider))
            return NativeSelection.Fail("没有活动的文本替换会话")
        if (!NativeSelection.SnapshotStillCurrent("替换"))
            return NativeSelection.Fail(NativeSelection.Error != "" ? NativeSelection.Error : "文档内容已变化")
        try {
            NativeSelection.Anchor := Integer(range.start)
            NativeSelection.Cursor := Integer(range.end)
            if (!NativeSelection.Apply(true))
                return NativeSelection.Fail("设置替换选区失败")
            if (!NativeSelection.Provider.HasMethod("ReplaceText"))
                return NativeSelection.Fail("当前 Provider 不支持文本替换")
            if (!NativeSelection.Provider.ReplaceText(text)) {
                return NativeSelection.Fail(NativeSelection.Provider.Error != ""
                    ? NativeSelection.Provider.Error : "文本替换失败")
            }
            if (caret >= 0)
                NativeSelection.TrySetPostDeleteCaret(Integer(caret))
        } catch as err {
            return NativeSelection.Fail("文本替换异常：" err.Message)
        }
        return true
    }

    ; 破坏性写入前的统一提交校验：长度相同的内容替换也会被发现。
    ; 假 Provider 未实现该探针时保持兼容；真实 Win32/UIA Provider 必须实现。
    static SnapshotStillCurrent(label := "编辑") {
        if (!IsObject(NativeSelection.Provider)
            || !NativeSelection.Provider.HasMethod("VerifySnapshot"))
            return true
        try {
            if (NativeSelection.Provider.VerifySnapshot())
                return true
            NativeSelection.Error := NativeSelection.Provider.Error != ""
                ? NativeSelection.Provider.Error
                : label "前校验失败：文档内容已变化"
        } catch as err {
            NativeSelection.Error := label "前校验异常：" err.Message
        }
        return false
    }

    ; 删除已经成功，caret 校正只是 best-effort：不能因为新长度下的原生定位失败，
    ; 把已成功的 d/x 误报为删除失败。UIA/IA2 provider 暂不提供该方法时直接跳过。
    static TrySetPostDeleteCaret(position) {
        try {
            if (IsObject(NativeSelection.Provider) && NativeSelection.Provider.HasMethod("SetCaret"))
                NativeSelection.Provider.SetCaret(Integer(position))
        } catch {
        }
    }
}

