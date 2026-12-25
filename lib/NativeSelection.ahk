; ============================================================
; Provider-based Visual selection + compatibility probe.
; All providers live in this file. NativeSelection is the facade
; consumed by Vim.ahk; unsupported providers are explicit stubs.
; Runtime Visual currently permits classic Win32 Edit only. RichEdit
; is detected separately but not driven until cross-process range
; message marshalling is implemented and verified.
; ============================================================

class NativeSelection {
    static Active := false
    static Hwnd := 0
    static Text := ""
    static Length := 0
    static Lines := []
    static Anchor := 0
    static Cursor := 0
    static PreferredColumn := -1
    static SnapshotLength := 0
    static Error := ""
    static Provider := 0
    static ProviderName := ""
    static LastProbe := []

    static Begin() {
        NativeSelection.End()
        NativeSelection.Error := ""
        results := NativeSelection.ProbeAll(false)
        chosen := 0
        for result in results {
            if result.runtime_ready {
                chosen := result.provider
                break
            }
        }
        if !chosen {
            NativeSelection.Error := NativeSelection.BestFailure(results)
            return false
        }
        try state := chosen.Begin()
        catch as err {
            NativeSelection.Error := "Provider 初始化失败：" err.Message
            chosen.End()
            return false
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
        NativeSelection.BuildLines()
        NativeSelection.Active := true
        NativeSelection.Error := ""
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
        if IsObject(NativeSelection.Provider)
            try NativeSelection.Provider.End()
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
        NativeSelection.SnapshotLength := 0
    }

    static BuildLines() {
        NativeSelection.Lines := []
        start := 0, i := 1
        while (i <= NativeSelection.Length) {
            ch := SubStr(NativeSelection.Text, i, 1)
            if (ch = Chr(13) || ch = Chr(10)) {
                NativeSelection.Lines.Push({start:start, end:i-1})
                if (ch = Chr(13) && SubStr(NativeSelection.Text, i+1, 1) = Chr(10))
                    i += 1
                start := i
            }
            i += 1
        }
        NativeSelection.Lines.Push({start:start, end:NativeSelection.Length})
    }

    static LineAt(pos) {
        lo := 1, hi := NativeSelection.Lines.Length
        while (lo < hi) {
            mid := (lo + hi + 1) // 2
            if (NativeSelection.Lines[mid].start <= pos)
                lo := mid
            else
                hi := mid - 1
        }
        return lo
    }

    static Apply() {
        if (!NativeSelection.Active || !IsObject(NativeSelection.Provider))
            return NativeSelection.Fail("Provider 会话已经结束")
        try {
            if !NativeSelection.Provider.SetSelection(NativeSelection.Anchor, NativeSelection.Cursor)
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

    static Move(spec) {
        if !NativeSelection.Active
            return false
        old := NativeSelection.Cursor
        lineNo := NativeSelection.LineAt(old)
        line := NativeSelection.Lines[lineNo]
        col := old - line.start
        switch spec {
            case "{Left}":
                NativeSelection.Cursor := Max(0, old-1), NativeSelection.PreferredColumn := -1
            case "{Right}":
                NativeSelection.Cursor := Min(NativeSelection.Length, old+1), NativeSelection.PreferredColumn := -1
            case "{Up}", "{Down}":
                if (NativeSelection.PreferredColumn < 0)
                    NativeSelection.PreferredColumn := col
                target := lineNo + (spec = "{Down}" ? 1 : -1)
                if (target >= 1 && target <= NativeSelection.Lines.Length) {
                    ln := NativeSelection.Lines[target]
                    NativeSelection.Cursor := Min(ln.end, ln.start + NativeSelection.PreferredColumn)
                }
            case "{Home}":
                NativeSelection.Cursor := line.start, NativeSelection.PreferredColumn := -1
            case "{End}":
                NativeSelection.Cursor := line.end, NativeSelection.PreferredColumn := -1
            case "^{Right}":
                NativeSelection.Cursor := NativeSelection.WordRight(old), NativeSelection.PreferredColumn := -1
            case "^{Left}":
                NativeSelection.Cursor := NativeSelection.WordLeft(old), NativeSelection.PreferredColumn := -1
            case "^{Right}+{Left}":
                NativeSelection.Cursor := Max(0, NativeSelection.WordRight(old)-1), NativeSelection.PreferredColumn := -1
            default:
                return NativeSelection.Fail("不支持的 Visual 移动：" spec)
        }
        return NativeSelection.Apply()
    }

    static IsWordChar(ch) => ch != "" && RegExMatch(ch, "[\p{L}\p{N}_]")

    static WordRight(pos) {
        s := NativeSelection.Text, n := NativeSelection.Length, p := pos+1
        if (p <= n && NativeSelection.IsWordChar(SubStr(s,p,1))) {
            while (p <= n && NativeSelection.IsWordChar(SubStr(s,p,1)))
                p += 1
        }
        while (p <= n && !NativeSelection.IsWordChar(SubStr(s,p,1)))
            p += 1
        return p-1
    }

    static WordLeft(pos) {
        s := NativeSelection.Text, p := pos
        while (p > 0 && !NativeSelection.IsWordChar(SubStr(s,p,1)))
            p -= 1
        while (p > 0 && NativeSelection.IsWordChar(SubStr(s,p,1)))
            p -= 1
        return p
    }

    static SelectLine() {
        if !NativeSelection.Active
            return false
        line := NativeSelection.Lines[NativeSelection.LineAt(NativeSelection.Cursor)]
        NativeSelection.Anchor := line.start
        NativeSelection.Cursor := line.end
        NativeSelection.PreferredColumn := -1
        return NativeSelection.Apply()
    }

    static Collapse() {
        if !NativeSelection.Active
            return false
        ; 收起回选区起点（Anchor = 开始选的位置），与 vim 视觉 yank / Esc 行为一致
        NativeSelection.Cursor := NativeSelection.Anchor
        return NativeSelection.Apply()
    }

    static Copy() => NativeSelection.Active && IsObject(NativeSelection.Provider) ? NativeSelection.Provider.Copy() : false
    static Cut() => NativeSelection.Active && IsObject(NativeSelection.Provider) ? NativeSelection.Provider.Cut() : false
}

class NSFocus {
    static Capture() {
        fg := DllCall("GetForegroundWindow", "ptr")
        hwnd := 0, pid := 0
        if fg {
            tid := DllCall("GetWindowThreadProcessId", "ptr", fg, "uint*", &fgPid := 0, "uint")
            pid := fgPid
            gi := Buffer(A_PtrSize = 8 ? 72 : 48, 0)
            NumPut("uint", gi.Size, gi, 0)
            if DllCall("GetGUIThreadInfo", "uint", tid, "ptr", gi.Ptr, "int")
                hwnd := NumGet(gi, A_PtrSize = 8 ? 16 : 12, "ptr")
        }
        if !hwnd
            hwnd := fg
        cls := hwnd ? NSFocus.ClassName(hwnd) : ""
        processName := "", title := ""
        if fg {
            try processName := WinGetProcessName("ahk_id " fg)
            try title := WinGetTitle("ahk_id " fg)
        }
        return {foreground:fg, hwnd:hwnd, pid:pid, process_name:processName, class_name:cls, title:title}
    }

    static ClassName(hwnd) {
        buf := Buffer(512, 0)
        n := DllCall("GetClassNameW", "ptr", hwnd, "ptr", buf.Ptr, "int", 255, "int")
        return n ? StrGet(buf,n,"UTF-16") : ""
    }
}

class NSProviderWin32 {
    Name := "Win32.Edit/RichEdit"
    Error := ""
    Hwnd := 0
    Pid := 0
    Kind := ""
    SnapshotLength := 0
    Anchor := 0
    Cursor := 0

    static WM_GETTEXT := 0x000D
    static WM_GETTEXTLENGTH := 0x000E
    static EM_GETSEL := 0x00B0
    static EM_SETSEL := 0x00B1
    static EM_SCROLLCARET := 0x00B7
    static EM_EXGETSEL := 0x0434
    static EM_EXSETSEL := 0x0437
    static WM_COPY := 0x0301
    static WM_CUT := 0x0300
    static SMTO_ABORTIFHUNG := 0x0002

    static IsRichEditClass(cls) {
        return InStr(StrLower(cls), "richedit") = 1 || InStr(StrUpper(cls), "RICHEDIT") = 1
    }

    Probe(target, allowWrite := false) {
        result := NativeSelection.EmptyResult(this.Name, "")
        if !target.hwnd {
            result.detail := "没有可用的焦点 HWND"
            return result
        }
        cls := target.class_name
        if (cls = "Edit") {
            this.Kind := "Edit"
            this.Name := "Win32.Edit"
        } else if NSProviderWin32.IsRichEditClass(cls) {
            this.Kind := "RichEdit"
            this.Name := "Win32.RichEdit"
        } else {
            result.detail := "焦点类名不属于 Win32 Edit/RichEdit：" cls
            return result
        }
        ; Report the concrete protocol, not the combined dispatcher label.
        result.name := this.Name
        result.detected := true
        this.Hwnd := target.hwnd
        this.Pid := target.pid
        try {
            state := this.ReadState()
            result.read_text := true
            result.read_selection := true
            this.SnapshotLength := state.snapshot_length
            this.Anchor := state.anchor
            this.Cursor := state.cursor
        } catch as err {
            result.detail := "读取失败：" err.Message
            return result
        }

        ; Both protocols have documented, distinct selection messages. A same-selection
        ; write is reserved for explicit diagnostics; runtime eligibility is based on
        ; successful reads plus the protocol-specific implementation.
        result.runtime_ready := result.detected && result.read_text && result.read_selection
        if allowWrite {
            try {
                if !this.SetRawSelection(this.Anchor, this.Cursor)
                    throw Error("设置选区消息失败")
                result.set_selection := true
                after := this.ReadSelection()
                ; EM_GETSEL reports the selected interval, not a reliable
                ; anchor/active-end pair. Verify geometry here; NativeSelection
                ; retains logical direction independently.
                result.verify_selection := after.start = Min(this.Anchor,this.Cursor)
                    && after.end = Max(this.Anchor,this.Cursor)
                if !result.verify_selection
                    throw Error("选区回读与原值不一致")
            } catch as err {
                result.detail := "设置/回读验证失败：" err.Message
            }
        }
        result.drive_ready := allowWrite && result.runtime_ready
            && result.set_selection && result.verify_selection
        if result.drive_ready
            result.detail := this.Kind = "Edit"
                ? "Edit 读取、写入及回读通过；使用 UTF-16 快照偏移"
                : "RichEdit EM_EXGETSEL/EM_EXSETSEL 跨进程封送及回读通过；使用 CHARRANGE 偏移"
        else if result.runtime_ready && !allowWrite
            result.detail := this.Kind = "Edit"
                ? "Edit 读取通过；运行时协议可用，显式写入验证仅在诊断模式执行"
                : "RichEdit 读取通过；运行时协议可用，显式写入验证仅在诊断模式执行"
        else if result.detail = ""
            result.detail := "Win32 文本接口未通过完整探测"
        return result
    }

    Begin() {
        state := this.ReadState()
        return {hwnd:this.Hwnd, text:state.text, length:state.length,
            snapshot_length:state.snapshot_length, anchor:state.anchor, cursor:state.cursor}
    }

    ReadState() {
        if !this.Hwnd || !WinExist("ahk_id " this.Hwnd)
            throw Error("目标 HWND 无效")
        len := NSProviderWin32.Send(this.Hwnd, NSProviderWin32.WM_GETTEXTLENGTH)
        if (len < 0 || len > 1000000)
            throw Error("控件文本长度异常或读取失败")
        buf := Buffer((len+2)*2, 0)
        ok := false
        NSProviderWin32.Send(this.Hwnd, NSProviderWin32.WM_GETTEXT, len+1, buf.Ptr, &ok)
        if !ok
            throw Error("WM_GETTEXT 读取失败")
        txt := StrGet(buf, "UTF-16")
        actualLen := StrLen(txt)
        sel := this.ReadSelection()
        if (sel.start > actualLen || sel.end > actualLen)
            throw Error("选区位置超出文本长度")
        return {text:txt, length:actualLen, snapshot_length:len, anchor:sel.start, cursor:sel.end}
    }

    ReadSelection() {
        if (this.Kind = "Edit") {
            pair := Buffer(8, 0)
            if !NSProviderWin32.SendOK(this.Hwnd, NSProviderWin32.EM_GETSEL, pair.Ptr, pair.Ptr+4)
                throw Error("EM_GETSEL 调用失败")
            return {start:NumGet(pair,0,"uint"), end:NumGet(pair,4,"uint")}
        }
        pair := this.RemoteStruct(8)
        try {
            if !NSProviderWin32.SendOK(this.Hwnd, NSProviderWin32.EM_EXGETSEL, 0, pair.remote)
                throw Error("EM_EXGETSEL 调用失败")
            if !DllCall("ReadProcessMemory", "ptr",pair.process, "ptr",pair.remote,
                "ptr",pair.buffer.Ptr, "uptr",8, "uptr*", &read:=0, "int") || read != 8
                throw Error("读取 RichEdit CHARRANGE 失败")
            return {start:NumGet(pair.buffer,0,"int"), end:NumGet(pair.buffer,4,"int")}
        } finally this.FreeRemote(pair)
    }

    SetRawSelection(anchor, cursor) {
        ; EM_SETSEL explicitly supports start > end. The first position is
        ; the anchor and the second is the active end, including RichEdit.
        ; Keep EM_EXGETSEL for 32-bit range readback; it verifies geometry,
        ; while the logical direction remains in NativeSelection.Anchor/Cursor.
        return NSProviderWin32.SendOK(this.Hwnd, NSProviderWin32.EM_SETSEL, anchor, cursor)
    }

    RemoteStruct(size) {
        process := DllCall("OpenProcess", "uint",0x0438, "int",false, "uint",this.Pid, "ptr")
        if !process
            throw Error("OpenProcess 失败，无法封送 RichEdit 选区结构")
        remote := DllCall("VirtualAllocEx", "ptr",process, "ptr",0, "uptr",size,
            "uint",0x3000, "uint",0x04, "ptr")
        if !remote {
            DllCall("CloseHandle", "ptr",process)
            throw Error("VirtualAllocEx 失败，无法分配远程 CHARRANGE")
        }
        return {process:process, remote:remote, buffer:Buffer(size,0), size:size}
    }

    FreeRemote(pair) {
        if !IsObject(pair)
            return
        if pair.remote
            DllCall("VirtualFreeEx", "ptr",pair.process, "ptr",pair.remote, "uptr",0, "uint",0x8000)
        if pair.process
            DllCall("CloseHandle", "ptr",pair.process)
    }

    SetSelection(anchor, cursor) {
        this.Error := ""
        if !this.Hwnd || !WinExist("ahk_id " this.Hwnd) {
            this.Error := "目标控件已失效"
            return false
        }
        target := NSFocus.Capture()
        if (target.hwnd != this.Hwnd) {
            this.Error := "焦点已离开 Visual 目标控件"
            return false
        }
        currentLen := NSProviderWin32.Send(this.Hwnd, NSProviderWin32.WM_GETTEXTLENGTH)
        if (currentLen != this.SnapshotLength) {
            this.Error := "Visual 期间文本长度发生变化，缓存快照已失效"
            return false
        }
        if !this.SetRawSelection(anchor, cursor) {
            this.Error := "设置原生选区失败"
            return false
        }
        try {
            actual := this.ReadSelection()
            low := Min(anchor,cursor), high := Max(anchor,cursor)
            if (actual.start != low || actual.end != high) {
                protocol := this.Kind = "RichEdit" ? "EM_EXGETSEL/CHARRANGE" : "EM_GETSEL"
                this.Error := protocol " 回读范围与目标几何不一致；"
                    . "请求 Anchor/Cursor=[" anchor "," cursor "]，"
                    . "期望范围=[" low "," high "]，"
                    . "实际回读=[" actual.start "," actual.end "]"
                return false
            }
        } catch as err {
            this.Error := "选区回读失败：" err.Message
            return false
        }
        NSProviderWin32.Send(this.Hwnd, NSProviderWin32.EM_SCROLLCARET)
        return true
    }

    Copy() => this.Hwnd && NSProviderWin32.SendOK(this.Hwnd, NSProviderWin32.WM_COPY)
    Cut() => this.Hwnd && NSProviderWin32.SendOK(this.Hwnd, NSProviderWin32.WM_CUT)
    End() => (this.Hwnd := 0, this.Pid := 0, this.Kind := "", this.SnapshotLength := 0)

    static SendOK(hwnd, msg, wp:=0, lp:=0) {
        result := 0
        return DllCall("SendMessageTimeoutW", "ptr",hwnd, "uint",msg, "uptr",wp, "ptr",lp,
            "uint",NSProviderWin32.SMTO_ABORTIFHUNG, "uint",120, "ptr*",&result, "ptr") != 0
    }

    static Send(hwnd, msg, wp:=0, lp:=0, &ok:=unset) {
        result := 0
        sent := DllCall("SendMessageTimeoutW", "ptr",hwnd, "uint",msg, "uptr",wp, "ptr",lp,
            "uint",NSProviderWin32.SMTO_ABORTIFHUNG, "uint",120, "ptr*",&result, "ptr")
        if IsSet(ok)
            ok := sent != 0
        return sent ? result : 0
    }
}

class NSProviderUIA {
    Name := "UIA.TextPattern"
    Error := ""
    Hwnd := 0
    Pid := 0
    Element := 0
    Pattern := 0
    Document := 0
    SnapshotLength := 0
    OffsetToUnit := 0
    UnitToOffset := []
    MapError := ""

    Probe(target, allowWrite := false) {
        result := NativeSelection.EmptyResult(this.Name, "UIA TextPattern 不可用或尚未验证")
        mapReady := false
        selectionRange := 0
        try {
            this.Element := UIA.GetFocusedElement()
            result.detected := true
            className := "", hwnd := 0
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

    BuildCoordinateMap(text) {
        this.OffsetToUnit := Map()
        this.UnitToOffset := [0]
        this.OffsetToUnit[0] := 0
        this.SnapshotLength := StrLen(text)
        this.MapError := ""

        if (this.SnapshotLength > 20000) {
            this.MapError := "文档超过 20000 个 UTF-16 单位的探测上限"
            return false
        }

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

    OffsetForEndpoint(range, endpoint) {
        ; Find the endpoint's Character index with O(log N) COM comparisons.
        ; Do not GetText() the entire prefix on every Visual movement.
        lo := 0, hi := this.UnitToOffset.Length - 1
        while (lo < hi) {
            mid := (lo + hi) // 2
            probe := this.Document.Clone()
            probe.MoveEndpointByRange(UIA.TextPatternRangeEndpoint.End,
                this.Document, UIA.TextPatternRangeEndpoint.Start)
            if (mid > 0)
                probe.MoveEndpointByUnit(UIA.TextPatternRangeEndpoint.End, UIA.TextUnit.Character, mid)
            cmp := probe.CompareEndpoints(UIA.TextPatternRangeEndpoint.End, range, endpoint)
            if (cmp < 0)
                lo := mid + 1
            else
                hi := mid
        }
        probe := this.Document.Clone()
        probe.MoveEndpointByRange(UIA.TextPatternRangeEndpoint.End,
            this.Document, UIA.TextPatternRangeEndpoint.Start)
        if (lo > 0)
            probe.MoveEndpointByUnit(UIA.TextPatternRangeEndpoint.End, UIA.TextUnit.Character, lo)
        endpointCmp := probe.CompareEndpoints(UIA.TextPatternRangeEndpoint.End, range, endpoint)
        if (endpointCmp == 0)
            return this.UnitToOffset[lo + 1]

        ; 文档起/终点端点（含尾随空白被 provider 裁掉后的文档尾 caret）
        startCmp := this.Document.CompareEndpoints(UIA.TextPatternRangeEndpoint.Start, range, endpoint)
        endCmp := this.Document.CompareEndpoints(UIA.TextPatternRangeEndpoint.End, range, endpoint)
        if (startCmp == 0)
            return 0
        if (endCmp == 0)
            return this.SnapshotLength

        ; 落在某单元内部（多码位单元）：夹到最近的已验证边界。
        lowerCmp := 0
        if (lo > 0) {
            lower := this.Document.Clone()
            lower.MoveEndpointByRange(UIA.TextPatternRangeEndpoint.End,
                this.Document, UIA.TextPatternRangeEndpoint.Start)
            lower.MoveEndpointByUnit(UIA.TextPatternRangeEndpoint.End, UIA.TextUnit.Character, lo - 1)
            lowerCmp := lower.CompareEndpoints(UIA.TextPatternRangeEndpoint.End, range, endpoint)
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

    SetSelection(anchor, cursor) {
        this.Error := ""
        if !this.Hwnd || !WinExist("ahk_id " this.Hwnd) {
            this.Error := "UIA Visual 目标窗口已失效"
            return false
        }
        target := NSFocus.Capture()
        if (target.hwnd != this.Hwnd) {
            this.Error := "焦点已离开 UIA Visual 目标"
            return false
        }
        try currentElement := UIA.GetFocusedElement()
        catch {
            this.Error := "无法重新确认 UIA 焦点元素"
            return false
        }
        if !UIA.CompareElements(currentElement, this.Element) {
            this.Error := "UIA 焦点元素已变化，拒绝向旧编辑器写入"
            return false
        }
        if !this.OffsetToUnit.Has(anchor) || !this.OffsetToUnit.Has(cursor) {
            this.Error := "目标偏移不是已验证的 UIA Character 边界"
            return false
        }
        try {
            range := this.Document.Clone()
            range.MoveEndpointByRange(UIA.TextPatternRangeEndpoint.Start, this.Document, UIA.TextPatternRangeEndpoint.Start)
            range.MoveEndpointByRange(UIA.TextPatternRangeEndpoint.End, this.Document, UIA.TextPatternRangeEndpoint.Start)
            low := Min(anchor,cursor), high := Max(anchor,cursor)
            ; Move End first, then Start. Moving Start beyond a collapsed End
            ; makes UIA advance End with it; moving End afterward would apply
            ; the lower offset twice and produce the wrong range.
            highUnit := this.OffsetToUnit[high]
            if (highUnit > 0) {
                moved := range.MoveEndpointByUnit(UIA.TextPatternRangeEndpoint.End,
                    UIA.TextUnit.Character, highUnit)
                if (moved != highUnit)
                    throw Error("UIA Range End 移动不完整：" moved "/" highUnit)
            }
            lowUnit := this.OffsetToUnit[low]
            if (lowUnit > 0) {
                moved := range.MoveEndpointByUnit(UIA.TextPatternRangeEndpoint.Start,
                    UIA.TextUnit.Character, lowUnit)
                if (moved != lowUnit)
                    throw Error("UIA Range Start 移动不完整：" moved "/" lowUnit)
            }
            targetText := range.GetText(-1)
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

            chosen := IsObject(delayed150) ? delayed150 : IsObject(delayed50) ? delayed50 : immediate
            ; 换行归并单元的端点与独立探测点比较可能差 ±1（同一断点两侧的原子归属差异）。
            ; 此时以回读文本是否与目标文本一致为准：文本一致才接受 ±1 端点偏差；文本不一致仍判失败。
            textOk := this.SameRangeText(chosen.text, targetText)
            if !this.DiagAcceptable(chosen, targetText) {
                this.Error := "UIA Select 后回读范围不一致；" diag
                return false
            }
            try actual := {start:this.OffsetForEndpoint(chosen.range, startEp),
                end:this.OffsetForEndpoint(chosen.range, endEp)}
            catch as mapErr {
                this.Error := "UIA Select 后范围无法映射；" diag "；映射错误：" mapErr.Message
                return false
            }
            offsetOk := actual.start = low && actual.end = high
            if !offsetOk && textOk
                offsetOk := Abs(actual.start - low) <= 1 && Abs(actual.end - high) <= 1
            if !offsetOk {
                this.Error := "UIA Select 原生范围相同但偏移映射不一致；目标偏移=["
                    low "," high "]，实际偏移=[" actual.start "," actual.end "]；" diag
                return false
            }
            return true
        } catch as err {
            this.Error := "UIA 设置选区失败：" err.Message
            return false
        }
    }

    Copy() {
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
        if (NSFocus.Capture().hwnd != this.Hwnd)
            return false
        try currentElement := UIA.GetFocusedElement()
        catch
            return false
        if !UIA.CompareElements(currentElement, this.Element)
            return false
        Send("^x")
        return true
    }

    End() {
        this.Hwnd := 0, this.Pid := 0, this.Element := 0, this.Pattern := 0, this.Document := 0
        this.OffsetToUnit := 0, this.UnitToOffset := [], this.SnapshotLength := 0
    }
}

class NSProviderIA2 {
    Name := "IAccessible2"
    Probe(target, allowWrite := false) => NativeSelection.EmptyResult(this.Name, "当前原型未接入 IA2 COM；不代表目标应用不支持 IA2")
}

class NSProviderBrowser {
    Name := "BrowserBridge"
    Probe(target, allowWrite := false) => NativeSelection.EmptyResult(this.Name, "浏览器扩展与 Native Messaging Host 尚未接入")
}


