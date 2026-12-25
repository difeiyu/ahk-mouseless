use serde::Serialize;

#[derive(Debug, Clone, Copy, Default, Serialize)]
pub struct Rect {
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
}

impl Rect {
    pub fn right(&self) -> i32 {
        self.x + self.width as i32
    }
    pub fn bottom(&self) -> i32 {
        self.y + self.height as i32
    }
    pub fn center_x(&self) -> i32 {
        self.x + self.width as i32 / 2
    }
    pub fn center_y(&self) -> i32 {
        self.y + self.height as i32 / 2
    }
    pub fn area(&self) -> u64 {
        self.width as u64 * self.height as u64
    }

    pub fn union(&self, other: &Rect) -> Rect {
        let x = self.x.min(other.x);
        let y = self.y.min(other.y);
        let r = self.right().max(other.right());
        let b = self.bottom().max(other.bottom());
        Rect {
            x,
            y,
            width: (r - x).max(0) as u32,
            height: (b - y).max(0) as u32,
        }
    }

    pub fn intersects_y(&self, other: &Rect, tolerance: i32) -> bool {
        self.y <= other.bottom() + tolerance && other.y <= self.bottom() + tolerance
    }
}
