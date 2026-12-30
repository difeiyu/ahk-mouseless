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
    static ModuleWarn := 0
    static MatchCombo := 0
    static MatchEdit := 0
    static MatchText := 0
    static WinLV := 0
    static WinEnableCtl := 0
    static WinRestoreCtl := 0
    static WinAnyCtl := 0
    static WinWarn := 0
    static WinOptionError := ""
    static GeneralTipsCtl := 0
    static GeneralRememberCtl := 0
    static GeneralWatchCtl := 0
    static GeneralCodeCtl := 0
    static GeneralAnimateCtl := 0
    static GeneralLogCtl := 0
    static GeneralWarn := 0
    static GeneralOptionError := ""

    static Rows := []          ; 与热键表行一一对应（受筛选影响）
    static All := []           ; 全部动作记录
    static Pending := Map()    ; 动作ID -> 键（"" = 恢复默认，"none" = 停用）
    static PendingHs := Map()  ; 热字串ID -> [触发词, 启用]
    static Filter := "全部"
    static FilterCtl := 0
    static Shortcut := A_Startup . "\AutoHotkey64.lnk"

    static Trace(s) {
        ; 调试 trace 是旁路：logs 目录被同名文件占用、权限异常或 Paths 状态损坏时，
        ; 不能让开关探测/时间格式化反向打断设置台的打开和事件处理。
        try {
            if (!FileExist(Paths.Log("gui-debug.flag")))
                return
            Util.WriteTrace("gui-trace.txt", FormatTime("HH:mm:ss") " " s "`n")
        }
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

        tab := g.Add("Tab3", "w900 h500", ["热键", "热字串", "吞键", "模块", "匹配", "窗口", "通用"])
        SettingsGui.Tab := tab
        SettingsGui.Trace("tab")

        ; ===== 页1：热键 =====
        tab.UseTab(1)
        g.Add("Text", "x10 y32 w36 h20", "筛选")
        filterNames := SettingsGui.FilterNames(SettingsGui.All)
        filterIndex := 1
        for i, name in filterNames {
            if (name = SettingsGui.Filter) {
                filterIndex := i
                break
            }
        }
        if (filterNames[filterIndex] != SettingsGui.Filter) {
            SettingsGui.Filter := "全部"
            filterIndex := 1
        }
        filterCtl := g.Add("DropDownList", "x50 y28 w150 h200", filterNames)
        filterCtl.Choose(filterIndex)
        ; 不能用 Bind：实测本版本 Bind 的绑定参数排在调用参数之后，
        ; 首参会被控件对象占掉。这里直接读控件文本当筛选名。
        filterCtl.OnEvent("Change", (ctrl, *) => SettingsGui.FilterHandler(ctrl.Text))
        SettingsGui.FilterCtl := filterCtl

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

        oki := g.Add("Button", "x600 y416 w130 h30", "打开 keys.ini")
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
        bom := g.Add("Button", "x110 y350 w150 h26", "打开 modules 目录")
        bom.OnEvent("Click", (*) => Run(A_ScriptDir . "\modules"))
        bmtog := g.Add("Button", "x270 y350 w150 h26", "启用/停用选中")
        bmtog.OnEvent("Click", (*) => SettingsGui.ToggleSelectedModule())
        g.Add("Text", "x430 y354 w460 h22 cGray"
            , "「未加载」= 文件未被 #Include，或未调用 Modules.Register。")
        g.Add("Text", "x10 y382 w880 h22 cGray"
            , "选中已注册模块后可直接写 [Modules]；启停在 Reload 后生效，未加载文件需先接入主入口。")
        SettingsGui.ModuleWarn := g.Add("Text", "x10 y408 w880 h22 cRed", "")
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
            , "字段：name/exe（进程名）、class、title、path、pid、hwnd；| = 或，& = 与，* 为通配。"
            . "pid/hwnd 使用十进制数字，多个 ID 用 | 分隔。留空或写 default 恢复模块默认规则，保存到 match.ini [Match]。")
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
        bwo.OnEvent("Click", (*) => SettingsGui.OpenWinState())

        we := g.Add("CheckBox", "x450 y354 w130 h22", "启用记忆")
        we.OnEvent("Click", (ctl, *) => SettingsGui.ToggleWinOption(ctl, "Enabled"))
        SettingsGui.WinEnableCtl := we
        wr := g.Add("CheckBox", "x590 y354 w130 h22", "自动恢复")
        wr.OnEvent("Click", (ctl, *) => SettingsGui.ToggleWinOption(ctl, "Restore"))
        SettingsGui.WinRestoreCtl := wr
        wa := g.Add("CheckBox", "x730 y354 w150 h22", "记录所有窗口")
        wa.OnEvent("Click", (ctl, *) => SettingsGui.ToggleWinOption(ctl, "AnyWindow"))
        SettingsGui.WinAnyCtl := wa

        g.Add("Text", "x10 y382 w880 h20 cGray"
            , "按 path|class|title 识别窗口；关闭或退出时落盘，下次出现时恢复位置、大小与模式。")
        SettingsGui.WinWarn := g.Add("Text", "x10 y406 w880 h22 cRed", "")
        SettingsGui.Trace("page6")

        ; ===== 页7：通用 =====
        tab.UseTab(7)
        gt := g.Add("CheckBox", "x10 y48 w260 h22", "显示屏幕操作提示（Tips）")
        gt.OnEvent("Click", (ctl, *) => SettingsGui.ToggleGeneralTips(ctl))
        SettingsGui.GeneralTipsCtl := gt

        gr := g.Add("CheckBox", "x300 y48 w220 h22", "按窗口记住模式（RememberMode）")
        gr.OnEvent("Click", (ctl, *) => SettingsGui.ToggleGeneralRemember(ctl))
        SettingsGui.GeneralRememberCtl := gr

        gw := g.Add("CheckBox", "x560 y48 w280 h22", "配置文件变更自动重载（WatchIni）")
        gw.OnEvent("Click", (ctl, *) => SettingsGui.ToggleGeneralWatch(ctl))
        SettingsGui.GeneralWatchCtl := gw

        gc := g.Add("CheckBox", "x10 y84 w280 h22", "同时监视 lib/modules 源码（WatchCode）")
        gc.OnEvent("Click", (ctl, *) => SettingsGui.ToggleGeneralCode(ctl))
        SettingsGui.GeneralCodeCtl := gc

        g.Add("Text", "x290 y88 w80 h22", "日志级别")
        gl := g.Add("DropDownList", "x372 y84 w130 h120 ReadOnly", ["DEBUG", "INFO", "WARN", "ERROR"])
        gl.OnEvent("Change", (ctl, *) => SettingsGui.ChangeGeneralLogLevel(ctl))
        SettingsGui.GeneralLogCtl := gl

        ga := g.Add("CheckBox", "x520 y88 w350 h22", "模式条滑入/淡出动画（Animate）")
        ga.OnEvent("Click", (ctl, *) => SettingsGui.ToggleGeneralAnimate(ctl))
        SettingsGui.GeneralAnimateCtl := ga

        g.Add("Text", "x10 y126 w880 h40 cGray"
            , "提示、模式记忆、日志级别、WatchIni/WatchCode 文件监视和模式条动画均可立即生效；WatchCode 仅在 WatchIni 开启时监视源码，切换后按当前文件时间建立基线。"
            . "关闭模式记忆会清空本次运行已记录的窗口模式；模式条尺寸、圆角和字体是内置构建期外观，需修改源码后 Reload。")
        SettingsGui.GeneralWarn := g.Add("Text", "x10 y172 w880 h22 cRed", "")
        SettingsGui.Trace("page7")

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
        SettingsGui.SyncGeneralOptions()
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

    ; 即时写 config.ini 时不能让文件监视定时器立刻 Reload：用户可能还有未保存的
    ; 键位/热字串暂存，且模块启停本身要求由用户选择合适时机统一 Reload。
    static CommitConfig(section, key, val) {
        App.WatchPaused := true
        try {
            Config.Set(section, key, val)
        } catch as e {
            App.SyncWatchStamps()
            App.WatchPaused := false
            throw e
        }
        App.SyncWatchStamps()
        App.WatchPaused := false
        return true
    }

    static SaveImmediateConfig(section, key, val) {
        try {
            SettingsGui.CommitConfig(section, key, val)
            return true
        } catch as e {
            Util.LogError("设置台即时配置写入失败：" section "." key "=" val "；" e.Message)
            SettingsGui.Warn.Text := "开关已在本次运行生效，但写入 config.ini 失败；重启后可能恢复旧值。"
            MsgBox("config.ini 写入失败：`n`n" e.Message
                . "`n`n当前运行状态仍会变化，但重启后可能恢复旧设置。"
                , "设置台保存失败", "Icon!")
            return false
        }
    }

    static ToggleSwallow(ctl) {
        SwallowLog.Master := ctl.Value ? true : false
        ok := SettingsGui.SaveImmediateConfig("Keyboard", "Swallow", ctl.Value ? 1 : 0)
        ; 总开关只影响"以后"的判定：KB.Eligible 每次按都现读 Master，所以立刻生效；
        ; 但已经注册的热键还在（只是会被拦），不用 Reload。
        if (ok)
            SettingsGui.Warn.Text := ctl.Value ? "吞键已开：纯吞键键位生效" : "吞键已关：纯吞键键位会让键漏给前台"
    }

    static ToggleSwallowLog(ctl) {
        SwallowLog.Record := ctl.Value ? true : false
        ok := SettingsGui.SaveImmediateConfig("Keyboard", "SwallowLog", ctl.Value ? 1 : 0)
        if (ok)
            SettingsGui.Warn.Text := ctl.Value ? "已开启吞键记录" : "已停止记录（已有记录保留）"
    }

    ; ---------- 页7 通用 ----------
    static CanonicalLogLevel(name) {
        lv := StrUpper(Trim(name))
        if (lv = "WARNING")
            lv := "WARN"
        return Util.LevelRank.Has(lv) ? lv : ""
    }

    static SyncGeneralOptions() {
        if (SettingsGui.GeneralTipsCtl)
            SettingsGui.GeneralTipsCtl.Value := Util.TipsEnabled ? 1 : 0
        if (SettingsGui.GeneralRememberCtl)
            SettingsGui.GeneralRememberCtl.Value := Modes.Remember ? 1 : 0
        if (SettingsGui.GeneralWatchCtl)
            SettingsGui.GeneralWatchCtl.Value := Config.Bool("General", "WatchIni", 1) ? 1 : 0
        if (SettingsGui.GeneralCodeCtl)
            SettingsGui.GeneralCodeCtl.Value := Config.Bool("General", "WatchCode", 1) ? 1 : 0
        if (SettingsGui.GeneralAnimateCtl)
            SettingsGui.GeneralAnimateCtl.Value := ModeBar.Animate ? 1 : 0
        if (SettingsGui.GeneralLogCtl)
            SettingsGui.GeneralLogCtl.Text := Util.LevelName
    }

    static SetGeneralTips(enabled) {
        on := enabled ? true : false
        SettingsGui.CommitConfig("General", "TipsEnabled", on ? 1 : 0)
        Util.TipsEnabled := on
        return on
    }

    static SetGeneralRemember(enabled) {
        on := enabled ? true : false
        SettingsGui.CommitConfig("General", "RememberMode", on ? 1 : 0)
        Modes.Remember := on
        if (!on)
            Modes.Mem.Clear()
        return on
    }

    static SetGeneralWatchIni(enabled) {
        on := enabled ? true : false
        SettingsGui.CommitConfig("General", "WatchIni", on ? 1 : 0)
        App.ApplyWatchIni(on)
        return on
    }

    static SetGeneralWatchCode(enabled) {
        on := enabled ? true : false
        SettingsGui.CommitConfig("General", "WatchCode", on ? 1 : 0)
        App.ApplyWatchCode(on)
        return on
    }

    static SetGeneralAnimate(enabled) {
        on := enabled ? true : false
        SettingsGui.CommitConfig("ModeBar", "Animate", on ? 1 : 0)
        ModeBar.ApplyAnimate(on)
        return on
    }

    static SetGeneralLogLevel(level) {
        lv := SettingsGui.CanonicalLogLevel(level)
        if (lv = "")
            throw Error("非法日志级别：" level)
        SettingsGui.CommitConfig("General", "LogLevel", lv)
        if (!Util.SetLogLevel(lv))
            throw Error("日志级别未被 Util 接受：" lv)
        return lv
    }

    static ApplyGeneralRememberToggle(ctl) {
        SettingsGui.GeneralOptionError := ""
        if (SettingsGui.GeneralWarn)
            SettingsGui.GeneralWarn.Text := ""
        old := Modes.Remember
        target := ctl.Value ? true : false
        try {
            SettingsGui.SetGeneralRemember(target)
        } catch as e {
            ctl.Value := old ? 1 : 0
            SettingsGui.GeneralOptionError := e.Message
            Util.LogError("设置台模式记忆开关写入失败：RememberMode=" (target ? 1 : 0) "；" e.Message)
            if (SettingsGui.GeneralWarn)
                SettingsGui.GeneralWarn.Text := "写入失败，已恢复原设置：" e.Message
            return false
        }
        if (SettingsGui.GeneralWarn) {
            SettingsGui.GeneralWarn.Text := target
                ? "按窗口记住模式已开启，对后续焦点和模式切换生效。"
                : "按窗口记住模式已关闭，并清空本次运行的窗口模式记录。"
        }
        return true
    }

    static ToggleGeneralRemember(ctl) {
        if (SettingsGui.ApplyGeneralRememberToggle(ctl))
            return
        MsgBox("config.ini 写入失败：`n`n" SettingsGui.GeneralOptionError
            . "`n`n请检查权限、磁盘空间或安全软件后重试。", "设置台保存失败", "Icon!")
    }

    static ApplyGeneralWatchToggle(ctl) {
        SettingsGui.GeneralOptionError := ""
        if (SettingsGui.GeneralWarn)
            SettingsGui.GeneralWarn.Text := ""
        old := Config.Bool("General", "WatchIni", 1)
        target := ctl.Value ? true : false
        try {
            SettingsGui.SetGeneralWatchIni(target)
        } catch as e {
            ctl.Value := old ? 1 : 0
            SettingsGui.GeneralOptionError := e.Message
            Util.LogError("设置台文件监视开关写入失败：WatchIni=" (target ? 1 : 0) "；" e.Message)
            if (SettingsGui.GeneralWarn)
                SettingsGui.GeneralWarn.Text := "写入失败，已恢复原设置：" e.Message
            return false
        }
        if (SettingsGui.GeneralWarn) {
            SettingsGui.GeneralWarn.Text := target
                ? "文件自动重载已开启；以当前文件时间建立基线，后续配置或代码变更会触发 Reload。"
                : "文件自动重载已关闭；当前监视定时器和基线已停止，仍可手动 Reload。"
        }
        return true
    }

    static ToggleGeneralWatch(ctl) {
        if (SettingsGui.ApplyGeneralWatchToggle(ctl))
            return
        MsgBox("config.ini 写入失败：`n`n" SettingsGui.GeneralOptionError
            . "`n`n请检查权限、磁盘空间或安全软件后重试。", "设置台保存失败", "Icon!")
    }

    static ApplyGeneralCodeToggle(ctl) {
        SettingsGui.GeneralOptionError := ""
        if (SettingsGui.GeneralWarn)
            SettingsGui.GeneralWarn.Text := ""
        old := Config.Bool("General", "WatchCode", 1)
        target := ctl.Value ? true : false
        try {
            SettingsGui.SetGeneralWatchCode(target)
        } catch as e {
            ctl.Value := old ? 1 : 0
            SettingsGui.GeneralOptionError := e.Message
            Util.LogError("设置台源码监视开关写入失败：WatchCode=" (target ? 1 : 0) "；" e.Message)
            if (SettingsGui.GeneralWarn)
                SettingsGui.GeneralWarn.Text := "写入失败，已恢复原设置：" e.Message
            return false
        }
        if (SettingsGui.GeneralWarn) {
            if (Config.Bool("General", "WatchIni", 1))
                SettingsGui.GeneralWarn.Text := "已立即重建文件监视基线。"
            else
                SettingsGui.GeneralWarn.Text := "已保存；开启 WatchIni 后开始监视源码。"
        }
        return true
    }

    static ToggleGeneralCode(ctl) {
        if (SettingsGui.ApplyGeneralCodeToggle(ctl))
            return
        MsgBox("config.ini 写入失败：`n`n" SettingsGui.GeneralOptionError
            . "`n`n请检查权限、磁盘空间或安全软件后重试。", "设置台保存失败", "Icon!")
    }

    static ApplyGeneralAnimateToggle(ctl) {
        SettingsGui.GeneralOptionError := ""
        if (SettingsGui.GeneralWarn)
            SettingsGui.GeneralWarn.Text := ""
        old := ModeBar.Animate
        target := ctl.Value ? true : false
        try {
            SettingsGui.SetGeneralAnimate(target)
        } catch as e {
            ctl.Value := old ? 1 : 0
            SettingsGui.GeneralOptionError := e.Message
            Util.LogError("设置台模式条动画写入失败：Animate=" (target ? 1 : 0) "；" e.Message)
            if (SettingsGui.GeneralWarn)
                SettingsGui.GeneralWarn.Text := "写入失败，已恢复原设置：" e.Message
            return false
        }
        if (SettingsGui.GeneralWarn) {
            SettingsGui.GeneralWarn.Text := target
                ? "模式条动画已开启；下一次显示或隐藏时使用滑入/淡出。"
                : "模式条动画已关闭；若动画正在播放，会立即收敛到终态。尺寸、圆角和字体仍需改源码后 Reload。"
        }
        return true
    }

    static ToggleGeneralAnimate(ctl) {
        if (SettingsGui.ApplyGeneralAnimateToggle(ctl))
            return
        MsgBox("config.ini 写入失败：`n`n" SettingsGui.GeneralOptionError
            . "`n`n请检查权限、磁盘空间或安全软件后重试。", "设置台保存失败", "Icon!")
    }

    static ApplyGeneralTipsToggle(ctl) {
        SettingsGui.GeneralOptionError := ""
        if (SettingsGui.GeneralWarn)
            SettingsGui.GeneralWarn.Text := ""
        old := Util.TipsEnabled
        target := ctl.Value ? true : false
        try {
            SettingsGui.SetGeneralTips(target)
        } catch as e {
            ctl.Value := old ? 1 : 0
            SettingsGui.GeneralOptionError := e.Message
            Util.LogError("设置台提示开关写入失败：TipsEnabled=" (target ? 1 : 0) "；" e.Message)
            if (SettingsGui.GeneralWarn)
                SettingsGui.GeneralWarn.Text := "写入失败，已恢复原设置：" e.Message
            return false
        }
        if (SettingsGui.GeneralWarn)
            SettingsGui.GeneralWarn.Text := target ? "屏幕操作提示已开启。" : "屏幕操作提示已关闭；错误和日志仍保留。"
        return true
    }

    static ToggleGeneralTips(ctl) {
        if (SettingsGui.ApplyGeneralTipsToggle(ctl))
            return
        MsgBox("config.ini 写入失败：`n`n" SettingsGui.GeneralOptionError
            . "`n`n请检查权限、磁盘空间或安全软件后重试。", "设置台保存失败", "Icon!")
    }

    static ApplyGeneralLogLevelChange(ctl) {
        SettingsGui.GeneralOptionError := ""
        if (SettingsGui.GeneralWarn)
            SettingsGui.GeneralWarn.Text := ""
        old := Util.LevelName
        target := SettingsGui.CanonicalLogLevel(ctl.Text)
        if (target = "") {
            raw := ctl.Text
            ctl.Text := old
            SettingsGui.GeneralOptionError := "非法日志级别：" raw
            if (SettingsGui.GeneralWarn)
                SettingsGui.GeneralWarn.Text := "非法日志级别，已恢复为 " old
            return false
        }
        try {
            SettingsGui.SetGeneralLogLevel(target)
        } catch as e {
            ctl.Text := old
            SettingsGui.GeneralOptionError := e.Message
            Util.LogError("设置台日志级别写入失败：LogLevel=" target "；" e.Message)
            if (SettingsGui.GeneralWarn)
                SettingsGui.GeneralWarn.Text := "写入失败，已恢复原级别：" e.Message
            return false
        }
        if (SettingsGui.GeneralWarn)
            SettingsGui.GeneralWarn.Text := "日志级别已切换为 " target "，立即生效。"
        return true
    }

    static ChangeGeneralLogLevel(ctl) {
        if (SettingsGui.ApplyGeneralLogLevelChange(ctl))
            return
        MsgBox("config.ini 写入失败：`n`n" SettingsGui.GeneralOptionError
            . "`n`n请检查权限、磁盘空间或安全软件后重试。", "设置台保存失败", "Icon!")
    }

    static ClearSwallow(*) {
        if (MsgBox("清空吞键记录？", "设置台", "YesNo Icon?") != "Yes")
            return
        try {
            SwallowLog.Clear()
        } catch as e {
            Util.LogError("设置台清空吞键记录失败：" e.Message)
            SettingsGui.Warn.Text := "清空吞键记录失败，详见弹窗和日志。"
            MsgBox("swallow.ini 写入失败：`n`n" e.Message
                . "`n`n记录仍保留，请检查文件权限、磁盘空间或安全软件后重试。"
                , "设置台保存失败", "Icon!")
            SettingsGui.FillSwallow()
            return
        }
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
            if (!Config.Bool("Modules", nm, 1))
                st := "已停用（Reload 生效）"
            else if (st = "disabled")
                st := "启用待 Reload"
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

    static ValidModuleName(name) {
        return RegExMatch("" name, "^[A-Za-z_][A-Za-z0-9_]*$") > 0
    }

    static SetModuleEnabled(name, enabled) {
        if (!SettingsGui.ValidModuleName(name))
            throw Error("非法模块名：" name)
        return SettingsGui.CommitConfig("Modules", name, enabled ? 1 : 0)
    }

    static ToggleSelectedModule(*) {
        lv := SettingsGui.ModLV
        if (!lv)
            return
        if (SettingsGui.ModuleWarn)
            SettingsGui.ModuleWarn.Text := ""

        row := lv.GetNext(0, "S")
        if (!row) {
            if (SettingsGui.ModuleWarn)
                SettingsGui.ModuleWarn.Text := "请先在列表中选择一个已注册模块。"
            return
        }

        name := lv.GetText(row, 1)
        if (!Modules.Names.Has(name)) {
            if (SettingsGui.ModuleWarn)
                SettingsGui.ModuleWarn.Text := "「" name "」尚未注册；仅写 [Modules] 不会加载它，请先接入主入口。"
            return
        }

        target := !Config.Bool("Modules", name, 1)
        try {
            SettingsGui.SetModuleEnabled(name, target)
        } catch as e {
            Util.LogError("设置台模块启停写入失败：" name "=" (target ? 1 : 0) "；" e.Message)
            if (SettingsGui.ModuleWarn)
                SettingsGui.ModuleWarn.Text := "写入失败：" e.Message
            MsgBox("无法保存模块启停状态：`n`n" e.Message
                . "`n`n请检查 config.ini 权限、磁盘空间或安全软件后重试。", "设置台", "Icon!")
            return
        }

        SettingsGui.FillModules()
        if (SettingsGui.ModuleWarn) {
            SettingsGui.ModuleWarn.Text := (target ? "已启用 " : "已停用 ") . name
                . "；保存到 config.ini，Reload 后生效。"
        }
    }

    static FillList() {
        lv := SettingsGui.LV
        if (!lv)
            return
        lv.Delete()
        SettingsGui.Rows := []
        for b in SettingsGui.All {
            if (!SettingsGui.FilterMatches(b.Id, SettingsGui.Filter))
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
        try {
            validated := MatchRules.ValidateEntry(ns, rule)
            ns := validated[1]
            rule := validated[2]
        } catch as ve {
            Util.LogWarn("设置台匹配规则格式无效：" ve.Message)
            SettingsGui.Warn.Text := "规则格式无效，未写入 match.ini。"
            MsgBox("匹配规则格式无效：`n`n" ve.Message
                . "`n`n请保持为单行表达式；字段内多个候选使用 |，条件之间使用 &。"
                , "规则格式无效", "Icon!")
            return
        }
        try {
            MatchRules.Set(ns, rule)
        } catch as e {
            Util.LogError("设置台匹配规则写入失败：" ns " = " rule "；" e.Message)
            SettingsGui.Warn.Text := "规则保存失败，未 Reload；详见弹窗和日志。"
            MsgBox("match.ini 写入失败：`n`n" e.Message
                . "`n`n设置窗口保留，请检查文件权限、磁盘空间或安全软件后重试。"
                , "设置台保存失败", "Icon!")
            return
        }
        SettingsGui.Warn.Text := "已写入 match.ini：" ns " = " rule "（Reload 后完全生效）"
        Util.LogInfo("设置台：匹配规则 " ns " = " rule)
    }

    ; ---------- 页6 窗口 ----------
    static SyncWinOptions() {
        WinState.Init()
        if (SettingsGui.WinEnableCtl)
            SettingsGui.WinEnableCtl.Value := WinState.Enabled ? 1 : 0
        if (SettingsGui.WinRestoreCtl)
            SettingsGui.WinRestoreCtl.Value := WinState.RestoreOn ? 1 : 0
        if (SettingsGui.WinAnyCtl)
            SettingsGui.WinAnyCtl.Value := WinState.AnyWindow ? 1 : 0
    }

    static WinOptionValue(key) {
        WinState.Init()
        if (key = "Enabled")
            return WinState.Enabled
        if (key = "Restore")
            return WinState.RestoreOn
        if (key = "AnyWindow")
            return WinState.AnyWindow
        throw Error("未知 WinState 设置项：" key)
    }

    ; 先原子写 config.ini，成功后才更新本进程运行时字段；失败由调用方回滚控件。
    static SetWinOption(key, enabled) {
        on := enabled ? true : false
        SettingsGui.CommitConfig("WinState", key, on ? 1 : 0)
        WinState.Init()
        if (key = "Enabled")
            WinState.Enabled := on
        else if (key = "Restore")
            WinState.RestoreOn := on
        else if (key = "AnyWindow")
            WinState.AnyWindow := on
        else
            throw Error("未知 WinState 设置项：" key)
        return on
    }

    static ApplyWinOptionToggle(ctl, key) {
        SettingsGui.WinOptionError := ""
        if (SettingsGui.WinWarn)
            SettingsGui.WinWarn.Text := ""
        old := SettingsGui.WinOptionValue(key)
        target := ctl.Value ? true : false
        try {
            SettingsGui.SetWinOption(key, target)
        } catch as e {
            ctl.Value := old ? 1 : 0
            SettingsGui.WinOptionError := e.Message
            Util.LogError("设置台窗口选项写入失败：" key "=" (target ? 1 : 0) "；" e.Message)
            if (SettingsGui.WinWarn)
                SettingsGui.WinWarn.Text := "写入失败，已恢复原设置：" e.Message
            return false
        }

        ; Enabled 从 0 切回 1 时，启动期 Wire() 可能因旧值为 false 而未注册事件。
        ; Wire 自身幂等；若接线失败则保留已保存配置并提示 Reload，不回滚用户选择。
        if (key = "Enabled" && target && !WinState.Wired) {
            try {
                WinState.Wire()
            } catch as e {
                Util.LogWarn("设置台启用 WinState 后动态接线失败，需 Reload：" e.Message)
                if (SettingsGui.WinWarn)
                    SettingsGui.WinWarn.Text := "已保存；事件接线未完成，Reload 后完全生效。"
                return true
            }
        }

        if (SettingsGui.WinWarn) {
            if (key = "Enabled" && !target)
                SettingsGui.WinWarn.Text := "窗口记忆已停用；当前事件订阅保留，但不会快照、恢复或落盘。"
            else if (key = "Enabled")
                SettingsGui.WinWarn.Text := "窗口记忆已启用并即时生效。"
            else if (key = "Restore")
                SettingsGui.WinWarn.Text := target ? "自动恢复已开启，对后续新聚焦窗口生效。" : "已改为只记录位置，不自动恢复。"
            else
                SettingsGui.WinWarn.Text := target ? "已改为记录所有窗口，对后续快照生效。" : "已恢复为只记录进入过模式或有历史记录的窗口。"
        }
        return true
    }

    static ToggleWinOption(ctl, key) {
        if (SettingsGui.ApplyWinOptionToggle(ctl, key))
            return
        MsgBox("config.ini 写入失败：`n`n" SettingsGui.WinOptionError
            . "`n`n请检查权限、磁盘空间或安全软件后重试。", "设置台保存失败", "Icon!")
    }

    static FillWinState() {
        SettingsGui.SyncWinOptions()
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
        try {
            WinState.Clear()
        } catch as e {
            Util.LogError("设置台清空窗口记忆失败：" e.Message)
            if (SettingsGui.WinWarn)
                SettingsGui.WinWarn.Text := "清空窗口记忆失败，详见弹窗和日志。"
            MsgBox("winstate.ini 写入失败：`n`n" e.Message
                . "`n`n记录仍保留，请检查文件权限、磁盘空间或安全软件后重试。"
                , "设置台保存失败", "Icon!")
            SettingsGui.FillWinState()
            return
        }
        SettingsGui.FillWinState()
        if (SettingsGui.WinWarn)
            SettingsGui.WinWarn.Text := "窗口记忆已清空。"
    }

    static OpenWinState(*) {
        try {
            WinState.EnsureFile()
        } catch as e {
            Util.LogError("设置台创建 winstate.ini 失败：" e.Message)
            if (SettingsGui.WinWarn)
                SettingsGui.WinWarn.Text := "winstate.ini 尚不存在且创建失败，详见弹窗和日志。"
            MsgBox("无法创建 winstate.ini：`n`n" e.Message
                . "`n`n请检查目录权限、磁盘空间或安全软件后重试。", "设置台", "Icon!")
            return
        }
        Run('notepad.exe "' WinState.File '"')
    }

    static ModuleOf(id) {
        p := InStr(id, ".")
        return (p ? SubStr(id, 1, p - 1) : id)
    }

    ; 筛选项直接来自动作 ID 的第一段命名空间，避免新增/删除模块后还要改 GUI。
    ; 保留首次出现顺序：KB.Items 的顺序本身就是模块声明顺序，比字典序更贴近源码。
    static FilterNames(items) {
        names := ["全部"]
        seen := Map("全部", 1)
        for b in items {
            ns := SettingsGui.ModuleOf(b.Id)
            if (ns = "" || seen.Has(ns))
                continue
            seen[ns] := 1
            names.Push(ns)
        }
        return names
    }

    static FilterMatches(id, filter) {
        if (filter = "" || filter = "全部")
            return true
        return SettingsGui.ModuleOf(id) = filter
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
        ; 空字符串是 Keys.Apply 的“删除已保存覆盖”标记；不能 Map.Delete(id)：
        ; 那只会撤销本次未保存的暂存，若 keys.ini 已有自定义值，保存后仍不会恢复默认。
        SettingsGui.Pending[id] := ""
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

    static ValidHotstringTrigger(trig) {
        return trig != ""
            && !InStr(trig, "|")
            && !InStr(trig, "`r")
            && !InStr(trig, "`n")
    }

    ; 当前默认值、磁盘覆盖和未保存暂存合并后的启用行；与 FillHotstrings/Declare 同口径。
    static EffectiveHotstrings() {
        over := Text.LoadOverrides()
        rows := []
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
            if (en && trig != "")
                rows.Push({Id: id, Trig: trig})
        }
        return rows
    }

    static HotstringErrors() {
        errors := []
        seen := Map()
        for row in SettingsGui.EffectiveHotstrings() {
            if (!SettingsGui.ValidHotstringTrigger(row.Trig)) {
                errors.Push("· " row.Id " 的触发词为空或包含 |/换行，无法写入三列文本格式")
                continue
            }
            key := StrLower(row.Trig)
            if (seen.Has(key))
                errors.Push("· 触发词“" row.Trig "”同时被 " seen[key] " 和 " row.Id " 启用，AHK 注册时只会保留其中一个")
            else
                seen[key] := row.Id
        }
        return errors
    }

    static StageHotstring(*) {
        id := SettingsGui.HsComboCtl.Text
        trig := Trim(SettingsGui.HsTrig.Value)
        if (id = "" || trig = "") {
            SettingsGui.Warn.Text := "触发词不能为空"
            return
        }
        if (!SettingsGui.ValidHotstringTrigger(trig)) {
            SettingsGui.Warn.Text := "触发词不能包含竖线 | 或换行（它们是 hotstrings.txt 的格式分隔符）"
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

        if (SettingsGui.PendingHs.Count) {
            hsBad := SettingsGui.HotstringErrors()
            if (hsBad.Length) {
                hsMsg := "热字串配置仍有格式或重复触发词问题，先改掉再保存：`n`n"
                for m in hsBad
                    hsMsg .= m "`n"
                MsgBox(hsMsg, "设置台", "Icon!")
                return
            }
        }

        pendingFiles := []
        if (SettingsGui.Pending.Count)
            pendingFiles.Push(Keys.File)
        if (SettingsGui.PendingHs.Count)
            pendingFiles.Push(Text.File)

        ; 保存期间暂停文件监视，最终文件状态确定后再同步时间戳，避免失败回滚或
        ; 成功保存都触发一次额外自动 Reload。
        App.WatchPaused := true
        result := {Ok: true, Error: "", RollbackError: "", BackupDir: ""}
        if (pendingFiles.Length)
            result := SettingsStore.Run(pendingFiles, (*) => SettingsGui.WritePendingFiles())

        if (!result.Ok) {
            Keys.Data := 0
            App.SyncWatchStamps()
            App.WatchPaused := false

            detail := "错误：" result.Error
            if (result.RollbackError != "") {
                detail .= "`n`n自动回滚也失败：" result.RollbackError
                detail .= "`n备份目录：" result.BackupDir
                detail .= "`n请打开该目录查看 RECOVERY.txt；manifest.ini 记录每个备份对应的原始文件。"
                Util.LogError("设置台保存失败且回滚失败：" result.Error
                    . "；回滚错误：" result.RollbackError
                    . "；备份：" result.BackupDir)
            } else {
                detail .= "`n`n已恢复保存前的键位/热字串文件，设置窗口保留。请检查文件权限、磁盘空间或安全软件后重试。"
                Util.LogError("设置台保存失败，已回滚：" result.Error)
            }

            SettingsGui.Warn.Text := "保存失败，未 Reload；详见弹窗和日志。"
            MsgBox(detail, "设置台保存失败", "Icon!")
            return
        }

        Keys.Data := 0

        ; Stats 是运行统计而非键位/热字串生效条件；写失败时保留 Dirty 供定时器重试，
        ; 不阻断已成功的配置保存与 Reload。
        statsWarning := ""
        try {
            Stats.Save()
        } catch as e {
            statsWarning := e.Message
            Util.LogWarn("设置台保存后的统计写入失败（不影响键位/热字串生效）：" e.Message)
        }

        Util.LogInfo("设置台保存：键位 " SettingsGui.Pending.Count " 条，热字串 " SettingsGui.PendingHs.Count " 条")
        App.SyncWatchStamps()
        App.WatchPaused := false
        SettingsGui.OnClose()
        Reload
    }

    ; 实际修改关键配置文件；由 SettingsStore.Run 包裹备份/回滚。
    static WritePendingFiles() {
        if (SettingsGui.Pending.Count)
            Keys.Apply(SettingsGui.Pending)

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
            SettingsStore.WriteTextAtomic(Text.File, txt, "UTF-8")
        }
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

    static OpenKeys(*) {
        Keys.EnsureFile()
        Run('notepad.exe "' Keys.File '"')
    }
}
