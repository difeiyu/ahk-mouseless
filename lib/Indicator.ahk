; ============================================================
; lib/Indicator.ahk —— 状态指示器（neo 的光标皮肤方案）
;
; 对照 neo-mousekeys 的 src/mouse-cursor.ahk + src/functions.ahk：
;   SystemCursor("C")   → 把系统光标换成设计好的 .cur/.ani
;   SystemCursor(1)     → SystemParametersInfo(SPI_SETCURSORS=0x57) 还原成系统方案
;   UpdateIndicatorColors("down") → 按住拖动时换 hold.cur，松开换回 main.cur
;   GetCustomCursor()   → LoadImage(IMAGE_CURSOR, LR_LOADFROMFILE) + SetSystemCursor
;
; 与 neo 的偏离（都是为了"崩了也别把系统光标搞坏"）：
;   1) neo 会把 13 个系统光标全换一遍（包括按默认值复制一份）；
;      这里默认只换箭头（IDC_ARROW=32512），其余保持系统原样。
;      想整套换就配 IndicatorScope=all。
;   2) 加了崩溃标记文件 indicator.lock：脚本被强杀时来不及还原，
;      下次启动看到标记会先 SPI_SETCURSORS 再干活。
;   3) 另外给托盘菜单留了"还原系统光标"的手动出口。
;
; v1.8.0 删掉 idle（"隐藏态"）—— 那是一个 7×7 的小圆点（assets\cursors\idle.cur，
; 实测只有 37/1024 个非零像素，占画面 3.6%），被 SetSystemCursor 顶成**系统**
; 箭头和 I 形光标。问题：
;   · 它是全局的：装上以后桌面 / 所有程序一起变圆点，不只是鼠标模式那个窗口；
;   · 撤销只靠 Mouse 的 120ms 轮询"指针位置变了"——键盘驱动移动（10ms 定时器
;     SetCursorPos）、切窗口、事件丢失，任一条错过就永久挂着，用户看到的就是
;     "光标没了"；
;   · 只影响"系统解析光标"的位置（箭头 / I 形），应用自带光标的控件
;     （Chromium 的手型等）照常显示 → 同一个窗口里"有的地方消失、有的地方正常"。
;   所以"隐藏光标"这件事不再用换系统光标做；main / hold 这两个**看得见**的皮肤
;   保留（它们是状态提示，去掉就白做了）。
;   idle.cur 文件留在 assets\cursors\ 里不再引用（留给以后"自己画一层 topmost 覆盖"用）。
;
; 注意 SetSystemCursor 会接管并销毁传入的句柄（不要自己 DestroyCursor），
; 所以每次换都要重新 LoadImage 一份。
; ============================================================

class Indicator {
    static IDC_ARROW := 32512
    static IDC_IBEAM := 32513
    static Extra := { text: 32513, busy: 32514, cross: 32515
                    , resize_tl: 32642, resize_tr: 32643, resize_h: 32644
                    , resize_v: 32645, move: 32646, hand: 32649, working: 32650 }
    ; idle = 透明光标（32×32 全空的 .cur，从 neo 带过来的 idle.cur）：
    ; 静止超时后换上它，鼠标一动立刻换回 main —— 也就是 neo 的
    ; HideCursorAfterSeconds / CursorHideCursorIfEnabled 两个选项。
    ; hollow / solid = v1.4.4 给 normal / visual 用的空心 / 实心方框（assets\cursors\box_*.cur）。
    static Files := Map("main", "main.cur", "hold", "hold.cur", "text", "text.cur"
                      , "busy", "busy.ani", "cross", "cross.cur"
                      , "resize_tl", "resize_tl.cur", "resize_tr", "resize_tr.cur"
                      , "resize_h", "resize_h.cur", "resize_v", "resize_v.cur"
                      , "move", "move.cur", "hand", "hand.cur", "working", "working.ani")
    ; v1.8.0：idle 已删除（见文件头说明）。这个常量只是为了让旧配置里的
    ; "idle" 字面量被识别成"已废弃"，而不是被当成一个不存在的皮肤名。
    static Retired := ["idle"]

    static Dir := Paths.Asset("cursors", "")
    static LockFile := Paths.Log("indicator.lock")
    static Use := true
    static Scope := "arrow"       ; arrow | all
    static Cur := ""              ; "" / "main" / "hold"
    static Active := false
    static LastAttach := 0        ; v1.8.1：保留给旧调用方，语义 = 上次附着时刻
    static LastHeal := 0          ; v1.8.1：上次"救光标"动作的时刻（隐藏态 400ms 节流）
    static AttachTries := 0       ; v1.8.1：本次激活里试过几次附着（上限 1，不和应用拉锯）
    static GaveUp := false        ; v1.8.1：这个窗口藏了光标且救不回来，本次激活不再重试
    static Warned := false

    static Init(use, scope := "arrow") {
        Indicator.Use := use ? true : false
        Indicator.Scope := (scope = "all") ? "all" : "arrow"
        Indicator.Cur := ""
        Indicator.Active := false

        ; 上次被强杀留下的替换：先还原，否则系统光标会一直是小圆点
        if (FileExist(Indicator.LockFile)) {
            Indicator.RestoreSystem()
            try FileDelete(Indicator.LockFile)
            Util.LogWarn("指示器：检测到上次未还原的光标，已恢复系统默认")
        }
        if (Indicator.Use && !FileExist(Indicator.Dir . "\main.cur")) {
            Indicator.Use := false
            Util.LogWarn("指示器：缺少 " Indicator.Dir "\main.cur，已关闭")
        }
    }

    ; state: "main"（鼠标模式内）/ "hold"（按住拖动中）
    ; v1.8.0：idle 已删；传进来只会被当成"不换皮肤"返回 0。
    static Set(state) {
        if (!Indicator.Use || Indicator.Cur = state)
            return 0
        ; v1.8.0：已废弃的状态一律不碰系统光标
        for r in Indicator.Retired
            if (state = r)
                return 0
        ; 主模式下（Cur=""）可以直接进 main；
        ; 但 hold（按住拖动）只能从模式内进 —— 没进模式就换"按住"皮肤没意义
        if (Indicator.Cur = "" && state != "main")
            return 0

        ; 名字就是 assets\cursors\ 里的文件名（main.cur / hold.cur …）
        name := Indicator.Files.Has(state) ? state : "main"
        if (!Indicator.Apply(name)) {
            Indicator.Use := false
            ; v1.8.0：皮肤没换上，就把系统光标还原成默认 —— 宁可没皮肤，
            ; 也不能留一个"半截"的系统光标资源在系统里。
            Indicator.RestoreSystem()
            Indicator.Cur := ""
            Indicator.Active := false
            try FileDelete(Indicator.LockFile)
            return 0
        }
        Indicator.Cur := state
        Indicator.Active := true
        if (!FileExist(Indicator.LockFile))
            try FileAppend("1", Indicator.LockFile, "UTF-8-RAW")
        Indicator.Nudge()          ; 把 1px 的位移补上，否则皮肤要等鼠标动一下才现身
        Indicator.AttachTries := 0 ; 新的一次激活，重新给一次附着机会
        Indicator.GaveUp := false
        Indicator.Heal("换皮肤")   ; v1.8.1：顺势把"被藏起来的光标"放出来（隐藏态）
        return 1
    }

    ; v1.8.0：**强制**把某个皮肤注入系统，不比较 Cur。
    ; 用在"进鼠标模式"这条路上：只要系统光标不是我们刚注入的那一份，
    ; 任何一次"状态记录和系统真实资源脱钩"（切窗口恢复、事件丢失、
    ; 上次被强杀）都会表现为"皮肤没生效 / 光标看着不对"。
    ; 重注入一次的代价是 2~3 次 SetSystemCursor（微秒级），换来的是确定性。
    static Skin(state) {
        if (!Indicator.Use)
            return 0
        for r in Indicator.Retired
            if (state = r)
                return 0
        name := Indicator.Files.Has(state) ? state : "main"
        if (!Indicator.Apply(name)) {
            Indicator.Use := false
            Indicator.RestoreSystem()
            Indicator.Cur := ""
            Indicator.Active := false
            try FileDelete(Indicator.LockFile)
            return 0
        }
        Indicator.Cur := state
        Indicator.Active := true
        if (!FileExist(Indicator.LockFile))
            try FileAppend("1", Indicator.LockFile, "UTF-8-RAW")
        Indicator.Nudge()
        Indicator.AttachTries := 0    ; 新的一次激活，重新给一次附着机会
        Indicator.GaveUp := false
        Indicator.Heal("进鼠标模式")   ; v1.8.1：进模式时如果光标正被藏着，立刻放出来
        return 1
    }

    ; 真正换皮肤。**箭头和 I 形光标一起换** —— v1.4.4 修的：
    ; 以前只换 IDC_ARROW，鼠标停在记事本 / 浏览器地址栏 / 任何文本框上时，
    ; 显示的是那个控件自己的 I 形光标，皮肤根本不出现（用户说的"有时生效"）。
    static Apply(name) {
        if (!Indicator.SetOne(name, Indicator.IDC_ARROW))
            return false
        if (Indicator.Scope = "all")
            for extra in Indicator.Extra.OwnProps()
                Indicator.SetOne(name, Indicator.Extra.%extra%)
        ; 上面那轮（Scope=all）会把 text 换成 text.cur，这里再钉回来
        Indicator.SetOne(name, Indicator.IDC_ARROW)
        Indicator.SetOne(name, Indicator.IDC_IBEAM)
        return true
    }

    ; SetSystemCursor 只换了"系统光标资源"，正在显示的那一个要等前台程序
    ; 重新处理 WM_SETCURSOR 才会换（v1.4 实测：进鼠标模式后皮肤有时不出现，
    ; 动一下鼠标才出现）。这里把光标原地挪 1px 再挪回来，逼它刷新一次。
    static Nudge(*) {
        if (App.DryRun)
            return
        pt := Buffer(8, 0)
        if (!DllCall("GetCursorPos", "Ptr", pt))
            return
        x := NumGet(pt, 0, "Int"), y := NumGet(pt, 4, "Int")
        DllCall("SetCursorPos", "Int", x + 1, "Int", y)
        DllCall("SetCursorPos", "Int", x, "Int", y)
    }

    ; v1.8.1：光标"看得见吗"的两个自愈入口。
    ;
    ; ① 被隐藏（GetCursorInfo.flags bit0 = 0）。藏它的是**指针下面那个窗口所属的线程**
    ;    （ShowCursor 的显示计数是按线程的：实测另一个进程调 ShowCursor(FALSE) 藏不住，
    ;    只有"自己拥有窗口的线程"调才藏得住），所以外部进程调 ShowCursor(TRUE) 也没用。
    ;    唯一有效的杠杆是**真实鼠标事件**：window 收到 WM_MOUSEMOVE 会自己把光标放出来。
    ;    实测（test\tmp-wake-probe.ahk）：SetCursorPos 不放、mouse_event(±1px) 立刻放。
    ; ② 句柄已死（应用缓存了 LoadCursor 的句柄，而我们 SetSystemCursor / SPI_SETCURSORS
    ;    把它销毁了 → SetCursor 一个死句柄 = 什么都不画）。这种只有重注入 + 逼一次
    ;    WM_SETCURSOR，让应用重新 LoadCursor 才修得回来。
    ;
    ; 两者都很便宜（1 次 GetCursorInfo；只有异常时才多花几条 API），
    ; 所以 Mouse.Tick 里 200ms 查一次，用户根本感觉不到，但"光标凭空消失"再也不会赖着不走。
    static Visible() {
        ci := Buffer(24, 0)
        NumPut("UInt", 24, ci, 0)
        if (!DllCall("GetCursorInfo", "Ptr", ci))
            return true                      ; 查不到就当正常，别乱动
        return (NumGet(ci, 4, "UInt") & 1) ? true : false
    }

    ; 返回 "ok" / "hidden" / "dead"
    static Health() {
        ci := Buffer(24, 0)
        NumPut("UInt", 24, ci, 0)
        if (!DllCall("GetCursorInfo", "Ptr", ci))
            return "ok"
        if (!(NumGet(ci, 4, "UInt") & 1))
            return "hidden"
        h := NumGet(ci, 8, "Ptr")
        if (h && !Indicator.IconAlive(h))
            return "dead"
        return "ok"
    }

    ; 句柄还活着吗：GetIconInfo 失败 = 这个光标资源已经被销毁（画不出来）
    ; ICONINFO 在 x64 上是 4+4+4+(pad4)+8+8 = 32 字节，hbmMask 在 16、hbmColor 在 24；
    ; 缓冲区开小了（24）会在 NumGet(24) 上抛 "Invalid parameter(s)"，把整个热键线程打死。
    static IconAlive(hcur) {
        ii := Buffer(32, 0)
        if (!DllCall("GetIconInfo", "Ptr", hcur, "Ptr", ii))
            return false
        hbmMask := NumGet(ii, 16, "Ptr")
        hbmColor := NumGet(ii, 24, "Ptr")
        if (hbmMask)
            DllCall("DeleteObject", "Ptr", hbmMask)
        if (hbmColor)
            DllCall("DeleteObject", "Ptr", hbmColor)
        return true
    }

    ; 把"看不见的光标"救回来。返回 1 = 做了事。
    static Heal(reason := "") {
        if (!Indicator.Use || Indicator.GaveUp)
            return 0
        st := Indicator.Health()
        if (st = "ok")
            return 0
        if (st = "dead") {
            ; 死句柄：重注入皮肤 + 逼前台重走 WM_SETCURSOR（应用会重新 LoadCursor，拿到新的）
            ; 这里直接走 Apply，别调 Skin —— Skin 末尾会调 Heal，调 Skin 就成了无限递归
            name := Indicator.Files.Has(Indicator.Cur) ? Indicator.Cur : "main"
            Indicator.Apply(name)
            Indicator.Nudge()
            Util.LogWarn("指示器：光标句柄已失效，已重注入并刷新")
            return 1
        }
        ; hidden：三级杠杆，从便宜到重（实测数据见 test\tmp-wake2/3.ahk 的 .out）
        ;  ① 真实鼠标事件 1px 来回（净位移 0）：平时会自己收/放光标的窗口（播放器、截图工具、
        ;    Chromium 全屏视频…）收到 WM_MOUSEMOVE 就自己 ShowCursor(TRUE)，一步到位 → 实测 WOKE
        ;  ② 附着到"指针下窗口的线程"再 ShowCursor(TRUE)：能立刻放出来（flags 0→1），
        ;    但**detach 之后会退回隐藏**（显示计数跟着输入队列走）→ 只当一次性兜底，最多试 3 次，
        ;    不跟应用做拉锯（否则就是 1.2s 一次的闪烁）
        ;  ③ 我们自己的线程计数（万一藏的人就是我们）
        ;
        ; ② 的代价：AttachThreadInput 会等目标线程的输入队列，目标线程卡住时我们自己也会卡。
        ; 所以：IsHungAppWindow 先排掉卡死窗口；attach 完立刻 detach；每次进模式最多 3 次。
        if (A_TickCount - Indicator.LastHeal < 400)      ; 隐藏态下别 200ms 就打一次鼠标事件
            return 0
        Indicator.LastHeal := A_TickCount
        DllCall("mouse_event", "UInt", 0x0001, "Int", 1, "Int", 0, "UInt", 0, "UPtr", 0)
        DllCall("mouse_event", "UInt", 0x0001, "Int", -1, "Int", 0, "UInt", 0, "UPtr", 0)
        if (Indicator.Visible()) {                       ; ①就解决了（正常应用都走这条）
            Util.LogDebug("指示器：光标被隐藏，已唤醒" (reason = "" ? "" : "（" reason "）"))
            return 1
        }
        if (Indicator.AttachTries < 1) {                 ; ②只试一次，不跟应用拉锯
            Indicator.AttachTries += 1
            Indicator.ShowCursorViaHost()
        }
        if (!Indicator.Visible() && Indicator.UnderIsOurs()) {   ; ③只动我们自己的计数
            loop 8 {
                if (Indicator.Visible())
                    break
                DllCall("ShowCursor", "Int", 1)
            }
        }
        if (Indicator.Visible())
            Util.LogDebug("指示器：光标被隐藏，已唤醒" (reason = "" ? "" : "（" reason "）"))
        else {
            ; 应用自己藏、自己也从不放（实测只有这种才救不了）：不再反复试，
            ; 否则每次附着都"亮一帧又消失"，用户看到的是闪烁。
            Indicator.GaveUp := true
            Util.LogWarn("指示器：光标被窗口自己藏住了，该应用不响应鼠标挪动，放弃强放" (reason = "" ? "" : "（" reason "）"))
        }
        return 1
    }

    ; 指针下那个窗口是不是我们自己的进程（决定要不要动"我们线程的"显示计数）
    static UnderIsOurs() {
        MouseGetPos(, , &hUnder)
        if (!hUnder)
            return false
        pid := 0
        DllCall("GetWindowThreadProcessId", "Ptr", hUnder, "UInt*", &pid, "UInt")
        return pid && pid = DllCall("GetCurrentProcessId", "UInt")
    }

    ; 附着到指针下窗口的线程，在**它的**上下文里 ShowCursor(TRUE)，直到显示计数回到 >= 0。
    ; 跨进程 ShowCursor 无效是实测过的（见上），附着是唯一不吃注入的做法。
    static ShowCursorViaHost() {
        if (App.DryRun)
            return 0
        MouseGetPos(, , &hUnder)
        if (!hUnder)
            return 0
        try {
            if (DllCall("IsHungAppWindow", "Ptr", hUnder, "Int"))
                return 0
        }
        tid := 0, pid := 0
        tid := DllCall("GetWindowThreadProcessId", "Ptr", hUnder, "UInt*", &pid, "UInt")
        if (!tid || pid = DllCall("GetCurrentProcessId", "UInt"))
            return 0                       ; 自己的窗口不用折腾（同进程同线程计数）
        myTid := DllCall("GetCurrentThreadId", "UInt")
        attached := 0
        try {
            attached := DllCall("AttachThreadInput", "UInt", myTid, "UInt", tid, "Int", 1, "Int")
            if (!attached)
                return 0
            loop 8 {
                if (Indicator.Visible())
                    break
                DllCall("ShowCursor", "Int", 1)
            }
            ; 附着期间 SetCursor 也落在那个线程上，顺手让它重画一次
            DllCall("SetCursor", "Ptr", DllCall("LoadCursorW", "Ptr", 0, "Ptr", 32512, "Ptr"))
        } finally {
            if (attached)
                DllCall("AttachThreadInput", "UInt", myTid, "UInt", tid, "Int", 0, "Int")
        }
        return 1
    }

    ; v1.8.0：不再看 Active 早退。SPI_SETCURSORS 是幂等的（0.1ms 级），
    ; 而"Active 说没装、系统里其实还挂着我们的皮肤"这种脱钩一旦发生，
    ; 用户看到的就是一个不属于任何人的光标。宁可多还原一次。
    static Restore() {
        Indicator.RestoreSystem()
        Indicator.Active := false
        Indicator.Cur := ""
        try FileDelete(Indicator.LockFile)
        return 1
    }

    static RestoreSystem() => DllCall("SystemParametersInfo"
        , "UInt", 0x57, "UInt", 0, "Ptr", 0, "UInt", 0)

    static SetOne(name, id) {
        if (!Indicator.Files.Has(name))
            return 0
        path := Indicator.Dir . "\" Indicator.Files[name]
        if (!FileExist(path))
            return 0
        h := DllCall("LoadImage", "Ptr", 0, "Str", path, "UInt", 2
                   , "Int", 0, "Int", 0, "UInt", 0x10, "Ptr")
        if (!h) {
            if (!Indicator.Warned) {
                Indicator.Warned := true
                Util.LogWarn("指示器：LoadImage 失败 " path)
            }
            return 0
        }
        DllCall("SetSystemCursor", "Ptr", h, "UInt", id)
        return 1
    }
}
