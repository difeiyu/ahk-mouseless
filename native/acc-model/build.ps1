# 编译 acc_model.dll 并拷到 bin\（AutoHotkey64.ahk 旁边的 bin 目录）
# 用法：右键"使用 PowerShell 运行"，或 pwsh -File native\acc-model\build.ps1
$ErrorActionPreference = 'Stop'
$crate = $PSScriptRoot
$repo  = Split-Path -Parent (Split-Path -Parent $crate)
$bin   = Join-Path $repo 'bin'

Push-Location $crate
try {
    cargo build --release
    if ($LASTEXITCODE -ne 0) { throw "cargo build 失败" }
} finally {
    Pop-Location
}

$src = Join-Path $crate 'target\release\acc_model.dll'
if (-not (Test-Path -LiteralPath $src)) { throw "没找到 $src" }
$dst = Join-Path $bin 'acc_model.dll'
Copy-Item -LiteralPath $src -Destination $dst -Force
$f = Get-Item -LiteralPath $dst
"OK: $($f.FullName)  $($f.Length)  字节"
"改完 config.ini / 重载脚本后生效（[Mouse] Model=dll）"
