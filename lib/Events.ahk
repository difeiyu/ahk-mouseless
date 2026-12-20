; ============================================================
; lib/Events.ahk —— 系统窗口 / 控件事件（v1.5）
;
; 目标：让模块"知道"窗口什么时候 创建 / 前台聚焦 / 失去焦点 / 销毁，
;       以及焦点落到了窗口里的哪个控件 —— 不用自己写 SetTimer 轮询。
;
; 一层机制全覆盖，都走 SetWinEventHook（WINEVENT_OUTOFCONTEXT）：
;   窗口级（idObject=0）：create / destroy / show / hide / focus / blur
;                        / minimize / restore
;   控件级（EVENT_OBJECT_FOCUS）：objectfocus —— 带 obj / child 标识
;
; 为什么不用 UIA 的 AddFocusChangedEventHandler（实测结论，别再试）：
;   本机 AHK v2 + 项目自带的 UIA.ahk，调 UIA.CreateFocusChangedEventHandler()
;   会直接卡死（弹错误框，/ErrorStdOut 也抓不到）。EVENT_OBJECT_FOCUS
;   是同一条钩子给的，零依赖、可测，够回答"焦点进了哪个控件"。
;
; 为什么钩子里不直接调订阅者：
;   SetWinEventHook 的回调是**中断线程**（会打断正在跑的热键/定时器）。
;   在中断里跑用户代码 = 重入地狱：订阅者里一 Send、一 WinActivate，
;   立刻又产生新事件，钩子再打断回来。所以钩子只做一件事：入队；
;   60ms 的 Drain 定时器在主线程里取队、调订阅者 —— 与轮询同样的时序，
;   但没有轮询的延迟和空转。
;
; 用法（4 行）：
;   Events.On("focus",  (e) => Util.Log("切到 " e["info"].title))
;   Events.On("destroy", (e) => Util.Log("关了 " e["hwnd"]))
;   Events.Start()
;   ...
;   Events.Stop()
;
; 负载（Map）：
;   event  create|destroy|show|hide|focus|blur|minimize|restore|objectfocus
;   hwnd   窗口句柄（objectfocus 时也是它，控件靠 obj/child 定位）
;   old    focus/blur 配对用的另一端窗口
;   obj    objectfocus 的 idObject（0=窗口本身）
;   child  objectfocus 的 idChild
;   time   WinEvent 的 dwmsEventTime
;   info   {hwnd,title,class,pid,exists}
; ============================================================

class Events {
    ; ---- 事件表：名字 → WinEvent id ----
    static EV := Map("focus",      0x0003   ; EVENT_SYSTEM_FOREGROUND
                    , "minimize",  0x0016   ; EVENT_SYSTEM_MINIMIZESTART
                    , "restore",   0x0017   ; EVENT_SYSTEM_MINIMIZEEND
                    , "create",    0x8000   ; EVENT_OBJECT_CREATE
                    , "destroy",   0x8001   ; EVENT_OBJECT_DESTROY
                    , "show",      0x8002   ; EVENT_OBJECT_SHOW
                    , "hide",      0x8003   ; EVENT_OBJECT_HIDE
                    , "objectfocus", 0x8005) ; EVENT_OBJECT_FOCUS（控件级）
    static Name := Map()                    ; id → 名字（回调里反查）

    static Subs := Map()                    ; 事件名 → [回调]
    static Hooks := []                      ; SetWinEventHook 的句柄
    static Cb := 0                          ; CallbackCreate 的指针（必须留住）
    static CbBind := 0                      ; ObjBindMethod 的句柄（同样要留住）
    static DrainBind := 0                   ; SetTimer 用的绑定方法（裸方法引用不行）
    static Inbox := []                      ; 钩子只往这里塞
    static LastFg := 0                      ; 最近一次前台窗口
    static Started := false
    static SkipOwn := true                  ; 跳过本进程（自己的 Gui 不进队列）
    static TimerMs := 60
    static Count := Map()                   ; 每类事件累计收到多少（自检/诊断）
    static Dispatched := 0
    static Draining := false
    static Errors := 0

    static Init() {
        if (Events.Name.Count)
            return
        for nm, ev in Events.EV
            Events.Name[ev] := nm
    }

    ; ---------- 订阅 ----------
    static On(name, fn) {
        Events.Init()
        if (!Events.Subs.Has(name))
            Events.Subs[name] := []
        for f in Events.Subs[name]
            if (f = fn)
                return fn
        Events.Subs[name].Push(fn)
        return fn
    }

    ; fn 省略 = 清空这一类
    static Off(name, fn := "") {
        if (!Events.Subs.Has(name))
            return
        if (!IsSet(fn) || fn = "") {
            Events.Subs.Delete(name)
            return
        }
        keep := []
        for f in Events.Subs[name]
            if (f != fn)
                keep.Push(f)
        if (keep.Length)
            Events.Subs[name] := keep
        else
            Events.Subs.Delete(name)
    }

    ; ---------- 生命周期 ----------
    ; opts（Map，可选）：own=1 连本进程的事件也收（测试用）；timer=分发周期
    static Start(opts := "") {
        if (Events.Started)
            return true
        Events.Init()
        if (IsObject(opts)) {
            if (opts.Has("own"))
                Events.SkipOwn := !opts["own"]
            if (opts.Has("timer") && opts["timer"] > 0)
                Events.TimerMs := opts["timer"]
        }
        if (!Events.Cb) {
            ; 清单里的老坑：CallbackCreate 不认裸方法引用，必须 ObjBindMethod
            Events.CbBind := ObjBindMethod(Events, "HookProc")
            Events.Cb := CallbackCreate(Events.CbBind, "Fast", 7)
        }

        ; WINEVENT_OUTOFCONTEXT(0) | WINEVENT_SKIPOWNPROCESS(2)
        flags := Events.SkipOwn ? 0x2 : 0
        ok := 0
        for nm, ev in Events.EV {
            h := DllCall("SetWinEventHook", "UInt", ev, "UInt", ev, "Ptr", 0
                       , "Ptr", Events.Cb, "UInt", 0, "UInt", 0, "UInt", flags, "Ptr")
            if (h) {
                Events.Hooks.Push(h)
                ok += 1
            } else {
                Util.Log("事件钩子安装失败：" nm "（0x" Format("{:X}", ev) "）")
            }
        }
        if (!ok) {
            CallbackFree(Events.Cb)
            Events.Cb := 0
            return false
        }
        Events.Started := true
        if (!Events.DrainBind)
            Events.DrainBind := ObjBindMethod(Events, "Drain")
        SetTimer(Events.DrainBind, Events.TimerMs)
        Util.Log("窗口事件钩子已安装：" ok "/" Events.EV.Count " 类"
               . (Events.SkipOwn ? "（跳过本进程）" : "（含本进程）"))
        return true
    }

    static Stop(*) {
        if (!Events.Started && !Events.Cb)
            return
        if (Events.DrainBind)
            SetTimer(Events.DrainBind, 0)
        for h in Events.Hooks
            DllCall("UnhookWinEvent", "Ptr", h)
        Events.Hooks := []
        Events.Inbox := []
        Events.Started := false
        Events.LastFg := 0
        if (Events.Cb) {
            CallbackFree(Events.Cb)
            Events.Cb := 0
        }
        Util.Log("窗口事件钩子已卸载")
    }

    ; ---------- 钩子回调（中断线程，只入队） ----------
    static HookProc(hHook, ev, hwnd, idObject, idChild, idThread, dwTime) {
        try {
            if (!hwnd)
                return
            nm := Events.Name.Has(ev) ? Events.Name[ev] : ""
            if (nm = "")
                return

            ; 控件级：只认 EVENT_OBJECT_FOCUS；其它事件一律只要窗口本身
            if (nm = "objectfocus") {
                ; idObject/idChild 是无符号传进来的，OBJID_CLIENT = -4 会变成 0xFFFFFFFC
                obj := idObject > 0x7FFFFFFF ? idObject - 0x100000000 : idObject
                Events.Inbox.Push(Map("event", nm, "hwnd", hwnd, "old", 0
                                    , "obj", obj, "child", idChild, "time", dwTime))
                return
            }
            if (idObject != 0 || idChild != 0)
                return

            if (nm = "focus") {
                if (hwnd = Events.LastFg)
                    return
                old := Events.LastFg
                Events.LastFg := hwnd
                ; 前台变了 = 旧窗口失焦 + 新窗口聚焦，一次给订阅者两条
                Events.Inbox.Push(Map("event", "blur",  "hwnd", old,  "old", hwnd, "time", dwTime))
                Events.Inbox.Push(Map("event", "focus", "hwnd", hwnd, "old", old,  "time", dwTime))
                return
            }
            if (nm = "destroy" && hwnd = Events.LastFg) {
                Events.Inbox.Push(Map("event", "blur", "hwnd", hwnd, "old", 0, "time", dwTime))
                Events.LastFg := 0
            }
            Events.Inbox.Push(Map("event", nm, "hwnd", hwnd, "old", 0, "time", dwTime))
        } catch {
            ; 中断线程里绝不能抛
        }
    }

    ; ---------- 主线程分发 ----------
    static Drain(*) {
        if (Events.Draining)
            return
        Events.Draining := true
        try {
            n := 0
            while (Events.Inbox.Length && n < 64) {
                e := Events.Inbox.RemoveAt(1)
                n += 1
                Events.Dispatch(e)
            }
        } finally
            Events.Draining := false
    }

    static Dispatch(e) {
        nm := e["event"]
        Events.Count[nm] := (Events.Count.Has(nm) ? Events.Count[nm] : 0) + 1
        Events.Dispatched += 1
        if (!Events.Subs.Has(nm))
            return
        if (!e.Has("info"))
            e["info"] := Events.Info(e["hwnd"])
        for fn in Events.Subs[nm].Clone() {
            try fn(e)
            catch as err {
                Events.Errors += 1
                try Util.Log("事件订阅者异常（" nm "）：" err.Message)
            }
        }
    }

    ; 自己造一条事件塞进队列（模块内部想复用分发机制时用）
    static Queue(e) {
        if (!e.Has("time"))
            e["time"] := A_TickCount
        Events.Inbox.Push(e)
    }

    ; ---------- 工具 ----------
    static Info(hwnd) {
        if (!hwnd || !WinExist("ahk_id " hwnd))
            return {hwnd: hwnd, title: "", class: "", pid: 0, exists: false}
        return {hwnd: hwnd
              , title: WinGetTitle(hwnd)
              , class: WinGetClass(hwnd)
              , pid: WinGetPID(hwnd)
              , exists: true}
    }

    static Foreground() => DllCall("GetForegroundWindow", "Ptr")

    ; 诊断用：一行摘要
    static Stats() {
        s := "事件 分发 " Events.Dispatched " / 队列 " Events.Inbox.Length
        for nm, c in Events.Count
            s .= " / " nm "=" c
        if (Events.Errors)
            s .= " / 异常 " Events.Errors
        return s
    }
}
