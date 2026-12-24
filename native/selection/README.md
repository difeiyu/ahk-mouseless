# NativeSelectionCore (C++20)

This is the native selection execution layer for ahk-mouseless. It is intentionally
separate from UI Automation. Build with Visual Studio 2022 / CMake on Windows:

```powershell
cmake -S native/selection -B build/native-selection -A x64
cmake --build build/native-selection --config Release
```

The first implementation provides:
- Win32 Edit selection read/write with range read-back.
- Keyboard-native Shift navigation for controls exposing a focused native caret.
- Focus/PID validation before every operation.
- Explicit refusal when an unknown control does not expose a verifiable caret.

Important limitations in this initial integration:
- RichEdit cross-process CHARRANGE marshalling is not enabled yet; it uses the keyboard provider only when a caret can be verified.
- Browser DOM selection is implemented as a separate extension/native-messaging package in the next integration layer; it is not falsely reported as available by this DLL.
- The generic keyboard provider cannot recover selection direction for an arbitrary pre-existing selection. It refuses to claim that it can.
- The current DLL API is a first executable boundary; the AHK facade must be built and exercised against it before enabling it by default.

This project must be validated on Windows with Edit, RichEdit, Chromium contenteditable/textarea,
ProseMirror, Electron and VS Code. No cross-process runtime test is implied by source review.
