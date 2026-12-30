; ============================================================
; lib/NativeRuntime.ahk —— native_runtime.dll（Rust Bridge）的 AHK 绑定
;
; Phase 2/3 起 Rust 侧逐步落地高频输入 / 事件 / Hint 的纯逻辑与运行时。
; 本文件是**生产宿主与 DLL 的唯一连接点**，但当前只做最小冒烟：
;   LoadLibrary 钉住 → version/ping 探活 → start 空配置启动 → 退出时 stop。
; 不接钩子、不接 Tick、不改任何现有行为；首个真实子系统接线前，
; 这里保持"加载成功即可"，失败只记日志并自动降级（Ready=false），绝不阻断启动。
;
; 沿用 Accel.ahk 的实测约定：
;   必须先 LoadLibrary 把模块钉住，再用 "路径\函数" 形式 DllCall；
;   否则路径形式调用返回后 DLL 可能被卸载，version 返回的静态串指针悬空。
;
; ABI 以 native/crates/native-runtime/src/lib.rs 为准（x64，Cdecl）。
; 错误码：0 成功；-1 NULL；-2 NOT_STARTED；-3 UNKNOWN_SESSION；
;         -4 INVALID_STATE；-5 INTERNAL。
; ============================================================

class NativeRuntime {
    static File := "native_runtime.dll"
    static Path := ""
    static Lib := 0               ; LoadLibrary 句柄（进程生命周期内钉住，不 Free）
    static Ready := false         ; DLL 已加载且 version/ping 正常
    static Started := false       ; native_runtime_start 成功（退出时需要 stop）
    static Version := ""
    static Err := ""
    static LastCode := 0
    static _gateBuf := 0            ; GateBool 复用的 1 字节缓冲

    ; 会话结果/内部分类（与 native-runtime/src/state.rs 对齐）。
    static RESULT_OK := 0
    static RESULT_INCOMPLETE := 1
    static OUT_NONE := 0
    static OUT_NO_MATCH := 1
    static OUT_INVALID_TARGET := 2
    static OUT_INPUT_ERROR := 3
    static OUT_INTERNAL_ERROR := 4

    ; 启动期调用一次。幂等；任何失败都不抛异常，返回 false。
    ; 解析生产 bin\ 或测试目录 ..\bin\ 下的 DLL。纯计算 FFI 不要求 Runtime Start。
    static ResolvePath() {
        try {
            if (IsObject(Paths) && Paths.HasProp("Bin")) {
                p := Paths.Bin(NativeRuntime.File)
                if (FileExist(p))
                    return p
            }
        } catch {
            ; 独立测试可能只包含 NativeRuntime，没有 Paths；走下面的相对路径候选。
        }

        candidates := [
            A_ScriptDir "\bin\" NativeRuntime.File,
            A_ScriptDir "\..\bin\" NativeRuntime.File,
            A_LineFile "\..\..\bin\" NativeRuntime.File
        ]
        for p in candidates {
            try {
                if (FileExist(p))
                    return p
            } catch {
            }
        }
        return A_ScriptDir "\bin\" NativeRuntime.File
    }

    ; 只负责 LoadLibrary/version/ping；幂等，失败不抛。
    static EnsureLoaded() {
        if (NativeRuntime.Ready && NativeRuntime.Lib)
            return true

        NativeRuntime.Err := ""
        if (!NativeRuntime.Path)
            NativeRuntime.Path := NativeRuntime.ResolvePath()
        p := NativeRuntime.Path

        if (!FileExist(p)) {
            NativeRuntime.Err := "找不到 " p
            return false
        }

        try {
            if (!NativeRuntime.Lib) {
                NativeRuntime.Lib := DllCall("LoadLibrary", "Str", p, "Ptr")
                if (!NativeRuntime.Lib)
                    throw Error("LoadLibrary 失败（可能是位数不对：需要 64 位 DLL）")
            }

            NativeRuntime.Version := StrGet(
                DllCall(p "\native_runtime_version", "Cdecl Ptr"), "UTF-8")
            ping := DllCall(p "\native_runtime_ping", "Cdecl Int")
            if (ping != 0)
                throw Error("ping 非 0：" ping)

            NativeRuntime.Ready := true
            return true
        } catch as e {
            NativeRuntime.Ready := false
            NativeRuntime.Lib := 0
            NativeRuntime.Err := e.Message
            return false
        }
    }

    static Init() {
        if (NativeRuntime.Ready && NativeRuntime.Started)
            return true

        NativeRuntime.Err := ""
        if (!NativeRuntime.EnsureLoaded()) {
            Util.LogWarn("NativeRuntime 跳过：" NativeRuntime.Err)
            return false
        }

        p := NativeRuntime.Path
        try {
            dllSize := FileGetSize(p)
            code := DllCall(p "\native_runtime_start", "Ptr", 0, "UInt", 0, "Cdecl Int")
            NativeRuntime.LastCode := code
            if (code = 0) {
                NativeRuntime.Started := true
            } else if (code = -4) {
                ; 同进程内已 Start（例如热重载走到这里但旧状态仍在）：视为可用，
                ; 但不重复登记退出 stop，避免把别人的运行时停掉。
                NativeRuntime.Started := false
                Util.LogWarn("NativeRuntime 已在运行（start=-4 INVALID_STATE），复用现有实例")
            } else {
                NativeRuntime.Started := false
                NativeRuntime.Err := "start 返回 " code
                Util.LogWarn("NativeRuntime 启动失败，继续使用 AHK 路径：" NativeRuntime.Err "（" NativeRuntime.CodeName(code) "）")
                ; DLL 本身可用，保留 Ready 供诊断；只是会话运行时未启动。
                NativeRuntime.Ready := true
                return false
            }

            NativeRuntime.Ready := true
            started := 0, sessions := 0
            try DllCall(p "\native_runtime_stats", "Int*", &started, "UInt64*", &sessions, "Cdecl Int")
            Util.LogInfo("NativeRuntime 已连接：" NativeRuntime.Version
                   . "，size=" dllSize
                   . "（ping=0, start=0, started=" started ", sessions=" sessions "）")
            return true
        } catch as e {
            NativeRuntime.Ready := false
            NativeRuntime.Started := false
            NativeRuntime.Err := e.Message
            Util.LogError("NativeRuntime 加载异常（不影响主程序）：" e.Message
                   . " @" e.File ":" e.Line)
            return false
        }
    }

    ; 退出/重载前 best-effort 停止。OnExit 调用，不能抛。
    static Shutdown(*) {
        if (!NativeRuntime.Started || !NativeRuntime.Path)
            return
        try {
            code := DllCall(NativeRuntime.Path "\native_runtime_stop", "Cdecl Int")
            if (code = 0)
                Util.LogInfo("NativeRuntime 已停止（stop=0）")
            else
                Util.LogWarn("NativeRuntime stop 返回 " code "（" NativeRuntime.CodeName(code) "）")
        } catch as e {
            Util.LogError("NativeRuntime stop 异常：" e.Message)
        }
        NativeRuntime.Started := false
        try Util.FlushLog()
    }

    ; ---- Phase 2.4/2.6：会话、通知与结果查询封装 ----
    ;
    ; 这些方法只做 AHK↔C ABI 的类型转换，不持有业务回调、不决定 WM_APP 消息号
    ; 分配；调用方负责 OnMessage 注册和具体会话状态机。FFI 不可用时返回 ""，
    ; 会话提交/查询等需要保留错误码的方法返回 {ok,code,...}，均不抛异常。

    ; 注册 Rust→AHK 通知窗口；hwnd=0/msg=0 表示清空。不要求 Runtime Started。
    static SetNotify(hwnd, msg) {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        try return DllCall(NativeRuntime.Path "\native_runtime_set_notify"
                         , "Ptr", hwnd, "UInt", msg, "Cdecl Int")
        catch
            return ""
    }

    static ClearNotify() {
        return NativeRuntime.SetNotify(0, 0)
    }

    ; 提交会话。payload 为 UTF-8 JSON 字符串；空串传 NULL/0。
    ; 返回 {ok:Boolean, code:Int|String, sid:UInt64, message?:String}。
    static SubmitSession(kind, payload := "") {
        if (!NativeRuntime.Path)
            return {ok: false, code: "NO_DLL", sid: 0}
        try {
            buf := NativeRuntime._Utf8Buffer(payload)
            payloadLen := IsObject(buf) ? buf.Size : 0
            sid := 0
            code := DllCall(NativeRuntime.Path "\native_runtime_submit"
                          , "UInt", kind, "Ptr", buf, "UInt", payloadLen
                          , "UInt64*", &sid, "Cdecl Int")
            return {ok: code = 0, code: code, sid: sid}
        } catch as e {
            return {ok: false, code: "EXCEPTION", sid: 0, message: e.Message}
        }
    }

    ; 结束会话；返回 Rust 错误码，DLL 不可用/调用异常返回 ""。
    static FinishSession(sessionId, result, errorCode, handle := 0) {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        try return DllCall(NativeRuntime.Path "\native_runtime_finish"
                         , "UInt64", sessionId, "Int", result, "Int", errorCode
                         , "UInt64", handle, "Cdecl Int")
        catch
            return ""
    }

    ; 取消 Pending 会话；返回 Rust 错误码，DLL 不可用/调用异常返回 ""。
    static CancelSession(sessionId) {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        try return DllCall(NativeRuntime.Path "\native_runtime_cancel"
                         , "UInt64", sessionId, "Cdecl Int")
        catch
            return ""
    }

    ; 查询终态结果。成功返回：
    ;   {ok:true, code:0, result:0/1, error:OUT_*, handle:UInt64}
    ; 失败返回 {ok:false, code:Rust错误码或"EXCEPTION", ...}。
    static QueryResult(sessionId) {
        if (!NativeRuntime.Path) {
            return {ok: false, code: "NO_DLL", result: 0, error: 0, handle: 0}
        }
        try {
            result := 0, errorCode := 0, handle := 0
            code := DllCall(NativeRuntime.Path "\native_runtime_query_result"
                          , "UInt64", sessionId
                          , "Int*", &result, "Int*", &errorCode
                          , "UInt64*", &handle, "Cdecl Int")
            return {ok: code = 0, code: code, result: result
                  , error: errorCode, handle: handle}
        } catch as e {
            return {ok: false, code: "EXCEPTION", result: 0, error: 0
                  , handle: 0, message: e.Message}
        }
    }

    ; 只读会话状态：0 PENDING/1 COMPLETED/2 CANCELLED/3 FAILED；失败返回 ""。
    static SessionStatus(sessionId) {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        try return DllCall(NativeRuntime.Path "\native_runtime_session_status"
                         , "UInt64", sessionId, "Cdecl Int")
        catch
            return ""
    }

    static _Utf8Buffer(text) {
        if (text = "")
            return 0
        buf := Buffer(StrPut(text, "UTF-8"))
        StrPut(text, buf, "UTF-8")
        return buf
    }

    ; ---- Phase 3.3-shadow：Mouse Tick 纯规则（无状态，不要求 Started）----
    ; 调用失败统一返回 ""，由旁路对照方跳过；绝不影响 Mouse.Tick 主逻辑。

    ; dt 钳制：返回整数 ms；不可用时 ""。
    static ClampDt(dtRaw, tickMs) {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        try return DllCall(NativeRuntime.Path "\native_runtime_mouse_clamp_dt"
                         , "Int64", dtRaw, "Int64", tickMs, "Cdecl Int64")
        catch
            return ""
    }

    ; 标量 FFI 错误码统一收口：Rust 约定负数为错误，不能把 -5 当成 AHK 真值/方向码。
    ; 记录器自身不得反向抛出；成功时保留原始非负数值（某些 out 标量本身允许正数）。
    static RecordScalarError(context, code) {
        try {
            NativeRuntime.LastCode := code
            if (context != "")
                NativeRuntime.Err := context " 返回错误码 " code
                    . "（" NativeRuntime.CodeName(code) "）"
        }
        return ""
    }

    static NonNegativeCode(code, context := "") {
        if (IsNumber(code) && code >= 0)
            return code
        return NativeRuntime.RecordScalarError(context, code)
    }

    ; 几何/配置/渲染类 ABI 以 0 为唯一成功码；out 参数只在成功时由调用方读取。
    static ZeroCode(code, context := "") {
        if (IsNumber(code) && code = 0)
            return 0
        return NativeRuntime.RecordScalarError(context, code)
    }

    ; 布尔 ABI 只允许 0/1；错误和异常统一为 ""，由调用方走安全降级而不是误判为 true。
    static BoolCode(code, context := "") {
        value := NativeRuntime.NonNegativeCode(code, context)
        return value = "" ? "" : (value ? 1 : 0)
    }

    ; 修饰键门控：held 为 0/1（当前只把 AHK 已算出的合成布尔喂给 Rust 验证 ABI；
    ; 物理键→左右键展开仍在 AHK，钩子迁移前不声称覆盖键位映射）。
    static GateBool(held) {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        try {
            buf := NativeRuntime.GateBuf()
            NumPut("UChar", held ? 1 : 0, buf, 0)
            code := DllCall(NativeRuntime.Path "\native_runtime_mouse_gate"
                         , "Ptr", buf, "Ptr", 1, "Cdecl Int")
            return NativeRuntime.BoolCode(code, "mouse_gate")
        } catch as e {
            NativeRuntime.Err := e.Message
            return ""
        }
    }

    ; 空闲超时：idleSeconds 秒、now/lastMove 为 A_TickCount ms；返回 0/1；不可用 ""。
    static IdleExpired(idleSeconds, now, lastMove) {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        try {
            code := DllCall(NativeRuntime.Path "\native_runtime_mouse_idle_expired"
                         , "Double", idleSeconds, "Int64", now, "Int64", lastMove
                         , "Cdecl Int")
            return NativeRuntime.BoolCode(code, "mouse_idle_expired")
        } catch as e {
            NativeRuntime.Err := e.Message
            return ""
        }
    }

    ; 复用 1 字节缓冲，避免 100Hz 热路径每帧分配。
    static GateBuf() {
        if (!IsObject(NativeRuntime._gateBuf))
            NativeRuntime._gateBuf := Buffer(1, 0)
        return NativeRuntime._gateBuf
    }

    ; 四向求和：传入 L/R/U/D 的 0/1，返回 [x,y]（-1/0/1）；不可用返回 ""。
    static AxisXY(left, right, up, down) {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        try {
            x := 0, y := 0
            code := DllCall(NativeRuntime.Path "\native_runtime_mouse_axis_sum"
                          , "Int", left ? 1 : 0, "Int", right ? 1 : 0
                          , "Int", up ? 1 : 0, "Int", down ? 1 : 0
                          , "Int*", &x, "Int*", &y, "Cdecl Int")
            if (NativeRuntime.ZeroCode(code, "mouse_axis_sum") = "")
                return ""
            return [x, y]
        } catch as e {
            NativeRuntime.Err := e.Message
            return ""
        }
    }

    ; 慢速倍率；不可用返回 ""。
    static SpeedFactor(slow, slowFactor) {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        try return DllCall(NativeRuntime.Path "\native_runtime_mouse_speed_factor"
                         , "Int", slow ? 1 : 0, "Double", slowFactor, "Cdecl Double")
        catch
            return ""
    }

    ; ---- Phase 3.5-shadow：DragWin 无状态几何；均返回 [x,y]，不可用 "" ----

    static DragOffset(cx, cy, wx, wy) {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        try {
            ox := 0, oy := 0
            code := DllCall(NativeRuntime.Path "\native_runtime_drag_offset"
                          , "Int", cx, "Int", cy, "Int", wx, "Int", wy
                          , "Int*", &ox, "Int*", &oy, "Cdecl Int")
            return NativeRuntime.ZeroCode(code, "drag_offset") = 0 ? [ox, oy] : ""
        } catch as e {
            NativeRuntime.Err := e.Message
            return ""
        }
    }

    static DragTarget(cx, cy, offX, offY) {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        try {
            tx := 0, ty := 0
            code := DllCall(NativeRuntime.Path "\native_runtime_drag_target"
                          , "Int", cx, "Int", cy, "Int", offX, "Int", offY
                          , "Int*", &tx, "Int*", &ty, "Cdecl Int")
            return NativeRuntime.ZeroCode(code, "drag_target") = 0 ? [tx, ty] : ""
        } catch as e {
            NativeRuntime.Err := e.Message
            return ""
        }
    }

    static DragClamp(x, y, vx, vy, vw, vh, keep) {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        try {
            nx := 0, ny := 0
            code := DllCall(NativeRuntime.Path "\native_runtime_drag_clamp"
                          , "Int", x, "Int", y, "Int", vx, "Int", vy
                          , "Int", vw, "Int", vh, "Int", keep
                          , "Int*", &nx, "Int*", &ny, "Cdecl Int")
            return NativeRuntime.ZeroCode(code, "drag_clamp") = 0 ? [nx, ny] : ""
        } catch as e {
            NativeRuntime.Err := e.Message
            return ""
        }
    }

    ; ---- Phase 3.7-shadow：按键补抬纯判定；返回 0/1，不可用 "" ----

    static ButtonShouldUp(heldByUs, physicalDown) {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        try {
            code := DllCall(NativeRuntime.Path "\native_runtime_button_should_up"
                          , "Int", heldByUs ? 1 : 0, "Int", physicalDown ? 1 : 0
                          , "Cdecl Int")
            return NativeRuntime.BoolCode(code, "button_should_up")
        } catch as e {
            NativeRuntime.Err := e.Message
            return ""
        }
    }

    static ButtonNeedsHeal(heldByUs, boundKeyDown) {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        try {
            code := DllCall(NativeRuntime.Path "\native_runtime_button_needs_heal"
                          , "Int", heldByUs ? 1 : 0, "Int", boundKeyDown ? 1 : 0
                          , "Cdecl Int")
            return NativeRuntime.BoolCode(code, "button_needs_heal")
        } catch as e {
            NativeRuntime.Err := e.Message
            return ""
        }
    }

    ; ---- Phase 3.4-shadow：Wheel 有状态影子模型 ----

    static WheelResolve(up, down, left, right) {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        try {
            code := DllCall(NativeRuntime.Path "\native_runtime_wheel_resolve"
                          , "Int", up ? 1 : 0, "Int", down ? 1 : 0
                          , "Int", left ? 1 : 0, "Int", right ? 1 : 0, "Cdecl Int")
            return NativeRuntime.NonNegativeCode(code, "wheel_resolve")
        } catch as e {
            NativeRuntime.Err := e.Message
            return ""
        }
    }

    ; 整格量化；不可用返回 ""。
    static WheelWhole(n) {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        try return DllCall(NativeRuntime.Path "\native_runtime_wheel_whole"
                         , "Int", n, "Cdecl Int")
        catch
            return ""
    }

    static WheelConfig(normal, slow, inertia, decay, stopBelow) {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        try {
            code := DllCall(NativeRuntime.Path "\native_runtime_wheel_config"
                          , "Double", normal, "Double", slow, "Int", inertia ? 1 : 0
                          , "Double", decay, "Double", stopBelow, "Cdecl Int")
            return NativeRuntime.ZeroCode(code, "wheel_config")
        } catch as e {
            NativeRuntime.Err := e.Message
            return ""
        }
    }

    static WheelReset() {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        try {
            code := DllCall(NativeRuntime.Path "\native_runtime_wheel_reset", "Cdecl Int")
            return NativeRuntime.ZeroCode(code, "wheel_reset")
        } catch as e {
            NativeRuntime.Err := e.Message
            return ""
        }
    }

    ; 返回 [emitN, vel, acc, axis]；不可用 ""。
    ; Rust 返回值是状态码，实际滚动量（可能为负）从 outN 读取。
    static WheelStep(dtMs, dirCode, slow, gated, quantize) {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        try {
            outN := Buffer(4, 0)
            vel := Buffer(8, 0)
            acc := Buffer(8, 0)
            axis := Buffer(4, 0)
            code := DllCall(NativeRuntime.Path "\native_runtime_wheel_step"
                       , "Double", dtMs, "Int", dirCode
                       , "Int", slow ? 1 : 0, "Int", gated ? 1 : 0
                       , "Int", quantize ? 1 : 0
                       , "Ptr", outN, "Ptr", vel, "Ptr", acc, "Ptr", axis
                       , "Cdecl Int")
            if (code != 0) {
                NativeRuntime.LastCode := code
                NativeRuntime.Err := "wheel_step 状态码=" code " (" NativeRuntime.CodeName(code) ")"
                return ""
            }
            return [NumGet(outN, 0, "Int"), NumGet(vel, 0, "Double")
                    , NumGet(acc, 0, "Double"), NumGet(axis, 0, "Int")]
        } catch as e {
            NativeRuntime.Err := e.Message
            return ""
        }
    }

    ; 诊断用：资源计数快照；未就绪返回空串。
    static StatsText() {
        if (!NativeRuntime.Ready || !NativeRuntime.Path)
            return ""
        try {
            started := 0, sessions := 0
            code := DllCall(NativeRuntime.Path "\native_runtime_stats"
                          , "Int*", &started, "UInt64*", &sessions, "Cdecl Int")
            if (code != 0)
                return "stats=" code
            return "started=" started ",sessions=" sessions
        } catch as e {
            return "stats-err:" e.Message
        }
    }

    ; ---- Phase 5-render：Rust Hint 分层覆盖层 ----
    ;
    ; 一帧包含全部标签中心、UTF-16 文本、已输入前缀长度、过滤可见性和调色板序号。
    ; AHK 仍拥有候选/标签/输入状态；Rust 只负责窗口、Direct2D 绘制和整层 alpha。
    ; 结构与 native-runtime/src/hint_render.rs 的 HintRenderItem 保持 x64 C ABI：
    ; i32 x,y; ptr tag; u32 tag_len,prefix_len,visible,palette_index（32 字节）。

    static HintRenderFrame(items, style, alpha, prefix := "") {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        if (!(items is Array) || !items.Length)
            return NativeRuntime.HintRenderHide()

        try {
            count := items.Length
            bufSize := count * 32
            frame := Buffer(bufSize, 0)
            textBufs := []
            prefixLen := StrLen(prefix)

            for i, item in items {
                offset := (i - 1) * 32
                tag := item.HasProp("tag") ? item.tag : ""
                textBuf := Buffer(StrPut(tag, "UTF-16"))
                StrPut(tag, textBuf, "UTF-16")
                textBufs.Push(textBuf)

                visible := item.HasProp("visible") ? item.visible : true
                palette := item.HasProp("paletteIndex") ? item.paletteIndex : (i - 1)
                doneLen := item.HasProp("prefixLen") ? item.prefixLen : prefixLen

                NumPut("Int", Round(item.x), frame, offset)
                NumPut("Int", Round(item.y), frame, offset + 4)
                NumPut("Ptr", textBuf.Ptr, frame, offset + 8)
                NumPut("UInt", StrLen(tag), frame, offset + 16)
                NumPut("UInt", Max(0, Min(doneLen, StrLen(tag))), frame, offset + 20)
                NumPut("UInt", visible ? 1 : 0, frame, offset + 24)
                NumPut("Int", Round(palette), frame, offset + 28)
            }

            styleBuf := NativeRuntime._Utf8Buffer(style)
            code := DllCall(NativeRuntime.Path "\native_hint_render_frame"
                         , "Ptr", IsObject(styleBuf) ? styleBuf : 0
                         , "UInt", Max(0, Min(255, Round(alpha)))
                         , "Ptr", frame
                         , "Int64", count
                         , "Cdecl Int")
            if (code != 0)
                NativeRuntime.RecordScalarError("hint_render_frame", code)
            return code
        } catch as e {
            NativeRuntime.Err := e.Message
            return ""
        }
    }

    static HintRenderSetAlpha(alpha) {
        if (!NativeRuntime.EnsureLoaded())
            return ""
        try {
            code := DllCall(NativeRuntime.Path "\native_hint_render_set_alpha"
                         , "UInt", Max(0, Min(255, Round(alpha)))
                         , "Cdecl Int")
            if (code != 0)
                NativeRuntime.RecordScalarError("hint_render_set_alpha", code)
            return code
        } catch as e {
            NativeRuntime.Err := e.Message
            return ""
        }
    }

    static HintRenderHide() {
        if (!NativeRuntime.Ready || !NativeRuntime.Path)
            return ""
        try {
            code := DllCall(NativeRuntime.Path "\native_hint_render_hide", "Cdecl Int")
            if (code != 0)
                NativeRuntime.RecordScalarError("hint_render_hide", code)
            return code
        } catch as e {
            NativeRuntime.Err := e.Message
            return ""
        }
    }

    static CodeName(code) {
        static names := Map(
             0, "OK",
            -1, "NULL",
            -2, "NOT_STARTED",
            -3, "UNKNOWN_SESSION",
            -4, "INVALID_STATE",
            -5, "INTERNAL",
            -6, "INVALID_WHEEL_DIRECTION",
            -7, "LOCK_POISONED")
        return names.Has(code) ? names[code] : "UNKNOWN"
    }
}
