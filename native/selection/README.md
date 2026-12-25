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

## Providers

- **Win32 Edit**: reads the native range with packed `EM_GETSEL` and uses
  native Shift+navigation for movement. Packed offsets above 65,535 are
  rejected. A failed first movement is rolled back with `EM_SETSEL`.
- **Win32 RichEdit**: reads and writes `CHARRANGE` through
  `EM_EXGETSEL` / `EM_EXSETSEL`. Because these are application-defined
  messages carrying a pointer, the core allocates the structure in the target
  process and copies it with `ReadProcessMemory` / `WriteProcessMemory`.
  This removes the 16-bit packed-offset limit of `EM_GETSEL`.
- **Chromium keyboard provider**: recognizes the focused
  `Chrome_RenderWidgetHostHWND` renderer and drives the focused editor using
  native Shift+navigation and Ctrl+C/X. This covers ordinary Chromium/Edge
  `input`, `textarea` and `contenteditable` editing surfaces when the
  renderer receives standard keyboard input. Chromium does not expose a
  dependable Win32 caret HWND for each DOM editor, so this provider cannot
  read or independently verify DOM selection endpoints. It is a keyboard
  provider, **not** a DOM Selection API provider.
- **Generic keyboard provider**: fallback only when the focused HWND owns a
  verifiable native caret. It cannot independently read arbitrary text or
  recover the direction of a pre-existing selection.

## Selection direction and movement

For Edit and RichEdit, range APIs report geometry but not necessarily the
active-end direction. At Visual startup, the core probes direction with a
temporary native Shift+Arrow step, infers contraction versus expansion,
reverses that step, and verifies restoration. If it cannot determine or
restore the direction, startup fails instead of guessing.

Horizontal and vertical movement plus Home/End in Edit/RichEdit use explicit
native selection endpoints and line geometry, rather than Shift+Arrow event
timing. Ctrl+Left/Right word motions still use native keyboard behavior. The
horizontal implementation advances UTF-16 code points (and treats surrogate
pairs and CRLF as units); combining-mark grapheme clusters are not yet treated
as a single unit.
The current implementation uses an ordered `SendInput` batch and a short
scheduling yield; that is not a formal target-thread completion barrier.

## AutoHotkey integration

`lib/NativeSelection.ahk` is the Visual-facing facade. `modules/Vim.ahk`
uses only `NativeSelection.Begin/Move/SelectLine/Copy/Cut/Collapse/End`.
The legacy UIA TextPattern selection providers are not part of the runtime path.

## Limitations

- The Chromium provider is keyboard-driven. It does not use a browser
  extension, DOM Selection API, or Native Messaging. It cannot verify
  selection endpoints, and it cannot reliably collapse a pre-existing
  selection before the first Visual movement.
- Chromium embedded WebViews, Electron apps, browser chrome, protected pages,
  cross-origin frames with unusual focus routing, and custom editors may not
  expose the expected renderer HWND or standard keyboard behavior.
- Edit controls using packed `EM_GETSEL` cannot address offsets above 65,535.
- UIPI, elevated processes, protected controls and custom keyboard handling
  can prevent operation.

A successful CI build is not runtime compatibility proof. The provider changes
must be exercised on real Notepad Edit/RichEdit controls and Chromium/Edge
editable elements before being treated as fully validated.
