; ============================================================
; Match.ahk —— 全项目唯一的"窗口身份 + 匹配"实现
;
; 为什么有这个文件（v1.7.0，T2）：
;   以前有**两套**匹配代码：
;     1) Events.Compile/Test        —— 事件订阅用（支持 name|exe|title|class:）
;     2) Core 的 Apps.Active(name)  —— 热键作用域用（只有一个硬编码的 explorer，
;        而且是 WinActive("ahk_exe explorer.exe")）
;   两套语义不同、都无法表达"exe 且 class"这种组合，于是
;   modules\powertoys-peek.ahk 只能写 {app: "PowerToys.Peek.UI.exe"}，
;   而那个 exe 在本机有 5 个顶层窗口（速览 + 2 个 SMTC + MSCTFIME + IME），
;   于是"在速览窗口按键"永远命中不了或者命中到别的窗口上。
;
;   现在：WindowIdentity（一个窗口是谁）+ AppMatcher（规则怎么判）都只在这里，
;   Events / Apps / KB / 设置台全部走它。**不要再写第二套判定。**
;
; 规则语法（字符串，两种写法可混用）：
;   "*.exe"                        —— 名字通配（老写法，等价 name:）
;   "exe:notepad.exe"              —— 进程名
;   "class:CabinetWClass|ExploreWClass"  —— 类名，| 表示"或"
;   "title:*速览*"                 —— 标题
;   "path:*\PowerToys\*"           —— exe 完整路径
;   "exe:PowerToys.Peek.UI.exe&class:WinUIDesktopWin32WindowClass"
;                                  —— & 表示"与"（多条件同时成立）
;   "" / "*"                       —— 全都匹配
;   对象/Map：{exe: "...", class: "..."} —— 字段之间"与"，字段值里 | 是"或"
;   未知字段名（例如 {app: "explorer"}）按 name 处理，并允许 Apps 注册别名。
; ============================================================

; ---------- 非前台 popup/menu 的键位策略 ----------
; 内容分类由具体模块（当前为 Clipvim 的 UIA 分类器）负责；Match 层只固化
; “某类浮层是否允许剪贴板 j/k 导航”的产品边界，避免各模块各自写反条件。
class PopupKind {
    static Clipboard := "clipboard"
    static Ime := "ime"
    static Emoji := "emoji"
    static Menu := "menu"
    static NativeMenu := "native-menu"
    static ChromiumMenu := "chromium-menu"
    static Foreign := "foreign"
    static Unknown := "unknown"
    static Pending := "pending"

    static Known := Map("clipboard", 1, "ime", 1, "emoji", 1
        , "menu", 1, "native-menu", 1, "chromium-menu", 1
        , "foreign", 1, "unknown", 1, "pending", 1)

    static Normalize(kind) {
        ; pending 是缓存重试窗口内的派生状态，不能作为首次 UIA 分类结果落缓存。
        if (kind = PopupKind.Pending)
            return PopupKind.Unknown
        return PopupKind.Known.Has(kind) ? kind : PopupKind.Unknown
    }

    ; 当前决策（2026-12-28 用户确认）：仅剪贴板列表接管 j/k。
    ; unknown/pending 是 XAML/UIA 冷启动期的保守兜底，不等同于通用菜单导航；
    ; IME、emoji、经典菜单、Chromium 菜单和其他明确外部浮层全部保留原生键位。
    static AllowsClipboardNavigation(kind, allowUnknownFallback := true) {
        if (kind = PopupKind.Clipboard)
            return true
        if (allowUnknownFallback
            && (kind = PopupKind.Unknown || kind = PopupKind.Pending))
            return true
        return false
    }
}

; ---------- 一个窗口是谁 ----------
; 只用 hwnd 说话不可靠（重建就变），只按 exe 说话也不可靠（一个 exe 多个窗口），
; 所以这里一次性把能拿到的都记下来，判定/持久化各取所需。
class WindowIdentity {
    static PidName := Map()
    static PidPath := Map()

    ; 返回 Map：hwnd / pid / name / path / class / title / root / exists
    ; root = 顶层宿主窗口（GA_ROOTOWNER）：Edge 的气泡、各种弹出层都归并到主窗
    ; 非前台弹层解析器：由具体模块（如 Win+V 剪贴板历史）注册。
    ; 返回 HWND、完整身份 Map 或 0。Match 层不认识具体业务窗口类，避免反向依赖 modules。
    static PopupResolver := 0

    static PopupOverride() {
        if (!IsObject(WindowIdentity.PopupResolver))
            return 0
        try {
            r := WindowIdentity.PopupResolver.Call()
            if (Type(r) = "Map" || IsInteger(r))
                return r
        } catch {
            ; 弹层探测是热键谓词的辅助链路：探测异常时按“没有弹层”处理，不能让热键线程报错。
        }
        return 0
    }

    static Of(hwndOrTitle := "A") {
        if (hwndOrTitle = "A") {
            popup := WindowIdentity.PopupOverride()
            if (Type(popup) = "Map")
                return popup
            if (IsInteger(popup) && popup)
                hwndOrTitle := popup
        }
        h := WindowIdentity.Resolve(hwndOrTitle)
        id := Map("hwnd", h, "pid", 0, "name", "", "path", "", "class", "", "title", ""
                , "root", h, "exists", false)
        if (!h || !WinExist("ahk_id " h))
            return id
        try id["pid"] := WinGetPID("ahk_id " h)
        try id["class"] := WinGetClass("ahk_id " h)
        try id["title"] := WinGetTitle("ahk_id " h)
        id["name"] := WindowIdentity.NameOf(id["pid"])
        id["path"] := WindowIdentity.PathOf(id["pid"], id["name"])
        id["root"] := WindowIdentity.Root(h)
        id["exists"] := true
        return id
    }

    ; 进程名/路径各缓存一层：热键每次按下都要判作用域，别每次都开进程句柄
    static NameOf(pid) {
        if (!pid)
            return ""
        if (WindowIdentity.PidName.Has(pid))
            return WindowIdentity.PidName[pid]
        nm := ""
        try nm := ProcessGetName(pid)
        if (WindowIdentity.PidName.Count > 400)
            WindowIdentity.PidName := Map()
        WindowIdentity.PidName[pid] := nm
        return nm
    }

    static PathOf(pid, name := "") {
        if (!pid)
            return ""
        if (WindowIdentity.PidPath.Has(pid))
            return WindowIdentity.PidPath[pid]
        p := ""
        try p := ProcessGetPath(pid)
        if (p = "")
            p := name
        if (WindowIdentity.PidPath.Count > 400)
            WindowIdentity.PidPath := Map()
        WindowIdentity.PidPath[pid] := p
        return p
    }

    static Resolve(hwndOrTitle) {
        if (hwndOrTitle = "A")
            return WindowIdentity.Effective()
        if (IsInteger(hwndOrTitle))
            return hwndOrTitle
        h := WinExist(hwndOrTitle)
        return h ? h : 0
    }

    ; ---------- 「现在该按谁的身份判作用域」 ----------
    ; 有的系统外壳弹层**永远不抢前台**：托盘溢出窗 NotifyIconOverflowWindow 打开时，
    ; 前台仍然停在任务栏 Shell_TrayWnd 上（v1.7.0 真机实测，见踩坑清单第 89 条：
    ; fg=Shell_TrayWnd，GetGUIThreadInfo().hwndActive 也还是 Shell_TrayWnd，
    ; 只有 hwndFocus 指向溢出窗里的一个 Button）。
    ;
    ; 所以"按 exe&class 写作用域"的模块（modules\Tray.ahk）用 WinActive 永远匹配不上。
    ; 这里做一次**兜底解析**：前台是已知外壳宿主时，若同进程有它的弹层且可见，
    ; 就把弹层当成"当前操作目标"。表里再加一行就能支持别的弹层（日历、音量…）。
    static ShellHost := Map(
        "Shell_TrayWnd", "NotifyIconOverflowWindow"
      , "Shell_SecondaryTrayWnd", "NotifyIconOverflowWindow"
    )

    static Effective() {
        fg := WinExist("A")
        if (!fg)
            return 0

        popup := WindowIdentity.PopupOverride()
        if (Type(popup) = "Map") {
            ph := AppMatcher.Get(popup, "hwnd")
            if (ph != "")
                return Integer(ph)
        } else if (IsInteger(popup) && popup) {
            return popup
        }

        cls := ""
        try cls := WinGetClass("ahk_id " fg)
        if (!WindowIdentity.ShellHost.Has(cls))
            return fg
        want := WindowIdentity.ShellHost[cls]
        pid := 0
        try pid := WinGetPID("ahk_id " fg)
        h := 0
        for w in WinGetList("ahk_class " want) {
            if (!DllCall("IsWindowVisible", "Ptr", w, "Int"))
                continue
            p := 0
            try p := WinGetPID("ahk_id " w)
            if (pid && p && p != pid)
                continue
            h := w
            break
        }
        return h ? h : fg
    }

    ; 顶层宿主窗口。Edge/Chrome 的气泡、托盘弹出层都是"另一个顶层窗口"，
    ; 但它们有同一个 GA_ROOTOWNER，模式记忆/作用域必须按它归并。
    static Root(hwnd) {
        if (!hwnd)
            return 0
        r := 0
        try r := DllCall("GetAncestor", "Ptr", hwnd, "UInt", 3, "Ptr")   ; GA_ROOTOWNER
        return r ? r : hwnd
    }

    ; 人类可读 / 旧版兼容键：exe 完整路径 + 类名 + 标题。
    ; 标题是匹配属性，会随文档、文件夹和加载状态变化，也可被多个窗口共用，
    ; 因此它不再适合作为"同一扇窗口"的持久身份。新代码请按用途选择：
    ;   PersistKey → WinState 的稳定家族键（路径 + 类名，可选 AUMID）
    ;   RuntimeKey → Modes 墓碑等单次运行的窗口实例键（再加 pid + hwnd）
    ;   Key        → 设置台展示 / 旧 winstate 兼容，不用于新写入的身份判断
    static Key(id) {
        if (!IsObject(id))
            id := WindowIdentity.Of(id)
        p := id["path"] != "" ? id["path"] : id["name"]
        return p "|" id["class"] "|" id["title"]
    }

    ; 跨标题变化稳定的"窗口家族"键。同 exe/class 的多个窗口会共享该键，
    ; WinState 用槽位绑定与标题/几何提示区分实例，而不是把标题拼进主键。
    static PersistKey(id) {
        if (!IsObject(id))
            id := WindowIdentity.Of(id)
        p := id["path"] != "" ? id["path"] : id["name"]
        return p "|" id["class"]
    }

    ; 单次运行内的窗口实例键：不读取标题，hwnd 重建即视为新实例。
    ; 进程 + 类名的"跨 hwnd"别名只在类实例唯一时由 Modes 额外登记。
    static RuntimeKey(id) {
        if (!IsObject(id))
            id := WindowIdentity.Of(id)
        return WindowIdentity.PersistKey(id) "|pid=" id["pid"] "|hwnd=" id["hwnd"]
    }

    ; 供墓碑使用的进程级别名：同一进程内该类只此一个顶层窗口时才成立。
    ; 多窗口应用（资源管理器、终端多窗）返回空串，避免退出一个窗口后所有窗口被禁。
    static ProcessAlias(id) {
        if (!IsObject(id))
            id := WindowIdentity.Of(id)
        if (!id["pid"] || !id["exists"] || !id["class"])
            return ""
        n := 0
        for h in WinGetList("ahk_pid " id["pid"]) {
            if (WinGetClass("ahk_id " h) != id["class"])
                continue
            if (DllCall("GetAncestor", "Ptr", h, "UInt", 2, "Ptr") != h) ; GA_ROOT
                continue
            n += 1
            if (n > 1)
                return ""
        }
        return n = 1 ? WindowIdentity.PersistKey(id) "|pid=" id["pid"] : ""
    }

    ; 调试/日志用的一行摘要
    static Text(id) {
        if (!IsObject(id))
            id := WindowIdentity.Of(id)
        return Format("{} [{}] pid={} title={}", id["name"], id["class"], id["pid"], id["title"])
    }
}

; ---------- 规则从哪来 ----------
; 匹配规则属于"配置"（用户可能想覆盖、锁定，设置台要能看见/能改），
; 但不能塞进 config.ini 的 [模块] 段 —— 那是 AB 开关，规则是表达式。
; 所以单独一个 match.ini，格式和 keys.ini 一样：一行一个 模块 → 规则。
;   [Match]
;   peek=exe:PowerToys.Peek.UI.exe&class:WinUIDesktopWin32WindowClass
;   explorer=class:CabinetWClass|ExploreWClass
; 文件不存在 / 没写这一行 → 用模块自己的默认规则。
class MatchRules {
    static FilePath => Paths.Ini("match")
    static Cache := 0

    static All() {
        if (IsObject(MatchRules.Cache))
            return MatchRules.Cache
        ; match.ini 与 keys.ini 同为“段 + key=value”文本，统一走 IniText，
        ; 避免 BOM/CRLF/编码回退和段识别出现第二套实现。
        txt := IniText.ReadFile(MatchRules.FilePath)
        m := IniText.ParseSection(txt, "Match")
        MatchRules.Cache := m
        return m
    }

    static Reload() {
        MatchRules.Cache := 0
    }

    ; 取某个模块的规则：match.ini 优先，否则默认
    static Get(ns, def := "*") {
        m := MatchRules.All()
        if (!m.Has(ns))
            return def
        v := m[ns]
        return (v = "" || v = "default") ? def : v
    }

    ; 取规则 + 直接找窗口：不想自己写 Explorer.Rule() 的时候用这两个
    ;   MatchRules.Find("explorer")            → 身份 Map / 0
    ;   MatchRules.Windows("explorer")         → 身份 Map 数组
    ; 注意：match.ini 里没写这个模块时规则是 "*"，那就是"所有窗口"，别当成"没找到"。
    static Find(ns, opts := {})    => AppMatcher.First(MatchRules.Get(ns, "*"), opts)
    static Windows(ns, opts := {}) => AppMatcher.Windows(MatchRules.Get(ns, "*"), opts)

    static ValidateName(ns) {
        ns := Trim("" ns)
        if (ns = "")
            throw Error("命名空间不能为空")
        if (InStr(ns, "`r") || InStr(ns, "`n"))
            throw Error("命名空间不能包含换行")
        if (InStr(ns, "="))
            throw Error("命名空间不能包含等号 =（它是 match.ini 的键值分隔符）")
        return ns
    }

    static ValidateRule(rule) {
        rule := Trim("" rule)
        if (InStr(rule, "`r") || InStr(rule, "`n"))
            throw Error("匹配规则必须写在同一行，不能包含换行")
        if (rule = "" || rule = "default" || rule = "*")
            return rule

        for clause in StrSplit(rule, "&") {
            if (Trim(clause) = "")
                continue
            parsed := AppMatcher.ParseClause(clause)
            if (parsed.Field != "pid" && parsed.Field != "hwnd")
                continue

            fieldLabel := (parsed.Field = "pid") ? "pid（进程 ID）" : "hwnd（窗口句柄）"
            pattern := Trim(parsed.Pattern)
            if (pattern = "")
                throw Error(fieldLabel " 条件不能为空；多个候选请使用 | 分隔")
            for candidate in StrSplit(pattern, "|") {
                value := Trim(candidate)
                if (value = "")
                    throw Error(fieldLabel " 候选不能为空；多个十进制 ID 请使用 | 分隔")
                if (!RegExMatch(value, "^[0-9*]+$"))
                    throw Error(fieldLabel " 只能填写十进制数字或 * 通配片段，多个候选使用 | 分隔；不支持 0x 十六进制、负号、逗号或空格：" value)
            }
        }
        return rule
    }

    static ValidateEntry(ns, rule) {
        return [MatchRules.ValidateName(ns), MatchRules.ValidateRule(rule)]
    }

    static Set(ns, rule) {
        ; match.ini 是逐行 key=value 文本；先校验分隔符/换行，避免原子写入本身成功
        ; 却让下一次 All() 解析出另一个键或截断规则。
        ns := MatchRules.ValidateName(ns)
        rule := MatchRules.ValidateRule(rule)

        ; 全量重写（条目只有几个）：写 UTF-8，不用 IniWrite（会改写编码且可能丢注释）。
        ; 经 SettingsStore 同目录临时文件原子替换，避免写一半/删除后失败留下空文件。
        m := MatchRules.All()
        txt := "; 模块 → 应用匹配规则（设置台生成，也可以手改）`n[Match]`n"
        for k, v in m {
            val := (k = ns) ? rule : v
            txt .= k "=" val "`n"
        }
        if (!m.Has(ns))
            txt .= ns "=" rule "`n"
        SettingsStore.WriteTextAtomic(MatchRules.FilePath, txt, "UTF-8")
        MatchRules.Cache := 0
        return 1
    }
}

class AppMatcher {
    ; 编译成 [{field, rxs:[正则...]}, ...]：组之间"与"，组内"或"
    static Compile(spec) {
        groups := []
        if (!IsSet(spec) || spec = "" || spec = "*")
            return groups
        if (IsObject(spec)) {                       ; Map / 字面量对象
            pairs := (Type(spec) = "Map") ? spec : spec.OwnProps()
            for field, pat in pairs {
                f := AppMatcher.Field(field)
                rxs := []
                for p in StrSplit("" pat, "|")
                    rxs.Push(AppMatcher.Glob(p))
                groups.Push({field: f, rxs: rxs})
            }
            return groups
        }
        s := Trim(spec)
        if (s = "" || s = "*")
            return []
        for clause in StrSplit(s, "&") {
            c := Trim(clause)
            if (c = "")
                continue
            parsed := AppMatcher.ParseClause(c)
            rxs := []
            for p in StrSplit(parsed.Pattern, "|")
                rxs.Push(AppMatcher.Glob(p))
            groups.Push({field: parsed.Field, rxs: rxs})
        }
        return groups
    }

    ; 解析单个“字段:模式”AND 子句；未写已知前缀时按旧的 name 通配处理。
    ; 持久化校验和运行时编译共用此入口，避免字段大小写/前缀识别漂移。
    static ParseClause(clause) {
        c := Trim(clause)
        field := "name"
        pattern := c
        if (RegExMatch(c, "i)^(name|exe|title|class|path|pid|hwnd):(.*)$", &m)) {
            field := AppMatcher.Field(m[1])
            pattern := m[2]
        }
        return {Field: field, Pattern: pattern}
    }

    ; 字段名归一：老写法 exe/app 都是"进程名"
    static Field(name) {
        n := StrLower(Trim(name))
        switch n {
            case "exe", "app", "process", "name": return "name"
            case "title", "class", "path", "pid", "hwnd": return n
        }
        return "name"
    }

    ; 含 * 的模式 → 锚定正则，其余按字面量
    static Glob(p) {
        p := Trim(p)
        body := ""
        i := 0
        for s in StrSplit(p, "*") {
            i += 1
            if (i > 1)
                body .= ".*"
            body .= "\Q" s "\E"
        }
        return "i)^" body "$"
    }

    ; 规则里的字段 → 窗口身份里的值
    static Value(id, field) {
        if (!IsObject(id))
            id := WindowIdentity.Of(id)
        if (field = "name" || field = "exe")
            return AppMatcher.Get(id, "name")
        if (field = "path") {
            p := AppMatcher.Get(id, "path")
            return p != "" ? p : AppMatcher.Get(id, "name")
        }
        if (field = "title" || field = "class" || field = "pid" || field = "hwnd")
            return "" AppMatcher.Get(id, field)
        return ""
    }

    ; 身份可能是 Map，也可能是 Events.Info 那种字面量对象：统一安全取值
    static Get(id, field) {
        if (Type(id) = "Map")
            return id.Has(field) ? id[field] : ""
        if (IsObject(id) && id.HasProp(field))
            return id.%field%
        return ""
    }

    static Test(groups, id) {
        for g in groups {
            hit := false
            v := AppMatcher.Value(id, g.field)
            for rx in g.rxs {
                if (RegExMatch(v, rx)) {
                    hit := true
                    break
                }
            }
            if (!hit)
                return false
        }
        return true
    }

    ; 一次性便利入口：规则 + 窗口（hwnd 或 "A" 或身份 Map）
    static Hit(spec, target := "A") {
        id := IsObject(target) ? target : WindowIdentity.Of(target)
        return AppMatcher.Test(AppMatcher.Compile(spec), id)
    }

    ; ---------- 反查：把规则变成"窗口" ----------
    ; 热键作用域那条路是"给我 hwnd，我判它像不像"（Hit）。模块里常见的另一句话是
    ; 反过来的："这条规则说的那个窗口在哪儿？"——以前只能在模块里手写 WinGetList 循环，
    ; 一处写错就又是第二套判定。这里给一个入口，判定仍然只有 AppMatcher.Test 一份。
    ;
    ;   for id in AppMatcher.Windows(Explorer.Rule())
    ;       Util.Log(WindowIdentity.Text(id))        ; name [class] pid=… title=…
    ;
    ; 返回 [{hwnd, pid, name, path, class, title, root, exists}, …]（Map，和
    ; WindowIdentity.Of 同一个形状，键名可以直接 id["hwnd"] / id["title"] 取）。
    ; opts：
    ;   visible  默认 true —— 只要 IsWindowVisible 的
    ;   topOnly  默认 true —— 只留顶层宿主（root = 自己），滤掉 owned 弹层 / Edge 气泡
    ;   exclude  排除一个 hwnd（"除了我自己"就传 A_ScriptHwnd）
    static Windows(spec, opts := {}) {
        visible := opts.HasOwnProp("visible") ? opts.visible : true
        topOnly := opts.HasOwnProp("topOnly") ? opts.topOnly : true
        skip    := opts.HasOwnProp("exclude") ? opts.exclude : 0
        groups  := AppMatcher.Compile(spec)
        out := []
        for h in WinGetList() {
            if (skip && h = skip)
                continue
            if (visible && !DllCall("IsWindowVisible", "Ptr", h, "Int"))
                continue
            id := WindowIdentity.Of(h)
            if (!id["exists"])
                continue
            if (topOnly && id["root"] != h)
                continue
            if (!AppMatcher.Test(groups, id))
                continue
            out.Push(id)
        }
        return out
    }

    ; 只要"那一个"：返回身份 Map，找不到返回 0（调用方判 if 就行）
    static First(spec, opts := {}) {
        list := AppMatcher.Windows(spec, opts)
        return list.Length ? list[1] : 0
    }

    ; 前台窗口满足规则吗（只判一个，不枚举；热键里最常用的那种问题）
    static Active(spec) => AppMatcher.Hit(spec, "A")

    ; ---------- 解释（设置台/日志用） ----------
    ; 返回 [{field, pat, value, ok}...]：哪一条没过，一眼看出来
    static Explain(spec, target := "A") {
        id := IsObject(target) ? target : WindowIdentity.Of(target)
        out := []
        for g in AppMatcher.Compile(spec) {
            v := AppMatcher.Value(id, g.field)
            ok := false
            pat := ""
            for rx in g.rxs {
                pat .= (pat = "" ? "" : "|") AppMatcher.UnGlob(rx)
                if (!ok && RegExMatch(v, rx))
                    ok := true
            }
            out.Push({field: g.field, pat: pat, value: v, ok: ok})
        }
        return out
    }

    ; 反解 Glob() 生成的正则，只用于展示
    static UnGlob(rx) {
        s := RegExReplace(rx, "^i\)\^", "")
        s := RegExReplace(s, "\$$", "")
        s := StrReplace(s, "\E.*\Q", "*")
        s := StrReplace(s, "\Q", "")
        s := StrReplace(s, "\E", "")
        return s
    }

    static Text(spec, target := "A") {
        parts := ""
        for r in AppMatcher.Explain(spec, target) {
            if (parts != "")
                parts .= "  "
            parts .= Format("{}:{}={} {}", r.field, r.pat, r.value, r.ok ? "✓" : "✗")
        }
        return parts != "" ? parts : "（无规则 = 全匹配）"
    }
}
