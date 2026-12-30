; ============================================================
; modules/samples/Scroll.ahk —— 示例模块①：用 lib 公开接口"自己造一个模式"
;
; 解决的问题：只想用键盘滚一篇长文 / 长代码，不想动鼠标、也不想让 hjkl
; 跑到别的功能上。所以它是一个**独立模式**（和 normal / mouse 平级）。
;
; 只用到这些公开接口（没有任何 lib 内部状态被摸）：
;   Modes.Allow("scroll")      登记一个新模式名（不登记 Modes.Enter 会被忽略）
;   Modes.OnLeave(...)         切窗口时"这个模式怎么退出"
;   Modes.SetResume(...)       切回这个窗口时"怎么重新进来"（配合按窗口记模式）
;   Modes.On("scroll")...      其它模块也能订阅本模式的进出
;   KB.Bind + KB.SwallowRest   一张表声明全部键；没用到的字母自动吞掉
;   ModeBar.Show(state,color)  顶部提示条（自定义颜色）
;   Config.Bool / Util.LogInfo / Util.Tip
;
; 入口：Ctrl+Alt+S（主模式里按得到）      退出：Esc
; 开关：config.ini [Scroll] Enabled=0
; ============================================================

class Scroll {
    static Binds := 0
    static Bar := true
    static Step := 3                 ; j / k 一次几行
    static Half := 12                ; d / u 半屏行数（终端、编辑器的"半屏"都差不多这个量级）

    static Declare() {
        if (!Config.Bool("Scroll", "Enabled", 1))
            return
        Modes.Allow("scroll")
        Scroll.Bar := Config.Bool("Scroll", "ModeBar", 1)
        Scroll.Step := Config.Num("Scroll", "Step", Scroll.Step)

        ; 切窗口时由 Core 调这个退出；切回来时由 Core 调 SetResume 的入口
        Modes.OnLeave("scroll", (*) => Scroll.Leave())
        Modes.SetResume("scroll", () => Scroll.Enter())

        table := {
            enter:  {key: "^!s", desc: "进入滚动模式", mode: "*", fn: (*) => Scroll.Toggle()},
            leave:  {key: "Esc", desc: "滚动模式：退出", fn: (*) => Scroll.Leave()},

            down:   {key: "j", desc: "滚动：下 3 行", fn: (*) => Scroll.Wheel("WheelDown", Scroll.Step)},
            up:     {key: "k", desc: "滚动：上 3 行", fn: (*) => Scroll.Wheel("WheelUp", Scroll.Step)},
            halfD:  {key: "d", desc: "滚动：下半屏", fn: (*) => Scroll.Wheel("WheelDown", Scroll.Half)},
            halfU:  {key: "u", desc: "滚动：上半屏", fn: (*) => Scroll.Wheel("WheelUp", Scroll.Half)},
            pageD:  {key: "f", desc: "滚动：翻页向下（PgDn）", fn: (*) => Send("{PgDn}")},
            pageU:  {key: "b", desc: "滚动：翻页向上（PgUp）", fn: (*) => Send("{PgUp}")},
            top:    {key: "g|0|H", desc: "滚动：到开头（Ctrl+Home）", fn: (*) => Send("^{Home}")},
            bottom: {key: "G|$|L", desc: "滚动：到结尾（Ctrl+End）", fn: (*) => Send("^{End}")},
        }
        Scroll.Binds := KB.Bind("scroll", {mode: "scroll"}, table)

        ; 表里没出现的字母 / 数字 / Shift+数字，一律吞掉（防误触）。
        ; 注意 mode 必须传 "scroll"：不传就是全局吞键，打字都会坏。
        if (Config.Bool("Scroll", "Swallow", 1))
            KB.SwallowRest("scroll", table, "滚动模式", "scroll")
    }

    ; ---------- 进出 ----------
    static Toggle(*) {
        if (Modes.Current = "scroll")
            Scroll.Leave()
        else
            Scroll.Enter()
    }

    static Enter(*) {
        if (Modes.Current != "base")      ; 只在主模式里进，避免和 normal / mouse 打架
            return
        Modes.Enter("scroll")
        if (Scroll.Bar)
            ModeBar.Show("scroll", "0A84FF")     ; 蓝条：和 normal 绿 / visual 紫区分
        Util.LogInfo("进入滚动模式")
        Util.Tip("滚动模式：j k 三行 / d u 半屏 / f b 翻页 / g G 首尾 / Esc 退出", 1600)
    }

    static Leave(*) {
        if (Modes.Current != "scroll")
            return
        Modes.Leave()
        ModeBar.Hide()
        Util.LogInfo("离开滚动模式，回主模式")
        Util.Tip(0, 0)
    }

    ; 一次滚 n 格：Send 的重复语法 "{WheelDown 3}"
    ;
    ; 关键坑（真机踩到）：滚轮消息是由 **鼠标指针所在窗口** 收的，不是前台窗口。
    ; 指针在别处时，键盘注入的 WheelDown 会滚别人（或谁也不滚）。
    ; 所以先把指针挪到当前窗口中间（约 1/3 高度处），滚完再挪回去。
    ; 关掉这个行为：[Scroll] MovePointer=0（此时要求你自己把指针停在目标窗口上）。
    static Wheel(name, n) {
        if (n < 1)
            n := 1
        if (!Config.Bool("Scroll", "MovePointer", 1)) {
            Send("{" name " " n "}")
            return
        }
        MouseGetPos(&mx, &my)
        try {
            WinGetClientPos(&wx, &wy, &ww, &wh, "A")
            MouseMove(wx + ww // 2, wy + wh // 3, 0)
            Send("{" name " " n "}")
        } finally {
            MouseMove(mx, my, 0)
        }
    }
}
