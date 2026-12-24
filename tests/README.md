# NativeSelection Compatibility Probe

## Run

1. Install AutoHotkey v2.
2. Run `tests\NativeSelectionProbe.ahk` directly, not through `AutoHotkey64.ahk`.
3. Focus the input control to inspect.
4. Press Ctrl+Alt+F12.
5. The report is shown and copied to the clipboard.

## What the current probe actually checks

The current probe reports:
- Whether `NativeSelectionCore.dll` can be loaded.
- Foreground HWND, focused HWND, process name/PID and focused window class.
- It does **not** execute `NS_Begin`, inject navigation keys, or validate the
  resulting selection. A DLL-loaded PASS is not a Visual compatibility PASS.

The older UIA / IA2 / remote-buffer test matrix described in previous revisions
is not implemented by this probe and must not be treated as current evidence.

## Runtime eligibility

- Win32 Edit and RichEdit are selected by focused HWND class name.
- Other controls use the Keyboard Provider only when Windows reports a native
  caret owned by the focused HWND. The provider cannot read or validate the
  selection range, and cannot infer the direction of a pre-existing selection.
- Browser/DOM Selection and Native Messaging are not implemented.
- The Win32 packed `EM_GETSEL` return path supports offsets through 65,535.
  Larger offsets are rejected instead of being truncated.

## Required manual validation

The probe is not a substitute for interactive Visual tests. Test forward and reverse selection, h/j/k/l, w/e/b, Home/End, line selection, yank, cut, Escape/collapse, and focus changes in each target application. Do not merge based on drive_ready alone until these tests pass on Windows.