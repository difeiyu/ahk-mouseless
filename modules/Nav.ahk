; ============================================================
; modules/Nav.ahk —— 光标 / 跳词 / 选中
; 键位与原脚本一致，全部全局生效。
; ============================================================

class Nav {
    static Binds := 0

    static Declare() {
        Nav.Binds := KB.Bind("nav", {}, {
            ; 行内：键 / 设置台里显示的名字 / 干什么
            lineStart:     {key: "<#y", desc: "行首",     fn: (*) => Send("{Home}")},
            lineEnd:       {key: "<#o", desc: "行尾",     fn: (*) => Send("{End}")},
            charLeft:      {key: "<#h", desc: "左移一格", fn: (*) => SendInput("{Left}")},
            charRight:     {key: "<#l", desc: "右移一格", fn: (*) => SendInput("{Right}")},
            lineDown:      {key: "<#j", desc: "下移一行", fn: (*) => SendInput("{Down}")},
            lineUp:        {key: "<#k", desc: "上移一行", fn: (*) => SendInput("{Up}")},

            wordLeft:      {key: "<#^h", desc: "跳词：左", fn: (*) => Send("^{Left}")},
            wordRight:     {key: "<#^l", desc: "跳词：右", fn: (*) => Send("^{Right}")},

            ; 选中
            selLeft:       {key: "<#+h", desc: "左选一格", fn: (*) => Send("+{Left}")},
            selRight:      {key: "<#+l", desc: "右选一格", fn: (*) => Send("+{Right}")},
            selDown:       {key: "<#+j", desc: "下选一行", fn: (*) => Send("+{Down}")},
            selUp:         {key: "<#+k", desc: "上选一行", fn: (*) => Send("+{Up}")},
            selLineEnd:    {key: "<#+o", desc: "选到行尾", fn: (*) => Send("+{End}")},
            selLineStart:  {key: "<#+y", desc: "选到行首", fn: (*) => Send("+{Home}")},
        })

    }
}
; v1.7.0：自注册（Core 不再手写 Declare 清单）
Modules.Register(Nav)
