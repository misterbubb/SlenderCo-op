# Collects the latest mod logs, the UE4SS log and the latest crash report in a zip file on the desktop.
. (Join-Path $PSScriptRoot 'common.ps1')

try {
    $bin = Find-Game
    $temp = Join-Path ([IO.Path]::GetTempPath()) ('SlenderCoop_' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $temp | Out-Null
    $logs = Join-Path $bin 'ue4ss\Mods\SlenderCoop\logs'
    if (Test-Path -LiteralPath $logs) {
        Get-ChildItem -LiteralPath $logs -Filter 'coop_*.log' | Sort-Object LastWriteTime -Descending | Select-Object -First 10 | Copy-Item -Destination $temp
    }
    $loaderLog = Join-Path $bin 'ue4ss\UE4SS.log'
    if (Test-Path -LiteralPath $loaderLog) { Copy-Item -LiteralPath $loaderLog -Destination $temp }
    $crashes = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'SlenderTheArrival\Saved\Crashes' }
    if ($crashes -and (Test-Path -LiteralPath $crashes)) {
        Get-ChildItem -LiteralPath $crashes -Directory | Where-Object { $_.LastWriteTime -gt (Get-Date).AddDays(-2) } | Sort-Object LastWriteTime -Descending | Select-Object -First 1 | Copy-Item -Destination $temp -Recurse
    }
    if (@(Get-ChildItem -LiteralPath $temp).Count -eq 0) { Stop-Here 'There are no logs yet. Play first, then run this again.' }
    $desktop = [Environment]::GetFolderPath('Desktop')
    if (-not $desktop) { $desktop = Split-Path -Parent $PSScriptRoot }
    $zip = Join-Path $desktop ('SlenderCoop_logs_' + (Get-Date -Format 'yyyyMMdd_HHmm') + '.zip')
    Compress-Archive -Path (Join-Path $temp '*') -DestinationPath $zip -Force
    Remove-Item -LiteralPath $temp -Recurse -Force
    Write-Host "Send this file: $zip" -ForegroundColor Green
} catch {
    Stop-Here "Something went wrong: $($_.Exception.Message)"
}
