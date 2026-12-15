# Update tests: signing, tampering, swap and going back, all in throwaway folders with a throwaway key. Needs a built release zip.
param([Parameter(Mandatory = $true)][string]$Zip)
$ErrorActionPreference = "Stop"
$Dev = Split-Path (Split-Path $PSScriptRoot)
. "$Dev\tools\release\common.ps1"
$refs = 'System.Windows.Forms', 'System.Drawing', 'System.Core', 'System.IO.Compression', 'System.IO.Compression.FileSystem'
$tmp = Join-Path $env:TEMP ("vmp-updtest-" + [guid]::NewGuid().ToString("N").Substring(0, 8)); New-Item -ItemType Directory $tmp | Out-Null
# the fake server: a folder
$fk = @"
public sealed class FolderFetcher : VoyageMP.IFetcher {
  public string Dir;
  public void Fetch(string name, System.IO.Stream to, long max) {
    var b = System.IO.File.ReadAllBytes(System.IO.Path.Combine(Dir, name));
    if (b.Length > max) throw new System.InvalidOperationException("the update is larger than it should be");
    to.Write(b, 0, b.Length);
  } }
"@
$fails = 0
function Check([string]$n, [bool]$ok, [string]$d = "") { Write-Host ("{0} {1} {2}" -f $(if ($ok) { "PASS" } else { "FAIL" }), $n, $d); if (-not $ok) { $script:fails++ } }
function Err([scriptblock]$s) { try { & $s | Out-Null; return "" } catch { $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }; return $e.Message } }
try {
    # compile the launcher together with the fake server
    $all = Join-Path $tmp "src"; New-Item -ItemType Directory $all | Out-Null
    Copy-Item (Get-ChildItem "$Dev\launcher" -Filter "VoyageMP.*.cs").FullName $all
    foreach ($f in Get-ChildItem $all) { [IO.File]::WriteAllText($f.FullName, ([IO.File]::ReadAllText($f.FullName) -replace 'namespace VoyageMP', 'namespace VMPU')) }
    [IO.File]::WriteAllText("$all\Fake.cs", ($fk -replace 'VoyageMP\.', 'VMPU.'))
    Add-Type -Path (Get-ChildItem $all).FullName -ReferencedAssemblies $refs
    Expand-Archive $Zip "$tmp\x"
    $rel = (Get-ChildItem "$tmp\x" -Directory)[0]
    $srv = "$tmp\srv"; New-Item -ItemType Directory $srv | Out-Null
    function MakeInstall([string]$n, [string]$v) { $d = "$tmp\$n"; Copy-Item $rel.FullName $d -Recurse; [IO.File]::WriteAllText("$d\payload\ue4ss\Mods\VoyageMP\VERSION", $v); [IO.File]::WriteAllText("$d\launcher\marker.txt", "old $v"); [IO.File]::WriteAllText("$d\my notes.txt", "mine"); return $d }
    function MakeZip([string]$v, [scriptblock]$change) {
        $w = "$tmp\z" + [guid]::NewGuid().ToString("N").Substring(0, 6); $t = "$w\VoyageMP-$v"; New-Item -ItemType Directory $w | Out-Null
        Copy-Item $rel.FullName $t -Recurse; [IO.File]::WriteAllText("$t\payload\ue4ss\Mods\VoyageMP\VERSION", $v); [IO.File]::WriteAllText("$t\launcher\marker.txt", "new $v")
        if ($change) { & $change $t }
        Remove-Item "$srv\VoyageMP-$v.zip" -ErrorAction SilentlyContinue
        Compress-Archive $t "$srv\VoyageMP-$v.zip"
    }
    function Publish([string]$v, $key, [scriptblock]$edit) {
        $m = Get-ManifestBytes $v "$srv\VoyageMP-$v.zip" @("First & foremost", "Second")
        if ($edit) { $m = [Text.Encoding]::UTF8.GetBytes((& $edit ([Text.Encoding]::UTF8.GetString($m)))) }
        [IO.File]::WriteAllBytes("$srv\VoyageMP-update.txt", $m); [IO.File]::WriteAllText("$srv\VoyageMP-update.sig", (Get-Signature $key.Private $m))
    }
    $key = New-SigningKey; $evil = New-SigningKey
    $ff = New-Object FolderFetcher; $ff.Dir = $srv
    function Upd([string]$d) { New-Object VMPU.Updater -ArgumentList $d, $key.Public, $ff }

    # ---- the key file
    $pw = ConvertTo-SecureString "correct horse battery" -AsPlainText -Force; $bad = ConvertTo-SecureString "wrong horse battery!" -AsPlainText -Force
    $kf = Protect-Key $key.Private $pw
    Check "key file: opens with the passphrase" ((Unprotect-Key $kf $pw) -eq $key.Private)
    Check "key file: wrong passphrase refused" ((Err { Unprotect-Key $kf $bad }) -match 'Wrong passphrase')
    $kf2 = [byte[]]$kf.Clone(); $kf2[200] = $kf2[200] -bxor 1
    Check "key file: damage detected" ((Err { Unprotect-Key $kf2 $pw }) -match 'damaged')
    Check "key file: private key not readable in it" (-not ([Text.Encoding]::ASCII.GetString($kf) -match 'RSAKeyValue|Modulus'))

    # ---- a good update
    $d = MakeInstall "good" "0.13.0"; MakeZip "0.14.0"; Publish "0.14.0" $key
    $up = Upd $d; $i = $up.Check()
    Check "update found, with notes" ($i.Version -eq "0.14.0" -and $i.Notes -match 'First & foremost') $i.Notes.Trim()
    $up.Apply($i)
    Check "updated in place" ($up.CurrentVersion -eq "0.14.0" -and (Get-Content "$d\launcher\marker.txt") -eq "new 0.14.0")
    Check "the player's own files are untouched" ((Get-Content "$d\my notes.txt") -eq "mine")
    Check "no leftovers" (-not (Get-ChildItem $d -Directory -Filter "update-*"))
    Check "the old version is kept" ($up.PreviousVersion -eq "0.13.0" -and (Get-Content "$d\previous\launcher\marker.txt") -eq "old 0.13.0")
    Check "already up to date" ($null -eq $up.Check())
    $up.GoBack()
    Check "going back" ($up.CurrentVersion -eq "0.13.0" -and (Get-Content "$d\launcher\marker.txt") -eq "old 0.13.0" -and $up.PreviousVersion -eq "0.14.0")
    $up.GoBack()
    Check "and forward again" ($up.CurrentVersion -eq "0.14.0" -and $up.PreviousVersion -eq "0.13.0")

    # ---- attacks
    function Refused([string]$name, [string]$want, [scriptblock]$do) {
        $script:n++; $d = MakeInstall "a$n" "0.13.0"
        $h0 = (Get-ChildItem $d -Recurse -File | Get-FileHash | ForEach-Object { $_.Path + $_.Hash }) -join "|"
        $m = Err { $up = Upd $d; & $do $up }
        $h1 = (Get-ChildItem $d -Recurse -File | Get-FileHash | ForEach-Object { $_.Path + $_.Hash }) -join "|"
        Check "refused, nothing changed: $name" (($m -match $want) -and $h0 -eq $h1) $m
    }
    $run = { param($up) $i = $up.Check(); if ($i) { $up.Apply($i) } else { throw "no update" } }
    Publish "0.14.0" $evil;                                   Refused "signed with someone else's key" "not signed correctly" $run
    Publish "0.14.0" $key; [IO.File]::WriteAllText("$srv\VoyageMP-update.sig", "");            Refused "no signature" "not signed correctly" $run
    Publish "0.14.0" $key; [IO.File]::WriteAllText("$srv\VoyageMP-update.sig", "%%%");         Refused "nonsense signature" "not signed correctly" $run
    Publish "0.14.0" $key; [IO.File]::AppendAllText("$srv\VoyageMP-update.txt", "note=x`n");   Refused "information changed after signing" "not signed correctly" $run
    Publish "0.14.0" $key; $bz = [IO.File]::ReadAllBytes("$srv\VoyageMP-0.14.0.zip"); $keep = $bz.Clone(); $bz[5000] = $bz[5000] -bxor 1; [IO.File]::WriteAllBytes("$srv\VoyageMP-0.14.0.zip", $bz)
    Refused "zip changed (same size)" "does not match" $run
    [IO.File]::WriteAllBytes("$srv\VoyageMP-0.14.0.zip", [byte[]]($keep[0..9999]));            Refused "zip cut short" "does not match" $run
    [IO.File]::WriteAllBytes("$srv\VoyageMP-0.14.0.zip", [byte[]]($keep + $keep));             Refused "zip too long" "larger" $run
    MakeZip "0.12.0"; Publish "0.12.0" $key;                  Refused "an old, properly signed release" "no update" $run
    Refused "the old release forced through" "not a newer" { param($up) $o = New-Object VMPU.UpdateInfo; $o.Version = "0.12.0"; $o.ZipName = "VoyageMP-0.12.0.zip"; $o.Size = 1; $o.Sha256 = "0" * 64; $up.Apply($o) }
    MakeZip "0.14.0" { param($t) [IO.File]::WriteAllText("$t\payload\ue4ss\Mods\VoyageMP\VERSION", "0.13.5") }; Publish "0.14.0" $key; Refused "version inside differs" "incomplete" $run
    MakeZip "0.14.0" { param($t) Remove-Item "$t\payload.sha256" }; Publish "0.14.0" $key;     Refused "a part is missing" "incomplete" $run
    foreach ($evilName in "../../evil.txt", "..\..\evil.txt", "C:\evil.txt", "VoyageMP-0.14.0/a.txt:stream") {
        MakeZip "0.14.0"
        $za = [IO.Compression.ZipFile]::Open("$srv\VoyageMP-0.14.0.zip", "Update"); $w = New-Object IO.StreamWriter ($za.CreateEntry($evilName).Open()); $w.Write("x"); $w.Close(); $za.Dispose()
        Publish "0.14.0" $key; Refused "file outside the folder ($evilName)" "outside" $run
    }
    MakeZip "0.14.0"
    foreach ($e in @(@("path in the file name", { param($s) $s -replace 'file=.*', 'file=..\x.zip' }), @("huge size", { param($s) $s -replace 'size=.*', 'size=99999999999' }), @("bad version", { param($s) $s -replace 'version=.*', 'version=0.14.0;calc' }), @("wrong header", { param($s) $s -replace 'update 1', 'update 9' }))) {
        Publish "0.14.0" $key $e[1]; Refused "damaged information: $($e[0])" "damaged" $run
    }
    # a file in use: all or nothing
    Publish "0.14.0" $key
    $d = MakeInstall "locked" "0.13.0"; $lock = [IO.File]::Open("$d\SECURITY.md", "Open", "Read", "None")
    $m = Err { & $run (Upd $d) }; $lock.Close()
    Check "file in use: undone completely" ($m -ne "" -and [VMPU.Updater]::IsRelease($d) -and [VMPU.Updater]::VersionOf($d) -eq "0.13.0" -and (Get-Content "$d\launcher\marker.txt") -eq "old 0.13.0" -and -not (Get-ChildItem $d -Directory -Filter "update-*")) $m
    # only a complete release folder is ever replaced
    Check "the developer's own folder is never updated" (-not [VMPU.Updater]::IsRelease($Dev))
    # ---- where it may download from
    foreach ($u in "http://github.com/a", "https://github.com.evil.com/a", "https://evil.com/github.com", "https://evilgithubusercontent.com/a", "https://x@github.com/", "https://github.com:444/a", "file:///c:/x") { Check "address refused: $u" (-not [VMPU.GitHubFetcher]::Allowed([Uri]$u)) }
    foreach ($u in "https://github.com/a/b", "https://release-assets.githubusercontent.com/x") { Check "address allowed: $u" ([VMPU.GitHubFetcher]::Allowed([Uri]$u)) }
    foreach ($r in "a", "a/b/c", "../x", "a b/c") { Check "repository name refused: $r" ((Err { New-Object VMPU.GitHubFetcher $r }) -ne "") }
    # ---- the version check between players
    function Rl([bool]$h, [string]$code, [int]$port, [string]$io, $ver) {
        $o = New-Object VMPU.RelayOptions; $o.Host = $h; $o.Steam = $false; $o.IoDir = $io; $o.IoName = $(if ($h) { "h" } else { "c" }); $o.Code = $code
        if ($ver) { $o.Version = $ver }
        if ($h) { $o.ListenPort = $port } else { $o.Connect = "127.0.0.1:$port" }
        $r = New-Object VMPU.Relay -ArgumentList $o, (New-Object VMPU.QueueLog).Sink; $r.Prepare(); $r.Start(); return $r
    }
    $port = 47831
    foreach ($c in @(@("same", "0.14.0", "0.14.0", $true), @("joining player older", "0.14.0", "0.13.9", $false), @("host older", "0.14.0", "0.15.0", $false), @("joining player before 0.14 (says nothing)", "0.14.0", $null, $false), @("host before 0.14 (says nothing)", $null, "0.14.0", $false))) {
        $port++; $io = "$tmp\io$port"; New-Item -ItemType Directory $io | Out-Null; $code = [VMPU.Codes]::NewUdpCode()
        $h = Rl $true $code $port $io $c[1]; $cl = Rl $false $code $port $io $c[2]
        $ih = New-Object VMPU.ControlInbox; $ih.Attach($h); $ic = New-Object VMPU.ControlInbox; $ic.Attach($cl)
        [IO.File]::WriteAllText("$io\h_out.txt", "P 1 1 2 3 4`nEND`n"); [IO.File]::WriteAllText("$io\c_out.txt", "P 2 1 2 3 4`nEND`n"); $h.SendControl("X"); $cl.SendControl("Y")
        Start-Sleep 8
        $got = (Test-Path "$io\h_in.txt") -and (Test-Path "$io\c_in.txt"); $newSideGot = (Test-Path $(if ($c[1]) { "$io\h_in.txt" } else { "$io\c_in.txt" }))
        $newSide = if ($c[1]) { $h } else { $cl }
        if ($c[3]) { Check "versions: $($c[0]) -> connected" ($got -and $h.State -eq "connected" -and $cl.State -eq "connected" -and $ih.Q.Count -eq 1 -and $ic.Q.Count -eq 1) "host $($h.State), joining $($cl.State), control $($ih.Q.Count)/$($ic.Q.Count)" }
        else { Check "versions: $($c[0]) -> refused" (-not $newSideGot -and $newSide.State -eq "mismatch" -and (-not $c[1] -or $ih.Q.Count -eq 0)) "host $($h.State) sees '$($h.PeerVersion)', joining $($cl.State) sees '$($cl.PeerVersion)'" }
        $h.Stop(); $cl.Stop()
    }
    # ---- the real server's redirects and https (a page, not a file)
    $ms = New-Object IO.MemoryStream
    $m = Err { [VMPU.GitHubFetcher]::Get([Uri]"https://github.com/UE4SS-RE/RE-UE4SS/releases/latest", $ms, 3000000) }
    Check "https and redirects work against GitHub" ($m -eq "" -and $ms.Length -gt 1000) "$m $($ms.Length) bytes"
    $m = Err { [VMPU.GitHubFetcher]::Get([Uri]"https://github.com/UE4SS-RE/RE-UE4SS/releases/latest/download/no-such-file", (New-Object IO.MemoryStream), 1000) }
    Check "a missing release is an ordinary error" ($m -match '404') $m
} finally { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue }
Write-Host ""; Write-Host $(if ($fails) { "$fails FAILED" } else { "ALL PASSED" }); exit $(if ($fails) { 1 } else { 0 })