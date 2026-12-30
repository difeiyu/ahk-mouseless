; ============================================================
; modules/Vim.ahk —— normal / visual 两个模式
;
; Visual 选区通过 NativeSelection Facade 驱动；控件能力由 Provider 探测并选择。
; Vim 不直接依赖 Win32 / UIA / IA2 等底层接口。
; normal 模式保留原有 Send 导航和编辑行为。
; ============================================================

#Include ..\lib\VimLineRegister.ahk
#Include ..\lib\VimSession.ahk

class Vim {
    static Redo := "^+z"
    static Bar := true
    static Binds := 0
    static VisualBinds := 0
    static PendingBinds := 0

    ; 阶段2：可取消的 Visual 进入。热键只负责切换到 visual.pending 并入队，
    ; Provider 初始化在下一消息片执行；成功后再重放排队按键。
    static AsyncVisualEnabled := true
    static VisualActions := 0
    static VisualPendingActive := false
    static VisualPendingKind := "char"
    static VisualPendingLines := 1
    static VisualPendingQueue := []
    static PendingInitFn := (*) => Vim.FinishVisualPending()

    ; 可选的应用专属 visual 传输层（当前为 WtMark 的 WT mark/RShift 路径）。
    ; 0 表示走通用 NativeSelection；由外部模块在 Declare 时注册。
    static MarkTransport := 0

    ; 这里的键会交给 KB.SwallowAll 注册为吞键占位；新增同名显式映射时必须从名单移除，否则启动重复绑定校验失败。
    static FreeNormalLower := "fmnqrtz"
    static FreeNormalUpper := "FKMNQRTUZ"
    static FreeVisualLower := "fmnopqrstuvz"
    static FreeVisualUpper := "ACDFIJKMNOPQRSTUVXYZ"

    ; 显式会话所有权：临时按键状态全部在 Vim.Session 中；字段保留为兼容属性，
    ; 现有模块/测试仍可读写 Vim.Pending 等，但实际存储只有一份。
    static Session := VimSession()
    static Pending {
        get => Vim.Session.Pending
        set => Vim.Session.Pending := value
    }
    static LeadCountText {
        get => Vim.Session.LeadCountText
        set => Vim.Session.LeadCountText := value
    }
    static OpPrefixCount {
        get => Vim.Session.OpPrefixCount
        set => Vim.Session.OpPrefixCount := value
    }
    static OpPrefixCountText {
        get => Vim.Session.OpPrefixCountText
        set => Vim.Session.OpPrefixCountText := value
    }
    static MotionCountText {
        get => Vim.Session.MotionCountText
        set => Vim.Session.MotionCountText := value
    }
    static ChordTimer := OneShotTimer((*) => Vim.ClearPending(), "Vim chord timeout")
    static ChordMs := 300

    ; T4 count：前导计数（3w/3j/3G）、操作符前计数（3dw）、操作符后计数（d3w），
    ; 以及 d2iw/d2aw、2diw 等词文本对象计数；visual 覆盖 hjkl/G/gg 与 iw/aw count。
    ; 行尾反向文本对象扩展、段落/括号对象和更多文档操作符组合仍未覆盖。
    static CountTimer := OneShotTimer((*) => Vim.ClearCount(), "Vim count timeout")
    static CountMs := 1200

    static Declare() {
        if (!Config.Bool("Vim", "Enabled", 1))
            return
        Vim.Redo := Config.Get("Vim", "RedoKey", "^+z")
        Vim.Bar := Config.Bool("Vim", "ModeBar", 1)
        Vim.ChordMs := Config.Num("Vim", "GGTimeout", 300)
        Vim.AsyncVisualEnabled := Config.Bool("Vim", "AsyncVisual", 1)

        Modes.OnLeave("normal", (*) => Vim.Leave())
        Modes.OnLeave("visual", (*) => Vim.Leave())
        Modes.Allow("visual.pending")
        Modes.Keep("visual.pending", false)
        Modes.OnLeave("visual.pending", (*) => Vim.AbortVisualPending("focus"))

        normal := {
            enter:      {key: "^[", desc: "进入 normal 模式（normal/visual 里按=回主模式）", mode: "*", fn: (*) => Vim.Toggle()},
            leave:      {key: "Esc", desc: "normal：退出到主模式", fn: (*) => Vim.Leave()},
            left:       {key: "h", desc: "normal：左移（支持 count，如 3h）", fn: (*) => Vim.BasicMove("{Left}")},
            down:       {key: "j", desc: "normal：下移；d/c/y 挂起时支持 dNj/cNj/yNj", fn: (*) => Vim.VerticalMoveOrOperator("j", "{Down}")},
            up:         {key: "k", desc: "normal：上移；d/c/y 挂起时支持 dNk/cNk/yNk", fn: (*) => Vim.VerticalMoveOrOperator("k", "{Up}")},
            right:      {key: "l", desc: "normal：右移（支持 count，如 3l）", fn: (*) => Vim.BasicMove("{Right}")},
            wordRight:  {key: "w", desc: "normal：下一词首；d/c/y 挂起时支持 dw/cw/yw", fn: (*) => Vim.WordRightOrDelWord(false)},
            wordBigObject: {key: "W", desc: "normal：下一 WORD 词首；支持 dW/cW/yW 与 iW/aW 文本对象", fn: (*) => Vim.WordBigSuffix()},
            wordEnd:    {key: "e", desc: "normal：词尾；d/c/y 挂起时支持 de/ce/ye", fn: (*) => Vim.WordEnd(false)},
            wordBigEnd: {key: "E", desc: "normal：上一/当前 WORD 词尾；支持 dE/cE/yE 与 gE", fn: (*) => Vim.WordEnd(true)},
            wordLeft:   {key: "b", desc: "normal：上一词首；d/c/y 挂起时支持 db/cb/yb", fn: (*) => Vim.WordLeftOrOperator(false)},
            wordBigLeft:{key: "B", desc: "normal：上一 WORD 词首；支持 dB/cB/yB", fn: (*) => Vim.WordLeftOrOperator(true)},
            lineStart:  {key: "0|+H", desc: "normal：行首（0 或 H）；计数中 0 为数字", fn: (*) => Vim.PressZeroOrLineStart()},
            lineEnd:    {key: "+4|+L", desc: "normal：行尾（$ 或 L）", fn: (*) => Vim.Go("{End}")},
            del:        {key: "x", desc: "normal：删一个字符（x）", fn: (*) => Vim.DeleteCharKey("{Delete}", "x")},
            backspace:  {key: "X", desc: "normal：退格（X）", fn: (*) => Vim.DeleteCharKey("{BackSpace}", "X")},
            insertChar: {key: "s", desc: "normal：删当前字符后进插入（s）", fn: (*) => Vim.InsertChar()},
            insertLine: {key: "S", desc: "normal：[count]cc/S 删除整行内容后进插入", fn: (*) => Vim.InsertLine()},
            docTop:     {key: "g", desc: "normal：gg 到文档首行；操作符挂起时支持 dgg/cgg/ygg", fn: (*) => Vim.PressG()},
            docEnd:     {key: "G", desc: "normal：到指定/末行；操作符挂起时支持 dG/cG/yG", fn: (*) => Vim.DocEnd()},
            delChord:   {key: "d", desc: "normal：dd 删行 / dw 删词 / diw daw 删词对象", fn: (*) => Vim.PressD()},
            changeChord:{key: "c", desc: "normal：cc 改整行 / ciw caw 改词对象", fn: (*) => Vim.PressC()},
            yankOperator:{key: "y", desc: "normal：yy 复制整行 / yiw yaw 复制词对象", fn: (*) => Vim.PressY()},
            yankLineBig:{key: "Y", desc: "normal：复制整行（Y）", fn: (*) => Vim.YankLine()},
            paste:      {key: "p", desc: "normal：行寄存器下方粘贴；字符/外部剪贴板回退 Ctrl+V", fn: (*) => Vim.PasteAfter()},
            pasteBig:   {key: "P", desc: "normal：行寄存器上方粘贴；字符/外部剪贴板回退 Ctrl+V", fn: (*) => Vim.PasteBefore()},
            undo:       {key: "u", desc: "normal：撤销（u）", fn: (*) => Send("^z")},
            redo:       {key: "^r", desc: "normal：重做（Ctrl+r）", fn: (*) => Vim.RedoNow()},
            insert:     {key: "i", desc: "normal：i 回主模式；d/c/y 后为 iw 文本对象前缀", fn: (*) => Vim.PressTextPrefix("i")},
            append:     {key: "a", desc: "normal：a 右一格后回主模式；d/c/y 后为 aw 文本对象前缀", fn: (*) => Vim.PressTextPrefix("a")},
            insertHome: {key: "I", desc: "normal：I 到行首后回主模式", fn: (*) => Vim.Edit("{Home}")},
            appendEnd:  {key: "A", desc: "normal：A 到行尾后回主模式", fn: (*) => Vim.Edit("{End}")},
            openBelow:  {key: "o", desc: "normal：o 下方开路后回主模式", fn: (*) => Vim.OpenBelow()},
            openAbove:  {key: "O", desc: "normal：O 上方开路后回主模式", fn: (*) => Vim.OpenAbove()},
            changeEnd:  {key: "C", desc: "normal：[count]C 删除到第 N 行行尾后进插入", fn: (*) => Vim.ChangeEnd()},
            deleteEnd:  {key: "D", desc: "normal：[count]D 删除到第 N 行行尾", fn: (*) => Vim.DeleteEnd()},
            joinLines:  {key: "J", desc: "normal：[count]J 连接行（gJ 原样连接）", fn: (*) => Vim.PressJ()},
            visual:     {key: "v", desc: "normal：进 visual（按字符）", fn: (*) => Vim.VisualChar()},
            visualLine: {key: "V", desc: "normal：进 visual（整行；支持 2V 选 N 行）", fn: (*) => Vim.VisualLine()}
        }

        ; 1-9 是 count 前缀；0 仍由 lineStart 动作处理，在已有计数时追加数字。
        loop 9 {
            digit := A_Index
            actionName := "count" digit
            normal.%actionName% := {
                key: digit,
                desc: "normal：count 前缀 " digit,
                fn: Vim.CountHandler(digit)
            }
        }

        visual := {
            left:       {key: "h", desc: "visual：左选（支持 count，如 3h）", fn: (*) => Vim.VisualMove("{Left}")},
            down:       {key: "j", desc: "visual：下选（支持 count，如 3j）", fn: (*) => Vim.VisualMove("{Down}")},
            up:         {key: "k", desc: "visual：上选（支持 count，如 3k）", fn: (*) => Vim.VisualMove("{Up}")},
            right:      {key: "l", desc: "visual：右选（支持 count，如 3l）", fn: (*) => Vim.VisualMove("{Right}")},
            wordRight:  {key: "w", desc: "visual：选到下一个词首（支持 count，如 2w）；iw/aw 后选择对应文本对象", fn: (*) => Vim.VisualWordRight(false)},
            wordBigObject: {key: "W", desc: "visual：选到下一 WORD 词首；iW/aW 选择 WORD 文本对象", fn: (*) => Vim.VisualWordRight(true)},
            wordEnd:    {key: "e", desc: "visual：选到词尾（支持 count，如 2e）；ge 选到前一词尾", fn: (*) => Vim.VisualWordEnd(false)},
            wordBigEnd: {key: "E", desc: "visual：选到 WORD 词尾；gE 选到前一 WORD 词尾", fn: (*) => Vim.VisualWordEnd(true)},
            wordLeft:   {key: "b", desc: "visual：选到上一个词首（支持 count，如 2b）", fn: (*) => Vim.VisualWordLeft(false)},
            wordBigLeft:{key: "B", desc: "visual：选到上一个 WORD 词首（支持 count）", fn: (*) => Vim.VisualWordLeft(true)},
            gePrefix:   {key: "g", desc: "visual：ge 向后词尾前缀", fn: (*) => Vim.VisualPressG()},
            textInner:  {key: "i", desc: "visual：iw 内部词文本对象前缀", fn: (*) => Vim.PressTextPrefix("i")},
            textAround: {key: "a", desc: "visual：aw 外部词文本对象前缀", fn: (*) => Vim.PressTextPrefix("a")},
            lineStart:  {key: "0|H", desc: "visual：选到行首；count 中的 0 追加数字", fn: (*) => Vim.PressVisualZeroOrLineStart()},
            lineEnd:    {key: "+4|+L", desc: "visual：选到行尾", fn: (*) => Vim.Sel("{End}")},
            docEnd:     {key: "G", desc: "visual：选到指定/末行（支持 NG）", fn: (*) => Vim.VisualDocEnd()},
            yank:       {key: "y", desc: "visual：复制选区后回 normal", fn: (*) => Vim.VisualYank()},
            cut:        {key: "x", desc: "visual：剪切选区后回 normal", fn: (*) => Vim.VisualCut()},
            deleteSel:  {key: "d", desc: "visual：删除选区并回 base 输入模式", fn: (*) => Vim.VisualDelete()},
            changeSel:  {key: "c", desc: "visual：删除选区并进入 base；行级 Vc 折叠为空行", fn: (*) => Vim.VisualChange()},
            cancel:     {key: "Esc", desc: "visual：取消选区回 normal", fn: (*) => Vim.VisualEsc()}
        }

        loop 9 {
            digit := A_Index
            actionName := "count" digit
            visual.%actionName% := {
                key: digit,
                desc: "visual：count 前缀 " digit,
                fn: Vim.CountHandler(digit)
            }
        }

        normalDigitSkip := ["0", "+4"]
        loop 9
            normalDigitSkip.Push(String(A_Index))
        visualDigitSkip := ["0", "+4", "H", "L"]
        loop 9
            visualDigitSkip.Push(String(A_Index))

        ; 先冻结原始动作表，再给 visual 追加吞键行；pending 表只复制真实动作。
        Vim.VisualActions := {}
        for name in visual.OwnProps() {
            spec := visual.%name%
            if (spec.HasOwnProp("fn"))
                Vim.VisualActions.%name% := spec
        }
        pending := {}
        for name in Vim.VisualActions.OwnProps()
            pending.%name% := {key: Vim.VisualActions.%name%.key
                , desc: "Visual 初始化中：" Vim.VisualActions.%name%.desc
                , fn: Vim.PendingVisualAction(name)}
        ; visual 原本就有 cancel（Esc）；pending 下改成取消初始化，不能再加第二个 Esc 声明。
        pending.cancel := {key: "Esc", desc: "取消 Visual 初始化并回 normal"
            , fn: (*) => Vim.CancelVisualPending()}

        if (Config.Bool("Vim", "Swallow", 1)) {
            KB.SwallowAll(normal, "normal", Vim.FreeNormalLower, Vim.FreeNormalUpper, true, normalDigitSkip)
            KB.SwallowAll(visual, "visual", Vim.FreeVisualLower, Vim.FreeVisualUpper, true, visualDigitSkip)
            KB.SwallowAll(pending, "visual.pending", Vim.FreeVisualLower, Vim.FreeVisualUpper, true, visualDigitSkip)
        }

        Vim.Binds := KB.Bind("vim", {mode: "normal"}, normal)
        Vim.VisualBinds := KB.Bind("vim.visual", {mode: "visual"}, visual)
        Vim.PendingBinds := KB.Bind("vim.visualPending", {mode: "visual.pending"}, pending)
        Modes.SetResume("normal", () => Vim.Enter())
    }

    static Enter(*) {
        if (Modes.Current = "normal" || Modes.Current = "visual" || Modes.Current = "mouse")
            return
        if (!Modes.CanEnter("normal")) {
            Util.LogInfo("当前窗口已禁用 Vim normal 模式，跳过进入")
            return
        }
        Vim.Reset()
        Modes.Enter("normal")
        NativeSelection.SchedulePrewarm()
        Vim.ShowBar("normal")
        Util.LogInfo("进入 normal 模式")
        Util.Tip("normal：w e b 移动 / diw ciw yiw 词操作 / v 进 visual / Esc 回主模式", 1600)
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
        Util.LogInfo("离开 normal/visual，回主模式")
        Util.Tip(0, 0)
    }

    static VisualChar(*) {
        ; WT 等应用专属传输层可以把 v 重载到自己的选择模式；命中后不再初始化 UIA。
        if (Vim.MarkBegin("char"))
            return
        if (!Modes.CanEnter("visual"))
            return
        if (Vim.AsyncVisualEnabled && !App.DryRun) {
            Vim.StartVisualPending("char", 1)
            return
        }
        Vim.RunVisualSync("char", 1)
    }

    static VisualLine(*) {
        ; WT 传输层自行处理行选起点和 count，命中时不消费通用 Vim count。
        if (Vim.MarkBegin("line"))
            return
        if (!Modes.CanEnter("visual"))
            return
        ; Neovim 实测 [count]V：count 表示初始选中的逻辑行数，即进入后向下移动 count-1 行；
        ; EOF 由既有纵向移动夹停。必须在进入前消费 count，避免残留到后续 j/k。
        initialLines := Vim.TakeNormalCount()
        if (Vim.AsyncVisualEnabled && !App.DryRun) {
            Vim.StartVisualPending("line", initialLines)
            return
        }
        Vim.RunVisualSync("line", initialLines)
    }

    ; 同步入口：测试/诊断与 AsyncVisual=0 的逃生路径，保持原来的 Critical 交接。
    static RunVisualSync(kind, initialLines := 1) {
        Critical(true)
        Vim.ClearPending()
        Vim.BeginVisualSurface()
        initMs := A_TickCount
        ok := false
        err := ""
        try ok := kind = "line" ? NativeSelection.BeginLineVisual() : NativeSelection.BeginCharVisual()
        catch as e {
            err := e.Message
        }
        if (!ok) {
            if (err = "")
                err := NativeSelection.Error
            NativeSelection.End()
            Vim.LeaveVisual()
            Util.Tip("Visual 不可用：" err, 3000)
            return
        }
        Vim.FinishVisualEnter(A_TickCount - initMs)
        if (kind = "line" && initialLines > 1) {
            Vim.MoveSelection("{Down}", initialLines - 1)
            Vim.ScrollCaretIntoView()
        }
    }

    ; 异步 Visual：热键线程只切到 visual.pending 并把按键排入队列。
    static PendingVisualAction(name) {
        return (*) => Vim.QueueVisualPending(name)
    }

    static QueueVisualPending(name) {
        if (Vim.VisualPendingActive)
            Vim.VisualPendingQueue.Push(name)
    }

    static StartVisualPending(kind, initialLines := 1) {
        Vim.ClearPending()
        Vim.VisualPendingKind := kind
        Vim.VisualPendingLines := initialLines
        Vim.VisualPendingQueue := []
        Vim.VisualPendingActive := true
        Modes.Enter("visual.pending")
        Vim.ShowBar("visual")
        SetTimer(Vim.PendingInitFn, -1)
    }

    static CancelVisualPending(*) {
        if (Modes.Current = "visual.pending" || Modes.Current = "visual")
            Vim.AbortVisualPending("hotkey")
    }

    static AbortVisualPending(reason := "hotkey") {
        Vim.VisualPendingActive := false
        Vim.VisualPendingQueue := []
        try SetTimer(Vim.PendingInitFn, 0)
        NativeSelection.End()
        if (Modes.Current = "visual.pending" || Modes.Current = "visual") {
            if (reason = "focus") {
                Modes.Leave("focus")
                ModeBar.Hide()
                Util.Tip(0, 0)
            } else {
                Modes.To("normal", reason = "fail" ? "vis-init-fail" : "vis-pending-cancel")
                Vim.ShowBar("normal")
                Util.Tip(0, 0)
            }
        }
        return true
    }

    static FinishVisualPending() {
        if (!Vim.VisualPendingActive || Modes.Current != "visual.pending")
            return false
        kind := Vim.VisualPendingKind
        initialLines := Vim.VisualPendingLines
        initMs := A_TickCount
        Critical(true)
        Vim.ClearPending()
        Vim.BeginVisualSurface()
        ok := false, err := ""
        try ok := kind = "line" ? NativeSelection.BeginLineVisual() : NativeSelection.BeginCharVisual()
        catch as e {
            err := e.Message
        }
        if (!ok) {
            if (err = "")
                err := NativeSelection.Error
            NativeSelection.End()
            Vim.VisualPendingActive := false
            Vim.VisualPendingQueue := []
            Critical(false)
            Vim.AbortVisualPending("fail")
            Util.Tip("Visual 不可用：" err, 3000)
            return false
        }
        Vim.VisualPendingActive := false
        Vim.FinishVisualEnter(A_TickCount - initMs)
        if (kind = "line" && initialLines > 1) {
            Vim.MoveSelection("{Down}", initialLines - 1)
            Vim.ScrollCaretIntoView()
        }
        queue := Vim.VisualPendingQueue
        Vim.VisualPendingQueue := []
        for name in queue {
            if (Modes.Current != "visual")
                break
            if (!Vim.VisualActions.HasOwnProp(name))
                continue
            try Vim.VisualActions.%name%.fn.Call()
            catch as e {
                Util.LogWarn("Visual 排队按键失败（" name "）：" e.Message)
                break
            }
        }
        Critical(false)
        return true
    }

    static BeginVisualSurface() {
        Modes.Enter("visual")
        Vim.ShowBar("visual")
    }

    static FinishVisualEnter(initMs := -1, providerName := "") {
        ; 若初始化期间已有 i/a 文本对象前缀进入，给它一个完整的和弦等待窗口；
        ; 不能让 300ms 定时器在慢速 UIA 绑定期间把快速序列的前缀清掉。
        if (Vim.Pending != "")
            Vim.ArmChord(Vim.Pending)
        Vim.BeginVisual(initMs, providerName)
    }

    static BeginVisual(initMs := -1, providerName := "") {
        Modes.Enter("visual")
        Vim.ShowBar("visual")
        if (providerName = "")
            providerName := NativeSelection.ProviderName
        timing := initMs >= 0 ? "，初始化 " initMs "ms" : ""
        Util.LogInfo("进入 visual 模式（Provider: " providerName timing "）")
        Util.Tip("visual：hjkl 移动 / w/e/b 词移动 / iw aw 选词 / y 复制 / x 剪切 / d 删除 / c 改入选区 / Esc 取消", 1600)
    }

    static Sel(spec) {
        Vim.MoveSelection(spec, 1)
    }

    static VisualMove(spec) {
        Vim.MoveSelection(spec, Vim.TakeNormalCount())
    }

    static VisualDocEnd() {
        Vim.MoveSelection("docEnd", Vim.TakeLineCount(0))
        Vim.ScrollCaretIntoView()
    }

    static VisualDocStart(line := 1) {
        Vim.MoveSelection("docStart", line)
        Vim.ScrollCaretIntoView()
    }

    static MarkTransportObject() {
        try {
            if (IsObject(Vim.MarkTransport))
                return Vim.MarkTransport
        }
        return 0
    }

    ; 应用专属传输层只负责“把 v/V 重载到自己的模式”。进入后的按键由该模式自己的
    ; KB 声明处理，不再经过通用 visual 的 Move/Yank/Esc 分支。
    static MarkBegin(kind) {
        t := Vim.MarkTransportObject()
        if (!t || !t.HasMethod("Begin"))
            return false
        try {
            return !!t.Begin(kind)
        } catch as e {
            Util.LogWarn("应用专属 visual 进入失败，回退通用选区：" e.Message)
            return false
        }
    }

    static MoveSelection(spec, count) {
        if (!NativeSelection.Move(spec, count)) {
            err := NativeSelection.Error
            NativeSelection.End()
            if (Modes.Current = "visual")
                Vim.LeaveVisual()
            Util.Tip("Visual 已终止：" (err != "" ? err : "选区操作失败"), 3000)
        }
    }

    static ScrollCaretIntoView() {
        try {
            if (NativeSelection.Active && NativeSelection.Hwnd
                && DllCall("IsWindow", "ptr", NativeSelection.Hwnd))
                NSProviderWin32.SendOK(NativeSelection.Hwnd, 0x00B7) ; EM_SCROLLCARET
        } catch {
            ; UIA/非 Edit 控件没有 EM_SCROLLCARET；选区本身已设置，滚动留待真机兼容。
        }
    }

    static LeaveVisual(*) {
        NativeSelection.End()
        Modes.To("normal", "vis-exit")
        NativeSelection.SchedulePrewarm()
        Vim.ShowBar("normal")
        Util.Tip(0, 0)
    }

    static Reset() {
        NativeSelection.End()
        Vim.ClearPending()
        Vim.ClearCount()
        Vim.Session.Reset()
    }

    static CountHandler(digit) {
        return (*) => Vim.PressCount(digit)
    }

    static PressCount(digit) {
        if (Vim.Pending = "d" || Vim.Pending = "c" || Vim.Pending = "y") {
            Vim.MotionCountText .= digit
            Vim.ArmChord(Vim.Pending)
        } else {
            Vim.LeadCountText .= digit
        }
        Vim.ArmCountTimer()
    }

    static PressZeroOrLineStart() {
        if (Vim.LeadCountText != "" || Vim.MotionCountText != "") {
            Vim.PressCount("0")
            return
        }
        Vim.Go("{Home}")
    }

    static PressVisualZeroOrLineStart() {
        if (Vim.LeadCountText != "") {
            Vim.PressCount("0")
            return
        }
        Vim.Sel("{Home}")
    }

    static LeadingCount() {
        return Vim.LeadCountText = "" ? 1 : Integer(Vim.LeadCountText)
    }

    static MotionCount() {
        return Vim.MotionCountText = "" ? 1 : Integer(Vim.MotionCountText)
    }

    static OperatorCount() {
        return Max(1, Vim.OpPrefixCount) * Vim.MotionCount()
    }

    static TakeNormalCount() {
        count := Vim.LeadingCount()
        Vim.ClearCount()
        return count
    }

    ; G/gg 的“无 count”默认行不同：G=末行（0 作为哨兵），gg=首行（1）。
    static TakeLineCount(defaultLine) {
        if (Vim.LeadCountText = "") {
            Vim.ClearCount()
            return Integer(defaultLine)
        }
        return Vim.TakeNormalCount()
    }

    static TakeOperatorCount() {
        count := Vim.OperatorCount()
        Vim.ClearCount()
        return count
    }

    ; G/gg 的数字是目标行号。只有操作符前 count（如 3dG）时，它作为目标行；
    ; 操作符后也有 motion count 时（2d3G），Neovim 按前后 count 乘积后夹取。
    ; 完全无 count 时 G=末行（0 哨兵），gg=首行（1）。
    static TakeDocumentTarget(defaultLine) {
        if (Vim.MotionCountText != "")
            target := Vim.OperatorCount()
        else if (Vim.OpPrefixCountText != "")
            target := Vim.OpPrefixCount
        else
            target := Integer(defaultLine)
        Vim.ClearCount()
        return target
    }

    static ArmCountTimer() {
        if (App.DryRun)
            return
        Vim.CountTimer.Arm(Vim.CountMs)
    }

    static ClearCount(*) {
        Vim.CountTimer.Cancel()
        Vim.LeadCountText := ""
        Vim.OpPrefixCount := 1
        Vim.OpPrefixCountText := ""
        Vim.MotionCountText := ""
    }

    static ShowBar(state) {
        if (Vim.Bar)
            ModeBar.Show(state)
        return 1
    }

    static BasicMove(spec) {
        count := Vim.TakeNormalCount()
        Vim.Go(spec, count)
    }

    static VerticalMoveOrOperator(motion, spec) {
        if (Vim.ApplyOperatorMotion(motion))
            return
        Vim.BasicMove(spec)
    }

    static RepeatedKeySpec(spec, count) {
        count := Max(1, Integer(count))
        if (count = 1)
            return spec
        if RegExMatch(spec, "^\{([^{}]+)\}$", &match)
            return "{" match[1] " " count "}"
        return spec
    }

    static Go(keys, count := 1) {
        if (keys != "") {
            ; 已实现 count 的 motion 会在调用前取走并清空计数；走到这里的其它
            ; 键位仍需清掉旧数字，避免影响下一条已支持的 motion。
            Vim.ClearCount()
            Send(Vim.RepeatedKeySpec(keys, count))
        }
    }

    static DocEnd() {
        if (Vim.ApplyOperatorMotion("G"))
            return
        Vim.JumpToLine(Vim.TakeLineCount(0))
    }

    static DocStart(line := 1) {
        Vim.JumpToLine(line)
    }

    static JumpToLine(lineNo := 0) {
        if (Vim.FastLineJump(lineNo))
            return
        if (lineNo <= 0) {
            Vim.Go("^{End}")
            return
        }
        Vim.Go("{Home}")
        if (lineNo > 1)
            Vim.Go("{Down}", lineNo - 1)
    }

    ; e 的旧实现固定发送 Ctrl+Right,Left。光标已在词尾时，Ctrl+Right 会到下一词前，
    ; 再 Left 又回到当前词尾，表现为第二次 e 不动。Win32 Edit/RichEdit 可直接按文本
    ; 计算目标 gap；其他控件保留旧键盘序列作为兼容回退。
    static WordEnd(bigWord := false) {
        if (Vim.ApplyOperatorMotion("ge", bigWord))
            return
        if (Vim.Pending = "g") {
            count := Vim.TakeNormalCount()
            Vim.ClearPending()
            Vim.GeMove(count, bigWord)
            return
        }
        if (Vim.ApplyOperatorMotion("e", bigWord))
            return
        count := Vim.TakeNormalCount()
        if (bigWord && !Vim.FastWordMove("e", count, true)) {
            ; 无可靠 WORD 键盘序列；保留大写 E 的旧物理透传，不伪装成经典 word。
            Send("E")
            return
        }
        Vim.NormalWordMove("e", count, bigWord)
    }

    static GeMove(count := 1, bigWord := false) {
        count := Max(1, count)
        if (Vim.FastWordMove("ge", count, bigWord))
            return
        if (bigWord) {
            Send("E")
            return
        }
        ; #TODO(T4-ge-fallback): 非 Edit/RichEdit 控件需要更精确的 ge 键盘序列或 UIA 文本范围。
        loop count
            Vim.Go("^{Left}")
    }

    static WordLeftOrOperator(bigWord := false) {
        if (Vim.ApplyOperatorMotion("b", bigWord))
            return
        count := Vim.TakeNormalCount()
        if (bigWord && !Vim.FastWordMove("b", count, true)) {
            Send("B")
            return
        }
        Vim.NormalWordMove("b", count, bigWord)
    }

    static NormalWordMove(motion, count := 1, bigWord := false) {
        count := Max(1, count)
        if (Vim.FastWordMove(motion, count, bigWord))
            return
        if (bigWord && motion = "w") {
            ; 非 Win32/RichEdit 控件没有可靠的 WORD 键盘序列；保留旧物理 W 透传，
            ; 不把标点 WORD 伪装成经典 word 的 Ctrl+Right。
            Send("W")
            return
        }
        keys := "^{Right}"
        if (motion = "e")
            keys := "^{Right}{Left}"
        else if (motion = "b" || motion = "ge")
            keys := "^{Left}"
        loop count
            Vim.Go(keys)
    }

    ; d/c/y + e/b 等普通 motion 的统一离线范围路径。
    ; 返回 true 表示该键已作为操作符 motion 消费（包括失败提示），不再走普通移动。
    static ApplyOperatorMotion(motion, bigWord := false) {
        pending := Vim.Pending
        op := ""
        if (motion = "ge" || motion = "gg") {
            if (pending != "dg" && pending != "cg" && pending != "yg")
                return false
            op := SubStr(pending, 1, 1)
        } else {
            if (StrLen(pending) != 1 || (pending != "d" && pending != "c" && pending != "y"))
                return false
            op := pending
        }

        if (motion = "G")
            count := Vim.TakeDocumentTarget(0)
        else if (motion = "gg")
            count := Vim.TakeDocumentTarget(1)
        else
            count := Vim.TakeOperatorCount()
        Vim.ClearPending()
        if (!NativeSelection.Active && !NativeSelection.Begin()) {
            Util.Tip("操作符 motion 不可用：" NativeSelection.Error, 2600)
            if (op = "c")
                Vim.Leave()
            return true
        }

        range := NativeSelection.OperatorMotionRange(NativeSelection.Cursor, motion, op
            , NativeSelection.Text, NativeSelection.Length, count, bigWord)
        isLineRange := range.HasOwnProp("linewise") && range.linewise
        if (op = "y") {
            ; linewise yank（yk/y2k/ygg/y3G 等）后光标落到被复制区域首行并保留列；
            ; 字符级 yank 仍恢复进入操作前的 caret。
            yankCursor := -1
            if (isLineRange) {
                caret := NativeSelection.Cursor
                savedLineNo := NativeSelection.LineAt(caret)
                savedCol := caret - NativeSelection.Lines[savedLineNo].start
                yankCursor := NativeSelection.LinewiseYankPosition(range, savedCol
                    , NativeSelection.Text, NativeSelection.Length)
            }
            Vim.CopyRangeAndRestore(range, isLineRange ? "复制行范围" : "复制词范围", yankCursor)
            return true
        }

        deleteLabel := isLineRange ? ((op = "c") ? "修改行范围" : "删除行范围") : "删除词范围"
        if (!Vim.DeletePreparedRange(range, deleteLabel)) {
            if (NativeSelection.Active)
                NativeSelection.End()
            return true
        }
        if (op = "c")
            Vim.Leave()
        return true
    }

    static DeletePreparedRange(range, label := "删除范围") {
        ; UIA Delete 与删除寄存器提交之间不能被下一条 p/P/计数键打断。
        Critical(true)
        if (range.end <= range.start) {
            NativeSelection.End()
            return true
        }

        isLineRegister := Vim.RangeIsLinewise(range)
        bufferEol := VimLineRegister.DetectEol(NativeSelection.Text)
        removedText := SubStr(NativeSelection.Text, range.start + 1, range.end - range.start)

        deleteStart := range.start
        postDeleteCaret := -1
        isLineDelete := isLineRegister
            && !(range.HasOwnProp("changeLinewise") && range.changeLinewise)
        if (isLineDelete) {
            savedColumn := NativeSelection.CurrentColumn()
            deleteStart := NativeSelection.LineDeleteStart(range, NativeSelection.Text, NativeSelection.Length)
            postDeleteCaret := NativeSelection.LinewiseDeleteCaretPosition(range, deleteStart
                , savedColumn, NativeSelection.Text, NativeSelection.Length)
        }
        NativeSelection.Anchor := deleteStart
        NativeSelection.Cursor := range.end
        if (!NativeSelection.Apply()) {
            err := NativeSelection.Error
            NativeSelection.End()
            Util.Tip(label "选区失败：" (err != "" ? err : "选区设置失败"), 2600)
            return false
        }
        if (!NativeSelection.Delete(postDeleteCaret)) {
            err := NativeSelection.Error
            if (NativeSelection.Active)
                NativeSelection.End()
            Util.Tip(label "失败：" (err != "" ? err : "删除失败"), 2600)
            return false
        }
        Vim.StoreDeletedRegister(range, removedText, bufferEol, label)
        return true
    }

    static RangeIsLinewise(range) {
        return IsObject(range) && range.HasProp("linewise") && range.linewise
    }

    static StoreYankRegister(range, text, eol, source := "yank") {
        if (Vim.RangeIsLinewise(range))
            VimLineRegister.SetLineText(text, eol, source)
        else if (StrLen(text) > 0)
            VimLineRegister.SetCharacterText(text, source)
        else
            VimLineRegister.MarkCharacter(source)
    }

    static StoreDeletedRegister(range, text, eol, source := "delete") {
        if (Vim.RangeIsLinewise(range))
            VimLineRegister.SetLineText(text, eol, source)
        else if (StrLen(text) > 0)
            VimLineRegister.SetCharacterText(text, source)
        else
            VimLineRegister.MarkCharacter(source)
    }

    static MarkCharacterEdit(source := "char") {
        VimLineRegister.MarkCharacter(source)
    }

    static DeleteCharKey(key, source) {
        Critical(true)
        count := Vim.TakeNormalCount()
        backward := (key = "{BackSpace}")
        if (Vim.DeleteSingleChar(backward, source, count))
            return
        VimLineRegister.MarkCharacter(source)
        Send(Vim.RepeatedKeySpec(key, count))
    }

    ; x/X/s 的精确字符范围路径。返回 false 表示当前没有可读 provider，
    ; 调用方可回退到原物理按键；provider 已接管后不再补发按键，避免双重删除。
    static DeleteSingleChar(backward, source, count := 1) {
        if (!NativeSelection.Active && !NativeSelection.Begin())
            return false

        pos := NativeSelection.Cursor
        if (backward) {
            start := NativeSelection.BackwardLineCharStart(NativeSelection.Text
                , NativeSelection.Length, pos, count)
            range := {start: start, end: pos, linewise: false}
        } else {
            end := NativeSelection.ForwardLineCharEnd(NativeSelection.Text
                , NativeSelection.Length, pos, count)
            range := {start: pos, end: end, linewise: false}
        }

        if (range.end <= range.start) {
            NativeSelection.End()
            return true
        }
        return Vim.DeletePreparedRange(range, source)
    }

    ; Edit/RichEdit 折叠选区下的 G/NG/gg 行跳转。保留当前逻辑列并由行模型夹取。
    static FastLineJump(lineNo := 0) {
        provider := 0
        try {
            focus := NSFocus.Capture()
            if (!focus.hwnd)
                return false

            isEdit := (focus.class_name = "Edit")
            isRichEdit := NSProviderWin32.IsRichEditClass(focus.class_name)
            if (!isEdit && !isRichEdit)
                return false

            provider := NSProviderWin32()
            provider.Hwnd := focus.hwnd
            provider.Pid := focus.pid
            provider.Kind := isEdit ? "Edit" : "RichEdit"
            state := provider.ReadState()

            if (state.anchor != state.cursor)
                return false

            target := NativeSelection.LineJumpPosition(state.text, state.length
                , lineNo, -1, state.cursor)
            if (target.position != state.cursor) {
                if (!provider.SetRawSelection(target.position, target.position))
                    return false
            }
            NSProviderWin32.SendOK(focus.hwnd, 0x00B7) ; EM_SCROLLCARET
            return true
        } catch as err {
            try Util.LogDebug("FastLineJump 回退键盘序列：" err.Message)
            return false
        } finally {
            if (IsObject(provider))
                provider.End()
        }
    }

    ; Edit/RichEdit/UIA 折叠选区下的 w/e/b/ge 计数移动。e 的 WordEnd 是排他 gap，
    ; normal 块光标需要落在最后一个字符，因此目标为 endGap-1；其余 motion 直接
    ; 使用词首 gap 或 ge 返回的最后字符索引。
    static FastWordMove(motion, count := 1, bigWord := false) {
        provider := 0
        try {
            focus := NSFocus.Capture()
            if (!focus.hwnd)
                return false

            isEdit := (focus.class_name = "Edit")
            isRichEdit := NSProviderWin32.IsRichEditClass(focus.class_name)
            if (!isEdit && !isRichEdit)
                return Vim.FastUIAWordMove(motion, count, bigWord)

            provider := NSProviderWin32()
            provider.Hwnd := focus.hwnd
            provider.Pid := focus.pid
            provider.Kind := isEdit ? "Edit" : "RichEdit"
            state := provider.ReadState()

            ; 有非折叠选区时不猜测 Vim 操作数，交给键盘回退路径。
            if (state.anchor != state.cursor)
                return false

            target := NativeSelection.RepeatedMotionTarget(state.cursor, motion, count
                , state.text, state.length, "", bigWord)
            caret := target
            if (motion = "e" && target > state.cursor)
                caret := target - 1

            if (caret = state.cursor)
                return true
            if (!provider.SetRawSelection(caret, caret))
                return false
            NSProviderWin32.SendOK(focus.hwnd, 0x00B7) ; EM_SCROLLCARET
            return true
        } catch as err {
            try Util.LogDebug("FastWordMove(" motion ") 回退键盘序列：" err.Message)
            return false
        } finally {
            if (IsObject(provider))
                provider.End()
        }
    }

    ; Chromium/Electron 等 UIA TextPattern 控件的普通词移动。不能复用 Win32 消息，
    ; 且 Chromium 折叠 UIA range 需要 NSProviderUIA.SetCaret() 的相邻字符折叠策略。
    static FastUIAWordMove(motion, count := 1, bigWord := false) {
        try {
            if (!NativeSelection.Begin())
                return false
            if (NativeSelection.ProviderName != "UIA.TextPattern")
                return false
            if (NativeSelection.Anchor != NativeSelection.Cursor)
                return false

            target := NativeSelection.RepeatedMotionTarget(NativeSelection.Cursor, motion, count
                , NativeSelection.Text, NativeSelection.Length, "", bigWord)
            caret := target
            if (motion = "e" && target > NativeSelection.Cursor)
                caret := target - 1
            if (caret = NativeSelection.Cursor)
                return true
            return NativeSelection.Provider.SelectCaret(caret)
        } catch as err {
            try Util.LogDebug("FastUIAWordMove(" motion ") 回退物理键：" err.Message)
            return false
        } finally {
            NativeSelection.End()
        }
    }

    ; ---- 和弦（gg / dd / dw）：首键挂起 ChordMs，二键判定；超时清挂起 ----
    static PressG() {
        if (Vim.Pending = "g") {
            Vim.ClearPending()
            Vim.DocStart(Vim.TakeLineCount(1))
            return
        }
        if (Vim.ApplyOperatorMotion("gg"))
            return
        if (Vim.Pending = "d" || Vim.Pending = "c" || Vim.Pending = "y") {
            Vim.ArmChord(Vim.Pending "g")
            return
        }
        Vim.ArmChord("g")
    }

    static VisualPressG() {
        if (Vim.Pending = "g") {
            Vim.ClearPending()
            Vim.VisualDocStart(Vim.TakeLineCount(1))
            return
        }
        Vim.ArmChord("g")
    }

    static VisualWordEnd(bigWord := false) {
        if (Vim.Pending = "g") {
            count := Vim.TakeNormalCount()
            Vim.ClearPending()
            Vim.MoveSelection(bigWord ? "wordBigEndBack" : "wordEndBack", count)
            return
        }
        Vim.VisualMove(bigWord ? "wordBigEnd" : "wordEnd")
    }

    static VisualWordLeft(bigWord := false) {
        Vim.VisualMove(bigWord ? "wordBigLeft" : "wordLeft")
    }

    static PressD() {
        if (Vim.Pending = "d") {
            count := Vim.OperatorCount()
            Vim.ClearPending()
            Vim.ClearCount()
            Vim.DeleteLine(count)
            return
        }
        Vim.OpPrefixCount := Vim.LeadingCount()
        Vim.OpPrefixCountText := Vim.LeadCountText
        Vim.LeadCountText := ""
        Vim.MotionCountText := ""
        Vim.ArmChord("d")
    }

    static PressC() {
        if (Vim.Pending = "c") {
            count := Vim.OperatorCount()
            Vim.ClearPending()
            Vim.ClearCount()
            Vim.InsertLine(count)
            return
        }
        Vim.OpPrefixCount := Vim.LeadingCount()
        Vim.OpPrefixCountText := Vim.LeadCountText
        Vim.LeadCountText := ""
        Vim.MotionCountText := ""
        Vim.ArmChord("c")
    }

    static PressY() {
        if (Vim.Pending = "y") {
            count := Vim.OperatorCount()
            Vim.ClearPending()
            Vim.ClearCount()
            Vim.YankLine(count)
            return
        }
        Vim.OpPrefixCount := Vim.LeadingCount()
        Vim.OpPrefixCountText := Vim.LeadCountText
        Vim.LeadCountText := ""
        Vim.MotionCountText := ""
        Vim.ArmChord("y")
    }

    ; i/a 在 normal 中首先是插入/追加；只有 d/c/y 操作符挂起时才是文本对象前缀。
    ; visual 中没有插入语义，直接作为 iw/aw 前缀。
    static PressTextPrefix(scope) {
        if (Vim.Pending = "d" || Vim.Pending = "c" || Vim.Pending = "y") {
            Vim.ArmChord(Vim.Pending scope)
            return
        }
        if (Modes.Current = "visual") {
            Vim.ArmChord("text-" scope)
            return
        }
        if (scope = "i")
            Vim.Edit("")
        else
            Vim.Edit("{Right}")
    }

    static WordBigSuffix() {
        if (Vim.ApplyWordObject(true))
            return
        Vim.WordRightOrDelWord(true)
    }

    static WordRightOrDelWord(bigWord := false) {
        if (Vim.ApplyWordObject(bigWord))
            return true
        if (Vim.Pending = "d") {
            count := Vim.TakeOperatorCount()
            Vim.ClearPending()
            Vim.DeleteWord(count, bigWord)
            return
        }
        if (Vim.Pending = "c") {
            count := Vim.TakeOperatorCount()
            Vim.ClearPending()
            Vim.ChangeWordMotion(count, bigWord)
            return
        }
        if (Vim.Pending = "y") {
            count := Vim.TakeOperatorCount()
            Vim.ClearPending()
            Vim.YankWordMotion(count, bigWord)
            return
        }
        Vim.NormalWordMove("w", Vim.TakeNormalCount(), bigWord)
    }

    static VisualWordRight(bigWord := false) {
        if (Vim.ApplyWordObject(bigWord))
            return
        Vim.VisualMove(bigWord ? "wordBigStart" : "wordStart")
    }

    ; 处理 diw/daw/diW/daW 与 visual 下的 iw/aw/iW/aW。
    static ApplyWordObject(bigWord := false) {
        pending := Vim.Pending
        if (StrLen(pending) = 2) {
            op := SubStr(pending, 1, 1)
            scope := SubStr(pending, 2, 1)
            if ((op = "d" || op = "c" || op = "y") && (scope = "i" || scope = "a")) {
                around := scope = "a"
                count := Vim.TakeOperatorCount()
                Vim.ClearPending()
                if (op = "d")
                    Vim.DeleteTextObject(around, count, bigWord)
                else if (op = "c")
                    Vim.ChangeTextObject(around, count, bigWord)
                else
                    Vim.YankTextObject(around, count, bigWord)
                return true
            }
        }
        if (pending = "text-i" || pending = "text-a") {
            around := SubStr(pending, 6, 1) = "a"
            count := Vim.TakeNormalCount()
            Vim.ClearPending()
            Vim.SelectTextObject(around, count, bigWord)
            return true
        }
        return false
    }

    static ArmChord(k) {
        Vim.ClearPending()
        Vim.Pending := k
        Vim.ChordTimer.Arm(Vim.ChordMs)
    }

    static ClearPending(*) {
        Vim.ChordTimer.Cancel()
        Vim.Pending := ""
    }

    static InsertChar(count := -1) {
        ; s 的字符删除、寄存器提交和回 base 必须在同一热键线程内完成，
        ; 避免替换文本在 UIA 删除提交前进入旧文档状态。
        Critical(true)
        if (count < 0)
            count := Vim.TakeNormalCount()
        count := Max(1, Integer(count))
        if (NativeSelection.Active || NativeSelection.Begin()) {
            if (!Vim.DeleteSingleChar(false, "s", count))
                return false
            Vim.Leave()
            return true
        }
        VimLineRegister.MarkCharacter("s")
        Send(Vim.RepeatedKeySpec("{Delete}", count))
        Vim.Leave()
        return true
    }

    ; cc/[count]cc 与 S/[count]S：change-linewise 只删各行内容和内部换行，
    ; 保留末行后换行，使 N 行折叠为一个空行，然后回到 base 接收输入。
    ; 本机校准默认无 autoindent；缩进保留/自动缩进是独立后续能力，不在此伪造。
    static InsertLine(count := -1) {
        ; cc/S 的 UIA 删除、寄存器提交和 Leave 到 base 必须在同一热键线程完成，
        ; 避免极速输入的替换字符在删除/模式切换尚未提交时进入旧控件状态。
        Critical(true)
        if (count < 0)
            count := Vim.TakeNormalCount()
        if (!NativeSelection.Active && !NativeSelection.Begin()) {
            Util.Tip("cc 不可用：" NativeSelection.Error, 2600)
            return false
        }
        range := NativeSelection.LineCountRange(NativeSelection.Cursor, count, "c"
            , NativeSelection.Text, NativeSelection.Length)
        if (!Vim.DeletePreparedRange(range, "修改整行"))
            return false
        Vim.Leave()
        return true
    }

    ; dd/[count]dd 与 dj/dG/Vd 共用 linewise 范围、EOF 换行回吞和删除后列保持。
    ; 旧 Home/Shift+End/Delete 只清空行内容而不删行尾换行，已移除，避免并行口径。
    static DeleteLine(count := 1) {
        if (!NativeSelection.Active && !NativeSelection.Begin()) {
            Util.Tip("dd 不可用：" NativeSelection.Error, 2600)
            return false
        }
        range := NativeSelection.LineDeleteCountRange(NativeSelection.Cursor, count
            , NativeSelection.Text, NativeSelection.Length)
        if (!Vim.DeletePreparedRange(range, "dd")) {
            if (NativeSelection.Active)
                NativeSelection.End()
            return false
        }
        return true
    }

    static DeleteWord(count := 1, bigWord := false) {
        count := Max(1, Integer(count))
        motionLabel := bigWord ? "dW" : "dw"
        if (!NativeSelection.Active && !NativeSelection.Begin()) {
            ; 无法读取控件文本/range 时保留旧键盘注入手感；不能猜测实际删除文本。
            ; WORD 与经典 word 的系统 Ctrl+Right 口径不同，这里只作为无 provider 回退。
            VimLineRegister.MarkCharacter(motionLabel "-keyboard")
            loop count {
                Send("+^{Right}")
                Sleep(15)
                Send("{Delete}")
            }
            return false
        }

        range := NativeSelection.OperatorMotionRange(NativeSelection.Cursor, "w", "d"
            , NativeSelection.Text, NativeSelection.Length, count, bigWord)
        if (range.end <= range.start) {
            NativeSelection.End()
            return true
        }
        return Vim.DeletePreparedRange(range, motionLabel)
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

    static ChangeEnd(count := -1) {
        ; C 在 d$ 删除完成后立即回 base 接收替换文本；删除线程与 Leave 需串行化。
        Critical(true)
        if (count < 0)
            count := Vim.TakeNormalCount()
        if (!Vim.DeleteEnd(count, "C"))
            return false
        Vim.Leave()
        return true
    }

    ; D/[count]D 与 C/[count]C 共用 d$ 行级端点和删除提交；区别只是 D 留在 normal。
    static DeleteEnd(count := -1, source := "D") {
        Critical(true)
        if (count < 0)
            count := Vim.TakeNormalCount()
        count := Max(1, Integer(count))
        if (!NativeSelection.Active && !NativeSelection.Begin()) {
            VimLineRegister.MarkCharacter(source)
            if (count = 1)
                Send("+{End}")
            else {
                Send("+{Down " (count - 1) "}")
                Send("+{End}")
            }
            Send("{Delete}")
            return true
        }

        endPos := NativeSelection.ForwardLineCountEnd(NativeSelection.Text
            , NativeSelection.Length, NativeSelection.Cursor, count)
        range := {start: NativeSelection.Cursor, end: endPos, linewise: false}
        if (range.end <= range.start) {
            NativeSelection.End()
            return true
        }
        return Vim.DeletePreparedRange(range, source)
    }

    ; J/[count]J 与 gJ/[count]gJ：g 挂起时按 gJ 原样连接，否则按 J 剥空白/补空格。
    static PressJ() {
        if (Vim.Pending = "g") {
            Vim.ClearPending()
            return Vim.JoinLines(-1, true)
        }
        Vim.ClearPending()
        return Vim.JoinLines(-1, false)
    }

    ; 连接当前逻辑行与后续 count-1 行；不写 Vim 寄存器、保持 normal。
    ; Neovim 校准见 temp/hf25-join-calibrate*.lua：J 剥掉后续行前导空白并在需要时
    ; 补一个空格，空行/纯空白行只删换行；gJ 不剥空白也不补空格。
    static JoinLines(count := -1, rawJoin := false) {
        Critical(true)
        if (count < 0)
            count := Vim.TakeNormalCount()
        count := Max(1, Integer(count))
        if (!NativeSelection.Active && !NativeSelection.Begin()) {
            Util.Tip((rawJoin ? "gJ" : "J") " 不可用：" NativeSelection.Error, 2600)
            return false
        }
        plan := NativeSelection.JoinPlan(NativeSelection.Text, NativeSelection.Length
            , NativeSelection.Cursor, count, rawJoin)
        if (!IsObject(plan) || plan.end <= plan.start) {
            NativeSelection.End()
            return true
        }
        if (!NativeSelection.ReplaceRange(plan, plan.text, plan.caret)) {
            err := NativeSelection.Error
            NativeSelection.End()
            Util.Tip((rawJoin ? "gJ" : "J") " 连接失败："
                (err != "" ? err : "当前控件不支持程序写入"), 2600)
            return false
        }
        NativeSelection.End()
        return true
    }

    ; yy/[count]yy 与 yj/yk/yG/Vy 共用 linewise 范围和复制后落点。
    ; 大写 Y 沿用本项目既有“复制整行”产品约定（非 Neovim 默认 y$），并复用同一入口。
    static YankLine(count := -1) {
        ; 快速 yyp 时，p 不能在 yy 的 UIA 复制/line 寄存器提交前插入。
        Critical(true)
        if (count < 0)
            count := Vim.TakeNormalCount()
        if (!NativeSelection.Active && !NativeSelection.Begin()) {
            Util.Tip("yy 不可用：" NativeSelection.Error, 2600)
            return false
        }
        savedColumn := NativeSelection.CurrentColumn()
        range := NativeSelection.LineCountRange(NativeSelection.Cursor, count, "y"
            , NativeSelection.Text, NativeSelection.Length)
        yankCursor := NativeSelection.LinewiseYankPosition(range, savedColumn
            , NativeSelection.Text, NativeSelection.Length)
        return Vim.CopyRangeAndRestore(range, "复制整行", yankCursor)
    }

    static RedoNow(*) {
        Send(Vim.Redo = "" ? "^+z" : Vim.Redo)
    }

    static PasteAfter(count := -1) {
        return Vim.PasteLine("after", count)
    }

    static PasteBefore(count := -1) {
        return Vim.PasteLine("before", count)
    }

    ; D9B：本进程明确保存的 line/char 寄存器走程序插入；none 或无法取得文本的
    ; 旧键盘路径仍使用系统 Ctrl+V，避免把外部剪贴板字符串伪装成 Vim 寄存器类型。
    static PasteLine(where := "after", count := -1) {
        ; 快速输入 yiw p 时，后续热键不能在寄存器插入/UIA 写入中途打断粘贴。
        Critical(true)
        if (count < 0)
            count := Vim.TakeNormalCount()
        if (!VimLineRegister.HasPasteContent()) {
            Send("^v")
            return true
        }
        if (!NativeSelection.Active && !NativeSelection.Begin()) {
            Util.Tip("p/P 不可用：" NativeSelection.Error, 2600)
            return false
        }

        plan := VimLineRegister.PastePlan(NativeSelection.Text, NativeSelection.Cursor
            , where, count, "", NativeSelection.Lines)
        if (!IsObject(plan)) {
            NativeSelection.End()
            Util.Tip("p/P 插入位置计算失败", 2600)
            return false
        }
        if (!NativeSelection.InsertText(plan.block, plan.insertAt, plan.caret)) {
            err := NativeSelection.Error
            NativeSelection.End()
            Util.Tip("p/P 插入失败：" (err != "" ? err : "当前控件不支持程序写入"), 2600)
            return false
        }
        NativeSelection.End()
        return true
    }

    static VisualYank(*) {
        lineRange := 0
        charRange := 0
        yankColumn := -1
        yankText := ""
        bufferEol := VimLineRegister.DetectEol(NativeSelection.Text)
        if (NativeSelection.LineVisual) {
            lineRange := NativeSelection.LineVisualRange(NativeSelection.Anchor, NativeSelection.Cursor
                , NativeSelection.Text, NativeSelection.Length)
            yankText := SubStr(NativeSelection.Text, lineRange.start + 1, lineRange.end - lineRange.start)
            yankColumn := NativeSelection.PreferredColumn
            if (yankColumn < 0) {
                yankLine := NativeSelection.Lines[NativeSelection.LineAt(NativeSelection.Cursor)]
                yankColumn := NativeSelection.Cursor - yankLine.start
            }
        } else if (NativeSelection.CharVisual) {
            charRange := NativeSelection.CharVisualRange(NativeSelection.Anchor, NativeSelection.Cursor
                , NativeSelection.Text, NativeSelection.Length)
            yankText := SubStr(NativeSelection.Text, charRange.start + 1, charRange.end - charRange.start)
        }
        if (!NativeSelection.Copy()) {
            Util.Tip("复制选区失败", 2000)
            return
        }
        Vim.StoreYankRegister(IsObject(lineRange) ? lineRange : charRange, yankText, bufferEol, "visual-y")
        if (IsObject(lineRange)) {
            target := NativeSelection.LineVisualYankPosition(lineRange, lineRange.backward
                , yankColumn, NativeSelection.Text, NativeSelection.Length)
            NativeSelection.LineVisual := false
            NativeSelection.CharVisual := false
            NativeSelection.Anchor := target
            NativeSelection.Cursor := target
            NativeSelection.Apply(true)
        } else {
            NativeSelection.Collapse()
        }
        Vim.LeaveVisual()
    }

    static VisualCut(*) {
        if (NativeSelection.LineVisual) {
            range := NativeSelection.LineVisualRange(NativeSelection.Anchor, NativeSelection.Cursor
                , NativeSelection.Text, NativeSelection.Length)
            bufferEol := VimLineRegister.DetectEol(NativeSelection.Text)
            cutText := SubStr(NativeSelection.Text, range.start + 1, range.end - range.start)
            NativeSelection.LineVisual := false
            NativeSelection.CharVisual := false
            deleteStart := NativeSelection.LineDeleteStart(range, NativeSelection.Text, NativeSelection.Length)
            postCutCaret := NativeSelection.LinewiseDeleteCaretPosition(range, deleteStart
                , NativeSelection.CurrentColumn(), NativeSelection.Text, NativeSelection.Length)
            NativeSelection.Anchor := range.backward ? range.end : deleteStart
            NativeSelection.Cursor := range.backward ? deleteStart : range.end
            if (!NativeSelection.Apply(true)) {
                Util.Tip("剪切行选区失败：" NativeSelection.Error, 2400)
                return
            }
            if (!NativeSelection.Cut(postCutCaret)) {
                Util.Tip("剪切选区失败", 2000)
                return
            }
            Vim.StoreDeletedRegister(range, cutText, bufferEol, "visual-x")
            Vim.LeaveVisual()
            return
        }
        charRange := NativeSelection.CharVisualRange(NativeSelection.Anchor, NativeSelection.Cursor
            , NativeSelection.Text, NativeSelection.Length)
        cutText := SubStr(NativeSelection.Text, charRange.start + 1, charRange.end - charRange.start)
        if (!NativeSelection.Cut()) {
            Util.Tip("剪切选区失败", 2000)
            return
        }
        VimLineRegister.SetCharacterText(cutText, "visual-x")
        Vim.LeaveVisual()
    }

    ; Vim visual d/c：删除选区后回到本项目的 base 原生输入模式。
    ; 行级 c 使用 changeLinewise 边界保留折叠空行所需换行；d 使用整行/EOF 回吞边界。
    static VisualDelete(*) {
        return Vim.DeleteVisualSelection(false)
    }

    static VisualChange(*) {
        return Vim.DeleteVisualSelection(true)
    }

    static DeleteVisualSelection(isChange) {
        ; visual d/c 的删除、寄存器写入和 Leave 属于同一次和弦提交。
        Critical(true)
        if (NativeSelection.LineVisual) {
            if (isChange)
                range := NativeSelection.LineVisualChangeRange(NativeSelection.Anchor, NativeSelection.Cursor
                    , NativeSelection.Text, NativeSelection.Length)
            else
                range := NativeSelection.LineVisualRange(NativeSelection.Anchor, NativeSelection.Cursor
                    , NativeSelection.Text, NativeSelection.Length)
            NativeSelection.LineVisual := false
            NativeSelection.CharVisual := false
            label := isChange ? "修改行选区" : "删除行选区"
            if (!Vim.DeletePreparedRange(range, label)) {
                Util.Tip(label "失败：" NativeSelection.Error, 2400)
                return false
            }
            Vim.Leave()
            return true
        }
        charRange := NativeSelection.CharVisualRange(NativeSelection.Anchor, NativeSelection.Cursor
            , NativeSelection.Text, NativeSelection.Length)
        removedText := SubStr(NativeSelection.Text, charRange.start + 1, charRange.end - charRange.start)
        if (!NativeSelection.Delete()) {
            Util.Tip(isChange ? "修改选区失败：" NativeSelection.Error : "删除选区失败：" NativeSelection.Error, 2400)
            return false
        }
        VimLineRegister.SetCharacterText(removedText, isChange ? "visual-c" : "visual-d")
        Vim.Leave()
        return true
    }

    ; visual iw/aw：把当前选区替换为光标所在的文本对象。
    static SelectTextObject(around, count := 1, bigWord := false) {
        if (!NativeSelection.Active) {
            if (!NativeSelection.Begin()) {
                Util.Tip("Visual 文本对象不可用：" NativeSelection.Error, 2600)
                if (Modes.Current = "visual")
                    Vim.LeaveVisual()
                return false
            }
            NativeSelection.CharVisual := true
            NativeSelection.LineVisual := false
            if (Modes.Current = "visual")
                Vim.ShowBar("visual")
            else
                Vim.BeginVisual()
        }

        NativeSelection.LineVisual := false
        NativeSelection.CharVisual := true
        range := NativeSelection.WordObjectRange(NativeSelection.Cursor, around
            , NativeSelection.Text, NativeSelection.Length, count, false, bigWord)
        if (range.end <= range.start)
            return true

        ; 字符级 visual 下 Anchor/Cursor 是 Vim 光标 gap，Apply 会包含两端字符，
        ; 因此光标要落在文本对象最后一个字符上；行级 visual 仍用排他 gap。
        NativeSelection.Anchor := range.start
        NativeSelection.Cursor := NativeSelection.CharVisual ? Max(range.start, range.end - 1) : range.end
        if (!NativeSelection.Apply()) {
            err := NativeSelection.Error
            NativeSelection.End()
            if (Modes.Current = "visual")
                Vim.LeaveVisual()
            Util.Tip("选择文本对象失败：" (err != "" ? err : "选区设置失败"), 2600)
            return false
        }
        return true
    }

    ; normal diw/daw：建立一次性选区，用 WM_CLEAR/Delete 删除，不进入 visual/base。
    static DeleteTextObject(around, count := 1, bigWord := false) {
        ; diw/daw 的 UIA 初始化、删除和 char 寄存器提交需一次性完成。
        Critical(true)
        if (!NativeSelection.Active) {
            if (!NativeSelection.Begin()) {
                Util.Tip("删词不可用：" NativeSelection.Error, 2600)
                return false
            }
        }

        range := NativeSelection.WordObjectRange(NativeSelection.Cursor, around
            , NativeSelection.Text, NativeSelection.Length, count, true, bigWord)
        if (!range.complete) {
            NativeSelection.End()
            return false
        }
        if (range.end <= range.start) {
            NativeSelection.End()
            return true
        }

        return Vim.DeletePreparedRange(range, "删词对象")
    }

    ; ciw/caw：删除文本对象后进入项目定义的 base 原生输入模式。
    static ChangeTextObject(around, count := 1, bigWord := false) {
        ; ciw/caw 删除完成前不允许其他 Vim 热键线程重入；Leave 仍在本线程内执行。
        Critical(true)
        if (!Vim.DeleteTextObject(around, count, bigWord))
            return false
        Vim.Leave()
        return true
    }

    ; cw：Vim 对 c+w 有特例（词内按 ce，不吞词后空白），删除后进入 base。
    static ChangeWordMotion(count := 1, bigWord := false) {
        ; cw 删除后立刻输入替换文本时，先保证 UIA 删除和 base 切换同步提交。
        Critical(true)
        if (!NativeSelection.Active && !NativeSelection.Begin()) {
            Util.Tip((bigWord ? "改 WORD" : "改词") "不可用：" NativeSelection.Error, 2600)
            return false
        }

        range := NativeSelection.OperatorMotionRange(NativeSelection.Cursor, "w", "c"
            , NativeSelection.Text, NativeSelection.Length, count, bigWord)
        if (!Vim.DeletePreparedRange(range, bigWord ? "cW" : "改词"))
            return false
        Vim.Leave()
        return true
    }

    ; yiw/yaw：复制文本对象后恢复进入操作前的 caret/选区，保持在 normal。
    static YankTextObject(around, count := 1, bigWord := false) {
        ; 快速 yiw 后立刻按 p 时，不能让粘贴热键在 UIA 复制/寄存器提交前打断本线程。
        Critical(true)
        if (!NativeSelection.Active) {
            if (!NativeSelection.Begin()) {
                Util.Tip("复制词对象不可用：" NativeSelection.Error, 2600)
                return false
            }
        }
        range := NativeSelection.WordObjectRange(NativeSelection.Cursor, around
            , NativeSelection.Text, NativeSelection.Length, count, true, bigWord)
        if (!range.complete) {
            NativeSelection.End()
            return false
        }
        return Vim.CopyRangeAndRestore(range, "复制词对象")
    }

    ; yw：复制当前位置到下一词首的 w motion 范围，随后恢复 caret。
    static YankWordMotion(count := 1, bigWord := false) {
        if (!NativeSelection.Active && !NativeSelection.Begin()) {
            Util.Tip((bigWord ? "复制 WORD 范围" : "复制词范围") "不可用：" NativeSelection.Error, 2600)
            return false
        }
        range := NativeSelection.OperatorMotionRange(NativeSelection.Cursor, "w", "y"
            , NativeSelection.Text, NativeSelection.Length, count, bigWord)
        return Vim.CopyRangeAndRestore(range, bigWord ? "复制 WORD 范围" : "复制词范围")
    }

    static CopyRangeAndRestore(range, label := "复制", targetCursor := -1) {
        ; 所有 yank 范围共用的复制/寄存器提交/caret 恢复临界区。
        Critical(true)
        savedAnchor := NativeSelection.Anchor
        savedCursor := NativeSelection.Cursor
        if (range.end <= range.start) {
            NativeSelection.End()
            return true
        }

        bufferEol := VimLineRegister.DetectEol(NativeSelection.Text)
        copiedText := SubStr(NativeSelection.Text, range.start + 1, range.end - range.start)

        NativeSelection.Anchor := range.start
        NativeSelection.Cursor := range.end
        if (!NativeSelection.Apply()) {
            err := NativeSelection.Error
            NativeSelection.End()
            Util.Tip(label "选区失败：" (err != "" ? err : "选区设置失败"), 2600)
            return false
        }

        if (!NativeSelection.Copy()) {
            err := NativeSelection.Error
            if (NativeSelection.Active)
                NativeSelection.End()
            Util.Tip(label "失败：" (err != "" ? err : "复制失败"), 2600)
            return false
        }
        Vim.StoreYankRegister(range, copiedText, bufferEol, label)

        ; WM_COPY/UIA 复制不会移动 caret；显式恢复可避免某些控件保留词范围高亮。
        ; targetCursor >= 0 表示 Vim 行级 yank 后的落点（折叠选区）；否则恢复原选区。
        if (targetCursor >= 0) {
            NativeSelection.Anchor := Integer(targetCursor)
            NativeSelection.Cursor := Integer(targetCursor)
        } else {
            NativeSelection.Anchor := savedAnchor
            NativeSelection.Cursor := savedCursor
        }
        try NativeSelection.Apply()
        NativeSelection.End()
        return true
    }

    static VisualEsc(*) {
        NativeSelection.Collapse()
        Vim.LeaveVisual()
    }
}

Modules.Register(Vim)
