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

; ---------- 一个窗口是谁 ----------
; 只用 hwnd 说话不可靠（重建就变），只按 exe 说话也不可靠（一个 exe 多个窗口），
; 所以这里一次性把能拿到的都记下来，判定/持久化各取所需。
class WindowIdentity {
    static PidName := Map()
    static PidPath := Map()

    ; 返回 Map：hwnd / pid / name / path / class / title / root / exists
    ; root = 顶层宿主窗口（GA_ROOTOWNER）：Edge 的气泡、各种弹出层都归并到主窗
    static Of(hwndOrTitle := "A") {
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

    static Forget(pid := 0) {
        if (pid) {
            if (WindowIdentity.PidName.Has(pid))
                WindowIdentity.PidName.Delete(pid)
            if (WindowIdentity.PidPath.Has(pid))
                WindowIdentity.PidPath.Delete(pid)
        }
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

    ; 持久化用的稳定键：exe 完整路径 + 类名 + 标题
    ; 不用 hwnd（每次重建都变），也不只用 exe（同 exe 多窗口会串）。
    static Key(id) {
        if (!IsObject(id))
            id := WindowIdentity.Of(id)
        p := id["path"] != "" ? id["path"] : id["name"]
        return p "|" id["class"] "|" id["title"]
    }

    static FromHwnd(hwnd) => WindowIdentity.Of(hwnd)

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
    static FilePath => A_ScriptDir . "\match.ini"
    static Cache := 0

    static All() {
        if (IsObject(MatchRules.Cache))
            return MatchRules.Cache
        m := Map()
        if (FileExist(MatchRules.FilePath)) {
            ; 自己按 UTF-8 读、自己拆行：实测 IniRead 遇到 UTF-8 BOM / UTF-16 会
            ; 认不出段名，静默返回默认值（lib\Keys.ahk 头部也记了同一个坑）。
            txt := ""
            try txt := FileRead(MatchRules.FilePath, "UTF-8")
            inSec := false
            for line in StrSplit(txt, "`n") {
                line := Trim(RTrim(line, "`r"))
                if (line = "" || SubStr(line, 1, 1) = ";")
                    continue
                if (SubStr(line, 1, 1) = "[" && SubStr(line, -1) = "]") {
                    inSec := (StrLower(Trim(line, "[] `t")) = "match")
                    continue
                }
                if (!inSec)
                    continue
                p := InStr(line, "=")
                if (!p)
                    continue
                m[Trim(SubStr(line, 1, p - 1))] := Trim(SubStr(line, p + 1))
            }
        }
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

    static Set(ns, rule) {
        ; 全量重写（条目只有几个）：写 UTF-8，不用 IniWrite（会把文件变成 UTF-16，
        ; IniRead 之后就读不出来；见 MatchRules.All 的注释）
        m := MatchRules.All()
        m[ns] := rule
        txt := "; 模块 → 应用匹配规则（设置台生成，也可以手改）`n[Match]`n"
        for k, v in m
            txt .= k "=" v "`n"
        try FileDelete(MatchRules.FilePath)
        try FileAppend(txt, MatchRules.FilePath, "UTF-8")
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
            field := "name"
            if (RegExMatch(c, "^(name|exe|title|class|path|pid):(.*)$", &m)) {
                field := AppMatcher.Field(m[1])
                c := m[2]
            }
            rxs := []
            for p in StrSplit(c, "|")
                rxs.Push(AppMatcher.Glob(p))
            groups.Push({field: field, rxs: rxs})
        }
        return groups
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
