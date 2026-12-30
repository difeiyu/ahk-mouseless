; ============================================================
; modules/Tray.ahk —— 任务栏托盘溢出窗（Win10「隐藏图标」那块）的键盘导览
;
; 解决的问题（用户需求 ①）：
;   Win10 的托盘溢出窗 ahk_class NotifyIconOverflowWindow 只能"点"，键盘党进不去。
;   这个模块把它做成一个**独立模式** tray：
;
;     h j k l      左 下 上 右（发给溢出窗自己的方向键，选中框跟着走）
;     i            打开选中项（= Enter），随后把光标移到屏幕中心
;     o            右键菜单（= Menu 键；真机实测 Shift+F10 在溢出窗里**没有**反应，
;                  Menu 键（VK_APPS）能弹，所以 o 发的是 Menu 键）
;     Esc          收起溢出窗并退出模式，随后把光标移到屏幕中心
;
;   光标居中的原因：光标留在托盘区域时，系统会把托盘继续保持在自动隐藏展开态，
;   下一层打开会默认选中托盘里的某项；光标移开后托盘才正常收起。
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

    ; 托盘关闭、Enter 启动目标程序都可能在动作后立刻改变前台/指针位置。
    ; 同一落点做三次校正：立即、50ms、160ms；定时器是一次性的，不轮询。
    static ParkDelays := [0, 50, 160]
    static SenderHook := 0
    static ActivateHook := 0
    static ParkSchedulerHook := 0
    static ParkMoveHook := 0
    static ParkGen := 0
    static ParkTimers := Map()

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
          , exit: {key: "Esc", desc: "托盘：隐藏", fn: (*) => Tray.EscHide()}
        }

        Tray.Binds := KB.Bind("Tray", {app: Tray.Rule()}, table)

        if (Config.Bool("Tray", "Swallow", 1))
            KB.SwallowRest("tray", table, "托盘")

    }

    ; Esc：KB 命中本动作后不会自动透传原键，必须显式补发 Esc 收起溢出窗；
    ; 落点在发键前解析，因为 Esc 后溢出窗 HWND 可能立即销毁。
    static EscHide() {
        hwnd := WinExist("ahk_class NotifyIconOverflowWindow")
        Tray.SendKeys("{Esc}")
        Tray.SchedulePark(hwnd)
    }

    static SendKeys(keys) {
        if (IsObject(Tray.SenderHook))
            return Tray.SenderHook.Call(keys)
        Send(keys)
    }

    static RightClick() {
        ; 已知限制：托盘图标由 explorer.exe 宿主进程托管，UIA/窗口接口都拿不到
        ; 图标的真实所属进程（ahk_exe），无法可靠反查"选中项属于哪个程序窗口"，
        ; 因此「AppsKey 后聚焦到该程序并进入鼠标模式」暂未实现，维持只弹菜单。
        Send("{AppsKey}")
    }

    static LeftClick() {
        hwnd := WinExist("ahk_class NotifyIconOverflowWindow")
        if (IsObject(Tray.ActivateHook))
            Tray.ActivateHook.Call()
        else
            SendInput("{Enter}")
        Tray.SchedulePark(hwnd)
    }

    ; 保留旧入口名，供外部调用/历史脚本引用。
    static CenterCursor() {
        pt := Tray.ParkPointFor(WinExist("ahk_class NotifyIconOverflowWindow"))
        Tray.MoveCursorNow(pt.x, pt.y)
    }

    static SchedulePark(hwnd) {
        pt := Tray.ParkPointFor(hwnd)
        if (IsObject(Tray.ParkSchedulerHook)) {
            Tray.ParkSchedulerHook.Call(pt.x, pt.y, Tray.ParkDelays)
            return
        }
        Tray.ScheduleParkAt(pt.x, pt.y)
    }

    ; 连续 Esc/Enter 会产生新的归位目标。每轮使用独立 generation，
    ; 并在重新调度时取消上一轮同延迟定时器，避免旧的 50/160ms 校正
    ; 把光标拉回旧托盘窗口的中心点。
    static ScheduleParkAt(x, y) {
        Tray.ParkGen += 1
        gen := Tray.ParkGen
        Tray.ParkMove(x, y, 0, gen)
        for delay in Tray.ParkDelays {
            if (delay <= 0)
                continue
            if (Tray.ParkTimers.Has(delay))
                Tray.ParkTimers[delay].Cancel()
            ; 不能在延迟箭头里直接捕获 for 的 delay：循环结束后该变量
            ; 可能已复位，定时器触发时会读成未赋值。Bind 在创建时固定参数。
            callback := ObjBindMethod(Tray, "ParkTimerFired", x, y, delay, gen)
            timer := OneShotTimer(callback, "Tray park " delay "ms")
            Tray.ParkTimers[delay] := timer
            timer.Arm(delay)
        }
    }

    static ParkTimerFired(x, y, delay, gen) {
        if (gen != Tray.ParkGen)
            return
        Tray.ParkMove(x, y, delay, gen)
    }

    static ParkMove(x, y, delay := 0, gen := 0) {
        if (IsObject(Tray.ParkMoveHook))
            return Tray.ParkMoveHook.Call(x, y, delay, gen)
        Tray.MoveCursorNow(x, y)
    }

    static CancelParkTimers() {
        for delay, timer in Tray.ParkTimers
            timer.Cancel()
        Tray.ParkTimers := Map()
        Tray.ParkGen += 1
    }

    ; 优先使用溢出窗所在显示器的工作区中心；窗口已销毁或多屏坐标异常时，
    ; 依次回退主屏工作区、主屏物理尺寸中心，保证返回稳定整数点。
    static ParkPointFor(hwnd) {
        rc := Tray.WorkAreaOfMonitor(ModeBar.MonitorOfWindow(hwnd))
        if (!IsObject(rc))
            rc := Tray.WorkAreaOfMonitor(MonitorGetPrimary())
        if (IsObject(rc))
            return Tray.CenterFromRect(rc.l, rc.t, rc.r, rc.b)
        return {x: A_ScreenWidth // 2, y: A_ScreenHeight // 2}
    }

    static WorkAreaOfMonitor(mon) {
        try {
            MonitorGetWorkArea(mon, &l, &t, &r, &b)
            if (r > l && b > t)
                return {l: l, t: t, r: r, b: b}
        }
        try {
            MonitorGet(mon, &l, &t, &r, &b)
            if (r > l && b > t)
                return {l: l, t: t, r: r, b: b}
        }
        return 0
    }

    static CenterFromRect(l, t, r, b) {
        return {x: (l + r) // 2, y: (t + b) // 2}
    }

    ; SetCursorPos 不经过 SendEvent 速度/钩子状态，适合托盘关闭瞬间；
    ; 若系统未接受位置，再用 AHK MouseMove 兜底。
    static MoveCursorNow(x, y) {
        try {
            if (DllCall("SetCursorPos", "int", x, "int", y)) {
                pt := Buffer(8, 0)
                if (DllCall("GetCursorPos", "ptr", pt)) {
                    ax := NumGet(pt, 0, "Int")
                    ay := NumGet(pt, 4, "Int")
                    if (Abs(ax - x) <= 2 && Abs(ay - y) <= 2)
                        return true
                }
            }
        } catch as err {
            Util.LogWarn("Tray SetCursorPos 失败，回退 MouseMove：" err.Message)
        }

        try {
            ; v2 MouseMove 第 4 参不能传布尔 true；绝对移动省略第 4 参。
            MouseMove(x, y, 0)
            return true
        } catch as err {
            Util.LogError("Tray 光标归位失败：" err.Message)
            return false
        }
    }
}

Modules.Register(Tray)
