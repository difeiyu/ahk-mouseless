//! 滚轮纯运动模型（Phase 3.4，纯逻辑，不含注入/路由）。
//!
//! 语义逐条对齐 `lib/Wheel.ahk`：速度（格/秒）→ 单位/秒、亚单位累加、松手惯性
//! 衰减、整格量化。路由（auto/window/pointer）与 `mouse_event`/PostMessage 注入
//! 涉及真实前台窗口，留待真机验证（DECISIONS 3.19）；本模块只产出"本轮该滚多少
//! 单位"，可离线 `cargo test`。

// 本模块为 Phase 3 休眠核心，运行时 FFI 接入前不被外部引用；先关闭 dead_code 告警。
#![allow(dead_code)]

/// 一格 = 120 单位（WHEEL_DELTA）。
pub const WHEEL_DELTA: f64 = 120.0;

/// 滚轮方向（已由调用方做完互斥/优先级判定，对应 `Mouse.WheelDir`）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Dir {
    Up,
    Down,
    Left,
    Right,
}

/// 滚轮轴：垂直 / 水平。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Axis {
    V,
    H,
}

impl Dir {
    /// 左/下为负，上/右为正。
    fn sign(self) -> f64 {
        match self {
            Dir::Up | Dir::Right => 1.0,
            Dir::Down | Dir::Left => -1.0,
        }
    }
    fn axis(self) -> Axis {
        match self {
            Dir::Left | Dir::Right => Axis::H,
            Dir::Up | Dir::Down => Axis::V,
        }
    }
}

/// 互斥与优先级解析（对齐 `Mouse.WheelDir`）：上下同按 / 左右同按 → 不滚；
/// 否则优先级 Left > Down > Up > Right。
pub fn resolve_wheel(up: bool, down: bool, left: bool, right: bool) -> Option<Dir> {
    if (up && down) || (left && right) {
        return None;
    }
    if left {
        Some(Dir::Left)
    } else if down {
        Some(Dir::Down)
    } else if up {
        Some(Dir::Up)
    } else if right {
        Some(Dir::Right)
    } else {
        None
    }
}

/// 滚轮模型配置与运行态。
#[derive(Debug, Clone)]
pub struct WheelModel {
    /// 正常档速度（格/秒）。
    pub normal: f64,
    /// 慢速档速度（格/秒）。
    pub slow: f64,
    /// 松手后是否惯性滑行。
    pub inertia: bool,
    /// 每 10ms 的衰减倍率。
    pub decay: f64,
    /// 速度低于该值（单位/秒）直接停。
    pub stop_below: f64,

    /// 当前速度（单位/秒，负 = 左/下）。
    vel: f64,
    /// 亚单位余量。
    acc: f64,
    axis: Axis,
}

impl Default for WheelModel {
    fn default() -> Self {
        Self {
            normal: 20.0,
            slow: 2.0,
            inertia: true,
            decay: 0.85,
            stop_below: 20.0,
            vel: 0.0,
            acc: 0.0,
            axis: Axis::V,
        }
    }
}

impl WheelModel {
    pub fn new(normal: f64, slow: f64, inertia: bool, decay: f64, stop_below: f64) -> Self {
        Self {
            normal: normal.max(0.0),
            slow: slow.max(0.0),
            inertia,
            decay: if decay > 0.0 && decay < 1.0 { decay } else { 0.85 },
            stop_below,
            ..Default::default()
        }
    }

    pub fn reset(&mut self) {
        self.vel = 0.0;
        self.acc = 0.0;
        self.axis = Axis::V;
    }

    /// 热更新参数但保留当前速度、累加器和轴向（对齐 AHK `Wheel.Configure`）。
    pub fn configure(
        &mut self,
        normal: f64,
        slow: f64,
        inertia: bool,
        decay: f64,
        stop_below: f64,
    ) {
        self.normal = normal.max(0.0);
        self.slow = slow.max(0.0);
        self.inertia = inertia;
        if decay > 0.0 && decay < 1.0 {
            self.decay = decay;
        }
        self.stop_below = stop_below;
    }

    /// 当前是否仍在滑行（供空闲计时/忙闲判定，对应 `Wheel.Busy`）。
    pub fn busy(&self) -> bool {
        self.vel != 0.0
    }

    /// 推进一步，返回本轮发出的单位数（原始单位，未做整格量化）。
    ///
    /// `dt_ms` 本轮真实经过毫秒；`dir` 为本轮方向（None = 没按方向键）；
    /// `slow` 慢速档；`gated` 修饰键门控（按住即整段不滚，不留惯性）。
    pub fn step(&mut self, dt_ms: f64, dir: Option<Dir>, slow: bool, gated: bool) -> i32 {
        // 门控：立刻停，不留惯性。
        if gated {
            self.vel = 0.0;
            self.acc = 0.0;
            return 0;
        }
        let mut dt = dt_ms;
        if dt <= 0.0 {
            dt = 1.0;
        }

        match dir {
            Some(d) => {
                let target = (if slow { self.slow } else { self.normal }) * WHEEL_DELTA;
                self.vel = d.sign() * target;
                self.axis = d.axis();
            }
            None if self.inertia && self.vel != 0.0 => {
                self.vel *= self.decay.powf(dt / 10.0);
                if self.vel.abs() < self.stop_below {
                    self.vel = 0.0;
                }
            }
            None => {
                self.vel = 0.0;
            }
        }

        if self.vel == 0.0 && self.acc == 0.0 {
            return 0;
        }

        self.acc += self.vel * dt / 1000.0;
        // 1e-9 余量：避免 0.6+2.4 在浮点里凑不到整值而少滚一格（对齐 AHK TakeInt）。
        let n = if self.acc < 0.0 {
            (self.acc - 1e-9).ceil()
        } else {
            (self.acc + 1e-9).floor()
        };
        let n = n as i32;
        self.acc -= n as f64;
        n
    }

    /// 整格量化到 120 单位（向零取整倍数）；返回 0 = 这一帧不够一格。
    pub fn whole(n: i32) -> i32 {
        if n == 0 {
            return 0;
        }
        let d = WHEEL_DELTA as i32;
        if n < 0 {
            -((-n) / d) * d
        } else {
            (n / d) * d
        }
    }

    /// 带注入路由口径的一步，返回**实际应注入**的单位数（对齐 AHK `Wheel.Step`）。
    ///
    /// `mouse_quantize=true` 对应 AHK 解析出 `route="mouse"` 且非 DryRun：
    /// 真滚轮只接受 120 的整倍数；若本帧整数增量不足一格（`whole==0`），
    /// 已从 Acc 减掉的 `n` 要**回补**，继续累积；若够整格，则只消费整格部分，
    /// `n - whole` 的零头留在 Acc。PostMessage 路由可发任意整数，不做这层回补。
    pub fn step_routed(
        &mut self,
        dt_ms: f64,
        dir: Option<Dir>,
        slow: bool,
        gated: bool,
        mouse_quantize: bool,
    ) -> i32 {
        let n = self.step(dt_ms, dir, slow, gated);
        if !mouse_quantize || n == 0 {
            return n;
        }
        let whole = Self::whole(n);
        if whole == 0 {
            // AHK: Wheel.Acc += n（撤销 step 内的 Acc -= n），本帧不发。
            self.acc += n as f64;
            0
        } else {
            // AHK: Wheel.Acc += n - whole；只把整格消费掉，零头保留。
            self.acc += (n - whole) as f64;
            whole
        }
    }

    pub fn vel(&self) -> f64 {
        self.vel
    }
    pub fn acc(&self) -> f64 {
        self.acc
    }
    /// 0=垂直 v，1=水平 h（对齐 AHK `Wheel.Axis`）。
    pub fn axis_code(&self) -> i32 {
        match self.axis {
            Axis::V => 0,
            Axis::H => 1,
        }
    }
}

// ===== FFI：进程内滚轮运动模型单例 =====
// 这里只保存运动学状态；窗口路由、真实注入和光标位置仍由 AHK Wheel 层负责。

use std::sync::Mutex;

static WHEEL_SHADOW: Mutex<Option<WheelModel>> = Mutex::new(None);

fn dir_from_code(code: i32) -> Result<Option<Dir>, i32> {
    match code {
        -1 => Ok(None),
        0 => Ok(Some(Dir::Up)),
        1 => Ok(Some(Dir::Down)),
        2 => Ok(Some(Dir::Left)),
        3 => Ok(Some(Dir::Right)),
        _ => Err(-6),
    }
}

/// 方向解析 FFI：返回 -1 无 / 0 up / 1 down / 2 left / 3 right；panic=-5。
#[no_mangle]
pub unsafe extern "C" fn native_runtime_wheel_resolve(
    up: i32,
    down: i32,
    left: i32,
    right: i32,
) -> i32 {
    use std::panic::{catch_unwind, AssertUnwindSafe};
    catch_unwind(AssertUnwindSafe(|| {
        match resolve_wheel(up != 0, down != 0, left != 0, right != 0) {
            None => -1,
            Some(Dir::Up) => 0,
            Some(Dir::Down) => 1,
            Some(Dir::Left) => 2,
            Some(Dir::Right) => 3,
        }
    }))
    .unwrap_or(-5)
}

/// 更新滚轮参数；保留当前运动状态。decay 非法时沿用旧值。
#[no_mangle]
pub unsafe extern "C" fn native_runtime_wheel_config(
    normal: f64,
    slow: f64,
    inertia: i32,
    decay: f64,
    stop_below: f64,
) -> i32 {
    use std::panic::{catch_unwind, AssertUnwindSafe};
    catch_unwind(AssertUnwindSafe(|| {
        let mut guard = WHEEL_SHADOW.lock().map_err(|_| -7)?;
        guard
            .get_or_insert_with(WheelModel::default)
            .configure(normal, slow, inertia != 0, decay, stop_below);
        Ok(0)
    }))
    .unwrap_or(Err(-5))
    .unwrap_or_else(|code| code)
}

/// 复位影子累加器（对齐 `Wheel.Reset`）；未配置时初始化为默认模型再复位。
#[no_mangle]
pub unsafe extern "C" fn native_runtime_wheel_reset() -> i32 {
    use std::panic::{catch_unwind, AssertUnwindSafe};
    catch_unwind(AssertUnwindSafe(|| {
        let mut guard = WHEEL_SHADOW.lock().map_err(|_| -7)?;
        guard.get_or_insert_with(WheelModel::default).reset();
        Ok(0)
    }))
    .unwrap_or(Err(-5))
    .unwrap_or_else(|code| code)
}

/// 整格量化：向零取整到 WHEEL_DELTA 的整数倍；`n=0` 或不足一格时返回 0。
#[no_mangle]
pub extern "C" fn native_runtime_wheel_whole(n: i32) -> i32 {
    use std::panic::{catch_unwind, AssertUnwindSafe};
    catch_unwind(AssertUnwindSafe(|| WheelModel::whole(n))).unwrap_or(-5)
}

/// 推进一步。`dir`：-1 无 / 0 up / 1 down / 2 left / 3 right。
///
/// 返回值是**状态码**（0 成功，负数为错误）；实际滚动量（可为负数）写入
/// `out_n`，速度/余量/轴分别写入其余出参。不能把滚动量作为返回值，否则向下/
/// 向左的负滚动会与 FFI 错误码冲突。
#[no_mangle]
pub unsafe extern "C" fn native_runtime_wheel_step(
    dt_ms: f64,
    dir: i32,
    slow: i32,
    gated: i32,
    mouse_quantize: i32,
    out_n: *mut i32,
    out_vel: *mut f64,
    out_acc: *mut f64,
    out_axis: *mut i32,
) -> i32 {
    use std::panic::{catch_unwind, AssertUnwindSafe};
    if out_n.is_null() || out_vel.is_null() || out_acc.is_null() || out_axis.is_null() {
        return -1;
    }
    catch_unwind(AssertUnwindSafe(|| {
        let dir = dir_from_code(dir)?;
        let mut guard = WHEEL_SHADOW.lock().map_err(|_| -7)?;
        let model = guard.get_or_insert_with(WheelModel::default);
        let n = model.step_routed(
            dt_ms,
            dir,
            slow != 0,
            gated != 0,
            mouse_quantize != 0,
        );
        *out_n = n;
        *out_vel = model.vel();
        *out_acc = model.acc();
        *out_axis = model.axis_code();
        Ok(0)
    }))
    .unwrap_or(Err(-5))
    .unwrap_or_else(|code| code)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gated_resets_velocity_and_accumulator() {
        let mut w = WheelModel::default();
        w.step(10.0, Some(Dir::Up), false, false);
        assert!(w.busy());
        let n = w.step(10.0, None, false, true); // 门控
        assert_eq!(n, 0);
        assert!(!w.busy());
        assert_eq!(w.acc, 0.0);
    }

    #[test]
    fn configure_keeps_inertia_state() {
        let mut w = WheelModel::default();
        w.step(10.0, Some(Dir::Up), false, false);
        let vel = w.vel();
        assert!(vel != 0.0);
        w.configure(12.0, 1.5, false, 0.7, 10.0);
        assert_eq!(w.normal, 12.0);
        assert_eq!(w.slow, 1.5);
        assert!(!w.inertia);
        assert_eq!(w.decay, 0.7);
        assert_eq!(w.stop_below, 10.0);
        assert_eq!(w.vel(), vel);
    }

    #[test]
    fn first_up_step_emits_positive_units() {
        let mut w = WheelModel::default(); // normal=20 格/s = 2400 单位/s
        let n = w.step(10.0, Some(Dir::Up), false, false);
        // 2400 * 10/1000 = 24 单位
        assert_eq!(n, 24);
        assert_eq!(w.axis, Axis::V);
        assert!(w.busy());
    }

    #[test]
    fn left_is_negative_and_horizontal() {
        let mut w = WheelModel::default();
        let n = w.step(10.0, Some(Dir::Left), false, false);
        assert_eq!(n, -24);
        assert_eq!(w.axis, Axis::H);
    }

    #[test]
    fn slow_target_is_smaller() {
        let mut w = WheelModel::default(); // slow=2 格/s = 240 单位/s
        let n = w.step(10.0, Some(Dir::Down), true, false);
        assert_eq!(n, -2); // 240*10/1000 = 2.4 → floor 2
    }

    #[test]
    fn inertia_decays_when_no_dir() {
        let mut w = WheelModel::default();
        w.step(10.0, Some(Dir::Up), false, false);
        let v0 = w.vel;
        w.step(10.0, None, false, true); // 门控先归零
        assert!(!w.busy());
        // 非门控惯性：速度按 decay 衰减。
        let mut w2 = WheelModel::default();
        w2.step(10.0, Some(Dir::Up), false, false);
        let v1 = w2.vel;
        w2.step(10.0, None, false, false);
        assert!(w2.vel < v1 && v1 == v0);
    }

    #[test]
    fn no_inertia_stops_immediately() {
        let mut w = WheelModel::new(20.0, 2.0, false, 0.85, 20.0);
        w.step(10.0, Some(Dir::Up), false, false);
        let n = w.step(10.0, None, false, false);
        assert_eq!(n, 0);
        assert!(!w.busy());
    }

    #[test]
    fn whole_quantizes_to_120() {
        assert_eq!(WheelModel::whole(240), 240);
        assert_eq!(WheelModel::whole(130), 120);
        assert_eq!(WheelModel::whole(50), 0);
        assert_eq!(WheelModel::whole(-130), -120);
        assert_eq!(WheelModel::whole(-240), -240);
    }

    #[test]
    fn wheel_dir_mutex_and_priority() {
        assert_eq!(resolve_wheel(true, true, false, false), None); // 上下同按
        assert_eq!(resolve_wheel(false, false, true, true), None); // 左右同按
        assert_eq!(resolve_wheel(false, false, true, false), Some(Dir::Left));
        assert_eq!(resolve_wheel(false, true, false, false), Some(Dir::Down));
        assert_eq!(resolve_wheel(true, false, false, false), Some(Dir::Up));
        assert_eq!(resolve_wheel(false, false, false, true), Some(Dir::Right));
        // 优先级 Left > Down > Up > Right。
        assert_eq!(resolve_wheel(true, false, true, false), Some(Dir::Left));
        assert_eq!(resolve_wheel(false, false, false, false), None);
    }

    #[test]
    fn resolve_ffi_codes_match_ahk_mapping() {
        unsafe {
            assert_eq!(native_runtime_wheel_resolve(0, 0, 0, 0), -1);
            assert_eq!(native_runtime_wheel_resolve(1, 0, 0, 0), 0);
            assert_eq!(native_runtime_wheel_resolve(0, 1, 0, 0), 1);
            assert_eq!(native_runtime_wheel_resolve(0, 0, 1, 0), 2);
            assert_eq!(native_runtime_wheel_resolve(0, 0, 0, 1), 3);
            // 上下同按 / 左右同按 -> -1。
            assert_eq!(native_runtime_wheel_resolve(1, 1, 0, 0), -1);
            assert_eq!(native_runtime_wheel_resolve(0, 0, 1, 1), -1);
            // 互斥先于优先级；非冲突组合里 Left 优先。
            assert_eq!(native_runtime_wheel_resolve(1, 1, 1, 0), -1);
            assert_eq!(native_runtime_wheel_resolve(1, 0, 1, 0), 2);
        }
    }

    #[test]
    fn ffi_step_status_zero_and_negative_emission_out_param() {
        unsafe {
            assert_eq!(native_runtime_wheel_reset(), 0);
            let mut n = 0;
            let mut vel = 0.0;
            let mut acc = 0.0;
            let mut axis = 0;
            let code = native_runtime_wheel_step(
                10.0, 1, 0, 0, 0, &mut n, &mut vel, &mut acc, &mut axis,
            );
            assert_eq!(code, 0);
            assert_eq!(n, -24);
            assert_eq!(axis, 0);
        }
    }

    #[test]
    fn ffi_invalid_direction_returns_error_status() {
        unsafe {
            let mut n = 0;
            let mut vel = 0.0;
            let mut acc = 0.0;
            let mut axis = 0;
            let code = native_runtime_wheel_step(
                10.0, 99, 0, 0, 0, &mut n, &mut vel, &mut acc, &mut axis,
            );
            assert_eq!(code, -6);
        }
    }

    #[test]
    fn mouse_route_retains_sub_whole_until_120() {
        let mut w = WheelModel::new(20.0, 2.0, true, 0.85, 20.0);
        // 慢速 240 单位/秒、10ms = 2.4：前若干帧整数部分不足 120，全部回补，不发。
        let mut emitted = 0;
        for _ in 0..49 {
            emitted += w.step_routed(10.0, Some(Dir::Down), true, false, true);
        }
        assert_eq!(emitted, 0);
        // 第 50 帧累计约 120，整格发出 -120（负方向），零头留在 acc。
        let n = w.step_routed(10.0, Some(Dir::Down), true, false, true);
        assert_eq!(n, -120);
        assert!(w.acc() > -1.0 && w.acc() <= 0.0);
    }

    #[test]
    fn post_route_emits_raw_integer_each_frame() {
        let mut w = WheelModel::default();
        let n = w.step_routed(10.0, Some(Dir::Up), false, false, false);
        assert_eq!(n, 24);
        assert!(w.acc().abs() < 1e-9);
    }

    #[test]
    fn routed_gate_and_zero_match_raw() {
        let mut w = WheelModel::default();
        w.step_routed(10.0, Some(Dir::Up), false, false, true);
        let n = w.step_routed(10.0, None, false, true, true);
        assert_eq!(n, 0);
        assert_eq!(w.vel(), 0.0);
        assert_eq!(w.acc(), 0.0);
        assert_eq!(w.axis_code(), 0);
    }
}
