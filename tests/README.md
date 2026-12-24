# NativeSelection Compatibility Probe

## Run

1. Install AutoHotkey v2.
2. Run `tests\NativeSelectionProbe.ahk` directly, not through `AutoHotkey64.ahk`.
3. Focus the input control to inspect.
4. Press Ctrl+Alt+F12.
5. The report is shown and copied to the clipboard.

## Tests

- Focus HWND, process, class name and foreground title.
- Win32 Edit: `WM_GETTEXT`, `EM_GETSEL`, `EM_SETSEL` and read-back verification.
- RichEdit: `WM_GETTEXT`, `EM_EXGETSEL`, `EM_EXSETSEL` and remote-process `CHARRANGE` marshaling/read-back verification.
- UIA TextPattern: `DocumentRange` text read, `GetSelection`, UIA Character-to-UTF-16 coordinate mapping, `Select` and read-back verification.
- IA2 and BrowserBridge are reported as not connected, not as unsupported by the target application.

The diagnostic write checks re-apply the current selection and verify it. UIA may normalize selection direction, so the active endpoint may not be preserved exactly.

## Runtime eligibility

- Win32 Edit and RichEdit use their respective native selection protocols.
- UIA is eligible only when its complete text can be mapped one-to-one from UIA Character units to the shared UTF-16 movement model. Documents longer than 20,000 UTF-16 units, supplementary-plane characters, multi-unit grapheme clusters, or text normalization mismatches are rejected conservatively.
- The runtime performs non-invasive capability checks at Visual startup. The explicit diagnostic mode performs the same-selection write/read-back test.
- UIA focused-element identity is rechecked before writes, copy and cut.
- Snapshot invalidation currently checks text length; same-length external text replacement is not detected.

## Required manual validation

The probe is not a substitute for interactive Visual tests. Test forward and reverse selection, h/j/k/l, w/e/b, Home/End, line selection, yank, cut, Escape/collapse, and focus changes in each target application. Do not merge based on drive_ready alone until these tests pass on Windows.