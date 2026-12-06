<#
.SYNOPSIS
  Unattended Real-HMD End-to-End (E2E) Test Harness + Live Orca Diagnostics Dashboard.

.DESCRIPTION
  Drives REAL in-headset GTNHVision app functionality on Apple Vision Pro over Wi-Fi
  with zero mocks and zero simulator, receiving real-time HTTP POST diagnostics
  (`HeadsetE2EDriver.swift` -> `scripts/hmd-e2e-dashboard.ts`).

  Live Diagnostics in Orca:
    - Live scrolling logs right in your Orca terminal
    - Live web HUD at http://127.0.0.1:8799/ (pass -OpenDashboard to open in Orca's browser tab)
    - Real `dvt screenshot` PNGs, `dvt fps` JSONL, `live-diagnostics.jsonl`, and `summary.json`
    - Separates fatal `.ips` crashes (FAIL) from `Fence-hang-*.ips` startup stalls (WARN, still pulled)

.EXAMPLE
  .\scripts\test-hmd-e2e.ps1 -Install -OpenDashboard
  .\scripts\test-hmd-e2e.ps1 -BridgeHost "192.168.1.99:8765" -SkipImmersive
#>
param(
    [switch]$Install,
    [string]$IpaPath = (Join-Path $env:USERPROFILE "Music\GTNHVision-signed.ipa"),
    [string]$BridgeHost = "",
    [string]$ReportHost = "",
    [int]$ReportPort = 8799,
    [switch]$OpenDashboard,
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

# Auto-detect PC LAN IPv4 address reachable by Vision Pro
if (-not $ReportHost) {
    $ReportHost = (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object {
            $_.IPAddress -notlike "127.*" -and
            $_.IPAddress -notlike "169.254.*" -and
            $_.PrefixOrigin -in @("Dhcp", "Manual") -and
            $_.InterfaceAlias -notmatch "WSL|Hyper-V|vEthernet|Loopback|Virtual"
        } | Select-Object -First 1 -ExpandProperty IPAddress)
    if (-not $ReportHost) {
        $ReportHost = "127.0.0.1"
    }
}
$reportUrl = "http://${ReportHost}:${ReportPort}/e2e"

# Detect bundle ID from signed IPA if present
$bundleId = "com.picode.avp.GTNHVision.FA2WP2659Z"
if (Test-Path $IpaPath) {
    $detected = python -c "import zipfile,plistlib,sys; z=zipfile.ZipFile(sys.argv[1]); print(plistlib.loads(z.read('Payload/GTNHVision.app/Info.plist')).get('CFBundleIdentifier',''))" $IpaPath 2>$null
    if ($detected -and $detected.Trim().Length -gt 0) {
        $bundleId = $detected.Trim()
    }
}

Write-Host "=== GTNHVision Unattended Real-HMD E2E Test ===" -ForegroundColor Cyan
Write-Host "Bundle ID      : $bundleId" -ForegroundColor DarkCyan
Write-Host "Live Dashboard : http://127.0.0.1:${ReportPort}/  (HMD posts -> $reportUrl)" -ForegroundColor DarkCyan
Write-Host "Output Dir     : $OutDir" -ForegroundColor DarkCyan

# 1. Verify Vision Pro reachability & snapshot pre-existing crash/hang logs
Write-Host "`n[1/5] Checking Vision Pro RemotePairing & snapshotting crash/hang logs..." -ForegroundColor Cyan
$beforeRaw = pymobiledevice3 crash ls --remotepairing 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Error "Vision Pro unreachable over RemotePairing. Wake & unlock the headset on Wi-Fi."
    exit 1
}
$beforeAll = @($beforeRaw | Where-Object { $_ -match "GTNHVision-.*\.ips" } | ForEach-Object { $_.ToString().Trim() })
$beforeFatal = @($beforeAll | Where-Object { $_ -notmatch "^/?Fence-hang-" })
$beforeHangs = @($beforeAll | Where-Object { $_ -match "^/?Fence-hang-" })
Write-Host "Pre-existing logs: $($beforeFatal.Count) fatal crash(es), $($beforeHangs.Count) hang trace(s)"

# 2. Optional in-place wireless install
if ($Install) {
    if (-not (Test-Path $IpaPath)) {
        Write-Error "Signed IPA not found at: $IpaPath"
        exit 1
    }
    Write-Host "`n[2/5] Installing $IpaPath in-place..." -ForegroundColor Cyan
    pymobiledevice3 developer dvt pkill GTNHVision --remotepairing 2>$null | Out-Null
    Start-Sleep -Seconds 1
    pymobiledevice3 apps install --remotepairing $IpaPath
    if ($LASTEXITCODE -ne 0) {
        Write-Error "Wireless install failed with exit code $LASTEXITCODE"
        exit $LASTEXITCODE
    }
} else {
    Write-Host "`n[2/5] Skipping install (using currently installed Vision Pro app)." -ForegroundColor DarkGray
}

# 3. Start background hardware FPS sampler & live Bun diagnostics server
$fpsLog = Join-Path $OutDir "dvt-fps.jsonl"
$fpsJob = Start-Job -ScriptBlock {
    param($outPath)
    $ErrorActionPreference = "Continue"
    pymobiledevice3 developer dvt fps --remotepairing 2>$null | Out-File -FilePath $outPath -Encoding utf8
} -ArgumentList $fpsLog

$dashScript = Join-Path $repoRoot "scripts\hmd-e2e-dashboard.ts"
$dashArgs = @("run", $dashScript, "--port", "$ReportPort", "--out-dir", $OutDir, "--timeout", "$TimeoutSeconds")
if ($NoScreenshots) { $dashArgs += "--no-screenshots" }

$dashPsi = New-Object System.Diagnostics.ProcessStartInfo
$dashPsi.FileName = "bun"
$dashPsi.Arguments = ($dashArgs | ForEach-Object { if ($_ -match "\s") { "`"$_`"" } else { $_ } }) -join " "
$dashPsi.RedirectStandardOutput = $true
$dashPsi.RedirectStandardError = $true
$dashPsi.UseShellExecute = $false
$dashPsi.CreateNoWindow = $true

$dashProc = New-Object System.Diagnostics.Process
$dashProc.StartInfo = $dashPsi
[void]$dashProc.Start()
Start-Sleep -Milliseconds 600

if ($OpenDashboard) {
    orca tab create --url "http://127.0.0.1:${ReportPort}/" 2>$null | Out-Null
}

# 4. Launch real app on Vision Pro with GTNH_E2E_RUN=1 & GTNH_E2E_REPORT_URL
Write-Host "`n[3/5] Launching $bundleId (streaming live diagnostics -> $reportUrl)..." -ForegroundColor Cyan
pymobiledevice3 developer dvt pkill GTNHVision --remotepairing 2>$null | Out-Null
Start-Sleep -Seconds 1

$launchArgs = @(
    "developer", "dvt", "launch", $bundleId,
    "--env", "GTNH_E2E_RUN=1",
    "--env", "GTNH_E2E_REPORT_URL=$reportUrl",
    "--env", "GTNH_E2E_STEP_DELAY_MS=$StepDelayMs",
    "--env", "GTNH_E2E_CONNECT_TIMEOUT=$ConnectTimeoutSec",
    "--remotepairing"
)
if ($BridgeHost) { $launchArgs += @("--env", "GTNH_E2E_BRIDGE=$BridgeHost") }
if ($SkipImmersive) { $launchArgs += @("--env", "GTNH_E2E_SKIP_IMMERSIVE=1") }
if ($AllowOffline) { $launchArgs += @("--env", "GTNH_E2E_ALLOW_OFFLINE=1") }

& pymobiledevice3 @launchArgs
if ($LASTEXITCODE -ne 0) {
    Write-Error "Failed to launch $bundleId"
    try { $dashProc.Kill() } catch {}
    exit $LASTEXITCODE
}

$dashExit = 3
try {
    while (-not $dashProc.HasExited) {
        $line = $dashProc.StandardOutput.ReadLine()
        if ($null -ne $line) {
            if ($line -match "\[FAIL\]") { Write-Host "  $line" -ForegroundColor Red }
            elseif ($line -match "\[PASS\]") { Write-Host "  $line" -ForegroundColor Green }
            elseif ($line -match "\[WARN\]") { Write-Host "  $line" -ForegroundColor Yellow }
            else { Write-Host "  $line" -ForegroundColor Gray }
        }
    }
    while (-not $dashProc.StandardOutput.EndOfStream) {
        $line = $dashProc.StandardOutput.ReadLine()
        if ($null -ne $line) { Write-Host "  $line" -ForegroundColor Gray }
    }
    $dashExit = $dashProc.ExitCode
}
finally {
    if (-not $dashProc.HasExited) {
        try { $dashProc.Kill() } catch {}
    }
    if ($fpsJob) {
        Stop-Job -Job $fpsJob -ErrorAction SilentlyContinue | Out-Null
        Remove-Job -Job $fpsJob -Force -ErrorAction SilentlyContinue | Out-Null
    }
    pymobiledevice3 developer dvt pkill GTNHVision --remotepairing 2>$null | Out-Null
}

# 5. Post-run crash vs hang check
Write-Host "`n[4/5] Checking for new Vision Pro crash/hang reports..." -ForegroundColor Cyan
Start-Sleep -Seconds 2
$afterRaw = pymobiledevice3 crash ls --remotepairing 2>&1
$newFatal = @()
$newHangs = @()
if ($LASTEXITCODE -eq 0) {
    $afterAll = @($afterRaw | Where-Object { $_ -match "GTNHVision-.*\.ips" } | ForEach-Object { $_.ToString().Trim() })
    $newFatal = @($afterAll | Where-Object { $_ -notmatch "^/?Fence-hang-" -and $beforeFatal -notcontains $_ })
    $newHangs = @($afterAll | Where-Object { $_ -match "^/?Fence-hang-" -and $beforeHangs -notcontains $_ })

    if ($newFatal.Count -gt 0) {
        Write-Host "FAIL: Detected $($newFatal.Count) NEW fatal crash report(s)!" -ForegroundColor Red
        $crashDir = Join-Path $OutDir "crashes"
        New-Item -ItemType Directory -Force -Path $crashDir | Out-Null
        pymobiledevice3 crash pull --remotepairing -m "GTNHVision" $crashDir 2>$null | Out-Null
    } else {
        Write-Host "Fatal crash check: 0 new crashes." -ForegroundColor Green
    }

    if ($newHangs.Count -gt 0) {
        Write-Host "WARN: Detected $($newHangs.Count) NEW Fence-hang trace(s) (non-fatal startup/frame stall)." -ForegroundColor Yellow
        $hangDir = Join-Path $OutDir "hangs"
        New-Item -ItemType Directory -Force -Path $hangDir | Out-Null
        pymobiledevice3 crash pull --remotepairing -m "Fence-hang-GTNHVision" $hangDir 2>$null | Out-Null
    }
} else {
    Write-Host "WARN: Could not query post-run crash logs (headset may have gone to sleep)." -ForegroundColor Yellow
}

# 6. Final Report
Write-Host "`n[5/5] Final Unattended HMD E2E Result" -ForegroundColor Cyan
$summaryPath = Join-Path $OutDir "summary.json"
if (Test-Path $summaryPath) {
    $s = Get-Content $summaryPath -Raw | ConvertFrom-Json
    Write-Host ("  Steps    : {0} passed, {1} failed, {2} skipped ({3} ms)" -f $s.passed, $s.failed, $s.skipped, $s.totalDurationMs)
    Write-Host ("  Hardware : FPS={0:F1} avgMs={1:F2} RSS={2:F1} MB" -f $s.fps, $s.avgFrameMs, $s.rssMB)
    Write-Host ("  World    : entities={0} tris={1} dhTiles={2} dhTris={3}" -f $s.entities, $s.triangles, $s.dhTiles, $s.dhTriangles)
}
Write-Host "  Artifacts: $OutDir" -ForegroundColor DarkCyan

if ($dashExit -eq 0 -and $newFatal.Count -eq 0) {
    Write-Host "`nOVERALL: PASS" -ForegroundColor Green
    exit 0
} else {
    Write-Host "`nOVERALL: FAIL (dashExit=$dashExit, newFatalCrashes=$($newFatal.Count), newHangs=$($newHangs.Count))" -ForegroundColor Red
    exit 2
}
