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
    static Add(key, fn, desc, mode := "*", app := "*", guard := 0, id := "", defKey := "", priority := 0) {
        KB.AssertCallback(fn, "处理函数", key)
        if (guard != 0)
            KB.AssertCallback(guard, "守卫条件", key)
        ; app 可能是规则串/对象，不能用 app = "*" 直接比（对象比字符串恒为假但语义不清）
        star := !IsObject(app) && (app = "*" || app = "")
        score := (mode = "*" ? 0 : 2) + (star ? 0 : 1)
        ; v1.7.0：纯吞键行（fn 就是 KB.Swallow）打标记，设置台/总开关要认它
        pure := (fn = KB.Swallow)
        KB.Items.Push({Key: key, Fn: fn, Desc: desc, Mode: mode, App: app
                     , Guard: guard, Score: score, Priority: priority
                     , Id: id, DefKey: defKey, Pure: pure})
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
             , id, defKey
             , opts.HasOwnProp("priority") ? Integer(opts.priority) : 0)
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
            priority := row.HasOwnProp("priority") ? Integer(row.priority) : 0

            ov := Keys.Raw(id)
            eff := (ov != "") ? ov : row.key        ; keys.ini 覆盖只在这里解析一次
            out[name] := eff

            for k in StrSplit(eff, "|") {
                k := Trim(k)
                if (k = "")
                    continue
                KB.Add(k, fn, desc, mode, app, KB.GuardByName(guardName), id, row.key, priority)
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
        row := {key: key, desc: label "：吞键（" key "）", guard: "plain"}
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
        ; skip 必须按字符串精确匹配。调用方可能把 A_Index 整数放进数组，
        ; 而 AHK 比较整数与 "+1" 这类数字字符串时会做数值转换，导致跳过裸 "1"
        ; 时连 Shift+1 也被误跳过。Map 的字符串键可隔离 "1" 与 "+1"。
        skipKeys := Map()
        for skipKey in skip
            skipKeys[String(skipKey)] := true
        for ch in StrSplit("1234567890", "") {
            if (!skipKeys.Has(ch))
                KB.Noop(table, ch, label, mode)
            if (!skipKeys.Has("+" ch))
                KB.Noop(table, "+" ch, label, mode)
        }
    }

    ; v1.4.5：**自动**补齐吞键 —— 不再手写"abcdemopqrstvwxz"这种字符串。
    ; 手写名单的坑（v1.4.4 线下就踩了）：改了键位忘了改名单，
    ; 于是 u / n / y 在鼠标模式里既不移动也不吞键，直接漏进前台程序。
    ; 这里改成"表里用到的键全部跳过，其余字母/数字全吞"，换键位不用动它。
    ; 注意：必须和 Bind 用同一套 keys.ini 覆盖规则，否则算出来的"用到"是错的。
    ; mode 可以省：留空 = 只按应用令牌生效（不限模式）。
    ; 托盘模块就是这么用的（tray 已经不是模式了，再传 "tray" 只会造死声明）。
    static SwallowRest(ns, table, label, mode := "", letters := "abcdefghijklmnopqrstuvwxyz", digits := true) {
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
            case "plain":   return (*) => Guards.PlainKey()
        }
        throw ValueError("未知守卫名：" name "（可用：text / nottext / inmouse / plain）")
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
            try KB.Eligible(b, exempt)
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
            ; v1.7.0：app 作用域允许三种写法 ——
            ;   ① "*"                任意
            ;   ② 登记过的别名        "explorer"
            ;   ③ 完整匹配规则        "exe:foo.exe&class:Bar" / "class:A|B" / {exe:"…", class:"…"}
            ; 以前只允许 ① ②（Valid 名单），所以模块想精确匹配时只能写死 exe，
            ; powertoys-peek 就是这么被放进来的（且只按 exe 判，5 个窗口全中）。
            if (b.App != "*" && !IsObject(b.App) && !KB.IsAlias(b.App) && !KB.IsRule(b.App))
                throw ValueError("未知应用作用域“" b.App "”，来自 " b.Key "（" b.Desc "）"
                               . "；要按规则匹配请写成 exe:… / class:… 的形式")
            sig := KB.NormKey(b.Key) "|" b.Mode "|" KB.AppSig(b.App)
            if (seen.Has(sig))
                throw ValueError("重复绑定：同键 " b.Key "、同模式 " b.Mode "、同应用 " KB.AppSig(b.App) )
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
                if (!KB.Overlap(a, b))
                    continue
                if (KB.Rank(a) != KB.Rank(b))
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

    ; 显式 Priority 用于临时模态浮层（如 Win+V）压过模式专属键；
    ; 默认 0 时仍完全沿用“模式分 + app 分”的旧排序。
    static Rank(b) {
        return b.Score + (b.HasProp("Priority") ? b.Priority : 0)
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
            if (KB.Eligible(b, KB.Exempt(b)))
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
            while (pos > 1 && KB.Rank(out[pos - 1]) < KB.Rank(b))
                pos -= 1
            out.InsertAt(pos, b)
        }
        return out
    }

    ; 鼠标模式是全模态层：进入后只有鼠标键与 AlwaysOn 有效，
    ; 其余绑定（导航 / 资源管理器 / 虚拟桌面）一律让位，按键原样透传给系统。
    static Modal := true
    ; 只按"键"判豁免（兼容老写法）；实际判定走 Exempt()，会额外看动作 ID，
    ; 这样把 Alt+Space 改绑到别的键以后，它们仍然在鼠标模式里可用。
    ; v1.4：Home 不再是鼠标模式入口，从这张名单里撤掉了。
    static AlwaysOn := ["End", "*Esc"]
    static AlwaysOnIds := ["mouse.enter", "mouse.leave", "ime.english"
                         , "clipvim.next", "clipvim.prev"]

    static Exempt(b) {
        if (b.Mode = "mouse")
            return true
        if (b.Id != "" && InList(KB.AlwaysOnIds, b.Id))
            return true
        return InList(KB.AlwaysOn, b.Key)
    }

    ; 规则串判断：带字段前缀 / 或 / 与 / 通配 / 点号 → 当作完整规则
    static IsRule(s) => (InStr(s, ":") || InStr(s, "|") || InStr(s, "&")
                      || InStr(s, "*") || InStr(s, "."))

    ; 别名（Apps.Alias 登记过的）或模块自己用 Apps.Alias[...] 注册的名字
    static IsAlias(s) => Apps.Alias.Has(s)

    ; app 作用域的比较签名（对象 → 字段排序后的串）
    static AppSig(a) {
        if (!IsObject(a))
            return "" a
        parts := []
        pairs := (Type(a) = "Map") ? a : a.OwnProps()
        for k, v in pairs
            parts.Push(k "=" v)
        out := ""
        for p in parts
            out .= (out = "" ? "" : "&") p
        return out
    }

    ; 入参是绑定对象（b.Mode/b.App/b.Guard/b.Id/b.Key/b.Pure）。
    static Eligible(b, exempt := false) {
        ; 排除名单最先判：命中就整体让位，连 AlwaysOn 也不例外
        if (Apps.Excluded())
            return false
        ; 排他模式（Modes.Solo）：只放行"本模式的键 + AlwaysOn（Esc/End/入口键）"。
        ; 这是在 app 作用域之上再加一层：托盘导览时哪怕某个模块按进程名误命中，
        ; 它的 h/j/k/l 也进不来（T1 的直接防线；另一层是 explorer 别名收紧）。
        ; 入参统一是"绑定对象"（b.Mode/b.App/b.Guard/b.Id/b.Key），
        ; 这样 exempt 才能按动作 ID 判（AlwaysOnIds）。
        if (Modes.SoloSet.Has(Modes.Current) && b.Mode != Modes.Current && !exempt)
            return false
        if (b.Mode != "*" && Modes.Current != b.Mode)
            return false
        if (b.App != "*" && !Apps.Match(b.App))
            return false
        ; T7.A：即使模式状态因恢复/测试/旧钩子已经存在，被窗口策略禁用的模式键也不派发。
        if (b.Mode != "*" && b.Mode != "base" && Modes.IsBlocked(b.Mode))
            return false
        if (KB.Modal && !exempt && Modes.Current = "mouse")
            return false
        ; v1.7.0（T3）：吞键总开关关掉后，纯吞键行一律不生效（键原样漏给前台）
        ; 用 HasProp 兜底：外部传进来的对象字面量未必带 Pure 字段
        if (b.HasProp("Pure") && b.Pure && !SwallowLog.Master)
            return false
        if (b.HasProp("Guard") && b.Guard && !b.Guard.Call())
            return false
        return true
    }

    ; 所有热键统一兜底：出错只提示，绝不让异常杀死热键线程
    ; [General] FireLog=1 时，每命中一条就把「时间 键 动作ID 说明」追加到 fire.log。
    ; 排查"按了没反应"用它最快：没日志 = 根本没派发；有日志 = 派发了但动作没生效。
    static FireLog := false
    static Fire(b) {
        perf0 := Perf.Now()

        ; 诊断/统计/吞键记录都是动作外的辅助链路：各自隔离异常，避免坏参数或记账模块
        ; 故障跳过真正的热键动作。业务 Fn 仍保留统一异常提示与 ERROR 日志。
        try {
            if (KB.FireLog)
                Util.WriteTrace("fire.log", FormatTime("HH:mm:ss") "`t" b.Key "`t" b.Id "`t" b.Desc "`n")
        } catch {
        }

        if (b.Id != "") {
            try Stats.Hit(b.Id)          ; 计数点在"守卫已通过、动作将执行"这一瞬间
            catch as e
                KB.ReportObserveError("统计", b, e)
        }

        ; v1.7.0（T3）：热键层吞掉的键也进吞键记录（钩子层那份在 KeyGuard 里记）
        if (b.HasProp("Pure") && b.Pure) {
            try SwallowLog.Hit(b.Mode, b.Key)
            catch as e
                KB.ReportObserveError("吞键", b, e)
        }

        try Perf.Mark("kb.fire", perf0)

        ; HF7：仅对真实 Shift 和弦的业务回调整理一次 Shift 输入流。
        ; 纯吞键、KeyUp、鼠标键和未按住物理 Shift 的路径不注入事件。
        try ShiftChord.Prepare(b.Key, b.HasProp("Pure") && b.Pure)
        catch as e
            KB.ReportObserveError("Shift 和弦前缀", b, e)

        try {
            b.Fn.Call()
        } catch as e {
            Util.Tip("✘ " b.Desc "：" e.Message, 3000)
            Util.LogError("热键异常 " b.Key "（" b.Desc "）：" e.Message " @" e.File ":" e.Line)
        }
    }

    static ReportObserveError(kind, b, e) {
        try Util.LogWarn("热键" kind "记录异常，已跳过且不影响动作：" b.Key "（" b.Desc "）：" e.Message)
    }

    static Count() => KB.Items.Length
}

; ============================================================
; 模块注册表（v1.7.0，T3）
;
; 以前 App.Start() 里手写 8 行 Xxx.Declare()：新增一个模块要记得回来加一行，
; 忘了就是"文件在、include 在、键不生效"，而且没有任何地方能列出"哪些模块活着"。
;
; 现在每个模块文件末尾写一行：
;     Modules.Register(Peek)
; Core 按 include 顺序（= 文件顺序 = 注册顺序）依次 Declare()，并记录每个模块的
; 声明结果（ok / disabled / 失败：原因）。设置台「模块」页读的就是这个 Report。
;
; 说明：AHK 没有"运行时按文件名加载类"，所以 #Include 必须在入口文件里；
; 能被自动发现的只有"已经被 include 进来的类"。设置台会把 modules\ 目录里
; 没注册的 .ahk 也列出来并标注"未加载"，免得写了文件以为生效了。
; ============================================================

