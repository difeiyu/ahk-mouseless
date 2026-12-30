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


