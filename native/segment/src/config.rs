use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct Config {
    /// Neru's original segment target mode: words, phrases, controls.
    pub mode: String,
    /// Capture source: screen, window, or monitor.
    pub capture: String,
    /// HWND for capture="window".
    pub hwnd: u64,
    /// Zero-based monitor index for capture="monitor".
    pub monitor: usize,
    /// Captured frame pixels per logical pixel, matching Neru's scale contract.
    pub scale: f64,
}
impl Default for Config {
    fn default() -> Self {
        Self {
            mode: "words".into(),
            capture: "screen".into(),
            hwnd: 0,
            monitor: 0,
            scale: 1.0,
        }
    }
}
impl Config {
    pub fn validate(&mut self) -> Result<(), String> {
        if !["words", "phrases", "controls"].contains(&self.mode.as_str()) {
            return Err(format!("unsupported mode: {}", self.mode));
        }
        if !["screen", "window", "monitor"].contains(&self.capture.as_str()) {
            return Err(format!("unsupported capture: {}", self.capture));
        }
        if self.capture == "window" && self.hwnd == 0 {
            return Err("hwnd is required when capture='window'".into());
        }
        if !self.scale.is_finite() || self.scale <= 0.0 {
            return Err("scale must be finite and greater than zero".into());
        }
        Ok(())
    }
}
