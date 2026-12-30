class NSProviderUIA {
    Name := "UIA.TextPattern"
    Error := ""
    Hwnd := 0
    Pid := 0
    FrameworkId := ""
    Element := 0
    Pattern := 0
    Document := 0
    SnapshotLength := 0
    SnapshotText := ""
    ; T17：合成键入刚完成时，DOM caret 确定性地位于插入块末尾（UTF-16 偏移）。仅当
    ; 紧随其后的 SetCaret 落在该位置左侧不远时用方向键微调；其余情况走原 SelectCaret。
    PendingTypedEnd := -1
    OffsetToUnit := 0
    UnitToOffset := []
    MapError := ""
    ; 大文档（> FullMapLimit）不建立全文逐单元表，改用 UIA 前缀范围二分按需换算。
    FullMapLimit := 20000
    LazyMap := false
    LazyPrefixCache := 0
    LazyUnitCache := 0
    LazyMaxUnits := 0

    Probe(target, allowWrite := false) {
        this.PendingTypedEnd := -1
        result := NativeSelection.EmptyResult(this.Name, "UIA TextPattern 不可用或尚未验证")
        mapReady := false
        selectionRange := 0
        try {
            this.Element := UIA.GetFocusedElement()
            result.detected := true
            className := "", hwnd := 0
            try this.FrameworkId := this.Element.FrameworkId
            try className := this.Element.ClassName
            try hwnd := this.Element.NativeWindowHandle
            result.detail := "UIA 焦点元素：" className "，NativeWindowHandle=" hwnd
            if !this.Element.IsTextPatternAvailable {
                result.detail .= "；元素未暴露 TextPattern"
                return result
            }

            this.Pattern := this.Element.TextPattern
            this.Document := this.Pattern.DocumentRange
            text := this.Document.GetText(-1)
            result.read_text := IsSet(text)
            this.Hwnd := target.hwnd
            this.Pid := target.pid

            ; Selection retrieval is an independent capability. Do not make
            ; it depend on successful coordinate mapping.
            try {
                ranges := this.Pattern.GetSelection()
                if (ranges.Length >= 1) {
                    selectionRange := ranges[1]
                    result.read_selection := true
                } else {
                    active := 0
                    caret := this.Pattern.GetCaretRange(&active)
                    if IsObject(caret) {
                        selectionRange := caret
                        result.read_selection := true
                    } else {
                        result.detail .= "；GetSelection 未返回插入点/选区"
                    }
                }
            } catch as selectionError {
                result.detail .= "；GetSelection 失败：" selectionError.Message
            }

            mapReady := this.BuildCoordinateMap(text)
            if !mapReady
                result.detail .= "；坐标映射失败：" (this.MapError != "" ? this.MapError : "未知原因")

            if result.read_selection && mapReady {
                try {
                    this.ReadSelection()
                    result.runtime_ready := result.read_text && result.read_selection
                } catch as offsetError {
                    result.read_selection := false
                    result.detail .= "；选区端点无法映射：" offsetError.Message
                }
            }

            ; Select/read-back is tested independently of UTF-16 mapping.
            ; This diagnostic writes the same range already selected, so it
            ; does not intentionally change the user's selection.
            if allowWrite && result.read_selection {
                try {
                    selectionRange.Select()
                    result.set_selection := true
                    after := this.Pattern.GetSelection()
                    result.verify_selection := after.Length >= 1
                        && selectionRange.CompareEndpoints(UIA.TextPatternRangeEndpoint.Start, after[1], UIA.TextPatternRangeEndpoint.Start) = 0
                        && selectionRange.CompareEndpoints(UIA.TextPatternRangeEndpoint.End, after[1], UIA.TextPatternRangeEndpoint.End) = 0
                } catch as writeError {
                    result.detail .= "；Select/回读失败：" writeError.Message
                }
            }

            result.drive_ready := mapReady && result.runtime_ready
                && (!allowWrite || (result.set_selection && result.verify_selection))
            if mapReady
                result.detail .= "；UIA Character/UTF-16 文本映射通过"
            if result.read_selection && !mapReady
                result.detail .= "；UIA 原生选区读取通过，但坐标转换尚不可用"
            if result.drive_ready
                result.detail .= "；UIA Provider 满足当前探测条件"
            else
                result.detail .= "；当前不具备 Visual 驱动资格"
        } catch as err {
            result.detail .= "；UIA 探测失败：" err.Message
            result.drive_ready := false
        }
        return result
    }

    Begin() {
        state := this.ReadState()
        return {hwnd:this.Hwnd, text:state.text, length:state.length,
            snapshot_length:state.snapshot_length, anchor:state.anchor, cursor:state.cursor}
    }

    ReadState() {
        text := this.Document.GetText(-1)
        if (StrLen(text) != this.SnapshotLength)
            throw Error("UIA 文档长度在建立会话后发生变化")
        sel := this.ReadSelection()
        return {text:text, length:StrLen(text), snapshot_length:StrLen(text),
            anchor:sel.start, cursor:sel.end}
    }

    ; T16：Chromium 的 UIA Character 逐单元步行每次约 0.5–1ms，长文本进入 Visual 时
    ; O(N) 次跨进程往返会让浏览器主线程长时间无响应。这里按 512 单元分块推进，先取
    ; 整块文本：整块 UTF-16 长度 == 移动的单元数（ASCII/中文/换行等单码位单元）时
    ; 1:1 批量填表；块内含代理对等归并单元时递归二分到单单元，沿用旧逐单元语义。
    ; 末尾用 rebuilt == text && offset == SnapshotLength 校验，任何偏差回退旧步行实现。
    BuildCoordinateMap(text) {
        this.OffsetToUnit := Map()
        this.UnitToOffset := [0]
        this.OffsetToUnit[0] := 0
        this.SnapshotLength := StrLen(text)
        this.SnapshotText := text
        this.MapError := ""
        this.LazyMap := false
        this.LazyPrefixCache := Map()
        this.LazyUnitCache := Map()
        this.LazyMaxUnits := 0

        ; 大文档不再要求先 O(N) 走完全文。仅保留 0 偏移边界，其余坐标按需用
        ; UIA TextRange 的前缀长度二分换算；小文档仍走完整表，保持已验证的既有语义。
        if (this.SnapshotLength > this.FullMapLimit) {
            this.LazyMap := true
            this.LazyMaxUnits := this.SnapshotLength + 1024
            return true
        }

        if this.BuildCoordinateMapChunked(text)
            return true

        ; 分块快路径未通过校验或遇到异常 provider 行为：回退旧的逐单元步行。
        this.OffsetToUnit := Map()
        this.UnitToOffset := [0]
        this.OffsetToUnit[0] := 0
        this.MapError := ""
        return this.BuildCoordinateMapLegacy(text)
    }

    BuildCoordinateMapChunked(text) {
        startEp := UIA.TextPatternRangeEndpoint.Start
        endEp := UIA.TextPatternRangeEndpoint.End
        cursor := this.Document.Clone()
        cursor.MoveEndpointByRange(startEp, this.Document, startEp)
        cursor.MoveEndpointByRange(endEp, this.Document, startEp)

        chunk := 512
        state := {offset: 0, unit: 0, rebuilt: "", prevBreak: false}
        while true {
            ; Stop BEFORE requesting another Character at the document end.
            atEnd := cursor.CompareEndpoints(endEp, this.Document, endEp)
            if (atEnd >= 0)
                break

            probe := cursor.Clone()
            moved := probe.MoveEndpointByUnit(endEp, UIA.TextUnit.Character, chunk)
            if !moved {
                this.MapError := "尚未到达 DocumentRange.End，但 Character 移动返回 0；unit=" state.unit
                return false
            }
            afterEnd := probe.CompareEndpoints(endEp, this.Document, endEp)
            if (afterEnd > 0) {
                ; 文档剩余不足 chunk 个单位：先确认单个单元不越界，再二分找剩余单位数。
                one := cursor.Clone()
                oneMoved := one.MoveEndpointByUnit(endEp, UIA.TextUnit.Character, 1)
                if !oneMoved {
                    this.MapError := "尚未到达 DocumentRange.End，但 Character 移动返回 0；unit=" state.unit
                    return false
                }
                if (one.CompareEndpoints(endEp, this.Document, endEp) > 0) {
                    ; 最后一个单元本身越过文档尾：与旧实现一致，夹到 Document.End 后收尾。
                    one.MoveEndpointByRange(endEp, this.Document, endEp)
                    if !this.AcceptMapUnit(one.GetText(-1), state)
                        return false
                    break
                }
                lo := 1, hi := chunk - 1
                while (lo < hi) {
                    mid := (lo + hi + 1) // 2
                    trial := cursor.Clone()
                    trialMoved := trial.MoveEndpointByUnit(endEp, UIA.TextUnit.Character, mid)
                    if (!trialMoved || trial.CompareEndpoints(endEp, this.Document, endEp) > 0)
                        hi := mid - 1
                    else
                        lo := mid
                }
                probe := cursor.Clone()
                moved := probe.MoveEndpointByUnit(endEp, UIA.TextUnit.Character, lo)
                if (moved != lo) {
                    this.MapError := "UIA 分块尾段移动不完整：" moved "/" lo
                    return false
                }
            }
            if !this.AcceptMapSegment(cursor, probe, moved, state)
                return false
            cursor.MoveEndpointByRange(startEp, probe, endEp)
            cursor.MoveEndpointByRange(endEp, probe, endEp)
            if (state.unit > 1000000) {
                this.MapError := "UIA Character 数量超过安全上限"
                return false
            }
        }

        if (state.rebuilt != text || state.offset != this.SnapshotLength) {
            ; 编辑竞态：text 取自探测开头，分块步行更快，期间一次异步编辑（例如快速
            ; diwp 的 Delete 刚被浏览器处理）可能刚好提交。重读一次文档文本，若与
            ; 重建文本逐字符一致，就把新文本作为快照接受。
            fresh := ""
            try fresh := this.Document.GetText(-1)
            if (fresh = state.rebuilt && state.offset = StrLen(fresh)) {
                this.SnapshotText := fresh
                this.SnapshotLength := state.offset
                return true
            }
            this.MapError := "逐 Character 重建文本与 DocumentRange.GetText 不一致；"
                . "rebuild UTF-16=" state.offset "，snapshot UTF-16=" this.SnapshotLength
                . "，rebuilt=[" StrReplace(StrReplace(state.rebuilt, "`r", "<CR>"), "`n", "<LF>") "]"
            return false
        }
        return true
    }

    ; 处理 [segStart, segEnd] 覆盖 units 个 Character 单元的一段：长度 == units 时 1:1
    ; 批量填表，否则二分到单单元后沿用旧逐单元语义（剥重复 LF、零宽、多码位）。
    AcceptMapSegment(segStart, segEnd, units, state) {
        startEp := UIA.TextPatternRangeEndpoint.Start
        endEp := UIA.TextPatternRangeEndpoint.End
        ; 本段文本必须取 [segStart.End, segEnd.End]：递归右半段时 segStart 的 Start 仍
        ; 停在整块起点，直接用 segEnd.GetText 会把左半段文本重复算进来。
        pieceRange := segEnd.Clone()
        pieceRange.MoveEndpointByRange(startEp, segStart, endEp)
        piece := pieceRange.GetText(-1)
        if (StrLen(piece) = units) {
            off := state.offset
            u := state.unit
            Loop units {
                off += 1
                u += 1
                this.UnitToOffset.Push(off)
                this.OffsetToUnit[off] := u
            }
            state.offset := off
            state.unit := u
            state.rebuilt .= piece
            last := SubStr(piece, -1)
            state.prevBreak := (last = "`n" || last = "`r")
            return true
        }
        if (units <= 1)
            return this.AcceptMapUnit(piece, state)

        half := units // 2
        mid := segStart.Clone()
        moved := mid.MoveEndpointByUnit(endEp, UIA.TextUnit.Character, half)
        if (moved != half) {
            this.MapError := "UIA 分段移动不完整：" moved "/" half
            return false
        }
        if !this.AcceptMapSegment(segStart, mid, half, state)
            return false
        return this.AcceptMapSegment(mid, segEnd, units - half, state)
    }

    ; 旧逐单元语义（BuildCoordinateMapLegacy 的单步）。
    AcceptMapUnit(piece, state) {
        ; Chromium 类 provider 的归并单元会把上一行的 LF 重复带进下一个单元前导；
        ; 上一单元已以换行结尾时，剥掉本单元前导的重复换行，避免同一换行被算两次。
        if (piece != "" && state.prevBreak) {
            if (SubStr(piece, 1, 1) = "`n")
                piece := SubStr(piece, 2)
            else if (SubStr(piece, 1, 1) = "`r") {
                piece := SubStr(piece, 2)
                if (SubStr(piece, 1, 1) = "`n")
                    piece := SubStr(piece, 2)
            }
        }
        pieceLen := StrLen(piece)
        if (pieceLen <= 0) {
            ; 零宽单元：保留边界、不推进偏移（容错，不整组失败）
            state.unit += 1
            this.UnitToOffset.Push(state.offset)
            return true
        }
        state.rebuilt .= piece
        segStart := state.offset
        state.offset += pieceLen
        state.unit += 1
        this.UnitToOffset.Push(state.offset)
        this.OffsetToUnit[state.offset] := state.unit
        ; 多码位单元（代理对 emoji / CRLF / 归并片段）内部偏移挂到本单元边界，
        ; 端点落在单元内部时可回退到最近边界。
        if (pieceLen > 1) {
            Loop pieceLen - 1 {
                p := segStart + A_Index
                if !this.OffsetToUnit.Has(p)
                    this.OffsetToUnit[p] := state.unit
            }
        }
        state.prevBreak := InStr(piece, "`r") || InStr(piece, "`n")
        return true
    }

    BuildCoordinateMapLegacy(text) {
        this.OffsetToUnit := Map()
        this.UnitToOffset := [0]
        this.OffsetToUnit[0] := 0
        this.SnapshotLength := StrLen(text)
        this.SnapshotText := text
        this.MapError := ""

        startEp := UIA.TextPatternRangeEndpoint.Start
        endEp := UIA.TextPatternRangeEndpoint.End
        cursor := this.Document.Clone()
        cursor.MoveEndpointByRange(startEp, this.Document, startEp)
        cursor.MoveEndpointByRange(endEp, this.Document, startEp)

        offset := 0, unit := 0, rebuilt := "", prevBreak := false
        while true {
            ; Stop BEFORE requesting another Character at the document end.
            atEnd := cursor.CompareEndpoints(endEp, this.Document, endEp)
            if (atEnd >= 0)
                break

            one := cursor.Clone()
            moved := one.MoveEndpointByUnit(endEp, UIA.TextUnit.Character, 1)
            if !moved {
                this.MapError := "尚未到达 DocumentRange.End，但 Character 移动返回 0；unit=" unit
                return false
            }

            afterEnd := one.CompareEndpoints(endEp, this.Document, endEp)
            if (afterEnd > 0) {
                ; Chromium providers may normalize the final movement beyond
                ; the exposed document range. Clamp the candidate to Document.End
                ; and validate the actual final segment instead of reading outside.
                one.MoveEndpointByRange(endEp, this.Document, endEp)
            }

            piece := one.GetText(-1)
            ; Chromium 类 provider 的归并单元会把上一行的 LF 重复带进下一个单元前导；
            ; 上一单元已以换行结尾时，剥掉本单元前导的重复换行，避免同一换行被算两次。
            if (piece != "" && prevBreak) {
                if (SubStr(piece, 1, 1) = "`n")
                    piece := SubStr(piece, 2)
                else if (SubStr(piece, 1, 1) = "`r") {
                    piece := SubStr(piece, 2)
                    if (SubStr(piece, 1, 1) = "`n")
                        piece := SubStr(piece, 2)
                }
            }

            pieceLen := StrLen(piece)
            if (pieceLen <= 0) {
                ; 零宽单元：保留边界、不推进偏移（容错，不整组失败）
                unit += 1
                this.UnitToOffset.Push(offset)
                cursor.MoveEndpointByRange(startEp, one, endEp)
                cursor.MoveEndpointByRange(endEp, one, endEp)
                if (afterEnd > 0)
                    break
                if (unit > 1000000) {
                    this.MapError := "UIA Character 数量超过安全上限"
                    return false
                }
                continue
            }

            rebuilt .= piece
            segStart := offset
            offset += pieceLen
            unit += 1
            this.UnitToOffset.Push(offset)
            this.OffsetToUnit[offset] := unit
            ; 多码位单元（代理对 emoji / CRLF / 归并片段）内部偏移挂到本单元边界，
            ; 端点落在单元内部时可回退到最近边界。
            if (pieceLen > 1) {
                Loop pieceLen - 1 {
                    p := segStart + A_Index
                    if !this.OffsetToUnit.Has(p)
                        this.OffsetToUnit[p] := unit
                }
            }

            prevBreak := InStr(piece, "`r") || InStr(piece, "`n")
            ; Collapse both endpoints at the clamped/accepted end.
            cursor.MoveEndpointByRange(startEp, one, endEp)
            cursor.MoveEndpointByRange(endEp, one, endEp)

            if (afterEnd > 0)
                break
            if (unit > 1000000) {
                this.MapError := "UIA Character 数量超过安全上限"
                return false
            }
        }

        if (rebuilt != text || offset != this.SnapshotLength) {
            this.MapError := "逐 Character 重建文本与 DocumentRange.GetText 不一致；"
                . "rebuild UTF-16=" offset "，snapshot UTF-16=" this.SnapshotLength
                . "，rebuilt=[" StrReplace(StrReplace(rebuilt, "`r", "<CR>"), "`n", "<LF>") "]"
            return false
        }
        return true
    }

    ; 从文档起点到第 units 个 Character 单元的前缀范围（Document.Clone 每次独立）。
    PrefixRange(units) {
        startEp := UIA.TextPatternRangeEndpoint.Start
        endEp := UIA.TextPatternRangeEndpoint.End
        r := this.Document.Clone()
        r.MoveEndpointByRange(endEp, this.Document, startEp)
        if (units > 0)
            r.MoveEndpointByUnit(endEp, UIA.TextUnit.Character, Integer(units))
        return r
    }

    ; 大文档按需探针：前缀 UTF-16 长度。结果缓存；每个端点二分 O(log N) 次 UIA 读取。
    PrefixLengthAt(units) {
        units := Integer(units)
        if (this.LazyPrefixCache.Has(units))
            return this.LazyPrefixCache[units]
        r := this.PrefixRange(units)
        len := StrLen(r.GetText(-1))
        if (len > this.SnapshotLength)
            len := this.SnapshotLength
        this.LazyPrefixCache[units] := len
        return len
    }

    ; 目标 UTF-16 偏移所在/所越过的第一个 Character 单元边界。
    UnitForOffset(pos) {
        if (!this.LazyMap)
            return this.OffsetToUnit[pos]
        pos := Integer(pos)
        if (this.LazyUnitCache.Has(pos))
            return this.LazyUnitCache[pos]
        lo := 0, hi := this.LazyMaxUnits
        while (lo < hi) {
            mid := (lo + hi) // 2
            if (this.PrefixLengthAt(mid) >= pos)
                hi := mid
            else
                lo := mid + 1
        }
        this.LazyUnitCache[pos] := lo
        return lo
    }

    IsKnownOffset(pos) {
        return this.LazyMap ? (pos >= 0 && pos <= this.SnapshotLength)
            : this.OffsetToUnit.Has(pos)
    }

    ; 前缀 GetText 不可信（归并单元/裁剪）时的惰性回退：直接比较 UIA 原生端点。
    LazyOffsetForEndpoint(range, endpoint) {
        startEp := UIA.TextPatternRangeEndpoint.Start
        endEp := UIA.TextPatternRangeEndpoint.End
        lo := 0, hi := this.LazyMaxUnits
        while (lo < hi) {
            mid := (lo + hi) // 2
            probe := this.PrefixRange(mid)
            cmp := probe.CompareEndpoints(endEp, range, endpoint)
            if (cmp < 0)
                lo := mid + 1
            else
                hi := mid
        }
        if (lo = 0)
            return 0
        probe := this.PrefixRange(lo)
        if (probe.CompareEndpoints(endEp, this.Document, endEp) > 0)
            probe.MoveEndpointByRange(endEp, this.Document, endEp)
        len := StrLen(probe.GetText(-1))
        return Min(len, this.SnapshotLength)
    }

    OffsetForEndpoint(range, endpoint) {
        ; Find the endpoint's Character index with O(log N) COM comparisons.
        ; Do not GetText() the entire prefix on every Visual movement.
        ; T16：每次新建“从文档起点移动 mid 单元”的探针是 O(mid) 移动；改为一只
        ; probe 沿二分方向增量游走（MoveEndpointByUnit 带符号差值），累计移动 O(N)。
        startEp := UIA.TextPatternRangeEndpoint.Start
        endEp := UIA.TextPatternRangeEndpoint.End
        ; T16 快路径：[文档起点, endpoint] 前缀文本一次取回；长度等于已校验边界且与
        ; SnapshotText 前缀逐字符一致时直接得到 UTF-16 偏移（O(N) 字符拷贝，一次 GetText）。
        ; 前缀被归并/裁切（不一致）或落在多码位单元内部时回退到下面的游走式二分。
        try {
            prefixRange := this.Document.Clone()
            prefixRange.MoveEndpointByRange(endEp, range, endpoint)
            prefix := prefixRange.GetText(-1)
            plen := StrLen(prefix)
            if (plen <= this.SnapshotLength && (this.LazyMap || this.OffsetToUnit.Has(plen))
                && SubStr(this.SnapshotText, 1, plen) = prefix)
                return plen
        }
        if (this.LazyMap)
            return this.LazyOffsetForEndpoint(range, endpoint)
        lo := 0, hi := this.UnitToOffset.Length - 1
        probe := this.Document.Clone()
        probe.MoveEndpointByRange(endEp, this.Document, startEp)
        at := 0
        while (lo < hi) {
            mid := (lo + hi) // 2
            if (mid != at) {
                probe.MoveEndpointByUnit(endEp, UIA.TextUnit.Character, mid - at)
                at := mid
            }
            cmp := probe.CompareEndpoints(endEp, range, endpoint)
            if (cmp < 0)
                lo := mid + 1
            else
                hi := mid
        }
        if (at != lo) {
            probe.MoveEndpointByUnit(endEp, UIA.TextUnit.Character, lo - at)
            at := lo
        }
        endpointCmp := probe.CompareEndpoints(endEp, range, endpoint)
        if (endpointCmp == 0)
            return this.UnitToOffset[lo + 1]

        ; 文档起/终点端点（含尾随空白被 provider 裁掉后的文档尾 caret）
        startCmp := this.Document.CompareEndpoints(startEp, range, endpoint)
        endCmp := this.Document.CompareEndpoints(endEp, range, endpoint)
        if (startCmp == 0)
            return 0
        if (endCmp == 0)
            return this.SnapshotLength

        ; 落在某单元内部（多码位单元）：夹到最近的已验证边界。
        lowerCmp := 0
        if (lo > 0) {
            lower := probe.Clone()
            lower.MoveEndpointByUnit(endEp, UIA.TextUnit.Character, -1)
            lowerCmp := lower.CompareEndpoints(endEp, range, endpoint)
        }
        lowerOff := lo > 0 ? this.UnitToOffset[lo] : 0
        upperOff := this.UnitToOffset[lo + 1]
        if (endpointCmp < 0)
            return lowerCmp <= 0 ? lowerOff : upperOff
        return upperOff
    }

    ReadNativeSelectionDiagnostic(targetRange) {
        ranges := this.Pattern.GetSelection()
        if (ranges.Length < 1)
            throw Error("UIA GetSelection 未返回范围")
        actual := ranges[1]
        startEp := UIA.TextPatternRangeEndpoint.Start
        endEp := UIA.TextPatternRangeEndpoint.End
        return {range:actual,
            startCmp:actual.CompareEndpoints(startEp, targetRange, startEp),
            endCmp:actual.CompareEndpoints(endEp, targetRange, endEp),
            text:actual.GetText(-1)}
    }

    ; 选区文本比较：忽略换行符（Chromium 归并单元会把泄漏的 LF 带进构造范围文本，
    ; 回读选区则可能不带这个 LF），只比对可见字符是否一致。
    SameRangeText(a, b) {
        a := StrReplace(StrReplace(a, "`r", ""), "`n", "")
        b := StrReplace(StrReplace(b, "`r", ""), "`n", "")
        return a = b
    }

    ; 回读诊断是否可接受：端点严格相等即接受；端点在换行归并边界 ±1 内且回读文本
    ; 与目标文本（忽略换行）一致才接受；文本不一致一律不接受。
    DiagAcceptable(d, targetText) {
        t := this.SameRangeText(d.text, targetText)
        return (d.startCmp == 0 || (Abs(d.startCmp) <= 1 && t))
            && (d.endCmp == 0 || (Abs(d.endCmp) <= 1 && t))
    }

    DescribeLineBreaks(text) {
        summary := "", count := 0, i := 1
        while (i <= StrLen(text)) {
            ch := SubStr(text, i, 1)
            if (ch = "`r" || ch = "`n") {
                count += 1
                if (count <= 20)
                    summary .= (summary = "" ? "" : ",") (i - 1) ":" (ch = "`r" ? "CR" : "LF")
                if (ch = "`r" && SubStr(text, i + 1, 1) = "`n")
                    i += 1
            }
            i += 1
        }
        if !count
            return "(none)"
        return "[" summary (count > 20 ? ",..." : "") "] total=" count
    }

    ReadSelection() {
        ranges := this.Pattern.GetSelection()
        if (ranges.Length < 1) {
            ; 部分 Chromium 控件 GetSelection 返回空；用 TextPattern2.GetCaretRange 兜底取折叠 caret。
            try {
                active := 0
                caret := this.Pattern.GetCaretRange(&active)
                if IsObject(caret)
                    return {start:this.OffsetForEndpoint(caret, UIA.TextPatternRangeEndpoint.Start),
                        end:this.OffsetForEndpoint(caret, UIA.TextPatternRangeEndpoint.End)}
            } catch as caretError {
                throw Error("UIA GetSelection 未返回范围，GetCaretRange 兜底亦不可用：" caretError.Message)
            }
            throw Error("UIA GetSelection 未返回范围")
        }
        return {start:this.OffsetForEndpoint(ranges[1], UIA.TextPatternRangeEndpoint.Start),
            end:this.OffsetForEndpoint(ranges[1], UIA.TextPatternRangeEndpoint.End)}
    }

    EnsureFocus() {
        if !this.Hwnd || !WinExist("ahk_id " this.Hwnd) {
            this.Error := "UIA Visual 目标窗口已失效"
            return false
        }
        ; Chromium 在 Ctrl+C / 剪贴板处理后的极短窗口内可能让 FocusedElement
        ; 查询失败或返回瞬时焦点状态。窗口句柄未变时做有限重试，避免 yank 后
        ; caret 恢复被一次 UIA COM 抖动打断，进而让下一次 p 使用旧选区端点。
        lastDetail := ""
        loop 4 {
            target := NSFocus.Capture()
            if (target.hwnd != this.Hwnd) {
                this.Error := "焦点已离开 UIA Visual 目标"
                return false
            }
            try {
                currentElement := UIA.GetFocusedElement()
                if (UIA.CompareElements(currentElement, this.Element))
                    return true
                lastDetail := "focused element mismatch"
            } catch as err {
                lastDetail := err.Message
            }
            if (A_Index < 4)
                Sleep(45)
        }
        this.Error := "无法重新确认 UIA 焦点元素：" lastDetail
        return false
    }

    BuildUnitRange(low, high) {
        range := this.Document.Clone()
        startEp := UIA.TextPatternRangeEndpoint.Start
        endEp := UIA.TextPatternRangeEndpoint.End
        range.MoveEndpointByRange(startEp, this.Document, startEp)
        range.MoveEndpointByRange(endEp, this.Document, startEp)
        highUnit := this.UnitForOffset(high)
        if (highUnit > 0) {
            moved := range.MoveEndpointByUnit(endEp, UIA.TextUnit.Character, highUnit)
            if (moved != highUnit)
                throw Error("UIA Range End 移动不完整：" moved "/" highUnit)
        }
        lowUnit := this.UnitForOffset(low)
        if (lowUnit > 0) {
            moved := range.MoveEndpointByUnit(startEp, UIA.TextUnit.Character, lowUnit)
            if (moved != lowUnit)
                throw Error("UIA Range Start 移动不完整：" moved "/" lowUnit)
        }
        return range
    }

    ; Chromium/Electron 的 TextPatternRange.Select() 对退化 caret range 可能只移动
    ; 活动端而保留旧 anchor，DOM 选区仍是非空区间。先直接尝试；失败时选中相邻一个
    ; 字符并用一次方向键折叠，方向键由浏览器把选区折叠到对应边界。
    WaitSelectionRange(low, high, timeoutMs := 360, stableMs := 70) {
        deadline := A_TickCount + timeoutMs
        last := {start: -1, end: -1}
        while (A_TickCount <= deadline) {
            Sleep(35)
            try last := this.ReadSelection()
            catch
                continue
            exactCaret := low = high && last.start = low && last.end = low
            boundaryCaret := low = high && this.CaretMatchesLineBoundary(low, last)
            if (last.start = low && last.end = high || boundaryCaret) {
                if (stableMs <= 0)
                    return true
                Sleep(stableMs)
                try confirm := this.ReadSelection()
                catch
                    continue
                if (confirm.start = low && confirm.end = high
                    || (low = high && this.CaretMatchesLineBoundary(low, confirm)))
                    return true
                last := confirm
            }
        }
        this.Error := "UIA 选区回读不一致：目标=[" low "," high "]，实际=[" last.start "," last.end "]"
        return false
    }

    WaitCaret(position, timeoutMs := 360) => this.WaitSelectionRange(position, position, timeoutMs, 70)

    CaretMatchesLineBoundary(position, sel) {
        if (this.SnapshotText = "" || !IsObject(sel))
            return false
        if (Abs(sel.start - position) > 1 || Abs(sel.end - position) > 1)
            return false
        if (Abs(sel.end - sel.start) > 1)
            return false
        n := this.SnapshotLength
        if (position <= 0 || position >= n)
            return true
        before := SubStr(this.SnapshotText, position, 1)
        at := SubStr(this.SnapshotText, position + 1, 1)
        return before = "`n" || before = "`r" || at = "`n" || at = "`r"
    }

    CollapseAdjacent(position) {
        ; Chromium 在 LF/下一行首附近会把换行归并到相邻 Character unit，UIA 构造范围
        ; 与 DOM 折叠 caret 不一定是同一个 [pos,pos+1]。先尝试普通相邻字符折叠；失败后
        ; 用当前行 Home + 列偏移走浏览器原生键盘折叠，避免把非折叠选区留给下一次 motion。
        pos := Integer(position)
        adjacentOk := false
        if (pos < this.SnapshotLength) {
            try {
                probe := this.BuildUnitRange(pos, pos + 1)
                probe.Select()
                if (this.WaitSelectionRange(pos, pos + 1, 260, 40)) {
                    Send("{Left}")
                    adjacentOk := this.WaitCaret(pos, 300)
                }
            } catch {
                adjacentOk := false
            }
        } else if (pos > 0) {
            try {
                probe := this.BuildUnitRange(pos - 1, pos)
                probe.Select()
                if (this.WaitSelectionRange(pos - 1, pos, 260, 40)) {
                    Send("{Right}")
                    adjacentOk := this.WaitCaret(pos, 300)
                }
            } catch {
                adjacentOk := false
            }
        }

        if (adjacentOk)
            return true
        this.Error := ""
        return this.CollapseByLineKeyboard(pos)
    }

    CollapseByLineKeyboard(position) {
        pos := NativeSelection.ClampPosN(Integer(position), this.SnapshotLength)
        if (this.SnapshotText = "")
            return this.WaitCaret(pos, 220)

        line := NativeSelection.LineBoundsAt(pos, this.SnapshotText, this.SnapshotLength)
        column := Max(0, pos - line.start)
        Send("{Home}")
        Sleep(35)
        if (column > 0)
            Send("{Right " column "}")
        return this.WaitCaret(pos, 420)
    }

    SelectCaret(position) {
        if !this.EnsureFocus()
            return false
        pos := Integer(position)
        if !this.IsKnownOffset(pos) {
            this.Error := "caret 偏移不是已验证的 UIA Character 边界"
            return false
        }
        try {
            ; Chromium/Electron 对退化 TextPatternRange.Select() 的异步处理会保留旧
            ; anchor（只移动活动端）。直接选中相邻字符再用方向键折叠，DOM 行为稳定。
            if (InStr(this.FrameworkId, "Chrome") || InStr(this.FrameworkId, "Electron"))
                return this.CollapseAdjacent(pos)

            collapsed := this.BuildUnitRange(pos, pos)
            collapsed.Select()
            if (this.WaitCaret(pos, 220))
                return true
            return this.CollapseAdjacent(pos)
        } catch as err {
            this.Error := "UIA 设置 caret 失败：" err.Message
            return false
        }
    }

    RefreshDocument() {
        this.PendingTypedEnd := -1
        if !this.EnsureFocus()
            return false
        try {
            this.Element := UIA.GetFocusedElement()
            try this.FrameworkId := this.Element.FrameworkId
            this.Pattern := this.Element.TextPattern
            this.Document := this.Pattern.DocumentRange
            text := this.Document.GetText(-1)
            if !this.BuildCoordinateMap(text) {
                this.Error := "删除后重建 UIA 坐标映射失败：" this.MapError
                return false
            }
            return true
        } catch as err {
            this.Error := "刷新 UIA 文档失败：" err.Message
            return false
        }
    }

    ; T17：用合成 Unicode 键入（SendText，换行用 Enter）替换当前选区，不再临时改写
    ; 系统剪贴板：不产生 Win+V 剪贴板历史、不与外部复制竞争、无固定 Sleep 等待。
    ; 键入后轮询新建 DocumentRange 文本直到等于「快照 + 替换」的预期全文再返回。
    ReplaceText(text) {
        this.PendingTypedEnd := -1
        if !this.EnsureFocus()
            return false
        if !this.VerifySnapshot()
            return false
        if !IsObject(this.Pattern) {
            this.Error := "UIA TextPattern 不可用，无法键入文本"
            return false
        }
        try {
            ranges := this.Pattern.GetSelection()
            selection := ranges.Length >= 1 ? ranges[1] : 0
            if !IsObject(selection) {
                active := 0
                selection := this.Pattern.GetCaretRange(&active)
            }
            if !IsObject(selection)
                throw Error("GetSelection 未返回选区")
            selStart := this.OffsetForEndpoint(selection, UIA.TextPatternRangeEndpoint.Start)
            selEnd := this.OffsetForEndpoint(selection, UIA.TextPatternRangeEndpoint.End)
        } catch as err {
            this.Error := "UIA 键入前读取选区失败：" err.Message
            return false
        }
        if (selStart > selEnd)
            tmp := selStart, selStart := selEnd, selEnd := tmp
        normal := this.NormalizeTypedText(text)
        expected := SubStr(this.SnapshotText, 1, selStart) . normal . SubStr(this.SnapshotText, selEnd + 1)
        try this.SendTypedText(normal)
        catch as err {
            this.Error := "UIA 合成键入失败：" err.Message
            return false
        }
        ; 浏览器按帧提交输入：轮询新建 DocumentRange 的文本（缓存的 Document 旧范围在
        ; 编辑后可能读到截断文本），直到与预期全文一致。
        deadline := A_TickCount + 900
        lastText := this.SnapshotText
        loop {
            try current := this.Pattern.DocumentRange.GetText(-1)
            catch as readErr {
                lastText := "<读取异常：" readErr.Message ">"
                current := ""
            }
            if (current = expected) {
                this.SnapshotText := expected
                this.SnapshotLength := StrLen(expected)
                this.PendingTypedEnd := selStart + StrLen(normal)
                return true
            }
            if (current != "")
                lastText := current
            if (A_TickCount >= deadline)
                break
            Sleep(8)
        }
        this.Error := "UIA 键入后文档文本未确认提交；期望=[" StrReplace(expected, "`n", "<LF>")
            . "]，实际=[" StrReplace(lastText, "`n", "<LF>") "]"
        return false
    }

    ; 与 Win32 同一契约：写入前对比当前 UIA 文档全文与建模快照，不依赖长度。
    VerifySnapshot() {
        this.Error := ""
        if !this.EnsureFocus()
            return false
        try current := this.Pattern.DocumentRange.GetText(-1)
        catch as err {
            this.Error := "编辑前读取 UIA 文档失败：" err.Message
            return false
        }
        if (current != this.SnapshotText) {
            this.Error := "编辑前校验失败：Visual 期间 UIA 文档内容已变化；已拒绝在旧映射上继续写入"
                . "（快照 UTF-16=" this.SnapshotLength "，当前=" StrLen(current) "；同长度替换也会被检出）"
            return false
        }
        return true
    }

    WaitForDocumentText(expected, timeoutMs := 900) {
        deadline := A_TickCount + timeoutMs
        last := this.SnapshotText
        loop {
            try current := this.Pattern.DocumentRange.GetText(-1)
            catch as readErr {
                last := "<读取异常：" readErr.Message ">"
                current := ""
            }
            if (current = expected)
                return true
            if (current != "")
                last := current
            if (A_TickCount >= deadline)
                break
            Sleep(8)
        }
        this.LastText := last
        return false
    }

    SelectedOffsets() {
        ranges := this.Pattern.GetSelection()
        selection := ranges.Length >= 1 ? ranges[1] : 0
        if !IsObject(selection) {
            active := 0
            selection := this.Pattern.GetCaretRange(&active)
        }
        if !IsObject(selection)
            throw Error("GetSelection 未返回选区")
        start := this.OffsetForEndpoint(selection, UIA.TextPatternRangeEndpoint.Start)
        end := this.OffsetForEndpoint(selection, UIA.TextPatternRangeEndpoint.End)
        if (start > end)
            tmp := start, start := end, end := tmp
        return {start:start, end:end}
    }

    NormalizeTypedText(text) {
        s := StrReplace(StrReplace(String(text), "`r`n", "`n"), "`r", "`n")
        return s
    }

    ; 逐行发送：行间用 {Enter} 产生换行；段内 SendText 按字面发送（含 {}+^! 等特殊字符）。
    SendTypedText(normal) {
        parts := StrSplit(normal, "`n")
        for i, part in parts {
            if (i > 1)
                Send("{Enter}")
            if (part != "")
                SendText(part)
        }
    }

    ; 从 typedEnd（键入块末尾）向左按浏览器字素步数退回 steps 个按键位置到 pos：
    ; 代理对算一步（Chromium Left 按字素移动），其余 UTF-16 单元各算一步。
    CountLeftSteps(pos, typedEnd) {
        steps := 0
        i := pos + 1
        while (i <= typedEnd) {
            ch := SubStr(this.SnapshotText, i, 1)
            code := Ord(ch)
            if (code >= 0xD800 && code <= 0xDBFF && i < typedEnd) {
                lo := Ord(SubStr(this.SnapshotText, i + 1, 1))
                if (lo >= 0xDC00 && lo <= 0xDFFF) {
                    steps += 1
                    i += 2
                    continue
                }
            }
            steps += 1
            i += 1
        }
        return steps
    }

    SetCaret(position) {
        pos := Integer(position)
        typedEnd := this.PendingTypedEnd
        this.PendingTypedEnd := -1
        ; T17 快路径：刚键入完成后 caret 在 typedEnd，若目标在其左侧（linewise p 落首行
        ; 首非空白、charwise p 落在末字符 = 回退 1）且距离有限，直接方向键微调并按已知
        ; 新文本重建映射回读校验；免去 Sleep(70) + RefreshDocument + SelectCaret 折叠链。
        if (typedEnd >= 0 && pos >= 0 && pos <= typedEnd && typedEnd - pos <= 400) {
            fastOk := false
            try fastOk := this.MoveCaretLeftFromTypedEnd(pos, typedEnd)
            if (fastOk)
                return true
        }
        Sleep(70)
        if !this.RefreshDocument()
            return false
        return this.SelectCaret(pos)
    }

    MoveCaretLeftFromTypedEnd(pos, typedEnd) {
        if !this.EnsureFocus()
            return false
        steps := this.CountLeftSteps(pos, typedEnd)
        if (steps > 0)
            Send(steps = 1 ? "{Left}" : "{Left " steps "}")
        ; 用已知新全文重建 Character 坐标映射（与 DocumentRange 逐单元校验），再回读
        ; caret 确认；Chromium 刚处理完键入/方向键时 UIA 可能短暂抛 EVENT_E_ALL_SUBSCRIBERS_FAILED，
        ; 重建与回读都在短窗口内重试，仍失败则返回 false 回退到旧 SelectCaret 路径。
        deadline := A_TickCount + 260
        rebuilt := false
        loop {
            try {
                if this.BuildCoordinateMap(this.SnapshotText) {
                    rebuilt := true
                    break
                }
            } catch {
            }
            if (A_TickCount >= deadline)
                break
            Sleep(12)
        }
        if !rebuilt
            return false
        readDeadline := A_TickCount + 260
        loop {
            try {
                sel := this.ReadSelection()
                if (sel.start = pos && sel.end = pos)
                    return true
            } catch {
            }
            if (A_TickCount >= readDeadline)
                break
            Sleep(12)
        }
        return false
    }

    SetSelection(anchor, cursor) {
        this.Error := ""
        if !this.EnsureFocus()
            return false
        if !this.IsKnownOffset(anchor) || !this.IsKnownOffset(cursor) {
            this.Error := "目标偏移不是已验证的 UIA Character 边界"
            return false
        }
        if (anchor = cursor)
            return this.SelectCaret(anchor)
        try {
            range := this.Document.Clone()
            range.MoveEndpointByRange(UIA.TextPatternRangeEndpoint.Start, this.Document, UIA.TextPatternRangeEndpoint.Start)
            range.MoveEndpointByRange(UIA.TextPatternRangeEndpoint.End, this.Document, UIA.TextPatternRangeEndpoint.Start)
            low := Min(anchor,cursor), high := Max(anchor,cursor)
            ; Move End first, then Start. Moving Start beyond a collapsed End
            ; makes UIA advance End with it; moving End afterward would apply
            ; the lower offset twice and produce the wrong range.
            highUnit := this.UnitForOffset(high)
            if (highUnit > 0) {
                moved := range.MoveEndpointByUnit(UIA.TextPatternRangeEndpoint.End,
                    UIA.TextUnit.Character, highUnit)
                if (moved != highUnit)
                    throw Error("UIA Range End 移动不完整：" moved "/" highUnit)
            }
            lowUnit := this.UnitForOffset(low)
            if (lowUnit > 0) {
                moved := range.MoveEndpointByUnit(UIA.TextPatternRangeEndpoint.Start,
                    UIA.TextUnit.Character, lowUnit)
                if (moved != lowUnit)
                    throw Error("UIA Range Start 移动不完整：" moved "/" lowUnit)
            }
            targetText := range.GetText(-1)
            startEp := UIA.TextPatternRangeEndpoint.Start
            endEp := UIA.TextPatternRangeEndpoint.End

            range.Select()
            immediate := this.ReadNativeSelectionDiagnostic(range)
            delayed50 := "", delayed150 := ""
            if !this.DiagAcceptable(immediate, targetText) {
                Sleep(50)
                delayed50 := this.ReadNativeSelectionDiagnostic(range)
                if !this.DiagAcceptable(delayed50, targetText) {
                    Sleep(100)
                    delayed150 := this.ReadNativeSelectionDiagnostic(range)
                }
            }

            chosen := IsObject(delayed150) ? delayed150 : IsObject(delayed50) ? delayed50 : immediate
            ; 换行归并单元的端点与独立探测点比较可能差 ±1（同一断点两侧的原子归属差异）。
            ; 此时以回读文本是否与目标文本一致为准：文本一致才接受 ±1 端点偏差；文本不一致仍判失败。
            textOk := this.SameRangeText(chosen.text, targetText)
            if !this.DiagAcceptable(chosen, targetText) {
                this.Error := "UIA Select 后回读范围不一致；"
                    . this.BuildSelectDiag(range, low, high, lowUnit, highUnit, targetText
                        , immediate, delayed50, delayed150)
                return false
            }
            ; T16：原生端点在 Select 后与目标范围严格相等时，偏移必然就是 low/high，
            ; 不再做两次 O(log N) 探针映射；只有 ±1 容差路径才回退到偏移映射核对。
            offsetOk := chosen.startCmp == 0 && chosen.endCmp == 0
            if !offsetOk {
                try actual := {start:this.OffsetForEndpoint(chosen.range, startEp),
                    end:this.OffsetForEndpoint(chosen.range, endEp)}
                catch as mapErr {
                    this.Error := "UIA Select 后范围无法映射；"
                        . this.BuildSelectDiag(range, low, high, lowUnit, highUnit, targetText
                            , immediate, delayed50, delayed150)
                        . "；映射错误：" mapErr.Message
                    return false
                }
                offsetOk := actual.start = low && actual.end = high
                if !offsetOk && textOk
                    offsetOk := Abs(actual.start - low) <= 1 && Abs(actual.end - high) <= 1
                if !offsetOk {
                    this.Error := "UIA Select 原生范围相同但偏移映射不一致；目标偏移=["
                        low "," high "]，实际偏移=[" actual.start "," actual.end "]；"
                        . this.BuildSelectDiag(range, low, high, lowUnit, highUnit, targetText
                            , immediate, delayed50, delayed150)
                    return false
                }
            }
            return true
        } catch as err {
            this.Error := "UIA 设置选区失败：" err.Message
            return false
        }
    }

    ; T16：诊断字符串只在失败路径构造（Select 前独立探针与全文换行扫描都是 O(N) 级）。
    BuildSelectDiag(range, low, high, lowUnit, highUnit, targetText, immediate, delayed50, delayed150) {
        startEp := UIA.TextPatternRangeEndpoint.Start
        endEp := UIA.TextPatternRangeEndpoint.End
        ; Validate the pre-Select range against independently positioned
        ; document probes. These comparisons use native UIA endpoints.
        preLow := this.Document.Clone()
        preLow.MoveEndpointByRange(endEp, this.Document, startEp)
        if (lowUnit > 0)
            preLow.MoveEndpointByUnit(endEp, UIA.TextUnit.Character, lowUnit)
        preHigh := this.Document.Clone()
        preHigh.MoveEndpointByRange(endEp, this.Document, startEp)
        if (highUnit > 0)
            preHigh.MoveEndpointByUnit(endEp, UIA.TextUnit.Character, highUnit)
        preStartCmp := range.CompareEndpoints(startEp, preLow, endEp)
        preEndCmp := range.CompareEndpoints(endEp, preHigh, endEp)
        supported := this.Pattern.SupportedTextSelection
        lineBreaks := this.DescribeLineBreaks(this.Document.GetText(-1))
        diag := "SupportedTextSelection=" supported
            . " (None=0, Single=1, Multiple=2)"
            . "；目标 UTF-16 偏移=[" low "," high "]"
            . "，UIA Character unit=[" lowUnit "," highUnit "]"
            . "；文档换行位置=" lineBreaks
            . "；Select 前原生端点比较：Start=" preStartCmp "，End=" preEndCmp
            . "；目标文本=[" StrReplace(StrReplace(targetText, "`r", "<CR>"), "`n", "<LF>") "]"
            . "；立即回读：Start=" immediate.startCmp "，End=" immediate.endCmp
            . "，文本=[" StrReplace(StrReplace(immediate.text, "`r", "<CR>"), "`n", "<LF>") "]"
        if IsObject(delayed50)
            diag .= "；50ms 回读：Start=" delayed50.startCmp "，End=" delayed50.endCmp
                . "，文本=[" StrReplace(StrReplace(delayed50.text, "`r", "<CR>"), "`n", "<LF>") "]"
        if IsObject(delayed150)
            diag .= "；150ms 回读：Start=" delayed150.startCmp "，End=" delayed150.endCmp
                . "，文本=[" StrReplace(StrReplace(delayed150.text, "`r", "<CR>"), "`n", "<LF>") "]"
        return diag
    }

    Copy() {
        if !this.VerifySnapshot()
            return false
        if (NSFocus.Capture().hwnd != this.Hwnd)
            return false
        try currentElement := UIA.GetFocusedElement()
        catch
            return false
        if !UIA.CompareElements(currentElement, this.Element)
            return false
        Send("^c")
        return true
    }

    Cut() {
        if !this.VerifySnapshot()
            return false
        if (NSFocus.Capture().hwnd != this.Hwnd)
            return false
        try currentElement := UIA.GetFocusedElement()
        catch
            return false
        if !UIA.CompareElements(currentElement, this.Element)
            return false
        try sel := this.SelectedOffsets()
        catch as err {
            this.Error := "剪切前读取 UIA 选区失败：" err.Message
            return false
        }
        expected := SubStr(this.SnapshotText, 1, sel.start) . SubStr(this.SnapshotText, sel.end + 1)
        Send("^x")
        if !this.WaitForDocumentText(expected, 900) {
            this.Error := "UIA 剪切后文档内容与预期不符，未提交寄存器"
            return false
        }
        this.SnapshotText := expected
        this.SnapshotLength := StrLen(expected)
        return true
    }

    Delete() {
        if !this.VerifySnapshot()
            return false
        if (NSFocus.Capture().hwnd != this.Hwnd) {
            this.Error := "焦点已离开 UIA Visual 目标"
            return false
        }
        try currentElement := UIA.GetFocusedElement()
        catch {
            this.Error := "无法确认 UIA 焦点元素"
            return false
        }
        if !UIA.CompareElements(currentElement, this.Element) {
            this.Error := "UIA 焦点元素已变化"
            return false
        }
        try sel := this.SelectedOffsets()
        catch as err {
            this.Error := "删除前读取 UIA 选区失败：" err.Message
            return false
        }
        expected := SubStr(this.SnapshotText, 1, sel.start) . SubStr(this.SnapshotText, sel.end + 1)
        Send("{Delete}")
        if !this.WaitForDocumentText(expected, 900) {
            this.Error := "UIA 删除后文档内容与预期不符，未提交寄存器"
            return false
        }
        this.SnapshotText := expected
        this.SnapshotLength := StrLen(expected)
        return true
    }

    End() {
        this.Hwnd := 0, this.Pid := 0, this.Element := 0, this.Pattern := 0, this.Document := 0
        this.OffsetToUnit := 0, this.UnitToOffset := [], this.SnapshotLength := 0
        this.LazyMap := false, this.LazyPrefixCache := 0, this.LazyUnitCache := 0, this.LazyMaxUnits := 0
        this.SnapshotText := ""
    }
}
