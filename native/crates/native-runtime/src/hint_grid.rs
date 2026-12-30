//! Hint 网格兜底纯几何（Phase 5，不含采集/渲染/真机取数）。
//!
//! 语义对齐 `modules/Hint.ahk` `GridStart / GridPick / GridStart2`：
//! 候选不可用时退化为 3×3 网格；选中一格再把该格再三等分，最多 3 层，格子过小即落点。
//!
//! ## 边界（留真机/渲染）
//! - 初始窗口/客户区矩形由真机层取好传入；覆盖层渲染与跳转由运行时层负责。

// 本模块为 Phase 5 休眠核心，平台/运行时 FFI 接入前不被外部引用；先关闭 dead_code 告警。
#![allow(dead_code)]

/// 网格矩形（含当前分层深度）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct GridRect {
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
    pub depth: i32,
}

const MAX_DEPTH: i32 = 3;
const MIN_SIDE: i32 = 24;

/// 是否已是落点（不再继续细分）。
pub fn is_terminal(g: &GridRect) -> bool {
    g.depth >= MAX_DEPTH || g.w < MIN_SIDE || g.h < MIN_SIDE
}

/// 矩形中心。
pub fn center(g: &GridRect) -> (i32, i32) {
    (g.x + g.w / 2, g.y + g.h / 2)
}

/// 选中第 `n`（1..9）格后得到的子格；已是落点返回 `None`。
pub fn pick(parent: &GridRect, n: u32) -> Option<GridRect> {
    if is_terminal(parent) || !(1..=9).contains(&n) {
        return None;
    }
    let k = (n - 1) as i32;
    let col = k % 3;
    let row = k / 3;
    let child = GridRect {
        x: parent.x + col * parent.w / 3,
        y: parent.y + row * parent.h / 3,
        w: parent.w / 3,
        h: parent.h / 3,
        depth: parent.depth + 1,
    };
    Some(child)
}

/// 一格的 9 个候选中心（标签 1..9，`el=0`）。
pub fn grid_cells(parent: &GridRect) -> Vec<super::hint_candidate::Candidate> {
    let mut out = Vec::with_capacity(9);
    for i in 0..9 {
        let col = i % 3;
        let row = i / 3;
        let cx = parent.x + col * parent.w / 3 + parent.w / 6;
        let cy = parent.y + row * parent.h / 3 + parent.h / 6;
        out.push(super::hint_candidate::Candidate {
            x: cx,
            y: cy,
            w: None,
            h: None,
            el: 0,
            tag: (i + 1).to_string(),
        });
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pick_subdivides_into_nine_and_advances_depth() {
        let g = GridRect { x: 0, y: 0, w: 300, h: 300, depth: 0 };
        let child = pick(&g, 5).unwrap(); // 中心格
        assert_eq!(child, GridRect { x: 100, y: 100, w: 100, h: 100, depth: 1 });
        assert!(!is_terminal(&child));
        assert_eq!(center(&child), (150, 150));
    }

    #[test]
    fn terminal_at_depth_or_small_side() {
        let deep = GridRect { x: 0, y: 0, w: 100, h: 100, depth: 3 };
        assert!(is_terminal(&deep));
        let small = GridRect { x: 0, y: 0, w: 20, h: 200, depth: 0 };
        assert!(is_terminal(&small));
    }

    #[test]
    fn pick_none_when_terminal_or_bad_index() {
        let g = GridRect { x: 0, y: 0, w: 100, h: 100, depth: 3 };
        assert!(pick(&g, 1).is_none());
        let fresh = GridRect { x: 0, y: 0, w: 300, h: 300, depth: 0 };
        assert!(pick(&fresh, 0).is_none());
        assert!(pick(&fresh, 10).is_none());
    }

    #[test]
    fn grid_cells_span_parent_center() {
        let g = GridRect { x: 0, y: 0, w: 300, h: 300, depth: 0 };
        let cells = grid_cells(&g);
        assert_eq!(cells.len(), 9);
        assert_eq!(cells[4].x, 150);
        assert_eq!(cells[4].y, 150);
        assert_eq!(cells[0].tag, "1");
        assert_eq!(cells[8].tag, "9");
    }
}
