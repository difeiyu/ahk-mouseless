# 编译 acc_model.dll 并拷到项目根目录（AutoHotkey64.ahk 旁边）
# 用法：右键"使用 PowerShell 运行"，或 pwsh -File rs\build.ps1
$ErrorActionPreference = 'Stop'
$rs = $PSScriptRoot
$root = Split-Path -Parent $rs

Push-Location $rs
try {
    cargo build --release
    if ($LASTEXITCODE -ne 0) { throw "cargo build 失败" }
} finally {
    Pop-Location
}

$src = Join-Path $rs 'target\release\acc_model.dll'
if (-not (Test-Path -LiteralPath $src)) { throw "没找到 $src" }
Copy-Item -LiteralPath $src -Destination (Join-Path $root 'acc_model.dll') -Force
$f = Get-Item -LiteralPath (Join-Path $root 'acc_model.dll')
"OK: $($f.FullName)  $($f.Length) 字节"
"改完 config.ini / 重载脚本后生效（[Mouse] Model=dll）"
