param(
    [string]$AutoHotkey = $env:AHK_EXE,
    [string]$OutFile = 'docs\keymap.generated.txt'
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if (-not $AutoHotkey) {
    $candidates = @(
        (Join-Path (Split-Path -Parent $repo) 'AutoHotkey64.exe'),
        (Join-Path (Split-Path -Parent (Split-Path -Parent $repo)) 'AutoHotkey64.exe'),
        (Join-Path $env:ProgramFiles 'AutoHotkey\v2\AutoHotkey64.exe')
    )
    $AutoHotkey = $candidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
}
if (-not $AutoHotkey -or -not (Test-Path -LiteralPath $AutoHotkey)) {
    throw '找不到 AutoHotkey64.exe；请设置 AHK_EXE 或传入 -AutoHotkey。'
}
if (-not [IO.Path]::IsPathRooted($OutFile)) {
    $OutFile = Join-Path $repo $OutFile
}
$script = Join-Path $repo 'export-keymap.ahk'
$p = Start-Process -FilePath $AutoHotkey -ArgumentList @('"' + $script + '"', '--out', '"' + $OutFile + '"') -PassThru
if (-not $p.WaitForExit(60000)) {
    try { $p.Kill() } catch {}
    throw '导出键位表超时'
}
if ($p.ExitCode -ne 0) {
    throw "导出键位表失败（exit=$($p.ExitCode)）"
}
Write-Host "已生成：$OutFile"
