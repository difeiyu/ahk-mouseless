; ============================================================
; modules/WtMark.ahk —— normal / visual ↔ Windows Terminal 的 mark 模式联动
;
; 需求（用户口径）：在 Windows Terminal 里按 Ctrl+[ 进 normal 时，
; 顺手给 WT 发一个 Ctrl+Shift+M，让它的 mark mode（键盘选区）也亮起来，
; 这样 normal 的移动/选区才真的落在 WT 的选区上；退出 vim 层时再发一次关掉。
;
; v1.6.1 修的两个 bug：
;   1) normal → visual 时 mark 模式被关掉了。原因：钩子挂在 "normal" 的
;      Leave 上，而 visual 是从 normal 出去的，`Modes.To` 一定会先派发
;      normal.leave（ctx.to = "visual"）。于是 V 一按，mark 就关了，
;      后面 Shift+Home/End 在普通终端里不选区 → y 复制不到东西。
;      改法：钩子挂 On("*").Enter，只看 ctx.to——只要目标模式是
;      normal 或 visual 就算"要 mark"，normal↔visual 之间不动它。
;   2) 切窗口退出模式时，前台已经不是 WT 了，这时再发 ^+M 会打进别人窗口。
;      改法：先比 WinExist("A") 与当初武装的 hwnd，不是 WT 就只记 Stale，
;      等下次 WT 拿到焦点时（Events.Bind("focus", …)）再补一次关闭。
;
; 关闭：config.ini  [Vim] MarkMode=0
; 换程序 / 换键：[Vim] MarkModeExe=WindowsTerminal.exe  MarkModeKey=^+M
; ============================================================

class WtMark {
    static Armed := false          ; WT 的 mark 模式是否由我们打开着（幂等用）
    static Hwnd := 0               ; 武装时那个 WT 窗口
    static Stale := false          ; mark 还开着，但我们已经切走、没机会关
    static Enabled := true
    static Exe := "WindowsTerminal.exe"
    static Key := "^+M"            ; WT 默认 toggleMarkMode = Ctrl+Shift+M

    static Declare() {
        WtMark.Enabled := Config.Bool("Vim", "MarkMode", 1)
        if (!WtMark.Enabled)
            return
        WtMark.Exe := Config.Get("Vim", "MarkModeExe", WtMark.Exe)
        WtMark.Key := Config.Get("Vim", "MarkModeKey", WtMark.Key)

        ; 只看"切换之后是什么模式"，normal 与 visual 都算要 mark
        Modes.On("*").Enter((c) => WtMark.Sync(c))
        ; 切走时没能关掉的，回到那个 WT 窗口再收尾
        Events.Bind("focus", WtMark.Exe, (e) => WtMark.OnFocus(e))
        ; 正常退出 / 重载脚本时把 mark 还回去，别留给下一个进程去猜
        OnExit(WtMark.Shutdown)
    }

    ; 退出钩子：mark 还开着、WT 还在前台就关掉。
    ; 注意 Stop-Process/崩溃走不到这里，那种情况 mark 会留在 WT 里（已知限制）。
    static Shutdown(*) {
        if (WtMark.Armed && WtMark.Hwnd && WinExist("A") = WtMark.Hwnd) {
            WtMark.Armed := false
            Util.SendEx(WtMark.Key)
        }
        return 0
    }

    static Wanted(mode) => (mode = "normal" || mode = "visual")

    ; 每次模式切换都会走到这里（ctx.to 是切换后的模式）
    static Sync(c) {
        if (WtMark.Wanted(c.to) && c.name = WtMark.Exe) {
            if (WtMark.Armed)                 ; 已经开着（normal ↔ visual 之间不动它）
                return
            WtMark.Armed := true
            WtMark.Hwnd := c.hwnd
            WtMark.Stale := false
            ; A1：SendEx + 120ms 等待不在模式切换同步段里做，走异步槽补发
            Async.Post(() => WtMark.ToggleMark(true), "wtmark")
            return
        }
        if (!WtMark.Armed)
            return
        if (WinExist("A") = WtMark.Hwnd) {    ; WT 还在前台 → 直接关
            WtMark.Armed := false
            WtMark.Stale := false
            Async.Post(() => WtMark.ToggleMark(false), "wtmark")
            Util.Log("关闭 " WtMark.Exe " 的 mark 模式（" WtMark.Key "）")
        } else {                              ; 已经切走了，别把 ^+M 打进别人窗口
            WtMark.Stale := true
            Util.Log("已离开 " WtMark.Exe "，mark 模式等回到该窗口时再关")
        }
    }

    ; 异步补发 mark 模式开/关。open=true 为点亮，false 为熄灭。
    static ToggleMark(open) {
        Util.SendEx(WtMark.Key)
        Sleep(120)                            ; 等 WT 把 mark 模式点亮再往下走
        if (open)
            Util.Log("打开 " WtMark.Exe " 的 mark 模式（" WtMark.Key "）")
    }

    ; WT 重新拿到焦点：上一次没关掉的 mark 现在补关
    static OnFocus(e) {
        if (!WtMark.Stale || !WtMark.Armed)
            return
        if (WtMark.Wanted(Modes.Current))
            return
        if (WtMark.Hwnd && Modes.Field(e, "hwnd") && Modes.Field(e, "hwnd") != WtMark.Hwnd)
            return
        WtMark.Armed := false
        WtMark.Stale := false
        Util.SendEx(WtMark.Key)
        Util.Log("回到 " WtMark.Exe "，补关 mark 模式（" WtMark.Key "）")
    }

    ; 供 Vim 的 y / x / Y 调用：当前前台就是被武装的 WT 时，
    ; 用 mark 模式自己的 **Enter = 复制选区**（Ctrl+C 在 mark 模式里只会把
    ; 剪贴板写成空串，这就是"WT 里 y 复制不出东西"的直接原因）。
    ; 复制完 Enter 会顺手退出 mark 模式，所以这里再补一次 ^+M 把光标还给 normal。
    ; 返回 true = 已经处理完，调用方别再发 ^c。
    static Copy() {
        if (!WtMark.Armed || !WtMark.Hwnd)
            return false
        if (WinExist("A") != WtMark.Hwnd)
            return false
        Send("{Enter}")
        Sleep(70)
        Util.SendEx(WtMark.Key)
        Util.Log("WT mark 模式：Enter 复制选区，并重新点亮 mark")
        return true
    }
}
; v1.7.0：自注册（Core 不再手写 Declare 清单）
Modules.Register(WtMark)
