; ============================================================
; modules/Text.ahk 
;
; 注意：热字串不是热键，不走 KB.Bind —— 下面 Text.Items 这张表本身就是
; 唯一声明点（一行 = 一个触发词的 ID + 触发词 + 正文），改触发词走
; hotstrings.txt 或设置台的"热字串"页，不要动这张表。
; ============================================================

class Text {
    static File := Paths.ConfigFile("hotstrings.txt")

    ; 动作清单：ID、默认触发词、粘贴内容
    static Items := [
        ["text.responsecarefull", ";responsecarefull",
         ";基于证据归因．在给出结论前，先列出2一3个可能的假设，并说明各自需要什么证据来验证。如果信息不足以确认根因，请明确列出缺失的信息项，而非猜测."],
        ["text.becarefull", ";becarefull",
         ";在开始前，如果你认为我对'好'的定义模糊，请先提出澄清问题；回答时说明你的输出在多大程度上符合这些标准."],
        ["text.youya", ";youya",
         ";先查社区共识[如适用]: 对于技术/工具类问题, 先总结社区[GitHub\论坛等]常见方案和公认的优雅实践，再在此基础上补充或调整."],
        ["text.tochinese", ";tochinese",
         ";用合适的中文描述这段英文."],
    ]

    static CondFn := (*) => !Apps.Excluded()   ; 固定对象，别每次新建

    static Declare() {
        over := Text.LoadOverrides()

        HotIf(Text.CondFn)
        try {
            for it in Text.Items {
                id := it[1]
                trig := Text.DefaultTrigger(id)
                enabled := 1
                if (over.Has(id)) {
                    if (over[id][1] != "")
                        trig := over[id][1]
                    enabled := over[id][2]
                }
                if (!enabled)
                    continue
                Hotstring("::" . trig, Text.Make(id), "On")
            }
        } finally {
            HotIf()          ; 清掉条件，别影响后面 KB.Apply 注册热键
        }
    }

    ; ---------- 清单/查询（给 GUI 与自检用） ----------
    static DefaultTrigger(id) {
        for it in Text.Items
            if (it[1] = id)
                return it[2]
        return ""
    }

    static Body(id) {
        for it in Text.Items
            if (it[1] = id)
                return it[3]
        return ""
    }

    static LoadOverrides() {
        out := Map()
        if (!FileExist(Text.File))
            return out
        txt := ""
        try txt := FileRead(Text.File, "UTF-8")
        txt := StrReplace(txt, Chr(0xFEFF), "")      ; 去掉 BOM
        for line in StrSplit(txt, "`n", "`r") {
            line := Trim(line)
            if (line = "" || SubStr(line, 1, 1) = "#")
                continue
            f := StrSplit(line, "|")
            if (f.Length < 2)
                continue
            id := Trim(f[1])
            trig := Trim(f[2])
            en := (f.Length >= 3) ? Trim(f[3]) : "1"
            out[id] := [trig, (en != "0")]
        }
        return out
    }

    ; ---------- 执行 ----------
    static Make(id) => (*) => Text.Fire(id)

    static Fire(id) {
        Stats.Hit(id)
        Util.Paste(Text.Body(id))
    }
}
