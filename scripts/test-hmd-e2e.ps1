<#
.SYNOPSIS
  Unattended Real-HMD End-to-End (E2E) Test Harness for Apple Vision Pro over Wi-Fi (pymobiledevice3).

.DESCRIPTION
  Drives REAL in-headset GTNHVision app functionality (real BridgeClient -> real GTNH bridge,
  real DioramaView, Y-slicer, X-Ray, ControlHub, SpatialWM v2, WAILA 0x08->0x09, Custom GUI
  pop-out, and 1:1 ImmersiveSpace + Distant Horizons LODs) with zero mocks and zero simulator.

  Captures:
    - Live stdout [E2E] step results & JSON summary
    - Real Vision Pro PNG screenshots at every [E2E] SNAPSHOT:<name> marker
    - Real hardware Core Animation FPS stream (`dvt fps`)
    - Post-run crash report diff (`crash ls` / auto `crash pull` on crash)

.EXAMPLE
  # Run against your live GTNH bridge using already-installed Vision Pro app
  .\scripts\test-hmd-e2e.ps1

  # Install latest signed IPA first, override bridge address, and capture screenshots
  .\scripts\test-hmd-e2e.ps1 -Install -BridgeHost "192.168.1.99:8765"

  # Off-head quick run (skips ImmersiveSpace if headset is unlocked on desk without proximity covered)
  .\scripts\test-hmd-e2e.ps1 -SkipImmersive -NoScreenshots
#>
param(
    [switch]$Install,
    [string]$IpaPath = (Join-Path $env:USERPROFILE "Music\GTNHVision-signed.ipa"),
    [string]$BridgeHost = "",
    [switch]$SkipImmersive,
    [switch]$AllowOffline,
    [switch]$NoScreenshots,
    [int]$StepDelayMs = 1800,
    [int]$ConnectTimeoutSec = 20,
    [int]$TimeoutSeconds = 120,
    [string]$OutDir = ""
)

$ErrorActionPreference = "Continue"
$repoRoot = Split-Path -Parent $PSScriptRoot

if (-not $OutDir) {
    $stamp = (Get-Date).ToString("yyyyMMdd-HHmmss")
    $OutDir = Join-Path $env:TEMP "gtnhvision_hmd_e2e\$stamp"
}
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

# Detect bundle ID from signed IPA if present
$bundleId = "com.picode.avp.GTNHVision.FA2WP2659Z"
if (Test-Path $IpaPath) {
    $detected = python -c "import zipfile,plistlib,sys; z=zipfile.ZipFile(sys.argv[1]); print(plistlib.loads(z.read('Payload/GTNHVision.app/Info.plist')).get('CFBundleIdentifier',''))" $IpaPath 2>$null
    if ($detected -and $detected.Trim().Length -gt 0) {
        $bundleId = $detected.Trim()
    }
}

Write-Host "=== GTNHVision Unattended Real-HMD E2E Test ===" -ForegroundColor Cyan
Write-Host "Bundle ID : $bundleId" -ForegroundColor DarkCyan
Write-Host "Output Dir: $OutDir" -ForegroundColor DarkCyan

# 1. Verify Vision Pro reachability & snapshot pre-existing crash logs
Write-Host "`n[1/5] Checking Vision Pro RemotePairing & snapshotting crash logs..." -ForegroundColor Cyan
$beforeRaw = pymobiledevice3 crash ls --remotepairing 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Error "Vision Pro unreachable over RemotePairing. Wake the headset on Wi-Fi or open Settings > General > Remote Devices."
    exit 1
}
$beforeCrashes = @($beforeRaw | Where-Object { $_ -match "GTNHVision-.*\.ips" } | ForEach-Object { $_.ToString().Trim() })
Write-Host "Pre-existing GTNHVision crash logs: $($beforeCrashes.Count)"

# 2. Optional in-place wireless install (never uninstalls)
if ($Install) {
    if (-not (Test-Path $IpaPath)) {
        Write-Error "Signed IPA not found at: $IpaPath"
        exit 1
    }
    Write-Host "`n[2/5] Installing $IpaPath in-place..." -ForegroundColor Cyan
    pymobiledevice3 developer dvt pkill GTNHVision --remotepairing | Out-Null
    Start-Sleep -Seconds 1
    pymobiledevice3 apps install --remotepairing $IpaPath
    if ($LASTEXITCODE -ne 0) {
        Write-Error "Wireless install failed with exit code $LASTEXITCODE"
        exit $LASTEXITCODE
    }
} else {
    Write-Host "`n[2/5] Skipping install (using currently installed Vision Pro app)." -ForegroundColor DarkGray
}

# 3. Start background hardware FPS sampler
$fpsLog = Join-Path $OutDir "dvt-fps.jsonl"
$fpsJob = Start-Job -ScriptBlock {
    param($outPath)
    $ErrorActionPreference = "Continue"
    pymobiledevice3 developer dvt fps --remotepairing 2>$null | Out-File -FilePath $outPath -Encoding utf8
} -ArgumentList $fpsLog

# 4. Launch real app on Vision Pro with GTNH_E2E_RUN=1 and stream stdout
Write-Host "`n[3/5] Launching $bundleId with GTNH_E2E_RUN=1 (timeout ${TimeoutSeconds}s)..." -ForegroundColor Cyan
pymobiledevice3 developer dvt pkill GTNHVision --remotepairing | Out-Null
Start-Sleep -Seconds 1

$launchArgs = @(
    "developer", "dvt", "launch", $bundleId,
    "--env", "GTNH_E2E_RUN=1",
    "--env", "GTNH_E2E_STEP_DELAY_MS=$StepDelayMs",
    "--env", "GTNH_E2E_CONNECT_TIMEOUT=$ConnectTimeoutSec",
    "--stream",
    "--remotepairing"
)
if ($BridgeHost) {
    $launchArgs += @("--env", "GTNH_E2E_BRIDGE=$BridgeHost")
}
if ($SkipImmersive) {
    $launchArgs += @("--env", "GTNH_E2E_SKIP_IMMERSIVE=1")
}
if ($AllowOffline) {
    $launchArgs += @("--env", "GTNH_E2E_ALLOW_OFFLINE=1")
}

$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = "pymobiledevice3"
$psi.Arguments = ($launchArgs | ForEach-Object { if ($_ -match "\s") { "`"$_`"" } else { $_ } }) -join " "
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true

$proc = New-Object System.Diagnostics.Process
$proc.StartInfo = $psi
[void]$proc.Start()

$stdoutLog = Join-Path $OutDir "e2e-stdout.log"
$summaryPath = Join-Path $OutDir "summary.json"
$doneStatus = "TIMEOUT"
$summaryJson = ""
$shotCount = 0
$deadline = (Get-Date).AddSeconds($TimeoutSeconds)

try {
    while ((Get-Date) -lt $deadline) {
        $lineTask = $proc.StandardOutput.ReadLineAsync()
        while (-not $lineTask.Wait(250)) {
            if ((Get-Date) -ge $deadline -or $proc.HasExited) { break }
        }
        if (-not $lineTask.IsCompleted) { break }
        $line = $lineTask.Result
        if ($null -eq $line) {
            if ($proc.HasExited) { break }
            continue
        }

        Add-Content -Path $stdoutLog -Value $line
        if ($line -match "^\[E2E\]\s*(.*)$") {
            $payload = $Matches[1]
            Write-Host "  [HMD] $payload" -ForegroundColor Green

            if ($payload -match "^SNAPSHOT:([A-Za-z0-9_\-]+)$" -and (-not $NoScreenshots)) {
                $shotName = $Matches[1]
                $shotFile = Join-Path $OutDir ("step_{0:D2}_{1}.png" -f (++$shotCount), $shotName)
                pymobiledevice3 developer dvt screenshot $shotFile --remotepairing 2>&1 | Out-Null
                if ((Test-Path $shotFile) -and ((Get-Item $shotFile).Length -gt 0)) {
                    Write-Host "    -> Saved screenshot: $shotFile" -ForegroundColor DarkCyan
                } else {
                    Write-Host "    -> Screenshot unavailable (headset display likely asleep/locked)" -ForegroundColor Yellow
                }
            }
            elseif ($payload -match "^SUMMARY:(\{.*\})$") {
                $summaryJson = $Matches[1]
                Set-Content -Path $summaryPath -Value $summaryJson -Encoding utf8
            }
            elseif ($payload -match "^DONE:(PASS|FAIL)$") {
                $doneStatus = $Matches[1]
                break
            }
        }
    }
}
finally {
    if (-not $proc.HasExited) {
        try { $proc.Kill() } catch {}
    }
    if ($fpsJob) {
        Stop-Job -Job $fpsJob -ErrorAction SilentlyContinue | Out-Null
        Remove-Job -Job $fpsJob -Force -ErrorAction SilentlyContinue | Out-Null
    }
    pymobiledevice3 developer dvt pkill GTNHVision --remotepairing | Out-Null
}

# 5. Post-run crash check
Write-Host "`n[4/5] Checking for new Vision Pro crash reports..." -ForegroundColor Cyan
Start-Sleep -Seconds 2
$afterRaw = pymobiledevice3 crash ls --remotepairing 2>&1
$newCrashes = @()
if ($LASTEXITCODE -eq 0) {
    $afterCrashes = @($afterRaw | Where-Object { $_ -match "GTNHVision-.*\.ips" } | ForEach-Object { $_.ToString().Trim() })
    $newCrashes = @($afterCrashes | Where-Object { $beforeCrashes -notcontains $_ })
    if ($newCrashes.Count -gt 0) {
        Write-Host "FAIL: Detected $($newCrashes.Count) NEW crash report(s)!" -ForegroundColor Red
        $crashDir = Join-Path $OutDir "crashes"
        New-Item -ItemType Directory -Force -Path $crashDir | Out-Null
        pymobiledevice3 crash pull --remotepairing -m "GTNHVision" $crashDir | Out-Null
        Write-Host "Pulled crash logs to: $crashDir" -ForegroundColor Yellow
    } else {
        Write-Host "Crash check: 0 new crashes." -ForegroundColor Green
    }
} else {
    Write-Host "WARN: Could not query post-run crash logs (headset may have gone to sleep)." -ForegroundColor Yellow
}

# 6. Final Report
Write-Host "`n[5/5] Final Unattended HMD E2E Result" -ForegroundColor Cyan
if ($summaryJson) {
    $s = $summaryJson | ConvertFrom-Json
    Write-Host ("  Steps    : {0} passed, {1} failed, {2} skipped ({3} ms)" -f $s.passed, $s.failed, $s.skipped, $s.totalDurationMs)
    Write-Host ("  Hardware : FPS={0:F1} avgMs={1:F2} RSS={2:F1} MB" -f $s.fps, $s.avgFrameMs, $s.rssMB)
    Write-Host ("  World    : entities={0} tris={1} dhTiles={2} dhTris={3}" -f $s.entities, $s.triangles, $s.dhTiles, $s.dhTriangles)
}
Write-Host "  Artifacts: $OutDir" -ForegroundColor DarkCyan

if ($doneStatus -eq "PASS" -and $newCrashes.Count -eq 0) {
    Write-Host "`nOVERALL: PASS" -ForegroundColor Green
    exit 0
} else {
    Write-Host "`nOVERALL: FAIL (status=$doneStatus, newCrashes=$($newCrashes.Count))" -ForegroundColor Red
    exit 2
}
