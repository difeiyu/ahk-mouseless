class Apps {
    ; v1.7.0（T1/T2）：
    ;   旧实现 = Apps.Active(name) 里硬编码 explorer，且最后一条是
    ;   WinActive("ahk_exe explorer.exe") —— 任务栏 Shell_TrayWnd 也是 explorer.exe，
    ;   所以"托盘溢出窗打开时（前台=任务栏）"，Explorer 模块的 h/j/k/l/g 和
    ;   Tray 模块的 h/j/k/l 同时生效，一次按键两个动作。
    ;
    ;   现在：
    ;     - 作用域判定统一走 AppMatcher（与事件订阅同一套语义，支持 exe&class 组合）
    ;     - explorer 的别名**收紧到文件资源管理器窗口类**，任务栏/桌面不再算
    ;     - 新别名在这里登记一行就够，模块里不再自己写 WinActive
    static Valid := ["explorer"]

    ; 别名表：name → 规则（AppMatcher 语法）
    static Alias := Map(
        "explorer", "class:CabinetWClass|ExploreWClass"
    )

    static Spec(name) {
        if (Apps.Alias.Has(name))
            return Apps.Alias[name]
        return "exe:" name
    }

    ; 匹配串（KB 里 app 字段）：字符串或对象都行
    static Match(spec, target := "A") {
        if (IsObject(spec))
            return AppMatcher.Hit(spec, target)
        s := Trim("" spec)
        if (s = "" || s = "*")
            return true
        if (InStr(s, ":") || InStr(s, "|") || InStr(s, "&") || InStr(s, "*") || InStr(s, "."))
            return AppMatcher.Hit(s, target)     ; 明显是规则/进程名
        return AppMatcher.Hit(Apps.Spec(s), target)
    }

    ; ---------- 排除名单 ----------
    ; config.ini:  [General]  ExcludeAppByName = ["doubao.exe"]
    ; 语义：前台窗口属于名单里的进程时，脚本整体让位 —— 热键、热字串、
    ;       鼠标模式定时器全部不生效，全部按键走原生。
    ; 按 hwnd 缓存，避免每个按键都去查进程名。
    static ExclList := 0
    static ExclHwnd := 0
    static ExclVal := false

    static Excluded() {
        if (Apps.ExclList = 0)
            Apps.ExclList := Config.List("General", "ExcludeAppByName", "")
        if (Apps.ExclList.Length = 0)
            return false

        h := 0
        try h := WinExist("A")
        if (!h)
            return false
        if (h = Apps.ExclHwnd)
            return Apps.ExclVal

        name := ""
        try name := WinGetProcessName("ahk_id " h)
        v := false
        for n in Apps.ExclList
            if (StrLower(n) = StrLower(name))
                v := true
        Apps.ExclHwnd := h
        Apps.ExclVal := v
        return v
    }

    static ResetExclude() {
        Apps.ExclList := 0
        Apps.ExclHwnd := 0
        Apps.ExclVal := false
    }
}

class Guards {
    ; 焦点是否落在可输入的文本控件上（Win32 控件）
    static TextInput() {
        h := 0
        try h := ControlGetFocus("A")
        if (!h)
            return false
        cls := ""
        try cls := ControlGetClassNN(h)
        if (cls = "")
            return false
        return RegExMatch(cls, "i)^(edit|richedit|scintilla|searchbox|tedit|tdxedit)")
    }

    static NotTextInput() => !Guards.TextInput()
    static InMouseMode() => Modes.Is("mouse")

    ; 只有"干净"地按字母/数字时才吞键：带 Ctrl / Alt / Win 的组合键一律放行。
    ;
    ; 为什么必须加这道门（v1.6.2 实测）：吞键行注册的是裸键热键，而 AHK 的裸键热键
    ; 在按着 Ctrl/Alt/Win 时**照样会命中**并吞掉按键。于是本模块自己注入的
    ; Ctrl+Shift+M（WT 的 mark 模式开关）被自己的吞键热键吃掉，mark 模式打不开；
    ; 同理 normal 模式里的 ^c / ^v / ^z 这类组合键也被吞掉。
    static PlainKey() {
        ; 注意：GetKeyState 不认 "Win"，必须写 LWin/RWin（v1.6.2 实测会抛
        ; "Parameter #1 of GetKeyState is invalid. Specifically: Win"）
        return !(GetKeyState("Ctrl", "P") || GetKeyState("Ctrl")
              || GetKeyState("Alt", "P")  || GetKeyState("Alt")
              || GetKeyState("LWin", "P") || GetKeyState("LWin")
              || GetKeyState("RWin", "P") || GetKeyState("RWin"))
    }
}

class Config {
    static Ini := Paths.Ini("config")
    static Cache := Map()
    static LastError := ""

    static Get(section, key, def) {
        sig := section "." key
        if (Config.Cache.Has(sig))
            return Config.Cache[sig]

        v := def
        try {
            txt := IniText.ReadFile(Config.Ini)
            found := false
            parsed := IniText.Value(txt, section, key, &found)
            if (found)
                v := parsed
        } catch as e {
            Config.LastError := "读取 config.ini 失败：" e.Message
        }
        Config.Cache[sig] := v
        return v
    }
    static Bool(section, key, def) => (Config.Get(section, key, def ? 1 : 0) != 0)
    static Num(section, key, def)  => (Config.Get(section, key, def) + 0)

    static ValidateSection(section) {
        section := Trim("" section)
        if (section = "")
            throw Error("配置段名不能为空")
        if (InStr(section, "`r") || InStr(section, "`n"))
            throw Error("配置段名不能包含换行")
        if (InStr(section, "[") || InStr(section, "]"))
            throw Error("配置段名不能包含方括号 [ ]（它们是 INI 段头标记）")
        return section
    }

    static ValidateKey(key) {
        key := Trim("" key)
        if (key = "")
            throw Error("配置键名不能为空")
        if (InStr(key, "`r") || InStr(key, "`n"))
            throw Error("配置键名不能包含换行")
        if (InStr(key, "="))
            throw Error("配置键名不能包含等号 =（它是 config.ini 的键值分隔符）")
        return key
    }

    static ValidateValue(val) {
        val := "" val
        if (InStr(val, "`r") || InStr(val, "`n"))
            throw Error("配置值必须写在同一行，不能包含换行")
        return val
    }

    ; 写一项（v1.7.0：设置台的开关类选项用；键位仍然只写 keys.ini）
    ;
    ; 为什么不用 IniWrite：实测 v2.0.26 的 IniWrite 会把整个文件改写成 **UTF-16**，
    ; 而 IniRead 读不回来（同一个进程里紧接着读都返回默认值，见 test\tmp-ns 的实验），
    ; config.ini 里的中文注释也会跟着遭殃。所以这里按"读文本 → 改一行 → 写回 UTF-8"。
    static Set(section, key, val) {
        section := Config.ValidateSection(section)
        key := Config.ValidateKey(key)
        val := Config.ValidateValue(val)

        path := Config.Ini
        txt := IniText.ReadFile(path)
        s := IniText.Upsert(txt, section, key, val)
        try {
            SettingsStore.WriteTextAtomic(path, s, "UTF-8")
        } catch as e {
            Config.LastError := e.Message
            throw Error("config.ini 写入失败：" e.Message)
        }
        Config.LastError := ""
        Config.Cache[section "." key] := val
        return 1
    }

    ; 读列表型配置。两种写法都认：
    ;   ExcludeAppByName = ["doubao.exe", "game.exe"]
    ;   ExcludeAppByName = doubao.exe, game.exe
    static List(section, key, def := "") {
        raw := Config.Get(section, key, def)
        out := []
        pos := 1
        while (pos := RegExMatch(raw, '"([^"]+)"', &m, pos)) {
            out.Push(Trim(m[1]))
            step := StrLen(m[0])
            pos += (step > 0) ? step : 1
        }
        if (out.Length = 0)
            for p in StrSplit(raw, ",") {
                p := Trim(p)
                p := StrReplace(StrReplace(p, "[", ""), "]", "")
                if (p != "")
                    out.Push(p)
            }
        return out
    }
}


