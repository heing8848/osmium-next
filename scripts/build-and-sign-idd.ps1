[CmdletBinding()]
param(
    [string]$Configuration = "Release",
    [string]$CertThumbprint = "",
    [string]$PfxPath = "",
    [string]$PfxPassword = "",
    [string]$TimestampUrl = "http://timestamp.digicert.com",
    [switch]$CreateTestCert
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$iddDir = Join-Path $repoRoot "native\drivers\osmium_idd"

Write-Host "=== Osmium IDD Virtual Display Driver Build & Signing Tool ==="
Write-Host "Driver directory: $iddDir"

$wdkInclude = Get-ChildItem "C:\Program Files (x86)\Windows Kits\10\Include" -Directory -ErrorAction SilentlyContinue |
    Where-Object { Test-Path (Join-Path $_.FullName "umdf\wdf\2.15\wdf.h") -or Test-Path (Join-Path $_.FullName "um\iddcx") } |
    Sort-Object Name -Descending |
    Select-Object -First 1

if (-not $wdkInclude) {
    Write-Warning "Windows Driver Kit (WDK 10 / IddCx UMDF headers) not detected on this machine."
    Write-Warning "Install matching WDK 10.0.26100.0 alongside Visual Studio 2022 BuildTools to compile osmium_idd.dll, then re-run this script with -CertThumbprint or -PfxPath (or submit generated cab to Microsoft Partner Center for WHQL Attestation Signing)."
    exit 2
}

$kitsBin = Get-ChildItem "C:\Program Files (x86)\Windows Kits\10\bin\*\x64" -Directory -ErrorAction SilentlyContinue |
    Sort-Object FullName -Descending |
    Select-Object -First 1

$inf2cat = Get-ChildItem "C:\Program Files (x86)\Windows Kits\10\bin\*\x86\Inf2Cat.exe" -ErrorAction SilentlyContinue |
    Sort-Object FullName -Descending |
    Select-Object -First 1

$signtool = if ($kitsBin) { Join-Path $kitsBin.FullName "signtool.exe" } else { "" }

if ($CreateTestCert -and [string]::IsNullOrWhiteSpace($CertThumbprint) -and [string]::IsNullOrWhiteSpace($PfxPath)) {
    $cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject "CN=Osmium Virtual Display Test" -CertStoreLocation "Cert:\CurrentUser\My"
    $CertThumbprint = $cert.Thumbprint
    Write-Host "Created test code-signing certificate: $CertThumbprint (requires bcdedit /set testsigning on for non-WHQL test deployments)"
}

if ($inf2cat -and (Test-Path (Join-Path $iddDir "osmium_idd.dll"))) {
    & $inf2cat.FullName "/driver:$iddDir" "/os:10_X64"
}

if ($signtool -and (Test-Path $signtool) -and (Test-Path (Join-Path $iddDir "osmium_idd.cat"))) {
    $targets = @((Join-Path $iddDir "osmium_idd.dll"), (Join-Path $iddDir "osmium_idd.cat")) | Where-Object { Test-Path $_ }
    foreach ($file in $targets) {
        if (-not [string]::IsNullOrWhiteSpace($PfxPath)) {
            & $signtool sign /fd SHA256 /tr $TimestampUrl /td SHA256 /f $PfxPath /p $PfxPassword $file
        }
        elseif (-not [string]::IsNullOrWhiteSpace($CertThumbprint)) {
            & $signtool sign /fd SHA256 /tr $TimestampUrl /td SHA256 /sha1 $CertThumbprint $file
        }
    }
    Write-Host "Signed Osmium IDD package in $iddDir"
}
