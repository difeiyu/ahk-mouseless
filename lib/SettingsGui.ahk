; ============================================================
; lib/SettingsGui.ahk —— 设置台（托盘单击打开，或启动时加 --settings）
;
; 三件事：
;   1. 看：每个 module 声明了哪些动作（ID / 键 / 说明 / 模式 / 应用 / 分 / 次数）
;   2. 改：给动作换键、恢复默认、停用 —— 只写 keys.ini，保存后 Reload
;   3. 热字串：改触发词与启用状态 —— 写 hotstrings.txt
;
; 为什么不做"反射类方法列表"：
;   实测 v2.0 里 ObjOwnProps(类) 只返回 Prototype，静态方法枚举不出来；即便能枚举，
;   也会把 Declare / OnTab / IsGrid 这些内部实现暴露给用户去绑键。
;   所以"可以被绑定的动作"由模块在 Declare 里显式声明（KB.Bind 的表），
;   面板读 KB.Items —— 声明即菜单，加一个模块不用动面板。
;
; 调试：脚本目录下建一个空文件 gui-debug.flag，关键步骤会写进 gui-trace.txt。
; ============================================================

class SettingsGui {
    static G := 0
    static LV := 0
    static HsLV := 0
    static ComboCtl := 0
    static HsComboCtl := 0
    static KeyCtl := 0
    static HsTrig := 0
    static HsEnable := 0
    static Warn := 0

    static Rows := []          ; 与热键表行一一对应（受筛选影响）
    static All := []           ; 全部动作记录
    static Pending := Map()    ; 动作ID -> 键（"" = 恢复默认，"none" = 停用）
    static PendingHs := Map()  ; 热字串ID -> [触发词, 启用]
    static Filter := "全部"
    static Shortcut := A_Startup . "\AutoHotkey64.lnk"

    static Trace(s) {
        if (!FileExist(A_ScriptDir . "\gui-debug.flag"))
            return
        try FileAppend(FormatTime("HH:mm:ss") " " s "`n", A_ScriptDir . "\gui-trace.txt", "UTF-8")
    }

    ; ---------- 打开 ----------
    static Open() {
        if (SettingsGui.G) {
            SettingsGui.G.Show()
            return
        }
        SettingsGui.Trace("open")
        SettingsGui.Collect()
        SettingsGui.Build()
        SettingsGui.Trace("opened")
    }

    static Collect() {
        SettingsGui.All := []
        for b in KB.Items
            if (b.Id != "")
                SettingsGui.All.Push(b)
        SettingsGui.Trace("collect=" SettingsGui.All.Length)
    }

    ; ---------- 建界面 ----------
    static Build() {
        g := Gui("+Resize", "AutoHotkey64 设置台 v" App.Version)
        g.MarginX := 10
        g.MarginY := 8
        g.SetFont("s9", "Microsoft YaHei UI")
        SettingsGui.G := g
        g.OnEvent("Close", (*) => SettingsGui.OnClose())

        tab := g.Add("Tab3", "w900 h500", ["热键", "热字串"])
        SettingsGui.Tab := tab
        SettingsGui.Trace("tab")

        ; ===== 页1：热键 =====
        tab.UseTab(1)
        x := 10
        for name in ["全部", "nav", "explorer", "mouse", "desktop", "ime"] {
            b := g.Add("Button", "x" x " y28 w72 h24", name)
            ; 不能用 Bind：实测本版本 Bind 的绑定参数排在调用参数之后，
            ; 首参会被控件对象占掉。这里直接读按钮标题当筛选名。
            b.OnEvent("Click", (ctrl, *) => SettingsGui.FilterHandler(ctrl.Text))
            x += 76
        }

        lv := g.Add("ListView", "x10 y58 w880 h290 -Multi"
            , ["动作 ID", "键", "说明", "模式", "应用", "分", "次数", "首次", "最近"])
        lv.ModifyCol(1, 150)
        lv.ModifyCol(2, 76)
        lv.ModifyCol(3, 200)
        lv.ModifyCol(4, 40)
        lv.ModifyCol(5, 50)
        lv.ModifyCol(6, 26)
        lv.ModifyCol(7, 34)
        lv.ModifyCol(8, 70)
        lv.ModifyCol(9, 70)
        SettingsGui.LV := lv

        g.Add("Text", "x10 y368 w60 h20", "动作")
        combo := g.Add("ComboBox", "x72 y364 w240 h200 ReadOnly", [])
        combo.OnEvent("Change", (*) => SettingsGui.PickAction())
        SettingsGui.ComboCtl := combo

        g.Add("Text", "x326 y368 w40 h20", "换成")
        SettingsGui.KeyCtl := g.Add("Hotkey", "x366 y364 w180 h24")

        b1 := g.Add("Button", "x554 y364 w92 h26", "写入改动")
        b1.OnEvent("Click", (*) => SettingsGui.StageKey())
        b2 := g.Add("Button", "x650 y364 w92 h26", "恢复默认")
        b2.OnEvent("Click", (*) => SettingsGui.StageDefault())
        b3 := g.Add("Button", "x746 y364 w100 h26", "停用该动作")
        b3.OnEvent("Click", (*) => SettingsGui.StageDisable())

        SettingsGui.Warn := g.Add("Text", "x10 y388 w880 h22 cRed", "")

        save := g.Add("Button", "x10 y416 w150 h30 Default", "保存并生效(Reload)")
        save.OnEvent("Click", (*) => SettingsGui.Save())
        self := g.Add("CheckBox", "x172 y422 w160 h22", "开机自启")
        self.Value := FileExist(SettingsGui.Shortcut) ? 1 : 0
        self.OnEvent("Click", (ctl, *) => SettingsGui.ToggleSelfStart(ctl))

        rst := g.Add("Button", "x600 y416 w110 h30", "统计清零")
        rst.OnEvent("Click", (*) => SettingsGui.ResetStats())
        oki := g.Add("Button", "x716 y416 w130 h30", "打开 keys.ini")
        oki.OnEvent("Click", (*) => SettingsGui.OpenKeys())
        SettingsGui.Trace("page1")

        ; ===== 页2：热字串 =====
        tab.UseTab(2)
        hlv := g.Add("ListView", "x10 y44 w880 h230 -Multi", ["动作 ID", "触发词", "启用", "正文预览"])
        hlv.ModifyCol(1, 190)
        hlv.ModifyCol(2, 160)
        hlv.ModifyCol(3, 60)
        hlv.ModifyCol(4, 450)
        SettingsGui.HsLV := hlv

        g.Add("Text", "x10 y284 w60 h20", "动作")
        hcombo := g.Add("ComboBox", "x72 y280 w240 h180 ReadOnly", [])
        hcombo.OnEvent("Change", (*) => SettingsGui.PickHotstring())
        SettingsGui.HsComboCtl := hcombo

        g.Add("Text", "x326 y284 w50 h20", "触发词")
        SettingsGui.HsTrig := g.Add("Edit", "x380 y280 w180 h24")
        SettingsGui.HsEnable := g.Add("CheckBox", "x572 y282 w80 h22", "启用")

        hb := g.Add("Button", "x660 y278 w130 h26", "写入改动")
        hb.OnEvent("Click", (*) => SettingsGui.StageHotstring())

        g.Add("Text", "x10 y314 w880 h40 cGray"
            , "正文（替换内容）写在 modules\Text.ahk 里，这里只改触发词与启用状态。"
            . "改完同样要点“保存并生效”。")
        SettingsGui.Trace("page2")

        SettingsGui.Refresh()
        SettingsGui.Trace("refreshed")

        ; 先让窗口按内容自适应，再校正尺寸（高分屏缩放下 AutoSize 会算小），最后分配列宽
        g.Show("AutoSize")
        SettingsGui.EnsureSize()
        SettingsGui.Fit()
        SettingsGui.Trace("shown")
    }

    ; 实测：125% 缩放下 AutoSize 会把窗口算得比内容矮，底部按钮被切。
    ; 这里量真实客户区与 Tab 底边的差，缺多少补多少，最多补 3 次。
    static EnsureSize() {
        g := SettingsGui.G
        tab := SettingsGui.Tab
        if (!g || !tab)
            return
        loop 3 {
            tab.GetPos(&tx, &ty, &tw, &th)
            g.GetClientPos(&cx, &cy, &cw, &ch)
            needH := ty + th + 12
            needW := tx + tw + 12
            if (ch >= needH && cw >= needW) {
                SettingsGui.Trace("size ok " cw "x" ch " need=" needW "x" needH)
                return
            }
            nw := cw + Max(0, needW - cw)
            nh := ch + Max(0, needH - ch)
            g.Show("w" nw " h" nh)
        }
        SettingsGui.Trace("size after loop")
    }

    ; 列宽按真实客户区等比分配：换个屏幕缩放比例也不会把“最近”列挤出去
    static Fit() {
        g := SettingsGui.G
        lv := SettingsGui.LV
        if (!g || !lv)
            return
        g.GetClientPos(&cx, &cy, &cw, &ch)
        lv.GetPos(&lx, &ly, &lw, &lh)
        baseW := cw
        if (SettingsGui.Tab) {
            SettingsGui.Tab.GetPos(&tx, &ty, &tw, &th)
            if (tw > 400)
                baseW := tw      ; 页内控件的 x 是相对 Tab 客户区的
        }
        avail := baseW - lx - 8
        if (avail < 400)
            return
        if (lw != avail)
            lv.Move(, , avail)
        ; AHK 会把 ListView 的列宽按屏幕 DPI 再放大一次（125% 缩放实测 ×1.25），
        ; 直接按像素算会让“最近”列被挤出右边界。这里先探一列量出倍率再反算。
        lv.ModifyCol(1, 100)
        real := SendMessage(0x101D, 0, 0, lv.Hwnd)      ; LVM_GETCOLUMNWIDTH
        f := (real > 0) ? (real / 100) : 1
        target := avail - 20                            ; 扣掉列表边框
        ; 动作ID / 键 / 说明 / 模式 / 应用 / 分 / 次数 / 首次 / 最近
        ratio := [0.185, 0.075, 0.255, 0.048, 0.052, 0.032, 0.052, 0.09, 0.09]
        total := 0
        for v in ratio
            total += v
        used := 0
        for i, v in ratio {
            w := (i = ratio.Length) ? Round((target - used - 2) / f) : Round(target * v / total / f)
            if (w < 18)
                w := 18
            lv.ModifyCol(i, w)
            used += Round(w * f)
        }
        if (SettingsGui.HsLV) {
            hv := SettingsGui.HsLV
            hv.GetPos(&hx, &hy, &hw, &hh)
            hv.Move(, , avail)
            hv.ModifyCol(1, 100)
            hr := SendMessage(0x101D, 0, 0, hv.Hwnd)
            hf := (hr > 0) ? (hr / 100) : 1
            t := avail - 20
            w1 := Round(t * 0.22 / hf)
            w2 := Round(t * 0.18 / hf)
            w3 := Round(t * 0.08 / hf)
            w4 := Round((t - Round(w1 * hf) - Round(w2 * hf) - Round(w3 * hf) - 2) / hf)
            hv.ModifyCol(1, w1)
            hv.ModifyCol(2, w2)
            hv.ModifyCol(3, w3)
            hv.ModifyCol(4, w4)
        }
        SettingsGui.Trace("fit client=" cw "x" ch " lv=" avail " dpi×" f)
    }

    static OnClose(*) {
        if (SettingsGui.G) {
            SettingsGui.G.Destroy()
            SettingsGui.G := 0
        }
    }

    ; ---------- 刷新 ----------
    static FilterHandler(name, *) {
        SettingsGui.Filter := name
        SettingsGui.Refresh()
    }

    static Refresh() {
        SettingsGui.Collect()
        SettingsGui.FillList()
        SettingsGui.FillHotstrings()
        SettingsGui.FillCombo()
    }

    static FillList() {
        lv := SettingsGui.LV
        if (!lv)
            return
        lv.Delete()
        SettingsGui.Rows := []
        for b in SettingsGui.All {
            if (SettingsGui.Filter != "全部" && SettingsGui.ModuleOf(b.Id) != SettingsGui.Filter)
                continue
            key := SettingsGui.EffKey(b)
            lv.Add("", b.Id
                     , (key = "" ? "（停用）" : key)
                     , b.Desc, b.Mode, b.App, b.Score, Stats.Total(b.Id)
                     , Stats.First(b.Id), Stats.Last(b.Id))
            SettingsGui.Rows.Push(b)
        }
        SettingsGui.Trace("list=" SettingsGui.Rows.Length)
    }

    static FillHotstrings() {
        lv := SettingsGui.HsLV
        if (!lv)
            return
        lv.Delete()
        over := Text.LoadOverrides()
        for it in Text.Items {
            id := it[1]
            trig := it[2]
            en := 1
            if (SettingsGui.PendingHs.Has(id)) {
                trig := SettingsGui.PendingHs[id][1]
                en := SettingsGui.PendingHs[id][2]
            } else if (over.Has(id)) {
                if (over[id][1] != "")
                    trig := over[id][1]
                en := over[id][2]
            }
            body := it[3]
            if (StrLen(body) > 60)
                body := SubStr(body, 1, 60) "…"
            lv.Add("", id, trig, en ? "是" : "否", body)
        }
        SettingsGui.Trace("hotstrings=" lv.GetCount())
    }

    static FillCombo() {
        ids := [], hids := []
        for b in SettingsGui.Rows
            ids.Push(b.Id)
        for it in Text.Items
            hids.Push(it[1])
        SettingsGui.ComboCtl.Delete()
        SettingsGui.ComboCtl.Add(ids)
        SettingsGui.HsComboCtl.Delete()
        SettingsGui.HsComboCtl.Add(hids)
        if (ids.Length)
            SettingsGui.ComboCtl.Value := 1
        if (hids.Length)
            SettingsGui.HsComboCtl.Value := 1
        SettingsGui.Trace("combo=" ids.Length)
        SettingsGui.PickAction()
        SettingsGui.PickHotstring()
    }

    static ModuleOf(id) {
        p := InStr(id, ".")
        return (p ? SubStr(id, 1, p - 1) : id)
    }

    static Find(id) {
        for b in SettingsGui.All
            if (b.Id = id)
                return b
        return 0
    }

    static EffKey(b) {
        if (SettingsGui.Pending.Has(b.Id)) {
            v := SettingsGui.Pending[b.Id]
            if (v = "")
                return b.DefKey
            if (v = "none")
                return ""
            return v
        }
        return b.Key
    }

    ; ---------- 热键页交互 ----------
    static PickAction(*) {
        id := SettingsGui.ComboCtl.Text
        b := SettingsGui.Find(id)
        if (!b)
            return
        SettingsGui.KeyCtl.Value := SettingsGui.EffKey(b)
        SettingsGui.ShowConflicts()
    }

    static StageKey(*) {
        id := SettingsGui.ComboCtl.Text
        b := SettingsGui.Find(id)
        if (!b)
            return
        k := SettingsGui.KeyCtl.Value
        if (k = "") {
            SettingsGui.Warn.Text := "先按一下要绑的键，或点“恢复默认”/“停用”"
            return
        }
        SettingsGui.Pending[id] := k
        SettingsGui.AfterStage(id, "已暂存：" id " → " k)
    }

    static StageDefault(*) {
        id := SettingsGui.ComboCtl.Text
        b := SettingsGui.Find(id)
        if (!b)
            return
        SettingsGui.Pending.Delete(id)
        SettingsGui.KeyCtl.Value := b.DefKey
        SettingsGui.AfterStage(id, "已暂存：" id " 恢复默认键 " b.DefKey)
    }

    static StageDisable(*) {
        id := SettingsGui.ComboCtl.Text
        if (!SettingsGui.Find(id))
            return
        SettingsGui.Pending[id] := "none"
        SettingsGui.KeyCtl.Value := ""
        SettingsGui.AfterStage(id, "已暂存：" id " 停用")
    }

    static AfterStage(id, msg) {
        SettingsGui.FillList()
        SettingsGui.ComboCtl.Text := id
        SettingsGui.Warn.Text := msg
        SettingsGui.ShowConflicts()
    }

    ; 冲突：同键 + 同分 + 作用域重叠 → 真会打架
    ; 注意：局部变量**不能**叫 ka / kb —— AHK 变量名不分大小写，`kb` 会把类 `KB`
    ; 遮住，报 "This value of type String has no method named Overlap"。
    static Conflicts() {
        bad := []
        n := SettingsGui.All.Length
        i := 0
        while (++i <= n) {
            a := SettingsGui.All[i]
            keyA := SettingsGui.EffKey(a)
            if (keyA = "")
                continue
            j := i
            while (++j <= n) {
                b := SettingsGui.All[j]
                keyB := SettingsGui.EffKey(b)
                ; 比键名必须走 KB.NormKey：`a` 和 `A`（= Shift+a）是两个不同热键，
                ; 直接用 StrLower 会把它们判成同一组，68 组全是这种误报。
                if (keyB = "" || KB.NormKey(keyA) != KB.NormKey(keyB))
                    continue
                if (a.Score != b.Score)
                    continue
                if (!KB.Overlap(a, b))
                    continue
                bad.Push(a.Id " ⇄ " b.Id "（" keyA "）")
            }
        }
        return bad
    }

    static ShowConflicts() {
        bad := SettingsGui.Conflicts()
        if (bad.Length = 0) {
            if (SubStr(SettingsGui.Warn.Text, 1, 4) = "冲突 ")
                SettingsGui.Warn.Text := ""
            return
        }
        msg := "冲突 " bad.Length " 组："
        for m in bad
            msg .= "  " m
        SettingsGui.Warn.Text := msg
    }

    ; ---------- 热字串页交互 ----------
    static PickHotstring(*) {
        id := SettingsGui.HsComboCtl.Text
        over := Text.LoadOverrides()
        trig := Text.DefaultTrigger(id)
        en := 1
        if (SettingsGui.PendingHs.Has(id)) {
            trig := SettingsGui.PendingHs[id][1]
            en := SettingsGui.PendingHs[id][2]
        } else if (over.Has(id)) {
            if (over[id][1] != "")
                trig := over[id][1]
            en := over[id][2]
        }
        SettingsGui.HsTrig.Value := trig
        SettingsGui.HsEnable.Value := en ? 1 : 0
    }

    static StageHotstring(*) {
        id := SettingsGui.HsComboCtl.Text
        trig := Trim(SettingsGui.HsTrig.Value)
        if (id = "" || trig = "") {
            SettingsGui.Warn.Text := "触发词不能为空"
            return
        }
        SettingsGui.PendingHs[id] := [trig, SettingsGui.HsEnable.Value ? 1 : 0]
        SettingsGui.FillHotstrings()
        SettingsGui.HsComboCtl.Text := id
        SettingsGui.Warn.Text := "已暂存热字串：" id " → " trig
    }

    ; ---------- 保存 ----------
    static Save(*) {
        bad := SettingsGui.Conflicts()
        if (bad.Length) {
            msg := "还有 " bad.Length " 组同键冲突，先改掉再保存：`n`n"
            for m in bad
                msg .= "· " m "`n"
            MsgBox(msg, "设置台", "Icon!")
            return
        }

        for id, v in SettingsGui.Pending {
            if (v = "")
                Keys.Clear(id)
            else
                Keys.Set(id, v)
        }

        if (SettingsGui.PendingHs.Count) {
            over := Text.LoadOverrides()
            txt := "# 动作ID|触发词|启用(1/0)  —— 由设置台生成`n"
            for it in Text.Items {
                id := it[1]
                trig := it[2]
                en := 1
                if (SettingsGui.PendingHs.Has(id)) {
                    trig := SettingsGui.PendingHs[id][1]
                    en := SettingsGui.PendingHs[id][2]
                } else if (over.Has(id)) {
                    if (over[id][1] != "")
                        trig := over[id][1]
                    en := over[id][2]
                }
                txt .= id "|" trig "|" (en ? "1" : "0") "`n"
            }
            try FileDelete(Text.File)
            FileAppend(txt, Text.File, "UTF-8")
        }

        Stats.Save()
        Util.Log("设置台保存：键位 " SettingsGui.Pending.Count " 条，热字串 " SettingsGui.PendingHs.Count " 条")
        SettingsGui.OnClose()
        Reload
    }

    ; ---------- 开机自启 ----------
    static ToggleSelfStart(ctl) {
        if (ctl.Value) {
            try {
                FileCreateShortcut(A_ScriptFullPath, SettingsGui.Shortcut, A_ScriptDir)
                Util.Tip("已加入开机自启", 1500)
            } catch as e {
                ctl.Value := 0
                MsgBox("创建启动快捷方式失败：" e.Message, "设置台", "Icon!")
            }
        } else {
            try FileDelete(SettingsGui.Shortcut)
            Util.Tip("已取消开机自启", 1500)
        }
    }

    static ResetStats(*) {
        if (MsgBox("把所有动作的使用次数清零？", "设置台", "YesNo Icon?") != "Yes")
            return
        Stats.ResetAll()
        SettingsGui.FillList()
        SettingsGui.Warn.Text := "统计已清零"
    }

    static OpenKeys(*) {
        if (!FileExist(Keys.File))
            FileAppend("; 键位覆盖表：动作ID=键，none 表示停用`n[Keys]`n", Keys.File, "UTF-8-RAW")
        Run('notepad.exe "' Keys.File '"')
    }
}
