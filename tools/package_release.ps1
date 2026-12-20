# Build a public VoyageMP release zip from an ALLOWLIST of files, then leak-scan it.
# The build fails (and no zip is produced) if anything personal or dev-only is found.
#   .\package_release.ps1 -Version 0.10.0
# Layout of the zip:
#   Launch VoyageMP.cmd, README.md, SECURITY.md, THIRD-PARTY-NOTICES.txt
#   launcher\VoyageMP.ps1, launcher\VoyageMP.*.cs        (compiled on the player's PC by Windows PowerShell)
#   payload\...                                           (laid out like the game's Voyage\Binaries\Win64)
#   payload.sha256                                        (every payload file's SHA-256; checked before install)
param(
    [Parameter(Mandatory = $true)][string]$Version,
    [string]$Root = "D:\SteamLibrary\steamapps\common\Voyage",
    [string]$Dist = "D:\SteamLibrary\steamapps\common\Voyage\_ModDev\dist"
)
$ErrorActionPreference = "Stop"
if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "Version must look like 1.2.3" }
$Win64 = "$Root\Voyage\Binaries\Win64"
$ModSrc = "$Root\_ModDev\mod\VoyageMP"   # the source; the game folder only holds a deployed copy
$LauncherSrc = "$Root\_ModDev\launcher"
$Stage = Join-Path $Dist "stage"
$Top = Join-Path $Stage "VoyageMP-$Version"

# The exact UE4SS build VoyageMP is tested with (official RE-UE4SS v4.0.0 files, unmodified).
$Ue4ssBinaries = @{
    "dwmapi.dll"       = "21FAFB3E49958E2B16721D57D5C1AF3EFCAAAE6D91A430BB6124A67E80F5FB42"
    "ue4ss\UE4SS.dll"  = "3843D81A8280096B0DE3C750EEBF15507E374C250DC551CBF07E7BE7ACC1E2BA"
}
$ModFiles = "Scripts\main.lua", "Scripts\ident.lua", "Scripts\worldsync.lua", "Scripts\items.lua", "Scripts\builds.lua", "Scripts\inventories.lua", "Scripts\weather.lua", "Scripts\vehicles.lua", "Scripts\vitals.lua", "Scripts\cables.lua", "Scripts\enemies.lua"
$LauncherFiles = "VoyageMP.ps1", "VoyageMP.Crypto.cs", "VoyageMP.Steam.cs", "VoyageMP.Relay.cs", "VoyageMP.Saves.cs", "VoyageMP.Logs.cs", "VoyageMP.Install.cs", "VoyageMP.UpdateConfig.cs", "VoyageMP.Update.cs", "VoyageMP.UI.cs"

if (Test-Path $Stage) { Remove-Item $Stage -Recurse -Force }
New-Item -ItemType Directory -Force "$Top\launcher", "$Top\payload\ue4ss\Mods\VoyageMP\Scripts" | Out-Null
function Put([string]$src, [string]$dst) {
    if (-not (Test-Path $src)) { throw "allowlisted file missing: $src" }
    New-Item -ItemType Directory -Force (Split-Path $dst) | Out-Null
    Copy-Item $src $dst
}

# launcher
foreach ($f in $LauncherFiles) { Put "$LauncherSrc\$f" "$Top\launcher\$f" }
# the test checklist, stamped with this version; it must not load anything from the internet
$check = [IO.File]::ReadAllText("$Root\_ModDev\checklist\index.html").Replace("{{VERSION}}", $Version)
if ($check -match '(?i)https?://|\{\{|@import|url\(') { throw "the checklist has a web address or an unfilled field in it" }
[IO.File]::WriteAllText("$Top\launcher\checklist.html", $check, (New-Object Text.UTF8Encoding $false))
Put "$LauncherSrc\Launch VoyageMP.cmd" "$Top\Launch VoyageMP.cmd"
Put "$Root\_ModDev\README.md" "$Top\README.md"
Put "$Root\_ModDev\SECURITY.md" "$Top\SECURITY.md"

# payload: VoyageMP mod
foreach ($f in $ModFiles) { Put "$ModSrc\$f" "$Top\payload\ue4ss\Mods\VoyageMP\$f" }
Set-Content "$Top\payload\ue4ss\Mods\VoyageMP\enabled.txt" "" -NoNewline -Encoding ascii
Set-Content "$Top\payload\ue4ss\Mods\VoyageMP\VERSION" $Version -NoNewline -Encoding ascii

# payload: UE4SS, verified against the known hashes
foreach ($rel in $Ue4ssBinaries.Keys) {
    $src = Join-Path $Win64 $rel
    $h = (Get-FileHash $src -Algorithm SHA256).Hash
    if ($h -ne $Ue4ssBinaries[$rel]) { throw "UE4SS file $rel does not match the tested build ($h)" }
    Put $src "$Top\payload\$rel"
}
Put "$Win64\ue4ss\LICENSE" "$Top\payload\ue4ss\LICENSE"
# locked-down settings: no debug console/GUI, no hot reload, no crash memory dumps
$ini = Get-Content "$Win64\ue4ss\UE4SS-settings.ini"
$locked = foreach ($l in $ini) {
    if ($l -match '^\s*;') { continue }   # comments carry example paths; the shipped file needs only settings
    if ($l -match '^\s*(ConsoleEnabled|GuiConsoleEnabled|GuiConsoleVisible|EnableHotReloadSystem|EnableAutoReloadingLuaMods|EnableDumping)\s*=') { ($l -replace '=.*$', '= 0') }
    else { $l }
}
Set-Content "$Top\payload\ue4ss\UE4SS-settings.ini" $locked -Encoding ascii
Set-Content "$Top\payload\ue4ss\Mods\mods.txt" "VoyageMP : 1" -Encoding ascii
foreach ($k in 'ConsoleEnabled', 'GuiConsoleEnabled', 'GuiConsoleVisible', 'EnableHotReloadSystem', 'EnableDumping') {
    if (-not (Select-String -Path "$Top\payload\ue4ss\UE4SS-settings.ini" -Pattern "^\s*$k\s*=\s*0\s*$" -Quiet)) { throw "locked-down setting missing: $k" }
}

# third-party notice (UE4SS is MIT licensed; its license text ships next to it)
$notice = @"
VoyageMP bundles RE-UE4SS (https://github.com/UE4SS-RE/RE-UE4SS), unmodified, under the MIT License.
The full license text is in payload\ue4ss\LICENSE and is installed next to UE4SS.

Bundled files and their SHA-256:
"@
foreach ($rel in ($Ue4ssBinaries.Keys | Sort-Object)) { $notice += "`r`n  $($Ue4ssBinaries[$rel])  $rel" }
Set-Content "$Top\THIRD-PARTY-NOTICES.txt" $notice -Encoding ascii

# payload list
$lines = foreach ($f in Get-ChildItem "$Top\payload" -Recurse -File | Sort-Object FullName) {
    "{0}  {1}" -f (Get-FileHash $f.FullName -Algorithm SHA256).Hash.ToLower(), $f.FullName.Substring("$Top\payload\".Length)
}
Set-Content "$Top\payload.sha256" $lines -Encoding ascii

# ---------------------------------------------------------------- leak scan
$user = [regex]::Escape($env:USERNAME)
$rules = [ordered]@{
    "Steam64 ID"               = '7656119\d{10}'
    "Windows user name"        = "(?i)\b$user\b"
    "absolute Windows path"    = '(?i)\b[A-Z]:[\\/]'
    "user profile path"        = '(?i)(\\|/)Users(\\|/)'
    "email address"            = '[\w.+-]+@[\w-]+\.[\w.-]+'
    "IPv4 address"             = '\b(?!127\.0\.0\.1\b)(?!0\.0\.0\.0\b)(\d{1,3}\.){3}\d{1,3}\b'
    "dev folder"               = '(?i)_ModDev|TestUser|SaveBackup_'
    "dev-only mod"             = '(?i)DevBridge|VOYAGE_DEVBRIDGE|AutoDump'
    "steam_appid"              = '(?i)steam_appid'
    "hard-coded secret"        = '(?i)(api[_-]?key|password|secret|token)\s*[:=]\s*["''][^"'']{6,}'
}
$binaries = @("payload\dwmapi.dll", "payload\ue4ss\UE4SS.dll")
$hits = @(); $count = 0
foreach ($f in Get-ChildItem $Stage -Recurse -File) {
    $rel = $f.FullName.Substring($Top.Length + 1)
    $count++
    if ($binaries -contains $rel) { continue }   # verified against known hashes above
    if ($f.Extension -notin '.lua', '.md', '.txt', '.cs', '.ps1', '.cmd', '.ini', '.sha256', '.html' -and $f.Name -notin 'LICENSE', 'VERSION') { $hits += "unexpected file type: $rel" }
    $text = Get-Content $f.FullName -Raw
    if ($null -eq $text) { continue }
    foreach ($name in $rules.Keys) {
        foreach ($m in [regex]::Matches($text, $rules[$name])) { $hits += "{0}: {1} -> '{2}'" -f $rel, $name, $m.Value }
    }
    if ($f.Extension -eq '.lua' -and $text -match '\b(loadstring|load)\s*\(') { $hits += "${rel}: dynamic Lua code loading" }
}
if ($hits.Count -gt 0) {
    Write-Host "LEAK SCAN FAILED - release NOT built:" -ForegroundColor Red
    $hits | ForEach-Object { Write-Host "  $_" }
    Remove-Item $Stage -Recurse -Force
    exit 1
}

$zip = Join-Path $Dist "VoyageMP-$Version.zip"
if (Test-Path $zip) { Remove-Item $zip -Force }
Compress-Archive -Path $Top -DestinationPath $zip
$hash = (Get-FileHash $zip -Algorithm SHA256).Hash
Set-Content "$zip.sha256" "$hash  VoyageMP-$Version.zip" -Encoding ascii
Remove-Item $Stage -Recurse -Force
"leak scan: clean ($count files)"
"built $zip"
"sha256 $hash"
