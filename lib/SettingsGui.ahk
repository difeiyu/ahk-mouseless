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
; 调试：在 logs\ 下建一个空文件 gui-debug.flag，关键步骤会写进 logs\gui-trace.txt。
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
    static SwLV := 0
    static SwMaster := 0
    static SwRec := 0
    static ModLV := 0
    static MatchCombo := 0
    static MatchEdit := 0
    static MatchText := 0
    static WinLV := 0

    static Rows := []          ; 与热键表行一一对应（受筛选影响）
    static All := []           ; 全部动作记录
    static Pending := Map()    ; 动作ID -> 键（"" = 恢复默认，"none" = 停用）
    static PendingHs := Map()  ; 热字串ID -> [触发词, 启用]
    static Filter := "全部"
    static Shortcut := A_Startup . "\AutoHotkey64.lnk"

    static Trace(s) {
        if (!FileExist(Paths.Log("gui-debug.flag")))
            return
        try FileAppend(FormatTime("HH:mm:ss") " " s "`n", Paths.Log("gui-trace.txt"), "UTF-8")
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

        tab := g.Add("Tab3", "w900 h500", ["热键", "热字串", "吞键", "模块", "匹配", "窗口"])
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

        ; ===== 页3：吞键（v1.7.0，T3）=====
        tab.UseTab(3)
        slv := g.Add("ListView", "x10 y44 w880 h300 -Multi", ["键", "模式", "次数", "最近"])
        slv.ModifyCol(1, 120)
        slv.ModifyCol(2, 90)
        slv.ModifyCol(3, 70)
        slv.ModifyCol(4, 140)
        SettingsGui.SwLV := slv

        swMaster := g.Add("CheckBox", "x10 y352 w420 h22"
            , "吞键总开关（关掉后“纯吞键”键位不生效，键原样漏给前台）")
        swMaster.Value := SwallowLog.Master ? 1 : 0
        swMaster.OnEvent("Click", (ctl, *) => SettingsGui.ToggleSwallow(ctl))
        SettingsGui.SwMaster := swMaster

        swRec := g.Add("CheckBox", "x440 y352 w160 h22", "记录吞键")
        swRec.Value := SwallowLog.Record ? 1 : 0
        swRec.OnEvent("Click", (ctl, *) => SettingsGui.ToggleSwallowLog(ctl))
        SettingsGui.SwRec := swRec

        bsw := g.Add("Button", "x620 y348 w110 h26", "刷新")
        bsw.OnEvent("Click", (*) => (SettingsGui.FillSwallow(), SettingsGui.Warn.Text := ""))
        bsc := g.Add("Button", "x740 y348 w120 h26", "清空记录")
        bsc.OnEvent("Click", (*) => SettingsGui.ClearSwallow())
        g.Add("Text", "x10 y380 w880 h40 cGray"
            , "记录的是“被吞掉的键”（不含真正执行了动作的移动/点击键）。"
            . "某个键按了没反应时，先来这里看它是不是被吞了；确认后可以把总开关关掉。")
        SettingsGui.Trace("page3")

        ; ===== 页4：模块（v1.7.0，T3）=====
        tab.UseTab(4)
        mlv := g.Add("ListView", "x10 y44 w880 h300 -Multi", ["模块", "状态", "文件"])
        mlv.ModifyCol(1, 140)
        mlv.ModifyCol(2, 180)
        mlv.ModifyCol(3, 520)
        SettingsGui.ModLV := mlv

        bmr := g.Add("Button", "x10 y350 w110 h26", "刷新")
        bmr.OnEvent("Click", (*) => SettingsGui.FillModules())
        bom := g.Add("Button", "x130 y350 w170 h26", "打开 modules 目录")
        bom.OnEvent("Click", (*) => Run(A_ScriptDir . "\modules"))
        g.Add("Text", "x310 y354 w580 h22 cGray"
            , "状态「未加载」= 目录里有文件但没被 #Include（或没调 Modules.Register）。")
        g.Add("Text", "x10 y382 w880 h40 cGray"
            , "停用某个模块：在本行双击不好用，直接在 config.ini 写 [Modules] 模块名=0 再 Reload。")
        SettingsGui.Trace("page4")

        ; ===== 页5：匹配（v1.7.0，T2）=====
        tab.UseTab(5)
        g.Add("Text", "x10 y50 w60 h20", "命名空间")
        mc := g.Add("ComboBox", "x76 y46 w200 h200 ReadOnly", [])
        mc.OnEvent("Change", (*) => SettingsGui.PickNs())
        SettingsGui.MatchCombo := mc
        SettingsGui.MatchEdit := g.Add("Edit", "x286 y46 w480 h24")
        bmt := g.Add("Button", "x776 y44 w110 h26", "解释当前窗口")
        bmt.OnEvent("Click", (*) => SettingsGui.ExplainRule())
        bms := g.Add("Button", "x10 y80 w110 h26", "保存规则")
        bms.OnEvent("Click", (*) => SettingsGui.SaveRule())

        SettingsGui.MatchText := g.Add("Text", "x10 y116 w880 h60 cGray"
            , "规则语法：exe:xxx.exe&class:YYY | 通配 * ；| = 或，& = 与。存进 match.ini [Match]。")
        g.Add("Text", "x10 y180 w880 h180 cGray"
            , "为什么需要它：同一个进程可能开好几个窗口（PowerToys 速览 = 一个 WinUI 主窗 + 两个"
            . "SMTC 媒体窗 + IME 窗），只认 exe 会把键绑到不该绑的窗口上。"
            . "这里给每个模块的“应用”规则单独开一个覆盖位，点“解释当前窗口”能逐条看到某个字段为什么没过。")
        SettingsGui.Trace("page5")

        ; ===== 页6：窗口（v1.7.0，T5）=====
        tab.UseTab(6)
        wlv := g.Add("ListView", "x10 y44 w880 h300 -Multi", ["窗口", "位置", "最大化", "模式", "时间"])
        wlv.ModifyCol(1, 340)
        wlv.ModifyCol(2, 190)
        wlv.ModifyCol(3, 70)
        wlv.ModifyCol(4, 80)
        wlv.ModifyCol(5, 120)
        SettingsGui.WinLV := wlv

        bwr := g.Add("Button", "x10 y350 w110 h26", "刷新")
        bwr.OnEvent("Click", (*) => SettingsGui.FillWinState())
        bwc := g.Add("Button", "x130 y350 w150 h26", "清空窗口记忆")
        bwc.OnEvent("Click", (*) => SettingsGui.ClearWinState())
        bwo := g.Add("Button", "x290 y350 w150 h26", "打开 winstate.ini")
        bwo.OnEvent("Click", (*) => Run('notepad.exe "' WinState.File '"'))
        g.Add("Text", "x10 y382 w880 h40 cGray"
            , "只记“进过非 base 模式”或已存在记录的窗口（[WinState] AnyWindow=1 可改成全记）。"
            . "关窗口或退出时落盘；下次同一个窗口（按 path|class|title 认）出现时恢复位置、大小与模式。")
        SettingsGui.Trace("page6")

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
        SettingsGui.FillSwallow()
        SettingsGui.FillModules()
        SettingsGui.FillNamespaces()
        SettingsGui.FillWinState()
    }

    ; ---------- 页3 吞键 ----------
    static FillSwallow() {
        lv := SettingsGui.SwLV
        if (!lv)
            return
        lv.Delete()
        for r in SwallowLog.List()
            lv.Add("", r.Key, r.Mode, r.N, r.Last)
        if (SettingsGui.SwMaster)
            SettingsGui.SwMaster.Value := SwallowLog.Master ? 1 : 0
        if (SettingsGui.SwRec)
            SettingsGui.SwRec.Value := SwallowLog.Record ? 1 : 0
    }

    static ToggleSwallow(ctl) {
        SwallowLog.Master := ctl.Value ? true : false
        Config.Set("Keyboard", "Swallow", ctl.Value ? 1 : 0)
        ; 总开关只影响"以后"的判定：KB.Eligible 每次按都现读 Master，所以立刻生效；
        ; 但已经注册的热键还在（只是会被拦），不用 Reload。
        SettingsGui.Warn.Text := ctl.Value ? "吞键已开：纯吞键键位生效" : "吞键已关：纯吞键键位会让键漏给前台"
    }

    static ToggleSwallowLog(ctl) {
        SwallowLog.Record := ctl.Value ? true : false
        Config.Set("Keyboard", "SwallowLog", ctl.Value ? 1 : 0)
        SettingsGui.Warn.Text := ctl.Value ? "已开启吞键记录" : "已停止记录（已有记录保留）"
    }

    static ClearSwallow(*) {
        if (MsgBox("清空吞键记录？", "设置台", "YesNo Icon?") != "Yes")
            return
        SwallowLog.Clear()
        SettingsGui.FillSwallow()
        SettingsGui.Warn.Text := "吞键记录已清空"
    }

    ; ---------- 页4 模块 ----------
    static FillModules() {
        lv := SettingsGui.ModLV
        if (!lv)
            return
        lv.Delete()
        seen := Map()
        for cls in Modules.Reg {
            nm := Modules.Name(cls)
            seen[nm] := 1
            st := Modules.Report.Has(nm) ? Modules.Report[nm] : "未声明"
            lv.Add("", nm, st, "modules\" nm ".ahk")
        }
        ; 目录里没注册的文件：一眼看出"我明明写了模块为什么不生效"
        dir := A_ScriptDir . "\modules"
        loop files, dir "\*.ahk" {
            nm := RegExReplace(A_LoopFileName, "i)\.ahk$")
            if (seen.Has(nm))
                continue
            lv.Add("", nm, "未加载", "modules\" A_LoopFileName)
        }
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

    ; ---------- 页5 匹配 ----------
    ; 命名空间从"实际绑定"里推：谁用了规则型 app（含 : 或 & 或对象），
    ; 它的模块前缀就是命名空间（peek、explorer…）。这样加模块不用改面板。
    static Ns := Map()        ; ns → 默认规则

    static FillNamespaces() {
        SettingsGui.Ns := Map()
        for b in KB.Items {
            app := b.App
            isRule := IsObject(app) || InStr("" app, ":") || InStr("" app, "&")
            if (!isRule)
                continue
            ns := SettingsGui.ModuleOf(b.Id)
            if (ns = "" || SettingsGui.Ns.Has(ns))
                continue
            SettingsGui.Ns[ns] := IsObject(app) ? KB.AppSig(app) : "" app
        }
        for k, _ in MatchRules.All()
            if (!SettingsGui.Ns.Has(k))
                SettingsGui.Ns[k] := ""
        names := []
        for k, _ in SettingsGui.Ns
            names.Push(k)
        c := SettingsGui.MatchCombo
        if (!c)
            return
        c.Delete()
        c.Add(names)
        if (names.Length)
            c.Value := 1
        SettingsGui.PickNs()
    }

    static PickNs(*) {
        ns := SettingsGui.MatchCombo.Text
        if (ns = "")
            return
        SettingsGui.MatchEdit.Value := MatchRules.Get(ns, SettingsGui.Ns.Has(ns) ? SettingsGui.Ns[ns] : "*")
    }

    static ExplainRule(*) {
        rule := Trim(SettingsGui.MatchEdit.Value)
        id := WindowIdentity.Of("A")
        ; WindowIdentity.Of 返回 Map（不是带属性的对象），取值统一走 AppMatcher.Get(id, field)
        head := Format("当前窗口：{}｜{}｜{}"
            , AppMatcher.Get(id, "name"), AppMatcher.Get(id, "class")
            , AppMatcher.Get(id, "title"))
        body := AppMatcher.Text(rule, id)
        SettingsGui.MatchText.Text := head "`n" body
    }

    static SaveRule(*) {
        ns := SettingsGui.MatchCombo.Text
        rule := Trim(SettingsGui.MatchEdit.Value)
        if (ns = "") {
            SettingsGui.Warn.Text := "先选一个命名空间"
            return
        }
        MatchRules.Set(ns, rule)
        SettingsGui.Warn.Text := "已写入 match.ini：" ns " = " rule "（Reload 后完全生效）"
        Util.Log("设置台：匹配规则 " ns " = " rule)
    }

    ; ---------- 页6 窗口 ----------
    static FillWinState() {
        lv := SettingsGui.WinLV
        if (!lv)
            return
        lv.Delete()
        for r in WinState.List()
            lv.Add("", r.Key, r.Rect, r.Max ? "是" : "", r.Mode, r.When)
    }

    static ClearWinState(*) {
        if (MsgBox("清空所有窗口位置/模式记忆？（下次启动不再恢复）", "设置台", "YesNo Icon?") != "Yes")
            return
        WinState.Clear()
        SettingsGui.FillWinState()
        SettingsGui.Warn.Text := "窗口记忆已清空"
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
