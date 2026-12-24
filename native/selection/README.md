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

- **Win32 Edit** and **Win32 RichEdit**: read the selection with
  `EM_GETSEL(0, 0)` and decode its packed return value. This avoids passing
  caller-process output pointers to another process. The packed form is limited
  to offsets up to 65,535; larger offsets are rejected explicitly.
- Both providers use the control's native Shift+navigation behavior for
  movement, and ordinary Left/Right for collapsing to the verified active end.
  Each injected chord is submitted as one ordered `SendInput` batch, not as
  separate key-down and key-up calls. Before a move, the core captures the
  current native range; if verification fails after starting from a collapsed
  caret, it attempts to restore that caret with `EM_SETSEL`.
- **Keyboard.Native**: fallback only when the focused HWND owns a verifiable
  native caret. It cannot independently read arbitrary text or recover the
  direction of a pre-existing selection.

`EM_GETSEL` reports range geometry, not anchor/active direction. At Visual
startup, the core probes direction with a temporary native Shift+Arrow step,
infers contraction versus expansion, reverses that step, and verifies that
the original range was restored. If direction cannot be determined or
restored, startup fails instead of guessing.

Native keyboard movement delegates grapheme/line/word navigation to the
application instead of reconstructing it from a stale external text snapshot.
This also avoids cross-process pointer buffers and cross-bitness restrictions.

## AutoHotkey integration

`lib/NativeSelection.ahk` is the Visual-facing facade. `modules/Vim.ahk` uses
only `NativeSelection.Begin/Move/SelectLine/Copy/Cut/Collapse/End`; the legacy
UIA TextPattern selection providers are no longer part of the runtime path.

## Limitations

Browser/DOM Selection and Native Messaging are not implemented in this stage.
Unknown controls are accepted only when Windows exposes a native caret for the
focused HWND. UIPI, elevated processes, protected controls and custom keyboard
handling can prevent operation. The generic Keyboard provider cannot verify an
existing selection's direction before the first movement.

Build success is not runtime compatibility proof. Validate on real Edit,
RichEdit and target applications before enabling this as a default path.
