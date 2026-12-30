; ============================================================
; modules/samples/ClipStash.ahk —— 示例模块③：剪贴板暂存栈
;
; 解决的问题：同一个剪贴板来回覆盖。复制 A、再复制 B，想把 A 拿回来
; 却发现已经没了。这个模块让你把剪贴板"压栈"，需要时再弹出来。
;
; 只用到：KB.Bind / Config / Util / A_Clipboard（没有 lib 内部状态）
;
; 键位：Ctrl+Alt+C 压栈（把当前剪贴板推进去）
;       Ctrl+Alt+V 弹栈（栈顶写回剪贴板）
;       Ctrl+Alt+F10 看栈深
; 开关：config.ini [Clip] Enabled=0   [Clip] Depth=10
; ============================================================

class ClipStash {
    static Binds := 0
    static Stack := []
    static Depth := 10

    static Declare() {
        if (!Config.Bool("Clip", "Enabled", 1))
            return
        ClipStash.Depth := Config.Num("Clip", "Depth", ClipStash.Depth)

        ClipStash.Binds := KB.Bind("clip", {}, {
            push:  {key: "^!c", desc: "剪贴板压栈", fn: (*) => ClipStash.Push()},
            pop:   {key: "^!v", desc: "弹栈到剪贴板", fn: (*) => ClipStash.Pop()},
            clear: {key: "^!F10", desc: "清空剪贴板栈", fn: (*) => ClipStash.Clear()},
        })
    }

    static Push(*) {
        txt := ""
        try {
            txt := A_Clipboard
        } catch {
            txt := ""
        }
        if (txt = "") {
            Util.Tip("剪贴板是空的，没压栈", 900)
            return
        }
        ClipStash.Stack.Push(txt)
        while (ClipStash.Stack.Length > ClipStash.Depth)
            ClipStash.Stack.RemoveAt(1)
        Util.Tip("已压栈（栈深 " ClipStash.Stack.Length "）", 900)
        Util.LogInfo("剪贴板压栈：长度 " StrLen(txt) "，栈深 " ClipStash.Stack.Length)
    }

    static Pop(*) {
        if (!ClipStash.Stack.Length) {
            Util.Tip("栈是空的", 900)
            return
        }
        txt := ClipStash.Stack.Pop()
        try {
            A_Clipboard := txt
            ; 写剪贴板是异步的，等它落地再提示，否则用户 Ctrl+V 可能拿到旧内容
            ClipWait(0.3, 1)
        } catch as err
            Util.LogWarn("写剪贴板失败：" err.Message)
        Util.Tip("已弹栈（剩 " ClipStash.Stack.Length " 条）", 900)
        Util.LogInfo("剪贴板弹栈：长度 " StrLen(txt) "，剩 " ClipStash.Stack.Length)
    }

    static Clear(*) {
        n := ClipStash.Stack.Length
        ClipStash.Stack := []
        Util.Tip("清空剪贴板栈（" n " 条）", 900)
    }
}
