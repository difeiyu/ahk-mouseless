; ============================================================  
; modules/Hint.ahk —— Hint 跳转模块：给可点控件打字母标签，敲字母直达  
;  
; 场景：mouse 模式里光标在左下角，要点右上角的按钮，wasd 要挪很久。  
; 做法：mouse 模式里按 ; → UIA 枚举前台窗口可点控件 → 屏幕叠加  
;       两字母标签（as df …）→ 敲字母前缀过滤 → 唯一命中时  
;       SetCursorPos 跳到控件中心 → 自动回 mouse 模式用 i/o 点击。  
;       UIA 枚举失败（自绘 UI / 游戏 / 无权窗口）退化为 3×3 网格细分。  
;  
; 只用 lib 公开接口：Modes.Allow/Solo/Keep/OnLeave、KB.Bind、  
;   ModeBar、UIA、Config、Util、Modes.ClickWindow。  
;  
; 入口：mouse 模式里 ; （f 被 SwallowRest 占了；想用 f 就在  
;       keys.ini 写 mouse.sw_l_f=none 释放后改 [Hint] Key=f）  
; 退出：Esc（任何时候）      开关：config.ini [Hint] Enabled=0  
; ============================================================  
  
class Hint {  
    static Binds := 0  
    static Labels := []        ; [{tag:"as", x:int, y:int, el:obj|0}]  
    static Typed := ""         ; 已敲入的标签前缀  
    static Guis := []          ; 标签浮层  
    static Grid := 0           ; 网格退化模式：{x,y,w,h,depth} 或 0  
    static Gen := 0
    static Chars := "abcdefghijklmnopqrstuvwxyz;" ; 标签字符集（home row，不打字区字母避免误触习惯）  
  
    static Declare() {  
        if (!Config.Bool("Hint", "Enabled", 1))  
            return  
        Modes.Allow("hint")  
        Modes.Solo("hint")          ; 排他：hint 期间别的模块绑定一律不生效  
        Modes.Keep("hint", false)   ; 临时模式，不参与"按窗口记模式"  
        Modes.OnLeave("hint", (*) => Hint.Leave())   ; 钩子只做清理，不再调 Modes.Leave        
        table := {  
            ; 独立入口：base 模式（主模式）里 Ctrl+] 直接进 hint  
            enter: {key: "^]", desc: "Hint：打标签跳转",  
                    mode: "base", fn: (*) => Hint.Enter()},  
            leave: {key: "Esc", desc: "Hint：退出", fn: (*) => Hint.Leave()},  
            grid1: {key: "1", desc: "网格：选格", fn: (*) => Hint.GridPick(1)},  
            grid2: {key: "2", desc: "网格：选格", fn: (*) => Hint.GridPick(2)},  
            grid3: {key: "3", desc: "网格：选格", fn: (*) => Hint.GridPick(3)},  
            grid4: {key: "4", desc: "网格：选格", fn: (*) => Hint.GridPick(4)},  
            grid5: {key: "5", desc: "网格：选格", fn: (*) => Hint.GridPick(5)},  
            grid6: {key: "6", desc: "网格：选格", fn: (*) => Hint.GridPick(6)},  
            grid7: {key: "7", desc: "网格：选格", fn: (*) => Hint.GridPick(7)},  
            grid8: {key: "8", desc: "网格：选格", fn: (*) => Hint.GridPick(8)},  
            grid9: {key: "9", desc: "网格：选格", fn: (*) => Hint.GridPick(9)},  
        }  
        for c in StrSplit("abcdefghijklmnopqrstuvwxyz;")  
            table.%("k_" c)% := {key: c, desc: "Hint 字母 " c, fn: Hint.MakeTyper(c)}  
      
        Hint.Binds := KB.Bind("hint", {mode: "hint"}, table)  
    }  

    ; fn 必须是闭包：裸方法引用会被 KB.AssertCallback 在启动时拦下  
    static MakeTyper(c) => (*) => Hint.Type(c)  

    ; ---------- 进出 ----------  
     static Enter(*) {  
        if (Modes.Current != "base")    ; 独立模式：只从主模式进，不和 normal/mouse 嵌套  
            return  
        Modes.Enter("hint")             ; 不再调 Mouse.Leave()——本来就没在 mouse 里  
        ModeBar.Show("hint", "FF9500")  
        Hint.Typed := ""  
        Hint.Labels := []  
        Hint.Grid := 0  
      
        if (!Hint.Collect())  
            Hint.GridStart()  
        Hint.Draw()  
        Util.Log("进入 Hint 模式，候选 " Hint.Labels.Length " 个"  
               . (Hint.Grid ? "（网格退化）" : ""))  
    } 

    ; Esc 退出：清理产物，回主模式（不进 mouse）  
    static Leave(*) {  
        if (Modes.Current != "hint")  
            return  
        Hint.Clear()                    ; 销毁所有标签浮层  
        Modes.Leave()  
        ModeBar.Hide()  
    }  
      
    ; 选中标签后的专用退出：清理 → 回 base → 进 mouse  
    static LeaveToMouse() {  
        if (Modes.Current != "hint")  
            return  
        Hint.Clear()  
        Modes.Leave()  
        ModeBar.Hide()  
        Mouse.Enter()                   ; 进鼠标模式：KeyGuard/SnapToWindow/Tick 全套恢复  
    }  

    ; ---------- UIA 枚举 ----------  
    static Collect() {  
        hw := WinExist("A")  
        if (!hw)  
            return false  
        try {  
            root := UIA.ElementFromHandle(hw)  
            els := root.FindElements({or: [  
                {Type: "Button"}, {Type: "Link"}, {Type: "MenuItem"},  
                {Type: "TabItem"}, {Type: "CheckBox"}, {Type: "RadioButton"},  
                {Type: "Edit"}, {Type: "ComboBox"}, {Type: "ListItem"}]})  
        } catch as e {  
            Util.Log("Hint：UIA 枚举异常 " e.Message)  
            return false  
        }  
        if (!els || !els.Length)  
            return false  
      
        seen := Map()                       ; 中心点去重  
        for el in els {  
            try {  
                if (el.IsOffscreen || !el.IsEnabled)  
                    continue  
                br := el.BoundingRectangle  
                w := br.r - br.l, h := br.b - br.t  
                if (w < 4 || h < 4)  
                    continue  
                cx := br.l + w//2, cy := br.t + h//2  
                key := cx "," cy  
                if (seen.Has(key))          ; 同位置影子控件只留第一个  
                    continue  
                seen[key] := 1  
                Hint.Labels.Push({tag: "", x: cx, y: cy, el: el})  
            }  
        }  
        if (!Hint.Labels.Length)  
            return false  
        Hint.AssignTags()  
        return true  
    } 

    ; 两字母标签：字符集两两组合，候选多于组合数时退化为三字母前缀  
     static AssignTags() {  
        cs := StrSplit(Hint.Chars)          ; 用全字母：26² = 676  
        cap := cs.Length * cs.Length  
        if (Hint.Labels.Length > cap) {  
            ; 超容量：按 y 再 x 排序，只留前 cap 个（屏幕上方的优先）  
            ; 或者在这里扩成三字母标签  
            Hint.Labels.Length := cap  
        }  
        i := 0  
        for item in Hint.Labels {  
            item.tag := cs[Mod(i, cs.Length) + 1]  
                      . cs[Mod(Floor(i / cs.Length), cs.Length) + 1]  
            i++  
        }  
    } 
    ; ---------- 网格退化 ----------  
    static GridStart() {  
        try {  
            WinGetClientPos(&x, &y, &w, &h, "A")  
        } catch {  
            x := 0, y := 0  
            w := A_ScreenWidth, h := A_ScreenHeight  
        }  
        Hint.Grid := {x: x, y: y, w: w, h: h, depth: 0}  
        Hint.Labels := []  
        cs := StrSplit("123456789")  
        loop 9 {  
            gx := Hint.Grid.x + Mod(A_Index - 1, 3) * Hint.Grid.w // 3  
            gy := Hint.Grid.y + Floor((A_Index - 1) / 3) * Hint.Grid.h // 3  
            Hint.Labels.Push({tag: cs[A_Index]  
                , x: gx + Hint.Grid.w // 6, y: gy + Hint.Grid.h // 6, el: 0})  
        }  
        Util.Tip("Hint：UIA 不可用，网格模式 1-9 细分 / Esc 退出", 2000)  
    }  
  
    static GridPick(n) {  
        if (!Hint.Grid)  
            return  
        g := Hint.Grid  
        g.x += Mod(n - 1, 3) * g.w // 3  
        g.y += Floor((n - 1) / 3) * g.h // 3  
        g.w //= 3, g.h //= 3, g.depth++  
        if (g.depth >= 3 || g.w < 24 || g.h < 24) {  
            Hint.Jump(g.x + g.w // 2, g.y + g.h // 2, 0)  
            return  
        }  
        Hint.GridStart2(g)  
    }  
  
    static GridStart2(g) {   ; 细分后重画九宫格标签  
        Hint.Labels := []  
        loop 9 {  
            gx := g.x + Mod(A_Index - 1, 3) * g.w // 3  
            gy := g.y + Floor((A_Index - 1) / 3) * g.h // 3  
            Hint.Labels.Push({tag: "" A_Index, x: gx + g.w//6, y: gy + g.h//6, el: 0})  
        }  
        Hint.Draw()  
    }  
  
    ; ---------- 输入过滤 ----------  
    ; Type 里 Hint.Typed .= c 和 match 过滤之间若被打断，两个按键的 Type 会交错，Typed 顺序可能变成 dp 而非 pd → 误匹配或误退出。修复：在 Type 开头加 Critical，让单个按键处理原子化（AHK 会排队后续按键而不是丢弃）
    static Type(c) {  
        Critical
        if (Hint.Grid)                  ; 网格模式只认数字键，字母忽略  
            return  
        Hint.Typed .= c  
        match := []  
        for item in Hint.Labels  
            if (SubStr(item.tag, 1, StrLen(Hint.Typed)) = Hint.Typed)  
                match.Push(item)  
        if (!match.Length) {            ; 敲错：响铃并退出  
            SoundBeep(600, 80)  
            Hint.Leave()  
            return  
        }  
        if (match.Length = 1) {  
            Hint.Jump(match[1].x, match[1].y, match[1].el)  
            return  
        }  
        Hint.Draw(match)                ; 只重画剩余候选  
    }  
  
    ; ---------- 跳转 ----------  
     static Jump(x, y, el) {  
        DllCall("SetCursorPos", "Int", x, "Int", y)  
        Modes.ClickWindow("mouse")      ; 记账：焦点落到目标窗口时该窗口记为 mouse  
        Util.Log("Hint 跳到 " x "," y)  
        Hint.LeaveToMouse()             ; 清浮层 → 退 hint → 进 mouse，之后 i/o 即可点击  
    } 

    ; ---------- 浮层（ModeBar 公式：NOACTIVATE+TRANSPARENT+NA） ----------  
    static Draw(subset := 0) {  
        Hint.Clear()  
        Hint.Gen++  
        gen := Hint.Gen  
        list := subset ? subset : Hint.Labels
        for item in list {  
            if (gen != Hint.Gen)        ; 被打断过 → 这份 list 已过时，丢弃  
                return
            g := Gui("-Caption +AlwaysOnTop +ToolWindow")  
            WinSetExStyle("+0x08000000", g.Hwnd)   ; WS_EX_NOACTIVATE 不抢焦点  
            WinSetExStyle("+0x00000020", g.Hwnd)   ; WS_EX_TRANSPARENT 鼠标穿透  
            g.BackColor := "FF9500"  
            g.SetFont("s10 bold cFFFFFF", "Consolas")  
            g.Add("Text", "x0 y0 w34 h18 Center +0x200", item.tag)  ; 铺满窗口 + 水平/垂直居中  
            g.Show("NA x" (item.x - 17) " y" (item.y - 9) " w34 h18")
            WinSetTransparent(220, g.Hwnd)  
            Hint.Guis.Push(g)  
        }  
    }  
  
    static Clear() {  
        for g in Hint.Guis  
            try g.Destroy()  
        Hint.Guis := []  
        Hint.Gen := 0
    }  
}  
  
Modules.Register(Hint)
