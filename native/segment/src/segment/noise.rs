use super::components::{Blob, IRect, RunMap};
use image::RgbaImage;

const INK_STEP: u8 = 8;
const NOISE_TILE: usize = 16;
const NOISE_QUANTILE: usize = 4;
const NOISE_FACTOR: usize = 3;
const NOISE_BINS: usize = 64;
pub(super) const OVERLAY_STEP: u8 = 56;
pub(super) const PICTURE_FILL: f64 = 0.85;
pub(super) const PHOTO_FILL: f64 = 0.5;

pub(super) fn step_values(img: &RgbaImage, width: usize, height: usize) -> Vec<u8> {
    let raw = img.as_raw();
    let stride = width * 4;
    let mut steps = vec![0u8; width * height];
    for y in 0..height {
        for x in 0..width {
            let i = y * stride + x * 4;
            let (r, g, b) = (raw[i] as i16, raw[i + 1] as i16, raw[i + 2] as i16);
            let mut step = 0i16;
            if x + 1 < width {
                step = step
                    .max((r - raw[i + 4] as i16).abs())
                    .max((g - raw[i + 5] as i16).abs())
                    .max((b - raw[i + 6] as i16).abs());
            }
            if y + 1 < height {
                let j = i + stride;
                step = step
                    .max((r - raw[j] as i16).abs())
                    .max((g - raw[j + 1] as i16).abs())
                    .max((b - raw[j + 2] as i16).abs());
            }
            steps[y * width + x] = step as u8;
        }
    }
    steps
}
pub(super) fn step_mask(steps: &[u8]) -> Vec<bool> {
    steps.iter().map(|v| *v >= INK_STEP).collect()
}
pub(super) fn noise_mask(steps: &[u8], width: usize, height: usize) -> (Vec<bool>, bool) {
    let mut mask = vec![false; width * height];
    let cols = width.div_ceil(NOISE_TILE);
    let rows = height.div_ceil(NOISE_TILE);
    let mut raised = false;
    for ty in 0..rows {
        let y0 = ty * NOISE_TILE;
        let y1 = ((ty + 1) * NOISE_TILE).min(height);
        for tx in 0..cols {
            let x0 = tx * NOISE_TILE;
            let x1 = ((tx + 1) * NOISE_TILE).min(width);
            let mut hist = [0usize; NOISE_BINS];
            for y in y0..y1 {
                for &v in &steps[y * width + x0..y * width + x1] {
                    hist[(v as usize).min(NOISE_BINS - 1)] += 1;
                }
            }
            let quarter = (y1 - y0) * (x1 - x0) / NOISE_QUANTILE;
            let mut seen = 0;
            let mut floor = 0;
            for (v, n) in hist.iter().enumerate() {
                seen += n;
                if seen > quarter {
                    floor = v;
                    break;
                }
            }
            let threshold = (NOISE_FACTOR * floor)
                .max(INK_STEP as usize)
                .min(OVERLAY_STEP as usize) as u8;
            if threshold > INK_STEP {
                raised = true;
            }
            for y in y0..y1 {
                for x in x0..x1 {
                    mask[y * width + x] = steps[y * width + x] >= threshold;
                }
            }
        }
    }
    (mask, raised)
}
pub(super) fn dense_pictures(blobs: &[Blob], lim: &Limits) -> Vec<IRect> {
    blobs
        .iter()
        .filter_map(|b| {
            let (w, h) = (b.width(), b.height());
            if w >= lim.min_picture_side
                && h >= lim.min_picture_side
                && w <= lim.max_picture_side
                && h <= lim.max_picture_side
                && (b.count as f64) >= (PICTURE_FILL * (w * h) as f64)
            {
                Some(IRect::new(b.min_x, b.min_y, b.max_x + 1, b.max_y + 1))
            } else {
                None
            }
        })
        .collect()
}
pub(super) fn keep_within(dst: &mut [bool], src: &[bool], width: usize, regions: &[IRect]) {
    for r in regions {
        for y in r.y0..r.y1 {
            dst[y * width + r.x0..y * width + r.x1]
                .copy_from_slice(&src[y * width + r.x0..y * width + r.x1]);
        }
    }
}
pub(super) fn dense_photos(blobs: &[Blob], lim: &Limits) -> (Vec<bool>, bool) {
    let mut photos = vec![false; blobs.len()];
    let mut found = false;
    for (i, b) in blobs.iter().enumerate() {
        let (w, h) = (b.width(), b.height());
        if (w > lim.max_picture_side || h > lim.max_picture_side)
            && (b.count as f64) >= PHOTO_FILL * (w * h) as f64
        {
            photos[i] = true;
            found = true;
        }
    }
    (photos, found)
}
pub(super) fn remask_photos(
    steps: &[u8],
    mask: &mut [bool],
    width: usize,
    ink: &RunMap,
    photos: &[bool],
) {
    for y in 0..ink.row_start.len() - 1 {
        for r in &ink.runs[ink.row_start[y]..ink.row_start[y + 1]] {
            if photos[r.label] {
                for x in r.x0..=r.x1 {
                    mask[y * width + x] = steps[y * width + x] >= OVERLAY_STEP;
                }
            }
        }
    }
}
#[derive(Clone, Debug)]
pub(super) struct Limits {
    pub max_control_height: usize,
    pub max_target_width: usize,
    pub max_picture_side: usize,
    pub min_picture_side: usize,
    pub min_frame_side: usize,
    pub line_length: usize,
    pub line_thickness: usize,
    pub min_target_area: usize,
    pub mark_gap: usize,
    pub small_glyph: usize,
    pub icon_side: usize,
    pub label_gap: f64,
    pub phrases: bool,
    pub text_only_icons: bool,
}
