# Removes SlenderCoop, and UE4SS if it was installed by INSTALL.cmd and no other mods use it.
. (Join-Path $PSScriptRoot 'common.ps1')

try {
    $bin = Find-Game
    Assert-GameClosed
    $loader = Join-Path $bin 'ue4ss'
    if (Test-Path -LiteralPath (Join-Path $loader $Marker)) {
        $others = @(Get-ChildItem -LiteralPath (Join-Path $loader 'Mods') -Directory | Where-Object { $_.Name -ne 'SlenderCoop' -and -not (Test-Path -LiteralPath (Join-Path $PSScriptRoot "loader\ue4ss\Mods\$($_.Name)")) })
    } else {
        $others = @('not installed by SlenderCoop')
    }
    if ($others.Count -eq 0) {
        Remove-Item -LiteralPath (Join-Path $bin 'dwmapi.dll') -Force
        Remove-Item -LiteralPath $loader -Recurse -Force
        Write-Host 'SlenderCoop and UE4SS have been removed.' -ForegroundColor Green
    } elseif (Test-Path -LiteralPath (Join-Path $loader 'Mods\SlenderCoop')) {
        Remove-Item -LiteralPath (Join-Path $loader 'Mods\SlenderCoop') -Recurse -Force
        Write-Host 'SlenderCoop has been removed. UE4SS was kept, because other mods use it or it was installed separately.' -ForegroundColor Green
    } else {
        Write-Host 'SlenderCoop is not installed.'
    }
} catch [System.UnauthorizedAccessException] {
    Stop-Here 'Windows does not allow changing the game folder. Right-click UNINSTALL.cmd and choose "Run as administrator".'
} catch {
    Stop-Here "Something went wrong: $($_.Exception.Message)"
}
