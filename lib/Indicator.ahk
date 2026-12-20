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
    ; hollow / solid = v1.4.4 给 normal / visual 用的空心 / 实心方框（cursors\box_*.cur）。
    static Files := Map("main", "main.cur", "hold", "hold.cur", "idle", "idle.cur", "text", "text.cur"
                      , "busy", "busy.ani", "cross", "cross.cur"
                      , "resize_tl", "resize_tl.cur", "resize_tr", "resize_tr.cur"
                      , "resize_h", "resize_h.cur", "resize_v", "resize_v.cur"
                      , "move", "move.cur", "hand", "hand.cur", "working", "working.ani")

    static Dir := A_ScriptDir . "\cursors"
    static LockFile := A_ScriptDir . "\indicator.lock"
    static Use := true
    static Scope := "arrow"       ; arrow | all
    static Cur := ""              ; "" / "main" / "hold"
    static Active := false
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
            Util.Log("指示器：检测到上次未还原的光标，已恢复系统默认")
        }
        if (Indicator.Use && !FileExist(Indicator.Dir . "\main.cur")) {
            Indicator.Use := false
            Util.Log("指示器：缺少 " Indicator.Dir "\main.cur，已关闭")
        }
    }

    ; state: "main"（鼠标模式内）/ "hold"（按住拖动中）/ "idle"（隐藏态，透明）
    ; v1.4.5：hollow / solid 两个状态已撤（那是换鼠标指针，不是输入光标，没用）。
    static Set(state) {
        if (!Indicator.Use || Indicator.Cur = state)
            return 0
        ; 主模式下（Cur=""）可以直接进 main / idle；
        ; 但 hold（按住拖动）只能从模式内进 —— 没进模式就换"按住"皮肤没意义
        if (Indicator.Cur = "" && !InList(["main", "idle"], state))
            return 0

        ; 名字就是 cursors\ 里的文件名（main.cur / idle.cur …）
        name := Indicator.Files.Has(state) ? state : "main"
        if (!Indicator.Apply(name)) {
            Indicator.Use := false
            return 0
        }
        Indicator.Cur := state
        Indicator.Active := true
        if (!FileExist(Indicator.LockFile))
            try FileAppend("1", Indicator.LockFile, "UTF-8-RAW")
        Indicator.Nudge()          ; 把 1px 的位移补上，否则皮肤要等鼠标动一下才现身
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

    static Restore() {
        if (!Indicator.Active) {
            Indicator.Cur := ""
            return 0
        }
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
                Util.Log("指示器：LoadImage 失败 " path)
            }
            return 0
        }
        DllCall("SetSystemCursor", "Ptr", h, "UInt", id)
        return 1
    }
}
