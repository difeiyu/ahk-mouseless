; ============================================================
; modules/Clipvim.ahk —— Windows 剪贴板历史（Win+V）键盘导航
;
; T1 真机结论（2026-12-28，Windows 11）：
;   Win+V 打开的 TextInputHost.exe / Windows.UI.Core.CoreWindow 是不切换传统
;   前台的 XAML 光关闭浮层；前台和 Win32 焦点仍可能停在原记事本 Edit。
;   因此旧规则 exe:explorer.exe&class:ApplicationFrameWindow 永远不会命中。
;
; 本模块不做定时轮询：
;   1. 通过 out-of-context WinEvent 监听面板 SHOW/FOCUS。真机上活动 HWND 可能是
;      UWP 拥有窗口：EnumWindows/EnumChildWindows 都枚举不到，但系统事件会送达；
;   2. j/k 被 KB 求值时直接校验事件缓存 HWND 的可见性、cloak、尺寸和类名；
;      裸窗口枚举仅作为监听启动前或事件丢失时的兜底；
;   3. 找到后缓存 HWND，关闭或 cloak 后失效；短负缓存避免一次按键内多个 KB 谓词重复枚举；
;   4. 面板身份通过 WindowIdentity.PopupResolver 注入统一匹配层，并以高优先级跨
;      base/normal/visual 接管 j/k；面板不存在时 app 谓词失败，自动还给 Vim/Explorer；
;   5. UIA 子树只用于识别已知同源浮层：剪贴板列表、emoji 网格、IME/文本建议条。
;      IME/emoji 不属于剪贴板导航，明确命中时不接管 j/k；UIA 未就绪或查询失败时
;      保守回退到原有 Win32/事件规则，避免 XAML 初始化时序或版本 ID 变化造成回归。
;
; 已知边界：
;   - 本机剪贴板面板没有搜索 Edit；不能误用 Guards.TextInput()：面板打开时全局 UIA/Win32
;     焦点仍可能在身后原窗口的 Edit。TextInputHook 仅保留给未来真实面板内输入控件。
;   - 通用菜单（#32768/Chromium MenuItem）的 j/k 导航属于 TASKS 1.77 后续切片，
;     本类仍只处理 TextInputHost 剪贴板历史及其同源竞争浮层排除。
; ============================================================

class Clipvim {
    static DefaultRule => "exe:TextInputHost.exe&class:Windows.UI.Core.CoreWindow"
    static Rule() => MatchRules.Get("clipvim", Clipvim.DefaultRule)

    static ActiveHwnd := 0
    static EventHwnd := 0
    static EventAt := -10000
    static EventTtlMs := 30000
    static LastScanAt := -10000
    static NegativeTtlMs := 120
    static IdentityRetryMs := 500
    static IdentityTtlMs := 30000
    static Binds := 0

    ; 真机 UIA AutomationId（2026-12-28，Windows 11 本机）。
    static ClipboardIds := [
        "TEMPLATE_PART_ClipboardItemsList"
      , "TEMPLATE_PART_ClipboardTitleBar"
    ]
    static ImeIds := [
        "IME_Prediction_Window"
      , "TEMPLATE_PART_CandidateItemText"
      , "TEMPLATE_PART_CandidateItemIndex"
    ]
    static EmojiIds := [
        "TEMPLATE_PART_Items_GridView"
      , "TEMPLATE_PART_Sets_ListView"
    ]

    ; WinEvent 句柄/回调必须作为静态引用保留，避免 CallbackCreate 被 GC 或重复安装。
    static EventEnabled := true
    static EventStarted := 0
    static EventHooks := []
    static EventCb := 0
    static EventCbBind := 0

    ; 离线测试缝：
    ;   ClockHook    -> 当前毫秒时间
    ;   FindHook     -> 查找候选 HWND
    ;   DescribeHook -> 返回 HWND 的身份/几何/cloak Map
    ;   ClassHook    -> 返回 HWND 类名，避免测试假 HWND 调用真实 GetClassName
    ;   SendHook     -> 拦截方向键/字符注入
    ;   TextHook     -> 面板内是否处于可输入控件（测试/未来版本缝）
    ;   IdentityHook   -> 返回 clipboard/ime/emoji/foreign/unknown，替代完整分类
    ;   UiaElementHook -> 返回假 UIA 根元素，替代 UIA.ElementFromHandle
    static ClockHook := 0
    static FindHook := 0
    static DescribeHook := 0
    static ClassHook := 0
    static SendHook := 0
    static TextHook := 0
    static IdentityHook := 0
    static UiaElementHook := 0
    static UiaEnabled := true
    static IdentityMap := Map()

    static Now() {
        if (IsObject(Clipvim.ClockHook))
            return Clipvim.ClockHook.Call()
        return A_TickCount
    }

    static Disarm() {
        Clipvim.ActiveHwnd := 0
        Clipvim.EventHwnd := 0
        Clipvim.EventAt := -10000
        Clipvim.LastScanAt := -10000
        Clipvim.IdentityMap := Map()
    }

    static ForgetIdentity(hwnd) {
        if (hwnd && Clipvim.IdentityMap.Has(hwnd))
            Clipvim.IdentityMap.Delete(hwnd)
    }

    ; 真机排查：在 temp\clipvim-debug.flag 存在时写 temp\clipvim-runtime.log。
    ; 默认关闭，避免普通用户每次按键产生文件 IO。
    static Debug(msg) {
        try {
            dir := A_ScriptDir "\temp"
            flag := dir "\clipvim-debug.flag"
            if (!FileExist(flag))
                return
            FileAppend(FormatTime(A_Now, "HH:mm:ss.fff") " " msg "`n"
                     , dir "\clipvim-runtime.log", "UTF-8")
        } catch {
        }
    }

    static Num(v) {
        return IsNumber(v) ? (v + 0) : 0
    }

    ; 未打开的常驻 TextInputHost CoreWindow 是全屏且 DWM cloaked 的宿主窗口。
    ; 活动剪贴板面板是小尺寸、可见、cloak=0 的窗口。尺寸阈值按屏幕比例放宽，
    ; 避免写死某一台机器的 365x487。
    static Geometry(d, screenW := A_ScreenWidth, screenH := A_ScreenHeight) {
        if (!IsObject(d))
            return false

        visible := AppMatcher.Get(d, "visible")
        if (visible = "" || !visible)
            return false

        cloaked := AppMatcher.Get(d, "cloaked")
        if (cloaked != "" && cloaked != 0)
            return false

        x := Clipvim.Num(AppMatcher.Get(d, "x"))
        y := Clipvim.Num(AppMatcher.Get(d, "y"))
        w := Clipvim.Num(AppMatcher.Get(d, "w"))
        h := Clipvim.Num(AppMatcher.Get(d, "h"))
        sw := Clipvim.Num(screenW)
        sh := Clipvim.Num(screenH)

        if (w < 160 || h < 160)
            return false
        if (sw > 0 && w > sw * 0.8)
            return false
        if (sh > 0 && h > sh * 0.95)
            return false

        ; 全屏宿主窗口即使临时 cloak=0 也不能当成剪贴板面板。
        if (sw > 0 && sh > 0 && x <= 1 && y <= 1 && w >= sw - 1 && h >= sh - 1)
            return false

        return true
    }

    static Matches(d) {
        if (!Clipvim.Geometry(d))
            return false
        nm := StrLower("" AppMatcher.Get(d, "name"))
        cls := "" AppMatcher.Get(d, "class")
        return nm = "textinputhost.exe" && cls = "Windows.UI.Core.CoreWindow"
    }

    static ProcessName(pid) {
        if (!pid)
            return ""
        proc := 0
        try {
            ; PROCESS_QUERY_LIMITED_INFORMATION：低权限下也能取镜像路径。
            proc := DllCall("OpenProcess", "UInt", 0x1000, "Int", 0, "UInt", pid, "Ptr")
            if (!proc)
                return ""
            size := 1024
            buf := Buffer(size * 2, 0)
            if (!DllCall("QueryFullProcessImageNameW", "Ptr", proc, "UInt", 0
                       , "Ptr", buf, "UInt*", &size, "Int"))
                return ""
            path := StrGet(buf, size, "UTF-16")
            slash := InStr(path, "\", false, -1)
            return slash ? SubStr(path, slash + 1) : path
        } catch as e {
            Clipvim.Debug("process-name-error pid=" pid " " e.Message)
            return ""
        } finally {
            if (proc)
                DllCall("CloseHandle", "Ptr", proc)
        }
    }

    static Describe(hwnd) {
        if (IsObject(Clipvim.DescribeHook))
            return Clipvim.DescribeHook.Call(hwnd)

        if (!hwnd || !DllCall("IsWindow", "Ptr", hwnd, "Int"))
            return Map("hwnd", hwnd, "exists", false)

        ; 这里只取面板判定需要的字段。不要走 WindowIdentity.Of(hwnd) 的完整路径/标题查询：
        ; FindPanel 会遍历 ApplicationFrameWindow 的全部子孙窗口，热键谓词又可能在
        ; 同一次按键的多个 KB 声明中重复求值，完整进程路径查询会放大按键延迟。
        d := Map("hwnd", hwnd, "exists", true, "pid", 0, "name", "", "class", Clipvim.ClassOf(hwnd))
        try {
            pid := 0
            DllCall("GetWindowThreadProcessId", "Ptr", hwnd, "UInt*", &pid)
            d["pid"] := pid
        }
        if (d["pid"])
            d["name"] := Clipvim.ProcessName(d["pid"])

        cloak := 0
        try DllCall("dwmapi\DwmGetWindowAttribute"
                  , "Ptr", hwnd, "UInt", 14 ; DWMWA_CLOAKED
                  , "Int*", &cloak, "UInt", 4)

        x := y := w := h := 0
        rect := Buffer(16, 0)
        if (DllCall("GetWindowRect", "Ptr", hwnd, "Ptr", rect, "Int")) {
            x := NumGet(rect, 0, "Int")
            y := NumGet(rect, 4, "Int")
            w := NumGet(rect, 8, "Int") - x
            h := NumGet(rect, 12, "Int") - y
        }

        d["visible"] := DllCall("IsWindowVisible", "Ptr", hwnd, "Int")
        d["cloaked"] := cloak
        d["x"] := x
        d["y"] := y
        d["w"] := w
        d["h"] := h
        return d
    }

    static EnumItems := []

    static EnumWindowProc(hwnd, lParam) {
        Clipvim.EnumItems.Push(hwnd)
        return 1
    }

    static RunEnum(apiName, target := 0) {
        Clipvim.EnumItems := []
        cb := 0
        try {
            cb := CallbackCreate(ObjBindMethod(Clipvim, "EnumWindowProc"), "", 2)
            if (cb) {
                if (apiName = "EnumChildWindows")
                    DllCall("EnumChildWindows", "Ptr", target, "Ptr", cb, "Ptr", 0)
                else
                    DllCall("EnumWindows", "Ptr", cb, "Ptr", 0)
            }
            return Clipvim.EnumItems
        } catch as e {
            Clipvim.Debug("enum-error " apiName " " e.Message)
            return []
        } finally {
            if (cb)
                CallbackFree(cb)
            Clipvim.EnumItems := []
        }
    }

    ; 不能用 WinGetList：实测它会漏掉 DWM cloak 的 UWP/ApplicationFrame 宿主；
    ; 而剪贴板面板的父 frame 在面板打开时仍可能保持 cloak。EnumWindows 保留这些 HWND。
    static TopWindows() {
        return Clipvim.RunEnum("EnumWindows")
    }

    ; 真机活动 CoreWindow 可能挂在 ApplicationFrameWindow 下
    ; （WinEvent 记录到 parent=ApplicationFrameWindow），因此还要枚举全部子孙窗口。
    static ChildWindows(parent) {
        if (!parent)
            return []
        return Clipvim.RunEnum("EnumChildWindows", parent)
    }

    static ClassOf(hwnd) {
        if (IsObject(Clipvim.ClassHook))
            return Clipvim.ClassHook.Call(hwnd)

        try {
            buf := Buffer(512, 0)
            n := DllCall("GetClassNameW", "Ptr", hwnd, "Ptr", buf, "Int", 256, "Int")
            if (n > 0)
                return StrGet(buf, n, "UTF-16")
        } catch as e {
            Clipvim.Debug("class-error hwnd=" hwnd " " e.Message)
        }
        return ""
    }

    static LogCandidate(kind, hwnd, d) {
        Clipvim.Debug("candidate " kind " hwnd=" hwnd
            . " exe=" AppMatcher.Get(d, "name")
            . " class=" AppMatcher.Get(d, "class")
            . " vis=" AppMatcher.Get(d, "visible")
            . " cloak=" AppMatcher.Get(d, "cloaked")
            . " rect=" AppMatcher.Get(d, "x") "," AppMatcher.Get(d, "y")
            . "," AppMatcher.Get(d, "w") "," AppMatcher.Get(d, "h")
            . " geom=" Clipvim.Geometry(d))
    }

    static FindPanel() {
        if (IsObject(Clipvim.FindHook))
            return Clipvim.FindHook.Call()

        ; 真机 WinEvent 中的活动 CoreWindow 属于 TextInputHost 线程，但 parent/root
        ; 是 ApplicationFrameHost 的 ApplicationFrameWindow。WinGetList 会漏掉 cloak
        ; 宿主，因此这里直接枚举全部顶层 HWND，再进入 frame 子树。
        roots := Clipvim.TopWindows()
        coreRoots := 0
        frames := 0
        Clipvim.Debug("scan top=" roots.Length)
        try {
            for root in roots {
                rootClass := Clipvim.ClassOf(root)
                if (rootClass = "Windows.UI.Core.CoreWindow") {
                    coreRoots++
                    d := Clipvim.Describe(root)
                    if (InStr(AppMatcher.Get(d, "name"), "textinput") || Clipvim.Matches(d))
                        Clipvim.LogCandidate("top", root, d)
                    if (Clipvim.Matches(d)) {
                        Clipvim.Debug("match top hwnd=" root)
                        return root
                    }
                }

                if (rootClass != "ApplicationFrameWindow")
                    continue

                frames++
                children := Clipvim.ChildWindows(root)
                coreChildren := 0
                for child in children {
                    if (Clipvim.ClassOf(child) != "Windows.UI.Core.CoreWindow")
                        continue
                    coreChildren++
                    d := Clipvim.Describe(child)
                    if (InStr(AppMatcher.Get(d, "name"), "textinput") || Clipvim.Matches(d))
                        Clipvim.LogCandidate("child", child, d)
                    if (Clipvim.Matches(d)) {
                        Clipvim.Debug("match child hwnd=" child
                            . " rect=" AppMatcher.Get(d, "x") "," AppMatcher.Get(d, "y")
                            . "," AppMatcher.Get(d, "w") "," AppMatcher.Get(d, "h")
                            . " cloak=" AppMatcher.Get(d, "cloaked"))
                        return child
                    }
                }
                if (coreChildren)
                    Clipvim.Debug("frame hwnd=" root " core-children=" coreChildren)
            }
        } catch as e {
            ; 窗口枚举期间目标进程退出等竞态按“本轮未找到”处理。
            Clipvim.Debug("window-enum-error " e.Message)
        }
        Clipvim.Debug("scan miss top=" roots.Length " core=" coreRoots " frames=" frames)
        return 0
    }

    ; ---------- 事件驱动缓存 ----------
    ; 真机活动窗口是 UWP XAML 弹层：EnumWindows 与 EnumChildWindows 都可能漏掉它，
    ; 但 SetWinEventHook 能收到 OBJECT_SHOW/OBJECT_FOCUS/OBJECT_HIDE。XAML 内部焦点事件的
    ; idObject 可能是正数（如 506），因此这里不能套用通用 Events 的 idObject==0 过滤。
    static RememberEvent(hwnd, eventName := "event", idObject := 0) {
        if (!hwnd)
            return false

        if (Clipvim.ClassOf(hwnd) != "Windows.UI.Core.CoreWindow")
            return false

        d := Clipvim.Describe(hwnd)
        if (!Clipvim.Matches(d)) {
            Clipvim.Debug("event-inactive " eventName " hwnd=" hwnd
                . " obj=" idObject
                . " cloak=" AppMatcher.Get(d, "cloaked")
                . " rect=" AppMatcher.Get(d, "x") "," AppMatcher.Get(d, "y")
                . "," AppMatcher.Get(d, "w") "," AppMatcher.Get(d, "h"))
            return false
        }

        Clipvim.EventHwnd := hwnd
        Clipvim.EventAt := Clipvim.Now()
        if (Clipvim.ActiveHwnd != hwnd) {
            Clipvim.ActiveHwnd := hwnd
            Clipvim.Debug("event-active " eventName " hwnd=" hwnd
                . " obj=" idObject
                . " rect=" AppMatcher.Get(d, "x") "," AppMatcher.Get(d, "y")
                . "," AppMatcher.Get(d, "w") "," AppMatcher.Get(d, "h"))
        }
        return true
    }

    static ForgetEvent(hwnd, eventName := "hide", idObject := 0) {
        if (!hwnd || (hwnd != Clipvim.ActiveHwnd && hwnd != Clipvim.EventHwnd))
            return false

        Clipvim.Debug("event-forget " eventName " hwnd=" hwnd " obj=" idObject)
        Clipvim.ForgetIdentity(hwnd)
        Clipvim.ActiveHwnd := 0
        Clipvim.EventHwnd := 0
        Clipvim.EventAt := -10000
        Clipvim.LastScanAt := Clipvim.Now()
        return true
    }

    static WinEventProc(hHook, ev, hwnd, idObject, idChild, idThread, eventTime) {
        try {
            ; 0x8002=OBJECT_SHOW, 0x8003=OBJECT_HIDE, 0x8005=OBJECT_FOCUS。
            if (ev = 0x8003) {
                ; 被身份守卫拦截的窗口可能已不在 Active/Event 缓存中；
                ; HIDE 仍按 HWND 精确清理身份，避免系统复用 HWND 后读到旧分类。
                Clipvim.ForgetIdentity(hwnd)
                Clipvim.ForgetEvent(hwnd, "hide", idObject)
                return
            }
            if (ev != 0x8002 && ev != 0x8005)
                return
            Clipvim.RememberEvent(hwnd, ev = 0x8002 ? "show" : "focus", idObject)
        } catch as e {
            Clipvim.Debug("winevent-error " e.Message)
        }
    }

    ; ---------- UIA 面板身份 ----------
    static HasAutomationId(root, ids) {
        if (!root)
            return false
        for id in ids {
            try {
                if ("" root.AutomationId = id)
                    return true
                ; TreeScope=Subtree(7)：IME_Prediction_Window 可能就是根元素自身。
                found := root.ElementExist({AutomationId: id}, 7)
                if (found)
                    return true
            } catch as e {
                Clipvim.Debug("uia-search-error id=" id " " e.Message)
            }
        }
        return false
    }

    static UiaElement(hwnd) {
        if (IsObject(Clipvim.UiaElementHook))
            return Clipvim.UiaElementHook.Call(hwnd)
        if (!IsSet(UIA))
            return 0
        return UIA.ElementFromHandle(hwnd)
    }

    static ClassifyUia(hwnd) {
        if (!Clipvim.UiaEnabled)
            return "unknown"

        try {
            root := Clipvim.UiaElement(hwnd)
            if (!root)
                return "pending"

            ; IME 优先：候选条与剪贴板/emoji 同为 TextInputHost CoreWindow。
            if (Clipvim.HasAutomationId(root, Clipvim.ImeIds))
                return "ime"
            if (Clipvim.HasAutomationId(root, Clipvim.ClipboardIds))
                return "clipboard"
            if (Clipvim.HasAutomationId(root, Clipvim.EmojiIds))
                return "emoji"
            return "unknown"
        } catch as e {
            Clipvim.Debug("uia-classify-error hwnd=" hwnd " " e.Message)
            return "unknown"
        }
    }

    static ClassifyIdentity(hwnd) {
        if (IsObject(Clipvim.IdentityHook)) {
            try {
                kind := Clipvim.IdentityHook.Call(hwnd)
                return "" kind
            } catch as e {
                Clipvim.Debug("identity-hook-error " e.Message)
                return "unknown"
            }
        }
        return Clipvim.ClassifyUia(hwnd)
    }

    ; 明确身份长期缓存到 HIDE/窗口失效；unknown/pending 只短缓存，等待 XAML 树构建。
    static IdentityKind(hwnd) {
        if (!hwnd)
            return "none"

        now := Clipvim.Now()
        if (Clipvim.IdentityMap.Has(hwnd)) {
            item := Clipvim.IdentityMap[hwnd]
            kind := "" AppMatcher.Get(item, "kind")
            at := Clipvim.Num(AppMatcher.Get(item, "at"))
            age := now - at
            if (kind != PopupKind.Unknown && kind != PopupKind.Pending
                && PopupKind.Known.Has(kind)
                && age < Clipvim.IdentityTtlMs)
                return kind
            if (kind = PopupKind.Unknown && age < Clipvim.IdentityRetryMs)
                return PopupKind.Pending
        }

        raw := PopupKind.Normalize(Clipvim.ClassifyIdentity(hwnd))

        Clipvim.IdentityMap[hwnd] := Map("kind", raw, "at", now)
        return raw
    }

    static IdentityAllowed(d) {
        hwnd := Clipvim.Num(AppMatcher.Get(d, "hwnd"))
        kind := Clipvim.IdentityKind(hwnd)
        if (!PopupKind.AllowsClipboardNavigation(kind)) {
            Clipvim.Debug("identity-block hwnd=" hwnd " kind=" kind)
            return false
        }
        return true
    }

    static StartEvents() {
        if (!Clipvim.EventEnabled || Clipvim.EventStarted)
            return

        Clipvim.EventStarted := 1
        try {
            Clipvim.EventCbBind := ObjBindMethod(Clipvim, "WinEventProc")
            Clipvim.EventCb := CallbackCreate(Clipvim.EventCbBind, "", 7)
            if (!Clipvim.EventCb) {
                Clipvim.Debug("event-hook-callback-failed")
                return
            }

            ; 连续范围 SHOW(0x8002)..FOCUS(0x8005)（含 HIDE）；回调内再过滤事件和类名。
            h := DllCall("SetWinEventHook"
                       , "UInt", 0x8002, "UInt", 0x8005
                       , "Ptr", 0, "Ptr", Clipvim.EventCb
                       , "UInt", 0, "UInt", 0, "UInt", 0, "Ptr")
            if (h) {
                Clipvim.EventHooks.Push(h)
                Clipvim.Debug("event-hook installed")
            } else {
                Clipvim.Debug("event-hook-install-failed")
            }
        } catch as e {
            Clipvim.Debug("event-hook-start-error " e.Message)
        }
    }

    ; 返回当前活动面板的身份 Map；非活动时返回 0。
    ; 找到一次后缓存 HWND，后续 j/k 只校验该窗口，不重复枚举全部窗口。
    static ResolveInfo() {
        now := Clipvim.Now()

        if (Clipvim.ActiveHwnd) {
            activeHwnd := Clipvim.ActiveHwnd
            d := Clipvim.Describe(activeHwnd)
            if (Clipvim.Matches(d) && Clipvim.IdentityAllowed(d))
                return d
            if (Clipvim.Matches(d))
                Clipvim.Debug("active-identity-block hwnd=" activeHwnd)
            else
                Clipvim.Debug("active-lost hwnd=" activeHwnd)
            Clipvim.ForgetIdentity(activeHwnd)
            Clipvim.ActiveHwnd := 0
            Clipvim.EventHwnd := 0
            Clipvim.LastScanAt := now
            return 0
        }

        if (Clipvim.EventHwnd
            && Clipvim.EventAt > -1000
            && now - Clipvim.EventAt <= Clipvim.EventTtlMs) {
            eventHwnd := Clipvim.EventHwnd
            d := Clipvim.Describe(eventHwnd)
            if (Clipvim.Matches(d) && Clipvim.IdentityAllowed(d)) {
                Clipvim.ActiveHwnd := eventHwnd
                Clipvim.Debug("event-cache-active hwnd=" eventHwnd)
                return d
            }
            if (Clipvim.Matches(d)) {
                Clipvim.Debug("event-identity-block hwnd=" eventHwnd)
                Clipvim.ActiveHwnd := 0
                Clipvim.LastScanAt := now
                return 0
            }
        }
        if (Clipvim.EventHwnd && now - Clipvim.EventAt > Clipvim.EventTtlMs) {
            Clipvim.ForgetIdentity(Clipvim.EventHwnd)
            Clipvim.EventHwnd := 0
        }


        if (Clipvim.LastScanAt > -1000 && now - Clipvim.LastScanAt < Clipvim.NegativeTtlMs)
            return 0

        Clipvim.LastScanAt := now
        hwnd := Clipvim.FindPanel()
        if (hwnd) {
            d := Clipvim.Describe(hwnd)
            if (Clipvim.Matches(d) && Clipvim.IdentityAllowed(d)) {
                Clipvim.ActiveHwnd := hwnd
                Clipvim.Debug("active hwnd=" hwnd)
                return d
            }
            if (Clipvim.Matches(d))
                Clipvim.Debug("scan-identity-block hwnd=" hwnd)
        }
        return 0
    }

    static PopupIdentity() {
        return Clipvim.ResolveInfo()
    }

    ; 仅用于直接调用/未来面板内输入控件。正常 KB 路由会在 ResolveInfo 阶段把
    ; IME/建议条判定为非剪贴板浮层，使 j/k 原样进入系统 IME，而不是合成字符。
    static TextInput() {
        if (IsObject(Clipvim.TextHook))
            return Clipvim.TextHook.Call()
        if (Clipvim.ActiveHwnd
            && Clipvim.IdentityKind(Clipvim.ActiveHwnd) = "ime")
            return true
        return false
    }

    static SendKeys(keys) {
        if (IsObject(Clipvim.SendHook))
            return Clipvim.SendHook.Call(keys)
        SendInput(keys)
        return true
    }

    static Move(direction) {
        d := Clipvim.ResolveInfo()
        if (!d) {
            Clipvim.Debug("move-" direction " no-panel")
            return false
        }

        if (Clipvim.TextInput()) {
            key := direction = "up" ? "k" : "j"
            Clipvim.Debug("move-" direction " text-passthrough " key)
            Clipvim.SendKeys(key)
            return true
        }

        keys := direction = "up" ? "{Up}" : "{Down}"
        Clipvim.Debug("move-" direction " send " keys)
        Clipvim.SendKeys(keys)
        return true
    }

    static Declare() {
        if (!Config.Bool("Clipvim", "Enabled", 1))
            return

        WindowIdentity.PopupResolver := (*) => Clipvim.PopupIdentity()
        Clipvim.Debug("declare rule=" Clipvim.Rule())
        Clipvim.StartEvents()

        Clipvim.Binds := KB.Bind("clipvim", {}, {
            next: {
                key: "j"
              , app: Clipvim.Rule()
              , priority: 100
              , desc: "剪贴板历史：下移一项"
              , fn: (*) => Clipvim.Move("down")
            }
          , prev: {
                key: "k"
              , app: Clipvim.Rule()
              , priority: 100
              , desc: "剪贴板历史：上移一项"
              , fn: (*) => Clipvim.Move("up")
            }
        })
    }
}

Modules.Register(Clipvim)
