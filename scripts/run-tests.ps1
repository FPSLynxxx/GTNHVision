$ErrorActionPreference = "Continue"
$repoRoot = Split-Path -Parent $PSScriptRoot

Write-Host "`n=== 1/3 Bun Guardrails, Binary Wire Protocol, Live WebSocket & Headless Browser E2E ===" -ForegroundColor Cyan
Push-Location $repoRoot
bun test tests/gtnhvision.test.ts
if ($LASTEXITCODE -ne 0) { Pop-Location; exit $LASTEXITCODE }
Pop-Location

Write-Host "`n=== 2/3 Java Mod Unit Tests (Gradle JUnit) ===" -ForegroundColor Cyan
Push-Location (Join-Path $repoRoot "mc-mod")
.\gradlew.bat test --console=plain
if ($LASTEXITCODE -ne 0) { Pop-Location; exit $LASTEXITCODE }
Pop-Location

Write-Host "`n=== 3/3 Rust Bridge Unit Tests (cargo test) ===" -ForegroundColor Cyan
Push-Location (Join-Path $repoRoot "bridge")
cargo test
if ($LASTEXITCODE -ne 0) { Pop-Location; exit $LASTEXITCODE }
Pop-Location

Write-Host "`nALL OUT-OF-HMD TEST SUITES PASSED!" -ForegroundColor Green
