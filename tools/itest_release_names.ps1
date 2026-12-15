# One isolated game + one relay exactly as a player installs them (no VOYAGE_ROLE, no --io-name):
# the game must write io\out.txt, read io\session.txt and report itself as host.
$ErrorActionPreference = "Stop"
$Root = "D:\SteamLibrary\steamapps\common\Voyage"
$Win64 = "$Root\Voyage\Binaries\Win64"
$Io = "$Win64\ue4ss\Mods\VoyageMP\io"
$Relay = "$Win64\ue4ss\Mods\VoyageMP\relay\relay.py"
$Logs = "$Root\_ModDev\logs"
Get-Process VoyageSteam-Win64-Shipping -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep 2
Set-Content "$Io\status.txt" "stale" -NoNewline
$env:VMP_CODE = & python -I -c "import importlib.util,sys; s=importlib.util.spec_from_file_location('r', sys.argv[1]); m=importlib.util.module_from_spec(s); s.loader.exec_module(m); print(m.new_code())" $Relay
$r = Start-Process python -ArgumentList "-I", "-u", $Relay, "--role", "host", "--transport", "udp", "--listen", "7779" -RedirectStandardOutput "$Logs\rn_relay.log" -RedirectStandardError "$Logs\rn_relay.err" -WindowStyle Hidden -PassThru
Remove-Item Env:VMP_CODE
$o = & "$Root\_ModDev\tools\bridge.ps1" -Launch host -World -ReleaseNames
$o | Select-String 'isolation|world:' | ForEach-Object Line
$t0 = Get-Date
$ok = $false
for ($i = 0; $i -lt 60 -and -not $ok; $i++) {
    Start-Sleep 1
    $s = Get-Content "$Io\status.txt" -Raw -ErrorAction SilentlyContinue
    $out = Get-Item "$Io\out.txt" -ErrorAction SilentlyContinue
    $ok = ($s -match 'host=true link=waiting') -and $out -and $out.LastWriteTime -gt $t0 -and ((Get-Content $out.FullName -Raw) -match '^P \d+')
}
"session.txt: " + ((Get-Content "$Io\session.txt" -Raw) -replace "`n", ' ')
"status.txt : " + (((Get-Content "$Io\status.txt" -Raw) -split "`n")[0])
"out.txt    : " + (((Get-Content "$Io\out.txt" -Raw) -split "`n")[0])
Get-Process VoyageSteam-Win64-Shipping -ErrorAction SilentlyContinue | Stop-Process -Force
Stop-Process -Id $r.Id -Force -ErrorAction SilentlyContinue
if ($ok) { "PASS release-file-names" } else { "FAIL release-file-names" }
