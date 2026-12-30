; ============================================================
; lib/NativeSessions.ahk —— Rust Bridge 会话通知分发器
;
; 职责（很薄的一层 AHK 侧路由）：
;   1. 用统一消息号向 native_runtime 注册当前窗口；
;   2. 收到 Rust PostMessage(WM_APP+n, wParam=session_id) 后，只在通知到达时
;      调用一次 QueryResult（不轮询会话状态）；
;   3. 按 sid 把终态结果路由给一次性回调；未知 sid 走可选默认回调；
;   4. 隔离业务回调异常，避免穿过 OnMessage 边界打断 AHK 消息循环；
;   5. 退出/重载时清空 Rust 通知目标并反注册 AHK 消息处理函数。
;
; 非目标：
;   - 不实现 Hint/Event/Input 的业务状态机；
;   - 不决定会话 kind 的业务语义；
;   - 不接管鼠标、键盘钩子或注入；
;   - 不自动提交生产会话。当前只是把 Bug.md Phase 2 的“异步通知→查询结果”
;     原型变成宿主可复用、可测试的生命周期组件。
;
; 消息号：生产宿主当前没有其他 WM_APP 消费者，固定 WM_APP+1。
; 若未来 Events/Input/Hint 需要各自消息，应在此处或统一 NativeMsg 表分配，
; 不允许各模块自行占用 WM_APP+n。
; ============================================================

class NativeSessions {
    static NotifyMsg := 0x8001          ; WM_APP + 1
    static Active := false
    static Handlers := Map()            ; sid -> 一次性回调
    static DefaultCallback := 0         ; 未知 sid / 未 Track 的通知
    static MessageHandler := 0          ; 当前注册到 OnMessage 的闭包
    static LastError := ""

    ; 注册 Rust 通知目标和 AHK OnMessage。幂等。
    ; msg=0 时使用默认 WM_APP+1；测试可传入独立消息号。
    static Start(msg := 0) {
        if (NativeSessions.Active)
            return true

        NativeSessions.LastError := ""
        if (!NativeRuntime.Path || !NativeRuntime.Ready) {
            NativeSessions.LastError := "NativeRuntime 未就绪"
            return false
        }

        if (msg)
            NativeSessions.NotifyMsg := msg

        NativeSessions.MessageHandler :=
            ((wParam, lParam, msgId, hwnd) => NativeSessions.Dispatch(wParam))
        OnMessage(NativeSessions.NotifyMsg, NativeSessions.MessageHandler)

        code := NativeRuntime.SetNotify(A_ScriptHwnd, NativeSessions.NotifyMsg)
        if (code != 0) {
            try OnMessage(NativeSessions.NotifyMsg
                         , NativeSessions.MessageHandler, 0)
            NativeSessions.MessageHandler := 0
            NativeSessions.LastError := "set_notify=" code
            Util.LogWarn("NativeSessions 通知注册失败：" code
                       . "（" NativeRuntime.CodeName(code) "）")
            return false
        }

        NativeSessions.Active := true
        Util.LogInfo("NativeSessions 已接线：WM_APP+"
                   . (NativeSessions.NotifyMsg - 0x8000)
                   . "，sid 一次性回调/默认回调/异常隔离")
        return true
    }

    ; OnExit 与显式 Stop 均可调用；best-effort，不抛异常。
    static Stop(*) {
        if (!NativeSessions.Active && !IsObject(NativeSessions.MessageHandler))
            return

        try NativeRuntime.ClearNotify()

        if (IsObject(NativeSessions.MessageHandler)) {
            try OnMessage(NativeSessions.NotifyMsg
                         , NativeSessions.MessageHandler, 0)
            NativeSessions.MessageHandler := 0
        }

        NativeSessions.Handlers.Clear()
        NativeSessions.DefaultCallback := 0
        NativeSessions.Active := false
    }

    ; 登记某个会话终态回调。回调签名：Callback(sid, resultObject)。
    ; 通知到达或 Stop 后自动移除；返回 false 表示参数无效。
    static Track(sessionId, callback) {
        if (!(sessionId > 0) || !IsObject(callback))
            return false
        NativeSessions.Handlers[sessionId] := callback
        return true
    }

    static Untrack(sessionId) {
        if (NativeSessions.Handlers.Has(sessionId))
            NativeSessions.Handlers.Delete(sessionId)
    }

    static HasHandler(sessionId) {
        return NativeSessions.Handlers.Has(sessionId)
    }

    ; 未按 sid 登记的通知走默认回调；传 0 清除。
    static OnAny(callback) {
        NativeSessions.DefaultCallback := IsObject(callback) ? callback : 0
    }

    ; AHK 消息入口，也允许测试直接调用。
    ; 严格只在 Rust 通知到达后 QueryResult 一次，不做定时轮询。
    static Dispatch(sessionId) {
        result := NativeRuntime.QueryResult(sessionId)

        callback := 0
        if (NativeSessions.Handlers.Has(sessionId)) {
            callback := NativeSessions.Handlers[sessionId]
            NativeSessions.Handlers.Delete(sessionId)
        } else if (IsObject(NativeSessions.DefaultCallback)) {
            callback := NativeSessions.DefaultCallback
        }

        if (!IsObject(callback))
            return

        try {
            callback(sessionId, result)
        } catch as e {
            NativeSessions.LastError := e.Message
            Util.LogError("NativeSessions 回调异常 sid=" sessionId
                       . "：" e.Message " @" e.File ":" e.Line)
        }
    }
}
