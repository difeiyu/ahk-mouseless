; ============================================================
; lib/IniText.ahk —— 宽容 INI 文本的行级 upsert/delete
;
; 处理“读入整份文本 → 查询/修改指定 section/key → 整体写回”的文本规则，
; 并提供小的编码读取 helper；不负责缓存或业务默认值。Config/Keys/Stats
; 共用同一份 section/key 识别逻辑，避免 AHK IniRead/IniWrite 编码漂移和
; 多处并行解析实现。
;
; 设计边界：
;   - 保留注释、空行、其他 section 和未知键的相对顺序；
;   - 目标 section 已存在时，新键追加在该 section 末尾；
;   - 同名键按大小写不敏感匹配；更新第一个并丢弃后续重复键；
;   - 输出统一使用输入中的主要换行风格（CRLF/LF），并保证末尾换行。
; ============================================================

class IniText {
    static Eol(text) {
        return InStr(text, "`r`n") ? "`r`n" : "`n"
    }

    ; 项目配置主要为带 BOM 的 UTF-8；保留 CP0 回退以兼容旧 ANSI 文件。
    ; FileRead 遇到 UTF-16 BOM 时会按 BOM 解码。
    static ReadFile(path) {
        if (!FileExist(path))
            return ""
        txt := ""
        try txt := FileRead(path, "UTF-8")
        if (txt = "") {
            try txt := FileRead(path, "CP0")
        }
        return StrReplace(txt, Chr(0xFEFF), "")
    }

    ; 解析一个 section 为 Map。默认保留键名大小写，兼容 Keys 的动作 ID Map；
    ; Config 等 Windows INI 语义调用方可传 lowerKeys=true。
    static ParseSection(text, wantedSection, lowerKeys := false) {
        out := Map()
        targetSection := StrLower(wantedSection)
        currentSection := ""
        text := StrReplace(text, Chr(0xFEFF), "")

        for rawLine in StrSplit(text, "`n") {
            line := Trim(RTrim(rawLine, "`r"))
            sectionName := IniText.SectionName(line)
            if (sectionName != "") {
                currentSection := sectionName
                continue
            }
            if (currentSection != targetSection || line = ""
                || SubStr(line, 1, 1) = ";")
                continue

            p := InStr(line, "=")
            if (!p)
                continue

            rawKey := Trim(SubStr(line, 1, p - 1))
            key := lowerKeys ? StrLower(rawKey) : rawKey
            out[key] := Trim(SubStr(line, p + 1))
        }
        return out
    }

    static Value(text, wantedSection, wantedKey, &found) {
        found := false
        values := IniText.ParseSection(text, wantedSection, true)
        key := StrLower(Trim(wantedKey))
        if (!values.Has(key))
            return ""
        found := true
        return values[key]
    }

    static SectionName(line) {
        t := Trim(line)
        if (SubStr(t, 1, 1) != "[" || SubStr(t, -1) != "]")
            return ""
        return StrLower(Trim(SubStr(t, 2, StrLen(t) - 2), " `t"))
    }

    static KeyName(line) {
        t := Trim(line)
        if (t = "" || SubStr(t, 1, 1) = ";" || SubStr(t, 1, 1) = "[")
            return ""
        p := InStr(t, "=")
        if (!p)
            return ""
        return StrLower(Trim(SubStr(t, 1, p - 1)))
    }

    static Join(lines, eol) {
        s := ""
        for i, line in lines
            s .= (i = 1 ? "" : eol) . line
        return s
    }

    static Finish(s, eol) {
        if (s != "" && SubStr(s, -1) != "`n")
            s .= eol
        return s
    }

    static Upsert(text, section, key, val) {
        eol := IniText.Eol(text)
        lines := (text = "") ? [] : StrSplit(text, "`n")
        targetSection := StrLower(section)
        targetKey := StrLower(key)

        out := []
        inSection := false
        done := false
        sectionSeen := false

        for rawLine in lines {
            line := RTrim(rawLine, "`r")
            sectionName := IniText.SectionName(line)

            if (sectionName != "") {
                if (inSection && !done) {
                    out.Push(key "=" val)
                    done := true
                }

                inSection := (sectionName = targetSection)
                if (inSection)
                    sectionSeen := true
                out.Push(line)
                continue
            }

            if (inSection && IniText.KeyName(line) = targetKey) {
                if (!done) {
                    out.Push(key "=" val)
                    done := true
                }
                continue
            }

            out.Push(line)
        }

        if (!done) {
            if (!sectionSeen) {
                out.Push("[" section "]")
            } else {
                ; 文件末尾换行在 StrSplit 后会形成一个空串；直接追加会在
                ; section 头和第一个键之间留下无意义空行。
                while (out.Length > 0 && Trim(out[out.Length]) = "")
                    out.Pop()
            }
            out.Push(key "=" val)
        }

        return IniText.Finish(IniText.Join(out, eol), eol)
    }

    ; 删除目标键的所有重复行。changed 为 ByRef 输出；未命中时原样返回，
    ; 避免无意义地规范化换行或重写文件。
    static Delete(text, section, key, &changed) {
        changed := false
        if (text = "")
            return text

        eol := IniText.Eol(text)
        lines := StrSplit(text, "`n")
        targetSection := StrLower(section)
        targetKey := StrLower(key)

        out := []
        inSection := false

        for rawLine in lines {
            line := RTrim(rawLine, "`r")
            sectionName := IniText.SectionName(line)

            if (sectionName != "") {
                inSection := (sectionName = targetSection)
                out.Push(line)
                continue
            }

            if (inSection && IniText.KeyName(line) = targetKey) {
                changed := true
                continue
            }

            out.Push(line)
        }

        if (!changed)
            return text
        return IniText.Finish(IniText.Join(out, eol), eol)
    }
}

; 旧调用方（Keys/Stats）使用的路径级读取封装；解析规则统一在 IniText。
class IniMap {
    static ReadText(path) {
        return IniText.ReadFile(path)
    }

    static Read(path, section) {
        return IniText.ParseSection(IniText.ReadFile(path), section)
    }
}
