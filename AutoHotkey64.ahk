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

#Include modules\Text.ahk
#Include modules\Nav.ahk
#Include modules\Vim.ahk
#Include modules\WtMark.ahk
#Include modules\Explorer.ahk
#Include modules\Mouse.ahk
#Include modules\Desktop.ahk
#Include modules\Ime.ahk
#Include modules\Caret.ahk
#Include modules\Tray.ahk
#Include modules\powertoys-peek.ahk
#Include modules\Hint.ahk
#Include lib\SettingsGui.ahk

; 托盘单击 = 打开设置台（用户选定）；双击保持 AHK 默认行为
A_TrayMenu.ClickCount := 1
A_TrayMenu.Add("设置台(&S)", (*) => SettingsGui.Open())
try A_TrayMenu.Default := "设置台(&S)"      ; 让单击命中"设置台"而不是默认的 Open
A_TrayMenu.Add()                      ; 分隔线
A_TrayMenu.Add("重载(&R)", (*) => Reload())
A_TrayMenu.Add("打开日志(&L)", (*) => Util.OpenLog())
A_TrayMenu.Add("退出(&X)", (*) => ExitApp())

; --new-module 名字：只在 modules\ 里生成骨架并打印"还差入口这两行"，
; 不装任何热键、不启动（生成完立刻退出）。
if (App.ScaffoldCli())
    ExitApp

; 放在最后：此时上面的类与函数都已定义，不依赖任何"定义提升"。
Persistent
App.Start()

if (App.SettingsRequested)
    SettingsGui.Open()
