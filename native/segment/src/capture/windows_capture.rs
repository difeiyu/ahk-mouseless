use super::Captured;
use crate::{config::Config, geometry::Rect};
use image::{Rgba, RgbaImage};
use std::{mem, ptr};

type Hwnd = isize;
type Hdc = isize;
type Hbitmap = isize;
type Hgdobj = isize;
#[repr(C)]
#[derive(Clone, Copy, Default)]
struct WinRect {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
}
#[repr(C)]
struct BitmapInfoHeader {
    size: u32,
    width: i32,
    height: i32,
    planes: u16,
    bit_count: u16,
    compression: u32,
    size_image: u32,
    xppm: i32,
    yppm: i32,
    clr_used: u32,
    clr_important: u32,
}
#[repr(C)]
struct BitmapInfo {
    header: BitmapInfoHeader,
    colors: [u32; 3],
}
#[repr(C)]
struct MonitorInfo {
    size: u32,
    monitor: WinRect,
    work: WinRect,
    flags: u32,
}

#[link(name = "user32")]
extern "system" {
    fn GetDC(hwnd: Hwnd) -> Hdc;
    fn ReleaseDC(hwnd: Hwnd, dc: Hdc) -> i32;
    fn GetWindowRect(hwnd: Hwnd, rect: *mut WinRect) -> i32;
    fn GetSystemMetrics(index: i32) -> i32;
    fn EnumDisplayMonitors(
        dc: Hdc,
        clip: *const WinRect,
        callback: Option<unsafe extern "system" fn(isize, Hdc, *mut WinRect, isize) -> i32>,
        data: isize,
    ) -> i32;
    fn GetMonitorInfoW(monitor: isize, info: *mut MonitorInfo) -> i32;
    fn SetThreadDpiAwarenessContext(context: isize) -> isize;
    fn PrintWindow(hwnd: Hwnd, dc: Hdc, flags: u32) -> i32;
}
#[link(name = "gdi32")]
extern "system" {
    fn CreateCompatibleDC(dc: Hdc) -> Hdc;
    fn CreateCompatibleBitmap(dc: Hdc, width: i32, height: i32) -> Hbitmap;
    fn SelectObject(dc: Hdc, obj: Hgdobj) -> Hgdobj;
    fn BitBlt(
        dst: Hdc,
        x: i32,
        y: i32,
        w: i32,
        h: i32,
        src: Hdc,
        sx: i32,
        sy: i32,
        rop: u32,
    ) -> i32;
    fn PatBlt(dst: Hdc, x: i32, y: i32, w: i32, h: i32, rop: u32) -> i32;
    fn GetDIBits(
        dc: Hdc,
        bitmap: Hbitmap,
        start: u32,
        lines: u32,
        bits: *mut u8,
        info: *mut BitmapInfo,
        usage: u32,
    ) -> i32;
    fn DeleteObject(obj: Hgdobj) -> i32;
    fn DeleteDC(dc: Hdc) -> i32;
}
const SRCCOPY: u32 = 0x00CC0020;
const WHITENESS: u32 = 0x00FF0062;
const BI_RGB: u32 = 0;
const DIB_RGB_COLORS: u32 = 0;
const SM_XVIRTUALSCREEN: i32 = 76;
const SM_YVIRTUALSCREEN: i32 = 77;
const SM_CXVIRTUALSCREEN: i32 = 78;
const SM_CYVIRTUALSCREEN: i32 = 79;
const DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2: isize = -4;
/// PW_RENDERFULLCONTENT: render even for windows that BitBlt cannot see into
/// (Chromium/Electron, UWP, DirectComposition surfaces).
const PW_RENDERFULLCONTENT: u32 = 2;

unsafe extern "system" fn monitor_enum(hmon: isize, _: Hdc, _: *mut WinRect, data: isize) -> i32 {
    let out = &mut *(data as *mut Vec<Rect>);
    let mut mi: MonitorInfo = mem::zeroed();
    mi.size = mem::size_of::<MonitorInfo>() as u32;
    if GetMonitorInfoW(hmon, &mut mi) != 0 {
        out.push(Rect {
            x: mi.monitor.left,
            y: mi.monitor.top,
            width: (mi.monitor.right - mi.monitor.left).max(0) as u32,
            height: (mi.monitor.bottom - mi.monitor.top).max(0) as u32,
        });
    }
    1
}

/// Turn a memory bitmap into RGBA. `dc` only supplies the format; the bitmap
/// must not be selected into a DC while GetDIBits runs.
unsafe fn dib_image(dc: Hdc, bmp: Hbitmap, rect: Rect) -> Result<RgbaImage, String> {
    let mut info: BitmapInfo = mem::zeroed();
    info.header = BitmapInfoHeader {
        size: mem::size_of::<BitmapInfoHeader>() as u32,
        width: rect.width as i32,
        height: -(rect.height as i32),
        planes: 1,
        bit_count: 32,
        compression: BI_RGB,
        size_image: (rect.width * rect.height * 4) as u32,
        xppm: 0,
        yppm: 0,
        clr_used: 0,
        clr_important: 0,
    };
    let mut raw = vec![0u8; (rect.width * rect.height * 4) as usize];
    let got = GetDIBits(
        dc,
        bmp,
        0,
        rect.height,
        &mut raw[0],
        &mut info,
        DIB_RGB_COLORS,
    );
    if got != rect.height as i32 {
        return Err(format!(
            "GetDIBits returned {got} scanlines; expected {}",
            rect.height
        ));
    }
    let mut image = RgbaImage::new(rect.width, rect.height);
    for (i, p) in image.pixels_mut().enumerate() {
        let k = i * 4;
        *p = Rgba([raw[k + 2], raw[k + 1], raw[k], 255]);
    }
    Ok(image)
}

/// A PrintWindow call that reports success can still leave the bitmap empty for
/// some apps (minimised windows, protected surfaces). Reject near-uniform output
/// so the caller can fall back to a screen copy.
fn looks_blank(img: &RgbaImage) -> bool {
    let first = img.get_pixel(0, 0);
    let mut differing = 0usize;
    for p in img.pixels() {
        let d = (p[0] as i32 - first[0] as i32).abs()
            + (p[1] as i32 - first[1] as i32).abs()
            + (p[2] as i32 - first[2] as i32).abs();
        if d > 24 {
            differing += 1;
            if differing > 32 {
                return false;
            }
        }
    }
    true
}

/// Render the window into its own bitmap: the pixels belong to the target window
/// even when it is covered by other windows, its own Hint overlay, or the taskbar.
unsafe fn capture_window_pixels(hwnd: Hwnd, rect: Rect) -> Result<RgbaImage, String> {
    let screen = GetDC(0);
    if screen == 0 {
        return Err("GetDC failed".into());
    }
    let memdc = CreateCompatibleDC(screen);
    if memdc == 0 {
        ReleaseDC(0, screen);
        return Err("CreateCompatibleDC failed".into());
    }
    let bmp = CreateCompatibleBitmap(screen, rect.width as i32, rect.height as i32);
    if bmp == 0 {
        DeleteDC(memdc);
        ReleaseDC(0, screen);
        return Err("CreateCompatibleBitmap failed".into());
    }
    let old = SelectObject(memdc, bmp);
    // Windows 10/11 window rects include the invisible resize border, which
    // PrintWindow leaves untouched. White keeps that band out of segmentation.
    PatBlt(memdc, 0, 0, rect.width as i32, rect.height as i32, WHITENESS);
    let ok = PrintWindow(hwnd, memdc, PW_RENDERFULLCONTENT);
    SelectObject(memdc, old);
    let out = if ok != 0 {
        dib_image(screen, bmp, rect).and_then(|img| {
            if looks_blank(&img) {
                Err("PrintWindow produced a blank bitmap".to_string())
            } else {
                Ok(img)
            }
        })
    } else {
        Err("PrintWindow failed".into())
    };
    DeleteObject(bmp);
    DeleteDC(memdc);
    ReleaseDC(0, screen);
    out
}

/// Screen copy of a rectangle. Fast path, but it also copies whatever is drawn
/// on top of that rectangle.
unsafe fn capture_screen_pixels(rect: Rect) -> Result<RgbaImage, String> {
    let screen = GetDC(0);
    if screen == 0 {
        return Err("GetDC failed".into());
    }
    let memdc = CreateCompatibleDC(screen);
    if memdc == 0 {
        ReleaseDC(0, screen);
        return Err("CreateCompatibleDC failed".into());
    }
    let bmp = CreateCompatibleBitmap(screen, rect.width as i32, rect.height as i32);
    if bmp == 0 {
        DeleteDC(memdc);
        ReleaseDC(0, screen);
        return Err("CreateCompatibleBitmap failed".into());
    }
    let old = SelectObject(memdc, bmp);
    let ok = BitBlt(
        memdc,
        0,
        0,
        rect.width as i32,
        rect.height as i32,
        screen,
        rect.x,
        rect.y,
        SRCCOPY,
    );
    SelectObject(memdc, old);
    let out = if ok != 0 {
        dib_image(screen, bmp, rect)
    } else {
        Err("BitBlt failed; window may be occluded or protected".into())
    };
    DeleteObject(bmp);
    DeleteDC(memdc);
    ReleaseDC(0, screen);
    out
}

fn capture_rect(rect: Rect) -> Result<Captured, String> {
    if rect.width == 0 || rect.height == 0 || rect.width > 16000 || rect.height > 16000 {
        return Err("capture rectangle has invalid dimensions".into());
    }
    let image = unsafe { capture_screen_pixels(rect)? };
    Ok(Captured {
        image,
        screen_rect: rect,
    })
}

fn capture_window(hwnd: Hwnd, rect: Rect) -> Result<Captured, String> {
    if rect.width == 0 || rect.height == 0 || rect.width > 16000 || rect.height > 16000 {
        return Err("capture rectangle has invalid dimensions".into());
    }
    match unsafe { capture_window_pixels(hwnd, rect) } {
        Ok(image) => Ok(Captured {
            image,
            screen_rect: rect,
        }),
        // Some windows refuse PrintWindow (protected or layered surfaces).
        // A screen copy is wrong when occluded but still better than nothing.
        Err(_) => capture_rect(rect),
    }
}

pub fn capture(cfg: &Config) -> Result<Captured, String> {
    unsafe {
        let previous = SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        let rect = match cfg.capture.as_str() {
            "screen" => Rect {
                x: GetSystemMetrics(SM_XVIRTUALSCREEN),
                y: GetSystemMetrics(SM_YVIRTUALSCREEN),
                width: GetSystemMetrics(SM_CXVIRTUALSCREEN).max(0) as u32,
                height: GetSystemMetrics(SM_CYVIRTUALSCREEN).max(0) as u32,
            },
            "window" => {
                let mut r = WinRect::default();
                if GetWindowRect(cfg.hwnd as Hwnd, &mut r) == 0 {
                    if previous != 0 {
                        SetThreadDpiAwarenessContext(previous);
                    }
                    return Err("GetWindowRect failed for hwnd".into());
                }
                Rect {
                    x: r.left,
                    y: r.top,
                    width: (r.right - r.left).max(0) as u32,
                    height: (r.bottom - r.top).max(0) as u32,
                }
            }
            "monitor" => {
                let mut monitors = Vec::new();
                EnumDisplayMonitors(
                    0,
                    ptr::null(),
                    Some(monitor_enum),
                    &mut monitors as *mut _ as isize,
                );
                if cfg.monitor >= monitors.len() {
                    if previous != 0 {
                        SetThreadDpiAwarenessContext(previous);
                    }
                    return Err(format!(
                        "monitor index {} out of range ({} monitors)",
                        cfg.monitor,
                        monitors.len()
                    ));
                }
                monitors[cfg.monitor]
            }
            _ => {
                if previous != 0 {
                    SetThreadDpiAwarenessContext(previous);
                }
                return Err("invalid capture mode".into());
            }
        };
        let result = if cfg.capture == "window" && cfg.hwnd != 0 {
            capture_window(cfg.hwnd as Hwnd, rect)
        } else {
            capture_rect(rect)
        };
        if previous != 0 {
            SetThreadDpiAwarenessContext(previous);
        }
        result
    }
}
