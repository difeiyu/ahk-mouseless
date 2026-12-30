//! Bridge 内部状态与会话状态机（Phase 2.3）。
//!
//! ## 会话状态机
//!
//! ```text
//!                submit()
//!   ─────────────────────▶ [PENDING]
//!                            │  finish(0, 0, …) 有效完成
//!                            ├──────────────▶ [COMPLETED]
//!                            │  cancel() 用户取消
//!                            ├──────────────▶ [CANCELLED]
//!                            │  finish(1, <outcome>, …) 异常/未完成
//!                            └──────────────▶ [FAILED]
//!
//!   终态（COMPLETED / CANCELLED / FAILED）：再 cancel/finish 返回 INVALID_STATE。
//! ```
//!
//! ## 结果语义（对齐 Bug.md §3.4）
//! - `result`（AHK 可见）：`0` 有效完成，AHK 接管进鼠标模式；`1` 取消/未完成，静默退出记日志。
//! - `error`（内部分类）：`NoMatch / InvalidTarget / InputError / InternalError`，
//!   与用户取消（CANCELLED）分开记录，不允许混成同一种内部状态。
//!
//! ## 线程模型（2.5 现状）
//! 所有 FFI 调用在调用方线程同步执行，一把 `Mutex` 保护登记表；bridge 阶段**不预建后台线程**
//! （无钩子/无异步工作可泵）。工作线程与消息循环随具体子系统在 Phase 3（输入/鼠标）、
//! Phase 4（事件）引入，不提前为未来需求起线程。Rust→AHK 通知在 2.4。

use std::collections::HashMap;
use std::sync::Mutex;

#[cfg(windows)]
use windows::Win32::Foundation::{HWND, LPARAM, WPARAM};
#[cfg(windows)]
use windows::Win32::UI::WindowsAndMessaging::PostMessageW;

// ---- FFI 错误码（AHK 侧按同一表判定；新增码只追加，不复用已用编号） ----
/// 成功。
pub const ERR_OK: i32 = 0;
/// 入参非法：空指针 / 越界枚举 / 非法结果码。
pub const ERR_NULL: i32 = -1;
/// 运行时尚未 Start（或已 Stop）。
pub const ERR_NOT_STARTED: i32 = -2;
/// 找不到对应 Session ID。
pub const ERR_UNKNOWN_SESSION: i32 = -3;
/// 当前状态不允许该迁移（重复 Start、对终态会话再 cancel/finish）。
pub const ERR_INVALID_STATE: i32 = -4;
/// 内部错误 / panic 兜底（绝不把 panic 抛过 FFI）。
pub const ERR_INTERNAL: i32 = -5;

// ---- 会话状态 ----
/// 已提交、等待完成。
pub const ST_PENDING: i32 = 0;
/// 有效完成（终态）。
pub const ST_COMPLETED: i32 = 1;
/// 用户取消（终态）。
pub const ST_CANCELLED: i32 = 2;
/// 异常/未完成（终态，`error` 字段细分）。
pub const ST_FAILED: i32 = 3;

// ---- AHK 可见结果码 ----
/// 有效完成。
pub const RESULT_OK: i32 = 0;
/// 取消或未完成。
pub const RESULT_INCOMPLETE: i32 = 1;

// ---- 内部分类（session.error） ----
/// 无分类（有效完成 / 用户取消）。
pub const OUT_NONE: i32 = 0;
/// 无匹配目标。
pub const OUT_NO_MATCH: i32 = 1;
/// 目标无效。
pub const OUT_INVALID_TARGET: i32 = 2;
/// 输入错误。
pub const OUT_INPUT_ERROR: i32 = 3;
/// 内部错误。
pub const OUT_INTERNAL_ERROR: i32 = 4;

/// 判断是否终态。
fn is_terminal(status: i32) -> bool {
    matches!(status, ST_COMPLETED | ST_CANCELLED | ST_FAILED)
}

/// 校验内部分类码合法。
fn valid_outcome(error: i32) -> bool {
    matches!(error, OUT_NONE | OUT_NO_MATCH | OUT_INVALID_TARGET | OUT_INPUT_ERROR | OUT_INTERNAL_ERROR)
}

/// 一个会话记录。
#[derive(Default, Clone)]
#[allow(dead_code)] // id/kind 供后续阶段（业务种类枚举、诊断）消费
pub struct Session {
    pub id: u64,
    /// 业务种类（如 hint / mouse / events）；后续阶段枚举化。
    pub kind: u32,
    pub status: i32,
    pub result: i32,
    pub error: i32,
    /// 结果句柄（复杂结果走 ABI 读取/释放，2.4 起填充）。
    pub handle: u64,
}

#[derive(Default)]
pub struct RuntimeInner {
    pub started: bool,
    /// 下一个分配的 Session ID；0 保留为无效值。单调递增，Stop 后才复位。
    pub next_id: u64,
    pub sessions: HashMap<u64, Session>,
    /// 最近一次配置原文（UTF-8），后续阶段做结构化解析。
    pub config: String,
    /// Rust→AHK 通知目标：窗口句柄（0 = 未注册）与消息号。
    pub notify_hwnd: isize,
    pub notify_msg: u32,
}

/// 向 AHK 通知窗口 PostMessage 一次性完成通知。
/// wParam 携带 Session ID；result/error/handle 由 AHK 收到通知后走 QueryResult 读取。
#[cfg(windows)]
fn post_notify(hwnd: isize, msg: u32, id: u64) {
    if hwnd == 0 {
        return;
    }
    let _ = unsafe {
        PostMessageW(
            Some(HWND(hwnd as *mut core::ffi::c_void)),
            msg,
            WPARAM(id as usize),
            LPARAM(0),
        )
    };
}

#[cfg(not(windows))]
fn post_notify(_hwnd: isize, _msg: u32, _id: u64) {}

impl RuntimeInner {
    /// 提交一个 Pending 会话，返回新分配的 ID（>0）。
    pub fn submit(&mut self, kind: u32) -> u64 {
        let id = self.next_id;
        self.next_id += 1;
        self.sessions.insert(
            id,
            Session {
                id,
                kind,
                status: ST_PENDING,
                result: RESULT_OK,
                error: OUT_NONE,
                handle: 0,
            },
        );
        id
    }

    /// 注册 Rust→AHK 通知目标；`hwnd=0` 表示清空。
    pub fn set_notify(&mut self, hwnd: isize, msg: u32) {
        self.notify_hwnd = hwnd;
        self.notify_msg = msg;
    }

    /// 释放运行时持有的全部会话/配置/通知目标，复位 ID 计数（Stop 调用）。
    pub fn reset(&mut self) {
        self.sessions.clear();
        self.config.clear();
        self.notify_hwnd = 0;
        self.notify_msg = 0;
        self.next_id = 1;
    }

    /// 只读快照：(是否已启动, 会话数, 下一个 ID)。供句柄/资源计数可观测。
    pub fn snapshot(&self) -> (bool, usize, u64) {
        (self.started, self.sessions.len(), self.next_id)
    }

    /// 取消会话：仅 Pending 可迁移到 CANCELLED。
    pub fn cancel(&mut self, id: u64) -> Result<(), i32> {
        let s = self.sessions.get_mut(&id).ok_or(ERR_UNKNOWN_SESSION)?;
        if is_terminal(s.status) {
            return Err(ERR_INVALID_STATE);
        }
        s.status = ST_CANCELLED;
        s.result = RESULT_INCOMPLETE;
        s.error = OUT_NONE;
        post_notify(self.notify_hwnd, self.notify_msg, id);
        Ok(())
    }

    /// 结束会话：仅 Pending 可迁移到终态。
    /// `result` 合法值 0/1；`error` 合法值见 OUT_*。
    pub fn finish(&mut self, id: u64, result: i32, error: i32, handle: u64) -> Result<(), i32> {
        if result != RESULT_OK && result != RESULT_INCOMPLETE {
            return Err(ERR_NULL);
        }
        if !valid_outcome(error) {
            return Err(ERR_NULL);
        }
        let s = self.sessions.get_mut(&id).ok_or(ERR_UNKNOWN_SESSION)?;
        if is_terminal(s.status) {
            return Err(ERR_INVALID_STATE);
        }
        s.result = result;
        s.error = error;
        s.handle = handle;
        s.status = if result == RESULT_OK && error == OUT_NONE {
            ST_COMPLETED
        } else {
            ST_FAILED
        };
        post_notify(self.notify_hwnd, self.notify_msg, id);
        Ok(())
    }

    /// 只读查询会话状态（诊断用；真实完成通知走 2.4 PostMessage，不轮询）。
    pub fn status(&self, id: u64) -> Result<i32, i32> {
        self.sessions
            .get(&id)
            .map(|s| s.status)
            .ok_or(ERR_UNKNOWN_SESSION)
    }
}

pub struct RuntimeGuard {
    pub inner: Mutex<RuntimeInner>,
}

/// 全局唯一运行时实例。工作线程/钩子随子系统引入后，生命周期与它对齐。
pub static RUNTIME: std::sync::LazyLock<RuntimeGuard> =
    std::sync::LazyLock::new(|| RuntimeGuard {
        inner: Mutex::new(RuntimeInner::default()),
    });
