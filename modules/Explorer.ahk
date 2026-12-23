; ============================================================
; modules/Explorer.ahk —— 资源管理器 vim 化（仅 explorer 生效）
;
; ^H / ^L 走 UIA
;
;   导航窗格  Type=Tree  ClassName=SysTreeView32   AutomationId=100  （父 Pane: ProperTreeHost）
;   文件列表  Type=List  ClassName=UIItemsView     Name="项目视图"    （父 Pane: DUIListView）
; ============================================================

; 依赖 UIA.ahk（放在脚本根目录）。注意 v2 的相对 #Include 是按"本文件所在目录"
; 解析的文件，所以在 modules\ 里必须写 ..\UIA.ahk，写成 UIA.ahk 会找不到。
#Include ..\UIA.ahk

class Explorer {
    static GGMs := 300
    static LastG := 0
    static Shell := 0
    static Binds := 0

    static DefaultRule => "exe:explorer.exe&class:CabinetWClass"
    static Rule() => MatchRules.Get("explorer", Explorer.DefaultRule)

    static Declare() {
        Explorer.GGMs := Config.Num("Explorer", "GGTimeout", 300)
        ; 表头 {app:"explorer"} 对本模块所有键生效：只在这个程序里应答
        Explorer.Binds := KB.Bind("explorer", {app: Explorer.Rule()}, {
            tabPane:   {key: "Tab", desc: "Tab→F6 循环切换窗格",  fn: (*) => Explorer.OnTab()},
            next:      {key: "j",   desc: "下移一项 / 或输入 j",   fn: (*) => Explorer.OnJ()},
            prev:      {key: "k",   desc: "上移一项 / 或输入 k",   fn: (*) => Explorer.OnK()},
            left:      {key: "h",   desc: "左移一项 / 或上一级",   fn: (*) => Explorer.OnH()},
            right:     {key: "l",   desc: "右移一项 / 或打开",     fn: (*) => Explorer.OnL()},
            first:     {key: "g",   desc: "gg 回到首项 / 或输入 g", fn: (*) => Explorer.OnG()},
            last:      {key: "+g",  desc: "G 跳到末项",            fn: (*) => Explorer.OnGBig()},
            focusNav:  {key: "^H",  desc: "聚焦导航窗格",          fn: (*) => Explorer.FocusNav()},
            focusList: {key: "^L",  desc: "聚焦文件列表",          fn: (*) => Explorer.FocusList()},
            back:      {key: "^o",  desc: "返回之前的文件夹",      fn: (*) => Explorer.OnBack()},
            forward:   {key: "^i",  desc: "前进之前的文件夹",      fn: (*) => Explorer.Onforward()},
            center:    {key: "z",   desc: "将选中的文件居中显示",   fn: (*) => Explorer.focusCenter()},
            ; v1.8.3：这一行原来写成
            ;     menu: {key:"o", desc:"打开菜单", SendInput("{AppsKey}")}
            ; 少了 "fn:" —— AHK v2 的对象字面量里出现裸表达式是**语法错误**
            ; （"Missing propertyname: in object literal."），整个脚本 exit=2 起不来。
            ; 表现成"按 o 没反应"其实更糟：那份脚本根本没在跑，用户按的是上一个常驻实例。
            ; fn 必须是闭包：写成 fn: SendInput("{AppsKey}") 会在声明那一刻就按一次。
            menu:      {key: "o",   desc: "打开菜单（同 Shift+F10）", fn: (*) => Explorer.OnMenu()}
        })
    }


    static CountRenderedItems(hwndExplorer) {
        ; 获取文件列表容器（UIA 中通常为 List 控件）
        listView := UIA.ElementFromHandle(hwndExplorer)
        if !listView
            return 0
        
        ; 统计当前 UIA 树中存在的 ListItem 数量
        count := 0
        try {
            items := listView.FindAll({ControlType: UIA.ListItemControlTypeId})
            count := items.Length
        } catch {
            ; 如果 FindAll 失败，退回遍历直接子元素
            try {
                for item in listView.GetChildren() {
                    if (item.CurrentControlType = UIA.ListItemControlTypeId)
                        count += 1
                }
            }
        }
        return count
    }

    ; ---------- 通用 ----------
    static focusCenter(*) {
    ; 想实现 z /zt 居中显示，但是没有实现路径
        hwndExplorer := WinActive("ahk_exe explorer.exe")
        if !hwndExplorer {
            Util.Tip("没有hwnd")
            return
        }
        
        ; 遍历列表项，找到拥有键盘焦点的项（即高亮项）
        PostMessage(0x115, 1, 0, "ScrollBar2", "ahk_id " hwndExplorer) ; 向下滚动一行
    }

    static OnBack(*) {
        SendInput("!{Left}")
    }

    ; 打开选中项的右键菜单。等价于按键盘的"菜单键"（Windows 里 = Shift+F10）。
    ; 和 ^o（返回）不冲突：AHK 的热键表里 "o" 和 "^o" 是两个不同的槽，
    ; KB.Validate 的归一化也只把裸大写字母折成 +x，不会把 ^o 折成 o。
    ; 真正要小心的是文字输入：重命名 / 地址栏里按 o 必须打出一个 o。
    static OnMenu(*) {
        if (Guards.TextInput())
            return Send("o")
        SendInput("{AppsKey}")
    }

    static Onforward(*) {
        SendInput("!{Right}")
    }

    static OnTab(*) {
        if (Guards.TextInput())
            return Send("{Tab}")
        Send("{F6}")
    }

    static OnJ(*) {
        if (Guards.TextInput())
            return Send("j")
        SendInput("{Down}")
    }

    static OnK(*) {
        if (Guards.TextInput())
            return Send("k")
        SendInput("{Up}")
    }

    static OnH(*) {
        if (Guards.TextInput())
            return Send("h")
        if (Explorer.IsGrid(Explorer.ViewMode()))
            SendInput("{Left}")
        else
            Send("!{Up}")          ; 列表 / 详细信息：返回上一级
    }

    static OnL(*) {
        if (Guards.TextInput())
            return Send("l")
        if (Explorer.IsGrid(Explorer.ViewMode()))
            SendInput("{Right}")
        else
            Send("{Enter}")        ; 列表 / 详细信息：打开
    }

    ; 网格类视图：1 图标 2 小图标 5 缩略图 6 平铺 7 缩略图条 8 内容
    static IsGrid(mode) => (mode = 1 || mode = 2 || mode = 5 || mode = 6 || mode = 7 || mode = 8)

    static ViewMode() {
        hwnd := WinActive("A")
        if (!hwnd)
            return 0
        try {
            if (!Explorer.Shell)
                Explorer.Shell := ComObject("Shell.Application")
            for w in Explorer.Shell.Windows {
                if (w.Hwnd = hwnd)
                    return w.Document.CurrentViewMode
            }
        }
        return 0
    }

    ; ---------- gg / G ----------
    ; 说明：单按 g 必须等一个超时才敢发出去，这是 "g 与 gg" 语义自带的代价，
    ; 不是实现缺陷；超时值由 config.ini 的 Explorer.GGTimeout 控制。
    static OnG(*) {
        if (Guards.TextInput())
            return Send("g")

        now := A_TickCount
        if (Explorer.LastG && (now - Explorer.LastG < Explorer.GGMs)) {
            Explorer.LastG := 0
            SetTimer(() => Explorer.FlushG(), 0)     ; 取消待发的单 g
            Send("{Home}")
            return
        }
        Explorer.LastG := now
        SetTimer(() => Explorer.FlushG(), -Explorer.GGMs)
    }

    static FlushG() {
        if (!Explorer.LastG)
            return
        Explorer.LastG := 0
        Send("g")
    }

    static OnGBig(*) {
        if (Guards.TextInput())
            return Send("G")
        Send("{End}")
    }

    ; ---------- 窗格聚焦（UIA） ----------
    ; 优先按 ControlType 找（跨版本稳），再按实测类名兜底。
    static FocusNav(*) {
        hw := WinExist("A")
        try {
            root := UIA.ElementFromHandle(hw)
            if (nav := root.FindElement({Type:"Tree"}))
                return nav.SetFocus()
            if (host := root.FindElement({ClassName:"ProperTreeHost"}))
                return host.SetFocus()
            if (tv := root.FindElement({ClassName:"SysTreeView32"}))
                return tv.SetFocus()
            Util.Log("FocusNav：UIA 树里没有 Tree / ProperTreeHost / SysTreeView32")
        } catch as e {
            Util.Log("FocusNav 异常：" e.Message " @" e.Line)
        }
        Util.Tip("✘ 未找到导航窗格（该窗口可能不是标准资源管理器）", 2500)
    }

    static FocusList(*) {
        hw := WinExist("A")
        try {
            root := UIA.ElementFromHandle(hw)
            if (lv := root.FindElement({Type:"List"}))
                return lv.SetFocus()
            if (pane := root.FindElement({ClassName:"DUIListView"}))
                return pane.SetFocus()
            if (pane := root.FindElement({ClassName:"UIItemsView"}))
                return pane.SetFocus()
            Util.Log("FocusList：UIA 树里没有 List / DUIListView / UIItemsView")
        } catch as e {
            Util.Log("FocusList 异常：" e.Message " @" e.Line)
        }
        Util.Tip("✘ 未找到文件列表（该窗口可能不是标准资源管理器）", 2500)
    }
}


Modules.Register(Explorer)
