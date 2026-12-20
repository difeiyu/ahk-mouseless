; ============================================================
; lib/Keys.ahk —— 键位层（动作 ID → 键）
;
; 文件：keys.ini，随脚本同目录：
;     [Keys]
;     explorer.next=j
;     nav.lineStart=<#y
;     mouse.click=none        ← none = 停用这个动作
;
; 规则：keys.ini 里没有的动作 → 用模块声明的默认键（= 原键位，一个不变）
;
; 为什么不直接用 IniRead：
;   实测 AHK 的 IniRead 遇到 UTF-8 BOM 开头会认不出 [Keys] 段，静默返回默认值
;   —— 手写 keys.ini 用记事本另存一次就"改键无效"，而且完全没有报错。
;   所以这里自己按行解析，并对 BOM / CRLF / 注释都做容错。
; ============================================================

; 极简 INI 读取器（宽容版）
class IniMap {
    static Read(path, section) {
        out := Map()
        if (!FileExist(path))
            return out

        txt := ""
        try txt := FileRead(path, "UTF-8")
        if (txt = "") {
            try txt := FileRead(path, "CP0")
        }
        txt := StrReplace(txt, Chr(0xFEFF), "")      ; 去掉 BOM

        cur := ""
        for line in StrSplit(txt, "`n", "`r") {
            line := Trim(line)
            if (line = "" || SubStr(line, 1, 1) = ";")
                continue
            if (SubStr(line, 1, 1) = "[" && SubStr(line, -1) = "]") {
                cur := SubStr(line, 2, StrLen(line) - 2)
                continue
            }
            if (StrLower(Trim(cur)) != StrLower(section))
                continue
            p := InStr(line, "=")
            if (!p)
                continue
            out[Trim(SubStr(line, 1, p - 1))] := Trim(SubStr(line, p + 1))
        }
        return out
    }
}

class Keys {
    static File := A_ScriptDir . "\keys.ini"
    static Data := 0           ; 整份 [Keys] 缓存

    static All() {
        if (Keys.Data = 0)
            Keys.Data := IniMap.Read(Keys.File, "Keys")
        return Keys.Data
    }

    static Raw(id) {
        m := Keys.All()
        return m.Has(id) ? m[id] : ""
    }

    ; 有效键名；停用或未配置且没默认值时返回 ""
    static Get(id, def := "") {
        v := Keys.Raw(id)
        if (v = "")
            return def
        if (v = "none")
            return ""
        return v
    }

    static Disabled(id) => (Keys.Raw(id) = "none")

    static Set(id, key) {
        if (!FileExist(Keys.File))
            FileAppend("; 键位覆盖表：动作ID=键，none 表示停用`n[Keys]`n", Keys.File, "UTF-8-RAW")
        IniWrite(key, Keys.File, "Keys", id)
        Keys.Data := 0                    ; 让下次读取重新解析
    }

    static Clear(id) {                    ; 恢复默认 = 删掉这一行
        if (FileExist(Keys.File))
            try IniDelete(Keys.File, "Keys", id)
        Keys.Data := 0
    }

    static Reload() => Keys.Data := 0
}
