<#
.SYNOPSIS
  Tier B Automated Real-HMD Verification Harness for Apple Vision Pro over Wi-Fi (pymobiledevice3).

.DESCRIPTION
  1. Snapshots existing GTNHVision crash reports on the Vision Pro.
  2. Optionally installs C:\Users\refle\Music\GTNHVision-signed.ipa in-place (-Install).
  3. Launches com.picode.avp.GTNHVision wirelessly via pymobiledevice3 DVT.
  4. Waits 6 seconds and asserts ZERO new crash reports appeared on the Vision Pro
     (auto-pulling any new .ips report to .\scratch-crashes\ if a crash occurs!).
  5. Optionally starts the Tier B + Tier C mock WebSocket soak & M2 self-test bridge (-Soak).
#>
param(
    [switch]$Install,
    [switch]$Soak,
    [string]$IpaPath = (Join-Path $env:USERPROFILE "Music\GTNHVision-signed.ipa"),
    [int]$SoakPort = 8766,
    [int]$SoakSeconds = 20
)

$ErrorActionPreference = "Continue"
$repoRoot = Split-Path -Parent $PSScriptRoot
$bundleId = "com.picode.avp.GTNHVision.FA2WP2659Z"
if (Test-Path $IpaPath) {
    $detected = python -c "import zipfile,plistlib,sys; z=zipfile.ZipFile(sys.argv[1]); print(plistlib.loads(z.read('Payload/GTNHVision.app/Info.plist')).get('CFBundleIdentifier',''))" $IpaPath 2>$null
    if ($detected -and $detected.Trim().Length -gt 0) {
        $bundleId = $detected.Trim()
    }
}
Write-Host "Target Bundle ID: $bundleId" -ForegroundColor DarkCyan

Write-Host "`n=== Step 1: Snapshot Existing Vision Pro Crash Reports ===" -ForegroundColor Cyan
$beforeRaw = pymobiledevice3 crash ls --remotepairing 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Error "Vision Pro unreachable over RemotePairing (bonjour). Wake the headset or open Settings > General > Remote Devices."
    exit 1
}
$beforeCrashes = @($beforeRaw | Where-Object { $_ -match "GTNHVision-.*\.ips" } | ForEach-Object { $_.ToString().Trim() })
Write-Host "Pre-existing GTNHVision crash logs: $($beforeCrashes.Count)"

if ($Install) {
    Write-Host "`n=== Step 2: In-Place Wireless Install ($IpaPath) ===" -ForegroundColor Cyan
    pymobiledevice3 developer dvt pkill GTNHVision --remotepairing | Out-Null
    Start-Sleep -Seconds 1
    pymobiledevice3 apps install --remotepairing $IpaPath
    if ($LASTEXITCODE -ne 0) {
        Write-Error "Failed to install $IpaPath"
        exit $LASTEXITCODE
    }
}

Write-Host "`n=== Step 3: Launch $bundleId on Vision Pro ===" -ForegroundColor Cyan
pymobiledevice3 developer dvt pkill GTNHVision --remotepairing | Out-Null
Start-Sleep -Seconds 1
$launchOut = pymobiledevice3 developer dvt launch $bundleId --remotepairing 2>&1
Write-Host $launchOut
if ($LASTEXITCODE -ne 0) {
    Write-Error "Failed to launch $bundleId"
    exit $LASTEXITCODE
}

Write-Host "`n=== Step 4: Stability & Crash Check (waiting 6s) ===" -ForegroundColor Cyan
Start-Sleep -Seconds 6
$afterRaw = pymobiledevice3 crash ls --remotepairing 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Error "Failed to query post-launch crash logs (Vision Pro disconnected or went to sleep); cannot confirm PASS."
    exit 3
}
$afterCrashes = @($afterRaw | Where-Object { $_ -match "GTNHVision-.*\.ips" } | ForEach-Object { $_.ToString().Trim() })
$newCrashes = @($afterCrashes | Where-Object { $beforeCrashes -notcontains $_ })

if ($newCrashes.Count -gt 0) {
    Write-Host "FAIL: Detected $($newCrashes.Count) NEW crash report(s) after launch!" -ForegroundColor Red
    $newCrashes | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
    $outDir = Join-Path $env:TEMP "gtnhvision_hmd_crashes"
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
    pymobiledevice3 crash pull --remotepairing -m "GTNHVision" $outDir
    Write-Host "Pulled crash logs to: $outDir" -ForegroundColor Yellow
    exit 2
}

Write-Host "PASS: GTNHVision launched cleanly with ZERO new crash reports!" -ForegroundColor Green

if ($Soak) {
    Write-Host "`n=== Step 5: Tier B + Tier C 90fps & M2 Self-Test Soak Bridge ===" -ForegroundColor Cyan
    Push-Location $repoRoot
    bun tests/mock-soak-bridge.ts --port $SoakPort --duration $SoakSeconds
    $soakExit = $LASTEXITCODE
    Pop-Location
    exit $soakExit
}
