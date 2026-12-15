# Installer tests against throwaway fake game folders (never the real game). Needs a built release zip.
# Usage: powershell -NoProfile -File test_launcher_install.ps1 -Zip <path to VoyageMP-x.y.z.zip>
param([Parameter(Mandatory = $true)][string]$Zip)
$ErrorActionPreference = "Stop"
$tmp = Join-Path $env:TEMP ("vmp-installtest-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory -Force $tmp | Out-Null
Expand-Archive $Zip $tmp
$rel = Get-ChildItem $tmp -Directory | Select-Object -First 1
Add-Type -Path (Get-ChildItem "$($rel.FullName)\launcher" -Filter "VoyageMP.*.cs").FullName -ReferencedAssemblies System.Windows.Forms, System.Drawing, System.Core, System.IO.Compression, System.IO.Compression.FileSystem
$fails = 0
function Check([string]$name, [bool]$ok, [string]$detail = "") { Write-Host ("{0} {1} {2}" -f $(if ($ok) { "PASS" } else { "FAIL" }), $name, $detail); if (-not $ok) { $script:fails++ } }
function FakeGame([string]$name) {
    $g = Join-Path $tmp $name
    New-Item -ItemType Directory -Force "$g\Voyage\Binaries\Win64" | Out-Null
    Set-Content "$g\Voyage\Binaries\Win64\VoyageSteam-Win64-Shipping.exe" "fake" -NoNewline
    return $g
}
$log = New-Object VoyageMP.QueueLog
try {
    $inst = New-Object VoyageMP.Installer -ArgumentList $rel.FullName
    Check "release carries a payload" $inst.HasPayload "version $($inst.PayloadVersion)"

    # ---- clean game: bundled UE4SS, locked down, only VoyageMP
    $g = FakeGame "clean"; $w = "$g\Voyage\Binaries\Win64"
    $null = $inst.Install($g, $log.Sink)
    Check "clean install: UE4SS loader and DLL placed" ((Test-Path "$w\dwmapi.dll") -and (Test-Path "$w\ue4ss\UE4SS.dll"))
    $ini = Get-Content "$w\ue4ss\UE4SS-settings.ini" -Raw
    Check "clean install: debug console, GUI, hot reload, dumps off" (($ini -match '(?m)^ConsoleEnabled = 0') -and ($ini -match '(?m)^GuiConsoleEnabled = 0') -and ($ini -match '(?m)^EnableHotReloadSystem = 0') -and ($ini -match '(?m)^EnableDumping = 0'))
    Check "clean install: only VoyageMP enabled" (((Get-Content "$w\ue4ss\Mods\mods.txt") -join '|') -eq 'VoyageMP : 1')
    Check "clean install: mod scripts and version" ((Test-Path "$w\ue4ss\Mods\VoyageMP\Scripts\main.lua") -and ([VoyageMP.Installer]::InstalledVersion($g) -eq $inst.PayloadVersion))
    Check "clean install: UE4SS license installed" (Test-Path "$w\ue4ss\LICENSE")
    $null = $inst.Uninstall($g, $log.Sink)
    Check "clean uninstall: nothing of ours left" (-not (Test-Path "$w\dwmapi.dll") -and -not (Test-Path "$w\ue4ss")) ((Get-ChildItem $w -Recurse -Name) -join ',')
    Check "clean uninstall: the game itself is untouched" (Test-Path "$w\VoyageSteam-Win64-Shipping.exe")

    # ---- the player already has UE4SS with other mods: only VoyageMP is added
    $g = FakeGame "theirs"; $w = "$g\Voyage\Binaries\Win64"
    New-Item -ItemType Directory -Force "$w\ue4ss\Mods\TheirMod" | Out-Null
    Set-Content "$w\dwmapi.dll" "their loader" -NoNewline; Set-Content "$w\ue4ss\UE4SS.dll" "their ue4ss" -NoNewline
    Set-Content "$w\ue4ss\UE4SS-settings.ini" "[Debug]`r`nConsoleEnabled = 1" ; Set-Content "$w\ue4ss\Mods\mods.txt" "TheirMod : 1`r`n; Built-in keybinds, do not move up!`r`nKeybinds : 1"
    $null = $inst.Install($g, $log.Sink)
    Check "existing UE4SS: their loader, DLL and settings untouched" (((Get-Content "$w\dwmapi.dll" -Raw) -eq 'their loader') -and ((Get-Content "$w\ue4ss\UE4SS.dll" -Raw) -eq 'their ue4ss') -and ((Get-Content "$w\ue4ss\UE4SS-settings.ini" -Raw) -match 'ConsoleEnabled = 1'))
    $mt = Get-Content "$w\ue4ss\Mods\mods.txt"
    Check "existing UE4SS: VoyageMP enabled, their mod kept, before the keybinds line" (($mt -contains 'TheirMod : 1') -and ($mt -contains 'VoyageMP : 1') -and ([array]::IndexOf($mt, 'VoyageMP : 1') -lt [array]::IndexOf($mt, '; Built-in keybinds, do not move up!'))) ($mt -join ' | ')
    $null = $inst.Install($g, $log.Sink)
    Check "reinstall does not duplicate the mods.txt line" (@((Get-Content "$w\ue4ss\Mods\mods.txt") | Where-Object { $_ -match 'VoyageMP' }).Count -eq 1)
    $null = $inst.Uninstall($g, $log.Sink)
    Check "existing UE4SS: uninstall removes only VoyageMP" ((-not (Test-Path "$w\ue4ss\Mods\VoyageMP")) -and (Test-Path "$w\ue4ss\Mods\TheirMod") -and (Test-Path "$w\dwmapi.dll") -and -not ((Get-Content "$w\ue4ss\Mods\mods.txt") -match 'VoyageMP'))

    # ---- files in the mod folder that the launcher did not install are backed up, never just deleted
    $bdir = [VoyageMP.Installer]::ModBackupDir
    $bBefore = @(Get-ChildItem $bdir -File -ErrorAction SilentlyContinue | ForEach-Object Name)
    $g = FakeGame "ownfiles"; $w = "$g\Voyage\Binaries\Win64"; $md = "$w\ue4ss\Mods\VoyageMP"
    New-Item -ItemType Directory -Force "$md\notes", "$md\io" | Out-Null
    Set-Content "$md\notes\mine.txt" "my notes"; Set-Content "$md\io\status.txt" "runtime"
    $null = $inst.Install($g, $log.Sink)
    $new = @(Get-ChildItem $bdir -File -ErrorAction SilentlyContinue | Where-Object { $bBefore -notcontains $_.Name })
    $ok = $false
    if ($new.Count -eq 1) { $z = [IO.Compression.ZipFile]::OpenRead($new[0].FullName); $n = @($z.Entries | ForEach-Object FullName); $z.Dispose(); $ok = ($n -contains 'notes/mine.txt') -and -not ($n -like 'io/*') -and -not ($n -like 'Scripts/*') }
    Check "install backs up the player's own files in the mod folder (not io, not ours)" $ok (($new | ForEach-Object Name) -join ',')
    $null = $inst.Install($g, $log.Sink)
    Check "reinstall over our own files makes no extra backup" (@(Get-ChildItem $bdir -File | Where-Object { $bBefore -notcontains $_.Name }).Count -eq 1)
    Set-Content "$md\extra.lua" "-- edit"
    $null = $inst.Uninstall($g, $log.Sink)
    Check "uninstall backs up the player's own files too" (@(Get-ChildItem $bdir -File | Where-Object { $bBefore -notcontains $_.Name }).Count -eq 2)
    Get-ChildItem $bdir -File | Where-Object { $bBefore -notcontains $_.Name } | Remove-Item -Force

    # ---- tampered payload is refused
    $g = FakeGame "tampered"; $w = "$g\Voyage\Binaries\Win64"
    Add-Content "$($rel.FullName)\payload\ue4ss\Mods\VoyageMP\Scripts\main.lua" "-- tampered"
    $refused = $false; try { $null = $inst.Install($g, $log.Sink) } catch { $refused = $_.Exception.InnerException.Message + $_.Exception.Message -match 'damaged' }
    Check "tampered payload refused, nothing installed" ($refused -and -not (Test-Path "$w\ue4ss"))
    $refused = $false; try { $null = $inst.Install((Join-Path $tmp "nogame"), $log.Sink) } catch { $refused = $true }
    Check "a folder without the game is refused" $refused
}
finally { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue }
Write-Host ""
Write-Host $(if ($fails -eq 0) { "ALL PASSED" } else { "$fails FAILED" })
exit $(if ($fails) { 1 } else { 0 })
