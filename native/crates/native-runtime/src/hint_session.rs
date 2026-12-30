//! Hint 会话纯状态机与统一 API 选项（Phase 5，离线纯逻辑，不含钩子/采集/渲染/通知接线）。
//!
//! 语义对齐 `modules/Hint.ahk` `Type / Filter / Leave / Jump`：
//! - 候选先经归一化/剪裁（`hint_candidate`）与标签分配（`hint_tag`）后进入会话。
//! - 逐字符追加前缀 → 前缀收敛；0 剩余 → 无匹配退出；1 剩余 → 锁定待激活；>1 → 继续过滤。
//! - 内部分类与 Bridge `state.rs` 的 `OUT_*` 对齐：Cancelled 与 NoMatch/InvalidTarget/
//!   InputError/InternalError 分开记录，不混成同一种状态。
//!
//! ## 边界（留真机/运行时）
//! - UIA/Segment 采集、Rust 钩子捕捉按键、覆盖层渲染、SetCursorPos/点击、PostMessage 通知、
//!   会话 ID 与 Bridge 登记表的接线均由运行时层负责；本模块只给纯判定与纯数据模型。
//! - Vision / Contour 算法仅在 Provider 接口占位，本阶段不实现。

#![allow(dead_code)]

use crate::hint_candidate::Candidate;
use crate::hint_tag::assign_tags;

// ---- 统一 API 选项（Bug.md §3.3：style / mode / algorithm / scope） ----

/// 选择模式：single（单选）/ multi（多选，预留）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum HintMode {
    #[default]
    Single,
    Multi,
}

/// 候选算法：segment 为现网复用；vision / contour 仅占位。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum HintAlgorithm {
    #[default]
    Segment,
    Vision,
    Contour,
}

/// 采集范围：window（当前窗口）/ screen（整屏，预留）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum HintScope {
    #[default]
    Window,
    Screen,
}

/// Hint 会话选项；未知值回退默认，保持与 AHK 配置容错一致。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HintOptions {
    /// 样式名（classic / gold / neon / outline），颜色解析见 `style_spec`。
    pub style: String,
    pub mode: HintMode,
    pub algorithm: HintAlgorithm,
    pub scope: HintScope,
}

impl Default for HintOptions {
    fn default() -> Self {
        Self {
            style: "classic".to_string(),
            mode: HintMode::Single,
            algorithm: HintAlgorithm::Segment,
            scope: HintScope::Window,
        }
    }
}

impl HintOptions {
    /// 从字符串解析；空串/未知值回退默认（不抛错，对齐 AHK 配置容错）。
    pub fn parse(style: &str, mode: &str, algorithm: &str, scope: &str) -> Self {
        let mode = match mode.trim().to_lowercase().as_str() {
            "multi" => HintMode::Multi,
            _ => HintMode::Single,
        };
        let algorithm = match algorithm.trim().to_lowercase().as_str() {
            "vision" => HintAlgorithm::Vision,
            "contour" => HintAlgorithm::Contour,
            _ => HintAlgorithm::Segment,
        };
        let scope = match scope.trim().to_lowercase().as_str() {
            "screen" => HintScope::Screen,
            _ => HintScope::Window,
        };
        Self {
            style: if style.trim().is_empty() { "classic" } else { style.trim() }.to_string(),
            mode,
            algorithm,
            scope,
        }
    }
}

// ---- 内部分类（映射 Bridge OUT_*；数值由 state.rs 定义，这里只给映射函数） ----

/// Hint 会话终态分类。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HintOutcome {
    /// 有效跳转完成（OUT_NONE）。
    Completed,
    /// 用户取消（OUT_NONE，与失败分类分开）。
    Cancelled,
    /// 前缀无匹配。
    NoMatch,
    /// 目标无效（句柄/坐标不可用）。
    InvalidTarget,
    /// 输入错误（非标签字符等）。
    InputError,
    /// 内部错误。
    InternalError,
}

/// 映射到 `state.rs` 的 `OUT_*` 码。
pub fn outcome_to_code(outcome: HintOutcome) -> i32 {
    match outcome {
        HintOutcome::Completed | HintOutcome::Cancelled => crate::state::OUT_NONE,
        HintOutcome::NoMatch => crate::state::OUT_NO_MATCH,
        HintOutcome::InvalidTarget => crate::state::OUT_INVALID_TARGET,
        HintOutcome::InputError => crate::state::OUT_INPUT_ERROR,
        HintOutcome::InternalError => crate::state::OUT_INTERNAL_ERROR,
    }
}

// ---- 会话状态机 ----

/// 会话运行态。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SessionState {
    /// 未开始。
    Idle,
    /// 已打开，等待前缀输入。
    Active,
    /// 唯一候选待激活（`index` 为候选下标）。
    Matched(usize),
    /// 终态：有效完成。
    Completed,
    /// 终态：用户取消。
    Cancelled,
    /// 终态：无匹配。
    NoMatch,
    /// 终态：目标无效。
    InvalidTarget,
    /// 终态：输入错误。
    InputError,
    /// 终态：内部错误。
    InternalError,
}

impl SessionState {
    pub fn is_terminal(&self) -> bool {
        matches!(
            self,
            SessionState::Completed
                | SessionState::Cancelled
                | SessionState::NoMatch
                | SessionState::InvalidTarget
                | SessionState::InputError
                | SessionState::InternalError
        )
    }

    pub fn outcome(&self) -> Option<HintOutcome> {
        Some(match self {
            SessionState::Completed => HintOutcome::Completed,
            SessionState::Cancelled => HintOutcome::Cancelled,
            SessionState::NoMatch => HintOutcome::NoMatch,
            SessionState::InvalidTarget => HintOutcome::InvalidTarget,
            SessionState::InputError => HintOutcome::InputError,
            SessionState::InternalError => HintOutcome::InternalError,
            SessionState::Idle | SessionState::Active | SessionState::Matched(_) => return None,
        })
    }
}

/// 候选采集 Provider 接口占位（Bug.md §3.3：vision/contour 只预留接口不实现）。
pub trait HintProvider {
    /// 采集候选（真机层负责 UIA/Segment/枚举；纯层只定义接口）。
    fn collect(&self) -> Vec<Candidate>;
}

/// 一个 Hint 会话。
#[derive(Debug, Clone)]
pub struct HintSession {
    options: HintOptions,
    candidates: Vec<Candidate>,
    matches: Vec<usize>,
    prefix: String,
    state: SessionState,
}

impl HintSession {
    /// 打开会话：候选传入前已归一化/剪裁；这里统一分配标签并进入 Active。
    pub fn open(candidates: Vec<Candidate>, options: HintOptions) -> Self {
        let mut candidates = candidates;
        assign_tags(&mut candidates);
        let matches = (0..candidates.len()).collect();
        let empty = candidates.is_empty();
        Self {
            options,
            candidates,
            matches,
            prefix: String::new(),
            state: if empty {
                SessionState::NoMatch
            } else {
                SessionState::Active
            },
        }
    }

    pub fn state(&self) -> &SessionState {
        &self.state
    }

    pub fn options(&self) -> &HintOptions {
        &self.options
    }

    /// 当前剩余候选下标快照（保持顺序）。
    pub fn current_matches(&self) -> &[usize] {
        &self.matches
    }

    /// 当前候选只读切片。
    pub fn candidates(&self) -> &[Candidate] {
        &self.candidates
    }

    /// 追加一个标签字符；非标签字符归入 InputError 且不改写前缀。
    pub fn push_char(&mut self, ch: char) -> &SessionState {
        match &self.state {
            SessionState::Active | SessionState::Matched(_) => {}
            _ => return &self.state,
        }

        let charset = crate::hint_tag::DEFAULT_CHARS;
        if !charset.contains(&(ch as u8)) {
            self.state = SessionState::InputError;
            return &self.state;
        }

        self.prefix.push(ch);
        let filtered: Vec<usize> = self
            .candidates
            .iter()
            .enumerate()
            .filter(|(_, c)| c.tag.starts_with(&self.prefix))
            .map(|(i, _)| i)
            .collect();

        self.matches = filtered;
        self.state = match self.matches.len() {
            0 => SessionState::NoMatch,
            1 => SessionState::Matched(self.matches[0]),
            _ => SessionState::Active,
        };
        &self.state
    }

    /// 退格：回退一个字符并重新过滤；前缀为空时保持 Active 空前缀。
    pub fn backspace(&mut self) -> &SessionState {
        match self.state {
            SessionState::Active | SessionState::Matched(_) => {}
            _ => return &self.state,
        }
        self.prefix.pop();

        let filtered: Vec<usize> = if self.prefix.is_empty() {
            (0..self.candidates.len()).collect()
        } else {
            self.candidates
                .iter()
                .enumerate()
                .filter(|(_, c)| c.tag.starts_with(&self.prefix))
                .map(|(i, _)| i)
                .collect()
        };

        self.matches = filtered;
        self.state = match self.matches.len() {
            0 => SessionState::NoMatch,
            1 => SessionState::Matched(self.matches[0]),
            _ => SessionState::Active,
        };
        &self.state
    }

    /// 用户取消（Esc / 离开）。
    pub fn cancel(&mut self) -> &SessionState {
        if !self.state.is_terminal() {
            self.state = SessionState::Cancelled;
        }
        &self.state
    }

    /// 激活当前唯一候选；`index` 与当前唯一候选不一致则记 InvalidTarget。
    pub fn activate(&mut self, index: usize) -> &SessionState {
        match self.state {
            SessionState::Matched(only) if only == index => {
                self.state = SessionState::Completed;
            }
            _ => self.state = SessionState::InvalidTarget,
        }
        &self.state
    }

    /// 显式标记内部错误（真机采集/注入失败等兜底）。
    pub fn fail_internal(&mut self) -> &SessionState {
        if !self.state.is_terminal() {
            self.state = SessionState::InternalError;
        }
        &self.state
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample() -> Vec<Candidate> {
        vec![
            Candidate::point(10, 10, 0),
            Candidate::point(20, 10, 0),
            Candidate::point(10, 20, 0),
            Candidate::point(20, 20, 0),
        ]
    }

    #[test]
    fn open_assigns_tags_and_stays_active() {
        let s = HintSession::open(sample(), HintOptions::default());
        assert_eq!(*s.state(), SessionState::Active);
        assert_eq!(s.current_matches().len(), 4);
        assert!(s.candidates().iter().all(|c| !c.tag.is_empty()));
    }

    #[test]
    fn narrows_to_single_then_activates_completed() {
        let mut s = HintSession::open(sample(), HintOptions::default());
        // 4 个候选标签：aa, ab, ac, ad；首字符 'a' 剩全部，第二位 'a' 锁定 aa。
        let _ = s.push_char('a');
        assert_eq!(s.current_matches().len(), 4);
        assert!(matches!(s.state(), SessionState::Active));
        let _ = s.push_char('a');
        let only = match s.state() {
            SessionState::Matched(i) => *i,
            other => panic!("expected matched, got {:?}", other),
        };
        s.activate(only);
        assert_eq!(*s.state(), SessionState::Completed);
        assert_eq!(outcome_to_code(s.state().outcome().unwrap()), crate::state::OUT_NONE);
    }

    #[test]
    fn zero_match_is_no_match_terminal() {
        let mut s = HintSession::open(sample(), HintOptions::default());
        let _ = s.push_char(';'); // 无候选以 ';' 开头
        assert_eq!(*s.state(), SessionState::NoMatch);
        assert!(s.state().is_terminal());
        assert_eq!(outcome_to_code(s.state().outcome().unwrap()), crate::state::OUT_NO_MATCH);
    }

    #[test]
    fn backspace_restores_matches() {
        let mut s = HintSession::open(sample(), HintOptions::default());
        let _ = s.push_char('a');
        let _ = s.push_char('a');
        assert_eq!(s.current_matches().len(), 1);
        let _ = s.backspace();
        assert_eq!(s.current_matches().len(), 4);
        assert_eq!(*s.state(), SessionState::Active);
    }

    #[test]
    fn unknown_char_is_input_error_and_keeps_prefix() {
        let mut s = HintSession::open(sample(), HintOptions::default());
        let _ = s.push_char('a');
        let _ = s.push_char('1');
        assert_eq!(*s.state(), SessionState::InputError);
        assert_eq!(outcome_to_code(s.state().outcome().unwrap()), crate::state::OUT_INPUT_ERROR);
    }

    #[test]
    fn cancel_is_separate_from_failure_codes() {
        let mut s = HintSession::open(sample(), HintOptions::default());
        let _ = s.cancel();
        assert_eq!(*s.state(), SessionState::Cancelled);
        assert_eq!(outcome_to_code(s.state().outcome().unwrap()), crate::state::OUT_NONE);
    }

    #[test]
    fn activate_mismatch_is_invalid_target() {
        let mut s = HintSession::open(sample(), HintOptions::default());
        let _ = s.push_char('a');
        let _ = s.push_char('a');
        let _ = s.activate(999);
        assert_eq!(*s.state(), SessionState::InvalidTarget);
        assert_eq!(outcome_to_code(s.state().outcome().unwrap()), crate::state::OUT_INVALID_TARGET);
    }

    #[test]
    fn options_parse_fallback_and_known_values() {
        let o = HintOptions::parse("gold", "multi", "vision", "screen");
        assert_eq!(o.style, "gold");
        assert_eq!(o.mode, HintMode::Multi);
        assert_eq!(o.algorithm, HintAlgorithm::Vision);
        assert_eq!(o.scope, HintScope::Screen);
        let d = HintOptions::parse("", "", "bogus", "bogus");
        assert_eq!(d, HintOptions::default());
    }

    #[test]
    fn empty_candidates_open_as_no_match() {
        let s = HintSession::open(Vec::new(), HintOptions::default());
        assert_eq!(*s.state(), SessionState::NoMatch);
    }
}
