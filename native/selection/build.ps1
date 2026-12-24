$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$build = Join-Path $root "build/native-selection"
cmake -S $PSScriptRoot -B $build -A x64
cmake --build $build --config Release
Write-Host "Built: $build/Release/NativeSelectionCore.dll"
