//! 鼠标方向轴解析（Phase 3.3，纯逻辑，不含模型/注入）。
//!
//! 语义对齐 `modules/Mouse.ahk` 的 Tick 方向求和与慢速/门控计算：
//! 四个方向键各自 ±1，正反同按自然抵消；门控（Ctrl/Win 等修饰键）由调用方
//! 根据物理键状态给出 `gated`；慢速档 factor 由调用方给出是否按慢速键。
//! 位移积分仍复用 acc-model，本模块不重写加速度曲线。

// 本模块为 Phase 3 休眠核心，运行时 FFI 接入前不被外部引用；先关闭 dead_code 告警。
#![allow(dead_code)]

/// 四个方向键的物理按下状态。
#[derive(Debug, Default, Clone, Copy)]
pub struct AxisState {
    pub left: bool,
    pub right: bool,
    pub up: bool,
    pub down: bool,
}

/// 方向求和：左 -1 / 右 +1；上 -1 / 下 +1（对齐 AHK axisMap）。
pub fn sum_dir(s: &AxisState) -> (i32, i32) {
    let dx = (s.right as i32) - (s.left as i32);
    let dy = (s.down as i32) - (s.up as i32);
    (dx, dy)
}

/// 慢速档倍率：慢速键按住用 `slow_factor`，否则 1.0。`slow_factor <= 0` 按 1.0 兜底。
pub fn speed_factor(slow: bool, slow_factor: f64) -> f64 {
    if slow {
        if slow_factor > 0.0 { slow_factor } else { 1.0 }
    } else {
        1.0
    }
}

// ============================================================
// FFI（Phase 3.3-shadow2）：无状态纯函数，不要求 Runtime Start，panic 不跨 FFI。
// ============================================================

/// 四向求和；`out_x/out_y` 各写出 -1/0/1。返回 0 成功，-1 出参空指针。
#[no_mangle]
pub unsafe extern "C" fn native_runtime_mouse_axis_sum(
    left: i32,
    right: i32,
    up: i32,
    down: i32,
    out_x: *mut i32,
    out_y: *mut i32,
) -> i32 {
    use std::panic::{catch_unwind, AssertUnwindSafe};
    catch_unwind(AssertUnwindSafe(|| {
        if out_x.is_null() || out_y.is_null() {
            return -1;
        }
        let s = AxisState {
            left: left != 0,
            right: right != 0,
            up: up != 0,
            down: down != 0,
        };
        let (x, y) = sum_dir(&s);
        *out_x = x;
        *out_y = y;
        0
    }))
    .unwrap_or(-5)
}

/// 慢速倍率（含非法倍率兜底）；返回 f64。
#[no_mangle]
pub extern "C" fn native_runtime_mouse_speed_factor(slow: i32, slow_factor: f64) -> f64 {
    use std::panic::{catch_unwind, AssertUnwindSafe};
    catch_unwind(AssertUnwindSafe(|| speed_factor(slow != 0, slow_factor))).unwrap_or(1.0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sums_signed_directions() {
        assert_eq!(sum_dir(&AxisState { left: true, ..Default::default() }), (-1, 0));
        assert_eq!(sum_dir(&AxisState { right: true, ..Default::default() }), (1, 0));
        assert_eq!(sum_dir(&AxisState { up: true, ..Default::default() }), (0, -1));
        assert_eq!(sum_dir(&AxisState { down: true, ..Default::default() }), (0, 1));
    }

    #[test]
    fn opposite_press_cancels() {
        let s = AxisState { left: true, right: true, up: true, down: true };
        assert_eq!(sum_dir(&s), (0, 0));
    }

    #[test]
    fn factor_respects_slow_key_and_floor() {
        assert_eq!(speed_factor(false, 0.2), 1.0);
        assert_eq!(speed_factor(true, 0.2), 0.2);
        assert_eq!(speed_factor(true, 0.0), 1.0); // 非法倍率兜底
    }

    #[test]
    fn ffi_axis_sum_and_factor() {
        let mut x = 99;
        let mut y = 99;
        let code = unsafe {
            native_runtime_mouse_axis_sum(1, 0, 0, 1, &mut x as *mut i32, &mut y as *mut i32)
        };
        assert_eq!(code, 0);
        assert_eq!((x, y), (-1, 1));

        let null_code = unsafe {
            native_runtime_mouse_axis_sum(0, 0, 0, 0, std::ptr::null_mut(), &mut y as *mut i32)
        };
        assert_eq!(null_code, -1);

        assert_eq!(native_runtime_mouse_speed_factor(1, 0.2), 0.2);
        assert_eq!(native_runtime_mouse_speed_factor(0, 0.2), 1.0);
        assert_eq!(native_runtime_mouse_speed_factor(1, 0.0), 1.0);
    }
}
