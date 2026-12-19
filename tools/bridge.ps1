# Dev harness for The Last Caretaker test instances.
#
#   .\bridge.ps1 -Launch host [-World]   # start an ISOLATED instance (VOYAGE_ROLE=host); -World also loads save _0
#   .\bridge.ps1 -Role host -Code 'return pc():GetFullName()'
#
# Every launched instance uses -userdir=_ModDev\TestUser\<role>\ so its saves, config and logs never touch
# %LOCALAPPDATA%\Voyage\Saved (the real saves, which Steam Cloud syncs). After launch the script asks the game
# where it will save and KILLS the instance if that is outside TestUser. There is deliberately no opt-out.
param(
    [string]$Role = "solo",
    [string]$Code,
    [string]$CodeFile,
    [string]$Launch,
    [switch]$World,
    [switch]$ReleaseNames,   # don't set VOYAGE_ROLE: VoyageMP uses plain file names exactly like a player's install
    [string]$SaveSlot = "",       # default: slot _0 of the one Steam account folder in the test user's SaveGames
    [string]$ExtraArgs = "",
    [int]$Timeout = 20
)
$ErrorActionPreference = "Stop"
$Win64 = "D:\SteamLibrary\steamapps\common\Voyage\Voyage\Binaries\Win64"
$Io = Join-Path $Win64 "ue4ss\Mods\DevBridge\io"
$TestUserRoot = "D:\SteamLibrary\steamapps\common\Voyage\_ModDev\TestUser"

# Since game update 8.0 the game stops at a "Mods detected" message box (OK = continue, Cancel = quit) before its
# first frame. The harness presses OK, only on a box with exactly that title in the process it launched itself.
$script:DialogPid = 0
if (-not ('VmpModsDialog' -as [type])) {
    Add-Type @"
using System; using System.Text; using System.Runtime.InteropServices;
public static class VmpModsDialog {
  delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] static extern IntPtr GetDlgItem(IntPtr h, int id);
  [DllImport("user32.dll")] static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
  public static bool PressOk(uint pid) {
    bool pressed = false;
    EnumWindows((h, l) => {
      uint p; GetWindowThreadProcessId(h, out p);
      if (p != pid) return true;
      var c = new StringBuilder(64); GetClassName(h, c, 64);
      var t = new StringBuilder(64); GetWindowText(h, t, 64);
      if (c.ToString() != "#32770" || t.ToString() != "Mods detected") return true;
      IntPtr ok = GetDlgItem(h, 1000);
      if (ok != IntPtr.Zero) pressed = PostMessage(ok, 0x00F5, IntPtr.Zero, IntPtr.Zero);
      return false;
    }, IntPtr.Zero);
    return pressed;
  }
}
"@
}

function Send-Lua([string]$R, [string]$C, [int]$T) {
    $out = Join-Path $Io "out_$R.txt"
    $before = 0
    if (Test-Path $out) { $before = @(Get-Content $out).Count }
    $tmp = Join-Path $Io "in_$R.tmp"
    [IO.File]::WriteAllText($tmp, $C)
    Move-Item $tmp (Join-Path $Io "in_$R.lua") -Force
    $deadline = (Get-Date).AddSeconds($T)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 300
        if ($script:DialogPid -and [VmpModsDialog]::PressOk([uint32]$script:DialogPid)) { Write-Host "  pressed OK on the 'Mods detected' message"; $script:DialogPid = 0 }
        if (Test-Path $out) {
            $lines = @(Get-Content $out)
            if ($lines.Count -gt $before) {
                $new = $lines[$before..($lines.Count - 1)]
                if ($new | Where-Object { $_ -match '\] (=>|ok$|RUNTIME ERROR|COMPILE ERROR)' }) { return $new }
            }
        }
    }
    $msg = "TIMEOUT waiting for $R (input file still present: $(Test-Path (Join-Path $Io "in_$R.lua")))"
    if (Test-Path $out) { $lines = @(Get-Content $out); if ($lines.Count -gt $before) { return @($msg) + $lines[$before..($lines.Count - 1)] } }
    return @($msg)
}

function Wait-BridgeLoaded([string]$R, [int]$ProcId, [int]$T) {
    $out = Join-Path $Io "out_$R.txt"
    $startCount = 0
    if (Test-Path $out) { $startCount = @(Get-Content $out).Count }
    $deadline = (Get-Date).AddSeconds($T)
    while ((Get-Date) -lt $deadline) {
        if (-not (Get-Process -Id $ProcId -ErrorAction SilentlyContinue)) { throw "instance $R (pid $ProcId) exited during startup" }
        if (Test-Path $out) {
            $lines = @(Get-Content $out)
            if ($lines.Count -gt $startCount -and ($lines[$startCount..($lines.Count - 1)] -match "DevBridge loaded, role=$R")) { return }
        }
        Start-Sleep -Milliseconds 500
    }
    throw "DevBridge for $R did not load within $T s"
}

if ($Launch) {
    $userDir = Join-Path $TestUserRoot $Launch
    if (-not (Test-Path (Join-Path $userDir "Saved\SaveGames"))) {
        throw "Isolated user dir $userDir is not seeded (needs Saved\SaveGames). Refusing to launch."
    }
    if (-not $ReleaseNames) { $env:VOYAGE_ROLE = $Launch }
    $env:VOYAGE_DEVBRIDGE_ROLE = $Launch
    $env:VOYAGE_DEVBRIDGE = "1"   # DevBridge stays inert without this (dev harness only)
    # -nocef: since game update 6.0 the embedded browser's new helper (EpicWebHelper.exe) is blocked by Smart App
    # Control on this PC (untrusted signing root), and the game exits ~10 s after start when it can't launch it.
    $argList = "-windowed -ResX=1280 -ResY=720 -nosplash -nocef `"-userdir=$userDir\`" $ExtraArgs"
    $p = Start-Process -FilePath (Join-Path $Win64 "VoyageSteam-Win64-Shipping.exe") -ArgumentList $argList -WorkingDirectory $Win64 -PassThru
    Remove-Item Env:VOYAGE_ROLE, Env:VOYAGE_DEVBRIDGE, Env:VOYAGE_DEVBRIDGE_ROLE -ErrorAction SilentlyContinue
    "launched role=$Launch pid=$($p.Id)"
    "  args: $argList"

    # Isolation guard: ask the running game where it saves; kill it if that is not inside TestUser.
    Wait-BridgeLoaded $Launch $p.Id 90
    $script:DialogPid = $p.Id
    Start-Sleep -Seconds 2
    $check = Send-Lua $Launch @'
local saved = ksl():GetProjectSavedDirectory():ToString()
local root = StaticFindObject("/Script/Voyage.Default__VoyageSaveGame"):GetSaveGameRootDirectory():ToString()
return "SAVED=" .. saved .. "|ROOT=" .. root
'@ 120   # the first start after a game update can be busy for a while (shader compilation)
    $line = ($check | Where-Object { $_ -match 'SAVED=' } | Select-Object -First 1)
    $ok = $false
    if ($line -match 'SAVED=(.*)\|ROOT=(.*)$') {
        $saved = [IO.Path]::GetFullPath(($Matches[1] -replace '/', '\'))
        $root = $Matches[2] -replace '/', '\'
        "  game Saved dir : $saved"
        "  save root      : $root"
        if (-not [IO.Path]::IsPathRooted($root)) { $root = Join-Path $Win64 $root }
        $root = [IO.Path]::GetFullPath($root)
        $ok = $saved.StartsWith($TestUserRoot, [StringComparison]::OrdinalIgnoreCase) -and
              $root.StartsWith($TestUserRoot, [StringComparison]::OrdinalIgnoreCase)
    }
    $script:DialogPid = 0
    if (-not $ok) {
        Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
        throw "ISOLATION CHECK FAILED for $Launch - instance killed. Bridge said: $($check -join ' / ')"
    }
    "  isolation check: OK"

    if ($World -and -not $SaveSlot) {
        # (the account folder is named after the SteamID; it is read here so it never has to be written in this file)
        $acct = @(Get-ChildItem (Join-Path $userDir "Saved\SaveGames") -Directory | Where-Object Name -match '^\d{17}$')
        if ($acct.Count -ne 1) { throw "expected one Steam account folder in $userDir\Saved\SaveGames, found $($acct.Count); pass -SaveSlot" }
        $SaveSlot = "$($acct[0].Name)/$($acct[0].Name)_0"
    }    if ($World) {
        $r = Send-Lua $Launch @"
local cdo = StaticFindObject("/Script/Voyage.Default__VoyageSaveGame")
local sg = cdo:LoadSaveGame("$SaveSlot", 0)
if not sg or not sg:IsValid() then return "LOAD FAILED" end
gi():TravelToWorldWithSaveGame(gi().WorldMap:ToString(), sg, "$SaveSlot", { InternalId = 0 })
return "travel"
"@ 30
        $r
        $deadline = (Get-Date).AddSeconds(120)
        do {
            Start-Sleep -Seconds 5
            $w = Send-Lua $Launch 'local w = world() return (w and w:IsValid()) and w:GetFullName() or "none"' 15
        } until (($w -join ' ') -match 'VoyageWorld2' -or (Get-Date) -gt $deadline)
        "  world: " + (($w | Where-Object { $_ -match '=>' }) -join ' ')
    }
    return
}

if ($CodeFile) { $Code = Get-Content $CodeFile -Raw }
Send-Lua $Role $Code $Timeout
