# neru-segment-rs

Rust `cdylib` implementation of Neru's pixel-only Segment detector, with an AutoHotkey v2 wrapper.

## Algorithm source and port scope

The detector is ported against Neru repository commit:

`y3owk1n/neru@05384af8fb003ad09f6ca95d368daf090b144fef`

Original package: `internal/adapter/vision/segment/`

| Neru Go source | Rust port |
|---|---|
| `detect.go` | `src/segment/mod.rs` |
| `components.go` | `src/segment/components.rs` |
| `classify.go` | `src/segment/classify.rs` |
| `noise.go` | `src/segment/noise.rs` |
| `photo.go` | `src/segment/noise.rs` (photo re-masking functions) |

The port preserves the original algorithm's core stages and constants: per-channel right/down color-step detection (`inkStep=8`), run-based 8-connected components and union-find, pixel measurement, tile noise thresholds, dense-photo re-masking (`overlayStep=56`), blob hierarchy, frame/control/picture classification, separator removal, ink/background-aware label grouping, phrase grouping, icon-only Controls filtering, and coincident-target suppression.

The Go source is MIT-licensed. The Neru MIT notice is retained in `LICENSE`. This project is a port, not an official Neru release. The upstream commit is pinned here so later upstream changes do not silently change the parity target.

## Modes

- `words`: one target per Neru word/label grouping.
- `phrases`: joins same-color words into phrases subject to Neru's maximum target width.
- `controls`: returns controls, icons and small pictures; plain text labels are filtered to icon-like labels only.

The original thresholds are algorithm constants, not user-tunable knobs. The former prototype's `adaptive_block_size`, `adaptive_c`, `word_gap`, `phrase_gap`, `min_area`, `max_targets`, and `include_large_regions` options have been removed because they changed Neru's behavior.

## C ABI

```c
char *segment_version(void);
char *segment_detect_json(const char *utf8_json);
void segment_free_string(char *ptr);
```

The returned JSON string is allocated by Rust and must be released by calling `segment_free_string` exactly once. Input is UTF-8 JSON. AHK's wrapper sends ASCII-only config keys/values and decodes the response as UTF-8.

Example request:

```json
{"mode":"phrases","capture":"window","hwnd":123456,"scale":1.0}
```

`mode`: `words`, `phrases`, `controls`  
`capture`: `screen`, `window`, `monitor`  
`scale`: captured physical pixels per logical pixel, matching Neru's `Detect` scale contract.

The response coordinates are logical desktop coordinates, with the capture origin converted from physical pixels using the original scale. Mixed-DPI virtual desktops require per-monitor scale handling by the caller; a single scale for the entire virtual screen is not sufficient when displays use different scaling factors.

## AHK v2

`ahk/Segment.ahk` includes the bundled `ahk/JSON.ahk`; no external JSON package is required. The bundled JSON implementation is by thqby/HotKeyIt and has its own MIT notice in `ahk/JSON-LICENSE.txt`. Its API is `JSON.stringify()` / `JSON.parse()`.

Keep `Segment.ahk`, `JSON.ahk`, and `segment.dll` in the same directory, or change `Segment.DllPath`.

## Build on Windows 10/11 x64

Requirements: Rust stable MSVC toolchain, Visual Studio C++ Build Tools and Windows SDK.

```powershell
rustup target add x86_64-pc-windows-msvc
cargo test
cargo build --release --target x86_64-pc-windows-msvc
```

DLL output: `target\x86_64-pc-windows-msvc\release\segment.dll`.

## Validation status

This source tree has not been compiled or executed in this environment (Rust/Cargo are unavailable here). The Rust tests are a starting regression suite, not proof of byte-for-byte Go/Rust parity. Run `cargo test` on Windows and compare the same input frames against the pinned Go implementation before relying on visual behavior. In particular, run Neru's three original PNG scene fixtures (`article`, `chat`, `table`) through both implementations and compare rectangle precision/recall and IoU. The current package does not yet embed those binary fixtures.

## Capture caveats

The Windows backend uses GDI `BitBlt`:
- window capture reads the window's screen rectangle and may include occlusion;
- minimized/protected surfaces are not guaranteed;
- monitor indices follow `EnumDisplayMonitors` enumeration order;
- a GDI capture failure is returned as an error.

GDI capture is independent of the segmentation algorithm and should be validated separately from the Go/Rust image-pipeline comparison.
