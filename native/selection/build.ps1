$ErrorActionPreference = "Stop"
$root = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$build = Join-Path $root "build\native-selection"
cmake -S $PSScriptRoot -B $build -A x64
cmake --build $build --config Release
$dll = Join-Path $PSScriptRoot "bin\NativeSelectionCore.dll"
if (!(Test-Path $dll)) {
    throw "NativeSelectionCore.dll was not produced at expected path: $dll"
}
Write-Host "Built: $dll"
