# 编译、测试并部署 native_runtime.dll 到仓库 bin\。
#
# 用法：
#   pwsh -File native\crates\native-runtime\build.ps1
#   pwsh -File native\crates\native-runtime\build.ps1 -SkipTests
#   pwsh -File native\crates\native-runtime\build.ps1 -StopRunningHost
#
# 防呆：
#   1. 默认先跑 cargo test --release，再 cargo build --release；
#   2. 校验产物存在且 PE machine=x64；
#   3. 部署前检查 AutoHotkey64 是否可能占用 bin\native_runtime.dll；
#   4. 拷贝后重新计算 SHA256，确认源文件与 bin 副本逐字节一致。
param(
    [switch]$SkipTests,
    [switch]$StopRunningHost
)

$ErrorActionPreference = 'Stop'

$crate  = $PSScriptRoot
$crates = Split-Path -Parent $crate      # native\crates
$native = Split-Path -Parent $crates     # native
$repo   = Split-Path -Parent $native     # 仓库根
$bin    = Join-Path $repo 'bin'
$dllName = 'native_runtime.dll'

function Assert-X64Pe {
    param([Parameter(Mandatory)][string]$Path)

    $stream = [System.IO.File]::OpenRead($Path)
    try {
        $peReader = New-Object System.Reflection.PortableExecutable.PEReader($stream)
        try {
            $machine = [int]$peReader.PEHeaders.CoffHeader.Machine
        } finally {
            $peReader.Dispose()
        }
    } finally {
        $stream.Dispose()
    }

    # IMAGE_FILE_MACHINE_AMD64 = 0x8664。AHK 宿主为 x64，不能部署 x86/ARM64 DLL。
    if ($machine -ne 0x8664) {
        throw "产物不是 x64 PE：Machine=0x$($machine.ToString('X4'))，文件=$Path"
    }
}

function Get-Sha256 {
    param([Parameter(Mandatory)][string]$Path)
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash
}

# 工作区根在 native\crates，target 也在工作区根下。
Push-Location $crates
try {
    if (-not $SkipTests) {
        Write-Host '==> cargo test --release' -ForegroundColor Cyan
        cargo test --release
        if ($LASTEXITCODE -ne 0) { throw 'cargo test --release 失败' }
    }

    Write-Host '==> cargo build --release' -ForegroundColor Cyan
    cargo build --release
    if ($LASTEXITCODE -ne 0) { throw 'cargo build --release 失败' }
} finally {
    Pop-Location
}

$src = Join-Path $crates "target\release\$dllName"
if (-not (Test-Path -LiteralPath $src)) {
    throw "没找到编译产物：$src"
}
Assert-X64Pe -Path $src

New-Item -ItemType Directory -Force -Path $bin | Out-Null
$dst = Join-Path $bin $dllName

# Windows 下运行中的 AHK 会锁住已 LoadLibrary 的 DLL，导致 Copy-Item 失败或
# 拷贝到一半被误判成功。这里提前给出可操作错误；只有显式参数才替用户停宿主。
$hostProcesses = @(Get-Process -Name 'AutoHotkey64' -ErrorAction SilentlyContinue)
if ($hostProcesses.Count -gt 0) {
    if (-not $StopRunningHost) {
        $pids = ($hostProcesses | ForEach-Object { $_.Id }) -join ', '
        throw "AutoHotkey64 正在运行（PID=$pids），可能锁定 $dst。请先退出宿主，或追加 -StopRunningHost。"
    }

    Write-Host '==> 停止运行中的 AutoHotkey64' -ForegroundColor Yellow
    $hostProcesses | Stop-Process -Force
    Start-Sleep -Milliseconds 400

    $remaining = @(Get-Process -Name 'AutoHotkey64' -ErrorAction SilentlyContinue)
    if ($remaining.Count -gt 0) {
        $pids = ($remaining | ForEach-Object { $_.Id }) -join ', '
        throw "仍有 AutoHotkey64 进程未退出（PID=$pids），拒绝覆盖 $dst。"
    }
}

# 杀软扫描/文件系统短暂占用时做有限重试，避免一次瞬时共享冲突直接失败。
$copied = $false
for ($attempt = 1; $attempt -le 5; $attempt++) {
    try {
        Copy-Item -LiteralPath $src -Destination $dst -Force
        $copied = $true
        break
    } catch {
        if ($attempt -eq 5) {
            throw "拷贝到 bin 失败（已重试 5 次）：$($_.Exception.Message)"
        }
        Start-Sleep -Milliseconds 300
    }
}
if (-not $copied) { throw "拷贝到 bin 失败：$dst" }

$srcItem = Get-Item -LiteralPath $src
$dstItem = Get-Item -LiteralPath $dst
$srcHash = Get-Sha256 -Path $src
$dstHash = Get-Sha256 -Path $dst

if ($srcHash -ne $dstHash) {
    throw "部署后 SHA256 不一致：src=$srcHash dst=$dstHash"
}
if ($srcItem.Length -ne $dstItem.Length) {
    throw "部署后文件大小不一致：src=$($srcItem.Length) dst=$($dstItem.Length)"
}

$cargoToml = Join-Path $crate 'Cargo.toml'
$versionMatch = Select-String -LiteralPath $cargoToml -Pattern '^version\s*=\s*"([^"]+)"' | Select-Object -First 1
$version = if ($versionMatch) { $versionMatch.Matches[0].Groups[1].Value } else { 'unknown' }

Write-Host ''
Write-Host "OK: $($dstItem.FullName)" -ForegroundColor Green
Write-Host "    version=$version size=$($dstItem.Length) bytes"
Write-Host "    sha256=$dstHash"
Write-Host "    mtime=$($dstItem.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss zzz'))"
