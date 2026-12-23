; ============================================================
; lib/Events.ahk —— 系统窗口 / 控件事件（v1.6）
;
; 目标：让模块"知道"窗口什么时候 创建 / 前台聚焦 / 失去焦点 / 销毁，
;       以及焦点落到了窗口里的哪个控件 —— 全由系统推送，**没有任何轮询**。
;
; 一层机制全覆盖，都走 SetWinEventHook（WINEVENT_OUTOFCONTEXT）：
;   窗口级（idObject=0）：create / destroy / show / hide / focus / blur
;                        / minimize / restore
;   控件级（EVENT_OBJECT_FOCUS）：objectfocus —— 带 obj / child 标识
;
; v1.6 改了三件事（v1.5 的老问题）：
;   1. **去掉 60ms 的 Drain 定时器**。回调不再用 "Fast"（那是一段裸中断，
;      在里面 Send / 建 Map 会跟同进程的 Send 死锁），改成普通回调 →
;      AHK 把它跑成一个正常线程，可以安全地直接派发订阅者。
;      实测（v1.6 期间的一次计时探针）：两条通道逐条同刻到达（14/14，avg 4.5ms），
;      也就是那个定时器从来没帮忙降延迟，只是多了一个来源。
;   2. **重入保护**：订阅者里 Send / WinActivate 会再产生事件。正在派发时
;      新事件只入队，派发完一次性放完 —— 没有定时器也不会有重入地狱。
;   3. **On() 自动装钩子**：v1.5 里"先 On 后 Start"会让窗口级事件整批收不到
;      （实测 4/4 复现），现在 On / Bind 会自己把 Events.Start() 叫起来。
;
; 用法（订阅 = 一次声明，不用轮询）：
;   Events.Bind("focus", "WindowsTerminal.exe", fn)      ; 前台变成本进程时回调
;   Events.Bind("focus", "*", fn)                        ; 任何前台变化
;   Events.On("destroy", fn)                             ; 不过滤（= Bind(..., "*")）
;
; 负载（Map）：
;   event  create|destroy|show|hide|focus|blur|minimize|restore|objectfocus
;   hwnd   窗口句柄（objectfocus 时也是它，控件靠 obj/child 定位）
;   old    focus/blur 配对用的另一端窗口
;   obj    objectfocus 的 idObject（0=窗口本身）
;   child  objectfocus 的 idChild
;   time   WinEvent 的 dwmsEventTime
;   info   {hwnd,title,class,pid,name,exists}   name = 进程名（按 pid 缓存）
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
    static Inbox := []                      ; 派发中又来的事件先攒这儿
    static LastFg := 0                      ; 最近一次前台窗口
    static Started := false
    static SkipOwn := true                  ; 跳过本进程（自己的 Gui 不派发）
    static MyPid := 0                        ; 自己的 pid（IsOwn 用）
    static Count := Map()                   ; 每类事件累计收到多少（自检/诊断）
    static Dispatched := 0
    static Delivering := false              ; 重入保护：正在派发订阅者
    static Errors := 0
    ; v1.7.0：pid→进程名 的缓存搬到 WindowIdentity（避免两份缓存）

    static Init() {
        if (Events.Name.Count)
            return
        for nm, ev in Events.EV
            Events.Name[ev] := nm
    }

    ; ---------- 订阅 ----------
    ; On：不过滤（等价 Bind(ev, "*", fn)）。会自动把钩子装起来。
    static On(name, fn) {
        Events.Init()
        if (!Events.Started)
            Events.Start()
        if (!Events.Subs.Has(name))
            Events.Subs[name] := []
        for f in Events.Subs[name]
            if (f = fn)
                return fn
        Events.Subs[name].Push(fn)
        return fn
    }

    ; Bind：带过滤条件订阅。match 的写法：
    ;   "*"                         任意窗口
    ;   "WindowsTerminal.exe"       裸字符串 = 进程名（大小写不敏感，可含 * 通配）
    ;   "a.exe|b.exe"               或
    ;   "title:*终端*"              指定字段：name / exe / title / class
    ;   {name: "a.exe", class: "*CASCADIA*"}   多字段（与）
    ; 返回值就是注册进去的那个包装函数，撤销用它：Events.Off(ev, 返回值)
    static Bind(ev, match, fn) {
        Events.Init()
        if (!Events.Started)
            Events.Start()
        return Events.On(ev, EventSub(Events.Compile(match), fn))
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

    ; ---------- 过滤条件编译 ----------
    ; v1.7.0：语义实现已经搬到 lib\Match.ahk（AppMatcher），这里只保留旧名字转发。
    ; 原因：热键作用域（Apps.Active）以前是**另一套**硬编码判定，两套语义不一致，
    ; 而且都不支持"exe 且 class"。现在全项目只有 AppMatcher 一份实现。
    static Compile(match) => AppMatcher.Compile(match)

    ; 把含 * 通配的模式变成一条锚定正则（其余字符按字面量）
    static Glob(p) => AppMatcher.Glob(p)

    static Value(e, field) => AppMatcher.Value(Events.Ident(e), field)

    static Test(groups, e) => AppMatcher.Test(groups, Events.Ident(e))

    ; 事件对象 → 窗口身份。事件里带 info（WinIdOf 的结果）就直接用，
    ; 否则按 hwnd 现取（只在订阅方没填 info 时发生）。
    static Ident(e) {
        if (!IsObject(e))
            return WindowIdentity.Of(e)
        if (e.Has("info") && IsObject(e["info"]))
            return e["info"]
        if (e.Has("hwnd") && e["hwnd"])
            return WindowIdentity.Of(e["hwnd"])
        return e
    }

    ; ---------- 生命周期 ----------
    ; opts（Map，可选）：own=1 连本进程的事件也派发（测试用）；
    ;                    timer 是 v1.5 的老参数，为兼容吃掉但不再使用
    static Start(opts := "") {
        Events.Init()
        want := Events.SkipOwn
        if (IsObject(opts) && opts.Has("own"))
            want := !opts["own"]
        if (Events.Started) {
            if (want = Events.SkipOwn)
                return true
            Events.Stop()                       ; 配置变了：按新配置重装
        }
        Events.SkipOwn := want

        if (!Events.Cb) {
            ; 清单里的老坑：CallbackCreate 不认裸方法引用，必须 ObjBindMethod
            ; 注意：这里**不带 "Fast"** —— 带了就是在裸中断里跑托管代码
            Events.CbBind := ObjBindMethod(Events, "HookProc")
            Events.Cb := CallbackCreate(Events.CbBind, "", 7)
        }

        ; WINEVENT_OUTOFCONTEXT(0)：**不**用 WINEVENT_SKIPOWNPROCESS(2)
        ; 为什么：SKIPOWNPROCESS 会让"切回自己的窗口"这一跳根本不回调，
        ; LastFg 就停在别人身上 —— 之后再切回同一个窗口会被当成"没变化"，
        ; 模式就不退了（v1.6 实测：normal 那次能退，第二轮 visual/mouse 全漏）。
        ; 所以自己的窗口照收，只在派发前用 SkipOwn 过滤。
        flags := 0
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
        Util.Log("窗口事件钩子已安装：" ok "/" Events.EV.Count " 类（直接派发，无定时器）"
               . (Events.SkipOwn ? "，跳过本进程" : "，含本进程"))
        return true
    }

    static Stop(*) {
        if (!Events.Started && !Events.Cb)
            return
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

    ; ---------- 钩子回调（AHK 线程，直接派发） ----------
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
                e2 := EvRec(nm, hwnd, 0, dwTime)
                e2["obj"] := obj
                e2["child"] := idChild
                Events.Deliver(e2)
                return
            }
            if (idObject != 0 || idChild != 0)
                return

            if (nm = "focus") {
                if (hwnd = Events.LastFg)
                    return
                old := Events.LastFg
                Events.LastFg := hwnd          ; 自己的窗口也照样记基准，只是不派发
                if (Events.SkipOwn && Events.IsOwn(hwnd))
                    return
                ; 前台变了 = 旧窗口失焦 + 新窗口聚焦，一次给订阅者两条
                Events.Deliver(EvRec("blur",  old,  hwnd, dwTime))
                Events.Deliver(EvRec("focus", hwnd, old,  dwTime))
                return
            }
            if (Events.SkipOwn && Events.IsOwn(hwnd))
                return
            if (nm = "destroy" && hwnd = Events.LastFg) {
                Events.Deliver(EvRec("blur", hwnd, 0, dwTime))
                Events.LastFg := 0
            }
            Events.Deliver(EvRec(nm, hwnd, 0, dwTime))
        } catch {
            ; 回调里绝不能抛
        }
    }

    ; ---------- 派发（有空就立刻派；正在派就排队，派完一次性放完） ----------
    static Deliver(e) {
        if (Events.Delivering) {
            Events.Inbox.Push(e)
            return
        }
        Events.Delivering := true
        try {
            Events.Dispatch(e)
            while (Events.Inbox.Length)
                Events.Dispatch(Events.Inbox.RemoveAt(1))
        } finally
            Events.Delivering := false
    }

    ; 兼容 v1.5 的调用点（测试里手动泵队列）：把攒着的放完
    static Drain(*) {
        if (Events.Inbox.Length && !Events.Delivering)
            Events.Deliver(Events.Inbox.RemoveAt(1))
    }

    static Dispatch(e) {
        nm := e["event"]
        Events.Count[nm] := (Events.Count.Has(nm) ? Events.Count[nm] : 0) + 1
        Events.Dispatched += 1
        if (!Events.Subs.Has(nm))
            return
        if (!IsObject(e["info"]))
            e["info"] := Events.Info(e["hwnd"])
        for fn in Events.Subs[nm].Clone() {
            try fn(e)
            catch as err {
                Events.Errors += 1
                who := ""
                try who := (IsObject(fn) && fn.HasProp("Fn")) ? fn.Fn.Name : Type(fn)
                try Util.Log("事件订阅者异常（" nm "）：" err.Message " ［" who "］ @ " err.Stack)
            }
        }
    }

    ; 自己造一条事件塞进派发链（模块内部想复用分发机制时用）
    static Queue(e) {
        if (!e.Has("time"))
            e["time"] := A_TickCount
        Events.Deliver(e)
    }

    ; ---------- 工具 ----------
    ; v1.7.0：数据来自 WindowIdentity（唯一身份来源），但这里**仍然返回对象字面量**，
    ; 因为订阅方和 12 个黑盒测试都按 e["info"].title 这种属性写法取值（既有契约）。
    static Info(hwnd) {
        id := WindowIdentity.Of(hwnd)
        return {hwnd: id["hwnd"], title: id["title"], class: id["class"]
              , pid: id["pid"], name: id["name"], path: id["path"]
              , root: id["root"], exists: id["exists"]}
    }

    ; 工具：读事件对象的字段。事件负载是"Map 或 {…} 对象"两种都可能，
    ; 模块里一律用这个取，别自己假设类型（v1.6.2 之前踩过）。
    static Field(e, key) {
        if (!IsObject(e))
            return ""
        if (Type(e) = "Map")
            return e.Has(key) ? e[key] : ""
        if (e.HasProp(key))
            return e.%key%
        return ""
    }

    ; 工具：这个窗口是不是本进程的（跳过本进程时用）
    static IsOwn(hwnd) {
        if (!hwnd)
            return false
        if (!Events.MyPid)
            Events.MyPid := DllCall("GetCurrentProcessId", "UInt")
        try return (WinGetPID(hwnd) = Events.MyPid)
        catch
            return false
    }

    static Foreground() => DllCall("GetForegroundWindow", "Ptr")

    ; 诊断用：一行摘要
    static Stats() {
        s := "事件 派发 " Events.Dispatched " / 待派 " Events.Inbox.Length
        for nm, c in Events.Count
            s .= " / " nm "=" c
        if (Events.Errors)
            s .= " / 异常 " Events.Errors
        return s
    }
}

; Bind 用的包装：先过谓词，再叫用户回调
class EventSub {
    __New(groups, fn) {
        this.Groups := groups
        this.Fn := fn
    }
    Call(e) {
        if (this.Groups.Length && !Events.Test(this.Groups, e))
            return 0
        ; 注意必须写成 (this.Fn)(e)：v2.0.26 里 `this.Fn(e)` 会被当成"方法调用"，
        ; 隐式多塞一个 this，抛 "Too many parameters passed to function."
        ; （实测：this.f(o) 报错，(this.f)(o) 正常）
        return (this.Fn)(e)
    }
}

; 事件负载。既能点取（e.info.name / e.hwnd），也能下标（e["info"]），
; 还能 e.Has("obj")（objectfocus 这类只偶尔出现的字段扔进 Ext）。
; 为什么非要做这层：v2.0.26 里 Map 上点一个不存在的键会直接抛错，
; 不 catch 的话连 /ErrorStdOut 都不认，进程就那么挂着 —— 见踩坑清单第 47 条。
class EvRec {
    static Known := ["event", "hwnd", "old", "time", "info"]

    __New(event, hwnd := 0, old := 0, time := 0) {
        this.event := event
        this.hwnd := hwnd
        this.old := old
        this.time := time
        this.info := 0
        this.Ext := Map()
    }

    __Item[key] {
        get {
            if (this.HasProp(key))
                return this.%key%
            return this.Ext.Has(key) ? this.Ext[key] : ""
        }
        set {
            if (this.HasProp(key)) {
                this.%key% := value
                return
            }
            this.Ext[key] := value
        }
    }

    ; 常用字段直接从 info 派生，这样 e.name / e.pid 和 e.info.name 都能读
    ; 注意 v2 的写法是"属性名 { get { ... } }"，不是"get 属性名 { ... }"
    pid {
        get {
            return IsObject(this.info) ? this.info.pid : 0
        }
    }
    name {
        get {
            return IsObject(this.info) ? this.info.name : ""
        }
    }
    title {
        get {
            return IsObject(this.info) ? this.info.title : ""
        }
    }

    Has(key) => (this.Ext.Has(key) || this.HasProp(key))
}
