class NSProviderWin32 {
    Name := "Win32.Edit/RichEdit"
    Error := ""
    Hwnd := 0
    Pid := 0
    Kind := ""
    SnapshotLength := 0
    CachedText := ""
    Anchor := 0
    Cursor := 0

    static WM_GETTEXT := 0x000D
    static WM_GETTEXTLENGTH := 0x000E
    static EM_GETSEL := 0x00B0
    static EM_SETSEL := 0x00B1
    static EM_SCROLLCARET := 0x00B7
    static EM_REPLACESEL := 0x00C2
    static EM_EXGETSEL := 0x0434
    static EM_EXSETSEL := 0x0437
    static WM_COPY := 0x0301
    static WM_CUT := 0x0300
    static WM_CLEAR := 0x0303
    static SMTO_ABORTIFHUNG := 0x0002

    static IsRichEditClass(cls) {
        return InStr(StrLower(cls), "richedit") = 1 || InStr(StrUpper(cls), "RICHEDIT") = 1
    }

    ; RichEdit 的 CHARRANGE/EM_SETSEL 坐标把一个段落换行计为一个字符，而
    ; WM_GETTEXT 对调用方返回 CRLF（两个 UTF-16 单位）。Vim 行模型统一使用
    ; WM_GETTEXT 文本和 gap，因此在 provider 边界做双向换算。
    static RichNativeToSelectionPos(pos, text) {
        nativePos := NSProviderWin32.ClampTextPos(pos, StrLen(text))
        extra := 0
        searchPos := 1
        while (found := RegExMatch(text, "\r\n", , searchPos)) {
            crZero := found - 1
            if (nativePos > crZero + 1)
                extra += 1
            searchPos := found + 2
        }
        return nativePos - extra
    }

    static RichSelectionToNativePos(pos, text) {
        richPos := NSProviderWin32.ClampTextPos(pos, StrLen(text))
        extra := 0
        pairIndex := 0
        searchPos := 1
        while (found := RegExMatch(text, "\r\n", , searchPos)) {
            crZero := found - 1
            richCrPos := crZero - pairIndex
            if (richPos > richCrPos)
                extra += 1
            pairIndex += 1
            searchPos := found + 2
        }
        return richPos + extra
    }

    static ClampTextPos(pos, length) {
        if (!IsNumber(pos))
            return 0
        return Max(0, Min(Integer(pos), Integer(length)))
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

    ReadWindowText() {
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
        return StrGet(buf, "UTF-16")
    }

    ReadState() {
        txt := this.ReadWindowText()
        actualLen := StrLen(txt)
        this.CachedText := txt
        sel := this.ReadSelection(txt)
        if (sel.start > actualLen || sel.end > actualLen)
            throw Error("选区位置超出文本长度")
        return {text:txt, length:actualLen, snapshot_length:actualLen, anchor:sel.start, cursor:sel.end}
    }

    ReadSelection(text := "") {
        if (this.Kind = "Edit") {
            pair := Buffer(8, 0)
            if !NSProviderWin32.SendOK(this.Hwnd, NSProviderWin32.EM_GETSEL, pair.Ptr, pair.Ptr+4)
                throw Error("EM_GETSEL 调用失败")
            return {start:NumGet(pair,0,"uint"), end:NumGet(pair,4,"uint")}
        }
        if (text = "")
            text := this.ReadWindowText()
        pair := this.RemoteStruct(8)
        try {
            if !NSProviderWin32.SendOK(this.Hwnd, NSProviderWin32.EM_EXGETSEL, 0, pair.remote)
                throw Error("EM_EXGETSEL 调用失败")
            if !DllCall("ReadProcessMemory", "ptr",pair.process, "ptr",pair.remote,
                "ptr",pair.buffer.Ptr, "uptr",8, "uptr*", &read:=0, "int") || read != 8
                throw Error("读取 RichEdit CHARRANGE 失败")
            rawStart := NumGet(pair.buffer,0,"int")
            rawEnd := NumGet(pair.buffer,4,"int")
            return {
                start: NSProviderWin32.RichSelectionToNativePos(rawStart, text),
                end: NSProviderWin32.RichSelectionToNativePos(rawEnd, text)
            }
        } finally this.FreeRemote(pair)
    }

    SetRawSelection(anchor, cursor, text := "") {
        ; EM_SETSEL explicitly supports start > end. The first position is
        ; the anchor and the second is the active end, including RichEdit.
        ; Keep EM_EXGETSEL for 32-bit range readback; it verifies geometry,
        ; while the logical direction remains in NativeSelection.Anchor/Cursor.
        nativeAnchor := Integer(anchor)
        nativeCursor := Integer(cursor)
        if (this.Kind = "RichEdit") {
            if (text = "")
                text := this.CachedText != "" ? this.CachedText : this.ReadWindowText()
            nativeAnchor := NSProviderWin32.RichNativeToSelectionPos(nativeAnchor, text)
            nativeCursor := NSProviderWin32.RichNativeToSelectionPos(nativeCursor, text)
        }
        return NSProviderWin32.SendOK(this.Hwnd, NSProviderWin32.EM_SETSEL
            , nativeAnchor, nativeCursor)
    }

    ; 删除后文本长度已经变化，不能走 SetSelection() 的旧 SnapshotLength 校验；
    ; 这里只确认仍是同一焦点控件并直接设置折叠 caret。
    SetCaret(position) {
        if (!this.Hwnd || !WinExist("ahk_id " this.Hwnd))
            return false
        target := NSFocus.Capture()
        if (target.hwnd != this.Hwnd)
            return false
        currentText := this.ReadWindowText()
        if (!this.SetRawSelection(position, position, currentText))
            return false
        try NSProviderWin32.SendOK(this.Hwnd, 0x00B7) ; EM_SCROLLCARET
        return true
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

    ; 1B：在真正改动文本前确认窗口仍是同一焦点控件，且全文与进入 Visual 时的快照一致。
    ; 不能只看长度：同长度的外部替换会让后续偏移落在完全不同的文字上。
    VerifySnapshot() {
        this.Error := ""
        if (!this.Hwnd || !WinExist("ahk_id " this.Hwnd)) {
            this.Error := "编辑前校验失败：目标控件已失效"
            return false
        }
        target := NSFocus.Capture()
        if (target.hwnd != this.Hwnd) {
            this.Error := "编辑前校验失败：焦点已离开 Visual 目标控件"
            return false
        }
        try txt := this.ReadWindowText()
        catch as err {
            this.Error := "编辑前读取文档失败：" err.Message
            return false
        }
        if (txt != this.CachedText) {
            this.Error := "编辑前校验失败：Visual 期间文档内容已变化；已拒绝在旧快照上继续写入"
                . "（快照 UTF-16=" this.SnapshotLength "，当前=" StrLen(txt) "；同长度替换也会被检出）"
            return false
        }
        return true
    }

    ; 写入后按预期全文确认提交，而不是只相信 SendMessage 返回成功。
    WaitForWindowText(expected, timeoutMs := 400) {
        deadline := A_TickCount + timeoutMs
        last := ""
        loop {
            try last := this.ReadWindowText()
            catch as err {
                last := "<读取异常：" err.Message ">"
            }
            if (last = expected)
                return true
            if (A_TickCount >= deadline)
                break
            Sleep(8)
        }
        this.LastText := last
        return false
    }

    CommitEditedText(expected) {
        this.CachedText := expected
        this.SnapshotLength := StrLen(expected)
    }

    Copy() {
        if !this.VerifySnapshot()
            return false
        return this.Hwnd && NSProviderWin32.SendOK(this.Hwnd, NSProviderWin32.WM_COPY)
    }

    Cut() {
        if !this.VerifySnapshot()
            return false
        try sel := this.ReadSelection()
        catch as err {
            this.Error := "剪切前读取选区失败：" err.Message
            return false
        }
        low := Min(sel.start, sel.end), high := Max(sel.start, sel.end)
        expected := SubStr(this.CachedText, 1, low) . SubStr(this.CachedText, high + 1)
        if !NSProviderWin32.SendOK(this.Hwnd, NSProviderWin32.WM_CUT) {
            this.Error := "WM_CUT 调用失败"
            return false
        }
        if !this.WaitForWindowText(expected, 400) {
            this.Error := "剪切后文档内容与预期不符，未提交寄存器"
            return false
        }
        this.CommitEditedText(expected)
        return true
    }

    ; WM_CLEAR 删除当前选区但不写剪贴板，等价于按 Delete。
    Delete() {
        if !this.VerifySnapshot()
            return false
        try sel := this.ReadSelection()
        catch as err {
            this.Error := "删除前读取选区失败：" err.Message
            return false
        }
        low := Min(sel.start, sel.end), high := Max(sel.start, sel.end)
        expected := SubStr(this.CachedText, 1, low) . SubStr(this.CachedText, high + 1)
        if !NSProviderWin32.SendOK(this.Hwnd, NSProviderWin32.WM_CLEAR) {
            this.Error := "WM_CLEAR 调用失败"
            return false
        }
        if !this.WaitForWindowText(expected, 400) {
            this.Error := "删除后文档内容与预期不符，未提交寄存器"
            return false
        }
        this.CommitEditedText(expected)
        return true
    }

    ; EM_REPLACESEL 替换当前选区；可撤销参数为 TRUE，使一次 p/P 插入形成一个编辑动作。
    ReplaceText(text) {
        if !this.VerifySnapshot()
            return false
        try sel := this.ReadSelection()
        catch as err {
            this.Error := "替换前读取选区失败：" err.Message
            return false
        }
        low := Min(sel.start, sel.end), high := Max(sel.start, sel.end)
        expected := SubStr(this.CachedText, 1, low) . text . SubStr(this.CachedText, high + 1)
        if !NSProviderWin32.SendOK(this.Hwnd, NSProviderWin32.EM_REPLACESEL, 1, StrPtr(text)) {
            this.Error := "EM_REPLACESEL 调用失败"
            return false
        }
        if !this.WaitForWindowText(expected, 400) {
            this.Error := "替换后文档内容与预期不符"
            return false
        }
        this.CommitEditedText(expected)
        return true
    }

    End() => (this.Hwnd := 0, this.Pid := 0, this.Kind := "", this.SnapshotLength := 0
        , this.CachedText := "", this.LastText := "")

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


