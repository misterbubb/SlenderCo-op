# Shared by the other scripts: finds the game and stops with a readable message when something is wrong.
$ErrorActionPreference = 'Stop'
$ExeName = 'SlenderTheArrival-Win64-Shipping.exe'
$TestedSize = 130585088
$Marker = 'installed_by_SlenderCoop.txt'

function Stop-Here([string]$text) {
    Write-Host ''
    Write-Host $text -ForegroundColor Yellow
    exit 1
}

function Get-SteamFolders {
    $steam = @()
    foreach ($entry in @(
        @('HKCU:\Software\Valve\Steam', 'SteamPath'),
        @('HKLM:\SOFTWARE\WOW6432Node\Valve\Steam', 'InstallPath'),
        @('HKLM:\SOFTWARE\Valve\Steam', 'InstallPath'))) {
        try { $steam += (Get-ItemProperty -Path $entry[0] -Name $entry[1]).($entry[1]) } catch { }
    }
    if ($env:SLENDERCOOP_STEAM) { $steam = @($env:SLENDERCOOP_STEAM) }
    foreach ($folder in $steam) {
        if (-not $folder) { continue }
        $folder
        $list = Join-Path $folder 'steamapps\libraryfolders.vdf'
        if (Test-Path -LiteralPath $list) {
            foreach ($line in Get-Content -LiteralPath $list -Encoding UTF8) {
                if ($line -match '^\s*"path"\s+"(.+)"\s*$') { $Matches[1] -replace '\\\\', '\' }
            }
        }
    }
}

# The folder with the game's exe, for any folder above it, or nothing.
function Resolve-Bin([string]$folder) {
    foreach ($below in '', 'Binaries\Win64', 'SlenderTheArrival\Binaries\Win64') {
        $bin = if ($below) { Join-Path $folder $below } else { $folder }
        if (Test-Path -LiteralPath (Join-Path $bin $ExeName)) { return $bin }
    }
}

function Find-Game {
    foreach ($library in (Get-SteamFolders | Select-Object -Unique)) {
        try {
            $apps = Join-Path $library 'steamapps'
            $name = 'Slender - The Arrival'
            $manifest = Join-Path $apps 'appmanifest_252330.acf'
            if (Test-Path -LiteralPath $manifest) {
                $text = Get-Content -LiteralPath $manifest -Raw -Encoding UTF8
                if ($text -match '"installdir"\s+"([^"]+)"') { $name = $Matches[1] }
            }
            $bin = Resolve-Bin (Join-Path (Join-Path $apps 'common') $name)
            if ($bin) { return $bin }
        } catch { } # a library on a drive that is not there
    }
    Write-Host 'Slender: The Arrival was not found by itself.'
    Write-Host 'In Steam: right-click the game > Manage > Browse local files, and copy the path of that folder.'
    $typed = "$(Read-Host 'Paste the path here')".Trim().Trim('"')
    $bin = if ($typed) { Resolve-Bin $typed }
    if (-not $bin) { Stop-Here 'The game is not in that folder. Nothing was changed.' }
    return $bin
}

function Assert-GameClosed {
    if (Get-Process -Name 'SlenderTheArrival-Win64-Shipping' -ErrorAction SilentlyContinue) { Stop-Here 'The game is running. Close it and try again.' }
}
