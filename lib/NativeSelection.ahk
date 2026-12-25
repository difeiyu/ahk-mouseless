; ============================================================
; NativeSelection facade.
; Visual execution is delegated to the C++ NativeSelectionCore DLL.
; UIA/IA2 legacy providers below remain diagnostic-only and are not
; selected by this facade.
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
    static CoreModule := 0
    static CoreFns := Map()

    static LoadCore() {
        if NativeSelection.CoreModule
            return true
        roots := [A_ScriptDir, A_ScriptDir "\..", A_ScriptDir "\..\.."]
        paths := [EnvGet("NATIVE_SELECTION_CORE")]
        for root in roots {
            paths.Push(root "\native\selection\bin\NativeSelectionCore.dll")
            paths.Push(root "\build\native-selection\Release\NativeSelectionCore.dll")
            paths.Push(root "\build\native-selection\NativeSelectionCore.dll")
        }
        for path in paths {
            if (path = "" || !FileExist(path))
                continue
            module := DllCall("LoadLibraryW", "Str", path, "Ptr")
            if !module
                continue
            names := ["NS_Initialize", "NS_Begin", "NS_Move", "NS_SelectLine",
                "NS_Collapse", "NS_Copy", "NS_Cut", "NS_End", "NS_IsActive"]
            functions := Map()
            valid := true
            for name in names {
                address := DllCall("GetProcAddress", "Ptr", module, "AStr", name, "Ptr")
                if !address {
                    valid := false
                    break
                }
                functions[name] := address
            }
            if !valid {
                DllCall("FreeLibrary", "Ptr", module)
                continue
            }
            NativeSelection.CoreModule := module
            NativeSelection.CoreFns := functions
            return true
        }
        NativeSelection.Error := "找不到 NativeSelectionCore.dll。请先构建 native/selection 工程；"
            . "默认位置：native/selection/bin/NativeSelectionCore.dll"
        return false
    }

    static ReadCoreError(buffer) => StrGet(buffer, "UTF-16")

    static Begin() {
        NativeSelection.End()
        NativeSelection.Error := ""
        if !NativeSelection.LoadCore()
            return false
        errorBuffer := Buffer(1024, 0)
        if !DllCall(NativeSelection.CoreFns["NS_Initialize"],
            "Ptr", errorBuffer.Ptr, "Int", 512, "Int") {
            NativeSelection.Error := NativeSelection.ReadCoreError(errorBuffer)
            return false
        }
        providerBuffer := Buffer(512, 0)
        errorBuffer := Buffer(1024, 0)
        if !DllCall(NativeSelection.CoreFns["NS_Begin"],
            "Ptr", providerBuffer.Ptr, "Int", 256,
            "Ptr", errorBuffer.Ptr, "Int", 512, "Int") {
            NativeSelection.Error := NativeSelection.ReadCoreError(errorBuffer)
            if (NativeSelection.Error = "")
                NativeSelection.Error := "NativeSelectionCore 初始化 Visual 会话失败"
            return false
        }
        NativeSelection.ProviderName := StrGet(providerBuffer, "UTF-16")
        NativeSelection.Hwnd := NSFocus.Capture().hwnd
        NativeSelection.Provider := "NativeCore"
        NativeSelection.Active := true
        NativeSelection.Error := ""
        return true
    }

    static End() {
        if (NativeSelection.Active && NativeSelection.CoreModule)
            DllCall(NativeSelection.CoreFns["NS_End"])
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

    static Invoke(command) {
        if (!NativeSelection.Active || !NativeSelection.CoreModule) {
            NativeSelection.Error := "NativeSelectionCore Visual 会话未启动"
            return false
        }
        errorBuffer := Buffer(1024, 0)
        if !DllCall(NativeSelection.CoreFns[command],
            "Ptr", errorBuffer.Ptr, "Int", 512, "Int") {
            NativeSelection.Error := NativeSelection.ReadCoreError(errorBuffer)
            if (NativeSelection.Error = "")
                NativeSelection.Error := command " 执行失败"
            return false
        }
        NativeSelection.Error := ""
        return true
    }

    static Move(spec) {
        if (!NativeSelection.Active || !NativeSelection.CoreModule) {
            NativeSelection.Error := "NativeSelectionCore Visual 会话未启动"
            return false
        }
        commands := Map(
            "{Left}", 1, "{Right}", 2, "{Up}", 3, "{Down}", 4,
            "{Home}", 5, "{End}", 6, "^{Left}", 7, "^{Right}", 8,
            "^{Right}+{Left}", 9
        )
        if !commands.Has(spec) {
            NativeSelection.Error := "Native Core 不支持的 Visual 移动：" spec
            return false
        }
        errorBuffer := Buffer(1024, 0)
        if !DllCall(NativeSelection.CoreFns["NS_Move"],
            "Int", commands[spec], "Ptr", errorBuffer.Ptr, "Int", 512, "Int") {
            NativeSelection.Error := NativeSelection.ReadCoreError(errorBuffer)
            if (NativeSelection.Error = "")
                NativeSelection.Error := "Native Core 移动失败：" spec
            return false
        }
        NativeSelection.Error := ""
        return true
    }

    static SelectLine() => NativeSelection.Invoke("NS_SelectLine")
    static Collapse() => NativeSelection.Invoke("NS_Collapse")
    static Copy() => NativeSelection.Invoke("NS_Copy")
    static Cut() => NativeSelection.Invoke("NS_Cut")

    static Fail(msg) {
        NativeSelection.Error := msg
        NativeSelection.End()
        return false
    }

    static ProbeAll(allowWrite := false) {
        ; The compatibility probe intentionally does not fall back to the
        ; legacy UIA driver. Runtime selection is performed by Native Core.
        target := NSFocus.Capture()
        result := NativeSelection.EmptyResult("NativeSelectionCore", "")
        result.detected := NativeSelection.LoadCore()
        result.detail := result.detected
            ? "Native Core DLL 已加载；具体 Provider 在 Begin 时按焦点控件探测"
            : NativeSelection.Error
        NativeSelection.LastProbe := [result]
        return NativeSelection.LastProbe
    }

    static EmptyResult(name, detail) {
        return {name:name, detected:false, read_text:false, read_selection:false,
            set_selection:false, verify_selection:false, runtime_ready:false,
            drive_ready:false, detail:detail}
    }

    static BestFailure(results) {
        return results.Length ? results[1].detail : "Native Core 不可用"
    }

    static ProbeReport() {
        target := NSFocus.Capture()
        loaded := NativeSelection.LoadCore()
        nl := Chr(13) Chr(10)
        report := "NativeSelection Native Core Probe" nl
        report .= "DLL loaded: " (loaded ? "PASS" : "FAIL") nl
        report .= "Foreground HWND: " Format("0x{:X}", target.foreground) nl
        report .= "Focus HWND: " Format("0x{:X}", target.hwnd) nl
        report .= "Process: " target.process_name " (PID " target.pid ")" nl
        report .= "Class: " target.class_name nl
        report .= "Runtime provider is selected by NS_Begin."
        return report
    }

    static YesNo(value) => value ? "PASS" : "FAIL"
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
