//! DragWin 纯几何（Phase 3.5，纯逻辑，不含窗口调用/注入）。
//!
//! 语义对齐 `lib/DragWin.ahk`：切换式拖拽，偏移 = 抓住时光标 − 窗口左上角；
//! 每帧目标左上角 = 当前光标 − 偏移；再钳制到虚拟屏（水平留 80px 余量可抓回，
//! 垂直顶边不出屏）。窗口枚举、`SetWindowPos`、跨进程耗时待真机接入。

// 本模块为 Phase 3 休眠核心，运行时 FFI 接入前不被外部引用；先关闭 dead_code 告警。
#![allow(dead_code)]

/// 虚拟屏矩形（屏幕坐标）。
#[derive(Debug, Default, Clone, Copy)]
pub struct ScreenRect {
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
}

/// 拖拽态：抓住时光标相对窗口左上角的偏移。
#[derive(Debug, Default, Clone, Copy)]
pub struct DragState {
    pub active: bool,
    pub off_x: i32,
    pub off_y: i32,
}

impl DragState {
    /// 抓住窗口：记录偏移 = 光标 − 窗口左上角（屏幕坐标）。
    pub fn begin(cursor: (i32, i32), win_origin: (i32, i32)) -> Self {
        Self {
            active: true,
            off_x: cursor.0 - win_origin.0,
            off_y: cursor.1 - win_origin.1,
        }
    }

    /// 每帧目标左上角 = 当前光标 − 偏移。
    pub fn target(&self, cursor: (i32, i32)) -> (i32, i32) {
        (cursor.0 - self.off_x, cursor.1 - self.off_y)
    }
}

fn clamp(v: i32, lo: i32, hi: i32) -> i32 {
    v.clamp(lo, hi)
}

/// 钳制到虚拟屏；`keep` 为水平余量（垂直顶边贴 `rect.y`）。
/// 矩形非法（w/h ≤ 0）时原样返回，对齐 AHK 兜底。
pub fn clamp_to_screen(p: (i32, i32), rect: ScreenRect, keep: i32) -> (i32, i32) {
    if rect.w <= 0 || rect.h <= 0 {
        return p;
    }
    let nx = clamp(p.0, rect.x - keep, rect.x + rect.w - keep);
    let ny = clamp(p.1, rect.y, rect.y + rect.h - keep);
    (nx, ny)
}

// ============================================================
// FFI（Phase 3.5-shadow）：无状态几何，不持有拖拽会话、不调系统 API。
// 坐标均为屏幕物理像素 i32；出参空指针返回 -1，panic 兜底 -5。
// ============================================================

/// 抓取偏移 = 光标 − 窗口左上角。
#[no_mangle]
pub unsafe extern "C" fn native_runtime_drag_offset(
    cursor_x: i32,
    cursor_y: i32,
    win_x: i32,
    win_y: i32,
    out_ox: *mut i32,
    out_oy: *mut i32,
) -> i32 {
    use std::panic::{catch_unwind, AssertUnwindSafe};
    catch_unwind(AssertUnwindSafe(|| {
        if out_ox.is_null() || out_oy.is_null() {
            return -1;
        }
        *out_ox = cursor_x - win_x;
        *out_oy = cursor_y - win_y;
        0
    }))
    .unwrap_or(-5)
}

/// 目标左上角 = 当前光标 − 抓取偏移。
#[no_mangle]
pub unsafe extern "C" fn native_runtime_drag_target(
    cursor_x: i32,
    cursor_y: i32,
    off_x: i32,
    off_y: i32,
    out_x: *mut i32,
    out_y: *mut i32,
) -> i32 {
    use std::panic::{catch_unwind, AssertUnwindSafe};
    catch_unwind(AssertUnwindSafe(|| {
        if out_x.is_null() || out_y.is_null() {
            return -1;
        }
        *out_x = cursor_x - off_x;
        *out_y = cursor_y - off_y;
        0
    }))
    .unwrap_or(-5)
}

/// 虚拟屏软边界钳制（对齐 `DragWin.Bounds`，keep 通常 80）。
/// `vw/vh<=0` 时原样返回。
#[no_mangle]
pub unsafe extern "C" fn native_runtime_drag_clamp(
    x: i32,
    y: i32,
    vx: i32,
    vy: i32,
    vw: i32,
    vh: i32,
    keep: i32,
    out_x: *mut i32,
    out_y: *mut i32,
) -> i32 {
    use std::panic::{catch_unwind, AssertUnwindSafe};
    catch_unwind(AssertUnwindSafe(|| {
        if out_x.is_null() || out_y.is_null() {
            return -1;
        }
        let (nx, ny) = clamp_to_screen(
            (x, y),
            ScreenRect { x: vx, y: vy, w: vw, h: vh },
            keep,
        );
        *out_x = nx;
        *out_y = ny;
        0
    }))
    .unwrap_or(-5)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn offset_and_target_roundtrip() {
        let d = DragState::begin((300, 200), (120, 120));
        assert_eq!((d.off_x, d.off_y), (180, 80));
        // 光标移到 (360, 260) → 窗口左上角 (180, 180)。
        assert_eq!(d.target((360, 260)), (180, 180));
    }

    #[test]
    fn clamps_horizontal_with_margin_and_vertical_to_top() {
        let rect = ScreenRect { x: 0, y: 0, w: 1920, h: 1080 };
        // 水平：左边可越出 80px 余量；右边贴 1920-80。
        assert_eq!(clamp_to_screen((-200, 50), rect, 80), (-80, 50));
        assert_eq!(clamp_to_screen((2000, 50), rect, 80), (1840, 50));
        // 垂直：上边不出屏；底边同样留 80px 余量（对齐 AHK `vy+vh-keep`）。
        assert_eq!(clamp_to_screen((100, -30), rect, 80), (100, 0));
        assert_eq!(clamp_to_screen((100, 1200), rect, 80), (100, 1000));
    }

    #[test]
    fn degenerate_rect_passes_through() {
        let rect = ScreenRect::default();
        assert_eq!(clamp_to_screen((-500, -500), rect, 80), (-500, -500));
    }

    #[test]
    fn ffi_offset_target_clamp() {
        let mut ox = 0;
        let mut oy = 0;
        assert_eq!(
            unsafe { native_runtime_drag_offset(300, 200, 120, 120, &mut ox, &mut oy) },
            0
        );
        assert_eq!((ox, oy), (180, 80));

        let mut tx = 0;
        let mut ty = 0;
        assert_eq!(
            unsafe { native_runtime_drag_target(360, 260, ox, oy, &mut tx, &mut ty) },
            0
        );
        assert_eq!((tx, ty), (180, 180));

        let mut cx = 0;
        let mut cy = 0;
        assert_eq!(
            unsafe {
                native_runtime_drag_clamp(
                    2000, 1200, 0, 0, 1920, 1080, 80, &mut cx, &mut cy,
                )
            },
            0
        );
        assert_eq!((cx, cy), (1840, 1000));

        // 非法虚拟屏尺寸原样返回。
        assert_eq!(
            unsafe { native_runtime_drag_clamp(-9, -9, 0, 0, 0, 0, 80, &mut cx, &mut cy) },
            0
        );
        assert_eq!((cx, cy), (-9, -9));

        assert_eq!(
            unsafe {
                native_runtime_drag_offset(0, 0, 0, 0, std::ptr::null_mut(), &mut oy)
            },
            -1
        );
    }
}
