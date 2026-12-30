#Requires AutoHotkey v2.0
#SingleInstance Force
#Warn VarUnset, OutputDebug

; ============================================================
; AutoHotkey64.ahk —— 唯一入口
; 这里只放"进程级设置"，不写任何热键。
; 所有热键由 modules/*.ahk 声明，lib/Core.ahk 统一注册。
; ============================================================

SendMode "Input"
SetKeyDelay -1, -1
SetMouseDelay -1
SetTitleMatchMode 2

#Include lib\Core.ahk
#Include lib\Util.ahk
#Include lib\Motion.ahk
#Include lib\Wheel.ahk
#Include lib\Indicator.ahk
#Include lib\CaretMarker.ahk
#Include vendor\UIA.ahk
#Include vendor\JSON.ahk
#Include lib\Segment.ahk
#Include lib\HintProviders.ahk
#Include lib\NativeSelection.ahk
#Include lib\VimLineRegister.ahk

#Include modules\Text.ahk
#Include modules\Nav.ahk
#Include modules\Vim.ahk
#Include modules\WtMark.ahk
#Include modules\Explorer.ahk
#Include modules\Mouse.ahk
#Include modules\Desktop.ahk
#Include modules\Caret.ahk
#Include modules\Tray.ahk
#Include modules\Hint.ahk
#Include modules\Clipvim.ahk
#Include modules\Global.ahk
#Include lib\SettingsStore.ahk
#Include lib\SettingsGui.ahk
#Include lib\TrayMenu.ahk

; T13：右键托盘仅保留 Suspend/Pause/Exit；左键单击打开设置台。
AppTray.Configure(() => SettingsGui.Open())

; --new-module 名字：只在 modules\ 里生成骨架并打印"还差入口这两行"，
; 不装任何热键、不启动（生成完立刻退出）。
if (App.ScaffoldCli())
    ExitApp

; 放在最后：此时上面的类与函数都已定义，不依赖任何"定义提升"。
Persistent
App.Start()

if (App.SettingsRequested)
    SettingsGui.Open()
