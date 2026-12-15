# DEV ONLY: feed hostile packets straight into a running instance's VoyageMP inbox, simulating a
# malicious peer that knows the session code. Each packet is held for -Hold seconds.
#   .\attack_inbox.ps1 -Role host -SwitchIdHex 260cbb40
param([string]$Role = "host", [string]$SwitchIdHex, [double]$Hold = 1.5)
$io = "D:\SteamLibrary\steamapps\common\Voyage\Voyage\Binaries\Win64\ue4ss\Mods\VoyageMP\io"
$in = Join-Path $io "${Role}_in.txt"
function Send-Packet([string]$name, [string]$body) {
    $tmp = "$in.tmp"
    [IO.File]::WriteAllText($tmp, $body)
    Move-Item $tmp $in -Force
    Start-Sleep -Seconds $Hold
    $s = (Get-Content (Join-Path $io "${Role}_status.txt")) -join " | "
    "{0,-34} => {1}" -f $name, $s
}
$seq = 5000
function P($x = "695400.00", $y = "-21150.00", $z = "2380.00", $yaw = "10.00") { $script:seq++; "P $script:seq $x $y $z $yaw" }
$anim = "A 100.000 0.000 0.000 0.000 0.000 0.000 0.000 257"

Send-Packet "1 baseline valid packet"        ("{0}`n{1}`nEND`n" -f (P), $anim)
Send-Packet "2 NaN/inf position"             ("{0}`nEND`n" -f (P "nan" "inf" "-inf"))
Send-Packet "3 huge position 1e300"          ("{0}`nEND`n" -f (P "1e300"))
Send-Packet "4 NaN anim values"              ("{0}`nA nan inf 0 0 0 0 0 99999999`nEND`n" -f (P))
Send-Packet "5 forbidden asset paths"        ("{0}`nL /Game/Maps/VoyageWorld2.VoyageWorld2|/Engine/EngineMeshes/Sphere.Sphere|/Game/Characters/../Maps/X.X`nEND`n" -f (P))
Send-Packet "6 allowed folder, wrong class"  ("{0}`nL /Game/Characters/Mannequins/Animations/ABP_Manny_New.ABP_Manny_New`nEND`n" -f (P))
$bad = @(
    "S ffffffffffffffff 1 W nan 0",
    "S 1 1 W 1e9 0",
    "S 1 1 D 9 0 -",
    "S 1 1 D 4 0 7.5",
    "S 1 1 X 0 0",
    "S 0 1 W 0.00 0",
    "S zz 1 W 0.00 0",
    "S 123456789012345678 1 W 0.00 0"
) -join "`n"
Send-Packet "7 malformed world lines"        ("{0}`n{1}`nEND`n" -f (P), $bad)
$flood = (1..3000 | ForEach-Object { "S {0:x} 1 W 0.50 0" -f (100000 + $_) }) -join "`n"
Send-Packet "8 flood 3000 world lines"       ("{0}`n{1}`nEND`n" -f (P), $flood)
Send-Packet "9 oversized 20 KB packet"       ("{0}`nL {1}`nEND`n" -f (P), ("x" * 20000))
if ($SwitchIdHex) {
    Send-Packet "10 VALID switch off (must apply)" ("{0}`nS {1} 900 W 0.00 0`nEND`n" -f (P), $SwitchIdHex)
    Send-Packet "11 same version again (ignored)"  ("{0}`nS {1} 900 W 1.00 0`nEND`n" -f (P), $SwitchIdHex)
}
