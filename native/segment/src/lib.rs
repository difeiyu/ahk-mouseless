mod api;
mod capture;
mod config;
mod geometry;
mod segment;

use std::ffi::{CStr, CString};
use std::os::raw::c_char;

#[no_mangle]
pub extern "C" fn segment_version() -> *mut c_char {
    CString::new(env!("CARGO_PKG_VERSION")).unwrap().into_raw()
}

/// Input: UTF-8 JSON config.
/// Output: UTF-8 JSON response. Caller must release it with segment_free_string().
#[no_mangle]
pub unsafe extern "C" fn segment_detect_json(config_json: *const c_char) -> *mut c_char {
    let result = std::panic::catch_unwind(|| {
        if config_json.is_null() {
            return api::error_json("config_json is null");
        }
        let input = CStr::from_ptr(config_json).to_string_lossy();
        api::detect_json(&input)
    })
    .unwrap_or_else(|_| api::error_json("panic in segment engine"));

    CString::new(result.replace('\0', "")).unwrap().into_raw()
}

#[no_mangle]
pub unsafe extern "C" fn segment_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(CString::from_raw(ptr));
    }
}
