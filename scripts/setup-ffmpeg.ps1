[CmdletBinding()]
param(
    [string]$Repo = "OsmiumRemote/OsmiumFFmpeg",
    [string]$Tag = "n8.1.3-osmium.1",
    [string]$Asset = "osmium-ffmpeg-n8.1-win64-lgpl-shared.zip",
    [string]$Url = "",
    [switch]$SyncSdk,
    [switch]$Force,
    [switch]$SkipChecksum,
    [switch]$FallbackBtbN
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$ffmpegRoot = Join-Path $repoRoot "native\deps\ffmpeg"
$binDir = Join-Path $ffmpegRoot "bin"
$incDir = Join-Path $ffmpegRoot "include"
$libDir = Join-Path $ffmpegRoot "lib"
$licDir = Join-Path $ffmpegRoot "licenses"
$stampPath = Join-Path $ffmpegRoot ".stamp"

$requiredDlls = @("avcodec-62.dll", "avutil-60.dll", "swscale-9.dll", "swresample-6.dll")
$requiredLibs = @("avcodec.lib", "avutil.lib", "swscale.lib", "swresample.lib")
$requiredHeaders = @(
    "libavcodec\avcodec.h",
    "libavutil\avutil.h",
    "libavutil\hwcontext_d3d11va.h",
    "libswscale\swscale.h",
    "libswresample\swresample.h"
)
$btbnFallbackUrl = "https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/ffmpeg-n8.1-latest-win64-lgpl-shared-8.1.zip"

if ($FallbackBtbN) {
    $downloadUrl = $btbnFallbackUrl
    $checksumUrl = ""
}
elseif (-not [string]::IsNullOrWhiteSpace($Url)) {
    $downloadUrl = $Url.Trim()
    $checksumUrl = if ($downloadUrl -match '^https://github\.com/OsmiumRemote/OsmiumFFmpeg/releases/') {
        "$downloadUrl.sha256"
    } else {
        ""
    }
}
elseif ($Tag -eq "latest") {
    $downloadUrl = "https://github.com/$Repo/releases/latest/download/$Asset"
    $checksumUrl = "$downloadUrl.sha256"
}
else {
    $downloadUrl = "https://github.com/$Repo/releases/download/$Tag/$Asset"
    $checksumUrl = "$downloadUrl.sha256"
}

$expectedStamp = $downloadUrl

function Set-FreshStampTimestamp {
    param([Parameter(Mandatory = $true)][string]$Path)

    $nowUtc = [DateTime]::UtcNow
    $scriptMtimeUtc = (Get-Item -LiteralPath $PSCommandPath).LastWriteTimeUtc
    $targetMtimeUtc = if ($scriptMtimeUtc -ge $nowUtc) { $scriptMtimeUtc.AddSeconds(1) } else { $nowUtc }
    (Get-Item -LiteralPath $Path).LastWriteTimeUtc = $targetMtimeUtc
    return $targetMtimeUtc
}

$missing = @()
foreach ($dll in $requiredDlls) {
    if (-not (Test-Path (Join-Path $binDir $dll))) { $missing += "bin\$dll" }
}
foreach ($lib in $requiredLibs) {
    if (-not (Test-Path (Join-Path $libDir $lib))) { $missing += "lib\$lib" }
}
foreach ($hdr in $requiredHeaders) {
    if (-not (Test-Path (Join-Path $incDir $hdr))) { $missing += "include\$hdr" }
}

$currentStamp = ""
if (Test-Path $stampPath) {
    $rawStamp = Get-Content -Path $stampPath -Raw
    if ($null -ne $rawStamp) {
        $currentStamp = $rawStamp.Trim()
    }
}

if ($missing.Count -eq 0 -and $currentStamp -eq $expectedStamp -and -not $Force) {
    Set-FreshStampTimestamp -Path $stampPath | Out-Null
    Write-Host "FFmpeg SDK is already up to date in $ffmpegRoot ($expectedStamp)"
    exit 0
}

$tempBase = if (-not [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP)) {
    $env:RUNNER_TEMP
} else {
    [System.IO.Path]::GetTempPath()
}
$workDir = Join-Path $tempBase ("osmium-ffmpeg-setup-" + [Guid]::NewGuid().ToString("N"))
$zipPath = Join-Path $workDir "ffmpeg-shared.zip"
$shaPath = Join-Path $workDir "ffmpeg-shared.zip.sha256"
$extractDir = Join-Path $workDir "extracted"

function Invoke-DownloadFile {
    param(
        [Parameter(Mandatory = $true)][string]$SourceUrl,
        [Parameter(Mandatory = $true)][string]$DestinationPath,
        [switch]$Optional
    )

    $curl = Get-Command "curl.exe" -ErrorAction SilentlyContinue
    if ($curl) {
        $prevEap = $ErrorActionPreference
        $hasNativePref = Test-Path Variable:\PSNativeCommandUseErrorActionPreference
        $prevNativePref = if ($hasNativePref) { $PSNativeCommandUseErrorActionPreference } else { $null }
        $ErrorActionPreference = "Continue"
        if ($hasNativePref) { $PSNativeCommandUseErrorActionPreference = $false }
        try {
            $curlArgs = @("-fSL", "--retry", "3", "--retry-delay", "5", "-o", $DestinationPath, $SourceUrl)
            if ($Optional) {
                $curlArgs = @("-fsSL", "--retry", "2", "--retry-delay", "3", "-o", $DestinationPath, $SourceUrl)
            }
            & $curl.Source @curlArgs
            $exitCode = $LASTEXITCODE
        }
        finally {
            $ErrorActionPreference = $prevEap
            if ($hasNativePref) { $PSNativeCommandUseErrorActionPreference = $prevNativePref }
        }

        if ($exitCode -eq 0 -and (Test-Path $DestinationPath)) {
            return $true
        }
        if ($Optional) {
            if (Test-Path $DestinationPath) { Remove-Item -Force $DestinationPath -ErrorAction SilentlyContinue }
            return $false
        }
        throw "Failed to download '$SourceUrl' (curl exit code $exitCode)"
    }

    try {
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        }
        catch { }
        Invoke-WebRequest -Uri $SourceUrl -OutFile $DestinationPath -UseBasicParsing
        return (Test-Path $DestinationPath)
    }
    catch {
        if ($Optional) {
            if (Test-Path $DestinationPath) { Remove-Item -Force $DestinationPath -ErrorAction SilentlyContinue }
            return $false
        }
        throw "Failed to download '$SourceUrl': $($_.Exception.Message)"
    }
}

New-Item -ItemType Directory -Force -Path $workDir | Out-Null

try {
    Write-Host "Downloading FFmpeg SDK archive from $downloadUrl"
    Invoke-DownloadFile -SourceUrl $downloadUrl -DestinationPath $zipPath | Out-Null

    if (-not $SkipChecksum -and -not [string]::IsNullOrWhiteSpace($checksumUrl)) {
        if (Invoke-DownloadFile -SourceUrl $checksumUrl -DestinationPath $shaPath -Optional) {
            $shaRaw = Get-Content -Path $shaPath -Raw
            $shaLine = if ($null -ne $shaRaw) { $shaRaw.Trim() } else { "" }
            if ($shaLine -notmatch '^([0-9a-fA-F]{64})\b') {
                throw "Invalid SHA-256 checksum file format from '$checksumUrl'"
            }
            $expectedHash = $Matches[1].ToLowerInvariant()
            $actualHash = (Get-FileHash -Path $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($actualHash -ne $expectedHash) {
                throw "SHA-256 checksum mismatch! Expected $expectedHash, got $actualHash"
            }
            Write-Host "Verified SHA-256: $actualHash"
        }
        else {
            Write-Host "No companion .sha256 file found at $checksumUrl; skipping checksum verification"
        }
    }

    Expand-Archive -Path $zipPath -DestinationPath $extractDir -Force

    $sampleDll = Get-ChildItem -Path $extractDir -Filter "avcodec-62.dll" -Recurse -File | Select-Object -First 1
    if (-not $sampleDll) {
        throw "Required FFmpeg runtime DLL 'avcodec-62.dll' was not found in downloaded archive"
    }
    $srcBin = Split-Path -Parent $sampleDll.FullName
    $pkgRoot = Split-Path -Parent $srcBin
    $srcInc = Join-Path $pkgRoot "include"
    $srcLib = Join-Path $pkgRoot "lib"
    $srcLic = Join-Path $pkgRoot "LICENSE.txt"
    $srcLicensesDir = Join-Path $pkgRoot "licenses"
    $srcBuildInfo = Join-Path $pkgRoot "BUILD_INFO.txt"

    # Validate archive contents completely before modifying native\deps\ffmpeg
    foreach ($dll in $requiredDlls) {
        if (-not (Test-Path (Join-Path $srcBin $dll))) {
            throw "Required FFmpeg runtime DLL '$dll' was not found in '$srcBin'"
        }
    }
    foreach ($lib in $requiredLibs) {
        if (-not (Test-Path (Join-Path $srcLib $lib))) {
            throw "Required FFmpeg import library '$lib' was not found in '$srcLib'"
        }
    }
    foreach ($hdr in $requiredHeaders) {
        if (-not (Test-Path (Join-Path $srcInc $hdr))) {
            throw "Required FFmpeg header '$hdr' was not found in '$srcInc'"
        }
    }

    New-Item -ItemType Directory -Force -Path $ffmpegRoot | Out-Null
    if (Test-Path $stampPath) { Remove-Item -Force $stampPath }

    foreach ($dir in @($binDir, $incDir, $libDir, $licDir)) {
        if (Test-Path $dir) { Remove-Item -Recurse -Force $dir }
    }
    New-Item -ItemType Directory -Force -Path $binDir | Out-Null

    foreach ($dll in $requiredDlls) {
        $srcDll = Get-Item -LiteralPath (Join-Path $srcBin $dll)
        Copy-Item -LiteralPath $srcDll.FullName -Destination (Join-Path $binDir $dll) -Force
        $sizeMb = [Math]::Round($srcDll.Length / 1MB, 2)
        Write-Host "Staged bin\$dll ($sizeMb MB / $($srcDll.Length) bytes)"
    }

    Copy-Item -Path $srcInc -Destination $incDir -Recurse -Force
    Write-Host "Staged SDK headers -> $incDir"

    Copy-Item -Path $srcLib -Destination $libDir -Recurse -Force
    Write-Host "Staged SDK import libraries -> $libDir"

    if (Test-Path $srcLic) {
        Copy-Item -LiteralPath $srcLic -Destination (Join-Path $ffmpegRoot "LICENSE.txt") -Force
    }
    if (Test-Path $srcLicensesDir) {
        Copy-Item -Path $srcLicensesDir -Destination $licDir -Recurse -Force
    }
    if (Test-Path $srcBuildInfo) {
        Copy-Item -LiteralPath $srcBuildInfo -Destination (Join-Path $ffmpegRoot "BUILD_INFO.txt") -Force
    }

    [System.IO.File]::WriteAllText($stampPath, $expectedStamp)
    $freshUtc = Set-FreshStampTimestamp -Path $stampPath
    foreach ($dir in @($binDir, $incDir, $libDir)) {
        Get-ChildItem -Path $dir -Recurse -File | ForEach-Object {
            $_.LastWriteTimeUtc = $freshUtc
        }
    }
    Write-Host "FFmpeg SDK ready in $ffmpegRoot"
}
finally {
    if (Test-Path $workDir) {
        Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue
    }
}
