; ============================================================
; modules/Tray.ahk —— 任务栏托盘溢出窗（Win10「隐藏图标」那块）的键盘导览
;
; 解决的问题（用户需求 ①）：
;   Win10 的托盘溢出窗 ahk_class NotifyIconOverflowWindow 只能"点"，键盘党进不去。
;   这个模块把它做成一个**独立模式** tray：
;     Win+B        打开溢出窗并进入 tray 模式（再按一次收起）
;     h j k l      左 下 上 右（发给溢出窗自己的方向键，选中框跟着走）
;     i            打开选中项（= Enter）
;     o            右键菜单（= Menu 键；真机实测 Shift+F10 在溢出窗里**没有**反应，
;                  Menu 键（VK_APPS）能弹，所以 o 发的是 Menu 键）
;     Esc          收起溢出窗并退出模式
;
; 真机实测（v1.6.3，Win10 19045 / 1920x1080@125%）：
;   · Win+B 本身只把焦点送到任务栏托盘箭头，溢出窗仍然 vis=False；
;     还必须再发一次 Enter（或 Space）它才真正 ShowWindow —— 所以 Enter() 里
;     发的是 "#b" + "{Enter}" 两段，并各自复核可见性。
;   · 溢出窗**不抢前台**：前台是任务栏窗口（Shell_TrayWnd），方向和 Enter
;     都由任务栏转发给它的溢出工具条，所以 j/k/h/l 用方向键是对的。
;
; 为什么不自己画一个图标网格 GUI：
;   溢出窗里的图标在 explorer.exe 进程的 ToolbarWindow32 里，UIA 只给一个
;   Pane「溢出通知区域」（本机实测 Descendants = 1，没有任何图标节点），
;   想拿到"名字 + 图标"就得跨进程 TB_GETBUTTONTEXT / ImageList 取图，
;   既脆又依赖 explorer 内部结构。所以这里走"导览"而不是"复制一份 GUI"：
;   键位语义（hjkl/i/o）完全按需求给，选中框仍然是系统自己画的那个，
;   用户看到的反馈和鼠标操作时一模一样。
;
; 入口键 / 开关（config.ini）：
;   [Tray] Enabled=1        整个模块开关
;   [Tray] ModeBar=1        顶部橙条提示
;   [Tray] Swallow=1        tray 模式里没用到的字母/数字吞掉，防止漏进任务栏
;   keys.ini  tray.open=F9 之类的覆盖照常生效
; ============================================================
; ahk_class NotifyIconOverflowWindow
; ahk_exe explorer.exe

class Tray {
    static Binds := 0

    static DefaultRule => "exe:explorer.exe&class:NotifyIconOverflowWindow"
    ; 注意：这里的默认值必须是 Tray.DefaultRule。v1.7.0 初次提交时误写成
    ; Explorer.DefaultRule（复制粘贴），于是托盘那 6 个键拿到了资源管理器的
    ; 令牌 exe:explorer.exe&class:CabinetWClass，和 explorer.next 撞成
    ; "重复绑定：同键 j、同模式 *、同应用 …" 直接启动失败。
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
          , menu:   {key: "o", desc: "托盘：右键菜单（Menu 键）", fn: (*) => Send("{AppsKey}")}
          , exit: {key: "Esc", desc: "托盘：隐藏", fn: (*) => Tray.Hide()}
        }

        Tray.Binds := KB.Bind("Tray", {app: Tray.Rule()}, table)

        ; 吞键必须跟着**表头的 app** 走（不传 mode）：原来传的 mode="tray" 是 v1.6.3
        ; 那套"进 tray 模式才吞"的写法；现在托盘靠身份令牌触发，根本没有 tray 模式，
        ; 传 mode 只会造出一批永远不生效的死声明。
        if (Config.Bool("Tray", "Swallow", 1))
            KB.SwallowRest("tray", table, "托盘")

        Events.Bind("blur", "class:*NotifyIconOverflowWindow*", Tray.Hide)
    }

    ; 清掉工具条里"当前选中的那个图标"（TB_SETHOTITEM = WM_USER+72，wParam=-1 表示清空）。
    ;
    ; 为什么必须清（本机实测，Win10 19045）：
    ;   溢出窗里的 ToolbarWindow32(525262) 是 explorer 的**常驻子窗口**，它的
    ;   hot item（"选中框停在第几个图标"）不会随着 ShowWindow/Hide 复位——
    ;   实测人为设成 3 之后，连续 3 轮「关闭 → 重新打开」读回来都是 hot=3；
    ;   清成 -1 之后，再开关 2 轮读回来仍是 hot=-1。也就是说这个残留状态
    ;   会一直带到下一次打开，随后和原生的 Win+B → Enter 那条路互相打架
    ;   （用户现象：有了残留选中，之后再 Win+B+Enter 就打不开溢出窗）。
    ;   所以在收窗之前把它复位，让系统回到"什么都没选"的干净状态。
    ;
    ; 只用两个 Win32 调用，不依赖 explorer 的私有结构：
    ;   FindWindowEx(溢出窗, "ToolbarWindow32") → SendMessage(TB_SETHOTITEM, -1)。
    static ClearSelection() {
        if !(hw := WinExist("ahk_class NotifyIconOverflowWindow"))
            return false
        if !(tb := DllCall("FindWindowEx", "Ptr", hw, "Ptr", 0, "Str", "ToolbarWindow32", "Ptr", 0, "Ptr"))
            return false
        DllCall("SendMessage", "Ptr", tb, "UInt", 0x448, "Ptr", -1, "Ptr", 0, "Ptr")
        return true
    }

    static LeftClick() {
        SendInput("{Enter}")
        Tray.Hide()

    }

    static Hide() {
        if WinExist("ahk_class NotifyIconOverflowWindow") {
            Tray.ClearSelection()
            WinHide("ahk_class NotifyIconOverflowWindow")
        }
    }


}

Modules.Register(Tray)
