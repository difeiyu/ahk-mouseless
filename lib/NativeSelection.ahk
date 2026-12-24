; ============================================================
; lib/NativeSelection.ahk
; Native Visual selection for standard Win32 Edit controls.
;
; Scope: classic EDIT controls only. RichEdit, browser editors and
; owner-drawn controls are intentionally rejected.
; Text is snapshotted once on Begin(); navigation uses that snapshot
; and emits EM_SETSEL only. No Send("+...") and no per-key Sleep.
; ============================================================

class NativeSelection {
    static Active := false
    static Hwnd := 0
    static Text := ""
    static Length := 0
    static Lines := []             ; {start, end}; offsets are UTF-16 units
    static Anchor := 0
    static Cursor := 0
    static PreferredColumn := -1
    static SnapshotLength := 0
    static Error := ""

    static WM_GETTEXT := 0x000D
    static WM_GETTEXTLENGTH := 0x000E
    static EM_SETSEL := 0x00B1
    static EM_SCROLLCARET := 0x00B7
    static WM_COPY := 0x0301
    static WM_CUT := 0x0300
    static SMTO_ABORTIFHUNG := 0x0002

    static Begin() {
        NativeSelection.End()
        hwnd := NativeSelection.FocusedWindow()
        if (!hwnd) {
            NativeSelection.Error := "未找到前台焦点控件"
            return false
        }
        cls := NativeSelection.ClassName(hwnd)
        if (cls != "Edit") {
            NativeSelection.Error := "当前控件不是标准 Win32 Edit（检测到 " cls "）"
            return false
        }

        len := NativeSelection.Send(hwnd, NativeSelection.WM_GETTEXTLENGTH, 0, 0)
        if (len < 0 || len > 1000000) {
            NativeSelection.Error := "控件文本长度异常或读取失败"
            return false
        }

        ; WM_GETTEXT 属于系统封送消息；缓冲区由系统复制到目标进程。
        buf := Buffer((len + 2) * 2, 0)
        ok := false
        NativeSelection.Send(hwnd, NativeSelection.WM_GETTEXT, len + 1, buf.Ptr, &ok)
        if (!ok) {
            NativeSelection.Error := "读取 Edit 文本失败"
            return false
        }
        txt := StrGet(buf, "UTF-16")
        actualLen := StrLen(txt)

        ; EM_GETSEL (0x00B0) 位于 WM_USER 以下，系统消息封送会处理
        ; 这两个 DWORD 输出指针，因此这里传本进程 Buffer 指针即可。
        pair := Buffer(8, 0)
        if (!NativeSelection.SendOK(hwnd, 0x00B0, pair.Ptr, pair.Ptr + 4)) {
            NativeSelection.Error := "读取当前选区失败"
            return false
        }
        a := NumGet(pair, 0, "uint")
        c := NumGet(pair, 4, "uint")
        if (a != c) {
            NativeSelection.Error := "进入 Visual 前请先取消控件中已有的文本选区"
            return false
        }

        NativeSelection.Hwnd := hwnd
        NativeSelection.Text := txt
        NativeSelection.Length := actualLen
        NativeSelection.SnapshotLength := len
        NativeSelection.Anchor := Min(a, actualLen)
        NativeSelection.Cursor := Min(c, actualLen)
        NativeSelection.PreferredColumn := -1
        NativeSelection.BuildLines()
        NativeSelection.Active := true
        NativeSelection.Error := ""
        return true
    }

    static End() {
        NativeSelection.Active := false
        NativeSelection.Hwnd := 0
        NativeSelection.Text := ""
        NativeSelection.Length := 0
        NativeSelection.Lines := []
        NativeSelection.Anchor := 0
        NativeSelection.Cursor := 0
        NativeSelection.PreferredColumn := -1
    }

    static FocusedWindow() {
        fg := DllCall("GetForegroundWindow", "ptr")
        if (!fg)
            return 0
        tid := DllCall("GetWindowThreadProcessId", "ptr", fg, "ptr", 0, "uint")
        ; GUITHREADINFO: cbSize, flags, hwndActive, hwndFocus, ...
        gi := Buffer(A_PtrSize = 8 ? 72 : 48, 0)
        NumPut("uint", gi.Size, gi, 0)
        if (!DllCall("GetGUIThreadInfo", "uint", tid, "ptr", gi.Ptr, "int"))
            return 0
        focus := NumGet(gi, A_PtrSize = 8 ? 16 : 12, "ptr")
        return focus
    }

    static ClassName(hwnd) {
        b := Buffer(512, 0)
        n := DllCall("GetClassNameW", "ptr", hwnd, "ptr", b.Ptr, "int", 255, "int")
        return n ? StrGet(b, n, "UTF-16") : ""
    }

    static SendOK(hwnd, msg, wp := 0, lp := 0) {
        result := 0
        return DllCall("SendMessageTimeoutW", "ptr", hwnd, "uint", msg, "uptr", wp, "ptr", lp
                     , "uint", NativeSelection.SMTO_ABORTIFHUNG, "uint", 120
                     , "ptr*", &result, "ptr") != 0
    }

    static Send(hwnd, msg, wp := 0, lp := 0, &ok := unset) {
        result := 0
        sent := DllCall("SendMessageTimeoutW", "ptr", hwnd, "uint", msg, "uptr", wp, "ptr", lp
                      , "uint", NativeSelection.SMTO_ABORTIFHUNG, "uint", 120
                      , "ptr*", &result, "ptr")
        if (IsSet(ok))
            ok := sent != 0
        return sent ? result : 0
    }

    static BuildLines() {
        NativeSelection.Lines := []
        start := 0
        i := 1
        while (i <= NativeSelection.Length) {
            ch := SubStr(NativeSelection.Text, i, 1)
            if (ch = "`r" || ch = "`n") {
                NativeSelection.Lines.Push({start: start, end: i - 1})
                if (ch = "`r" && SubStr(NativeSelection.Text, i + 1, 1) = "`n")
                    i += 1
                start := i
            }
            i += 1
        }
        NativeSelection.Lines.Push({start: start, end: NativeSelection.Length})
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
        if (!NativeSelection.Active || !WinExist("ahk_id " NativeSelection.Hwnd))
            return NativeSelection.Fail("目标控件已失效")
        if (DllCall("GetForegroundWindow", "ptr") = 0)
            return NativeSelection.Fail("前台窗口已失效")
        ; Focus may move to a child/control. Do not write to a stale target.
        if (NativeSelection.FocusedWindow() != NativeSelection.Hwnd)
            return NativeSelection.Fail("焦点已离开 Visual 目标控件")
        ; O(1) 的长度校验，不重读全文；可捕获大多数外部插入/删除。
        ; 同长度文本替换无法仅靠长度检测，Provider 不允许继续处理已知失效快照。
        currentLen := NativeSelection.Send(NativeSelection.Hwnd, NativeSelection.WM_GETTEXTLENGTH)
        if (currentLen != NativeSelection.SnapshotLength)
            return NativeSelection.Fail("Visual 期间文本长度发生变化，缓存快照已失效")
        if (!NativeSelection.SendOK(NativeSelection.Hwnd, NativeSelection.EM_SETSEL
                                  , NativeSelection.Anchor, NativeSelection.Cursor))
            return NativeSelection.Fail("设置原生选区失败")
        NativeSelection.Send(NativeSelection.Hwnd, NativeSelection.EM_SCROLLCARET)
        return true
    }

    static Fail(msg) {
        NativeSelection.Error := msg
        NativeSelection.End()
        return false
    }

    static Move(spec) {
        if (!NativeSelection.Active)
            return false
        old := NativeSelection.Cursor
        lineNo := NativeSelection.LineAt(old)
        line := NativeSelection.Lines[lineNo]
        col := old - line.start
        switch spec {
            case "{Left}":
                NativeSelection.Cursor := Max(0, old - 1)
                NativeSelection.PreferredColumn := -1
            case "{Right}":
                NativeSelection.Cursor := Min(NativeSelection.Length, old + 1)
                NativeSelection.PreferredColumn := -1
            case "{Up}", "{Down}":
                if (NativeSelection.PreferredColumn < 0)
                    NativeSelection.PreferredColumn := col
                target := lineNo + (spec = "{Down}" ? 1 : -1)
                if (target >= 1 && target <= NativeSelection.Lines.Length) {
                    ln := NativeSelection.Lines[target]
                    NativeSelection.Cursor := Min(ln.end, ln.start + NativeSelection.PreferredColumn)
                }
            case "{Home}":
                NativeSelection.Cursor := line.start
                NativeSelection.PreferredColumn := -1
            case "{End}":
                NativeSelection.Cursor := line.end
                NativeSelection.PreferredColumn := -1
            case "^{Right}":
                NativeSelection.Cursor := NativeSelection.WordRight(old)
                NativeSelection.PreferredColumn := -1
            case "^{Left}":
                NativeSelection.Cursor := NativeSelection.WordLeft(old)
                NativeSelection.PreferredColumn := -1
            case "^{Right}+{Left}":
                NativeSelection.Cursor := Max(0, NativeSelection.WordRight(old) - 1)
                NativeSelection.PreferredColumn := -1
            default:
                return NativeSelection.Fail("不支持的 Visual 移动：" spec)
        }
        return NativeSelection.Apply()
    }

    static IsWordChar(ch) {
        return ch != "" && RegExMatch(ch, "[\p{L}\p{N}_]")
    }

    static WordRight(pos) {
        s := NativeSelection.Text
        n := NativeSelection.Length
        p := pos + 1
        ; 若光标位于词内，先越过当前词；再跳过空白/标点到下一词首。
        if (p <= n && NativeSelection.IsWordChar(SubStr(s, p, 1))) {
            while (p <= n && NativeSelection.IsWordChar(SubStr(s, p, 1)))
                p += 1
        }
        while (p <= n && !NativeSelection.IsWordChar(SubStr(s, p, 1)))
            p += 1
        return p - 1
    }

    static WordLeft(pos) {
        s := NativeSelection.Text
        p := pos
        while (p > 0 && !NativeSelection.IsWordChar(SubStr(s, p, 1)))
            p -= 1
        while (p > 0 && NativeSelection.IsWordChar(SubStr(s, p, 1)))
            p -= 1
        return p
    }

    static SelectLine() {
        if (!NativeSelection.Active)
            return false
        line := NativeSelection.Lines[NativeSelection.LineAt(NativeSelection.Cursor)]
        NativeSelection.Anchor := line.start
        NativeSelection.Cursor := line.end
        NativeSelection.PreferredColumn := -1
        return NativeSelection.Apply()
    }

    static Collapse() {
        if (!NativeSelection.Active)
            return false
        ; Collapse at the active end, not inferred from Vim.Dir.
        NativeSelection.Anchor := NativeSelection.Cursor
        return NativeSelection.Apply()
    }

    static Copy() {
        if (!NativeSelection.Active)
            return false
        return NativeSelection.SendOK(NativeSelection.Hwnd, NativeSelection.WM_COPY)
    }

    static Cut() {
        if (!NativeSelection.Active)
            return false
        return NativeSelection.SendOK(NativeSelection.Hwnd, NativeSelection.WM_CUT)
    }
}

