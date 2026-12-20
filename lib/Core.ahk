; ============================================================
; lib/Core.ahk
;
;   Modes    当前模式（base / mouse）;   Apps     应用作用域（explorer）+ 排除名单（这些进程里脚本整体让位）
;   Guards   通用条件（只收窄，不参与冲突判定）
;   KB       唯一注册表：动作声明 → 校验 → 排序 → 注册 → 统计 → 错误兜底
;   Config   config.ini（只存与默认值不同的项）
;   Keys     keys.ini（动作 ID → 键，GUI 改这里）
;   Stats    stats.ini（动作 ID → 累计次数）
;   App      启动流程
;
; 三层结构：
;   动作层  KB.Action("explorer.next", "说明", 函数, {key:"j", app:"explorer"})
;   键位层  keys.ini 里一行：explorer.next=j
;   注册层  KB.Apply() 合并两者 → 算分 → 注册，键位表里没有的项用默认键
;
; 冲突判定（启动时静态完成，不靠书写顺序）：
;   优先级得分 = 模式(2) + 应用(1)
;   同键同分且可能同时成立  → 启动报错
;   同键不同分              → 分高者先注册（AHK 先匹配先赢）
; ============================================================

#Include Keys.ahk
#Include Stats.ahk


; v1.4.5：鼠标模式的最低层吞键（WH_KEYBOARD_LL），所有测试都靠 Core 带进来
#Include KeyGuard.ahk

; v1.5：系统窗口/控件事件（SetWinEventHook）。模块想用"切窗口 / 窗口没了"这类信号
; 时直接用 Events.On(...)，不用自己写 SetTimer 轮询。
#Include Events.ahk

; 注意：Array.Has() 在 v2 里是按"索引"判断，不是按"值"。
; 判断某个值是否在列表里必须自己遍历。
InList(list, v) {
    for item in list
        if (item = v)
            return true
    return false
}

class Modes {
    ; base   = 主模式（就是 vim 的 insert：裸键全部原生，只有 <# 前缀键和热字串在工作）
    ; normal / visual = modules\Vim.ahk 的符号层，进入全靠热键，没有任何自动判断
    ; mouse  = 全模态鼠标模式
    static Valid := ["base", "normal", "visual", "mouse"]
    static Current := "base"
    static Is(name) => (name = "*" || Modes.Current = name)

    ; ---------- v1.4.5：切窗口就退回主模式 ----------
    ; 用户口径：normal / visual / 鼠标模式里，只要前台窗口变了就回主模式。
    ; 做法是"进模式时记住前台 hwnd，之后 120ms 轮询一次"（不是 SetWinEventHook：
    ; 那个要跨线程回调，跟 AHK 的钩子线程搅在一起很容易卡死；120ms 的轮询
    ; 只是读一个 hwnd，代价可以忽略）。
    ; 退出动作由各模块自己注册（LeaveFns），Core 不反向依赖 modules。
    static LeaveFns := Map()          ; "normal" / "visual" / "mouse" → 退出函数
    static FocusExit := true          ; [General] FocusExit=0 关掉这个行为
    static WatchHwnd := 0
    static Watching := false
    static WatchFn := (*) => Modes.CheckFocus()
    static MyPid := 0

    ; 模块在自己的 Declare 里登记：Modes.OnLeave("mouse", (*) => Mouse.Leave())
    static OnLeave(mode, fn) {
        Modes.LeaveFns[mode] := fn
    }

    static Watch() {
        Modes.WatchHwnd := WinExist("A")
        if (!Modes.FocusExit || Modes.Watching)
            return
        Modes.Watching := true
        SetTimer(Modes.WatchFn, 120)
    }

    static Unwatch() {
        if (!Modes.Watching)
            return
        SetTimer(Modes.WatchFn, 0)
        Modes.Watching := false
    }

    ; 前台窗口变了 → 让当前模式退出（回 base）
    static CheckFocus(*) {
        if (Modes.Current = "base") {
            Modes.Unwatch()
            return
        }
        h := WinExist("A")
        if (!h || h = Modes.WatchHwnd)
            return
        ; 自己进程里的窗口（模式条 / 提示条）不算切窗口，只有设置台算
        if (!Modes.MyPid)
            Modes.MyPid := DllCall("GetCurrentProcessId", "UInt")
        pid := 0
        try pid := WinGetPID("ahk_id " h)
        if (pid = Modes.MyPid && WinGetTitle("ahk_id " h) != "AutoHotkey64 设置")
            return
        Modes.WatchHwnd := h
        Modes.Kick()
    }

    static Kick() {
        fn := Modes.LeaveFns.Has(Modes.Current) ? Modes.LeaveFns[Modes.Current] : 0
        Util.Log("前台窗口变了，退出 " Modes.Current " 模式")
        if (fn)
            fn.Call()
        else
            Modes.Current := "base"
        Modes.Unwatch()
    }
}

class Apps {
    static Valid := ["explorer"]

    static Active(name) {
        if (name = "explorer")
            return (WinActive("ahk_class CabinetWClass")
                 || WinActive("ahk_class ExploreWClass")
                 || WinActive("ahk_exe explorer.exe"))
        return false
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
}

class Config {
    static Ini := A_ScriptDir "\config.ini"
    static Cache := Map()

    static Get(section, key, def) {
        sig := section "." key
        if (Config.Cache.Has(sig))
            return Config.Cache[sig]
        v := def
        try v := IniRead(Config.Ini, section, key, def)
        Config.Cache[sig] := v
        return v
    }
    static Bool(section, key, def) => (Config.Get(section, key, def ? 1 : 0) != 0)
    static Num(section, key, def)  => (Config.Get(section, key, def) + 0)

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

class KB {
    static Items := []
    static Warnings := []
    static Registered := 0      ; 真正挂上的热键个数（同一个键的多个声明合并成一个）
    static Merged := 0          ; 其中"多声明合并成 1 个热键"的键有几个
    static Preds := []          ; 每个注册的热键一个 HotIf 谓词，必须持有引用

    ; 声明一条绑定。mode / app 缺省为 "*"（任意）。
    ; 注意：fn / guard 必须是「闭包」，不能是裸方法引用，理由见 AssertCallback。
    ; id 是动作 ID（小写点分，如 explorer.next）。没有 id 的绑定视为匿名绑定，
    ; 不进 GUI、不计数 —— 只有测试代码会这么写。
    static Add(key, fn, desc, mode := "*", app := "*", guard := 0, id := "", defKey := "") {
        KB.AssertCallback(fn, "处理函数", key)
        if (guard != 0)
            KB.AssertCallback(guard, "守卫条件", key)
        score := (mode = "*" ? 0 : 2) + (app = "*" ? 0 : 1)
        KB.Items.Push({Key: key, Fn: fn, Desc: desc, Mode: mode, App: app
                     , Guard: guard, Score: score, Id: id, DefKey: defKey})
    }

    ; ---------- 动作层 ----------
    ; KB.Action 是模块唯一该用的写法：
    ;   KB.Action("explorer.next", "下移一项", (*) => Explorer.OnJ(), {key: "j", app: "explorer"})
    ; opts 可含 key / mode / app / guard（guard 用名字："text" "nottext" "inmouse"）。
    ; 键位覆盖来自 keys.ini：有值就用它，写 none 表示停用（不注册）。
    static Action(id, desc, fn, opts := {}) {
        if (id = "")
            throw ValueError("动作缺少 ID：" desc)
        defKey := opts.HasOwnProp("key") ? opts.key : ""
        if (defKey = "")
            throw ValueError(id " 缺少默认键（key）")

        if (Keys.Disabled(id))
            return 0

        key := defKey
        ov := Keys.Get(id, "")
        if (ov != "")
            key := ov

        KB.Add(key, fn, desc
             , opts.HasOwnProp("mode")  ? opts.mode  : "*"
             , opts.HasOwnProp("app")   ? opts.app   : "*"
             , KB.GuardByName(opts.HasOwnProp("guard") ? opts.guard : "")
             , id, defKey)
        return 1
    }

    ; ---------- 声明键的唯一入口（模块只用这个） ----------
    ; KB.Bind(ns, 默认值, 表) —— 一个键在表里写一次，其余全部自动派生：
    ;   动作 ID = ns . "." . 名字（设置台/统计/keys.ini 都用这个 ID）
    ;   keys.ini 只查一次：有值用值，写 none 就停用
    ;   fn 缺省 = 只吞键；up / shift 自动补出 "<key> Up"、"<key>+Shift" 变体
    ; 返回 Map(名字 → 生效键名)：轮询类模块（鼠标）直接索引，不再有第二份键名。
    ;
    ; 行内字段：
    ;   key    必填。默认键；写 "h|Left" 表示一个动作绑多个键
    ;   desc   设置台/日志里显示的名字，缺省用名字
    ;   fn     按下时执行；缺省 = 只吞键（不做事）
    ;   up     抬起时执行（自动注册 "<key> Up"），可配 upDesc
    ;   shift  1 = 额外注册 Shift 变体（吞键用；鼠标模式慢速档必需）
    ;   mode / app / guard  覆盖表头默认值；guard 写 "text"/"nottext"/"inmouse"
    static Bind(ns, defaults, table) {
        if (!IsObject(defaults) || !IsObject(table))
            throw ValueError(ns "：Bind 的参数必须是 {…} 对象（没有默认值就传 {}）")

        ; AHK v2 的坑（实测，会静默卡死）：{…} 对象不支持 for-in
        ; （报 "Value not enumerable" 且没 /ErrorStdOut 时连错误都不显示），
        ; 只能 for k in obj.OwnProps()；而且 OwnProps 是**按名字字典序**返回的，
        ; 不是书写顺序 —— 所以表里键的书写顺序不代表注册顺序。
        ; 这不影响匹配：同模块内的键本来就互不相同（重复会冲突），
        ; 跨模块的先后由 App.Start() 里的 Declare 顺序决定。
        out := Map()
        for name in table.OwnProps() {
            row := table.%name%
            id := ns "." name
            if (!row.HasOwnProp("key") || row.key = "")
                throw ValueError(id " 缺少默认键（key）")

            if (Keys.Disabled(id)) {
                out[name] := ""
                continue
            }

            desc  := row.HasOwnProp("desc")  ? row.desc  : name
            mode  := KB.Opt(row, defaults, "mode", "*")
            app   := KB.Opt(row, defaults, "app", "*")
            guardName := KB.Opt(row, defaults, "guard", "")
            fn    := row.HasOwnProp("fn") ? row.fn : KB.Swallow
            doShift := row.HasOwnProp("shift") ? row.shift : false

            ov := Keys.Raw(id)
            eff := (ov != "") ? ov : row.key        ; keys.ini 覆盖只在这里解析一次
            out[name] := eff

            for k in StrSplit(eff, "|") {
                k := Trim(k)
                if (k = "")
                    continue
                KB.Add(k, fn, desc, mode, app, KB.GuardByName(guardName), id, row.key)
                if (doShift && KB.PlainKey(k))
                    KB.Add("+" k, KB.Swallow, desc "（Shift 吞键）"
                         , mode, app, KB.GuardByName(guardName), "", row.key)
            }

            if (row.HasOwnProp("up")) {
                upDesc := row.HasOwnProp("upDesc") ? row.upDesc : desc "（松开）"
                for k in StrSplit(eff, "|") {
                    k := Trim(k)
                    if (k != "")
                        KB.Add(k " Up", row.up, upDesc
                             , mode, app, KB.GuardByName(guardName), "", row.key)
                }
            }
        }
        return out
    }

    ; 只吞键、不做事的回调（Bind 里 fn 缺省时用）
    static Swallow := (*) => 0

    ; 生成一行"只吞键"（app / guard 随表头；mode 不写就随表头）。
    ; 行名必须唯一且大小写不冲突（{…} 对象的属性名不分大小写），所以统一走 SWName。
    static Noop(table, key, label, mode := "") {
        name := KB.SWName(key)
        if (table.HasOwnProp(name))
            throw ValueError("吞键行名重复：" name "（键 " key "）")
        row := {key: key, desc: label "：吞键（" key "）"}
        if (mode != "")
            row.mode := mode
        table.%name% := row
    }

    ; 吞键行的行名规则：裸小写 sw_l_x / 裸大写 sw_u_X / 裸数字 sw_n_5 / Shift+数字 sw_s_4 / 其它 sw_k_xxx
    static SWName(k) {
        if (RegExMatch(k, "^[a-z]$"))
            return "sw_l_" k
        if (RegExMatch(k, "^[A-Z]$"))
            return "sw_u_" k
        if (RegExMatch(k, "^\d$"))
            return "sw_n_" k
        if (RegExMatch(k, "^\+.$"))
            return "sw_s_" SubStr(k, 2)
        return "sw_k_" k
    }

    ; 批量吞键：letters（"cdfz"）+ 可选数字与 Shift+数字。
    ; skip 里的键跳过（比如 Shift+4 已经绑给"行尾"了）。
    ; mode 一定要给：表头没写 mode 时行会落到 "*"，那就是全局吞键 —— 打字都会坏。
    static SwallowAll(table, label, lower, upper, digits := true, skip := [], mode := "") {
        for ch in StrSplit(lower, "")
            KB.Noop(table, ch, label, mode)
        for ch in StrSplit(upper, "")
            KB.Noop(table, ch, label, mode)
        if (!digits)
            return
        for ch in StrSplit("1234567890", "") {
            if (!InList(skip, ch))
                KB.Noop(table, ch, label, mode)
            if (!InList(skip, "+" ch))
                KB.Noop(table, "+" ch, label, mode)
        }
    }

    ; v1.4.5：**自动**补齐吞键 —— 不再手写"abcdemopqrstvwxz"这种字符串。
    ; 手写名单的坑（v1.4.4 线下就踩了）：改了键位忘了改名单，
    ; 于是 u / n / y 在鼠标模式里既不移动也不吞键，直接漏进前台程序。
    ; 这里改成"表里用到的键全部跳过，其余字母/数字全吞"，换键位不用动它。
    ; 注意：必须和 Bind 用同一套 keys.ini 覆盖规则，否则算出来的"用到"是错的。
    static SwallowRest(ns, table, label, mode, letters := "abcdefghijklmnopqrstuvwxyz", digits := true) {
        used := Map()
        for name in table.OwnProps() {
            row := table.%name%
            if (!row.HasOwnProp("key"))
                continue
            eff := Keys.Raw(ns "." name)
            eff := (eff != "") ? eff : row.key
            for k in StrSplit(eff, "|") {
                k := Trim(k)
                if (k != "")
                    used[KB.NormKey(k)] := 1
            }
            if (row.HasOwnProp("shift") && row.shift) {
                for k in StrSplit(eff, "|") {
                    k := Trim(k)
                    if (k != "" && KB.PlainKey(k))
                        used[KB.NormKey("+" k)] := 1
                }
            }
        }
        n := 0
        for ch in StrSplit(letters, "") {
            if (!used.Has(KB.NormKey(ch))) {
                KB.Noop(table, ch, label, mode)
                n += 1
            }
            up := StrUpper(ch)
            if (!used.Has(KB.NormKey(up))) {
                KB.Noop(table, up, label, mode)
                n += 1
            }
        }
        if (digits) {
            for ch in StrSplit("1234567890", "") {
                if (!used.Has(KB.NormKey(ch))) {
                    KB.Noop(table, ch, label, mode)
                    n += 1
                }
                if (!used.Has(KB.NormKey("+" ch))) {
                    KB.Noop(table, "+" ch, label, mode)
                    n += 1
                }
            }
        }
        return n
    }

    static Opt(row, defaults, name, def) {
        if (row.HasOwnProp(name))
            return row.%name%
        if (defaults.HasOwnProp(name))
            return defaults.%name%
        return def
    }

    ; 能否加 Shift 变体：裸键才行（带修饰键、组合键、抬起事件都不行）
    static PlainKey(k) {
        if (k = "" || InList(["Shift", "Ctrl", "Alt", "Win"], k))
            return false
        if (InStr(k, " & ") || InStr(k, " Up"))
            return false
        return !RegExMatch(k, "[\^!\+#<>]")
    }

    static GuardByName(name) {
        if (name = "" || name = 0)
            return 0
        switch name {
            case "text":    return (*) => Guards.TextInput()
            case "nottext": return (*) => Guards.NotTextInput()
            case "inmouse": return (*) => Guards.InMouseMode()
        }
        throw ValueError("未知守卫名：" name "（可用：text / nottext / inmouse）")
    }

    ; AHK v2 的坑：Class.StaticMethod 取到的是「未绑定 this 的方法对象」。
    ; 它存进变量后无论 .Call() 还是 f() 调用，都会抛
    ; "Missing a required parameter"（实测四种写法只有 Bind 和闭包可行）。
    ; 特征：这类回调的 Name 是非空字符串（如 "Mouse.Enter"），
    ;       而 (*) => Mouse.Enter() 这种闭包的 Name 是空字符串。
    ; 所以这里能在「注册时」就把错误拦下来，而不是等到用户按键。
    static AssertCallback(fn, what, key) {
        if (!(fn is Func))
            throw ValueError(key " 的" what "不是函数对象")
        if (fn.Name != "")
            throw ValueError(key " 的" what "是未绑定的方法引用（" fn.Name "）"
                . "，请写成闭包：(* ) => " fn.Name "()")
    }

    ; 启动时把每个条件组跑一遍：只求值条件，不执行动作，安全。
    ; 这一步能抓到「条件里的守卫写错」这类只在按键时才暴露的问题。
    static ProbePredicates() {
        seen := Map(), bad := 0, groups := 0
        for b in KB.Items {
            exempt := KB.Exempt(b)
            sig := b.Mode "|" b.App "|" (exempt ? 1 : 0)
            if (seen.Has(sig))
                continue
            seen[sig] := 1
            groups += 1
            try KB.Eligible(b.Mode, b.App, b.Guard, exempt)
            catch as e {
                bad += 1
                KB.Warnings.Push("条件执行失败（" b.Key "）：" e.Message)
            }
        }
        return {Groups: groups, Bad: bad}
    }

    ; ---------- 启动校验 ----------
    static Validate() {
        seen := Map()
        for b in KB.Items {
            if (b.Mode != "*" && !InList(Modes.Valid, b.Mode))
                throw ValueError("未知模式“" b.Mode "”，来自 " b.Key "（" b.Desc "）")
            if (b.App != "*" && !InList(Apps.Valid, b.App))
                throw ValueError("未知应用作用域“" b.App "”，来自 " b.Key "（" b.Desc "）")
            sig := KB.NormKey(b.Key) "|" b.Mode "|" b.App
            if (seen.Has(sig))
                throw ValueError("重复绑定：同键 " b.Key "、同模式 " b.Mode "、同应用 " b.App)
            seen[sig] := 1
        }
        ; 同键同分但作用域不同 → 无法静态判定谁该赢
        i := 0
        while (++i <= KB.Items.Length) {
            j := i
            a := KB.Items[i]
            while (++j <= KB.Items.Length) {
                b := KB.Items[j]
                if (KB.NormKey(a.Key) != KB.NormKey(b.Key))
                    continue
                if (a.Score != b.Score)
                    continue
                if (!KB.Overlap(a, b))
                    continue
                throw ValueError("同键同优先级，无法判定先后：" a.Key
                    "（" a.Mode "/" a.App " 与 " b.Mode "/" b.App "）")
            }
        }
    }

    ; 热键名归一化，用于"同名"判定。
    ; 坑：AHK 的热键名基本不分大小写（esc = Esc），但**单个大写字母是 Shift+该字母**
    ; （"A" 就是 Shift+a，和 "a" 是两个不同的热键）。所以不能一律 StrLower ——
    ; 那会把 Vim 的 a 和 A 判成重复绑定（v1.4 踩过）。
    static NormKey(k) {
        k := Trim(k)
        if (StrLen(k) = 1 && RegExMatch(k, "^[A-Z]$"))
            return "+" StrLower(k)
        return StrLower(k)
    }

    ; 注册用的热键名 —— 这是 v1.4.3 找到的"k/w/e/b/u/X/O/C/V 按了没反应"的真凶。
    ;
    ; AHK 的 Hotkey() 对**裸大写字母**的处理是：它不是"Shift+字母"的另一个热键，
    ; 而是和同名小写**共用一个槽**！谁最后注册谁连"要不要 Shift"一起顶替。
    ; 实测（三组，各开一个进程，另开进程发键）：
    ;   注册 k + K        → 只有 +k 命中，裸 k 完全不响应
    ;   注册 K 再 k       → 只有裸 k 命中，+k 不响应
    ;   注册 k + "+k"     → 裸 k 命中 k，+k 命中 +k（两个都对）
    ; 所以：裸大写（X / H / 吞键表里的 K、W、E、B、U…）必须显式写成 "+x"。
    ; 否则它会和同名小写互相顶掉，而"谁赢"取决于注册顺序 —— 顺序又来自
    ; {…} 对象的属性枚举次序（哈希序，不确定），于是同一个版本里
    ; 有的键好用、有的键失灵，改一行代码就换一批失灵。用户报的
    ; k/w/e/b/u/X/O/C/V 全部是"大写和小写抢同一个槽"的受害者。
    static HKName(k) {
        k := Trim(k)
        if (RegExMatch(k, "^([A-Z]) Up$"))
            return "+" StrLower(SubStr(k, 1, 1)) " Up"
        if (RegExMatch(k, "^[A-Z]$"))
            return "+" StrLower(k)
        if (RegExMatch(k, "^\+\s*([A-Za-z])$", &m))     ; "+H" 这种写法也归一成 "+h"
            return "+" StrLower(m[1])
        return k
    }

    static Overlap(a, b) {
        mOK := (a.Mode = b.Mode) || (a.Mode = "*") || (b.Mode = "*")
        aOK := (a.App = b.App)   || (a.App = "*")  || (b.App = "*")
        return mOK && aOK
    }

    ; ---------- 排序 + 注册 ----------
    ;
    ; v1.5.1：**同一个键只注册一次**。
    ; 实测（AHK v2.0.26，本机）：同一个热键组合挂两个"条件同时为真"的变体时，
    ;   两个回调都不会触发 —— 整键失灵；而且哪个变体赢还受注册顺序影响，
    ;   于是表现为"有时候能用、有时候按了没反应"。
    ; 用户报的"进了鼠标模式 Esc 退不出来"就是这个：Esc 同时有
    ;   Ime 的 *Esc（AlwaysOn 豁免，恒真）和 Mouse 的 Esc（mode=mouse，此刻也真）
    ;   两个变体 → 时有失灵。
    ; 现在按注册名分组：一个组合只挂一个热键，按下时按优先级挑"第一个此刻可用的
    ; 声明"去执行。Esc 在 base/normal/visual/mouse 各自含义不同，也全靠这个顺序解决，
    ; 模块里仍然可以各写各的 Esc（声明一次，不用关心别人）。
    static Apply() {
        KB.Validate()
        sorted := KB.SortDesc(KB.Items)

        groups := Map()      ; 键（去掉 * 通配后的名字）→ 声明数组，顺序=优先级降序
        order := []          ; 注册顺序（稳定，便于日志对照）
        wild := Map()        ; 键 → 这一组里有没有人要求 *（带修饰键也触发）
        for b in sorted {
            hk := KB.HKName(b.Key)
            isWild := (SubStr(hk, 1, 1) = "*")
            core := isWild ? SubStr(hk, 2) : hk
            if (!groups.Has(core)) {
                groups[core] := []
                wild[core] := false
                order.Push(core)
            }
            groups[core].Push(b)
            if (isWild)
                wild[core] := true
        }

        ; 每组一个谓词函数（各自持有引用，避免被回收）。
        ; 谓词只回答"这个键此刻该不该被我们接管"：组里没有任何一条可用 → 返回 0，
        ; 键原样透传给系统（这是"没绑的键不能乱吞"的基础）。
        ;
        ; 注意：AHK 把 "*Esc" 和 "Esc" 当成**同一个热键**（* 只是"忽略修饰键"），
        ; 分别注册就成了两个条件同时为真的变体 —— 实测这种状态下谁触发、甚至是否
        ; 触发都随内部顺序变化（"有时候 Esc 退不出来"就是这么来的）。
        ; 所以组里只要有人写了 *，整组就按 * 注册一次，靠 Pick 的优先级区分含义。
        for core in order {
            list := groups[core]
            hk := (wild[core] ? "*" : "") core
            pred := KB.GroupPredicate(list)
            KB.Preds.Push(pred)
            HotIf(pred)
            try {
                Hotkey(hk, KB.GroupHandler(list), "On")
                KB.Registered += 1
                if (list.Length > 1)
                    KB.Merged += 1
            } catch as e {
                for b in list
                    KB.Warnings.Push("热键注册失败：" b.Key "（" b.Desc "）—— " e.Message)
            }
            HotIf()
        }
    }

    ; 组内按优先级挑第一个"此刻可用"的声明；都不可用返回 0。
    static Pick(list) {
        for b in list
            if (KB.Eligible(b.Mode, b.App, b.Guard, KB.Exempt(b)))
                return b
        return 0
    }
    static GroupPredicate(list) => (*) => KB.Pick(list) ? 1 : 0
    static GroupHandler(list) => (*) => ((b := KB.Pick(list)) ? KB.Fire(b) : 0)

    ; 稳定降序：分高者先注册 → 先匹配先赢 → 具体规则优先
    static SortDesc(list) {
        out := []
        for b in list {
            pos := out.Length + 1
            while (pos > 1 && out[pos - 1].Score < b.Score)
                pos -= 1
            out.InsertAt(pos, b)
        }
        return out
    }

    static Predicate(mode, app, guard, exempt) => (*) => KB.Eligible(mode, app, guard, exempt)

    ; 鼠标模式是全模态层：进入后只有鼠标键与 AlwaysOn 有效，
    ; 其余绑定（导航 / 资源管理器 / 虚拟桌面）一律让位，按键原样透传给系统。
    static Modal := true
    ; 只按"键"判豁免（兼容老写法）；实际判定走 Exempt()，会额外看动作 ID，
    ; 这样把 Alt+Space 改绑到别的键以后，它们仍然在鼠标模式里可用。
    ; v1.4：Home 不再是鼠标模式入口，从这张名单里撤掉了。
    static AlwaysOn := ["End", "*Esc"]
    static AlwaysOnIds := ["mouse.enter", "mouse.leave", "ime.english"]

    static Exempt(b) {
        if (b.Mode = "mouse")
            return true
        if (b.Id != "" && InList(KB.AlwaysOnIds, b.Id))
            return true
        return InList(KB.AlwaysOn, b.Key)
    }

    static Eligible(mode, app, guard, exempt) {
        ; 排除名单最先判：命中就整体让位，连 AlwaysOn 也不例外
        if (Apps.Excluded())
            return false
        if (mode != "*" && Modes.Current != mode)
            return false
        if (app != "*" && !Apps.Active(app))
            return false
        if (KB.Modal && !exempt && Modes.Current = "mouse")
            return false
        if (guard && !guard.Call())
            return false
        return true
    }

    static Handler(b) => (*) => KB.Fire(b)

    ; 所有热键统一兜底：出错只提示，绝不让异常杀死热键线程
    ; [General] FireLog=1 时，每命中一条就把「时间 键 动作ID 说明」追加到 fire.log。
    ; 排查"按了没反应"用它最快：没日志 = 根本没派发；有日志 = 派发了但动作没生效。
    static FireLog := false
    static Fire(b) {
        try {
            if (KB.FireLog)
                try FileAppend(FormatTime("HH:mm:ss") "`t" b.Key "`t" b.Id "`t" b.Desc "`n"
                             , A_ScriptDir . "\fire.log", "UTF-8")
            if (b.Id != "")
                Stats.Hit(b.Id)          ; 计数点在"守卫已通过、动作将执行"这一瞬间
            b.Fn.Call()
        } catch as e {
            Util.Tip("✘ " b.Desc "：" e.Message, 3000)
            Util.Log("热键异常 " b.Key "（" b.Desc "）：" e.Message " @" e.File ":" e.Line)
        }
    }

    static Count() => KB.Items.Length
}

class App {
    static Version := "1.5.2"
    static DryRun := false
    static SettingsRequested := false

    static Start() {
        ; 菜单掩码键（mask key）。
        ; 带 Alt / Win 的热键（进鼠标模式的 Alt+Space 就是）在"吞掉"按键时，AHK 会额外
        ; 发一个掩码键去取消开始菜单 / 窗口菜单，否则 Windows 会在 Alt 抬起时弹菜单。
        ;  · AHK 默认是 Ctrl        → 每按一次 Alt+Space 凭空多出一对 Ctrl（"按下一堆 Ctrl+Alt"）
        ;  · vk07（v1.5.1 用过）    → 本机上会被 Xbox Game Bar 接走，**直接弹出 Game Bar 覆盖层**，
        ;                            真机全屏像素对比 6/6 复现（详见 开发日志.md v1.5.2）
        ;  · vkE8（现在默认）       → 同样是系统没定义的虚拟键，事件照发、菜单照样取消，且不触发任何程序
        ; 需要时可以改 config.ini 的 [General] MenuMask（比如写成 Ctrl、vk07 或关掉掩码）。
        try A_MenuMaskKey := Config.Get("General", "MenuMask", "vkE8")

        ; 自检模式：只做声明与注册验证，然后把结果写到 A_Temp，立刻退出。
        for a in A_Args {
            if (a = "--selftest")
                App.DryRun := true
            else if (a = "--settings")
                App.SettingsRequested := true
        }

        Stats.Enabled := Config.Bool("General", "StatsEnabled", 1)
        KB.FireLog := Config.Bool("General", "FireLog", 0)
        Modes.FocusExit := Config.Bool("General", "FocusExit", 1)

        ; 1) 热字串（自检时跳过：它一旦装上就真的会触发）
        if (!App.DryRun && Config.Bool("Text", "Enabled", 1)) {
            try {
                Text.Declare()
            } catch as e {
                KB.Warnings.Push("热字串初始化失败：" e.Message)
            }
        }

        ; 2) 各模块只"声明"，不注册
        Nav.Declare()
        Vim.Declare()
        Explorer.Declare()
        Mouse.Declare()
        Desktop.Declare()
        Ime.Declare()

        ; 3) 校验：任何冲突都在注册之前报出来
        try {
            KB.Validate()
        } catch as e {
            App.Dump("声明冲突，未注册任何热键：`n" e.Message)
            if (!App.DryRun)
                MsgBox("热键声明有冲突，脚本未启动：`n`n" e.Message, "AutoHotkey64", "Icon!")
            Util.Log("启动失败：" e.Message)
            ExitApp 2
        }

        if (App.DryRun) {
            KB.Apply()                 ; 真注册一遍，用来验证键名写法是否合法
            probe := KB.ProbePredicates()
            App.Dump(App.BindingTable() "`n条件组探测：" probe.Groups " 组，失败 " probe.Bad " 组")
            App.Report()
            ExitApp
        }

        ; 4) 正常启动
        InstallKeybdHook()             ; 让 GetKeyState(...,"P") 拿到物理键状态
        KB.Apply()
        KB.ProbePredicates()           ; 条件先跑一遍，坏的当场提示，不留给按键
        Mouse.InstallExitHook()
        OnExit((*) => Stats.Save())    ; 退出/重载前把计数落盘
        App.WatchConfig()
        App.Report()
    }

    ; ---------- 配置变更自动重载 ----------
    ; 改了 config.ini / keys.ini / hotstrings.txt 就重载脚本（GUI 保存后也走这条，
    ; 静态定时器不能重注册，所以统一用 Reload，2 秒内生效）。
    static Watched := []
    static Stamps := Map()
    static WatchTickFn := (*) => App.WatchTick()

    static WatchConfig() {
        if (!Config.Bool("General", "WatchIni", 1))
            return
        for f in [Config.Ini, Keys.File, A_ScriptDir . "\hotstrings.txt"] {
            if (!FileExist(f))
                continue
            App.Watched.Push(f)
            App.Stamps[f] := App.Stamp(f)
        }
        ; 代码也要看：只改 .ahk 而没动 ini 时，旧进程会一直跑旧代码
        ; （v1.4 的"新功能全都不生效"就是这么来的：进程还是上一版）。
        if (Config.Bool("General", "WatchCode", 1)) {
            for f in App.CodeFiles() {
                App.Watched.Push(f)
                App.Stamps[f] := App.Stamp(f)
            }
        }
        if (App.Watched.Length = 0)
            return
        SetTimer(App.WatchTickFn, 2000)
    }

    ; 参与"改了就重载"的源码：入口 + lib\*.ahk + modules\*.ahk（不含 test\）
    static CodeFiles() {
        out := []
        for f in [A_ScriptFullPath
                , A_ScriptDir . "\lib\*.ahk", A_ScriptDir . "\modules\*.ahk"]
            Loop Files, f
                out.Push(A_LoopFileFullPath)
        return out
    }

    static Stamp(f) {
        t := ""
        try t := FileGetTime(f, "M")
        return t
    }

    static WatchTick() {
        for f in App.Watched {
            s := App.Stamp(f)
            if (s = App.Stamps[f])
                continue
            App.Stamps[f] := s
            Util.Log("配置文件已修改，自动重载：" f)
            Reload
            return
        }
    }

    static Dump(text) {
        try FileDelete(A_Temp "\ahk-selftest.txt")
        FileAppend(text "`n", A_Temp "\ahk-selftest.txt", "UTF-8")
    }

    ; ---------- --new-module 名字：生成模块骨架 ----------
    ; 只写文件 + 打印"还差入口这两行"，不注册任何热键，然后退出。
    static ScaffoldCli() {
        name := "", want := false, quiet := false
        for a in A_Args {
            if (want) {
                name := a
                want := false
            } else if (a = "--new-module") {
                want := true
            } else if (a = "--quiet") {
                quiet := true
            }
        }
        if (!want && name = "")
            return false            ; 不是这条命令，照常启动

        if (name = "") {
            App.Say("用法：AutoHotkey64.ahk --new-module 名字`n例：  --new-module printer")
            return true
        }
        if (!RegExMatch(name, "^[A-Za-z][A-Za-z0-9]*$")) {
            App.Say("模块名只能用字母和数字、字母开头：" name)
            return true
        }

        cls := StrUpper(SubStr(name, 1, 1)) . SubStr(name, 2)
        ns  := StrLower(name)
        path := A_ScriptDir . "\modules\" . cls . ".ahk"
        if (FileExist(path)) {
            App.Say("已存在，没覆盖：" path)
            return true
        }

        try FileAppend(App.Template(cls, ns), path, "UTF-8")
        catch as e {
            App.Say("写入失败：" path "`n" e.Message)
            return true
        }

        msg := "已生成 " path
             . "`n`n还差入口这两行（AutoHotkey64.ahk）："
             . "`n    #Include modules\" cls ".ahk"
             . "`n    " cls ".Declare()"
             . "`n`n#Include 放 modules 那一段里，Declare() 放 App.Start() 里"
             . "`nNav.Declare() 旁边；写进表里就能用，改键走 keys.ini。"
        App.Say(msg)
        if (!quiet)
            MsgBox(msg, "新模块骨架", "Iconi")
        return true
    }

    ; 同时写到 stdout（有控制台时可见）和运行日志
    static Say(text) {
        try FileAppend(text "`n", "*", "UTF-8")
        Util.Log(StrReplace(StrReplace(text, "`r", ""), "`n", " / "))
    }

    ; 骨架正文：@CLS@ = 类名，@NS@ = 动作 ID 前缀
    ; 用续行段写字面量（v2 里单引号不是字符串定界符，不能拿它写代码模板）
    static Template(cls, ns) {
out := "
(
; ============================================================
; modules/@CLS@.ahk —— （一句话说明这个模块干什么）
;
; 一个键只写一次：下面表里的 key 就是唯一声明点。
;   改键   keys.ini 写 @NS@.pageUp=F9
;   停用   keys.ini 写 @NS@.pageUp=none
;   换名   desc 改这里，设置台与统计都跟着变
;
; 加完要在 AutoHotkey64.ahk 里加两行：
;     #Include modules\@CLS@.ahk
;     @CLS@.Declare()
; ============================================================

class @CLS@ {
    static Binds := 0

    static Declare() {
        ; 表头 {} 里的 mode / app / guard 对本模块所有键生效
        ; 例：只想在资源管理器里生效就写 {app: "explorer"}
        @CLS@.Binds := KB.Bind("@NS@", {}, {
            pageUp:   {key: "<#p", desc: "上一页", fn: (*) => @CLS@.PageUp()},
            pageDown: {key: "<#n", desc: "下一页", fn: (*) => @CLS@.PageDown()},
        })
    }

    static PageUp() {
        Send("{PgUp}")
    }

    static PageDown() {
        Send("{PgDn}")
    }
}
)"
        return StrReplace(StrReplace(out, "@CLS@", cls), "@NS@", ns)
    }

    ; 注册顺序 = 匹配优先级，打印出来便于对照
    static BindingTable() {
        out := "=== 注册顺序（越靠前优先级越高）===`n分`t[模式/应用]`t键`t说明`n"
        for b in KB.SortDesc(KB.Items)
            out .= b.Score "`t[" b.Mode "/" b.App "]`t" b.Key "`t" b.Desc "`n"
        out .= "=== 共 " KB.Items.Length " 条声明，挂 " KB.Registered " 个热键（其中 "
             . KB.Merged " 个键是多声明合并），谓词 " KB.Preds.Length " 个 ==="
        return out
    }

    static Report() {
        Util.Log("启动完成 v" App.Version "，" KB.Count() " 条声明 → " KB.Registered " 个热键"
               . (KB.Merged ? "（" KB.Merged " 个键由多条声明合并）" : ""))
        if (!App.DryRun) {
            ; 托盘与提示里都带版本号：改完代码忘了重载时，一眼就能看出来
            ; （v1.4 之前踩过：进程还停在上一版，新功能全都不生效）。
            try A_IconTip := "AutoHotkey64 v" App.Version " · 单击打开设置台"
            Util.Tip("AutoHotkey64 v" App.Version " 已启动 · " KB.Registered " 条热键", 2000)
        }
        if (KB.Warnings.Length = 0)
            return
        msg := "AutoHotkey64 启动提示："
        for w in KB.Warnings {
            msg .= "`n· " w
            Util.Log("警告：" w)
        }
        if (!App.DryRun)
            Util.Tip(msg, 8000)
        else
            FileAppend("`n=== 启动警告 ===`n" msg "`n", A_Temp "\ahk-selftest.txt", "UTF-8")
    }
}


; ============================================================
; ModeBar —— 顶部模式条（normal 绿 / visual 紫）
;
; 为什么不用 ToolTip：ToolTip 跟着鼠标跑，而 normal/visual 恰恰是"在用键盘
; 操作别处"的场景，提示跟到屏幕角落就白写了。这里是一条贴屏幕上边、居中的细条：
;   · 不抢焦点（WS_EX_NOACTIVATE + Show "NA"）
;   · 鼠标穿透（WS_EX_TRANSPARENT），点它等于点下面的窗口
;   · 不进任务栏（+ToolWindow）、不进 Alt+Tab
;
; 放在 Core 里而不是单独一个 lib 文件：入口漏 #Include 时会变成运行期
; "class 未定义"（v1.4.1 实测把两个老测试挂住了）。Core 是每个入口必引的，
; 放这里就再也不会漏。
; ============================================================

class ModeBar {
    static Gui := 0
    static State := ""
    static W := 360                  ; 条宽
    static H := 8                    ; 条高
    static Alpha := 235
    static Color := {normal: "35C759", visual: "AF52DE"}

    ; state: "normal" / "visual" / 其它（= 隐藏）
    static Show(state) {
        if (state != "normal" && state != "visual")
            return ModeBar.Hide()

        ModeBar.State := state
        if (App.DryRun)              ; 自检里绝不开窗口
            return 1

        if (!ModeBar.Gui) {
            ModeBar.Gui := Gui("-Caption +AlwaysOnTop +ToolWindow", "ModeBar")
            ModeBar.Gui.MarginX := 0
            ModeBar.Gui.MarginY := 0
            WinSetExStyle("+0x08000000", ModeBar.Gui)     ; WS_EX_NOACTIVATE
            WinSetExStyle("+0x00000020", ModeBar.Gui)     ; WS_EX_TRANSPARENT
        }
        ModeBar.Gui.BackColor := ModeBar.Color.%state%
        x := (A_ScreenWidth - ModeBar.W) // 2
        ModeBar.Gui.Show("NA x" x " y0 w" ModeBar.W " h" ModeBar.H)
        try WinSetTransparent(ModeBar.Alpha, ModeBar.Gui)
        return 1
    }

    static Hide(*) {
        ModeBar.State := ""
        if (ModeBar.Gui)
            try ModeBar.Gui.Hide()
        return 1
    }
}
