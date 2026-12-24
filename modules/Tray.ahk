; ============================================================
; modules/Tray.ahk —— 任务栏托盘溢出窗（Win10「隐藏图标」那块）的键盘导览
;
; 解决的问题（用户需求 ①）：
;   Win10 的托盘溢出窗 ahk_class NotifyIconOverflowWindow 只能"点"，键盘党进不去。
;   这个模块把它做成一个**独立模式** tray：

;     h j k l      左 下 上 右（发给溢出窗自己的方向键，选中框跟着走）
;     i            打开选中项（= Enter）
;     o            右键菜单（= Menu 键；真机实测 Shift+F10 在溢出窗里**没有**反应，
;                  Menu 键（VK_APPS）能弹，所以 o 发的是 Menu 键）
;     Esc          收起溢出窗并退出模式
;
; 入口键 / 开关（config.ini）：
;   [Tray] Enabled=1        整个模块开关
;   [Tray] Swallow=1        tray 模式里没用到的字母/数字吞掉，防止漏进任务栏
;   keys.ini  tray.open=F9 之类的覆盖照常生效
; ============================================================
; ahk_class NotifyIconOverflowWindow
; ahk_exe explorer.exe

class Tray {
    static Binds := 0

    static DefaultRule => "exe:explorer.exe&class:NotifyIconOverflowWindow"
    static Rule() => MatchRules.Get("tray", Tray.DefaultRule)

    static Declare() {
        if (!Config.Bool("Tray", "Enabled", 1))
            return

        table := {
          left:   {key: "h", desc: "托盘：左移一个", fn: (*) => Send("{Left}")}
          , down:   {key: "j", desc: "托盘：下移一个", fn: (*) => Send("{Down}")}
          , up:     {key: "k", desc: "托盘：上移一个", fn: (*) => Send("{Up}")}
          , right:  {key: "l", desc: "托盘：右移一个", fn: (*) => Send("{Right}")}
          , open:   {key: "i", desc: "托盘：打开选中项", fn: (*) => Tray.LeftClick()}
          , menu:   {key: "o", desc: "托盘：右键菜单（Menu 键）", fn: (*) => Tray.RightClick()}
          , exit: {key: "Esc", desc: "托盘：隐藏", fn: (*) => Tray.moveCur()}
        }

        Tray.Binds := KB.Bind("Tray", {app: Tray.Rule()}, table)

        if (Config.Bool("Tray", "Swallow", 1))
            KB.SwallowRest("tray", table, "托盘")

    }

    static moveCur() {

    }

    static RightClick() {
        Send("{AppsKey}")
    }

    static LeftClick() {
        SendInput("{Enter}")
        Tray.moveCur()
    }
}

Modules.Register(Tray)
