$ErrorActionPreference = "Stop"

Set-Location D:\Picode\AVP\GTNHVision\mc-mod
Remove-Item -Force 'build\libs\*.jar' -ErrorAction SilentlyContinue
.\gradlew.bat build --no-daemon

$jar = Get-ChildItem 'build\libs\gtnhvision-*.jar' |
    Where-Object { $_.Name -notmatch '-dev\.jar$|-sources\.jar$' } |
    Select-Object -First 1

$hotDir = 'D:\Picode\AVP\GTNHVision\mc-mod\hotreload'
New-Item -ItemType Directory -Force -Path $hotDir | Out-Null
$hotJar = Join-Path $hotDir 'gtnhvision-engine.jar'
Copy-Item -Force $jar.FullName $hotJar

Write-Host "Hot-reload engine updated: $hotJar ($($jar.Length) bytes)"
Write-Host "Running GTNH 2.9.0 client will hot-swap automatically within ~1 second!"
