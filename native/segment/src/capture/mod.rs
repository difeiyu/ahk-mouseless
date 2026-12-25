use crate::geometry::Rect;
use image::RgbaImage;

#[cfg(windows)]
mod windows_capture;

#[derive(Debug)]
pub struct Captured {
    pub image: RgbaImage,
    pub screen_rect: Rect,
}

pub fn capture(cfg: &crate::config::Config) -> Result<Captured, String> {
    #[cfg(windows)]
    {
        return windows_capture::capture(cfg);
    }
    #[cfg(not(windows))]
    {
        let _ = cfg;
        Err("screen capture is currently supported on Windows only".into())
    }
}
