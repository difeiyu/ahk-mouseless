; ============================================================
; lib/Events.ahk —— 顶层窗口生命周期事件
;
; 目标：只观察顶层 HWND 的生命周期和前台状态，不观察窗口内部控件。
;
; 事件来源：SetWinEventHook / WINEVENT_OUTOFCONTEXT
;   focus      EVENT_SYSTEM_FOREGROUND（由前台窗口变化产生）
;   minimize   EVENT_SYSTEM_MINIMIZESTART
;   restore    EVENT_SYSTEM_MINIMIZEEND
;   create     EVENT_OBJECT_CREATE（仅顶层 HWND）
;   destroy    EVENT_OBJECT_DESTROY（仅顶层 HWND）
;   show       EVENT_OBJECT_SHOW（仅顶层 HWND）
;   hide       EVENT_OBJECT_HIDE（仅顶层 HWND）
;   blur       由 focus 切换合成，不单独注册系统事件
;
; 两层过滤：
;   1. idObject=0 且 idChild=0：只接受 HWND 自身，不接受其无障碍子对象。
;   2. GetAncestor(hwnd, GA_ROOT)=hwnd：只接受顶层 HWND，排除 WS_CHILD 子窗口/控件。
;
; 为正确处理 DESTROY（回调发生时 HWND 可能已经失效），启动时用 EnumWindows
; 建立顶层 HWND 快照；运行期间通过 CREATE 增量维护。缓存同时保存 PID，
; 因此销毁事件不依赖失效 HWND 再查询进程归属。
;
; 不轮询。SetWinEventHook 的 idProcess/idThread 均为 0，监听当前桌面上的
; 所有进程；SkipOwn 只控制派发，不影响 LastFg 状态跟踪。
;
; 用法：
;   Events.Bind("focus", "WindowsTerminal.exe", fn)
;   Events.Bind("focus", "*", fn)
;   Events.On("destroy", fn)
;
; 负载：
;   event  create|destroy|show|hide|focus|blur|minimize|restore
;   hwnd   顶层窗口句柄
;   old    focus/blur 配对用的另一端窗口
;   time   WinEvent 的 dwmsEventTime
;   info   {hwnd,title,class,pid,name,path,root,exists}
; ============================================================

class Events {
    ; ---- 事件表：只包含窗口生命周期事件 ----
    static EV := Map("focus",      0x0003   ; EVENT_SYSTEM_FOREGROUND
                    , "minimize",  0x0016   ; EVENT_SYSTEM_MINIMIZESTART
                    , "restore",   0x0017   ; EVENT_SYSTEM_MINIMIZEEND
                    , "create",    0x8000   ; EVENT_OBJECT_CREATE
                    , "destroy",   0x8001   ; EVENT_OBJECT_DESTROY
                    , "show",      0x8002   ; EVENT_OBJECT_SHOW
                    , "hide",      0x8003)  ; EVENT_OBJECT_HIDE
    ; 三个连续范围覆盖全部七种系统事件，避免逐事件安装七个 Hook。
    static HookRanges := [[0x0003, 0x0003], [0x0016, 0x0017], [0x8000, 0x8003]]
    static Name := Map()                    ; WinEvent id → 事件名

    static Subs := Map()                    ; 事件名 → [回调]
    static Hooks := []                      ; SetWinEventHook 的句柄
    static Cb := 0                          ; CallbackCreate 的指针（必须留住）
    static CbBind := 0                      ; ObjBindMethod 的句柄（同样要留住）
    static Inbox := []                      ; 派发中又来的事件先攒这儿
    static TopWindows := Map()              ; 顶层 HWND → PID（含销毁前缓存）
    static LastFg := 0                      ; 最近一次前台顶层窗口
    static Started := false
    static SkipOwn := true                  ; 跳过本进程（自己的 Gui 不派发）
    static MyPid := 0                        ; 自己的 pid（IsOwn 用）
    static Count := Map()                   ; 每类事件累计进入 Dispatch 的次数
    static Dispatched := 0
    static Delivering := false              ; 重入保护：正在派发订阅者
    static Errors := 0
    static QueueStats := {enqueued: 0, drained: 0, peak: 0, batches: 0, maxBatch: 0}
    ; v1.7.0：pid→进程名 的缓存搬到 WindowIdentity（避免两份缓存）

    static NewQueueStats() {
        return {enqueued: 0, drained: 0, peak: 0, batches: 0, maxBatch: 0}
    }

    static ResetQueueStats() {
        Events.QueueStats := Events.NewQueueStats()
    }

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
        if (!Events.EV.Has(name) && name != "blur")
            throw ValueError("不支持的窗口事件：" name)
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
        if (!Events.EV.Has(ev) && ev != "blur")
            throw ValueError("不支持的窗口事件：" ev)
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
    ;                    timer 是旧参数，为兼容吃掉但不再使用。
    static Start(opts := "") {
        Events.Init()
        want := Events.SkipOwn
        if (IsObject(opts) && opts.Has("own"))
            want := !opts["own"]
        if (Events.Started) {
            if (want = Events.SkipOwn)
                return true
            Events.Stop()
        }
        Events.SkipOwn := want

        if (!Events.Cb) {
            Events.CbBind := ObjBindMethod(Events, "HookProc")
            Events.Cb := CallbackCreate(Events.CbBind, "", 7)
        }

        ; WINEVENT_OUTOFCONTEXT：不注入目标进程，事件按顺序异步送达。
        ; idProcess=0、idThread=0：当前桌面上的所有进程/线程。
        ; 不使用 SKIPOWNPROCESS，因为 LastFg 必须看见切回本进程的那一跳。
        ok := 0
        failedRanges := ""
        for range in Events.HookRanges {
            rangeText := "0x" Format("{:X}", range[1]) "–0x" Format("{:X}", range[2])
            h := DllCall("SetWinEventHook", "UInt", range[1], "UInt", range[2], "Ptr", 0
                       , "Ptr", Events.Cb, "UInt", 0, "UInt", 0, "UInt", 0, "Ptr")
            if (h) {
                Events.Hooks.Push(h)
                ok += 1
            } else {
                failedRanges .= (failedRanges = "" ? "" : "; ") . rangeText
            }
        }
        if (!ok) {
            Util.LogError("全部顶层窗口事件钩子安装失败：" failedRanges)
            CallbackFree(Events.Cb)
            Events.Cb := 0
            Events.CbBind := 0
            return false
        }
        if (failedRanges != "")
            Util.LogWarn("部分顶层窗口事件钩子安装失败：" failedRanges)

        Events.Started := true
        if (!Events.SnapshotTopWindows())
            Util.LogWarn("顶层窗口初始快照失败；监听仍可接收后续 CREATE 事件")
        Util.LogInfo("顶层窗口生命周期钩子已安装：" ok "/" Events.HookRanges.Length
               . " 个事件范围（7 类事件，" (Events.SkipOwn ? "跳过本进程" : "含本进程") "）")
        return true
    }

    static Stop(*) {
        if (!Events.Started && !Events.Cb)
            return
        for h in Events.Hooks
            DllCall("UnhookWinEvent", "Ptr", h)
        Events.Hooks := []
        Events.Inbox := []
        Events.TopWindows := Map()
        Events.Started := false
        Events.LastFg := 0
        if (Events.Cb) {
            CallbackFree(Events.Cb)
            Events.Cb := 0
            Events.CbBind := 0
        }
        Util.LogInfo("顶层窗口生命周期钩子已卸载")
    }

    ; 枚举当前桌面的顶层窗口（EnumWindows 不枚举 WS_CHILD 子窗口）。
    ; 这份快照用于识别监听启动前已存在、之后才销毁的窗口。
    static SnapshotTopWindows() {
        cbBind := ObjBindMethod(Events, "EnumWindowProc")
        cb := CallbackCreate(cbBind, "", 2)
        if (!cb)
            return false
        try {
            return DllCall("EnumWindows", "Ptr", cb, "Ptr", 0, "Int") != 0
        } finally {
            CallbackFree(cb)
        }
    }

    static EnumWindowProc(hwnd, lParam) {
        try {
            Events.RememberTop(hwnd)
        } catch {
            ; 枚举回调不能让异常穿过 Win32 边界。
        }
        return 1
    }

    ; 只有 GA_ROOT 等于自身的 HWND 才属于顶层窗口。
    ; 对销毁事件不能依赖本函数：销毁回调时 HWND 可能已经失效。
    static RememberTop(hwnd) {
        if (!hwnd || !DllCall("IsWindow", "Ptr", hwnd, "Int"))
            return false
        root := DllCall("GetAncestor", "Ptr", hwnd, "UInt", 2, "Ptr") ; GA_ROOT
        if (root != hwnd)
            return false
        pid := 0
        DllCall("GetWindowThreadProcessId", "Ptr", hwnd, "UInt*", &pid, "UInt")
        Events.TopWindows[hwnd] := pid
        return true
    }

    ; ---------- WinEvent 回调 ----------
    static HookProc(hHook, ev, hwnd, idObject, idChild, idThread, dwTime) {
        try {
            if (!hwnd || idObject != 0 || idChild != 0)
                return

            nm := Events.Name.Has(ev) ? Events.Name[ev] : ""
            if (nm = "")
                return

            ; DESTROY 优先使用缓存：此时 HWND 可能已失效，不能再做 GetAncestor。
            ; 其他事件重新核验 GA_ROOT，避免 HWND 被 SetParent 改成子窗口后继续误报。
            if (nm = "destroy") {
                if (Events.TopWindows.Has(hwnd)) {
                    pid := Events.TopWindows[hwnd]
                } else {
                    if (!Events.RememberTop(hwnd))
                        return
                    pid := Events.TopWindows[hwnd]
                }
                Events.TopWindows.Delete(hwnd)
            } else {
                if (!Events.RememberTop(hwnd))
                    return
                pid := Events.TopWindows[hwnd]
            }

            if (nm = "focus") {
                if (hwnd = Events.LastFg)
                    return
                old := Events.LastFg
                Events.LastFg := hwnd          ; 自己的窗口也更新基准，只是不派发
                if (Events.SkipOwn && Events.IsOwn(hwnd, pid))
                    return
                ; 前台变化 = 旧窗口失焦 + 新窗口聚焦，保持原有事件契约。
                Events.Deliver(EvRec("blur", old, hwnd, dwTime))
                Events.Deliver(EvRec("focus", hwnd, old, dwTime))
                return
            }

            if (nm = "destroy" && hwnd = Events.LastFg) {
                if (!Events.SkipOwn || !Events.IsOwn(hwnd, pid))
                    Events.Deliver(EvRec("blur", hwnd, 0, dwTime))
                Events.LastFg := 0
            }

            if (Events.SkipOwn && Events.IsOwn(hwnd, pid))
                return
            Events.Deliver(EvRec(nm, hwnd, 0, dwTime))
        } catch as err {
            Events.Errors += 1
            try Util.LogError("WinEvent 回调边界异常：" err.Message " @ " err.Stack)
        }
    }

    ; ---------- 派发（有空就立刻派；正在派就排队，派完一次性放完） ----------
    static Deliver(e) {
        if (Events.Delivering) {
            Events.Inbox.Push(e)
            Events.QueueStats.enqueued += 1
            if (Events.Inbox.Length > Events.QueueStats.peak)
                Events.QueueStats.peak := Events.Inbox.Length
            return
        }
        Events.Delivering := true
        try {
            Events.Dispatch(e)
            while (Events.Inbox.Length) {
                batch := Events.Inbox
                Events.Inbox := []
                Events.QueueStats.batches += 1
                Events.QueueStats.drained += batch.Length
                if (batch.Length > Events.QueueStats.maxBatch)
                    Events.QueueStats.maxBatch := batch.Length
                for queued in batch
                    Events.Dispatch(queued)
            }
        } finally
            Events.Delivering := false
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
                who := Events.SubscriberName(fn)
                try Util.LogError("事件订阅者异常（" nm "）：" err.Message " ［" who "］ @ " err.Stack)
            }
        }
    }

    static SubscriberName(fn) {
        try {
            if (IsObject(fn) && fn.HasProp("Fn") && IsObject(fn.Fn)) {
                if (fn.Fn.HasProp("Name"))
                    return fn.Fn.Name
                return Type(fn.Fn)
            }
            if (IsObject(fn) && fn.HasProp("Name"))
                return fn.Name
        }
        return Type(fn)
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

    ; 工具：判断窗口是否属于本进程。优先使用缓存 PID，兼容 DESTROY 时 HWND 失效。
    static IsOwn(hwnd, pidHint := 0) {
        if (!Events.MyPid)
            Events.MyPid := DllCall("GetCurrentProcessId", "UInt")
        if (pidHint)
            return pidHint = Events.MyPid
        if (!hwnd)
            return false
        pid := 0
        DllCall("GetWindowThreadProcessId", "Ptr", hwnd, "UInt*", &pid, "UInt")
        return pid != 0 && pid = Events.MyPid
    }

    static Foreground() => DllCall("GetForegroundWindow", "Ptr")

    ; 诊断用：一行摘要
    static Stats() {
        q := Events.QueueStats
        s := "事件 派发 " Events.Dispatched " / 待派 " Events.Inbox.Length
            . " / 重入入队 " q.enqueued " / 排空 " q.drained
            . " / 峰值 " q.peak " / 批次 " q.batches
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

; 事件负载。既能点取（e.info.name / e.hwnd），也能下标（e["info"]）。
; 为什么保留这层：v2.0.26 里 Map 上点一个不存在的键会直接抛错；
; 统一封装后，订阅方无需区分 Map 和对象属性。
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
