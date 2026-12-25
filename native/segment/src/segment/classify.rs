use super::components::{distance, Blob, IRect};
use super::noise::{Limits, PICTURE_FILL};
use std::collections::BTreeMap;

const MAX_CONTROL_HEIGHT: usize = 64;
const MAX_TARGET_WIDTH: usize = 650;
const MAX_PICTURE_SIDE: usize = 5 * MAX_CONTROL_HEIGHT;
const MIN_PICTURE_SIDE: usize = 16;
const MIN_FRAME_SIDE: usize = 10;
const FRAME_COVER: f64 = 0.7;
const LINE_ART_FILL: f64 = 0.1;
const LINE_LENGTH: usize = 12;
const LINE_THICKNESS: usize = 2;
const MIN_TARGET_AREA: usize = 12;
const MARK_GAP: usize = 2;
const WORD_GAP: f64 = 0.4;
const PHRASE_GAP: f64 = 0.6;
const ICON_SIDE: usize = 12;
const INK_COS: f64 = 0.97;
const INK_RATIO: f64 = 0.5;
const BG_MATCH: i32 = 40;
const SMALL_GLYPH: usize = 6;
const SMALL_COUNT: usize = 12;
const SHELL_CHILD: usize = 4;
const COINCIDENT_SLACK: usize = 3;
const COINCIDENT_SHARE: usize = 5;
const GRID_CELL: usize = 32;

pub(super) fn limits(scale: f64, mode: &str) -> Limits {
    let px = |v: f64| ((v * scale).round() as usize).max(1);
    Limits {
        max_control_height: px(MAX_CONTROL_HEIGHT as f64),
        max_target_width: px(MAX_TARGET_WIDTH as f64),
        max_picture_side: px(MAX_PICTURE_SIDE as f64),
        min_picture_side: px(MIN_PICTURE_SIDE as f64),
        min_frame_side: px(MIN_FRAME_SIDE as f64),
        line_length: px(LINE_LENGTH as f64),
        line_thickness: px(LINE_THICKNESS as f64),
        min_target_area: ((MIN_TARGET_AREA as f64 * scale * scale).round() as usize).max(1),
        mark_gap: px(MARK_GAP as f64),
        small_glyph: px(SMALL_GLYPH as f64),
        icon_side: px(ICON_SIDE as f64),
        label_gap: WORD_GAP,
        phrases: mode == "phrases",
        text_only_icons: mode == "controls",
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Kind {
    Glyph,
    Line,
    Picture,
    Control,
    Container,
}
fn fits(b: &Blob, l: &Limits) -> bool {
    b.height() <= l.max_control_height && b.width() <= l.max_target_width
}
fn is_frame(b: &Blob, l: &Limits) -> bool {
    let (w, h) = (b.width(), b.height());
    if w < l.min_frame_side || h < l.min_frame_side {
        return false;
    }
    let covered = |ink: usize, len: usize| (ink as f64) >= FRAME_COVER * (len as f64);
    covered(b.top[0].max(b.top[1]), w)
        && covered(b.bottom[0].max(b.bottom[1]), w)
        && covered(b.left_rows, h)
        && covered(b.right_rows, h)
}

struct Grid {
    cols: usize,
    rows: usize,
    cells: Vec<Vec<usize>>,
}
impl Grid {
    fn new(blobs: &[Blob], pad: impl Fn(&Blob) -> usize) -> Self {
        let max_x = blobs.iter().map(|b| b.max_x).max().unwrap_or(0);
        let max_y = blobs.iter().map(|b| b.max_y).max().unwrap_or(0);
        let cols = max_x / GRID_CELL + 1;
        let rows = max_y / GRID_CELL + 1;
        let mut cells = vec![Vec::new(); cols * rows];
        for (i, b) in blobs.iter().enumerate() {
            let p = pad(b);
            let (x0, y0, x1, y1) = Self::span_for(
                b.min_x.saturating_sub(p),
                b.min_y.saturating_sub(p),
                b.max_x.saturating_add(p),
                b.max_y.saturating_add(p),
                cols,
                rows,
            );
            for cy in y0..=y1 {
                for cx in x0..=x1 {
                    cells[cy * cols + cx].push(i);
                }
            }
        }
        Self { cols, rows, cells }
    }
    fn span_for(
        min_x: usize,
        min_y: usize,
        max_x: usize,
        max_y: usize,
        cols: usize,
        rows: usize,
    ) -> (usize, usize, usize, usize) {
        let clamp = |v: usize, n: usize| (v / GRID_CELL).min(n - 1);
        (
            clamp(min_x.max(0), cols),
            clamp(min_y.max(0), rows),
            clamp(max_x.max(0), cols),
            clamp(max_y.max(0), rows),
        )
    }
    fn span(&self, x0: usize, y0: usize, x1: usize, y1: usize) -> (usize, usize, usize, usize) {
        Self::span_for(x0, y0, x1, y1, self.cols, self.rows)
    }
    fn at(&self, x: usize, y: usize) -> &[usize] {
        let (x0, y0, _, _) = self.span(x, y, x, y);
        &self.cells[y0 * self.cols + x0]
    }
    fn each(&self, x0: usize, y0: usize, x1: usize, y1: usize, mut f: impl FnMut(usize)) {
        let (a, b, c, d) = self.span(x0, y0, x1, y1);
        for y in b..=d {
            for x in a..=c {
                for &i in &self.cells[y * self.cols + x] {
                    f(i);
                }
            }
        }
    }
}
fn holders(blobs: &[Blob], kinds: &[Kind]) -> Vec<isize> {
    let grid = Grid::new(blobs, |_| 0);
    let mut out = vec![-1; blobs.len()];
    for (i, b) in blobs.iter().enumerate() {
        let own = b.width() * b.height();
        let mut best = usize::MAX;
        for &j in grid.at(b.center_x(), b.center_y()) {
            let o = &blobs[j];
            if j == i || kinds[j] == Kind::Line || !o.encloses(b) {
                continue;
            }
            let area = o.width() * o.height();
            if area > own && area < best {
                best = area;
                out[i] = j as isize;
            }
        }
    }
    out
}
fn drop_separators(blobs: &[Blob], glyphs: &mut [bool], l: &Limits) {
    let grid = Grid::new(blobs, |_| l.mark_gap + 1);
    for i in 0..blobs.len() {
        let b = &blobs[i];
        if !glyphs[i] || b.width() > l.line_thickness + 1 || b.height() < l.small_glyph + l.mark_gap
        {
            continue;
        }
        let reach = b.height();
        let (mut touching, mut left, mut right) = (false, false, false);
        grid.each(
            b.min_x.saturating_sub(reach),
            b.min_y,
            b.max_x.saturating_add(reach),
            b.max_y,
            |j| {
                let o = &blobs[j];
                if j == i || !glyphs[j] || o.max_y < b.min_y || o.min_y > b.max_y {
                    return;
                }
                let gap = (o.min_x.max(b.min_x) as isize) - (o.max_x.min(b.max_x) as isize) - 1;
                if gap <= l.mark_gap as isize {
                    touching = true;
                } else if gap <= reach as isize && o.max_x < b.min_x {
                    left = true;
                } else if gap <= reach as isize && o.min_x > b.max_x {
                    right = true;
                }
            },
        );
        if !touching && left && right {
            glyphs[i] = false;
        }
    }
}
fn find(parent: &mut [usize], mut a: usize) -> usize {
    while parent[a] != a {
        let p = parent[parent[a]];
        parent[a] = p;
        a = p;
    }
    a
}
fn group_labels(blobs: &[Blob], glyphs: &[bool], scope: &[isize], l: &Limits) -> Vec<usize> {
    let mut parent: (Vec<usize>) = (0..blobs.len()).collect();
    let reach = |b: &Blob| ((l.label_gap * b.height() as f64) as usize) + l.mark_gap;
    let grid = Grid::new(blobs, reach);
    for i in 0..blobs.len() {
        if !glyphs[i] {
            continue;
        }
        let a = &blobs[i];
        let pad = reach(a);
        grid.each(
            a.min_x.saturating_sub(pad),
            a.min_y.saturating_sub(pad),
            a.max_x + pad,
            a.max_y + pad,
            |j| {
                if j <= i || !glyphs[j] || scope[j] != scope[i] {
                    return;
                }
                let ri = find(&mut parent, i);
                let rj = find(&mut parent, j);
                if ri != rj && same_label(a, &blobs[j], l) {
                    parent[rj] = ri;
                }
            },
        );
    }
    (0..blobs.len()).map(|i| find(&mut parent, i)).collect()
}
fn same_label(a: &Blob, b: &Blob, l: &Limits) -> bool {
    if a.encloses(b) || b.encloses(a) {
        return false;
    }
    let gap_x = (a.min_x.max(b.min_x) as isize) - (a.max_x.min(b.max_x) as isize) - 1;
    let gap_y = (a.min_y.max(b.min_y) as isize) - (a.max_y.min(b.max_y) as isize) - 1;
    let lo = a.height().min(b.height());
    let hi = a.height().max(b.height());
    let mark = a.count.min(b.count) <= SMALL_COUNT || lo <= l.line_thickness + 1 || lo * 3 <= hi;
    if gap_x < 0 && gap_y <= l.mark_gap as isize && mark {
        return true;
    }
    if gap_y >= 0 || (-gap_y) * 2 < lo as isize {
        return false;
    }
    let ink_gap = gap_x + 1;
    let ink_height = hi.saturating_sub(1);
    if (ink_gap as f64) > (l.label_gap * ink_height as f64).max(l.mark_gap as f64)
        || distance(a.bg, b.bg) > BG_MATCH
    {
        return false;
    }
    lo < l.small_glyph || same_ink(a, b)
}
fn same_ink(a: &Blob, b: &Blob) -> bool {
    let (mut dot, mut na, mut nb) = (0f64, 0f64, 0f64);
    for k in 0..3 {
        let va = (a.ink.0[k] - a.bg.0[k]) as f64;
        let vb = (b.ink.0[k] - b.bg.0[k]) as f64;
        dot += va * vb;
        na += va * va;
        nb += vb * vb;
    }
    if dot <= 0.0 || dot * dot < INK_COS * INK_COS * na * nb {
        return false;
    }
    if a.count > SMALL_COUNT && b.count > SMALL_COUNT {
        na.min(nb) >= INK_RATIO * INK_RATIO * na.max(nb)
    } else {
        true
    }
}
fn join_phrases(
    blobs: &[Blob],
    glyphs: &[bool],
    words: &mut [usize],
    phrases: &[usize],
    l: &Limits,
) {
    let mut spans: BTreeMap<usize, (usize, usize)> = BTreeMap::new();
    for i in 0..blobs.len() {
        if !glyphs[i] {
            continue;
        }
        spans
            .entry(phrases[i])
            .and_modify(|s| {
                s.0 = s.0.min(blobs[i].min_x);
                s.1 = s.1.max(blobs[i].max_x);
            })
            .or_insert((blobs[i].min_x, blobs[i].max_x));
    }
    for i in 0..blobs.len() {
        if glyphs[i] {
            if let Some(&(x0, x1)) = spans.get(&phrases[i]) {
                if x1 - x0 + 1 <= l.max_target_width {
                    words[i] = phrases[i];
                }
            }
        }
    }
}
fn captions(words: &BTreeMap<usize, IRect>) -> usize {
    let boxes: Vec<IRect> = words.values().copied().collect();
    let mut parent: (Vec<usize>) = (0..boxes.len()).collect();
    for i in 0..boxes.len() {
        for j in i + 1..boxes.len() {
            let a = boxes[i];
            let b = boxes[j];
            let overlap = a.y1.min(b.y1) as isize - a.y0.max(b.y0) as isize;
            let gap = (a.x0.max(b.x0) as isize) - (a.x1.min(b.x1) as isize);
            if overlap * 2 >= a.height().min(b.height()) as isize
                && gap * 2 <= a.height().max(b.height()) as isize
            {
                let x = find(&mut parent, j);
                let y = find(&mut parent, i);
                parent[x] = y;
            }
        }
    }
    (0..boxes.len())
        .filter(|&i| find(&mut parent, i) == i)
        .count()
}
fn drop_coincident(targets: Vec<IRect>) -> Vec<IRect> {
    let center = |r: IRect| ((r.x0 + r.x1) / 2, (r.y0 + r.y1) / 2);
    let mut cells: BTreeMap<(usize, usize), Vec<usize>> = BTreeMap::new();
    for (i, t) in targets.iter().enumerate() {
        let (x, y) = center(*t);
        cells
            .entry((x / GRID_CELL, y / GRID_CELL))
            .or_default()
            .push(i);
    }
    let mut dropped = vec![false; targets.len()];
    for (i, &outer) in targets.iter().enumerate() {
        let (ox, oy) = center(outer);
        let slack = COINCIDENT_SLACK.max(outer.width().min(outer.height()) / COINCIDENT_SHARE);
        let x0 = ox.saturating_sub(slack) / GRID_CELL;
        let x1 = (ox + slack) / GRID_CELL;
        let y0 = oy.saturating_sub(slack) / GRID_CELL;
        let y1 = (oy + slack) / GRID_CELL;
        for cy in y0..=y1 {
            for cx in x0..=x1 {
                if let Some(indices) = cells.get(&(cx, cy)) {
                    for &j in indices {
                        let inner = targets[j];
                        if j == i || dropped[j] || inner == outer || !outer.contains(inner) {
                            continue;
                        }
                        let (ix, iy) = center(inner);
                        if ix.abs_diff(ox) <= slack && iy.abs_diff(oy) <= slack {
                            dropped[j] = true;
                        }
                    }
                }
            }
        }
    }
    targets
        .into_iter()
        .enumerate()
        .filter_map(|(i, t)| if dropped[i] { None } else { Some(t) })
        .collect()
}

pub(super) fn classify(blobs: &[Blob], l: Limits) -> Vec<IRect> {
    let mut kinds = vec![Kind::Glyph; blobs.len()];
    for (i, b) in blobs.iter().enumerate() {
        let (w, h) = (b.width(), b.height());
        if (h <= l.line_thickness && w >= l.line_length)
            || (w <= l.line_thickness && h >= l.line_length)
        {
            kinds[i] = Kind::Line;
        } else if w.max(h) >= 3 * l.line_length
            && !is_frame(b, &l)
            && (b.count as f64) < LINE_ART_FILL * (w * h) as f64
        {
            kinds[i] = Kind::Line;
        } else if w >= l.min_picture_side
            && h >= l.min_picture_side
            && (b.count as f64) >= PICTURE_FILL * (w * h) as f64
        {
            kinds[i] = Kind::Picture;
        }
    }
    let holder = holders(blobs, &kinds);
    for (i, &j) in holder.iter().enumerate() {
        if j < 0 || kinds[j as usize] != Kind::Glyph {
            continue;
        }
        let child = &blobs[i];
        let shell = &blobs[j as usize];
        let substantial =
            child.count > SMALL_COUNT && child.height() * SHELL_CHILD >= shell.height();
        if !substantial && !is_frame(shell, &l) {
            continue;
        }
        kinds[j as usize] = Kind::Container;
        if fits(shell, &l) {
            kinds[j as usize] = Kind::Control;
        }
    }
    let mut scope = vec![-1isize; blobs.len()];
    for i in 0..blobs.len() {
        let mut j = holder[i];
        while j >= 0 && kinds[j as usize] == Kind::Glyph && !is_frame(&blobs[j as usize], &l) {
            j = holder[j as usize];
        }
        scope[i] = j;
    }
    let in_picture = |i: usize| {
        let mut j = scope[i];
        while j >= 0 {
            if kinds[j as usize] == Kind::Picture {
                return true;
            }
            j = scope[j as usize];
        }
        false
    };
    let mut glyphs = vec![false; blobs.len()];
    for i in 0..blobs.len() {
        glyphs[i] = kinds[i] == Kind::Glyph
            && !is_frame(&blobs[i], &l)
            && fits(&blobs[i], &l)
            && !in_picture(i);
    }
    drop_separators(blobs, &mut glyphs, &l);
    let mut label = group_labels(blobs, &glyphs, &scope, &l);
    if l.phrases {
        let mut wide = l.clone();
        wide.label_gap = PHRASE_GAP;
        let phrase_labels = group_labels(blobs, &glyphs, &scope, &wide);
        join_phrases(blobs, &glyphs, &mut label, &phrase_labels, &l);
    }
    let mut word_boxes: Vec<BTreeMap<usize, IRect>> = vec![BTreeMap::new(); blobs.len()];
    let mut frame_parts = vec![0usize; blobs.len()];
    for i in 0..blobs.len() {
        let j = scope[i];
        if j < 0 || kinds[j as usize] != Kind::Control || kinds[i] == Kind::Line {
            continue;
        }
        let j = j as usize;
        if !glyphs[i] {
            frame_parts[j] += 1;
            continue;
        }
        word_boxes[j]
            .entry(label[i])
            .and_modify(|r| *r = r.union(blobs[i].rect()))
            .or_insert(blobs[i].rect());
    }
    for j in 0..blobs.len() {
        if kinds[j] == Kind::Control && frame_parts[j] + captions(&word_boxes[j]) >= 2 {
            kinds[j] = Kind::Container;
        }
    }
    let absorbed = |i: usize| {
        let mut j = scope[i];
        while j >= 0 {
            if kinds[j as usize] == Kind::Control || kinds[j as usize] == Kind::Picture {
                return true;
            }
            j = scope[j as usize];
        }
        false
    };
    let mut targets = Vec::with_capacity(blobs.len() / 4);
    let mut boxes: BTreeMap<usize, IRect> = BTreeMap::new();
    for i in 0..blobs.len() {
        let b = &blobs[i];
        if absorbed(i) {
            continue;
        }
        if glyphs[i] {
            boxes
                .entry(label[i])
                .and_modify(|r| *r = r.union(b.rect()))
                .or_insert(b.rect());
        } else if kinds[i] == Kind::Control
            || (kinds[i] == Kind::Glyph && is_frame(b, &l) && fits(b, &l))
            || (kinds[i] == Kind::Picture
                && b.height() <= l.max_picture_side
                && b.width() <= l.max_picture_side)
        {
            targets.push(b.rect());
        }
    }
    for (_, boxr) in boxes {
        if boxr.area() < l.min_target_area || boxr.width() > l.max_target_width {
            continue;
        }
        if l.text_only_icons && (boxr.height() < l.icon_side || boxr.width() > 2 * boxr.height()) {
            continue;
        }
        targets.push(boxr);
    }
    drop_coincident(targets)
}
