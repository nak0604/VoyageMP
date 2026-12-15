# Cross-checks the launcher's C# crypto against the reference Python relay (relay.py), byte for byte, and
# repeats the Python relay's own security checks against the C# implementation.
# Usage: powershell -NoProfile -File test_launcher_crypto.ps1   (needs Python only on the dev machine)
$ErrorActionPreference = "Stop"
$Root = "D:\SteamLibrary\steamapps\common\Voyage"
$L = "$Root\_ModDev\launcher"
$RelayPy = "$Root\_ModDev\reference\relay.py"
if (-not (Test-Path $RelayPy)) { $RelayPy = "$Root\Voyage\Binaries\Win64\ue4ss\Mods\VoyageMP\relay\relay.py" }
$Helper = Join-Path $PSScriptRoot "cross_crypto.py"
Add-Type -Path (Get-ChildItem $L -Filter "VoyageMP.*.cs").FullName -ReferencedAssemblies System.Windows.Forms, System.Drawing, System.Core, System.IO.Compression, System.IO.Compression.FileSystem

$fails = 0
function Check([string]$name, [bool]$ok) { Write-Host ("{0} {1}" -f $(if ($ok) { "PASS" } else { "FAIL" }), $name); if (-not $ok) { $script:fails++ } }
function Py { & python -I $Helper $RelayPy @args }
function Hex([byte[]]$b) { [VoyageMP.Crypto]::Hex($b) }
function FromHex([string]$h) { $b = New-Object byte[] ($h.Length / 2); for ($i = 0; $i -lt $b.Length; $i++) { $b[$i] = [Convert]::ToByte($h.Substring($i * 2, 2), 16) }; return ,$b }
function CsChannel([string]$code) {
    $clean = ($code -replace '[^A-Za-z0-9]', '')
    if ($clean.Length -eq 39) { $sid = [uint64]0; $sec = $null; [VoyageMP.Codes]::ParseSteamCode($code, [ref]$sid, [ref]$sec); return New-Object VoyageMP.Channel -ArgumentList $sec, ([VoyageMP.Crypto]::BE64($sid)) }
    return New-Object VoyageMP.Channel -ArgumentList ([VoyageMP.Codes]::ParseUdpCode($code)), $null
}
$msg = [Text.Encoding]::ASCII.GetBytes("P 1 1.00 2.00 3.00 4.00`nEND`n")

# ---- HKDF against the reference
$h1 = Py hkdf "0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b" "000102030405060708090a0b0c" "f0f1f2f3f4f5f6f7f8f9" 42
$h2 = Hex ([VoyageMP.Crypto]::Hkdf((FromHex "0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b"), (FromHex "000102030405060708090a0b0c"), (FromHex "f0f1f2f3f4f5f6f7f8f9"), 42))
Check "HKDF matches the reference" ($h1 -eq $h2)
Check "HKDF matches RFC 5869 test case 1" ($h2 -eq "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")

# ---- session codes both ways
$codes = (Py newcodes) -split ' '
$udpCode = $codes[0]; $steamCode = $codes[1]
$p = (Py parse $udpCode) -split ' '
Check "Python UDP code parses identically in C#" ((Hex ([VoyageMP.Codes]::ParseUdpCode($udpCode))) -eq $p[1])
$sid = [uint64]0; $sec = $null; [VoyageMP.Codes]::ParseSteamCode($steamCode, [ref]$sid, [ref]$sec)
$p = (Py parse $steamCode) -split ' '
Check "Python Steam code parses identically in C# (SteamID + secret)" (("$sid" -eq $p[0]) -and ((Hex $sec) -eq $p[1]))
$csUdp = [VoyageMP.Codes]::NewUdpCode(); $csSteam = [VoyageMP.Codes]::NewSteamCode([uint64]76561190000000001)
Check "C# UDP code format (26 chars + dashes)" (($csUdp -replace '-', '').Length -eq 26)
Check "C# Steam code format (39 chars + dashes)" (($csSteam -replace '-', '').Length -eq 39)
$p = (Py parse $csUdp) -split ' '
Check "C# UDP code parses identically in Python" ((Hex ([VoyageMP.Codes]::ParseUdpCode($csUdp))) -eq $p[1])
$p = (Py parse $csSteam) -split ' '
[VoyageMP.Codes]::ParseSteamCode($csSteam, [ref]$sid, [ref]$sec)
Check "C# Steam code parses identically in Python" (("$sid" -eq $p[0]) -and ((Hex $sec) -eq $p[1]))
Check "lowercase/spaces accepted" ((Hex ([VoyageMP.Codes]::ParseUdpCode($csUdp.ToLower().Replace('-', ' ')))) -eq (Hex ([VoyageMP.Codes]::ParseUdpCode($csUdp))))
foreach ($bad in @("", "ABC", $csSteam.Substring(0, $csSteam.Length - 3), ($csSteam + "AAAA"), $csUdp)) {
    $rejected = $false; try { [VoyageMP.Codes]::ParseSteamCode($bad, [ref]$sid, [ref]$sec) } catch { $rejected = $true }
    Check "bad Steam code rejected (len $($bad.Length))" $rejected
}
$rejected = $false; try { [VoyageMP.Codes]::ParseUdpCode("01189-ABCDE-FGHIJ-KLMNO-PQRST-U") } catch { $rejected = $true }
Check "code with characters outside base32 rejected" $rejected

# ---- packets across implementations, both code types, both directions
foreach ($code in @($udpCode, $steamCode)) {
    $kind = if (($code -replace '[^A-Za-z0-9]', '').Length -eq 39) { "Steam" } else { "UDP" }
    foreach ($dir in 1, 2) {
        $pyPkt = Py seal $code $dir (Hex $msg)
        $cs = CsChannel $code
        $pt = $cs.Open([byte]$dir, (FromHex $pyPkt))
        Check "$kind dir $dir : Python-sealed packet opens in C#" ($pt -ne $null -and (Hex $pt) -eq (Hex $msg))
        Check "$kind dir $dir : replayed packet rejected by C#" ($cs.Open([byte]$dir, (FromHex $pyPkt)) -eq $null)
        $csPkt = Hex ((CsChannel $code).Seal([byte]$dir, $msg))
        $res = Py open $code $dir $csPkt $csPkt
        Check "$kind dir $dir : C#-sealed packet opens in Python" ($res[0] -eq (Hex $msg))
        Check "$kind dir $dir : Python rejects the C# replay" ($res[1] -eq "NONE")
    }
}

# ---- the reference relay's own security checks, against C#
$host_ = CsChannel $udpCode; $client = CsChannel $udpCode
$pkt = $client.Seal(1, $msg)
Check "ciphertext does not contain plaintext" (-not ((Hex $pkt).Contains((Hex $msg).Substring(0, 20))))
Check "roundtrip c2h" ((Hex $host_.Open(1, $pkt)) -eq (Hex $msg))
$pkt2 = $client.Seal(1, $msg)
foreach ($t in @(@{n = "ciphertext"; i = 15}, @{n = "tag"; i = $pkt2.Length - 1}, @{n = "counter"; i = 6})) {
    $tam = [byte[]]$pkt2.Clone(); $tam[$t.i] = $tam[$t.i] -bxor 1
    Check "tampered $($t.n) rejected" ($host_.Open(1, $tam) -eq $null)
}
Check "untampered fresh packet still accepted" ((Hex $host_.Open(1, $pkt2)) -eq (Hex $msg))
$h2c = $host_.Seal(2, $msg)
Check "own-direction reflection rejected" ($host_.Open(1, $h2c) -eq $null)
Check "h2c accepted by client" ((Hex $client.Open(2, $h2c)) -eq (Hex $msg))
$other = CsChannel ([VoyageMP.Codes]::NewUdpCode())
Check "wrong code rejected" ($host_.Open(1, $other.Seal(1, $msg)) -eq $null)
$big = New-Object byte[] 5005; [Text.Encoding]::ASCII.GetBytes("VMP2").CopyTo($big, 0); $big[4] = 1
Check "oversized datagram rejected" ($host_.Open(1, $big) -eq $null)
Check "truncated datagram rejected" ($host_.Open(1, [byte[]]$pkt2[0..9]) -eq $null)
$rnd = New-Object Random 7; $okNoThrow = $true
for ($n = 0; $n -lt 300; $n++) { $g = New-Object byte[] $n; $rnd.NextBytes($g); try { $null = (CsChannel $udpCode).Open(1, $g) } catch { $okNoThrow = $false } }
Check "random garbage never throws" $okNoThrow
$a = $client.Seal(1, $msg); $b = $client.Seal(1, $msg)
Check "identical plaintexts encrypt differently" ((Hex $a).Substring(26) -ne (Hex $b).Substring(26))
[VoyageMP.Codes]::ParseSteamCode($csSteam, [ref]$sid, [ref]$sec)
$h = New-Object VoyageMP.Channel -ArgumentList $sec, ([VoyageMP.Crypto]::BE64($sid))
$x = New-Object VoyageMP.Channel -ArgumentList $sec, ([VoyageMP.Crypto]::BE64($sid + 1))
Check "key bound to host SteamID" ($h.Open(1, $x.Seal(1, $msg)) -eq $null)

Write-Host ""
Write-Host $(if ($fails -eq 0) { "ALL PASSED" } else { "$fails FAILED" })
exit $(if ($fails) { 1 } else { 0 })
