use crate::{capture, config::Config, segment};
use serde::Serialize;

#[derive(Serialize)]
struct CaptureInfo {
    x: i32,
    y: i32,
    width: u32,
    height: u32,
}

#[derive(Serialize)]
struct Response {
    status: &'static str,
    capture: Option<CaptureInfo>,
    targets: Vec<segment::Target>,
    count: usize,
    elapsed_ms: f64,
    error: Option<String>,
}

pub fn error_json(message: &str) -> String {
    serde_json::to_string(&Response {
        status: "error",
        capture: None,
        targets: vec![],
        count: 0,
        elapsed_ms: 0.0,
        error: Some(message.into()),
    })
    .unwrap()
}

pub fn detect_json(input: &str) -> String {
    let start = std::time::Instant::now();
    let mut cfg: Config = match serde_json::from_str(input) {
        Ok(v) => v,
        Err(e) => return error_json(&format!("invalid config JSON: {e}")),
    };
    if let Err(e) = cfg.validate() {
        return error_json(&e);
    }
    let shot = match capture::capture(&cfg) {
        Ok(v) => v,
        Err(e) => return error_json(&e),
    };
    let r = shot.screen_rect;
    let targets = segment::detect(&shot.image, r, &cfg);
    let elapsed = start.elapsed().as_secs_f64() * 1000.0;
    serde_json::to_string(&Response {
        status: "ok",
        capture: Some(CaptureInfo {
            x: r.x,
            y: r.y,
            width: r.width,
            height: r.height,
        }),
        count: targets.len(),
        targets,
        elapsed_ms: elapsed,
        error: None,
    })
    .unwrap_or_else(|e| error_json(&format!("serialize response: {e}")))
}
