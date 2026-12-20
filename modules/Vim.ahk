; ============================================================
; modules/Vim.ahk —— normal / visual 两个模式
;
; 不模拟剪贴板取词。模式切换全靠热键，没有任何自动判断：
;     Ctrl+[   → 进 normal（在 normal / visual 里按 = 回主模式，等于 vim 的 Ctrl+[）
;     Esc      → normal 回主模式；visual 回 normal
;     v / V    → 只能在 normal 里进 visual（V 先选中整行）
;
; 没绑的裸键在 normal / visual 里一律"无反应"（防误触）：
;   只吞 a-z / A-Z / 0-9（以及它们的 Shift 形），带 Ctrl / Alt / Win 的组合
;   照常透传 —— 否则 Ctrl+Z、Alt+Tab 也会被吃掉。想关掉：[Vim] Swallow=0。
;
; v1.4.1 的两处按用户要求改动：
;   · 去掉 gg / G（单 g 的 300ms 等待一起删掉，g 现在只是被吞键）
;   · 行首 / 行尾除了 0 / $，多了 H / L 两个别名（H=Home、L=行末那一头）：
;     normal 里 H / L 就是 Shift+h / Shift+l；visual 里正好是"选到行首/行尾"
;
; 从 vieuxtemps/windows-vim-mode 只取思路，不搬代码：
;   · o / O 用 Shift+Enter 开路，躲开编辑器 / Word 的自动缩进
;   · y / Y 复制整行后补一个 {Left}，否则光标会停在行尾后一位
;   · visual 不真按 Shift：每个动作直接发带 + 的版本
;     （我们的 Shift 是鼠标模式的慢速键，不能占住）
;   · visual 取消选择按"最后一次移动的反方向"补一个方向键（看 Vim.Dir）
;   · Ctrl+R 有两个流派（^+z 多数程序 / ^y Office），放 config 里切，不写死
; ============================================================

class Vim {
    static Dir := ""                 ; left / right / up / down：visual 里 Esc 靠它决定往哪边收
    static Redo := "^+z"
    static Bar := true               ; 顶部模式条（[Vim] ModeBar）
    static Binds := 0
    static VisualBinds := 0

    ; 没绑定的裸键（往下面两张表里加键时，记得把对应的字从这里删掉；
    ; 忘了也不会错乱：KB.Noop 发现撞键会直接报错，启动时就看得见）
    static FreeNormalLower := "cdfgmnqrstz"
    static FreeNormalUpper := "BDEFGJKMNQRSTUWZ"
    static FreeVisualLower := "acdfgimnopqrstuvz"
    static FreeVisualUpper := "ABCDEFGIJKMNOPQRSTUVWXYZ"

    static Declare() {
        if (!Config.Bool("Vim", "Enabled", 1))
            return
        Vim.Redo := Config.Get("Vim", "RedoKey", "^+z")
        Vim.Bar := Config.Bool("Vim", "ModeBar", 1)

        ; 切窗口自动回主模式（v1.4.5）：登记 normal / visual 的退出函数
        Modes.OnLeave("normal", (*) => Vim.Leave())
        Modes.OnLeave("visual", (*) => Vim.Leave())

        ; ---- normal：一个键只在这里写一次 ----
        normal := {
            ; 进出（mode:"*" = 主模式里也能按）
            enter:      {key: "^[", desc: "进入 normal 模式（normal/visual 里按=回主模式）"
                        , mode: "*", fn: (*) => Vim.Toggle()},
            leave:      {key: "Esc", desc: "normal：退出到主模式", fn: (*) => Vim.Leave()},

            ; 移动（Dir 是给 visual 的 Esc 用的，normal 里只是顺手记一下）
            left:       {key: "h", desc: "normal：左移一格", fn: (*) => Vim.Go("{Left}", "left")},
            down:       {key: "j", desc: "normal：下移一行", fn: (*) => Vim.Go("{Down}", "down")},
            up:         {key: "k", desc: "normal：上移一行", fn: (*) => Vim.Go("{Up}", "up")},
            right:      {key: "l", desc: "normal：右移一格", fn: (*) => Vim.Go("{Right}", "right")},
            wordRight:  {key: "w", desc: "normal：下一个词首", fn: (*) => Vim.Go("^{Right}", "right")},
            wordEnd:    {key: "e", desc: "normal：词尾（^→ 再退一格）", fn: (*) => Vim.Go("^{Right}{Left}", "right")},
            wordLeft:   {key: "b", desc: "normal：上一个词首", fn: (*) => Vim.Go("^{Left}", "left")},
            ; 行首 / 行尾：0 与 $（Shift+4）保留，另加 H / L 两个别名
            lineStart:  {key: "0|+H", desc: "normal：行首（0 或 H）", fn: (*) => Vim.Go("{Home}", "left")},
            lineEnd:    {key: "+4|+L", desc: "normal：行尾（$ 或 L）", fn: (*) => Vim.Go("{End}", "right")},

            ; 编辑（都留在 normal）
            del:        {key: "x", desc: "normal：删一个字符（x）", fn: (*) => Send("{Delete}")},
            backspace:  {key: "X", desc: "normal：退格（X）", fn: (*) => Send("{BackSpace}")},
            yankLine:   {key: "y", desc: "normal：复制整行（y）", fn: (*) => Vim.YankLine()},
            yankLineBig:{key: "Y", desc: "normal：复制整行（Y）", fn: (*) => Vim.YankLine()},
            paste:      {key: "p", desc: "normal：粘贴（Windows 无光标后，等同 P）", fn: (*) => Send("^v")},
            pasteBig:   {key: "P", desc: "normal：粘贴（P）", fn: (*) => Send("^v")},
            undo:       {key: "u", desc: "normal：撤销（u）", fn: (*) => Send("^z")},
            redo:       {key: "^r", desc: "normal：重做（Ctrl+r）", fn: (*) => Vim.RedoNow()},

            ; 编辑完就回主模式（vim 的 i / a / I / A / o / O / C）
            insert:     {key: "i", desc: "normal：i 回主模式", fn: (*) => Vim.Edit("")},
            append:     {key: "a", desc: "normal：a 右一格后回主模式", fn: (*) => Vim.Edit("{Right}")},
            insertHome: {key: "I", desc: "normal：I 到行首后回主模式", fn: (*) => Vim.Edit("{Home}")},
            appendEnd:  {key: "A", desc: "normal：A 到行尾后回主模式", fn: (*) => Vim.Edit("{End}")},
            openBelow:  {key: "o", desc: "normal：o 下方开路后回主模式（Shift+Enter）", fn: (*) => Vim.Edit("{End}+{Enter}")},
            openAbove:  {key: "O", desc: "normal：O 上方开路后回主模式（Shift+Enter）", fn: (*) => Vim.Edit("{Home}+{Enter}{Up}")},
            changeEnd:  {key: "C", desc: "normal：C 剪切到行尾后回主模式", fn: (*) => Vim.Edit("+{End}^x")},

            ; 进 visual（只能从这里进，没有别的入口）
            visual:     {key: "v", desc: "normal：进 visual（按字符）", fn: (*) => Vim.Visual("")},
            visualLine: {key: "V", desc: "normal：进 visual（整行）", fn: (*) => Vim.Visual("{Home}+{End}", "right")},
        }

        ; ---- visual：同一套移动，只是每个动作带 +（不真按 Shift） ----
        visual := {
            left:       {key: "h", desc: "visual：左选一格", fn: (*) => Vim.Go("+{Left}", "left")},
            down:       {key: "j", desc: "visual：下选一行", fn: (*) => Vim.Go("+{Down}", "down")},
            up:         {key: "k", desc: "visual：上选一行", fn: (*) => Vim.Go("+{Up}", "up")},
            right:      {key: "l", desc: "visual：右选一格", fn: (*) => Vim.Go("+{Right}", "right")},
            wordRight:  {key: "w", desc: "visual：选到下一个词首", fn: (*) => Vim.Go("+^{Right}", "right")},
            wordEnd:    {key: "e", desc: "visual：选到词尾", fn: (*) => Vim.Go("+^{Right}+{Left}", "right")},
            wordLeft:   {key: "b", desc: "visual：选到上一个词首", fn: (*) => Vim.Go("+^{Left}", "left")},
            ; 行首 / 行尾一定要带 dir：Vim.Collapse 靠"最后一次移动的反方向"收选区，
            ; 不带的话 0/$/H/L 之后按 Esc（或 y 之后的自动收）就收不掉选区
            lineStart:  {key: "0|H", desc: "visual：选到行首（0 或 H）", fn: (*) => Vim.Go("+{Home}", "left")},
            lineEnd:    {key: "+4|+L", desc: "visual：选到行尾（$ 或 L）", fn: (*) => Vim.Go("+{End}", "right")},
            yank:       {key: "y", desc: "visual：复制选区后回 normal", fn: (*) => Vim.VisualYank()},
            cut:        {key: "x", desc: "visual：剪切选区后回 normal", fn: (*) => Vim.VisualCut()},
            cancel:     {key: "Esc", desc: "visual：取消选区回 normal", fn: (*) => Vim.VisualEsc()},
        }

        if (Config.Bool("Vim", "Swallow", 1)) {
            ; 0 与 Shift+4 已经绑给行首/行尾，别当吞键；
            ; visual 里 H / L 就是"选到行首/行尾"，也不能被吞键顶掉
            ; （v1.4.3：H、L 曾经既在 FreeVisualUpper 里、又是真实绑定，
            ;   归一化成 "+h"/"+l" 后正好撞车，必须在跳过名单里）
            KB.SwallowAll(normal, "normal", Vim.FreeNormalLower, Vim.FreeNormalUpper, true, ["0", "+4"])
            KB.SwallowAll(visual, "visual", Vim.FreeVisualLower, Vim.FreeVisualUpper, true, ["0", "+4", "H", "L"])
        }

        Vim.Binds := KB.Bind("vim", {mode: "normal"}, normal)
        Vim.VisualBinds := KB.Bind("vim.visual", {mode: "visual"}, visual)
    }

    ; ---------- 模式切换（全部由热键驱动，没有任何自动判断） ----------
    static Enter(*) {
        if (Modes.Current = "normal" || Modes.Current = "visual" || Modes.Current = "mouse")
            return
        Vim.Reset()
        Modes.Current := "normal"
        Vim.ShowBar("normal")
        Modes.Watch()                   ; v1.4.5：切窗口就自动回主模式
        Util.Log("进入 normal 模式")
        Util.Tip("normal：hjkl 移动 / H L 行首行尾 / v 或 V 进 visual / Esc 回主模式", 1600)
    }

    static Toggle(*) {
        if (Modes.Current = "normal" || Modes.Current = "visual")
            Vim.Leave()
        else
            Vim.Enter()
    }

    static Leave(*) {
        if (Modes.Current != "normal" && Modes.Current != "visual")
            return
        Vim.Reset()
        Modes.Current := "base"
        ModeBar.Hide()
        Modes.Unwatch()
        Util.Log("离开 normal/visual，回主模式")
        Util.Tip(0, 0)
    }

    static Visual(sel := "", dir := "") {
        if (sel != "")
            Send(sel)
        Vim.Reset()
        if (dir != "")
            Vim.Dir := dir
        Modes.Current := "visual"
        Vim.ShowBar("visual")
        Modes.Watch()
        Util.Log("进入 visual 模式")
        Util.Tip("visual：hjkl web 选区 / H L 到行首行尾 / y 复制 / x 剪切 / Esc 取消", 1600)
    }

    static LeaveVisual(*) {
        Vim.Reset()
        Modes.Current := "normal"
        Vim.ShowBar("normal")
        Util.Tip(0, 0)
    }

    ; 光标方框（v1.4.5 起**删除**）：v1.4.4 用 SetSystemCursor 把 normal 换成空心方框、
    ; visual 换成实心方框，换的其实是**鼠标指针**。用户实测：在输入框里看到的
    ; 还是原来那套指针/插入符，"空心/实心"一点提示作用都没有，反而显得脏。
    ; 所以这一版把 box_hollow.cur / box_solid.cur、Indicator 的两个状态、
    ; [Vim] Cursor 开关全部撤掉。模式提示只剩顶部那条 ModeBar。

    static Reset() {
        Vim.Dir := ""
    }

    ; 顶部模式条（[Vim] ModeBar=0 时只改状态，不开窗口）
    static ShowBar(state) {
        if (Vim.Bar)
            ModeBar.Show(state)
        return 1
    }

    ; ---------- 动作 ----------
    static Go(keys, dir := "") {
        if (dir != "")
            Vim.Dir := dir
        if (keys != "")
            Send(keys)
    }

    ; 编辑类：做完就回主模式
    static Edit(keys) {
        if (keys != "")
            Send(keys)
        Vim.Leave()
    }

    static YankLine(*) => Send("{Home}+{End}^c{Left}")

    static RedoNow(*) {
        Send(Vim.Redo = "" ? "^+z" : Vim.Redo)
    }

    ; ---------- visual 收尾 ----------
    static VisualYank(*) {
        Send("^c")
        Vim.Collapse()                  ; 复制不改变选区，得自己收
        Vim.LeaveVisual()
    }

    static VisualCut(*) {
        Send("^x")                      ; 剪切会自己收掉选区，不用 Collapse
        Vim.LeaveVisual()
    }

    static VisualEsc(*) {
        Vim.Collapse()
        Vim.LeaveVisual()
    }

    ; 收选区：按"最后一次移动的反方向"发一个方向键
    ; （Windows 里按方向键会把选区收向那一头；直接发 Shift 的松开是收不掉的）
    static Collapse() {
        d := Vim.Dir
        Vim.Dir := ""
        switch d {
            case "left":  Send("{Right}")
            case "right": Send("{Left}")
            case "up":    Send("{Down}")
            case "down":  Send("{Up}")
        }
    }
}
