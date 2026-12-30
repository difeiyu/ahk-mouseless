; ============================================================
; modules/samples/AppSwitch.ahk —— 示例模块②：窗口事件驱动的"切回上一个窗口"
;
; 解决的问题：在两个窗口之间来回核对东西，Alt+Tab 的"顺序"靠不住，
; 想要一个"一定回到刚才那个窗口"的键。
;
; 只用到：
;   Events.Bind("focus", "*", fn)   前台变化（真事件，不轮询）
;   Events.Info 里的 name / hwnd    进程名 + 窗口句柄
;   KB.Bind / Config
;
; 键位：Ctrl+Alt+B 切回上一个窗口；Ctrl+Alt+T 切到终端（进程名走 config）
; 开关：config.ini [Switch] Enabled=0
; ============================================================

class AppSwitch {
    static Binds := 0
    static Cur := 0                  ; 当前窗口
    static Prev := 0                 ; 上一个窗口
    static MyPid := 0
    static MaxDepth := 12
    static Stack := []               ; 历史（后进先出），跳过自己进程的窗口

    static Declare() {
        if (!Config.Bool("Switch", "Enabled", 1))
            return
        AppSwitch.MyPid := DllCall("GetCurrentProcessId", "UInt")
        ; 顶层具名函数当回调：静态方法对象带隐含 this，不能直接传（见踩坑清单 #53）
        Events.Bind("focus", "*", SwitchHook)

        AppSwitch.Binds := KB.Bind("switch", {}, {
            back: {key: "^!b", desc: "切回上一个窗口", fn: (*) => AppSwitch.Back()},
            term: {key: "^!t", desc: "切到终端窗口", fn: (*) => AppSwitch.ToExe(
                     Config.Get("Switch", "TermExe", "WindowsTerminal.exe"))},
            list: {key: "^!F9", desc: "把窗口历史打进日志", fn: (*) => AppSwitch.Dump()},
        })
    }

    ; 事件回调（由顶层 SwitchHook 转进来）
    static Track(e) {
        info := Events.Field(e, "info")
        if (!IsObject(info))
            return
        if (p := Events.Field(info, "pid")) {
            if (p = AppSwitch.MyPid)          ; 模式条 / 提示条 / 设置台不算
                return
        }
        h := Events.Field(info, "hwnd")
        if (!h || h = AppSwitch.Cur)
            return
        if (AppSwitch.Cur)
            AppSwitch.Stack.Push(AppSwitch.Cur)
        while (AppSwitch.Stack.Length > AppSwitch.MaxDepth)
            AppSwitch.Stack.RemoveAt(1)
        AppSwitch.Prev := AppSwitch.Cur
        AppSwitch.Cur := h
    }

    static Back(*) {
        h := 0
        while (AppSwitch.Stack.Length) {
            cand := AppSwitch.Stack.Pop()
            if (cand && WinExist("ahk_id " cand)) {
                h := cand
                break
            }
        }
        if (!h) {
            Util.Tip("没有上一个窗口可回", 900)
            return
        }
        AppSwitch.Activate(h)
        Util.LogInfo("切回上一个窗口：" h)
    }

    static ToExe(exe) {
        if (!exe)
            return
        h := WinExist("ahk_exe " exe)
        if (!h) {
            Util.Tip("没找到 " exe, 1000)
            return
        }
        AppSwitch.Activate(h)
        Util.LogInfo("切到 " exe "（hwnd " h "）")
    }

    static Activate(h) {
        try {
            if (WinExist("ahk_id " h) = 0)
                return
            WinActivate("ahk_id " h)
        } catch as err
            Util.LogWarn("激活窗口失败（" h "）：" err.Message)
    }

    static Dump(*) {
        s := "窗口历史（新→旧）："
        i := AppSwitch.Stack.Length
        while (i >= 1) {
            h := AppSwitch.Stack[i]
            s .= "`n  " h "  " (WinExist("ahk_id " h) ? WinGetProcessName("ahk_id " h) : "（已关）")
            i -= 1
        }
        Util.LogInfo(s)
        Util.Tip("窗口历史已写进日志", 1000)
    }
}

; 顶层具名入口（静态方法对象不能直接当回调，见 AHK-v2-踩坑清单 #53）
SwitchHook(e) => AppSwitch.Track(e)
