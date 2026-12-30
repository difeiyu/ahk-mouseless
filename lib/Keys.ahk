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
;   写入也不使用 IniWrite/IniDelete：统一经 IniText 行级修改和
;   SettingsStore 原子替换，避免 UTF-16 转换、注释丢失和批量多次落盘。
; ============================================================

class Keys {
    static File := Paths.Ini("keys")
    static Data := 0           ; 整份 [Keys] 缓存
    static LastError := ""

    static HeaderText() {
        return "; 键位覆盖表：动作ID=键，none 表示停用`n[Keys]`n"
    }

    static ReadText() {
        return IniText.ReadFile(Keys.File)
    }

    ; 缺失时创建带说明的文件头；已存在则原样保留。
    static EnsureFile() {
        if (FileExist(Keys.File))
            return false
        SettingsStore.WriteTextAtomic(Keys.File, Keys.HeaderText(), "UTF-8-RAW")
        Keys.LastError := ""
        Keys.Data := 0
        return true
    }

    static Commit(txt, action := "写入") {
        try {
            SettingsStore.WriteTextAtomic(Keys.File, txt, "UTF-8-RAW")
        } catch as e {
            Keys.LastError := e.Message
            throw Error("keys.ini " action "失败：" e.Message)
        }
        Keys.LastError := ""
        Keys.Data := 0                    ; 让下次读取重新解析
    }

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

    static ValidateId(id) {
        id := Trim("" id)
        if (id = "")
            throw Error("动作 ID 不能为空")
        if (InStr(id, "`r") || InStr(id, "`n"))
            throw Error("动作 ID 不能包含换行")
        if (InStr(id, "="))
            throw Error("动作 ID 不能包含等号 =（它是 keys.ini 的键值分隔符）")
        return id
    }

    static ValidateKey(key) {
        key := Trim("" key)
        if (InStr(key, "`r") || InStr(key, "`n"))
            throw Error("键位表达式必须写在同一行，不能包含换行")
        return key
    }

    static Set(id, key) {
        id := Keys.ValidateId(id)
        key := Keys.ValidateKey(key)
        Keys.EnsureFile()
        txt := Keys.ReadText()
        Keys.Commit(IniText.Upsert(txt, "Keys", id, key), "写入 " id)
    }

    static Clear(id) {                    ; 恢复默认 = 删掉这一行
        id := Keys.ValidateId(id)
        if (!FileExist(Keys.File)) {
            Keys.Data := 0
            return false
        }
        txt := Keys.ReadText()
        changed := false
        next := IniText.Delete(txt, "Keys", id, &changed)
        if (changed)
            Keys.Commit(next, "删除 " id)
        else
            Keys.Data := 0
        return changed
    }

    ; 设置台批量保存：整份文本只做一次原子替换。changes 为 id => 键，
    ; 空字符串表示删除该覆盖项。
    static Apply(changes) {
        if (!changes || changes.Count = 0)
            return 0

        ; 先完成全部输入校验和 trim，避免处理到后半段才抛错；此时尚未建文件或写盘。
        normalized := Map()
        for rawId, rawKey in changes {
            id := Keys.ValidateId(rawId)
            key := (rawKey = "") ? "" : Keys.ValidateKey(rawKey)
            normalized[id] := key
        }

        Keys.EnsureFile()
        txt := Keys.ReadText()
        n := 0
        for id, key in normalized {
            if (key = "") {
                changed := false
                txt := IniText.Delete(txt, "Keys", id, &changed)
                if (changed)
                    n += 1
            } else {
                txt := IniText.Upsert(txt, "Keys", id, key)
                n += 1
            }
        }
        Keys.Commit(txt, "批量保存")
        return n
    }

    static Reload() => Keys.Data := 0
}
