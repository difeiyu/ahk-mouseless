; ============================================================
; modules/samples/FocusLog.ahk —— 示例模块④：按窗口累计停留时间
;
; 解决的问题："今天到底在哪个程序上耗了多久？"——只靠感觉说不清。
; 这个模块用**前台变化事件**（不轮询）记账，把秒数写进 focuslog.ini。
;
; 只用到：Events.Bind("focus","*",fn) / Events.Info 字段 / Config / Util
;
; 键位：Ctrl+Alt+F11 立刻把当前统计落盘
; 开关：config.ini [FocusLog] Enabled=0   [FocusLog] MinSeconds=1
; 输出：脚本目录 focuslog.ini，段名 = 进程名，键 = 秒
; ============================================================

class FocusLog {
    static Binds := 0
    static Started := 0                 ; 本段计时起点（TickCount）
    static CurExe := ""                 ; 本段是哪个进程
    static Totals := Map()              ; 进程名 → 累计秒
    static File := ""
    static MinSeconds := 1
    static MyPid := 0

    static Declare() {
        if (!Config.Bool("FocusLog", "Enabled", 1))
            return
        FocusLog.MyPid := DllCall("GetCurrentProcessId", "UInt")
        FocusLog.File := A_ScriptDir . "\focuslog.ini"
        FocusLog.MinSeconds := Config.Num("FocusLog", "MinSeconds", 1)
        FocusLog.Load()

        Events.Bind("focus", "*", FocusLogHook)

        FocusLog.Binds := KB.Bind("focuslog", {}, {
            dump: {key: "^!F11", desc: "窗口停留时间落盘", fn: (*) => FocusLog.Flush()},
        })
    }

    static Track(e) {
        info := Events.Field(e, "info")
        if (!IsObject(info))
            return
        if (p := Events.Field(info, "pid")) {
            if (p = FocusLog.MyPid)          ; 自己的模式条 / 提示条不算
                return
        }
        FocusLog.Close()
        FocusLog.CurExe := Events.Field(info, "name")
        FocusLog.Started := A_TickCount
    }

    ; 结束当前这一段，把秒数累加进去（不到 MinSeconds 的丢弃，避免切窗口噪音）
    static Close(*) {
        if (!FocusLog.CurExe || !FocusLog.Started)
            return 0
        sec := Round((A_TickCount - FocusLog.Started) / 1000)
        FocusLog.Started := 0
        if (sec < FocusLog.MinSeconds)
            return 0
        old := FocusLog.Totals.Has(FocusLog.CurExe) ? FocusLog.Totals[FocusLog.CurExe] : 0
        FocusLog.Totals[FocusLog.CurExe] := old + sec
        ; 每段结束就落一个键：进程被强杀也能留下已有数据（比"退出时统一写"抗摔）
        try IniWrite(old + sec, FocusLog.File, "seconds", FocusLog.CurExe)
        return sec
    }

    static Flush(*) {
        FocusLog.Close()
        try {
            for exe, sec in FocusLog.Totals
                IniWrite(sec, FocusLog.File, "seconds", exe)
        } catch as err
            Util.Log("focuslog 写盘失败：" err.Message)
        Util.Log("窗口停留时间已落盘（" FocusLog.Totals.Count " 个进程）")
    }

    static Load(*) {
        FocusLog.Totals := Map()
        if (!FileExist(FocusLog.File))
            return
        try {
            for exe, sec in IniRead(FocusLog.File, "seconds", "")
                FocusLog.Totals[exe] := sec + 0
        }
    }

    static Total(exe) => FocusLog.Totals.Has(exe) ? FocusLog.Totals[exe] : 0
}

; 顶层具名入口（名字别和 Core 里的 FocusHook 撞车——那一个归 Modes 用）
FocusLogHook(e) => FocusLog.Track(e)
