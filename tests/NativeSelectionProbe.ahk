#Requires AutoHotkey v2.0
#SingleInstance Force
#Warn VarUnset, OutputDebug

; Standalone compatibility probe. Run directly, not through the main entry.
#Include ..\UIA.ahk
#Include ..\lib\NativeSelection.ahk

^!F12:: {
    report := NativeSelection.ProbeReport()
    A_Clipboard := report
    MsgBox(report Chr(10) Chr(10) "报告已复制到剪贴板。", "NativeSelection Compatibility Probe")
}

Esc::ExitApp
