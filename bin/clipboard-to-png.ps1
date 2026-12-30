# $ErrorActionPreference = "Stop"

Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
Add-Type -AssemblyName System.Drawing -ErrorAction Stop

function Out-Result([bool]$ok, [string]$msg, [string]$path = "") {
    [pscustomobject]@{
        ok   = $ok
        msg  = $msg
        path = $path
    } | ConvertTo-Json -Compress
}

try {
    $img = [System.Windows.Forms.Clipboard]::GetImage()
    if ($null -eq $img) {
        Out-Result $false "no image in clipboard"
        exit 1
    }

    $scriptDir = Split-Path -Parent $PSCommandPath
    $tempDir   = Join-Path (Split-Path -Parent $scriptDir) "temp"

    if (-not (Test-Path $tempDir)) {
        New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    }

    $name = "screenshot_" + (Get-Date -Format "yyyyMMdd_HHmmss") + ".png"
    $path = Join-Path $tempDir $name

    $img.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)

    Out-Result $true "saved" $path
    exit 0
}
catch {
    Out-Result $false ("save failed: " + $_.Exception.Message)
    exit 1
}
