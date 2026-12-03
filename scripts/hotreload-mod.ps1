$ErrorActionPreference = "Continue"

$repoRoot = Split-Path -Parent $PSScriptRoot
$modDir = Join-Path $repoRoot "mc-mod"
Push-Location $modDir
try {
    Remove-Item -Force 'build\libs\*.jar' -ErrorAction SilentlyContinue
    .\gradlew.bat build --no-daemon
    if ($LASTEXITCODE -ne 0) {
        Write-Error "Gradle build failed with exit code $LASTEXITCODE"
        exit $LASTEXITCODE
    }

    $jar = Get-ChildItem 'build\libs\gtnhvision-*.jar' |
        Where-Object { $_.Name -notmatch '-dev\.jar$|-sources\.jar$' } |
        Select-Object -First 1
    if ($null -eq $jar) {
        Write-Error "No built gtnhvision-*.jar found in build\libs"
        exit 1
    }

    $hotDir = Join-Path $modDir 'hotreload'
    New-Item -ItemType Directory -Force -Path $hotDir | Out-Null
    $hotJar = Join-Path $hotDir 'gtnhvision-engine.jar'
    Copy-Item -Force $jar.FullName $hotJar

    Write-Host "Hot-reload engine updated: $hotJar ($($jar.Length) bytes)"
    Write-Host "Running GTNH 2.9.0 client will hot-swap automatically within ~1 second!"
} finally {
    Pop-Location
}
