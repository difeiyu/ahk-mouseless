mod classify;
mod components;
mod noise;

use crate::{config::Config, geometry::Rect};
use components::{components, measure};
use image::{Rgba, RgbaImage};
use noise::{dense_photos, keep_within, noise_mask, remask_photos, step_mask, step_values};
use serde::Serialize;

#[derive(Debug, Clone, Serialize)]
pub struct Target {
    pub id: usize,
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
    pub center_x: i32,
    pub center_y: i32,
    pub kind: String,
}

fn downsample_box(src: &RgbaImage, factor: usize) -> RgbaImage {
    if factor < 2 {
        return src.clone();
    }
    let (w, h) = (src.width() as usize, src.height() as usize);
    let dw = w.div_ceil(factor);
    let dh = h.div_ceil(factor);
    let mut dst = RgbaImage::new(dw as u32, dh as u32);
    for y in 0..dh {
        let sy0 = y * factor;
        let sy1 = ((y + 1) * factor).min(h);
        for x in 0..dw {
            let sx0 = x * factor;
            let sx1 = ((x + 1) * factor).min(w);
            let (mut r, mut g, mut b, mut n) = (0u64, 0u64, 0u64, 0u64);
            for sy in sy0..sy1 {
                for sx in sx0..sx1 {
                    let p = src.get_pixel(sx as u32, sy as u32);
                    r += p[0] as u64;
                    g += p[1] as u64;
                    b += p[2] as u64;
                    n += 1;
                }
            }
            dst.put_pixel(
                x as u32,
                y as u32,
                Rgba([
                    ((r + n / 2) / n) as u8,
                    ((g + n / 2) / n) as u8,
                    ((b + n / 2) / n) as u8,
                    255,
                ]),
            );
        }
    }
    dst
}
fn to_logical(v: usize, scale: f64, ceil: bool) -> usize {
    let q = v as f64 / scale;
    if ceil {
        q.ceil() as usize
    } else {
        q.floor() as usize
    }
}

/// Source-faithful port of Neru's internal/adapter/vision/segment Detect pipeline.
/// Coordinates returned are desktop-absolute logical pixels after applying the capture origin.
pub fn detect(img: &RgbaImage, origin: Rect, cfg: &Config) -> Vec<Target> {
    if img.width() == 0 || img.height() == 0 {
        return Vec::new();
    }
    let source_scale = if cfg.scale.is_finite() && cfg.scale > 0.0 {
        cfg.scale
    } else {
        1.0
    };
    let mut scale = source_scale;
    let factor = scale as usize;
    let frame = if factor > 1 {
        scale /= factor as f64;
        downsample_box(img, factor)
    } else {
        img.clone()
    };
    // Neru returns coordinates in logical pixels. The capture origin is supplied
    // in physical screen pixels by the Windows backend, so convert it with the
    // original (pre-downsample) scale, not the residual scale.
    let origin_x = (origin.x as f64 / source_scale).floor() as i32;
    let origin_y = (origin.y as f64 / source_scale).floor() as i32;
    let (width, height) = (frame.width() as usize, frame.height() as usize);
    let lim = classify::limits(scale, &cfg.mode);
    let steps = step_values(&frame, width, height);
    let mut mask = step_mask(&steps);
    let (mut comps, mut ink) = components(&mask, width, height);
    let (photos, any_photo) = dense_photos(&comps, &lim);
    let (quiet, raised) = noise_mask(&steps, width, height);
    if raised {
        let picture_regions = noise::dense_pictures(&comps, &lim);
        let mut adjusted = quiet;
        keep_within(&mut adjusted, &mask, width, &picture_regions);
        mask = adjusted;
    }
    if any_photo {
        remask_photos(&steps, &mut mask, width, &ink, &photos);
    }
    if raised || any_photo {
        (comps, ink) = components(&mask, width, height);
    }
    measure(&frame, &mut comps, &ink);
    let rects = classify::classify(&comps, lim);
    let mut out = Vec::with_capacity(rects.len());
    for r in rects {
        let x = to_logical(r.x0, scale, false) as i32 + origin_x;
        let y = to_logical(r.y0, scale, false) as i32 + origin_y;
        let right = to_logical(r.x1, scale, true) as i32 + origin_x;
        let bottom = to_logical(r.y1, scale, true) as i32 + origin_y;
        let width = (right - x).max(1) as u32;
        let height = (bottom - y).max(1) as u32;
        let cx = x + width as i32 / 2;
        let cy = y + height as i32 / 2;
        out.push(Target {
            id: out.len(),
            x,
            y,
            width,
            height,
            center_x: cx,
            center_y: cy,
            kind: cfg.mode.clone(),
        });
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    fn canvas(w: u32, h: u32, bg: [u8; 4]) -> RgbaImage {
        RgbaImage::from_pixel(w, h, Rgba(bg))
    }
    fn fill(img: &mut RgbaImage, x0: u32, y0: u32, x1: u32, y1: u32, c: [u8; 4]) {
        for y in y0..y1 {
            for x in x0..x1 {
                img.put_pixel(x, y, Rgba(c));
            }
        }
    }
    fn border(img: &mut RgbaImage, x0: u32, y0: u32, x1: u32, y1: u32, c: [u8; 4]) {
        fill(img, x0, y0, x1, y0 + 1, c);
        fill(img, x0, y1 - 1, x1, y1, c);
        fill(img, x0, y0, x0 + 1, y1, c);
        fill(img, x1 - 1, y0, x1, y1, c);
    }
    fn word(img: &mut RgbaImage, x: u32, y: u32, n: u32, c: [u8; 4]) {
        for i in 0..n {
            fill(img, x + i * 4, y, x + i * 4 + 2, y + 9, c);
        }
    }
    fn cfg(mode: &str) -> Config {
        Config {
            mode: mode.into(),
            ..Config::default()
        }
    }
    fn target_covering(ts: &[Target], x: u32, y: u32) -> Vec<&Target> {
        ts.iter()
            .filter(|t| {
                (x as i32) >= t.x
                    && (x as i32) < t.x + t.width as i32
                    && (y as i32) >= t.y
                    && (y as i32) < t.y + t.height as i32
            })
            .collect()
    }
    #[test]
    fn neru_words_group_glyphs_into_words() {
        let mut img = canvas(400, 60, [255, 255, 255, 255]);
        let mut starts = Vec::new();
        let mut x = 20;
        for _ in 0..5 {
            word(&mut img, x, 20, 5, [30, 30, 30, 255]);
            starts.push(x);
            x += 22;
        }
        let ts = detect(&img, Rect::default(), &cfg("words"));
        for x in starts {
            assert_eq!(target_covering(&ts, x + 1, 24).len(), 1, "{ts:?}");
        }
        assert_eq!(ts.len(), 5, "{ts:?}");
    }
    #[test]
    fn neru_phrases_join_words_of_same_ink_only() {
        let mut img = canvas(400, 60, [255, 255, 255, 255]);
        let inks = [
            [30, 30, 30, 255],
            [30, 30, 30, 255],
            [10, 70, 180, 255],
            [10, 70, 180, 255],
            [30, 30, 30, 255],
        ];
        let mut boxes = Vec::new();
        let mut x = 20;
        for ink in inks {
            word(&mut img, x, 20, 5, ink);
            boxes.push(x);
            x += 22;
        }
        let ts = detect(&img, Rect::default(), &cfg("phrases"));
        assert_eq!(ts.len(), 3, "{ts:?}");
        assert_eq!(target_covering(&ts, boxes[0] + 1, 24).len(), 1);
        assert_eq!(target_covering(&ts, boxes[1] + 1, 24).len(), 1);
        assert_eq!(target_covering(&ts, boxes[2] + 1, 24).len(), 1);
        assert_eq!(target_covering(&ts, boxes[3] + 1, 24).len(), 1);
        assert_eq!(target_covering(&ts, boxes[4] + 1, 24).len(), 1);
    }
    #[test]
    fn neru_controls_returns_button_and_icon_but_drops_plain_words() {
        let mut img = canvas(400, 100, [255, 255, 255, 255]);
        border(&mut img, 20, 20, 120, 50, [30, 30, 30, 255]);
        word(&mut img, 40, 31, 6, [30, 30, 30, 255]);
        border(&mut img, 160, 22, 178, 40, [134, 134, 134, 255]);
        fill(&mut img, 165, 27, 173, 35, [134, 134, 134, 255]);
        word(&mut img, 220, 30, 5, [30, 30, 30, 255]);
        word(&mut img, 242, 30, 5, [30, 30, 30, 255]);
        let ts = detect(&img, Rect::default(), &cfg("controls"));
        assert!(
            ts.iter().any(|t| t.x <= 20
                && t.y <= 20
                && t.x + t.width as i32 >= 120
                && t.y + t.height as i32 >= 50),
            "button missing: {ts:?}"
        );
        assert!(
            ts.iter().any(|t| t.x <= 160
                && t.y <= 22
                && t.x + t.width as i32 >= 178
                && t.y + t.height as i32 >= 40),
            "icon missing: {ts:?}"
        );
        assert!(
            !ts.iter().any(|t| t.x >= 210 && t.x < 270),
            "plain text got controls hint: {ts:?}"
        );
    }
    #[test]
    fn neru_splits_tight_adjacent_words_when_ink_color_changes() {
        let mut img = canvas(300, 60, [255, 255, 255, 255]);
        word(&mut img, 20, 20, 5, [30, 30, 30, 255]);
        word(&mut img, 40, 20, 5, [10, 70, 180, 255]);
        let ts = detect(&img, Rect::default(), &cfg("words"));
        assert_eq!(target_covering(&ts, 21, 24).len(), 1, "{ts:?}");
        assert_eq!(target_covering(&ts, 41, 24).len(), 1, "{ts:?}");
    }
    #[test]
    fn neru_keeps_a_single_narrow_glyph() {
        let mut img = canvas(100, 40, [255, 255, 255, 255]);
        fill(&mut img, 40, 15, 42, 24, [10, 70, 180, 255]);
        let ts = detect(&img, Rect::default(), &cfg("words"));
        assert_eq!(target_covering(&ts, 40, 18).len(), 1, "{ts:?}");
    }
    #[test]
    fn neru_button_outline_is_one_control_target() {
        let mut img = canvas(200, 80, [255, 255, 255, 255]);
        border(&mut img, 30, 20, 130, 50, [30, 30, 30, 255]);
        word(&mut img, 50, 31, 6, [30, 30, 30, 255]);
        let ts = detect(&img, Rect::default(), &cfg("words"));
        assert_eq!(ts.len(), 1, "{ts:?}");
        assert_eq!(
            (ts[0].x, ts[0].y, ts[0].width, ts[0].height),
            (30, 20, 100, 30)
        );
    }
    #[test]
    fn scale_two_maps_frame_rectangles_to_logical_pixels() {
        let mut img = canvas(400, 160, [255, 255, 255, 255]);
        border(&mut img, 60, 40, 260, 100, [30, 30, 30, 255]);
        let mut c = cfg("words");
        c.scale = 2.0;
        let ts = detect(&img, Rect::default(), &c);
        assert_eq!(ts.len(), 1, "{ts:?}");
        assert_eq!(
            (ts[0].x, ts[0].y, ts[0].width, ts[0].height),
            (30, 20, 100, 30)
        );
    }
}
