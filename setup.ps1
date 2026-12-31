# Creates .env from .env.example: random token, and the Ubuntu ISO if it is in Downloads.
$ErrorActionPreference = 'Stop'
$target = Join-Path $PSScriptRoot '.env'
if (Test-Path -LiteralPath $target) { Write-Host '.env already exists, nothing changed.'; exit 0 }

$bytes = New-Object byte[] 32
$rng = [Security.Cryptography.RandomNumberGenerator]::Create()
$rng.GetBytes($bytes)
$token = ($bytes | ForEach-Object { $_.ToString('x2') }) -join ''

$iso = Get-ChildItem -Path (Join-Path $HOME 'Downloads') -Filter 'ubuntu-22.04*.iso' -ErrorAction SilentlyContinue |
    Select-Object -First 1

$lines = foreach ($line in [IO.File]::ReadAllLines((Join-Path $PSScriptRoot '.env.example'))) {
    if ($line -eq 'AGENT_TOKEN=') { "AGENT_TOKEN=$token" }
    elseif ($line -eq 'UBUNTU_ISO=' -and $iso) { "UBUNTU_ISO=$($iso.FullName)" }
    else { $line }
}
[IO.File]::WriteAllLines($target, [string[]]$lines, (New-Object Text.UTF8Encoding($false)))

Write-Host '.env created.'
if ($iso) { Write-Host "Ubuntu image: $($iso.FullName)" }
else { Write-Host 'No ubuntu-22.04*.iso found in Downloads. Set UBUNTU_ISO in .env.' }
