# Installs UE4SS and SlenderCoop into the game folder. No game files are modified.
. (Join-Path $PSScriptRoot 'common.ps1')

try {
    $bin = Find-Game
    Write-Host "Game found: $bin"
    Assert-GameClosed
    if ((Get-Item -LiteralPath (Join-Path $bin $ExeName)).Length -ne $TestedSize) {
        Write-Host 'This mod was made for a different version of the game and will probably disable itself. Check for a newer release of the mod.' -ForegroundColor Yellow
    }

    $loader = Join-Path $bin 'ue4ss'
    $loaderDll = Join-Path $bin 'dwmapi.dll'
    $hasLoader = Test-Path -LiteralPath (Join-Path $loader 'UE4SS.dll')
    if (-not $hasLoader -and (Test-Path -LiteralPath $loaderDll)) {
        Stop-Here 'There is a dwmapi.dll in the game folder that belongs to another mod. Remove that mod first. Nothing was changed.'
    }

    # back up the saves once, before the first co-op game
    $saved = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'SlenderTheArrival\Saved\SaveGames' }
    $backup = if ($saved) { Join-Path $env:LOCALAPPDATA 'SlenderTheArrival\SaveBackup_SlenderCoop' }
    if ($saved -and (Test-Path -LiteralPath $saved) -and -not (Test-Path -LiteralPath $backup)) {
        Copy-Item -LiteralPath $saved -Destination $backup -Recurse
        Write-Host "Your saves were copied to $backup"
    }

    if ($hasLoader) {
        Write-Host 'UE4SS is already installed and will not be changed.'
    } else {
        Copy-Item -Path (Join-Path $PSScriptRoot 'loader\*') -Destination $bin -Recurse -Force
        Set-Content -LiteralPath (Join-Path $loader $Marker) -Value 'Installed by SlenderCoop. UNINSTALL.cmd only removes UE4SS if this file exists.'
    }

    $mod = Join-Path $loader 'Mods\SlenderCoop'
    foreach ($old in 'Scripts', 'native') {
        $path = Join-Path $mod $old
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force }
    }
    New-Item -ItemType Directory -Force -Path $mod | Out-Null
    foreach ($item in Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'SlenderCoop')) {
        if ($item.Name -eq 'config.lua' -and (Test-Path -LiteralPath (Join-Path $mod 'config.lua'))) { continue } # keep their settings
        Copy-Item -LiteralPath $item.FullName -Destination $mod -Recurse -Force
    }
    try { # remove the "downloaded from the internet" mark, optional
        Get-ChildItem -LiteralPath $loader -Recurse -File | Unblock-File
        Unblock-File -LiteralPath $loaderDll
    } catch { }

    # some virus scanners remove files right after they are copied
    Start-Sleep -Seconds 2
    foreach ($file in $loaderDll, (Join-Path $loader 'UE4SS.dll'), (Join-Path $mod 'Scripts\main.lua'), (Join-Path $mod 'native\coop_native.dll')) {
        if (-not (Test-Path -LiteralPath $file)) { Stop-Here "This file disappeared right after it was copied, most likely because of your virus scanner: $file" }
    }
} catch [System.UnauthorizedAccessException] {
    Stop-Here 'Windows does not allow writing to the game folder. Right-click INSTALL.cmd and choose "Run as administrator".'
} catch {
    Stop-Here "Something went wrong: $($_.Exception.Message)"
}
Write-Host ''
Write-Host 'Done. Start the game from Steam and click MULTIPLAYER in the main menu.' -ForegroundColor Green
