; ============================================================
; lib/ExitChain.ahk —— 有序退出/重载清理步骤注册表
;
; AHK v2 的 OnExit 按注册顺序执行，任一回调返回非 0 都可能中止后续
; 回调并取消退出。各业务步骤还必须绑定静态方法的 this。ExitChain 把
; “顺序、异常隔离、恒返回 0、OnExit 安装身份”集中到一个可同步执行的
; 对象里，使离线测试不必真的退出测试进程。
; ============================================================

class ExitChain {
    Steps := []
    ErrorState := 0
    HookFn := 0
    HookInstalled := false
    LastReason := ""
    LastCode := 0
    RunCount := 0

    ; 测试可替换为记录器，避免 Install() 真的向当前测试进程注册 OnExit。
    static Registrar := 0

    __New(errorState := 0) {
        this.ErrorState := IsObject(errorState) ? errorState : {
            Count: 0, Message: "", LoggedAt: 0, Interval: 5000
        }
        this.HookFn := ObjBindMethod(this, "Run")
    }

    Add(label, fn) {
        this.Steps.Push({label: label, fn: fn})
        return this
    }

    ; 同步执行全部步骤。Util.GuardExit 已捕获业务异常并恒返回 0；
    ; 这里再保证链本身始终向 AHK OnExit 返回 0。
    ; OnExit 回调参数为 (ExitReason, ExitCode)；记录原因便于注销/关机
    ; 人工验收时把系统会话结束与普通 ExitApp/WM_CLOSE/Reload 区分开。
    Run(reason := "", code := 0) {
        this.LastReason := reason
        this.LastCode := code
        this.RunCount += 1
        reasonText := reason = "" ? "direct" : reason
        try Util.LogInfo("退出链开始：reason=" . reasonText
                       . " code=" . code . " run=" . this.RunCount)
        for step in this.Steps
            Util.GuardExit(this.ErrorState, step.label, step.fn)
        return 0
    }

    Install() {
        if (this.HookInstalled)
            return this
        this.HookInstalled := true
        if (IsObject(ExitChain.Registrar))
            ExitChain.Registrar.Call(this.HookFn)
        else
            OnExit(this.HookFn)
        return this
    }
}
