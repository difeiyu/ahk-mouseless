//! Hint 候选纯数据模型与归一化（Phase 5，纯判定/纯几何，不含采集/渲染/真机取数）。
//!
//! 语义对齐 `modules/Hint.ahk` `Normalize / ClipToWindow / Filter / Draw 边界 / StyleSpec`：
//! - 候选中心 `x,y`，可选矩形 `w,h`（纯点候选无矩形）；`el` 为不透明元素句柄（segment 为 0）。
//! - 归一化：剔薄条（短边 < min_side）→ 纯点精确去重 → 高重叠父子合并（留内层小矩形）
//!   → 按 上→下、左→右 排序 → 截断到 max_targets。
//! - 剪裁：只保留落在窗口矩形内（2px 容差）的点。
//! - 前缀过滤：标签以输入前缀开头；覆盖层边界由候选包围盒 + 内边距算出。
//!
//! ## 边界（留真机/渲染）
//! - UIA/Segment 采集、元素句柄保留、覆盖层 GUI/控件渲染、样式配色落到像素均由运行时层负责。

// 本模块为 Phase 5 休眠核心，平台/运行时 FFI 接入前不被外部引用；先关闭 dead_code 告警。
#![allow(dead_code)]

/// 一个 Hint 候选。`w/h` 为 `None` 表示纯点候选（无矩形）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Candidate {
    pub x: i32,
    pub y: i32,
    pub w: Option<i32>,
    pub h: Option<i32>,
    /// 不透明元素句柄；segment 候选为 0。
    pub el: u64,
    pub tag: String,
}

impl Candidate {
    pub fn point(x: i32, y: i32, el: u64) -> Self {
        Self { x, y, w: None, h: None, el, tag: String::new() }
    }

    pub fn rect(x: i32, y: i32, w: i32, h: i32, el: u64) -> Self {
        Self { x, y, w: Some(w), h: Some(h), el, tag: String::new() }
    }

    fn area(&self) -> i32 {
        match (self.w, self.h) {
            (Some(w), Some(h)) => w * h,
            _ => 0,
        }
    }
}

/// 归一化选项（对齐 `Hint.MinSide / MaxTargets` 配置）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct NormalizeOptions {
    pub min_side: i32,
    pub max_targets: usize,
}

impl Default for NormalizeOptions {
    fn default() -> Self {
        Self { min_side: 8, max_targets: 1200 }
    }
}

/// 轴对齐矩形（用于剪裁与边界）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Rect {
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
}

/// 规则：a 排在 b 前 —— 上到下，同行左到右（对齐 `Hint.Before`）。
fn before(a: &Candidate, b: &Candidate) -> bool {
    a.y < b.y || (a.y == b.y && a.x < b.x)
}

/// 归一化：去重/近邻合并/排序/截断。
pub fn normalize(items: &[Candidate], opts: &NormalizeOptions) -> Vec<Candidate> {
    let mut out: Vec<Candidate> = Vec::new();
    let mut seen: std::collections::HashSet<(i32, i32)> = std::collections::HashSet::new();

    for item in items {
        // 矩形有效性：w/h 都在且为正；薄条（短边 < min_side）丢弃。
        let (w, h) = match (item.w, item.h) {
            (Some(w), Some(h)) if w > 0 && h > 0 => {
                if w.min(h) < opts.min_side {
                    continue;
                }
                (w, h)
            }
            _ => (0, 0),
        };
        let has_rect = item.w.is_some() && item.h.is_some();

        if !has_rect {
            if !seen.insert((item.x, item.y)) {
                continue;
            }
            out.push(item.clone());
            continue;
        }

        // 中心/尺寸还原成矩形做重叠比较。
        let l = item.x - w / 2;
        let t = item.y - h / 2;
        let r = l + w;
        let b = t + h;

        let mut dup = false;
        for (idx, kept) in out.iter().enumerate() {
            let (Some(kw), Some(kh)) = (kept.w, kept.h) else { continue };
            let kl = kept.x - kw / 2;
            let kt = kept.y - kh / 2;
            let kr = kl + kw;
            let kb = kt + kh;

            let ix = 0.max(r.min(kr) - l.max(kl));
            let iy = 0.max(b.min(kb) - t.max(kt));
            if ix * iy <= 0 {
                continue;
            }
            let small = (w * h).min(kw * kh);
            let overlap = (ix * iy) as f64 / small as f64;
            // 高重叠门限 0.5：并排兄弟只共边、几乎不重叠，不会被并掉。
            if overlap < 0.5 {
                continue;
            }

            let same_center = kept.x == item.x && kept.y == item.y;
            let c_in_k = item.x >= kl && item.x <= kr && item.y >= kt && item.y <= kb;
            let k_in_c = kept.x >= l && kept.x <= r && kept.y >= t && kept.y <= b;
            if !same_center && !c_in_k && !k_in_c {
                continue;
            }

            // 父子/祖先重叠：保留内层（面积更小），丢掉外围包裹层。
            if item.w.unwrap() * item.h.unwrap() < kw * kh {
                out[idx] = item.clone();
            }
            dup = true;
            break;
        }

        if !dup {
            seen.insert((item.x, item.y));
            out.push(item.clone());
        }
    }

    out.sort_by(before_cmp);
    if out.len() > opts.max_targets {
        out.truncate(opts.max_targets);
    }
    out
}

fn before_cmp(a: &Candidate, b: &Candidate) -> std::cmp::Ordering {
    if before(a, b) {
        std::cmp::Ordering::Less
    } else if before(b, a) {
        std::cmp::Ordering::Greater
    } else {
        std::cmp::Ordering::Equal
    }
}

/// 只保留落在窗口矩形内（`tol` px 容差）的候选；纯点按中心判。
pub fn clip_to_window(items: &[Candidate], win: &Rect, tol: i32) -> Vec<Candidate> {
    items
        .iter()
        .filter(|c| {
            c.x >= win.x - tol && c.x <= win.x + win.w + tol &&
            c.y >= win.y - tol && c.y <= win.y + win.h + tol
        })
        .cloned()
        .collect()
}

/// 前缀过滤：标签以 `prefix` 开头（对齐 `Hint.Filter / Type`）。
pub fn matches_prefix(c: &Candidate, prefix: &str) -> bool {
    c.tag.starts_with(prefix)
}

/// 覆盖层包围盒：候选包围盒 + 内边距；无候选返回 `None`。
pub fn overlay_bounds(items: &[Candidate], pad_x: i32, pad_y: i32) -> Option<Rect> {
    let first = items.first()?;
    let mut min_x = first.x;
    let mut max_x = first.x;
    let mut min_y = first.y;
    let mut max_y = first.y;
    for c in items {
        min_x = min_x.min(c.x);
        max_x = max_x.max(c.x);
        min_y = min_y.min(c.y);
        max_y = max_y.max(c.y);
    }
    Some(Rect {
        x: min_x - pad_x,
        y: min_y - pad_y,
        w: (max_x - min_x + pad_x * 2).max(1),
        h: (max_y - min_y + pad_y * 2).max(1),
    })
}

/// 徽章样式规格（对齐 `Hint.StyleSpec`；未知值回退 classic）。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct StyleSpec {
    pub bg: String,
    pub fg: String,
    pub rim: bool,
    pub palette: Vec<String>,
}

pub fn style_spec(name: &str) -> StyleSpec {
    match name.trim().to_lowercase().as_str() {
        "gold" => StyleSpec {
            bg: "FFD60A".to_string(),
            fg: "171717".to_string(),
            rim: false,
            palette: Vec::new(),
        },
        "neon" => StyleSpec {
            bg: "161022".to_string(),
            fg: "D8CCFF".to_string(),
            rim: true,
            palette: vec!["C77DFF", "E0AAFF", "9D4EDD", "F15BB5"]
                .into_iter().map(String::from).collect(),
        },
        "outline" => StyleSpec {
            bg: "0D0D0F".to_string(),
            fg: String::new(),
            rim: true,
            palette: vec!["FF8C42", "7ED957", "FF5C5C", "4DD0E1", "B388FF", "FFB627"]
                .into_iter().map(String::from).collect(),
        },
        _ => StyleSpec {
            bg: "252932".to_string(),
            fg: "FFBE78".to_string(),
            rim: false,
            palette: Vec::new(),
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn c(x: i32, y: i32, w: i32, h: i32) -> Candidate {
        Candidate::rect(x, y, w, h, 0)
    }

    #[test]
    fn parent_child_keeps_inner_only() {
        let r = normalize(&[c(200, 100, 200, 40), c(200, 100, 60, 20)], &Default::default());
        assert_eq!(r.len(), 1);
        assert_eq!((r[0].w, r[0].h), (Some(60), Some(20)));
    }

    #[test]
    fn side_by_side_siblings_kept_both() {
        let r = normalize(&[c(100, 100, 80, 24), c(200, 100, 80, 24)], &Default::default());
        assert_eq!(r.len(), 2);
    }

    #[test]
    fn same_center_dedup() {
        let r = normalize(&[c(150, 90, 60, 20), c(150, 90, 60, 20)], &Default::default());
        assert_eq!(r.len(), 1);
    }

    #[test]
    fn plain_points_dedup_exactly_no_overlap_merge() {
        let r = normalize(
            &[Candidate::point(10, 20, 0), Candidate::point(10, 20, 0), Candidate::point(30, 40, 0)],
            &Default::default(),
        );
        assert_eq!(r.len(), 2);
    }

    #[test]
    fn vertically_separated_bars_kept_both() {
        let r = normalize(&[c(100, 80, 160, 30), c(100, 150, 160, 30)], &Default::default());
        assert_eq!(r.len(), 2);
    }

    #[test]
    fn offset_inner_replaces_wrapper() {
        let r = normalize(&[c(300, 120, 200, 40), c(310, 120, 40, 20)], &Default::default());
        assert_eq!(r.len(), 1);
        assert_eq!((r[0].w, r[0].h), (Some(40), Some(20)));
    }

    #[test]
    fn thin_slivers_dropped() {
        let opts = NormalizeOptions { min_side: 8, max_targets: 1200 };
        let r = normalize(&[c(100, 100, 3, 18)], &opts);
        assert!(r.is_empty());
    }

    #[test]
    fn sorted_top_to_bottom_left_to_right() {
        let r = normalize(&[c(200, 100, 20, 20), c(100, 50, 20, 20), c(100, 100, 20, 20)], &Default::default());
        let ys: Vec<(i32, i32)> = r.iter().map(|c| (c.y, c.x)).collect();
        assert_eq!(ys, vec![(50, 100), (100, 100), (100, 200)]);
    }

    #[test]
    fn clip_keeps_inside_window_with_tolerance() {
        let win = Rect { x: 0, y: 0, w: 100, h: 100 };
        let items = vec![c(50, 50, 10, 10), c(150, 50, 10, 10), c(2, 2, 10, 10)];
        let r = clip_to_window(&items, &win, 2);
        assert_eq!(r.len(), 2);
    }

    #[test]
    fn overlay_bounds_with_padding() {
        let items = vec![c(10, 10, 4, 4), c(90, 50, 4, 4)];
        let b = overlay_bounds(&items, 26, 18).unwrap();
        assert_eq!(b.x, -16);
        assert_eq!(b.y, -8);
        assert!(b.w > 0 && b.h > 0);
    }

    #[test]
    fn style_specs_resolve_and_unknown_falls_back() {
        assert_eq!(style_spec("classic").bg, "252932");
        assert_eq!(style_spec("gold").fg, "171717");
        assert_eq!(style_spec("neon").palette.len(), 4);
        assert_eq!(style_spec("outline").palette.len(), 6);
        assert_eq!(style_spec("zzz").bg, "252932");
    }
}
