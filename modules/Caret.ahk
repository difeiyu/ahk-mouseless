; ============================================================
; modules/Caret.ahk —— 插入符标记的模式接线（v1.8.4）
;
; 这个模块**不做任何检测/绘制**，只干三件事（全部是"接线"）：
;   1. 模式进出：normal / visual 显示标记，离开任何一个就收掉
;      （Modes.On(mode).Enter / Modes.On("*").Leave —— 项目统一入口，
;       模块自己不许去改 Modes.Current）
;   2. 切窗口：焦点变了先收掉（旧窗口的插入符已经不该有标记了）；
;      如果新窗口还记得模式，Core 会重新进 normal → 上一条的 Enter 再把它显示回来
;   3. 开关：主模式里 Ctrl+Alt+C 手动开关（平时不用管，出问题时的逃生门）
;
; 真正的实现在 lib\CaretMarker.ahk（检测链、绘制层、节流都在那儿）。
; 为什么拆两层：lib 里是"能力"，modules 里是"什么时候用"—— 和
; Indicator/DragWin 的分层保持一致，别的模块也能直接调 CaretMarker.Show()。
;
; 配置：
;   [Modules] Caret=0        整块停用
;   [Caret]   Enabled=0      只关标记（热键还在，随时能开回来）
; ============================================================

class Caret {
    static Binds := 0
    static FocusSub := 0

    static Declare() {
        if (!CaretMarker.Init())
            return                          ; [Caret] Enabled=0

        ; ---- 1. 模式进出 ----
        for m in CaretMarker.ActiveModes
            Modes.On(m).Enter(Caret.Hook(m))
        Modes.On("*").Leave((ctx) => CaretMarker.Hide())

        ; ---- 2. 切窗口先收掉 ----
        Caret.FocusSub := Events.On("focus", (e) => CaretMarker.Hide())

        ; ---- 3. 开关（只在主模式，不占 normal/visual 的键）----
        Caret.Binds := KB.Bind("caret", {}, {
            toggle: {key: "^!c", desc: "开关插入符标记（Caret）"
                    , mode: "base", fn: (*) => CaretMarker.Toggle()}
        })

        Util.Log("Caret 模块：已接线（模式 " Caret.ModeText() "，热键 Ctrl+Alt+C）")
    }

    ; 每个模式一个独立闭包（循环变量会被所有闭包共享，必须按值包一层）
    static Hook(mode) => (ctx) => Caret.OnEnter(mode)

    static OnEnter(mode) {
        if (!CaretMarker.Wants(mode))
            return
        CaretMarker.Show(mode)
    }

    static ModeText() {
        out := ""
        for m in CaretMarker.ActiveModes
            out .= (out = "" ? "" : ",") m
        return out
    }
}

; v1.7.0 起自注册（Core 不再手写 Declare 清单）
Modules.Register(Caret)
