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
            if result.drive_ready {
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
            set_selection:false, verify_selection:false, drive_ready:false, detail:detail}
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
        NativeSelection.Anchor := NativeSelection.Cursor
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
    SnapshotLength := 0

    static WM_GETTEXT := 0x000D
    static WM_GETTEXTLENGTH := 0x000E
    static EM_GETSEL := 0x00B0
    static EM_SETSEL := 0x00B1
    static EM_SCROLLCARET := 0x00B7
    static WM_COPY := 0x0301
    static WM_CUT := 0x0300
    static SMTO_ABORTIFHUNG := 0x0002

    static IsSupportedClass(cls) {
        switch cls {
            case "Edit":
                return true
            default:
                return false
        }
    }

    Probe(target, allowWrite := false) {
        result := NativeSelection.EmptyResult(this.Name, "")
        if !target.hwnd {
            result.detail := "没有可用的焦点 HWND"
            return result
        }
        if !NSProviderWin32.IsSupportedClass(target.class_name) {
            result.detected := InStr(target.class_name, "RichEdit") || InStr(target.class_name, "RICHEDIT")
            result.detail := result.detected
                ? "RichEdit 已识别；专用 EM_EXGETSEL/EM_EXSETSEL 跨进程封送尚未实现，禁止按 Edit 协议驱动"
                : "焦点类名不属于已实现的 Win32 Edit：" target.class_name
            return result
        }
        result.detected := true
        this.Hwnd := target.hwnd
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
        if allowWrite {
            try {
                if !this.SetRawSelection(this.Anchor, this.Cursor)
                    throw Error("EM_SETSEL 调用失败")
                result.set_selection := true
                after := this.ReadSelection()
                result.verify_selection := after.start = this.Anchor && after.end = this.Cursor
            } catch as err {
                result.detail := "设置/回读验证失败：" err.Message
            }
        } else {
            result.detail := "读接口通过；写入验证在显式诊断模式下执行"
        }
        result.drive_ready := result.detected && result.read_text && result.read_selection
            && result.set_selection && result.verify_selection
        if result.drive_ready
            result.detail := "读取、设置及回读验证通过；使用 UTF-16 快照偏移"
        else if result.detail = ""
            result.detail := "Win32 文本接口未通过完整读写验证"
        return result
    }

    Begin() {
        state := this.ReadState()
        return {hwnd:this.Hwnd, text:state.text, length:state.length,
            snapshot_length:state.snapshot_length, anchor:state.anchor, cursor:state.cursor}
    }

    ReadState() {
        if !this.Hwnd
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
            throw Error("EM_GETSEL 位置超出文本长度")
        return {text:txt, length:actualLen, snapshot_length:len, anchor:sel.start, cursor:sel.end}
    }

    ReadSelection() {
        pair := Buffer(8, 0)
        if !NSProviderWin32.SendOK(this.Hwnd, NSProviderWin32.EM_GETSEL, pair.Ptr, pair.Ptr+4)
            throw Error("EM_GETSEL 调用失败")
        return {start:NumGet(pair,0,"uint"), end:NumGet(pair,4,"uint")}
    }

    SetRawSelection(anchor, cursor) {
        return NSProviderWin32.SendOK(this.Hwnd, NSProviderWin32.EM_SETSEL, anchor, cursor)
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
            this.Error := "EM_SETSEL 设置选区失败"
            return false
        }
        try {
            actual := this.ReadSelection()
            if (actual.start != anchor || actual.end != cursor) {
                this.Error := "EM_SETSEL 回读结果与目标不一致"
                return false
            }
        } catch as err {
            this.Error := "EM_GETSEL 回读失败：" err.Message
            return false
        }
        NSProviderWin32.Send(this.Hwnd, NSProviderWin32.EM_SCROLLCARET)
        return true
    }

    Copy() => this.Hwnd && NSProviderWin32.SendOK(this.Hwnd, NSProviderWin32.WM_COPY)
    Cut() => this.Hwnd && NSProviderWin32.SendOK(this.Hwnd, NSProviderWin32.WM_CUT)
    End() => (this.Hwnd := 0, this.SnapshotLength := 0)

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

    Probe(target, allowWrite := false) {
        result := NativeSelection.EmptyResult(this.Name, "UIA TextPattern 不可用或尚未验证")
        try {
            element := UIA.GetFocusedElement()
            result.detected := true
            className := "", hwnd := 0
            try className := element.ClassName
            try hwnd := element.NativeWindowHandle
            result.detail := "UIA 焦点元素：" className "，NativeWindowHandle=" hwnd
            if !element.IsTextPatternAvailable {
                result.detail .= "；元素未暴露 TextPattern"
                return result
            }
            pattern := element.TextPattern
            doc := pattern.DocumentRange
            text := doc.GetText(-1)
            result.read_text := IsSet(text)
            ranges := pattern.GetSelection()
            if (ranges.Length < 1) {
                result.detail .= "；GetSelection 未返回插入点/选区"
                return result
            }
            selected := ranges[1]
            result.read_selection := true
            if allowWrite {
                ; Explicit diagnostic only. UIA Select may normalize selection
                ; direction/active-end even when the range boundaries are equal.
                selected.Select()
                result.set_selection := true
                afterRanges := pattern.GetSelection()
                if (afterRanges.Length >= 1) {
                    after := afterRanges[1]
                    startEqual := selected.CompareEndpoints(UIA.TextPatternRangeEndpoint.Start, after, UIA.TextPatternRangeEndpoint.Start) = 0
                    endEqual := selected.CompareEndpoints(UIA.TextPatternRangeEndpoint.End, after, UIA.TextPatternRangeEndpoint.End) = 0
                    result.verify_selection := startEqual && endEqual
                }
                result.detail .= result.verify_selection
                    ? "；显式写入及回读通过（UIA Select 可能规范化选区方向）"
                    : "；设置后回读不一致"
            } else {
                result.detail .= "；写入验证跳过（非侵入式探测）"
            }
            ; Do not drive Vim until UIA Character units are mapped and tested
            ; against the shared AHK snapshot coordinate model.
            result.drive_ready := false
            result.detail .= "；字符单位与 UTF-16 偏移映射未验证，暂不驱动 Visual"
        } catch as err {
            result.detail := "UIA 探测失败：" err.Message
        }
        return result
    }
}

class NSProviderIA2 {
    Name := "IAccessible2"
    Probe(target) => NativeSelection.EmptyResult(this.Name, "当前原型未接入 IA2 COM；不代表目标应用不支持 IA2")
}

class NSProviderBrowser {
    Name := "BrowserBridge"
    Probe(target) => NativeSelection.EmptyResult(this.Name, "浏览器扩展与 Native Messaging Host 尚未接入")
}
