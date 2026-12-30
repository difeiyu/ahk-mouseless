//! Mouse Tick 帧节奏 / 空闲计时 / 门控纯规则（Phase 3.3，纯逻辑）。
//!
//! 对齐 `modules/Mouse.ahk` 的 `Tick` 每帧判定：dt 归一钳制、空闲超时退出判定、
//! 修饰键暂停门控。本模块只做时间与布尔判定；**物理键读取、定时器调度、模型位移、
//! 光标/滚轮注入、退出动作**均留真机运行时接线，不在此跨线程、不调系统 API。

// 本模块为 Phase 3 休眠核心，运行时 FFI 接入前不被外部引用；先关闭 dead_code 告警。
#![allow(dead_code)]

use std::panic::{catch_unwind, AssertUnwindSafe};

/// 单帧 dt 上限（ms）：被系统挂起过后一帧不允许跳太远（对齐 AHK `dt > 100`）。
pub const MAX_DT_MS: i64 = 100;

/// 单帧 dt 归一钳制（对齐 `Mouse.Tick`）：
/// - 非正（重复帧/时钟回退）→ 回退 `tick_ms`；
/// - 超过 `max_dt` → 截到 `max_dt`；
/// - 否则原样返回。
/// `tick_ms` 自身非法（<=0）时兜底为 1，避免给模型喂 0/负 dt。
pub fn clamp_dt(dt_raw: i64, tick_ms: i64, max_dt: i64) -> i64 {
    let mut dt = if dt_raw <= 0 { tick_ms } else { dt_raw };
    if dt > max_dt {
        dt = max_dt;
    }
    if dt <= 0 {
        dt = 1;
    }
    dt
}

/// 修饰键门控：任一暂停修饰键（Ctrl/Win/Alt 等，由调用方给出左右侧物理态）按住即门控
/// （对齐 `Mouse.ModDown`）。门控后本轮不移动、不滚动。
pub fn mod_pause_gated(held: &[bool]) -> bool {
    held.iter().any(|&h| h)
}

/// 空闲自动退出计时器（对齐 `Mouse.LastMove` / `IdleSeconds`）。
///
/// 进入模式时以当前时刻为活动起点；每有位移或滚轮活动就 `touch` 刷新；
/// 空闲超过阈值（严格 `>`）判定退出。`idle_seconds <= 0` 表示关闭空闲退出。
#[derive(Debug, Clone, Copy)]
pub struct IdleTimer {
    idle_ms: i64,
    last_move: i64,
}

impl IdleTimer {
    /// 以当前时刻为初始活动时刻；`idle_seconds <= 0` 关闭空闲退出。
    pub fn new(idle_seconds: f64, now: i64) -> Self {
        let idle_ms = (idle_seconds * 1000.0).round() as i64;
        Self {
            idle_ms,
            last_move: now,
        }
    }

    /// 有位移 / 滚轮活动时刷新活动时刻。
    pub fn touch(&mut self, now: i64) {
        self.last_move = now;
    }

    /// 是否空闲超时（严格 `>` 阈值；关闭时恒 `false`）。
    pub fn expired(&self, now: i64) -> bool {
        if self.idle_ms <= 0 {
            return false;
        }
        now - self.last_move > self.idle_ms
    }
}

/// 空闲判定的无状态浮点版本（FFI 旁路对照用）。
///
/// AHK `Mouse.Tick` 原表达式是
/// `IdleSeconds > 0 && now - LastMove > IdleSeconds * 1000`，
/// 阈值不做整数四舍五入；这里逐字对齐，避免小数秒配置在亚毫秒边界产生伪不一致。
pub fn idle_expired_f(idle_seconds: f64, now: i64, last_move: i64) -> bool {
    if idle_seconds <= 0.0 {
        return false;
    }
    (now - last_move) as f64 > idle_seconds * 1000.0
}

// ============================================================
// FFI（Phase 3.3-shadow）：仅供 AHK 旁路对照调用；纯函数、不要求 Runtime Start。
// 全部 catch_unwind，panic 不跨 FFI；异常时回退到"不影响 AHK 主逻辑"的中性值。
// ============================================================

/// dt 归一钳制；签名与 AHK `clamp_dt(raw, TickMs, 100)` 对齐，返回 i64。
#[no_mangle]
pub extern "C" fn native_runtime_mouse_clamp_dt(dt_raw: i64, tick_ms: i64) -> i64 {
    catch_unwind(AssertUnwindSafe(|| clamp_dt(dt_raw, tick_ms, MAX_DT_MS))).unwrap_or(1)
}

/// 修饰键门控：`held` 为连续字节数组（0/非 0），任一非 0 返回 1。
/// 空指针 / 长度 0 视为未门控（0）。
#[no_mangle]
pub unsafe extern "C" fn native_runtime_mouse_gate(held: *const u8, n: usize) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if held.is_null() || n == 0 {
            return 0;
        }
        let states: Vec<bool> = (0..n)
            .map(|i| unsafe { *held.add(i) } != 0)
            .collect();
        mod_pause_gated(&states) as i32
    }))
    .unwrap_or(0)
}

/// 空闲超时判定（AHK 浮点阈值语义）；返回 0/1。
#[no_mangle]
pub extern "C" fn native_runtime_mouse_idle_expired(
    idle_seconds: f64,
    now: i64,
    last_move: i64,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        idle_expired_f(idle_seconds, now, last_move) as i32
    }))
    .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clamp_dt_falls_back_and_caps() {
        assert_eq!(clamp_dt(0, 10, MAX_DT_MS), 10); // 非正回退 tick_ms
        assert_eq!(clamp_dt(-5, 10, MAX_DT_MS), 10);
        assert_eq!(clamp_dt(150, 10, MAX_DT_MS), 100); // 超长截断
        assert_eq!(clamp_dt(10, 10, MAX_DT_MS), 10); // 原样
        assert_eq!(clamp_dt(33, 10, MAX_DT_MS), 33);
    }

    #[test]
    fn clamp_dt_bad_tick_ms_falls_back_to_one() {
        assert_eq!(clamp_dt(0, 0, MAX_DT_MS), 1);
    }

    #[test]
    fn mod_pause_gated_is_any_held() {
        assert!(!mod_pause_gated(&[]));
        assert!(!mod_pause_gated(&[false, false]));
        assert!(mod_pause_gated(&[false, true, false]));
    }

    #[test]
    fn idle_timer_expires_after_strict_threshold() {
        let mut t = IdleTimer::new(30.0, 1000);
        assert!(!t.expired(1000 + 30_000)); // 恰好 30s：严格 >，未超时
        assert!(t.expired(1000 + 30_001));
        // touch 后重新计时。
        t.touch(40_000);
        assert!(!t.expired(40_000 + 10_000));
        assert!(t.expired(40_000 + 30_001));
    }

    #[test]
    fn idle_timer_disabled_when_zero() {
        let t = IdleTimer::new(0.0, 1000);
        assert!(!t.expired(i64::MAX));
    }

    #[test]
    fn idle_expired_f_matches_ahk_expression() {
        // 关闭态。
        assert!(!idle_expired_f(0.0, i64::MAX, 0));
        assert!(!idle_expired_f(-1.0, i64::MAX, 0));
        // 严格大于：30000ms 恰好不超时，30001 超时。
        assert!(!idle_expired_f(30.0, 31_000, 1_000));
        assert!(idle_expired_f(30.0, 31_001, 1_000));
        // 小数秒阈值不做整数取整（0.25s = 250ms）。
        assert!(!idle_expired_f(0.25, 1_250, 1_000));
        assert!(idle_expired_f(0.25, 1_251, 1_000));
    }

    #[test]
    fn ffi_wrappers_behave() {
        assert_eq!(native_runtime_mouse_clamp_dt(150, 10), 100);
        assert_eq!(native_runtime_mouse_clamp_dt(0, 10), 10);
        assert_eq!(native_runtime_mouse_idle_expired(30.0, 31_001, 1_000), 1);
        assert_eq!(native_runtime_mouse_idle_expired(30.0, 31_000, 1_000), 0);
        let held = [0u8, 1, 0];
        assert_eq!(
            unsafe { native_runtime_mouse_gate(held.as_ptr(), held.len()) },
            1
        );
        assert_eq!(unsafe { native_runtime_mouse_gate(std::ptr::null(), 3) }, 0);
        assert_eq!(unsafe { native_runtime_mouse_gate(held.as_ptr(), 0) }, 0);
    }
}
