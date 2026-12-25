; ============================================================
; modules/Vim.ahk —— normal / visual 两个模式
;
; Visual 选区通过 NativeSelection Facade 驱动；控件能力由 Provider 探测并选择。
; Vim 不直接依赖 Win32 / UIA / IA2 等底层接口。
; normal 模式保留原有 Send 导航和编辑行为。
; ============================================================

class Vim {
    static Redo := "^+z"
    static Bar := true
    static Binds := 0
    static VisualBinds := 0

    static FreeNormalLower := "cfmnqrtz"
    static FreeNormalUpper := "BDEFJKMNQRTUWZ"
    static FreeVisualLower := "acdfgimnopqrstuvz"
    static FreeVisualUpper := "ABCDEFGIJKMNOPQRSTUVWXYZ"

    static Pending := ""
    static PendingTimer := 0
    static ChordMs := 300

    static Declare() {
        if (!Config.Bool("Vim", "Enabled", 1))
            return
        Vim.Redo := Config.Get("Vim", "RedoKey", "^+z")
        Vim.Bar := Config.Bool("Vim", "ModeBar", 1)
        Vim.ChordMs := Config.Num("Vim", "GGTimeout", 300)

        Modes.OnLeave("normal", (*) => Vim.Leave())
        Modes.OnLeave("visual", (*) => Vim.Leave())

        normal := {
            enter:      {key: "^[", desc: "进入 normal 模式（normal/visual 里按=回主模式）", mode: "*", fn: (*) => Vim.Toggle()},
            leave:      {key: "Esc", desc: "normal：退出到主模式", fn: (*) => Vim.Leave()},
            left:       {key: "h", desc: "normal：左移一格", fn: (*) => Vim.Go("{Left}")},
            down:       {key: "j", desc: "normal：下移一行", fn: (*) => Vim.Go("{Down}")},
            up:         {key: "k", desc: "normal：上移一行", fn: (*) => Vim.Go("{Up}")},
            right:      {key: "l", desc: "normal：右移一格", fn: (*) => Vim.Go("{Right}")},
            wordRight:  {key: "w", desc: "normal：下一个词首（dw 时为删词）", fn: (*) => Vim.WordRightOrDelWord()},
            wordEnd:    {key: "e", desc: "normal：词尾", fn: (*) => Vim.Go("^{Right}{Left}")},
            wordLeft:   {key: "b", desc: "normal：上一个词首", fn: (*) => Vim.Go("^{Left}")},
            lineStart:  {key: "0|+H", desc: "normal：行首（0 或 H）", fn: (*) => Vim.Go("{Home}")},
            lineEnd:    {key: "+4|+L", desc: "normal：行尾（$ 或 L）", fn: (*) => Vim.Go("{End}")},
            del:        {key: "x", desc: "normal：删一个字符（x）", fn: (*) => Send("{Delete}")},
            backspace:  {key: "X", desc: "normal：退格（X）", fn: (*) => Send("{BackSpace}")},
            insertChar: {key: "s", desc: "normal：删当前字符后进插入（s）", fn: (*) => Vim.InsertChar()},
            insertLine: {key: "S", desc: "normal：删整行后进插入（S）", fn: (*) => Vim.InsertLine()},
            docTop:     {key: "g", desc: "normal：gg 到文档首行（连击）", fn: (*) => Vim.PressG()},
            docEnd:     {key: "G", desc: "normal：到文档末行（G）", fn: (*) => Vim.Go("^{End}")},
            delChord:   {key: "d", desc: "normal：dd 删整行 / dw 删词（连击）", fn: (*) => Vim.PressD()},
            yankLine:   {key: "y", desc: "normal：复制整行（y）", fn: (*) => Vim.YankLine()},
            yankLineBig:{key: "Y", desc: "normal：复制整行（Y）", fn: (*) => Vim.YankLine()},
            paste:      {key: "p", desc: "normal：粘贴", fn: (*) => Send("^v")},
            pasteBig:   {key: "P", desc: "normal：粘贴（P）", fn: (*) => Send("^v")},
            undo:       {key: "u", desc: "normal：撤销（u）", fn: (*) => Send("^z")},
            redo:       {key: "^r", desc: "normal：重做（Ctrl+r）", fn: (*) => Vim.RedoNow()},
            insert:     {key: "i", desc: "normal：i 回主模式", fn: (*) => Vim.Edit("")},
            append:     {key: "a", desc: "normal：a 右一格后回主模式", fn: (*) => Vim.Edit("{Right}")},
            insertHome: {key: "I", desc: "normal：I 到行首后回主模式", fn: (*) => Vim.Edit("{Home}")},
            appendEnd:  {key: "A", desc: "normal：A 到行尾后回主模式", fn: (*) => Vim.Edit("{End}")},
            openBelow:  {key: "o", desc: "normal：o 下方开路后回主模式", fn: (*) => Vim.OpenBelow()},
            openAbove:  {key: "O", desc: "normal：O 上方开路后回主模式", fn: (*) => Vim.OpenAbove()},
            changeEnd:  {key: "C", desc: "normal：C 剪切到行尾后回主模式", fn: (*) => Vim.ChangeEnd()},
            visual:     {key: "v", desc: "normal：进 visual（按字符）", fn: (*) => Vim.VisualChar()},
            visualLine: {key: "V", desc: "normal：进 visual（整行）", fn: (*) => Vim.VisualLine()}
        }

        visual := {
            left:       {key: "h", desc: "visual：左选一格", fn: (*) => Vim.Sel("{Left}")},
            down:       {key: "j", desc: "visual：下选一行", fn: (*) => Vim.Sel("{Down}")},
            up:         {key: "k", desc: "visual：上选一行", fn: (*) => Vim.Sel("{Up}")},
            right:      {key: "l", desc: "visual：右选一格", fn: (*) => Vim.Sel("{Right}")},
            wordRight:  {key: "w", desc: "visual：选到下一个词首", fn: (*) => Vim.Sel("^{Right}")},
            wordEnd:    {key: "e", desc: "visual：选到词尾", fn: (*) => Vim.Sel("^{Right}+{Left}")},
            wordLeft:   {key: "b", desc: "visual：选到上一个词首", fn: (*) => Vim.Sel("^{Left}")},
            lineStart:  {key: "0|H", desc: "visual：选到行首", fn: (*) => Vim.Sel("{Home}")},
            lineEnd:    {key: "+4|+L", desc: "visual：选到行尾", fn: (*) => Vim.Sel("{End}")},
            yank:       {key: "y", desc: "visual：复制选区后回 normal", fn: (*) => Vim.VisualYank()},
            cut:        {key: "x", desc: "visual：剪切选区后回 normal", fn: (*) => Vim.VisualCut()},
            cancel:     {key: "Esc", desc: "visual：取消选区回 normal", fn: (*) => Vim.VisualEsc()}
        }

        if (Config.Bool("Vim", "Swallow", 1)) {
            KB.SwallowAll(normal, "normal", Vim.FreeNormalLower, Vim.FreeNormalUpper, true, ["0", "+4"])
            KB.SwallowAll(visual, "visual", Vim.FreeVisualLower, Vim.FreeVisualUpper, true, ["0", "+4", "H", "L"])
        }

        Vim.Binds := KB.Bind("vim", {mode: "normal"}, normal)
        Vim.VisualBinds := KB.Bind("vim.visual", {mode: "visual"}, visual)
        Modes.SetResume("normal", () => Vim.Enter())
    }

    static Enter(*) {
        if (Modes.Current = "normal" || Modes.Current = "visual" || Modes.Current = "mouse")
            return
        Vim.Reset()
        Modes.Enter("normal")
        Vim.ShowBar("normal")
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
        Modes.Leave()
        ModeBar.Hide()
        Util.Log("离开 normal/visual，回主模式")
        Util.Tip(0, 0)
    }

    static VisualChar(*) {
        if (!NativeSelection.Begin()) {
            Util.Tip("Visual 不可用：" NativeSelection.Error, 3000)
            return
        }
        Vim.BeginVisual()
    }

    static VisualLine(*) {
        if (!NativeSelection.Begin()) {
            Util.Tip("Visual 不可用：" NativeSelection.Error, 3000)
            return
        }
        if (!NativeSelection.SelectLine()) {
            err := NativeSelection.Error
            NativeSelection.End()
            Util.Tip("Visual 不可用：" err, 3000)
            return
        }
        Vim.BeginVisual()
    }

    static BeginVisual(*) {
        Modes.Enter("visual")
        Vim.ShowBar("visual")
        Util.Log("进入 visual 模式（Provider: " NativeSelection.ProviderName "）")
        Util.Tip("visual：hjkl 移动 / H L 行首行尾 / y 复制 / x 剪切 / Esc 取消", 1600)
    }

    static Sel(spec) {
        if (!NativeSelection.Move(spec)) {
            err := NativeSelection.Error
            NativeSelection.End()
            if (Modes.Current = "visual")
                Vim.LeaveVisual()
            Util.Tip("Visual 已终止：" (err != "" ? err : "选区操作失败"), 3000)
        }
    }

    static LeaveVisual(*) {
        NativeSelection.End()
        Modes.To("normal", "vis-exit")
        Vim.ShowBar("normal")
        Util.Tip(0, 0)
    }

    static Reset() {
        NativeSelection.End()
        Vim.ClearPending()
    }

    static ShowBar(state) {
        if (Vim.Bar)
            ModeBar.Show(state)
        return 1
    }

    static Go(keys) {
        if (keys != "")
            Send(keys)
    }

    ; ---- 和弦（gg / dd / dw）：首键挂起 ChordMs，二键判定；超时清挂起 ----
    static PressG() {
        if (Vim.Pending = "g") {
            Vim.ClearPending()
            Vim.Go("^{Home}")
            return
        }
        Vim.ArmChord("g")
    }

    static PressD() {
        if (Vim.Pending = "d") {
            Vim.ClearPending()
            Vim.DeleteLine()
            return
        }
        Vim.ArmChord("d")
    }

    static WordRightOrDelWord() {
        if (Vim.Pending = "d") {
            Vim.ClearPending()
            Vim.DeleteWord()
            return
        }
        Vim.Go("^{Right}")
    }

    static ArmChord(k) {
        Vim.ClearPending()
        Vim.Pending := k
        Vim.PendingTimer := SetTimer(ObjBindMethod(Vim, "ClearPending"), -Vim.ChordMs)
    }

    static ClearPending(*) {
        if (Vim.PendingTimer) {
            SetTimer(Vim.PendingTimer, 0)
            Vim.PendingTimer := 0
        }
        Vim.Pending := ""
    }

    static InsertChar() {
        Send("{Delete}")
        Vim.Leave()
    }

    static InsertLine() {
        Send("{Home}")
        Sleep(15)
        Send("+{End}")
        Send("{Delete}")
        Vim.Leave()
    }

    static DeleteLine() {
        Send("{Home}")
        Sleep(15)
        Send("+{End}")
        Send("{Delete}")
    }

    static DeleteWord() {
        Send("+^{Right}")
        Sleep(15)
        Send("{Delete}")
    }

    static Edit(keys) {
        if (keys != "")
            Send(keys)
        Vim.Leave()
    }

    static OpenBelow(*) {
        Send("{End}")
        Sleep(20)
        Send("+{Enter}")
        Vim.Leave()
    }

    static OpenAbove(*) {
        Send("{Home}")
        Sleep(20)
        Send("+{Enter}")
        Send("{Up}")
        Vim.Leave()
    }

    static ChangeEnd(*) {
        Send("+{End}")
        Send("^x")
        Vim.Leave()
    }

    static YankLine(*) {
        Send("{Home}")
        Sleep(20)
        Send("+{End}")
        Send("^c")
        Send("{Left}")
    }

    static RedoNow(*) {
        Send(Vim.Redo = "" ? "^+z" : Vim.Redo)
    }

    static VisualYank(*) {
        if (!NativeSelection.Copy()) {
            Util.Tip("复制选区失败", 2000)
            return
        }
        NativeSelection.Collapse()
        Vim.LeaveVisual()
    }

    static VisualCut(*) {
        if (!NativeSelection.Cut()) {
            Util.Tip("剪切选区失败", 2000)
            return
        }
        Vim.LeaveVisual()
    }

    static VisualEsc(*) {
        NativeSelection.Collapse()
        Vim.LeaveVisual()
    }
}

Modules.Register(Vim)
