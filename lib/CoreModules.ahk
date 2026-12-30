class Modules {
    static Reg := []                  ; 按 include 顺序的类对象
    static Names := Map()             ; 类名 → 1（去重）
    static Report := Map()            ; 类名 → "ok" / "disabled" / "失败：…"

    ; 取"类对象"自己的名字。实测（v2.0.26）：对类对象取 cls.__Class 得到的是
    ; 字符串 "Class"（所有类都一样！），真正的类名在 cls.Prototype.__Class 里。
    ; 踩过：用 __Class 去重 → 8 个模块只注册成功 1 个（全被当成 "Class"），
    ; 然后只有 Nav 声明了，normal 模式怎么都进不去。
    static Name(cls) => cls.Prototype.__Class

    static Register(cls) {
        nm := Modules.Name(cls)
        if (Modules.Names.Has(nm))
            return
        Modules.Names[nm] := 1
        Modules.Reg.Push(cls)
    }

    static Enabled(cls) {
        return Config.Bool("Modules", Modules.Name(cls), 1)
    }

    static DeclareAll() {
        Modules.Report := Map()
        for cls in Modules.Reg {
            nm := Modules.Name(cls)
            if (!Modules.Enabled(cls)) {
                Modules.Report[nm] := "disabled"
                continue
            }
            try {
                cls.Declare()
                Modules.Report[nm] := "ok"
            } catch as e {
                Modules.Report[nm] := "失败：" e.Message
                KB.Warnings.Push("模块 " nm " 声明失败：" e.Message)
                Util.LogError("模块 " nm " 声明失败：" e.Message " @" e.File ":" e.Line)
            }
        }
        return Modules.Report
    }

    ; 一行摘要（日志/自检用）：Nav ok, Vim ok, …
    static Text() {
        out := ""
        for cls in Modules.Reg {
            nm := Modules.Name(cls)
            st := Modules.Report.Has(nm) ? Modules.Report[nm] : "未声明"
            out .= (out = "" ? "" : " / ") nm " " st
        }
        return out
    }
}


