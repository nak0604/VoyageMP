# Copies the mod source in _ModDev\mod into the game folder, for testing on this PC.
#   .\deploy_dev.ps1
# _ModDev\mod is the only real copy: the launcher's Install and Update replace the game folder's VoyageMP files, so
# never edit the scripts there. Only Scripts\*.lua are copied; VERSION, install-record.txt and io\ in the game folder
# are left alone. DevBridge (the test harness's remote control) is copied too; it does nothing unless VOYAGE_DEVBRIDGE=1.
$ErrorActionPreference = "Stop"
$Root = "D:\SteamLibrary\steamapps\common\Voyage"
$Src = "$Root\_ModDev\mod"
$Mods = "$Root\Voyage\Binaries\Win64\ue4ss\Mods"
if (Get-Process VoyageSteam-Win64-Shipping -ErrorAction SilentlyContinue) { throw "close the game first (it has the scripts loaded)" }
foreach ($mod in 'VoyageMP', 'DevBridge') {
    $to = "$Mods\$mod\Scripts"
    New-Item -ItemType Directory -Force $to | Out-Null
    $want = @(Get-ChildItem "$Src\$mod\Scripts" -Filter *.lua)
    foreach ($f in $want) { Copy-Item $f.FullName $to -Force }
    # a script removed from the source must not linger in the game
    foreach ($f in Get-ChildItem $to -Filter *.lua) { if ($want.Name -notcontains $f.Name) { Remove-Item $f.FullName } }
    Write-Host "deployed $mod ($($want.Count) scripts)"
}
