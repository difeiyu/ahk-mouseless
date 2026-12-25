use image::RgbaImage;

pub(super) const RIM_WIDTH: usize = 2;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) struct Rgb(pub [i32; 3]);

#[derive(Clone, Debug)]
pub(super) struct Blob {
    pub min_x: usize,
    pub min_y: usize,
    pub max_x: usize,
    pub max_y: usize,
    pub count: usize,
    pub bg: Rgb,
    pub ink: Rgb,
    pub ink_dist: i32,
    pub top: [usize; RIM_WIDTH],
    pub bottom: [usize; RIM_WIDTH],
    pub left_rows: usize,
    pub right_rows: usize,
    pub last_left: isize,
    pub last_right: isize,
}
impl Blob {
    pub fn width(&self) -> usize {
        self.max_x - self.min_x + 1
    }
    pub fn height(&self) -> usize {
        self.max_y - self.min_y + 1
    }
    pub fn center_x(&self) -> usize {
        (self.min_x + self.max_x) / 2
    }
    pub fn center_y(&self) -> usize {
        (self.min_y + self.max_y) / 2
    }
    pub fn rect(&self) -> IRect {
        IRect::new(
            self.min_x + 1,
            self.min_y + 1,
            self.max_x + 1,
            self.max_y + 1,
        )
    }
    pub fn encloses(&self, o: &Blob) -> bool {
        self.min_x <= o.min_x
            && self.max_x >= o.max_x
            && self.min_y <= o.min_y
            && self.max_y >= o.max_y
    }
}
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) struct IRect {
    pub x0: usize,
    pub y0: usize,
    pub x1: usize,
    pub y1: usize,
}
impl IRect {
    pub fn new(x0: usize, y0: usize, x1: usize, y1: usize) -> Self {
        Self { x0, y0, x1, y1 }
    }
    pub fn width(self) -> usize {
        self.x1.saturating_sub(self.x0)
    }
    pub fn height(self) -> usize {
        self.y1.saturating_sub(self.y0)
    }
    pub fn area(self) -> usize {
        self.width().saturating_mul(self.height())
    }
    pub fn union(self, o: Self) -> Self {
        Self::new(
            self.x0.min(o.x0),
            self.y0.min(o.y0),
            self.x1.max(o.x1),
            self.y1.max(o.y1),
        )
    }
    pub fn contains(self, o: Self) -> bool {
        self.x0 <= o.x0 && self.y0 <= o.y0 && self.x1 >= o.x1 && self.y1 >= o.y1
    }
    pub fn intersects(self, o: Self) -> bool {
        self.x0 < o.x1 && o.x0 < self.x1 && self.y0 < o.y1 && o.y0 < self.y1
    }
}
#[derive(Clone, Copy, Debug)]
pub(super) struct Run {
    pub x0: usize,
    pub x1: usize,
    pub label: usize,
}
#[derive(Clone, Debug)]
pub(super) struct RunMap {
    pub runs: Vec<Run>,
    pub row_start: Vec<usize>,
}

pub(super) fn components(mask: &[bool], width: usize, height: usize) -> (Vec<Blob>, RunMap) {
    let mut runs: Vec<Run> = Vec::with_capacity(width.saturating_mul(height) / 16);
    let mut row_start = vec![0usize; height + 1];
    let mut parent: Vec<usize> = Vec::with_capacity(1024);
    fn find(parent: &mut [usize], mut a: usize) -> usize {
        while parent[a] != a {
            let p = parent[parent[a]];
            parent[a] = p;
            a = p;
        }
        a
    }
    let (mut prev0, mut prev1) = (0usize, 0usize);
    for y in 0..height {
        row_start[y] = runs.len();
        let row = &mask[y * width..(y + 1) * width];
        let mut x = 0;
        while x < width {
            if !row[x] {
                x += 1;
                continue;
            }
            let x0 = x;
            while x < width && row[x] {
                x += 1;
            }
            let x1 = x - 1;
            let mut label = None;
            while prev0 < prev1 && runs[prev0].x1 + 1 < x0 {
                prev0 += 1;
            }
            for above in &runs[prev0..prev1] {
                if above.x0 > x1 + 1 {
                    break;
                }
                let root = find(&mut parent, above.label);
                if let Some(cur) = label {
                    if root != cur {
                        let lo = root.min(cur);
                        let hi = root.max(cur);
                        parent[hi] = lo;
                        label = Some(lo);
                    }
                } else {
                    label = Some(root);
                }
            }
            let label = label.unwrap_or_else(|| {
                let n = parent.len();
                parent.push(n);
                n
            });
            runs.push(Run { x0, x1, label });
        }
        prev0 = row_start[y];
        prev1 = runs.len();
    }
    row_start[height] = runs.len();
    let mut index = vec![None; parent.len()];
    let mut blobs: Vec<Blob> = Vec::with_capacity(parent.len());
    for y in 0..height {
        for ri in row_start[y]..row_start[y + 1] {
            let root = find(&mut parent, runs[ri].label);
            let bi = if let Some(v) = index[root] {
                v
            } else {
                let v = blobs.len();
                index[root] = Some(v);
                blobs.push(Blob {
                    min_x: runs[ri].x0,
                    max_x: runs[ri].x1,
                    min_y: y,
                    max_y: y,
                    count: 0,
                    bg: Rgb::default(),
                    ink: Rgb::default(),
                    ink_dist: -1,
                    top: [0; RIM_WIDTH],
                    bottom: [0; RIM_WIDTH],
                    left_rows: 0,
                    right_rows: 0,
                    last_left: -1,
                    last_right: -1,
                });
                v
            };
            runs[ri].label = bi;
            let b = &mut blobs[bi];
            b.min_x = b.min_x.min(runs[ri].x0);
            b.max_x = b.max_x.max(runs[ri].x1);
            b.max_y = y;
            b.count += runs[ri].x1 - runs[ri].x0 + 1;
        }
    }
    (blobs, RunMap { runs, row_start })
}

pub(super) fn measure(img: &RgbaImage, blobs: &mut [Blob], ink: &RunMap) {
    let width = img.width() as usize;
    let raw = img.as_raw();
    for y in 0..ink.row_start.len() - 1 {
        for ri in ink.row_start[y]..ink.row_start[y + 1] {
            let run = ink.runs[ri];
            let b = &mut blobs[run.label];
            if b.ink_dist < 0 {
                let left = run.x0.saturating_sub(1) * 4;
                b.bg = Rgb([
                    raw[y * width * 4 + left] as i32,
                    raw[y * width * 4 + left + 1] as i32,
                    raw[y * width * 4 + left + 2] as i32,
                ]);
            }
            for x in run.x0..=run.x1 {
                let i = (y * width + x) * 4;
                let px = Rgb([raw[i] as i32, raw[i + 1] as i32, raw[i + 2] as i32]);
                let d = distance(px, b.bg);
                if d > b.ink_dist {
                    b.ink_dist = d;
                    b.ink = px;
                }
            }
            let n = run.x1 - run.x0 + 1;
            let top = y - b.min_y;
            if top < RIM_WIDTH {
                b.top[top] += n;
            }
            let bottom = b.max_y - y;
            if bottom < RIM_WIDTH {
                b.bottom[bottom] += n;
            }
            let depth = RIM_WIDTH.max(b.width().min(b.height()) / 2);
            if run.x0 < b.min_x + depth && b.last_left != y as isize {
                b.left_rows += 1;
                b.last_left = y as isize;
            }
            if (run.x1 as isize) > (b.max_x as isize) - (depth as isize)
                && b.last_right != y as isize
            {
                b.right_rows += 1;
                b.last_right = y as isize;
            }
        }
    }
}
pub(super) fn distance(from: Rgb, to: Rgb) -> i32 {
    (0..3).map(|k| (from.0[k] - to.0[k]).abs()).sum()
}
