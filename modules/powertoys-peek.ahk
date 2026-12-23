; ============================================================
; modules/powertoys-peek.ahk —— PowerToys「速览」（Peek）窗口的键盘支持
;
; 这个模块是 T2 的验收样本：它要解决的**不是**功能，而是"窗口身份怎么认"。
;
; 旧实现（v1.6.3）的两个问题：
;   1) 只按进程名匹配：{app: "PowerToys.Peek.UI.exe"}
;      本机实测（2026-12-22）：这个进程**同时有 5 个顶层窗口**
;        WinUIDesktopWin32WindowClass  [速览]            480x708   ← 只有这个是目标
;        MediaPlayer SMTC window - {8C5FCDFE-…}          136x38
;        MediaPlayer SMTC window - {C50A9598-…}          136x38
;        MSCTFIME UI                                       0x0
;        IME                                               0x0
;      于是"按 exe 判"= 5 个窗口全中，行为不可预测；
;   2) 它把 Explorer.Binds 覆盖掉了（`Explorer.Binds := KB.Bind(...)`）——
;      一个模块改另一个模块的静态字段，资源管理器的键位表会被换成 Peek 的。
;
; 现在：默认规则 = exe **且** class 的组合（本机唯一），
;       并且规则可以在 match.ini 里覆盖/锁定，设置台「应用匹配」页能看见判定过程：
;         [Match]
;         peek=exe:PowerToys.Peek.UI.exe&class:WinUIDesktopWin32WindowClass
;
; 键位（PowerToys Peek 自己的键很少，实测 Esc 关闭、滚轮滚动，所以只做这些）：
;   Esc / q  关闭速览
;   j / k    下 / 上滚动（发滚轮，Peek 认滚轮）
; 开关：[Peek] Enabled=1
; ============================================================

class Peek {
    static Binds := 0

    ; 本机实测的唯一身份：exe + class（标题"速览"随系统语言变，只作辅助，不进规则）
    static DefaultRule => "exe:PowerToys.Peek.UI.exe&class:WinUIDesktopWin32WindowClass"
    static Rule() => MatchRules.Get("peek", Peek.DefaultRule)

    static Declare() {
        if (!Config.Bool("Peek", "Enabled", 1))
            return
        rule := Peek.Rule()
        Peek.Binds := KB.Bind("peek", {app: rule}, {
            close:      {key: "Esc", desc: "速览：关闭", fn: (*) => Peek.Close()},
            quit:       {key: "q",   desc: "速览：关闭（q）", fn: (*) => Peek.Close()},
            scrollDown: {key: "j",   des: "速览：向下滚动", fn: (*) => Send("{Down}")},
            scrollUp:   {key: "k",   desc: "速览：向上滚动", fn: (*) => Send("{Up}")},
        })
        try Util.Log("Peek 匹配规则=" rule)
    }

    static Close(*) {
        Send("{Esc}")
    }
}
; v1.7.0：自注册（Core 不再手写 Declare 清单）
Modules.Register(Peek)
