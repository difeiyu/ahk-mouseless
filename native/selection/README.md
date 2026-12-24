# NativeSelectionCore

Windows-only C++20 DLL used by the Vim Visual selection facade.

## Build

From the repository root:

```powershell
.\native\selection\build.ps1
```

The DLL is emitted to `native/selection/bin/NativeSelectionCore.dll`.
The AutoHotkey facade loads this path automatically. You can also set
`NATIVE_SELECTION_CORE` to an explicit DLL path.

## Current providers

- **Win32 Edit**: uses `EM_GETSEL` (a system message below `WM_USER`,
  so SendMessage performs system message marshalling) and `EM_SETSEL`.
- **Win32 RichEdit**: uses remote process memory for `CHARRANGE` passed to
  `EM_EXGETSEL` / `EM_EXSETSEL` (these messages are above `WM_USER`).
- **Keyboard.Native**: fallback only when the focused HWND owns a verifiable
  native caret. It cannot independently read arbitrary text or recover the
  direction of a pre-existing selection.

All providers use the target control's native Shift+navigation behavior for
movement. This delegates grapheme/line/word navigation to the application
instead of reconstructing it from a stale external text snapshot.

RichEdit remote pointers are used only after checking target/DLL architecture.
If a RichEdit message times out, the tiny remote buffer is intentionally left
allocated in the target process because the target thread may still be using it.
Access failures, cross-bitness and unsupported controls are explicit failures.

## AutoHotkey integration

`lib/NativeSelection.ahk` is the Visual-facing facade. `modules/Vim.ahk` uses
only `NativeSelection.Begin/Move/SelectLine/Copy/Cut/Collapse/End`; the legacy
UIA TextPattern selection providers are no longer part of the runtime path.

## Limitations

Browser/DOM Selection and Native Messaging are not implemented in this stage.
Unknown controls are accepted only when Windows exposes a native caret for the
focused HWND. UIPI, elevated processes, protected controls and custom keyboard
handling can prevent operation.

Build success is not runtime compatibility proof. Validate on real Edit,
RichEdit and target applications before enabling this as a default path.
