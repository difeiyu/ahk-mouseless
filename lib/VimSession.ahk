; ============================================================
; lib/VimSession.ahk —— 一次 Vim 交互的显式临时状态
;
; 所有量都只属于当前命令序列：操作符挂起、前导 count、操作符前 count、
; 操作符后的 motion count。模式切换/主动退出时由 Vim.Reset() 整体清空。
; 定时器（ChordTimer/CountTimer）仍归 Vim 基础设施所有，不放进会话数据。
; ============================================================

class VimSession {
    Pending := ""
    LeadCountText := ""
    OpPrefixCount := 1
    OpPrefixCountText := ""
    MotionCountText := ""

    Reset() {
        this.Pending := ""
        this.LeadCountText := ""
        this.OpPrefixCount := 1
        this.OpPrefixCountText := ""
        this.MotionCountText := ""
        return true
    }

    Snapshot() {
        return {Pending: this.Pending, LeadCountText: this.LeadCountText
            , OpPrefixCount: this.OpPrefixCount, OpPrefixCountText: this.OpPrefixCountText
            , MotionCountText: this.MotionCountText}
    }
}
