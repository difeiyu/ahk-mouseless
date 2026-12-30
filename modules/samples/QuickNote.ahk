; ============================================================
; modules/samples/QuickNote.ahk —— 示例模块⑤：随手记（GUI）
;
; 解决的问题：想到一句话要记下来，不想切程序、不想找窗口。
; 一个快捷键弹出小窗，打完 Enter 存进 notes\日期.txt，Esc 关掉。
;
; 只用到：KB.Bind / Config / Util / 原生 Gui（lib 不掺和窗口）
;
; 键位：Ctrl+Alt+N 打开速记窗（再按一次 = 关掉）
; 开关：config.ini [Note] Enabled=0   [Note] Dir=notes
; ============================================================

class QuickNote {
    static Binds := 0
    static Gui := 0
    static Edit := 0
    static Status := 0
    static Dir := ""

    static Declare() {
        if (!Config.Bool("Note", "Enabled", 1))
            return
        rel := Config.Get("Note", "Dir", "notes")
        QuickNote.Dir := (InStr(rel, ":") || InStr(rel, "\")) ? rel : Paths.Data(rel)

        QuickNote.Binds := KB.Bind("note", {}, {
            open: {key: "^!n", desc: "打开速记窗", fn: (*) => QuickNote.Toggle()},
        })
    }

    static Toggle(*) {
        if (QuickNote.Gui && DllCall("IsWindowVisible", "Ptr", QuickNote.Gui.Hwnd))
            return QuickNote.Hide()
        QuickNote.Open()
    }

    static Open(*) {
        if (!QuickNote.Gui) {
            g := Gui("+AlwaysOnTop +Resize", "速记 —— Enter 保存 / Esc 关闭")
            g.SetFont("s11", "Microsoft YaHei UI")
            g.MarginX := 10
            g.MarginY := 8
            QuickNote.Edit := g.Add("Edit", "w520 h180 Multi")
            g.SetFont("s9")
            QuickNote.Status := g.Add("Text", "w520 h20", "Enter 保存并关闭 / Esc 关闭")
            btn := g.Add("Button", "Default w120 h28", "保存")
            btn.OnEvent("Click", (*) => QuickNote.Save())
            g.OnEvent("Escape", (*) => QuickNote.Hide())
            g.OnEvent("Close", (*) => QuickNote.Hide())
            QuickNote.Gui := g
        }
        QuickNote.Gui.Show("w544 h250 Center")
        try {
            QuickNote.Edit.Focus()
        }
        ; 多行 Edit 里的 Enter 不会自己走到默认按钮（AHK 的 Gui 不是真的对话框），
        ; 所以给这个窗口单独挂一个 Enter：**只在速记窗是前台时**生效，不影响别处。
        HotIfWinActive("ahk_id " QuickNote.Gui.Hwnd)
        Hotkey("Enter", (*) => QuickNote.Save(), "On")
        HotIfWinActive()
        Util.LogInfo("打开速记窗")
    }

    static Hide(*) {
        if (QuickNote.Gui)
            try QuickNote.Gui.Hide()
        return 1
    }

    static Save(*) {
        txt := ""
        try txt := QuickNote.Edit.Value
        if (Trim(txt) = "") {
            QuickNote.Status.Text := "空内容，什么都没保存"
            return
        }
        try {
            if (!DirExist(QuickNote.Dir))
                DirCreate(QuickNote.Dir)
            f := QuickNote.Dir . "\" . FormatTime(, "yyyy-MM-dd") . ".txt"
            FileAppend("[" FormatTime(, "HH:mm:ss") "] " txt "`n", f, "UTF-8")
            QuickNote.Edit.Value := ""
            QuickNote.Status.Text := "已保存到 " f
            Util.LogInfo("速记已保存：" StrLen(txt) " 字 → " f)
        } catch as err {
            QuickNote.Status.Text := "保存失败：" err.Message
            Util.LogError("速记保存失败：" err.Message)
            return
        }
        QuickNote.Hide()
    }
}
