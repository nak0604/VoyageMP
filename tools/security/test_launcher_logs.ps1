# Log archive tests: persistent launcher log, game-log snapshots, pruning, and earlier sessions in the scrubbed
# bundle. Uses a fake game folder; cleans up the files it creates in Documents\VoyageMP\Logs.
$ErrorActionPreference = "Stop"
$L = "D:\SteamLibrary\steamapps\common\Voyage\_ModDev\launcher"
Add-Type -Path (Get-ChildItem $L -Filter "VoyageMP.*.cs").FullName -ReferencedAssemblies System.Windows.Forms, System.Drawing, System.Core, System.IO.Compression, System.IO.Compression.FileSystem
Add-Type -AssemblyName System.IO.Compression.FileSystem
$fails = 0
function Check([string]$name, [bool]$ok, [string]$detail = "") { Write-Host ("{0} {1} {2}" -f $(if ($ok) { "PASS" } else { "FAIL" }), $name, $detail); if (-not $ok) { $script:fails++ } }
$dir = [VoyageMP.LogArchive]::Dir
$before = @(Get-ChildItem $dir -File | ForEach-Object Name)
$tmp = Join-Path $env:TEMP ("vmp-logtest-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
$g = Join-Path $tmp "game"; $w = "$g\Voyage\Binaries\Win64"
New-Item -ItemType Directory -Force "$w\ue4ss\Mods\VoyageMP\io" | Out-Null
Set-Content "$w\VoyageSteam-Win64-Shipping.exe" "fake" -NoNewline
$ue = "$w\ue4ss\UE4SS.log"
try {
    [VoyageMP.LogArchive]::Start()
    [VoyageMP.LogArchive]::Write("launcher line for 76561198000000001 by $env:USERNAME")
    $mine = Get-ChildItem $dir -Filter "launcher-*.log" | Where-Object { $before -notcontains $_.Name } | Select-Object -First 1
    Check "launcher log is written to a file as it runs" ($mine -and ((Get-Content $mine.FullName -Raw) -match 'launcher line'))

    Set-Content $ue "session one: player 76561198000000002 path $env:USERPROFILE\x" ; Set-Content "$w\ue4ss\Mods\VoyageMP\io\status.txt" "sent=1 recv=2"
    (Get-Item $ue).LastWriteTime = (Get-Date).AddMinutes(1)
    $s1 = [VoyageMP.LogArchive]::SnapshotGameLogs($g)
    Check "game log snapshot taken" ($s1 -and (Test-Path $s1))
    Check "status file kept alongside" (Test-Path ($s1 -replace 'game-(.*)\.log$', 'status-$1.txt'))
    Check "same log is not copied twice" ($null -eq [VoyageMP.LogArchive]::SnapshotGameLogs($g))
    Set-Content $ue "session two"; (Get-Item $ue).LastWriteTime = (Get-Date).AddMinutes(2)
    $s2 = [VoyageMP.LogArchive]::SnapshotGameLogs($g)
    Check "a newer game log gets its own snapshot" ($s2 -and $s2 -ne $s1)

    $zip = [VoyageMP.Diagnostics]::Collect($g, "test", "current window text", "test")
    $z = [IO.Compression.ZipFile]::OpenRead($zip); $names = @($z.Entries | ForEach-Object FullName); $txt = ""
    foreach ($e in $z.Entries) { $sr = New-Object IO.StreamReader($e.Open()); $txt += $sr.ReadToEnd(); $sr.Close() }; $z.Dispose()
    Check "bundle includes earlier game sessions and launcher runs" ((@($names | Where-Object { $_ -like 'earlier/game-*' }).Count -ge 2) -and (@($names | Where-Object { $_ -like 'earlier/launcher-*' }).Count -ge 1)) ($names -join ', ')
    Check "earlier logs are scrubbed in the bundle" (($txt -match 'session one') -and ($txt -notmatch '7656\d{13}') -and ($txt -notmatch [regex]::Escape($env:USERNAME)))
    Remove-Item $zip -ErrorAction SilentlyContinue

    for ($i = 0; $i -lt 6; $i++) { Set-Content $ue "extra $i"; (Get-Item $ue).LastWriteTime = (Get-Date).AddMinutes(3 + $i); $null = [VoyageMP.LogArchive]::SnapshotGameLogs($g) }
    Check "only the newest 5 game logs are kept" (@(Get-ChildItem $dir -Filter "game-*.log").Count -le 5)
}
finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    # remove what this test created (the launcher log file stays open until this process ends)
    Get-ChildItem $dir -File | Where-Object { $before -notcontains $_.Name -and $_.Name -notlike 'launcher-*' } | Remove-Item -Force -ErrorAction SilentlyContinue
}
Write-Host ""
Write-Host $(if ($fails -eq 0) { "ALL PASSED" } else { "$fails FAILED" })
exit $(if ($fails) { 1 } else { 0 })
