# Relay tests for the launcher, without the game: two relays on this PC over UDP loopback, a fake game's io
# files, interop with the reference Python relay, the save/log transfer and log scrubbing.
# Usage: powershell -NoProfile -File test_launcher_relay.ps1
$ErrorActionPreference = "Stop"
$Root = "D:\SteamLibrary\steamapps\common\Voyage"
$L = "$Root\_ModDev\launcher"
$RelayPy = "$Root\_ModDev\reference\relay.py"
Add-Type -Path (Get-ChildItem $L -Filter "VoyageMP.*.cs").FullName -ReferencedAssemblies System.Windows.Forms, System.Drawing, System.Core, System.IO.Compression, System.IO.Compression.FileSystem
$tmp = Join-Path $env:TEMP ("vmp-relaytest-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory -Force $tmp | Out-Null
$fails = 0
function Check([string]$name, [bool]$ok, [string]$detail = "") { Write-Host ("{0} {1} {2}" -f $(if ($ok) { "PASS" } else { "FAIL" }), $name, $detail); if (-not $ok) { $script:fails++ } }
function WaitFor([scriptblock]$c, [int]$s) { $end = (Get-Date).AddSeconds($s); while ((Get-Date) -lt $end) { if (& $c) { return $true }; Start-Sleep -Milliseconds 100 }; return $false }
function NewRelay([bool]$isHost, [string]$code, [int]$port, [string]$io, [string]$name) {
    $o = New-Object VoyageMP.RelayOptions
    $o.Host = $isHost; $o.Steam = $false; $o.IoDir = $io; $o.IoName = $name; $o.Code = $code
    if ($isHost) { $o.ListenPort = $port } else { $o.Connect = "127.0.0.1:$port" }
    $lg = New-Object VoyageMP.QueueLog
    $r = New-Object VoyageMP.Relay -ArgumentList $o, $lg.Sink
    $r.Prepare()
    return @{ R = $r; Log = $lg }
}
function Packet([string]$tag) { return "P 1 1.00 2.00 3.00 4.00`nS $tag`nEND`n" }
function ReadIn([string]$io, [string]$name) { $f = Join-Path $io "${name}_in.txt"; if (Test-Path $f) { [IO.File]::ReadAllText($f) } else { "" } }
function WriteOut([string]$io, [string]$name, [string]$text) { [IO.File]::WriteAllText((Join-Path $io "${name}_out.txt"), $text) }
function Session([string]$io, [string]$name) { $f = Join-Path $io "${name}_session.txt"; if (Test-Path $f) { [IO.File]::ReadAllText($f) } else { "" } }

try {
    # ---- 1) C# host <-> C# client
    $io = Join-Path $tmp "io1"; New-Item -ItemType Directory $io | Out-Null
    $code = [VoyageMP.Codes]::NewUdpCode()
    $h = NewRelay $true $code 47811 $io "h"; $c = NewRelay $false $code 47811 $io "c"
    $h.R.Start(); $c.R.Start()
    WriteOut $io "h" (Packet "from-host"); WriteOut $io "c" (Packet "from-client")
    Check "host packet reaches the client's game" (WaitFor { (ReadIn $io "c") -match 'S from-host' } 10)
    Check "client packet reaches the host's game" (WaitFor { (ReadIn $io "h") -match 'S from-client' } 10)
    Check "both games see state=connected" (WaitFor { (Session $io "h") -match 'state=connected' -and (Session $io "c") -match 'state=connected' } 10) "host: $((Session $io 'h') -replace "`n", ' ') client: $((Session $io 'c') -replace "`n", ' ')"
    WriteOut $io "h" ("X" * 4000 + "`nEND`n")
    Start-Sleep 1
    Check "oversized game packet is not sent" ((ReadIn $io "c") -match 'S from-host')
    WriteOut $io "h" "P 2 0 0 0 0`nno end marker"
    Start-Sleep 1
    Check "game packet without END is not sent" ((ReadIn $io "c") -match 'S from-host')

    # ---- 2) save transfer through the control channel
    $hi = New-Object VoyageMP.ControlInbox; $hi.Attach($h.R)
    $ci = New-Object VoyageMP.ControlInbox; $ci.Attach($c.R)
    $saveDir = Join-Path $tmp "hostsaves\76561190000000001"; New-Item -ItemType Directory -Force $saveDir | Out-Null
    # the game writes Unreal's compressed save format (package tag C1 83 2A 9E, then 22 22 22 22)
    $bytes = New-Object byte[] 300001; (New-Object Random 5).NextBytes($bytes); ([byte[]](0xC1, 0x83, 0x2A, 0x9E, 0x22, 0x22, 0x22, 0x22)).CopyTo($bytes, 0)
    $gv = [byte[]][Text.Encoding]::ASCII.GetBytes("GVAS1234"); $junk = [byte[]](0xC1, 0x83, 0x2A, 0x9E, 0x99, 0x01, 0x02, 0x03)
    Check "save formats: compressed and plain GVAS accepted, look-alikes rejected" ([VoyageMP.Saves]::LooksLikeSave($bytes) -and [VoyageMP.Saves]::LooksLikeSave($gv) -and -not [VoyageMP.Saves]::LooksLikeSave($junk) -and -not [VoyageMP.Saves]::LooksLikeSave([byte[]](0x47, 0x56)))
    $savePath = Join-Path $saveDir "76561190000000001_3.sav"; [IO.File]::WriteAllBytes($savePath, $bytes)
    $slot = (New-Object VoyageMP.SaveSlot); $slot.Path = $savePath; $slot.Token = "3"; $slot.Size = $bytes.Length; $slot.Modified = Get-Date
    $snd = New-Object VoyageMP.SaveSender -ArgumentList $h.R, $h.Log.Sink
    $joinRoot = Join-Path $tmp "joinsaves"
    $rcv = New-Object VoyageMP.SaveReceiver -ArgumentList $c.R, $joinRoot, $c.Log.Sink
    $script:gotBytes = $null
    $rcv.add_Completed({ param($d) $script:gotBytes = $d })   # runs on this thread (OnControl is called from here)
    $snd.Offer($slot)
    $offered = $false
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt 60 -and $script:gotBytes -eq $null) {
        $m = $null
        while ($ci.Q.TryDequeue([ref]$m)) { $rcv.OnControl($m) }
        while ($hi.Q.TryDequeue([ref]$m)) { $snd.OnControl($m) }
        if (-not $offered -and $rcv.OfferSha) { $offered = $true; $rcv.Accept() }
        $snd.Tick(); $rcv.Tick()
        Start-Sleep -Milliseconds 20
    }
    Check "save offer arrives and is accepted" $offered "sender: $($snd.Status)"
    $same = $script:gotBytes -ne $null -and ([VoyageMP.Crypto]::Sha256Hex([byte[]]$script:gotBytes) -eq [VoyageMP.Crypto]::Sha256Hex($bytes))
    Check "save transfer completes, byte-identical (300 KB)" $same "receiver: $($rcv.Status), took $([int]$sw.Elapsed.TotalSeconds) s"
    $rcv.ConfirmInstalled()
    $ok = WaitFor { $m = $null; while ($hi.Q.TryDequeue([ref]$m)) { $snd.OnControl($m) }; $snd.Status -match 'installed' } 5
    Check "host is told the save was installed" $ok $snd.Status
    # a joining player who already has the save is not sent it again
    $haveRoot = Join-Path $tmp "havesaves"; $haveDir = Join-Path $haveRoot "76561190000000001"; New-Item -ItemType Directory -Force $haveDir | Out-Null
    Copy-Item $savePath (Join-Path $haveDir "76561190000000001_0.sav")
    $snd2 = New-Object VoyageMP.SaveSender -ArgumentList $h.R, $h.Log.Sink
    $rcvH = New-Object VoyageMP.SaveReceiver -ArgumentList $c.R, $haveRoot, $c.Log.Sink
    $snd2.Offer($slot)
    $ok = WaitFor { $m = $null; while ($ci.Q.TryDequeue([ref]$m)) { $rcvH.OnControl($m) }; while ($hi.Q.TryDequeue([ref]$m)) { $snd2.OnControl($m) }; $snd2.Tick(); $snd2.Status -match 'already has' } 15
    Check "matching save on the joining side is detected (no transfer)" $ok "$($snd2.Status) | $($rcvH.Status)"
    # the receiver hands the verified bytes over through Completed; test the install step on its own
    $userFolder = Join-Path $joinRoot "76561190000000002"
    $installed = [VoyageMP.Saves]::Install($userFolder, "3", $bytes)
    Check "save is installed under the joining player's own name and slot" ((Split-Path $installed -Leaf) -eq "76561190000000002_3.sav") (Split-Path $installed -Leaf)
    $rejected = $false; try { [VoyageMP.Saves]::Install($userFolder, "..\..\evil", $bytes) } catch { $rejected = $true }
    Check "slot outside 0-7 / path in slot rejected" $rejected
    $rejected = $false; try { [VoyageMP.Saves]::Install($userFolder, "4", [byte[]](1, 2, 3, 4, 5)) } catch { $rejected = $true }
    Check "data that is not a save (no GVAS) rejected" $rejected

    # forged offers are ignored
    $rcv2 = New-Object VoyageMP.SaveReceiver -ArgumentList $c.R, $joinRoot, $c.Log.Sink
    foreach ($bad in @("SAVE OFFER zz 100 0", ("SAVE OFFER " + ("a" * 64) + " 999999999999 0"), ("SAVE OFFER " + ("a" * 64) + " 100 9"), ("SAVE OFFER " + ("a" * 64) + " 100 ..\x"), ("SAVE OFFER " + ("a" * 64) + " 100"))) {
        $rcv2.OnControl($bad)
    }
    Check "forged save offers ignored (bad hash, too big, bad slot, missing field)" ($rcv2.OfferSha -eq $null)

    # a host with nothing to share tells the joining player (instead of leaving them waiting)
    $rcvN = New-Object VoyageMP.SaveReceiver -ArgumentList $c.R, $joinRoot, $c.Log.Sink
    Check "joining player is told to wait for the host's save" ($rcvN.Status -match 'Waiting for the host')
    $sndN = New-Object VoyageMP.SaveSender -ArgumentList $h.R, $h.Log.Sink
    $sndN.NoSave("unreadable", "could not share")
    $ok = WaitFor { $m = $null; while ($ci.Q.TryDequeue([ref]$m)) { $rcvN.OnControl($m) }; $sndN.Tick(); $rcvN.Status -match 'not sharing a save' } 10
    Check "host without a save: joining player is told why" $ok $rcvN.Status
    $rcvN.OnControl("SAVE OFFER " + ("b" * 64) + " 100 0"); $rcvN.OnControl("SAVE NONE nosave")
    Check "a stale 'no save' notice does not hide a real offer" ($rcvN.Status -match 'offering')

    # ---- 3) log scrubbing and log transfer
    $user = $env:USERNAME
    $sample = "player 76561198000000001 at 192.168.1.20 code ABCDE-FGHIJ-KLMNO-PQRST-UVWXY-Z path $env:USERPROFILE\x and $user mail a.b@example.com ipv6 fe80:0:0:0:200:f8ff:fe21:67cf"
    $s = [VoyageMP.Diagnostics]::Scrub($sample)
    Check "scrub removes SteamID, IP, code, user name, e-mail" (($s -notmatch '7656\d{13}') -and ($s -notmatch '192\.168') -and ($s -notmatch 'ABCDE-') -and ($s -notmatch [regex]::Escape($user)) -and ($s -notmatch '@example') -and ($s -notmatch 'fe80')) $s
    $zip = [VoyageMP.Diagnostics]::Collect("C:\nonexistent", "test", "line with 76561198000000001 and $user", "test")
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $z = [IO.Compression.ZipFile]::OpenRead($zip); $txt = ""; foreach ($e in $z.Entries) { $sr = New-Object IO.StreamReader($e.Open()); $txt += $sr.ReadToEnd(); $sr.Close() }; $z.Dispose()
    Check "collected log zip is scrubbed" (($txt -notmatch '7656\d{13}') -and ($txt -notmatch [regex]::Escape($user)))
    $ls = New-Object VoyageMP.LogSender -ArgumentList $c.R; $lr = New-Object VoyageMP.LogReceiver -ArgumentList $h.R
    $ls.Offer($zip); $saved = $false; $offered = $false
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt 30 -and -not $saved) {
        $m = $null
        while ($hi.Q.TryDequeue([ref]$m)) { $lr.OnControl($m) }
        while ($ci.Q.TryDequeue([ref]$m)) { $ls.OnControl($m) }
        if (-not $offered -and $lr.OfferSha) { $offered = $true; $lr.Accept() }
        $ls.Tick(); $lr.Tick()
        if ($lr.Status -match '^Logs received') { $saved = $true }
        Start-Sleep -Milliseconds 20
    }
    Check "logs are delivered to the host after accepting" $saved "host: $($lr.Status) | sender: $($ls.Status)"
    if ($saved) { $rf = Join-Path ([Environment]::GetFolderPath("MyDocuments")) ("VoyageMP\ReceivedLogs\" + ($lr.Status -replace '.*\\', '')); Check "received zip is byte-identical" ((Test-Path $rf) -and ((Get-FileHash $rf).Hash -eq (Get-FileHash $zip).Hash)); Remove-Item $rf -ErrorAction SilentlyContinue }
    Remove-Item $zip -ErrorAction SilentlyContinue
    $lr2 = New-Object VoyageMP.LogReceiver -ArgumentList $h.R
    $lr2.OnControl("LOGS OFFER " + ("b" * 64) + " 99999999999"); $lr2.OnControl("LOGS OFFER nothex 100")
    Check "forged log offers ignored (too big, bad hash)" ($lr2.OfferSha -eq $null)

    $h.R.Stop(); $c.R.Stop()
    Check "session state becomes stopped" ((Session $io "h") -match 'state=stopped' -and (Session $io "c") -match 'state=stopped')

    # ---- 4) wrong code: never connects
    $io2 = Join-Path $tmp "io2"; New-Item -ItemType Directory $io2 | Out-Null
    $h2 = NewRelay $true ([VoyageMP.Codes]::NewUdpCode()) 47812 $io2 "h"; $c2 = NewRelay $false ([VoyageMP.Codes]::NewUdpCode()) 47812 $io2 "c"
    $h2.R.Start(); $c2.R.Start(); WriteOut $io2 "c" (Packet "intruder")
    Start-Sleep 3
    Check "wrong code: host rejects everything and stays waiting" (($h2.R.Rejected -gt 0) -and ((ReadIn $io2 "h") -eq "") -and ((Session $io2 "h") -match 'state=waiting')) "rejected=$($h2.R.Rejected)"
    $h2.R.Stop(); $c2.R.Stop()

    # ---- 5) interop with the reference Python relay (both directions)
    foreach ($pyRole in "host", "client") {
        $io3 = Join-Path $tmp "io3$pyRole"; New-Item -ItemType Directory $io3 | Out-Null
        $code3 = [VoyageMP.Codes]::NewUdpCode()
        $port = if ($pyRole -eq "host") { 47813 } else { 47814 }
        $env:VMP_CODE = $code3
        $pyArgs = @("-I", "-u", $RelayPy, "--role", $pyRole, "--transport", "udp", "--io", $io3, "--io-name", "py")
        $pyArgs += $(if ($pyRole -eq "host") { @("--listen", "$port") } else { @("--connect", "127.0.0.1:$port") })
        $py = Start-Process python -ArgumentList $pyArgs -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $tmp "py$pyRole.log")
        Remove-Item Env:VMP_CODE
        Start-Sleep 2   # let Python start listening (relays only resend a game packet when it changes)
        $cs = NewRelay ($pyRole -ne "host") $code3 $port $io3 "cs"
        $cs.R.Start()
        WriteOut $io3 "py" (Packet "from-python"); WriteOut $io3 "cs" (Packet "from-csharp")
        $ok1 = WaitFor { (ReadIn $io3 "cs") -match 'S from-python' } 10
        $ok2 = WaitFor { (ReadIn $io3 "py") -match 'S from-csharp' } 10
        Check "interop: Python $pyRole <-> C# $(if ($pyRole -eq 'host') { 'client' } else { 'host' })" ($ok1 -and $ok2) "py->cs $ok1, cs->py $ok2"
        $cs.R.Stop(); Stop-Process -Id $py.Id -Force -ErrorAction SilentlyContinue
    }
}
finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ""
Write-Host $(if ($fails -eq 0) { "ALL PASSED" } else { "$fails FAILED" })
exit $(if ($fails) { 1 } else { 0 })
