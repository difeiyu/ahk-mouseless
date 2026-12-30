; ============================================================
; lib/ShiftChord.ahk
;
; Shift 和弦在回调前的输入流整理（HF7）。
;
; 用户真机对照矩阵（test/shift-wrapper-matrix.ahk）确认：
;   触发键仍由物理 Shift 按住，而功能回调输出的是不带 Shift 的键时，
;   AHK/输入法栈可能把中间的修饰键掩码识别成一次独立 Shift 点按，
;   从而随机切换微软拼音中英文。
;
; 对“功能输出本身需要 Shift”的路径，矩阵中的 r 序列是：
;   {Blind}{vkFF}+{p}
; 对“功能输出不应带 Shift”的路径，y 序列是：
;   {Blind}{vkFF}{LShift up}{RShift up}{p}
;
; KB 回调可能包含多段发送、UIA、窗口消息或系统快捷键，无法在 KB 层知道
; 最终输出是否应保留 Shift。因此这里只在“真实 Shift 和弦回调”前插入
; y 序列的公共前缀：无字符 vkFF + 显式逻辑抬起左右 Shift。
; 回调内部若显式发送 +Key，AHK 仍会按需合成 Shift；普通非 Shift 输出则
; 不再依赖一次孤立的 Shift 掩码。
;
; 这不是 Imm32 状态恢复，也不注册 ShiftUp 拦截；物理 Shift 状态仍由
; 键盘硬件和 GetKeyState(..., "P") 保留给鼠标模式等物理态查询。
; ============================================================

class ShiftChord {
    ; vkFF：MapVirtualKey/ToUnicodeEx 均无映射，只作为 Shift 按住期间的
    ; 额外输入事件，避免输入法把后续修饰键转换判成孤立 Shift 手势。
    static Preamble := "{Blind}{vkFF}{LShift up}{RShift up}"

    ; 在 KB.Fire 调用业务回调前执行。
    ;
    ; 可选参数仅用于离线测试：
    ;   shiftDown : -1=查询物理态；0/1=注入判定
    ;   enabled   : -1=读配置；0/1=注入配置
    ;   sender    : 可调用对象；传入时不真实 SendInput，只记录待发序列
    static Prepare(key, pure := false, shiftDown := -1, enabled := -1, sender := 0) {
        if (enabled = -1)
            enabled := ShiftChord.Enabled()
        if (shiftDown = -1)
            shiftDown := ShiftChord.PhysicalDown()

        if (!ShiftChord.ShouldApply(key, shiftDown, enabled, pure))
            return false

        if (IsObject(sender))
            sender.Call(ShiftChord.Preamble)
        else
            SendInput(ShiftChord.Preamble)
        return true
    }

    static Enabled() {
        try raw := Config.Get("General", "ShiftChordPrelude", "1")
        catch
            return true

        v := StrLower(Trim(String(raw)))
        return !(v = "0" || v = "false" || v = "off" || v = "no")
    }

    static PhysicalDown() {
        ; "P" 读取物理状态：即使上面的逻辑 ShiftUp 已改变发送态，
        ; Mouse 等模块仍能知道用户是否实际按住 Shift。
        return GetKeyState("LShift", "P") || GetKeyState("RShift", "P")
    }

    static ShouldApply(key, shiftDown, enabled, pure := false) {
        if (!enabled || !shiftDown || pure)
            return false

        if (Type(key) != "String")
            return false

        raw := Trim(key)
        if (raw = "")
            return false

        ; 只处理按下和弦。KeyUp 回调、Shift 自身、鼠标键/滚轮不纳入，
        ; 避免改变长按释放、Shift+鼠标选择和水平滚轮等既有路径。
        if (InStr(raw, " Up") || InStr(raw, "Shift")
            || RegExMatch(raw, "i)(LButton|RButton|MButton|XButton|Wheel)"))
            return false

        normalized := KB.NormKey(raw)
        return InStr(normalized, "+") > 0
    }
}
