//! native_runtime.dll —— Rust 运行时对外 Bridge（Phase 2.3）
//!
//! ## 对外 C ABI（全部 `extern "C"`；x64 下即 Windows x64 调用约定，AHK 用 `Cdecl` 调）
//!
//! | 函数 | 语义 |
//! |---|---|
//! | `native_runtime_version() -> *const u8` | 版本串（nul 结尾，静态串，无需释放） |
//! | `native_runtime_ping() -> i32` | 探活桩，0 = 已加载 |
//! | `native_runtime_start(config_json, config_len) -> i32` | 启动运行时；config 可空（默认配置） |
//! | `native_runtime_stop() -> i32` | 停止并清空会话登记表；可再次 Start |
//! | `native_runtime_update_config(config_json, config_len) -> i32` | 热更配置；要求已 Start |
//! | `native_runtime_set_notify(hwnd, msg) -> i32` | 注册 Rust→AHK 通知目标（hwnd=null 清空） |
//! | `native_runtime_submit(kind, payload_json, payload_len, session_id_out) -> i32` | 提交一个会话，写出新 Session ID |
//! | `native_runtime_cancel(session_id) -> i32` | 取消会话（仅 Pending 可取消） |
//! | `native_runtime_finish(session_id, result, error, handle) -> i32` | 结束会话（仅 Pending 可结束）；result/error 见 state.rs |
//! | `native_runtime_query_result(session_id, out_result, out_error, out_handle) -> i32` | 完成通知后读取最终结果（不轮询） |
//! | `native_runtime_session_status(session_id) -> i32` | 只读状态查询（诊断用；完成通知走 2.4） |
//! | `native_runtime_stats(out_started, out_sessions) -> i32` | 资源计数快照（诊断/无泄漏观测） |
//! | `native_runtime_free_string(ptr) -> i32` | 释放 Rust 交出的字符串（2.4 起有串出参） |
//!
//! ## 约定（沿用 acc-model / segment）
//! - 错误码见 `state.rs`：0 成功；负数为各类失败；panic 兜底为 `ERR_INTERNAL`，**绝不跨 FFI 展开**。
//! - 入参字符串为 UTF-8、nul 结尾；`config_len` / `payload_len` 目前仅作预留，解析以 nul 结尾为准。
//! - 指针所有权：Rust 拥有其交出的结果串，AHK 各释放一次；`session_id`/出参指针由 AHK 分配。
//! - 本阶段不创建后台线程、不装钩子；所有调用在调用方线程同步执行，`Mutex` 保护登记表。

mod state;
mod wheel;
mod mouse_axis;
mod mouse_tick;
mod dragwin;
mod button_state;
mod hint_candidate;
mod hint_tag;
mod hint_grid;
mod hint_session;
#[cfg(windows)]
mod hint_render;

use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_void};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::MutexGuard;

use state::{
    ERR_INTERNAL, ERR_INVALID_STATE, ERR_NOT_STARTED, ERR_NULL, ERR_OK, ERR_UNKNOWN_SESSION,
    RUNTIME,
};

/// 读取 nul 结尾的 UTF-8 字符串；指针为 null 时返回 None。
unsafe fn read_cstr(ptr: *const c_char, _len: u32) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    Some(CStr::from_ptr(ptr).to_string_lossy().into_owned())
}

/// 取内部锁；中毒（另一线程 panic 持锁）兜底为内部错误，不抛过 FFI。
fn lock_inner() -> Result<MutexGuard<'static, state::RuntimeInner>, i32> {
    match RUNTIME.inner.lock() {
        Ok(g) => Ok(g),
        Err(_) => Err(ERR_INTERNAL),
    }
}

/// 版本串（nul 结尾），AHK 用它探活。
///
/// 版本号只维护在 `Cargo.toml`，通过 `CARGO_PKG_VERSION` 编译期注入，
/// 避免 Cargo 包版本与 FFI 静态字符串再次漂移。
#[no_mangle]
pub extern "C" fn native_runtime_version() -> *const u8 {
    static V: &[u8] = concat!("native_runtime ", env!("CARGO_PKG_VERSION"), "\0").as_bytes();
    V.as_ptr()
}

/// 探活桩：返回 0 表示 Bridge 已加载。
#[no_mangle]
pub extern "C" fn native_runtime_ping() -> i32 {
    catch_unwind(AssertUnwindSafe(|| 0_i32)).unwrap_or(ERR_INTERNAL)
}

/// 启动运行时。重复 Start 返回 `ERR_INVALID_STATE`；未 Start 时其余命令返回 `ERR_NOT_STARTED`。
#[no_mangle]
pub unsafe extern "C" fn native_runtime_start(
    config_json: *const c_char,
    config_len: u32,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let mut inner = match lock_inner() {
            Ok(g) => g,
            Err(c) => return c,
        };
        if inner.started {
            return ERR_INVALID_STATE;
        }
        inner.config = read_cstr(config_json, config_len).unwrap_or_default();
        inner.sessions.clear();
        inner.next_id = 1;
        inner.started = true;
        ERR_OK
    }))
    .unwrap_or(ERR_INTERNAL)
}

/// 停止运行时并清空会话/配置/通知目标；未 Start 返回 `ERR_NOT_STARTED`。
#[no_mangle]
pub extern "C" fn native_runtime_stop() -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let mut inner = match lock_inner() {
            Ok(g) => g,
            Err(c) => return c,
        };
        if !inner.started {
            return ERR_NOT_STARTED;
        }
        inner.reset();
        inner.started = false;
        ERR_OK
    }))
    .unwrap_or(ERR_INTERNAL)
}

/// 注册 Rust→AHK 通知目标：终态时向 `hwnd` 发 `msg`，wParam = Session ID。
/// `hwnd` 传 null 表示清空通知目标。不要求已 Start。
#[no_mangle]
pub extern "C" fn native_runtime_set_notify(hwnd: *mut c_void, msg: u32) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let mut inner = match lock_inner() {
            Ok(g) => g,
            Err(c) => return c,
        };
        inner.set_notify(hwnd as isize, msg);
        ERR_OK
    }))
    .unwrap_or(ERR_INTERNAL)
}

/// 热更配置；要求已 Start，配置指针不可为空。
#[no_mangle]
pub unsafe extern "C" fn native_runtime_update_config(
    config_json: *const c_char,
    config_len: u32,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let mut inner = match lock_inner() {
            Ok(g) => g,
            Err(c) => return c,
        };
        if !inner.started {
            return ERR_NOT_STARTED;
        }
        if config_json.is_null() {
            return ERR_NULL;
        }
        inner.config = read_cstr(config_json, config_len).unwrap_or_default();
        ERR_OK
    }))
    .unwrap_or(ERR_INTERNAL)
}

/// 提交会话：写出新的 Session ID（>0）。payload 可为空（无附加载荷）。
#[no_mangle]
pub unsafe extern "C" fn native_runtime_submit(
    kind: u32,
    payload_json: *const c_char,
    payload_len: u32,
    session_id_out: *mut u64,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let mut inner = match lock_inner() {
            Ok(g) => g,
            Err(c) => return c,
        };
        if !inner.started {
            return ERR_NOT_STARTED;
        }
        if session_id_out.is_null() {
            return ERR_NULL;
        }
        // 载荷原文本轮仅读取占位，后续阶段做结构化解析。
        let _ = read_cstr(payload_json, payload_len);
        let id = inner.submit(kind);
        *session_id_out = id;
        ERR_OK
    }))
    .unwrap_or(ERR_INTERNAL)
}

/// 取消会话；未知 ID 返回 `ERR_UNKNOWN_SESSION`；终态返回 `ERR_INVALID_STATE`。
#[no_mangle]
pub extern "C" fn native_runtime_cancel(session_id: u64) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let mut inner = match lock_inner() {
            Ok(g) => g,
            Err(c) => return c,
        };
        if !inner.started {
            return ERR_NOT_STARTED;
        }
        inner.cancel(session_id).map(|_| ERR_OK).unwrap_or_else(|c| c)
    }))
    .unwrap_or(ERR_INTERNAL)
}

/// 结束会话（Pending → 终态）。`result` 0/1；`error` 见 `OUT_*`。
#[no_mangle]
pub extern "C" fn native_runtime_finish(
    session_id: u64,
    result: i32,
    error: i32,
    handle: u64,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let mut inner = match lock_inner() {
            Ok(g) => g,
            Err(c) => return c,
        };
        if !inner.started {
            return ERR_NOT_STARTED;
        }
        inner.finish(session_id, result, error, handle).map(|_| ERR_OK).unwrap_or_else(|c| c)
    }))
    .unwrap_or(ERR_INTERNAL)
}

/// 读取最终结果；要求已 Start、出参指针非空、ID 存在。QueryResult 只在完成通知后调用。
#[no_mangle]
pub unsafe extern "C" fn native_runtime_query_result(
    session_id: u64,
    out_result: *mut i32,
    out_error: *mut i32,
    out_handle: *mut u64,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let inner = match lock_inner() {
            Ok(g) => g,
            Err(c) => return c,
        };
        if !inner.started {
            return ERR_NOT_STARTED;
        }
        if out_result.is_null() || out_error.is_null() || out_handle.is_null() {
            return ERR_NULL;
        }
        let s = match inner.sessions.get(&session_id) {
            Some(s) => s,
            None => return ERR_UNKNOWN_SESSION,
        };
        *out_result = s.result;
        *out_error = s.error;
        *out_handle = s.handle;
        ERR_OK
    }))
    .unwrap_or(ERR_INTERNAL)
}

/// 只读状态查询（诊断用）；未知 ID 返回 `ERR_UNKNOWN_SESSION`。
#[no_mangle]
pub extern "C" fn native_runtime_session_status(session_id: u64) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let inner = match lock_inner() {
            Ok(g) => g,
            Err(c) => return c,
        };
        if !inner.started {
            return ERR_NOT_STARTED;
        }
        inner.status(session_id).unwrap_or_else(|c| c)
    }))
    .unwrap_or(ERR_INTERNAL)
}

/// 资源计数快照：`out_started`(0/1)、`out_sessions`(当前会话数)。供重复 Start/Stop 无泄漏观测。
#[no_mangle]
pub unsafe extern "C" fn native_runtime_stats(
    out_started: *mut i32,
    out_sessions: *mut u64,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let inner = match lock_inner() {
            Ok(g) => g,
            Err(c) => return c,
        };
        if out_started.is_null() || out_sessions.is_null() {
            return ERR_NULL;
        }
        let (started, sessions, _) = inner.snapshot();
        *out_started = started as i32;
        *out_sessions = sessions as u64;
        ERR_OK
    }))
    .unwrap_or(ERR_INTERNAL)
}

/// 释放 Rust 交出的字符串（2.4 起有串出参；本轮先就位约定）。
#[no_mangle]
pub unsafe extern "C" fn native_runtime_free_string(ptr: *mut c_char) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if !ptr.is_null() {
            drop(CString::from_raw(ptr));
        }
        ERR_OK
    }))
    .unwrap_or(ERR_INTERNAL)
}

#[cfg(test)]
mod version_tests {
    use super::*;
    use std::ffi::CStr;

    #[test]
    fn version_string_matches_cargo_package() {
        let raw = native_runtime_version();
        assert!(!raw.is_null());
        let version = unsafe { CStr::from_ptr(raw as *const c_char) }
            .to_str()
            .expect("version must be valid UTF-8");
        assert_eq!(
            version,
            concat!("native_runtime ", env!("CARGO_PKG_VERSION"))
        );
    }
}
