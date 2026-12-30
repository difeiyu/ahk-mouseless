//! 鼠标左右键"我方按住"生命周期与补抬决策（Phase 3.3/3.7，纯逻辑，不含注入）。
//!
//! 语义逐条对齐 `modules/Mouse.ahk` 的 `LeftDown/LeftUp/RightDown/RightUp/Release`
//! 与 Tick 内左键自愈；`mouse_event` 注入、物理态读取（`GetKeyState`）留真机接入。
//! 本模块只回答："这个键该不该补发抬起、此刻哪些键还按住、退出要清理哪些"，
//! 可离线 `cargo test`。
//!
//! ## 关键语义（与 AHK 一致）
//! - **我方按住标记**：`LeftHeld` / `RightHeld`，仅表示这个按下是本模式发出的，
//!   不等同于物理键当前是否按着。
//! - **防凭空抬起**：补发 UP 的条件是 `我方按住 || 物理上还按着`；两者都不成立时
//!   不发 UP，避免把前台程序当成一次点击（v1.4/v1.5.1 踩坑：没有对应按下的 UP 会被
//!   Explorer 之类当成一次点击/右键菜单）。
//! - **自愈**：Tick 里若我方按住、但物理键已抬起（漏收 UP，常见于切窗/重载/修饰键
//!   抬不起），主动补抬一次。
//! - **退出清理**：`Release()` 对左右键分别按上述条件补发，随后清空标记。

// 本模块为 Phase 3 休眠核心，注入/运行时 FFI 接入前不被外部引用；先关闭 dead_code 告警。
#![allow(dead_code)]

/// 鼠标按键。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Button {
    Left,
    Right,
}

impl Button {
    /// 对应 `mouse_event` 标志位：DOWN / UP（对齐 AHK `Ev`）。
    pub fn down_flag(self) -> u32 {
        match self {
            Button::Left => 0x0002,  // LEFTDOWN
            Button::Right => 0x0008, // RIGHTDOWN
        }
    }
    pub fn up_flag(self) -> u32 {
        match self {
            Button::Left => 0x0004,  // LEFTUP
            Button::Right => 0x0010, // RIGHTUP
        }
    }
}

/// 单个键的按住态。
#[derive(Debug, Default, Clone, Copy)]
struct Held {
    /// 这个按下是否由本模式发出（我方按住）。
    by_us: bool,
}

/// 左右键按住态集合。
#[derive(Debug, Default)]
pub struct ButtonState {
    left: Held,
    right: Held,
}

impl ButtonState {
    pub fn new() -> Self {
        Self::default()
    }

    /// 记录一次我方按下（DOWN 注入在真机层完成）。
    pub fn press(&mut self, btn: Button) {
        match btn {
            Button::Left => self.left.by_us = true,
            Button::Right => self.right.by_us = true,
        }
    }

    /// 我方是否按住该键。
    pub fn held_by_us(&self, btn: Button) -> bool {
        match btn {
            Button::Left => self.left.by_us,
            Button::Right => self.right.by_us,
        }
    }

    /// 处理一次抬起；`physical_down` 为该键物理态是否仍按着（真机 `GetKeyState`）。
    /// 返回值 `true` 表示应当补发 UP。补发后清空我方按住标记。
    ///
    /// 条件对齐 AHK `LeftUp/Release`：`我方按住 || 物理还按着` 才发 UP。
    pub fn release(&mut self, btn: Button, physical_down: bool) -> bool {
        let held = self.held_by_us(btn);
        let emit = held || physical_down;
        match btn {
            Button::Left => self.left.by_us = false,
            Button::Right => self.right.by_us = false,
        }
        emit
    }

    /// 自愈判断：我方按住、但物理键已抬起（漏收 UP）→ 需要补抬。
    pub fn needs_heal(&self, btn: Button, physical_down: bool) -> bool {
        self.held_by_us(btn) && !physical_down
    }

    /// 退出清理（对齐 AHK `Release()`）：返回需要补发 UP 的左右键。
    /// 两个键分别按"我方按住 || 物理还按着"判定；调用后清空全部标记。
    pub fn release_all(
        &mut self,
        phys_left: bool,
        phys_right: bool,
    ) -> (Option<Button>, Option<Button>) {
        let emit_left = self.left.by_us || phys_left;
        let emit_right = self.right.by_us || phys_right;
        self.left.by_us = false;
        self.right.by_us = false;
        (
            if emit_left { Some(Button::Left) } else { None },
            if emit_right { Some(Button::Right) } else { None },
        )
    }

    /// 复位全部按住标记（模式进入/模型复位时一并调用；不发任何注入）。
    pub fn reset(&mut self) {
        self.left.by_us = false;
        self.right.by_us = false;
    }

    /// 当前我方按住的键列表（诊断/日志用）。
    pub fn held_buttons(&self) -> Vec<Button> {
        let mut out = Vec::new();
        if self.left.by_us {
            out.push(Button::Left);
        }
        if self.right.by_us {
            out.push(Button::Right);
        }
        out
    }
}

/// 无状态抬起判定：本次 UP 是否应当真正注入（对齐 AHK `LeftUp`/`Release` 守卫
/// `Held || GetKeyState(btn,"P")`）。`held_by_us` 为我方按住标记，
/// `physical_down` 为调用瞬间物理键态。
pub fn should_emit_up(held_by_us: bool, physical_down: bool) -> bool {
    held_by_us || physical_down
}

/// 无状态自愈判定：我方按住、但绑定键物理态已抬起（漏收 UP）→ 需要补抬。
/// 注意 AHK Tick 喂入的 physical 是**移动键** `Mouse.Phys(kLD)`，不是 LButton。
pub fn should_heal(held_by_us: bool, bound_key_down: bool) -> bool {
    held_by_us && !bound_key_down
}

// ===== FFI（Phase 3.7-shadow）：无状态布尔判定，不持有 ButtonState =====
// 返回 0/1；参数非法或 panic 返回 -5（AHK 包装层将负值视为不可用，不参与比对）。

/// `native_runtime_button_should_up(by_us:i32, physical:i32) -> i32`
#[no_mangle]
pub unsafe extern "C" fn native_runtime_button_should_up(
    held_by_us: i32,
    physical_down: i32,
) -> i32 {
    use std::panic::{catch_unwind, AssertUnwindSafe};
    catch_unwind(AssertUnwindSafe(|| {
        i32::from(should_emit_up(held_by_us != 0, physical_down != 0))
    }))
    .unwrap_or(-5)
}

/// `native_runtime_button_needs_heal(by_us:i32, bound_key_down:i32) -> i32`
#[no_mangle]
pub unsafe extern "C" fn native_runtime_button_needs_heal(
    held_by_us: i32,
    bound_key_down: i32,
) -> i32 {
    use std::panic::{catch_unwind, AssertUnwindSafe};
    catch_unwind(AssertUnwindSafe(|| {
        i32::from(should_heal(held_by_us != 0, bound_key_down != 0))
    }))
    .unwrap_or(-5)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn press_then_release_emits_up_and_releases_flag() {
        let mut st = ButtonState::new();
        st.press(Button::Left);
        assert!(st.held_by_us(Button::Left));
        // 物理仍按着：补发 UP。
        assert!(st.release(Button::Left, true));
        assert!(!st.held_by_us(Button::Left));
    }

    #[test]
    fn bare_release_without_press_and_physical_up_emits_nothing() {
        let mut st = ButtonState::new();
        // 没按过、物理也没按：不发 UP（防凭空抬起）。
        assert!(!st.release(Button::Left, false));
        // 没按过、但物理按着（外部按下）：退出清理时仍补发一次 UP。
        assert!(st.release(Button::Right, true));
    }

    #[test]
    fn second_release_after_flag_cleared_emits_nothing_when_physical_up() {
        let mut st = ButtonState::new();
        st.press(Button::Right);
        assert!(st.release(Button::Right, false)); // 我方按住即发
        // 标记已清、物理已抬：再抬一次不发。
        assert!(!st.release(Button::Right, false));
    }

    #[test]
    fn heal_flags_missed_up_when_physical_released() {
        let mut st = ButtonState::new();
        st.press(Button::Left);
        assert!(st.needs_heal(Button::Left, false)); // 漏收 UP
        assert!(!st.needs_heal(Button::Left, true)); // 物理仍按着，不算漏
        // 自愈补抬后清除。
        assert!(st.release(Button::Left, false));
        assert!(!st.needs_heal(Button::Left, false));
    }

    #[test]
    fn release_all_reports_only_due_buttons_and_clears() {
        let mut st = ButtonState::new();
        st.press(Button::Left);
        // 右键没按过、物理也没按 → 不补发；左键我方按住 → 补发。
        let (l, r) = st.release_all(false, false);
        assert_eq!(l, Some(Button::Left));
        assert_eq!(r, None);
        assert!(st.held_buttons().is_empty());
    }

    #[test]
    fn release_all_respects_physical_state() {
        let mut st = ButtonState::new();
        // 都没我方按住；右键物理按着 → 退出补抬右键，左键不补。
        let (l, r) = st.release_all(false, true);
        assert_eq!(l, None);
        assert_eq!(r, Some(Button::Right));
    }

    #[test]
    fn reset_clears_flags_without_emitting() {
        let mut st = ButtonState::new();
        st.press(Button::Left);
        st.press(Button::Right);
        st.reset();
        assert!(st.held_buttons().is_empty());
        // 复位后不再视为我方按住。
        assert!(!st.held_by_us(Button::Left));
    }

    #[test]
    fn ffi_predicates_match_truth_table() {
        unsafe {
            // should_up = held || physical
            for &(h, p, want) in &[(0, 0, 0), (1, 0, 1), (0, 1, 1), (1, 1, 1)] {
                assert_eq!(native_runtime_button_should_up(h, p), want);
            }
            // heal = held && !bound_down
            assert_eq!(native_runtime_button_needs_heal(1, 0), 1);
            assert_eq!(native_runtime_button_needs_heal(1, 1), 0);
            assert_eq!(native_runtime_button_needs_heal(0, 0), 0);
        }
    }
}
