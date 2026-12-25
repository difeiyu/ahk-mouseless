//! acc_model.dll —— 把 `acc_model.rs` 暴露成 C ABI，给 AutoHotkey 用。
//!
//! ## 为什么是"外部驱动 tick"
//!
//! `acc_model.rs` 自带一个 6ms 的后台线程，位移通过 `ActionFn` 回调发出去。
//! 那个回调跑在 **Rust 自己的线程**里；AHK 的函数对象 / 任何 Send 都不是线程安全的，
//! 跨线程回调进来必崩。所以这里先 `set_external_tick(true)` 关掉后台线程，
//! 由 AHK 的 `SetTimer` 调 `acc_tick()`，位移直接从出参拿 —— 全程一根线程，
//! 不回调、不跨线程、不加锁跨越 FFI。
//!
//! ## 导出（全部 `extern "C"`，x64 下即 Windows 默认调用约定）
//!
//! | 函数 | 作用 |
//! |---|---|
//! | `acc_version() -> *const u8` | 版本号（nul 结尾），AHK 用它探活 |
//! | `acc_new(rh, rv, max) -> *mut Handle` | 建模型；rh/rv = 加速度基准，max = 速度上限 px/s |
//! | `acc_free(h)` | 释放 |
//! | `acc_press(h, dir)` / `acc_release(h, dir)` | dir: 0 左 / 1 右 / 2 上 / 3 下 |
//! | `acc_refresh(h, dir)` | 按住不放时每轮喂一次"键还按着"的证据（防 20s 上限误停） |
//! | `acc_tick(h, *dx, *dy) -> phase` | 推进一步；返回 0 无 / 1 启动 / 2 移动 / 3 停 / 4 横向同按 / 5 纵向同按 |
//! | `acc_stop(h)` | 立刻停（清速度） |
//! | `acc_set(h, rh, rv, max)` | 改倍率（慢速档就是乘 0.2 再调这个） |
//! | `acc_set_max_active_ms(h, ms)` | 多久没有按键证据就自动停（默认 20000） |
//! | `acc_alive(h) -> i32` | 模型是否还在跑 |
//!
//! 所有函数对空指针 / panic 都做了兜底，绝不把异常抛回 AHK（跨 FFI 展开是 UB）。

#[path = "../acc_model.rs"]
mod acc_model;

use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, Once};
use std::time::Duration;

use acc_model::AccModel2D;

static INIT: Once = Once::new();

const PH_NONE: i32 = 0;
const PH_START: i32 = 1;
const PH_MOVE: i32 = 2;
const PH_STOP: i32 = 3;
const PH_HMID: i32 = 4;
const PH_VMID: i32 = 5;

fn phase_code(p: &str) -> i32 {
    match p {
        "启动" => PH_START,
        "MOVE" => PH_MOVE,
        "STOP" => PH_STOP,
        "H_MIDKEY" => PH_HMID,
        "V_MIDKEY" => PH_VMID,
        _ => PH_NONE,
    }
}

#[derive(Default)]
struct Sink {
    dx: i32,
    dy: i32,
    phase: i32,
}

/// AHK 手里的那个 `Ptr` 就是它。
pub struct Handle {
    model: AccModel2D,
    sink: Arc<Mutex<Sink>>,
    alive: AtomicBool,
}

#[no_mangle]
pub extern "C" fn acc_version() -> *const u8 {
    static V: &[u8] = b"acc_model 1.0.0\0";
    V.as_ptr()
}

/// 建一个模型。`ratio_h` / `ratio_v` 越大越快：按住 1 秒的位移约等于 ratio 像素。
#[no_mangle]
pub extern "C" fn acc_new(ratio_h: f64, ratio_v: f64, max_speed: f64) -> *mut Handle {
    INIT.call_once(|| acc_model::set_external_tick(true));

    let sink = Arc::new(Mutex::new(Sink::default()));
    let s2 = Arc::clone(&sink);
    let action: Arc<acc_model::ActionFn> = Arc::new(move |dx: i32, dy: i32, phase: &str| {
        if let Ok(mut s) = s2.lock() {
            s.dx += dx;
            s.dy += dy;
            let c = phase_code(phase);
            if c != PH_NONE {
                s.phase = c;
            }
        }
    });

    let model = AccModel2D::new(action, ratio_h, ratio_v, max_speed);
    Box::into_raw(Box::new(Handle {
        model,
        sink,
        alive: AtomicBool::new(false),
    }))
}

#[no_mangle]
pub unsafe extern "C" fn acc_free(h: *mut Handle) {
    if h.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let _ = Box::from_raw(h);
    }));
}

#[no_mangle]
pub unsafe extern "C" fn acc_press(h: *mut Handle, dir: i32) -> i32 {
    if h.is_null() {
        return -1;
    }
    let h = &*h;
    catch_unwind(AssertUnwindSafe(|| {
        match dir {
            0 => h.model.press_left(),
            1 => h.model.press_right(),
            2 => h.model.press_up(),
            3 => h.model.press_down(),
            _ => return -1,
        }
        h.alive.store(true, Ordering::SeqCst);
        0
    }))
    .unwrap_or(-1)
}

#[no_mangle]
pub unsafe extern "C" fn acc_release(h: *mut Handle, dir: i32) -> i32 {
    if h.is_null() {
        return -1;
    }
    let h = &*h;
    catch_unwind(AssertUnwindSafe(|| {
        match dir {
            0 => h.model.release_left(),
            1 => h.model.release_right(),
            2 => h.model.release_up(),
            3 => h.model.release_down(),
            _ => return -1,
        }
        0
    }))
    .unwrap_or(-1)
}

/// 按键还按着（自动重复 / 每轮轮询）—— 刷新"证据时间"，顺带补满步数预算。
#[no_mangle]
pub unsafe extern "C" fn acc_refresh(h: *mut Handle, dir: i32) -> i32 {
    if h.is_null() || !(0..4).contains(&dir) {
        return -1;
    }
    let h = &*h;
    catch_unwind(AssertUnwindSafe(|| {
        h.model.refresh_direction(dir as usize);
        0
    }))
    .unwrap_or(-1)
}

/// 推进一步，位移写进 `*dx` / `*dy`。返回值是阶段码。
#[no_mangle]
pub unsafe extern "C" fn acc_tick(h: *mut Handle, dx: *mut i32, dy: *mut i32) -> i32 {
    if h.is_null() {
        return PH_NONE;
    }
    let h = &*h;

    let r = catch_unwind(AssertUnwindSafe(|| {
        if let Ok(mut s) = h.sink.lock() {
            *s = Sink::default();
        }
        h.model.tick_once();
        let mut out = (0i32, 0i32, PH_NONE);
        if let Ok(s) = h.sink.lock() {
            out = (s.dx, s.dy, s.phase);
        }
        out
    }));

    let (ox, oy, ph) = match r {
        Ok(v) => v,
        Err(_) => {
            h.alive.store(false, Ordering::SeqCst);
            return PH_STOP;
        }
    };

    if ph == PH_STOP || ph == PH_HMID || ph == PH_VMID {
        h.alive.store(false, Ordering::SeqCst);
    }
    if !dx.is_null() {
        *dx = ox;
    }
    if !dy.is_null() {
        *dy = oy;
    }
    ph
}

#[no_mangle]
pub unsafe extern "C" fn acc_stop(h: *mut Handle) -> i32 {
    if h.is_null() {
        return -1;
    }
    let h = &*h;
    catch_unwind(AssertUnwindSafe(|| {
        h.model.stop();
        h.alive.store(false, Ordering::SeqCst);
        0
    }))
    .unwrap_or(-1)
}

#[no_mangle]
pub unsafe extern "C" fn acc_set(h: *mut Handle, ratio_h: f64, ratio_v: f64, max_speed: f64) -> i32 {
    if h.is_null() {
        return -1;
    }
    let h = &*h;
    catch_unwind(AssertUnwindSafe(|| {
        h.model.set_ratios(ratio_h, ratio_v, max_speed);
        0
    }))
    .unwrap_or(-1)
}

#[no_mangle]
pub unsafe extern "C" fn acc_set_max_active_ms(h: *mut Handle, ms: u32) -> i32 {
    if h.is_null() {
        return -1;
    }
    let h = &*h;
    catch_unwind(AssertUnwindSafe(|| {
        h.model.set_max_active(Duration::from_millis(ms as u64));
        0
    }))
    .unwrap_or(-1)
}

#[no_mangle]
pub unsafe extern "C" fn acc_alive(h: *mut Handle) -> i32 {
    if h.is_null() {
        return 0;
    }
    let h = &*h;
    if h.alive.load(Ordering::SeqCst) {
        1
    } else {
        0
    }
}
