//! Hint 原生覆盖层渲染（Phase 5 渲染切片）。
//!
//! 本模块只负责“把已经确定的标签帧画到一个独立分层窗口”，不负责候选采集、
//! 标签分配、键盘状态机、跳转或模式切换。AHK 仍是当前会话编排者，通过一帧
//! 结构化数据调用 [`native_hint_render_frame`]；后续 Hint Input/Session FFI
//! 接管后，同一渲染 ABI 可继续复用。
//!
//! 线程约束：所有窗口/COM/D2D 对象都在首次调用 FFI 的线程创建和使用。当前
//! AHK 调用来自其主线程；FFI 互斥锁只保护全局句柄，不把窗口句柄跨线程迁移。
//!
//! 视觉边界：这里使用 Direct2D + WIC 预乘 BGRA 位图，再经 UpdateLayeredWindow
//! 提交，支持逐像素抗锯齿、圆角、描边、低透明度外发光和整层 alpha 淡出。

#![cfg(windows)]
#![allow(dead_code)]

use std::ffi::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::Mutex;

use windows::core::w;
use windows::Win32::Foundation::{COLORREF, HWND, LPARAM, LRESULT, POINT, WPARAM};
use windows::Win32::Graphics::Direct2D::Common::{
    D2D1_ALPHA_MODE_PREMULTIPLIED, D2D1_COLOR_F, D2D1_PIXEL_FORMAT, D2D_RECT_F,
};
use windows::Win32::Graphics::Direct2D::{
    D2D1CreateFactory, ID2D1Factory, ID2D1RenderTarget, ID2D1SolidColorBrush,
    ID2D1StrokeStyle, D2D1_DRAW_TEXT_OPTIONS_NONE, D2D1_FACTORY_TYPE_SINGLE_THREADED,
    D2D1_FEATURE_LEVEL_DEFAULT, D2D1_RENDER_TARGET_PROPERTIES,
    D2D1_RENDER_TARGET_TYPE_DEFAULT, D2D1_RENDER_TARGET_USAGE_NONE, D2D1_ROUNDED_RECT,
};
use windows::Win32::Graphics::DirectWrite::{
    DWriteCreateFactory, IDWriteFactory, IDWriteTextFormat,
    DWRITE_FACTORY_TYPE_SHARED, DWRITE_FONT_STRETCH_NORMAL, DWRITE_FONT_STYLE_NORMAL,
    DWRITE_FONT_WEIGHT_BOLD, DWRITE_MEASURING_MODE_NATURAL,
    DWRITE_PARAGRAPH_ALIGNMENT_CENTER, DWRITE_TEXT_ALIGNMENT_LEADING,
};
use windows::Win32::Graphics::Dxgi::Common::DXGI_FORMAT_B8G8R8A8_UNORM;
use windows::Win32::Graphics::Gdi::{
    CreateCompatibleDC, CreateDIBSection, DeleteDC, DeleteObject, SelectObject,
    AC_SRC_ALPHA, AC_SRC_OVER, BI_RGB, BITMAPINFO, BITMAPINFOHEADER, BLENDFUNCTION,
    DIB_RGB_COLORS, HDC, HGDIOBJ, HBITMAP,
};
use windows::Win32::Graphics::Imaging::{
    CLSID_WICImagingFactory, IWICBitmap, IWICImagingFactory, WICBitmapCacheOnDemand,
};
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, RegisterClassW, SetWindowPos, ShowWindow,
    UpdateLayeredWindow, CS_HREDRAW, CS_VREDRAW, HWND_TOPMOST, SW_HIDE, SWP_NOACTIVATE,
    SWP_NOMOVE, SWP_NOSIZE, SW_SHOWNOACTIVATE, ULW_ALPHA, WS_EX_LAYERED, WS_EX_NOACTIVATE,
    WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_EX_TRANSPARENT, WS_POPUP, WS_VISIBLE, WNDCLASSW,
    WM_DESTROY,
};

use crate::state::{ERR_INTERNAL, ERR_NULL, ERR_OK};

/// 单个 Hint 胶囊的一帧数据。字符串由 AHK 以 UTF-16 提供，仅在本次调用期间有效。
#[repr(C)]
#[derive(Clone, Copy)]
pub struct HintRenderItem {
    /// 标签中心的屏幕物理坐标。
    pub x: i32,
    pub y: i32,
    /// UTF-16 标签文本；长度为字符数（不含 NUL）。
    pub tag: *const u16,
    pub tag_len: u32,
    /// 已输入前缀字符数；前缀用暗色绘制，剩余字符高亮。
    pub prefix_len: u32,
    /// 0 表示被过滤隐藏；隐藏项仍参与覆盖层包围盒，避免窗口尺寸跳动。
    pub visible: i32,
    /// 多色主题（neon/outline）的调色板下标；负数使用主题默认色。
    pub palette_index: i32,
}

#[derive(Clone)]
struct RenderItem {
    x: i32,
    y: i32,
    tag: String,
    prefix_len: usize,
    visible: bool,
    palette_index: i32,
}

#[derive(Debug, Clone, Copy, PartialEq)]
struct Rgb {
    r: f32,
    g: f32,
    b: f32,
}

#[derive(Clone)]
struct Style {
    bg: Rgb,
    fg: Rgb,
    done: Rgb,
    edge: Rgb,
    palette: Vec<Rgb>,
    glow: bool,
    bg_alpha: f32,
}

#[derive(Debug, Clone, Copy)]
struct Geometry {
    left: i32,
    top: i32,
    width: i32,
    height: i32,
}

struct Overlay {
    hwnd: HWND,
    screen_dc: HDC,
    mem_dc: HDC,
    dib: HBITMAP,
    old_bmp: HGDIOBJ,
    pixels: *mut u8,
    width: i32,
    height: i32,
    geom: Geometry,
    d2d: ID2D1Factory,
    dwrite: IDWriteFactory,
    wic: IWICImagingFactory,
    text_format: IDWriteTextFormat,
    bitmap: Option<IWICBitmap>,
    rt: Option<ID2D1RenderTarget>,
}

// 所有使用都在 AHK 主线程；静态 Mutex 仅满足全局 FFI 状态同步要求。
unsafe impl Send for Overlay {}
unsafe impl Sync for Overlay {}

static RENDERER: Mutex<Option<Overlay>> = Mutex::new(None);

const PILL_H: f32 = 24.0;
const BORDER: f32 = 1.0;
const FONT_SIZE: f32 = 12.0;

fn hex_rgb(value: &str) -> Option<Rgb> {
    let s = value.trim().trim_start_matches('#');
    if s.len() != 6 || !s.chars().all(|c| c.is_ascii_hexdigit()) {
        return None;
    }
    let n = u32::from_str_radix(s, 16).ok()?;
    Some(Rgb {
        r: ((n >> 16) & 0xff) as f32 / 255.0,
        g: ((n >> 8) & 0xff) as f32 / 255.0,
        b: (n & 0xff) as f32 / 255.0,
    })
}

fn color(rgb: Rgb, alpha: f32) -> D2D1_COLOR_F {
    D2D1_COLOR_F { r: rgb.r, g: rgb.g, b: rgb.b, a: alpha.clamp(0.0, 1.0) }
}

impl Style {
    fn parse(name: &str) -> Self {
        let rgb = |s: &str| hex_rgb(s).unwrap_or(Rgb { r: 0.0, g: 0.0, b: 0.0 });
        match name.trim().to_ascii_lowercase().as_str() {
            "gold" => Self {
                bg: rgb("F5C518"),
                fg: rgb("211A00"),
                done: rgb("9B7A12"),
                edge: rgb("FFE680"),
                palette: Vec::new(),
                glow: false,
                bg_alpha: 0.90,
            },
            "neon" => Self {
                bg: rgb("171027"),
                fg: rgb("E6DCFF"),
                done: rgb("806FAE"),
                edge: rgb("C77DFF"),
                palette: ["C77DFF", "E0AAFF", "9D4EDD", "F15BB5"]
                    .iter().filter_map(|s| hex_rgb(s)).collect(),
                glow: true,
                bg_alpha: 0.80,
            },
            "outline" => Self {
                bg: rgb("0B0D12"),
                fg: rgb("FF8C42"),
                done: rgb("687386"),
                edge: rgb("FF8C42"),
                palette: ["FF8C42", "7ED957", "FF5C5C", "4DD0E1", "B388FF", "FFB627"]
                    .iter().filter_map(|s| hex_rgb(s)).collect(),
                glow: false,
                bg_alpha: 0.82,
            },
            _ => Self {
                bg: rgb("20242D"),
                fg: rgb("FFBE78"),
                done: rgb("8A7654"),
                edge: rgb("59647A"),
                palette: Vec::new(),
                glow: false,
                bg_alpha: 0.84,
            },
        }
    }

    fn edge_for(&self, index: i32) -> Rgb {
        if self.palette.is_empty() || index < 0 {
            return self.edge;
        }
        self.palette[(index as usize) % self.palette.len()]
    }

    fn text_for(&self, index: i32) -> Rgb {
        if self.palette.len() >= 2 && index >= 0 {
            // outline 的主文字跟随描边色；neon 保持高对比浅紫，避免彩字在深底上发花。
            if !self.glow {
                return self.edge_for(index);
            }
        }
        self.fg
    }
}

fn pill_width(tag: &str) -> f32 {
    // 与 12px Segoe UI Bold 的窄标签视觉宽度近似；DWrite 负责字形抗锯齿。
    let chars = tag.chars().count().max(1) as f32;
    (18.0 + chars * 8.2).max(36.0)
}

fn compute_geometry(items: &[RenderItem]) -> Option<Geometry> {
    let first = items.first()?;
    let mut min_x = first.x;
    let mut max_x = first.x;
    let mut min_y = first.y;
    let mut max_y = first.y;
    let mut max_pill = pill_width(&first.tag);

    for it in items.iter().skip(1) {
        min_x = min_x.min(it.x);
        max_x = max_x.max(it.x);
        min_y = min_y.min(it.y);
        max_y = max_y.max(it.y);
        max_pill = max_pill.max(pill_width(&it.tag));
    }

    let pad_x = (max_pill / 2.0 + 12.0).max(28.0);
    let pad_y = PILL_H / 2.0 + BORDER + 12.0;
    let left = (min_x as f32 - pad_x).floor() as i32;
    let top = (min_y as f32 - pad_y).floor() as i32;
    let width = ((max_x - min_x) as f32 + pad_x * 2.0).ceil().max(1.0) as i32;
    let height = ((max_y - min_y) as f32 + pad_y * 2.0).ceil().max(1.0) as i32;
    Some(Geometry { left, top, width, height })
}

fn read_items(ptr: *const HintRenderItem, count: usize) -> Result<Vec<RenderItem>, i32> {
    if count == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err(ERR_NULL);
    }
    let raw = unsafe { std::slice::from_raw_parts(ptr, count) };
    let mut out = Vec::with_capacity(count);
    for it in raw {
        let tag = if it.tag.is_null() || it.tag_len == 0 {
            String::new()
        } else {
            let chars = unsafe { std::slice::from_raw_parts(it.tag, it.tag_len as usize) };
            String::from_utf16_lossy(chars)
        };
        let prefix_len = (it.prefix_len as usize).min(tag.chars().count());
        out.push(RenderItem {
            x: it.x,
            y: it.y,
            tag,
            prefix_len,
            visible: it.visible != 0,
            palette_index: it.palette_index,
        });
    }
    Ok(out)
}

fn ensure_class() -> Result<(), i32> {
    static REGISTERED: std::sync::Once = std::sync::Once::new();
    let mut ok = true;
    REGISTERED.call_once(|| unsafe {
        let hinst = GetModuleHandleW(None).unwrap_or_default();
        let class = WNDCLASSW {
            style: CS_HREDRAW | CS_VREDRAW,
            lpfnWndProc: Some(wnd_proc),
            hInstance: hinst.into(),
            lpszClassName: w!("MouselessHintRustOverlay"),
            ..Default::default()
        };
        if RegisterClassW(&class) == 0 {
            ok = false;
        }
    });
    if ok { Ok(()) } else { Err(ERR_INTERNAL) }
}

unsafe extern "system" fn wnd_proc(
    hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM,
) -> LRESULT {
    if msg == WM_DESTROY {
        return LRESULT(0);
    }
    DefWindowProcW(hwnd, msg, wparam, lparam)
}

impl Overlay {
    fn new(geom: Geometry) -> Result<Self, i32> {
        ensure_class()?;
        unsafe {
            let _ = CoInitializeEx(None, COINIT_APARTMENTTHREADED).ok();

            let hinst = GetModuleHandleW(None).unwrap_or_default();
            let hwnd = CreateWindowExW(
                WS_EX_LAYERED
                    | WS_EX_TRANSPARENT
                    | WS_EX_NOACTIVATE
                    | WS_EX_TOOLWINDOW
                    | WS_EX_TOPMOST,
                w!("MouselessHintRustOverlay"),
                w!(""),
                WS_POPUP | WS_VISIBLE,
                geom.left, geom.top, geom.width, geom.height,
                None, None,
                Some(hinst.into()),
                None,
            ).map_err(|_| ERR_INTERNAL)?;

            let screen_dc = windows::Win32::Graphics::Gdi::GetDC(None);
            if screen_dc.is_invalid() {
                return Err(ERR_INTERNAL);
            }
            let mem_dc = CreateCompatibleDC(Some(screen_dc));
            if mem_dc.is_invalid() {
                return Err(ERR_INTERNAL);
            }

            let mut bmi = BITMAPINFO::default();
            bmi.bmiHeader = BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: geom.width,
                biHeight: -geom.height, // top-down
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            };
            let mut pixels: *mut std::ffi::c_void = std::ptr::null_mut();
            let dib = CreateDIBSection(
                Some(screen_dc), &bmi, DIB_RGB_COLORS, &mut pixels, None, 0,
            ).map_err(|_| ERR_INTERNAL)?;
            if dib.is_invalid() || pixels.is_null() {
                return Err(ERR_INTERNAL);
            }
            let old_bmp = SelectObject(mem_dc, HGDIOBJ(dib.0));

            let d2d: ID2D1Factory =
                D2D1CreateFactory::<ID2D1Factory>(
                    D2D1_FACTORY_TYPE_SINGLE_THREADED, None,
                ).map_err(|_| ERR_INTERNAL)?;
            let dwrite: IDWriteFactory =
                DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED).map_err(|_| ERR_INTERNAL)?;
            let wic: IWICImagingFactory = CoCreateInstance(
                &CLSID_WICImagingFactory, None, CLSCTX_INPROC_SERVER,
            ).map_err(|_| ERR_INTERNAL)?;
            let text_format = dwrite
                .CreateTextFormat(
                    w!("Segoe UI"),
                    None,
                    DWRITE_FONT_WEIGHT_BOLD,
                    DWRITE_FONT_STYLE_NORMAL,
                    DWRITE_FONT_STRETCH_NORMAL,
                    FONT_SIZE,
                    w!("en-US"),
                )
                .map_err(|_| ERR_INTERNAL)?;
            let _ = text_format.SetTextAlignment(DWRITE_TEXT_ALIGNMENT_LEADING);
            let _ = text_format.SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER);

            Ok(Self {
                hwnd,
                screen_dc,
                mem_dc,
                dib,
                old_bmp,
                pixels: pixels as *mut u8,
                width: geom.width,
                height: geom.height,
                geom,
                d2d,
                dwrite,
                wic,
                text_format,
                bitmap: None,
                rt: None,
            })
        }
    }

    fn resize_if_needed(&mut self, geom: Geometry) -> Result<(), i32> {
        if self.width == geom.width && self.height == geom.height {
            return Ok(());
        }
        unsafe {
            let _ = SelectObject(self.mem_dc, self.old_bmp);
            let _ = DeleteObject(HGDIOBJ(self.dib.0));

            let mut bmi = BITMAPINFO::default();
            bmi.bmiHeader = BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: geom.width,
                biHeight: -geom.height,
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            };
            let mut pixels: *mut std::ffi::c_void = std::ptr::null_mut();
            let dib = CreateDIBSection(
                Some(self.screen_dc), &bmi, DIB_RGB_COLORS, &mut pixels, None, 0,
            ).map_err(|_| ERR_INTERNAL)?;
            if dib.is_invalid() || pixels.is_null() {
                return Err(ERR_INTERNAL);
            }
            self.old_bmp = SelectObject(self.mem_dc, HGDIOBJ(dib.0));
            self.dib = dib;
            self.pixels = pixels as *mut u8;
            self.width = geom.width;
            self.height = geom.height;
            self.bitmap = None;
            self.rt = None;
        }
        Ok(())
    }

    fn ensure_target(&mut self) -> Result<(), i32> {
        if self.rt.is_some() && self.bitmap.is_some() {
            return Ok(());
        }

        let w = self.width as u32;
        let h = self.height as u32;
        let bitmap: IWICBitmap = unsafe {
            self.wic.CreateBitmap(
                w, h,
                &windows::Win32::Graphics::Imaging::GUID_WICPixelFormat32bppPBGRA,
                WICBitmapCacheOnDemand,
            )
        }.map_err(|_| ERR_INTERNAL)?;

        let props = D2D1_RENDER_TARGET_PROPERTIES {
            r#type: D2D1_RENDER_TARGET_TYPE_DEFAULT,
            pixelFormat: D2D1_PIXEL_FORMAT {
                format: DXGI_FORMAT_B8G8R8A8_UNORM,
                alphaMode: D2D1_ALPHA_MODE_PREMULTIPLIED,
            },
            dpiX: 96.0,
            dpiY: 96.0,
            usage: D2D1_RENDER_TARGET_USAGE_NONE,
            minLevel: D2D1_FEATURE_LEVEL_DEFAULT,
            ..Default::default()
        };
        let rt: ID2D1RenderTarget = unsafe {
            self.d2d.CreateWicBitmapRenderTarget(&bitmap, &props as *const _)
        }.map_err(|_| ERR_INTERNAL)?;

        self.bitmap = Some(bitmap);
        self.rt = Some(rt);
        Ok(())
    }

    fn draw(&mut self, items: &[RenderItem], geom: Geometry, style: &Style, alpha: u8) -> Result<(), i32> {
        let w = geom.width as u32;
        let h = geom.height as u32;
        self.ensure_target()?;
        let bitmap = self.bitmap.clone().ok_or(ERR_INTERNAL)?;
        let rt = self.rt.clone().ok_or(ERR_INTERNAL)?;

        unsafe {
            rt.BeginDraw();
            rt.Clear(Some(&color(Rgb { r: 0.0, g: 0.0, b: 0.0 }, 0.0)));

            for (idx, item) in items.iter().enumerate() {
                if !item.visible || item.tag.is_empty() {
                    continue;
                }
                self.draw_pill(&rt, item, idx, &geom, style)?;
            }

            rt.EndDraw(None, None).map_err(|_| ERR_INTERNAL)?;

            let stride = w * 4;
            let buffer_size = (stride * h) as usize;
            let dst = std::slice::from_raw_parts_mut(self.pixels, buffer_size);
            bitmap.CopyPixels(std::ptr::null(), stride, dst)
                .map_err(|_| ERR_INTERNAL)?;
        }

        self.geom = geom;
        self.present(alpha)?;
        Ok(())
    }

    fn draw_pill(
        &self,
        rt: &ID2D1RenderTarget,
        item: &RenderItem,
        _index: usize,
        geom: &Geometry,
        style: &Style,
    ) -> Result<(), i32> {
        let edge_rgb = style.edge_for(item.palette_index);
        let text_rgb = style.text_for(item.palette_index);
        let pw = pill_width(&item.tag);
        let outer_w = pw + BORDER * 2.0;
        let outer_h = PILL_H + BORDER * 2.0;
        let cx = (item.x - geom.left) as f32;
        let cy = (item.y - geom.top) as f32;
        let x = cx - outer_w / 2.0;
        let y = cy - outer_h / 2.0;
        let radius = outer_h / 2.0;
        let outer = D2D1_ROUNDED_RECT {
            rect: D2D_RECT_F { left: x, top: y, right: x + outer_w, bottom: y + outer_h },
            radiusX: radius,
            radiusY: radius,
        };
        let inner = D2D1_ROUNDED_RECT {
            rect: D2D_RECT_F {
                left: x + BORDER, top: y + BORDER,
                right: x + outer_w - BORDER, bottom: y + outer_h - BORDER,
            },
            radiusX: (PILL_H / 2.0).max(0.0),
            radiusY: (PILL_H / 2.0).max(0.0),
        };

        unsafe {
            if style.glow {
                for (width, alpha) in [(5.0_f32, 0.10_f32), (3.0, 0.16), (1.5, 0.24)] {
                    let brush = self.brush(rt, edge_rgb, alpha)?;
                    rt.DrawRoundedRectangle(
                        &outer as *const _, &brush, width,
                        None::<&ID2D1StrokeStyle>,
                    );
                }
            }

            let bg = self.brush(rt, style.bg, style.bg_alpha)?;
            rt.FillRoundedRectangle(&inner as *const _, &bg);

            let border_alpha = if style.glow { 0.95 } else { 0.78 };
            let border = self.brush(rt, edge_rgb, border_alpha)?;
            rt.DrawRoundedRectangle(
                &outer as *const _, &border, BORDER,
                None::<&ID2D1StrokeStyle>,
            );

            let chars: Vec<u16> = item.tag.encode_utf16().collect();
            let prefix = item.prefix_len.min(chars.len());
            let full_w = self.measure_width(&item.tag)?;
            let text_x = x + BORDER + ((pw - full_w) / 2.0).max(0.0);
            let text_rect = D2D_RECT_F {
                left: text_x,
                top: y + BORDER,
                right: x + BORDER + pw,
                bottom: y + BORDER + PILL_H,
            };

            if prefix > 0 {
                let done: String = item.tag.chars().take(prefix).collect();
                let done_w = self.measure_width(&done)?;
                let done_chars: Vec<u16> = done.encode_utf16().collect();
                let done_brush = self.brush(rt, style.done, 0.62)?;
                let done_rect = D2D_RECT_F {
                    left: text_rect.left, top: text_rect.top,
                    right: text_rect.left + done_w + 1.0, bottom: text_rect.bottom,
                };
                self.draw_text(rt, &done_chars, &done_rect, &done_brush);

                if prefix < chars.len() {
                    let rest: String = item.tag.chars().skip(prefix).collect();
                    let rest_chars: Vec<u16> = rest.encode_utf16().collect();
                    let rest_brush = self.brush(rt, text_rgb, 1.0)?;
                    let rest_rect = D2D_RECT_F {
                        left: text_rect.left + done_w,
                        top: text_rect.top,
                        right: text_rect.right,
                        bottom: text_rect.bottom,
                    };
                    self.draw_text(rt, &rest_chars, &rest_rect, &rest_brush);
                }
            } else {
                let brush = self.brush(rt, text_rgb, 1.0)?;
                self.draw_text(rt, &chars, &text_rect, &brush);
            }
        }
        Ok(())
    }

    fn brush(
        &self, rt: &ID2D1RenderTarget, rgb: Rgb, alpha: f32,
    ) -> Result<ID2D1SolidColorBrush, i32> {
        unsafe {
            rt.CreateSolidColorBrush(&color(rgb, alpha), None)
                .map_err(|_| ERR_INTERNAL)
        }
    }

    fn draw_text(
        &self,
        rt: &ID2D1RenderTarget,
        text: &[u16],
        rect: &D2D_RECT_F,
        brush: &ID2D1SolidColorBrush,
    ) {
        unsafe {
            rt.DrawText(
                text,
                &self.text_format,
                rect as *const _,
                brush,
                D2D1_DRAW_TEXT_OPTIONS_NONE,
                DWRITE_MEASURING_MODE_NATURAL,
            );
        }
    }

    fn measure_width(&self, text: &str) -> Result<f32, i32> {
        if text.is_empty() {
            return Ok(0.0);
        }
        let wide: Vec<u16> = text.encode_utf16().collect();
        unsafe {
            let layout = self.dwrite.CreateTextLayout(
                &wide, &self.text_format, 4096.0, PILL_H,
            ).map_err(|_| ERR_INTERNAL)?;
            let mut metrics = std::mem::zeroed();
            layout.GetMetrics(&mut metrics).map_err(|_| ERR_INTERNAL)?;
            Ok(metrics.width)
        }
    }

    fn present(&self, alpha: u8) -> Result<(), i32> {
        let dst = POINT { x: self.geom.left, y: self.geom.top };
        let src = POINT { x: 0, y: 0 };
        let size = windows::Win32::Foundation::SIZE {
            cx: self.geom.width, cy: self.geom.height,
        };
        let blend = BLENDFUNCTION {
            BlendOp: AC_SRC_OVER as u8,
            BlendFlags: 0,
            SourceConstantAlpha: alpha,
            AlphaFormat: AC_SRC_ALPHA as u8,
        };
        unsafe {
            let ok = UpdateLayeredWindow(
                self.hwnd,
                Some(self.screen_dc),
                Some(&dst),
                Some(&size),
                Some(self.mem_dc),
                Some(&src),
                COLORREF(0),
                Some(&blend),
                ULW_ALPHA,
            );
            if ok.is_err() {
                return Err(ERR_INTERNAL);
            }
            let _ = ShowWindow(self.hwnd, SW_SHOWNOACTIVATE);
            // 复用隐藏窗口时，仅 SW_SHOWNOACTIVATE 不保证把它重新提到目标前台窗口之上。
            // 不抢焦点、不改位置尺寸，只重新声明 topmost z-band。
            let _ = SetWindowPos(
                self.hwnd,
                Some(HWND_TOPMOST),
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE,
            );
        }
        Ok(())
    }

    fn set_alpha(&self, alpha: u8) -> Result<(), i32> {
        // 复用最近一帧的 32bpp DIB 和屏幕位置，只改 UpdateLayeredWindow 的
        // SourceConstantAlpha；淡出期间不重新排版或调用 DirectWrite。
        self.present(alpha)
    }

    fn hide(&self) {
        unsafe {
            let _ = ShowWindow(self.hwnd, SW_HIDE);
        }
    }
}

impl Drop for Overlay {
    fn drop(&mut self) {
        unsafe {
            let _ = SelectObject(self.mem_dc, self.old_bmp);
            let _ = DeleteObject(HGDIOBJ(self.dib.0));
            let _ = DeleteDC(self.mem_dc);
            let _ = windows::Win32::Graphics::Gdi::ReleaseDC(None, self.screen_dc);
            let _ = windows::Win32::UI::WindowsAndMessaging::DestroyWindow(self.hwnd);
        }
    }
}

/// 提交一帧 Hint 覆盖层。`style` 为 UTF-8 NUL 结尾；`alpha` 为 0–255。
#[no_mangle]
pub unsafe extern "C" fn native_hint_render_frame(
    style: *const c_char,
    alpha: u32,
    items: *const HintRenderItem,
    count: usize,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let style_name = if style.is_null() {
            "classic".to_string()
        } else {
            std::ffi::CStr::from_ptr(style).to_string_lossy().into_owned()
        };
        let alpha = alpha.clamp(0, 255) as u8;
        let items = match read_items(items, count) {
            Ok(v) => v,
            Err(code) => return code,
        };

        let mut guard = match RENDERER.lock() {
            Ok(g) => g,
            Err(_) => return ERR_INTERNAL,
        };

        if items.is_empty() {
            if let Some(o) = guard.as_ref() {
                o.hide();
            }
            return ERR_OK;
        }

        let geom = match compute_geometry(&items) {
            Some(g) => g,
            None => return ERR_OK,
        };
        let style = Style::parse(&style_name);

        if guard.is_none() {
            match Overlay::new(geom) {
                Ok(o) => *guard = Some(o),
                Err(code) => return code,
            }
        }
        let overlay = guard.as_mut().expect("overlay initialized");
        if let Err(code) = overlay.resize_if_needed(geom) {
            return code;
        }
        if let Err(code) = overlay.draw(&items, geom, &style, alpha) {
            overlay.hide();
            return code;
        }
        ERR_OK
    })).unwrap_or(ERR_INTERNAL)
}

/// 仅调整整层 alpha，用于确认后的快速淡出；不重建 D2D 帧。
#[no_mangle]
pub extern "C" fn native_hint_render_set_alpha(alpha: u32) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let guard = match RENDERER.lock() {
            Ok(g) => g,
            Err(_) => return ERR_INTERNAL,
        };
        match guard.as_ref() {
            Some(o) => match o.set_alpha(alpha.clamp(0, 255) as u8) {
                Ok(()) => ERR_OK,
                Err(code) => code,
            },
            None => ERR_OK,
        }
    })).unwrap_or(ERR_INTERNAL)
}

/// 隐藏 Rust Hint 覆盖层；保留窗口和设备资源以便下一帧快速显示。
#[no_mangle]
pub extern "C" fn native_hint_render_hide() -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let guard = match RENDERER.lock() {
            Ok(g) => g,
            Err(_) => return ERR_INTERNAL,
        };
        if let Some(o) = guard.as_ref() {
            o.hide();
        }
        ERR_OK
    })).unwrap_or(ERR_INTERNAL)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn item(x: i32, y: i32, tag: &str, prefix: usize, visible: bool) -> RenderItem {
        RenderItem {
            x, y, tag: tag.to_string(), prefix_len: prefix,
            visible, palette_index: -1,
        }
    }

    #[test]
    fn geometry_includes_hidden_items_to_avoid_resize_jump() {
        let items = vec![item(0, 0, "aa", 0, true), item(500, 300, "bh", 1, false)];
        let g = compute_geometry(&items).unwrap();
        assert!(g.width > 500);
        assert!(g.height > 300);
        assert!(g.left < 0 && g.top < 0);
    }

    #[test]
    fn style_unknown_falls_back_and_palettes_parse() {
        assert_eq!(Style::parse("neon").palette.len(), 4);
        assert_eq!(Style::parse("outline").palette.len(), 6);
        assert_eq!(Style::parse("zzz").fg, Style::parse("classic").fg);
        assert!(hex_rgb("not-color").is_none());
    }

    #[test]
    fn prefix_is_clamped_to_tag_length() {
        let raw = HintRenderItem {
            x: 1, y: 2, tag: std::ptr::null(), tag_len: 0,
            prefix_len: 99, visible: 1, palette_index: -1,
        };
        let items = read_items(&raw as *const _, 1).unwrap();
        assert_eq!(items[0].prefix_len, 0);
    }
}
