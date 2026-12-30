; ============================================================
; lib/TrayMenu.ahk —— 托盘菜单裁剪与左键打开设置台
;
; T13 要求右键托盘菜单只保留 AHK 标准的：
;   Suspend Hotkeys / Pause Script / Exit
; 单击托盘图标由本模块监听 AHK 托盘通知消息并打开设置台，
; 不再额外添加“设置台/重载/打开日志”等自定义菜单项。
; ============================================================

#Include Util.ahk

class AppTray {
    ; AHK 源码中的 AHK_NOTIFYICON：托盘图标回调消息。
    static NotifyMessage := 0x404
    static LeftButtonUp := 0x0202
    static MenuByPosition := 0x0400 ; MF_BYPOSITION

    static OpenCallback := 0
    static MessageBound := false
    static NotifyError := {Count: 0, Message: "", LoggedAt: 0, Interval: 5000}

    static KeepLabels := Map(
        "suspend hotkeys", true
        , "pause script", true
        , "exit", true
    )

    static Configure(openCallback) {
        AppTray.OpenCallback := openCallback

        tray := A_TrayMenu
        tray.Delete()
        tray.AddStandard()
        AppTray.PruneStandardMenu(tray)

        if (!AppTray.MessageBound) {
            OnMessage(AppTray.NotifyMessage
                , (wParam, lParam, msg, hwnd) => AppTray.OnNotify(wParam, lParam, msg, hwnd))
            AppTray.MessageBound := true
        }
    }

    ; 从后向前删除所有非保留项（含分隔线），避免删除后位置前移。
    static PruneStandardMenu(menu) {
        count := DllCall("GetMenuItemCount", "ptr", menu.Handle, "int")
        loop count {
            pos0 := count - A_Index
            label := AppTray.NormalizeLabel(AppTray.ItemText(menu, pos0))
            if (!AppTray.IsKeptLabel(label))
                menu.Delete((pos0 + 1) "&")
        }
        return menu
    }

    static ItemText(menu, pos0) {
        hMenu := menu.Handle
        buf := Buffer(520 * 2, 0)
        copied := DllCall("GetMenuStringW"
            , "ptr", hMenu
            , "uint", pos0
            , "ptr", buf
            , "int", 520
            , "uint", AppTray.MenuByPosition
            , "int")
        if (copied <= 0)
            return ""
        return StrGet(buf, copied, "UTF-16")
    }

    static NormalizeLabel(text) {
        text := StrReplace(text, "&", "")
        text := RegExReplace(text, "\s+", " ")
        return Trim(text, " `t`r`n.")
    }

    static IsKeptLabel(label) {
        return AppTray.KeepLabels.Has(StrLower(label))
    }

    static OnNotify(wParam, lParam, msg, hwnd) {
        if (lParam != AppTray.LeftButtonUp)
            return

        ; 托盘通知运行在 AHK 消息回调边界；设置台/GUI 打开失败不能继续向外抛。
        if (IsObject(AppTray.OpenCallback))
            Util.GuardCall(AppTray.NotifyError
                , "托盘单击打开设置台失败", AppTray.OpenCallback)

        ; 已处理左键抬起，避免无默认菜单项时继续走 AHK 默认托盘行为。
        return 1
    }
}
