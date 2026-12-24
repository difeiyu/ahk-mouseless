# NativeSelection Compatibility Probe

## Run

1. Install AutoHotkey v2.
2. Run tests\NativeSelectionProbe.ahk directly, not through AutoHotkey64.ahk.
3. Focus the input control to inspect.
4. Press Ctrl+Alt+F12.
5. The report is shown and copied to the clipboard.

## Tests

- Focus HWND, process, class name and foreground title.
- Win32 Edit / RichEdit: WM_GETTEXT, EM_GETSEL, EM_SETSEL and read-back verification.
- UIA TextPattern: DocumentRange text read, GetSelection, Select and read-back verification.
- IA2 and BrowserBridge are reported as not connected, not as unsupported by the target application.

The write checks re-apply the current selection and verify it. They do not intentionally move the caret or change the selected range.

## Current limitation

Only the Win32 Edit/RichEdit Provider is eligible to drive Vim Visual. UIA read/write probing is implemented, but UIA Character-unit offsets have not yet been proven equivalent to the shared AHK snapshot offsets. UIA is therefore not promoted to a runtime Visual Provider yet.
