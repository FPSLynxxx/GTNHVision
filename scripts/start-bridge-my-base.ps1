param(
    [int]$CenterX = -262,
    [int]$CenterY = 65,
    [int]$CenterZ = 138,
    [int]$Radius = 3,
    [int]$Port = 8765
)

$lanIps = Get-NetIPAddress -AddressFamily IPv4 |
    Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' -and $_.PrefixOrigin -ne 'WellKnown' } |
    Select-Object -ExpandProperty IPAddress

Write-Host "=================================================="
Write-Host " GTNH Vision Bridge (Strictly Read-Only Server Mode)"
Write-Host " Base Center : X=$CenterX, Y=$CenterY, Z=$CenterZ (radius $Radius chunks)"
Write-Host " Connect AVP : $($lanIps -join ' or '):$Port"
Write-Host "=================================================="

$vanillaJar = "$env:APPDATA\PrismLauncher\libraries\com\mojang\minecraft\1.7.10\minecraft-1.7.10-client.jar"
$extraArgs = @()
if (Test-Path $vanillaJar) {
    Write-Host " Vanilla Jar : $vanillaJar"
    $extraArgs += @("--vanilla-jar", $vanillaJar)
}

Set-Location D:\Picode\AVP\GTNHVision\bridge
cargo run --release -- `
    --world "K:\crafty-4\servers\27ec32fc-7049-4caa-8141-7f5a8ffc0630\World" `
    --mods "K:\crafty-4\servers\27ec32fc-7049-4caa-8141-7f5a8ffc0630\mods" `
    @extraArgs `
    --center-x $CenterX `
    --center-y $CenterY `
    --center-z $CenterZ `
    --radius $Radius `
    --port $Port
