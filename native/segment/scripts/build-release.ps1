$ErrorActionPreference = "Stop"

$crate = Split-Path -Parent $PSScriptRoot
$repo  = Split-Path -Parent (Split-Path -Parent $crate)

Push-Location $crate
try {
    cargo fmt --all
    cargo test
    cargo build --release --target x86_64-pc-windows-msvc
} finally {
    Pop-Location
}

$src = Join-Path $crate "target/x86_64-pc-windows-msvc/release/segment.dll"
$bin = Join-Path $repo "bin"
New-Item -ItemType Directory -Force -Path $bin | Out-Null
Copy-Item $src (Join-Path $bin "segment.dll") -Force
Write-Host "Built bin\segment.dll"
