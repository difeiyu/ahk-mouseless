; ============================================================
; lib/KeyGuard.ahk —— v1.4.5：鼠标模式的"最低层吞键"
;
; 要解决的问题（用户实测）：
;   鼠标模式里连续按住/连按移动键、滚轮键时，前台程序偶尔会收到原始字母
;   （"按住 j k，会有 j k 原样打出来"）。
;
; 为什么 AHK 热键挡不住：
;   吞键靠的是 AHK 的热键钩子。钩子只是"截下来再说"，一旦钩子这一跳出了岔
;   （回调线程忙、热键线程被占、自动重复的事件在钩子处理完之前就排队进了
;   目标窗口……），字母就已经落到前台程序里了，事后没法回收。
;   neo-mousekeys 不用热键做这件事：它自己装一个 WH_KEYBOARD_LL，
;   在**系统分发之前**就把该吞的键扔掉。这里照它做。
;
; 分工（重要）：
;   · Block 集合（纯吞键：移动 / 滚轮 / 没用到的字母）→ 按下就 return 1，
;     连自动重复一起吞；这些键不再触发任何 AHK 热键（本来也只需要"被按住"
;     这个状态，位移由 Tick 轮询本类的 IsDown() 得到）。
;   · Watch 集合（要回调的键：Space / f / g / Esc…）→ 首次按下放行，让 AHK
;     热键照常工作；**自动重复（同一个键第二次及以后的 down）直接吞掉**，
;     这样"按住 f 变成连击、按住 Space 乱拖"之类也一起治了。
;   · 注入的键（我们自己 Send 的、其它自动化工具的）一律放行，不记账。
;
; 用法：
;   KeyGuard.Start(blockKeys, watchKeys)   ; 进鼠标模式
;   KeyGuard.Stop()                        ; 退出鼠标模式 / 退出脚本
;   KeyGuard.IsDown(vk)                    ; Tick 里当物理键状态用
; ============================================================

class KeyGuard {
    static Active := false
    static Hook := 0
    static Cb := 0
    static CbBind := 0             ; 注意：必须留着这个绑定对象，见 Start() 里的坑
    static Down := Map()          ; vk → 1（物理按下集，只记非注入的）
    static VkNames := Map()       ; vk → 键名（DownNames() 用，登记名单时顺手记下）
    static Block := Map()         ; vk → 1  完全吞掉
    static Watch := Map()         ; vk → 1  只吞重复
    static Installed := false
    static Blocked := 0           ; 记账：一共吞了多少个键（排查用）
    ; v1.8.8（B2）：**陷阱键**。这个键（鼠标模式的 Esc）在钩子层直接吞掉，
    ; 再由 Tick 轮询 TakeTrap() 派发动作 —— 不去问 AHK 的热键层。
    ; 原因见 Proc 里的注释：热键层"这个键该不该被接管"是**按条件现算**的，
    ; 只要有一刻算不对（模式状态、线程时序、合并热键），键就原样漏给前台，
    ; 于是 Esc=关闭的窗口（任务管理器、PowerToys 速览这类 WinUI 窗口）直接被关掉。
    ; 钩子层是"系统分发之前"，它说吞就是吞，不存在漏。
    static TrapVk := 0
    static TrapHit := 0
    static TrapPerfStart := 0

    ; 重建本轮鼠标模式的键位集合。VkNames 也必须一起清空：
    ; 否则用户删掉/改键后，旧 VK→键名会一直留在进程内（DownNames 虽只查当前
    ; Down，但键位表本身已经不是单一真相，长期运行会累积陈旧映射）。
    static Configure(blockKeys, watchKeys := [], trapKey := "") {
        KeyGuard.VkNames := Map()
        KeyGuard.Block := KeyGuard.VkSet(blockKeys)
        KeyGuard.Watch := KeyGuard.VkSet(watchKeys)
        KeyGuard.TrapVk := 0
        if (trapKey != "") {
            vk := 0
            try vk := GetKeyVK(trapKey)
            KeyGuard.TrapVk := vk
        }
    }

    ; keys 可以是 "j" / "LCtrl" / "vk4A" 这类 AHK 键名
    static Start(blockKeys, watchKeys := [], trapKey := "") {
        KeyGuard.Configure(blockKeys, watchKeys, trapKey)
        KeyGuard.Down := Map()
        KeyGuard.TrapHit := 0
        KeyGuard.TrapPerfStart := 0
        KeyGuard.Active := true
        if (KeyGuard.Installed)
            return true
        ; v1.4.5 实测坑：CallbackCreate 只认"函数对象/绑定方法"，**不认裸方法引用**。
        ; 写 CallbackCreate(KeyGuard.Proc, "Fast", 3) 会抛 "Invalid callback function."
        ; （即使 IsObject(KeyGuard.Proc) = 1）；四种写法只有 ObjBindMethod 能过。
        KeyGuard.CbBind := ObjBindMethod(KeyGuard, "Proc")
        KeyGuard.Cb := CallbackCreate(KeyGuard.CbBind, "Fast", 3)
        KeyGuard.Hook := DllCall("SetWindowsHookEx", "Int", 13        ; WH_KEYBOARD_LL
                               , "Ptr", KeyGuard.Cb, "Ptr", 0, "UInt", 0, "Ptr")
        if (!KeyGuard.Hook) {
            KeyGuard.Active := false
            KeyGuard.ReleaseCallback()
            return false
        }
        KeyGuard.Installed := true
        return true
    }

    ; 回调内存只能在确认不再被系统钩子引用后释放。CallbackFree 自身失败也要把
    ; AHK 侧引用清零，避免下一轮 Start 覆盖字段后无法再释放。
    static ReleaseCallback() {
        if (KeyGuard.Cb) {
            try CallbackFree(KeyGuard.Cb)
            KeyGuard.Cb := 0
        }
        KeyGuard.CbBind := 0
    }

    static Stop(*) {
        KeyGuard.Active := false
        KeyGuard.Down := Map()
        KeyGuard.TrapVk := 0
        KeyGuard.TrapHit := 0
        KeyGuard.TrapPerfStart := 0
        if (KeyGuard.Installed) {
            ; Unhook 成功后才能释放 Cb；若 DllCall 抛错，保留 Hook/Cb 供外层
            ; GuardCall 记录并在后续清理/退出时重试，避免系统仍可能回调已释放内存。
            DllCall("UnhookWindowsHookEx", "Ptr", KeyGuard.Hook)
            KeyGuard.Installed := false
            KeyGuard.Hook := 0
        }
        KeyGuard.ReleaseCallback()
        return 1
    }

    static VkSet(keys) {
        m := Map()
        for k in keys {
            vk := 0
            try vk := GetKeyVK(k)
            if (vk) {
                m[vk] := 1
                ; 顺手记住键名："+j" 这种 Shift 变体物理上就是 j，抬起来只报基础键名，
                ; 不然退出时会把 Shift 也按一遍（用户实测的"按下很多 Ctrl+Alt"有一半是它）。
                n := Trim(k)
                if (SubStr(n, 1, 1) = "+")
                    n := Trim(SubStr(n, 2))
                if (n != "")
                    KeyGuard.VkNames[vk] := n
            }
        }
        return m
    }

    ; 现在真的处于"按下"状态的键名（停止钩子前取）。
    ; ClearKeys 只补抬这些 —— 而不是把整张吞键名单 46 个键全发一遍。
    static DownNames() {
        out := []
        for vk, _ in KeyGuard.Down
            if (KeyGuard.VkNames.Has(vk))
                out.Push(KeyGuard.VkNames[vk])
        return out
    }

    static IsDown(vk) {
        try {
            if (KeyGuard.Active && KeyGuard.Down.Has(vk))
                return 1
        }
        return 0
    }

    ; 低级钩子回调不能因内存记账结构损坏而抛异常；状态查询失败按“未按下”降级。
    static HasDown(vk) {
        try {
            if (KeyGuard.Down.Has(vk))
                return true
        }
        return false
    }

    static MarkDown(vk) {
        try KeyGuard.Down[vk] := 1
    }

    static MarkBlocked(vk) {
        try {
            KeyGuard.Down[vk] := 1
            KeyGuard.Blocked += 1
            KeyGuard.RecordSwallow(vk)
        }
    }

    ; 钩子层吞键记录只做内存自增；开关读取、键名拼接、Modes.Current 或 Hit()
    ; 任一异常都不能逃出 Fast 回调，更不能影响下面的 return 1 阻断决策。
    static RecordSwallow(vk) {
        try {
            if (!SwallowLog.Record)
                return
            keyName := KeyGuard.VkNames.Has(vk) ? KeyGuard.VkNames[vk] : "vk" vk
            SwallowLog.Hit(Modes.Current, keyName)
        }
    }

    ; 取一次"陷阱键被按过"的标记（Tick 每轮问一次）。
    ; 这里**不做动作**：钩子是 Fast 回调，绝不能在里面跑 Mouse.Leave 那种重活。
    static TakeTrap() {
        if (!KeyGuard.TrapHit)
            return false
        trapStart := KeyGuard.TrapPerfStart
        KeyGuard.TrapHit := 0
        KeyGuard.TrapPerfStart := 0
        Perf.Mark("keyguard.trap.dispatch-delay", trapStart)
        return true
    }

    ; 钩子本体。注意这是 "Fast" 回调：没有新线程，只能做极轻的事
    ; （NumGet / Map 操作）。绝对不能 Sleep / MsgBox / 弹提示。
    ; Fast 钩子边界耗时。Perf 默认关闭时 Perf.Now/Mark 都是快速返回；
    ; 不改变阻断返回值、CallNextHookEx 顺序和异常隔离语义。
    static Proc(nCode, wParam, lParam) {
        perfStart := Perf.Now()
        try {
            return KeyGuard.Dispatch(nCode, wParam, lParam)
        } finally {
            Perf.Mark("keyguard.proc.work", perfStart)
        }
    }

    static Dispatch(nCode, wParam, lParam) {
        if (!KeyGuard.Active || nCode < 0)
            return DllCall("CallNextHookEx", "Ptr", 0, "Int", nCode, "UPtr", wParam, "Ptr", lParam)
        vk := NumGet(lParam, 0, "UInt")
        flags := NumGet(lParam, 8, "UInt")

        ; v1.8.8（B2）：陷阱键（鼠标模式的 Esc）优先判，**连注入的也判**。
        ; · 为什么在注入判断之前：注入的 Esc 正是测试里唯一能造出来的 Esc，
        ;   放在前面才测得动这条路；鼠标模式里我们自己不发 Esc，所以不冲突。
        ; · 为什么按下就 return 1：这是"系统分发之前"，前台窗口一个字节都收不到。
        ;   以前 Esc 走 AHK 热键，热键层要先算"此刻该不该接管"，算不对就原样漏给
        ;   前台 —— 任务管理器 / PowerToys 速览这类"Esc=关闭"的窗口当成就被关掉。
        if (KeyGuard.TrapVk && vk = KeyGuard.TrapVk) {
            if (wParam = 0x101 || wParam = 0x105) {      ; 抬起：也吞，别留孤儿 up
                KeyGuard.Unmark(vk)
                return 1
            }
            try {
                if (!KeyGuard.HasDown(vk)) {             ; 只记首次按下，自动重复不重复记
                    KeyGuard.MarkDown(vk)
                    KeyGuard.TrapHit += 1
                    if (!KeyGuard.TrapPerfStart)
                        KeyGuard.TrapPerfStart := Perf.Now()
                }
            }
            return 1
        }

        ; 0x10 = LLKHF_INJECTED，0x02 = LLKHF_LOWER_IL_INJECTED
        if (flags & 0x12)
            return DllCall("CallNextHookEx", "Ptr", 0, "Int", nCode, "UPtr", wParam, "Ptr", lParam)

        ; wParam：0x100 WM_KEYDOWN / 0x101 WM_KEYUP / 0x104 WM_SYSKEYDOWN / 0x105 WM_SYSKEYUP
        if (wParam = 0x101 || wParam = 0x105) {
            KeyGuard.Unmark(vk)
            return DllCall("CallNextHookEx", "Ptr", 0, "Int", nCode, "UPtr", wParam, "Ptr", lParam)
        }

        if (KeyGuard.Block.Has(vk)) {
            ; 阻断返回值优先于所有记账状态；MarkBlocked 内部已隔离辅助记录异常。
            KeyGuard.MarkBlocked(vk)
            return 1                       ; 连同自动重复一起吞
        }
        if (KeyGuard.Watch.Has(vk)) {
            if (KeyGuard.HasDown(vk))
                return 1                   ; 自动重复：吞掉
            KeyGuard.MarkDown(vk)
            return DllCall("CallNextHookEx", "Ptr", 0, "Int", nCode, "UPtr", wParam, "Ptr", lParam)
        }
        KeyGuard.Unmark(vk)                ; 不在名单里的键，不记账
        return DllCall("CallNextHookEx", "Ptr", 0, "Int", nCode, "UPtr", wParam, "Ptr", lParam)
    }

    ; v1.4.5 实测坑：v2 的 Map.Delete(不存在的键) 会抛 "Item has no value"，
    ; 而钩子回调里抛异常 = 弹错误框 + 整个吞键链断掉。所以必须先判存在。
    static Unmark(vk) {
        try {
            if (KeyGuard.Down.Has(vk))
                KeyGuard.Down.Delete(vk)
        }
    }
}
