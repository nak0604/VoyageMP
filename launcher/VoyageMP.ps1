# VoyageMP launcher. Uses only what ships with Windows (PowerShell 5.1 + .NET Framework 4): the C# next to this
# script is compiled in memory at start, so there is no unsigned program for Windows to block.
#   (no arguments)                 open the launcher window
#   -Relay -Role host|client ...   headless relay (used by the developer test harness)
#   -SelfTest                      check the Steam setup (signature, relay-only mode, relay network) and exit
#   -AfterUpdate                   open the window and install the version that was just downloaded
#   -NewCode                       print a new direct-UDP session code (developer tests)
param(
    [switch]$Relay, [switch]$SelfTest, [switch]$NewCode, [switch]$AfterUpdate,
    [ValidateSet("host", "client")][string]$Role = "host",
    [ValidateSet("steam", "udp")][string]$Transport = "steam",
    [int]$Listen = 0, [string]$Connect = "", [string]$GameDir = "", [string]$IoDir = "",
    [ValidatePattern('^[a-z0-9_]{0,16}$')][string]$IoName = ""
)
$ErrorActionPreference = "Stop"
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$windowed = -not $Relay -and -not $SelfTest -and -not $NewCode
try {
    $sources = (Get-ChildItem $here -Filter "VoyageMP.*.cs").FullName
    if (-not $sources) { throw "The launcher's VoyageMP.*.cs files are missing from $here. Extract the whole zip again." }
    Add-Type -Path $sources -ReferencedAssemblies System.Windows.Forms, System.Drawing, System.Core, System.IO.Compression, System.IO.Compression.FileSystem

    if ($NewCode) { [VoyageMP.Codes]::NewUdpCode(); return }

    if ($windowed) {
        [System.Windows.Forms.Application]::EnableVisualStyles()
        [System.Windows.Forms.Application]::Run((New-Object VoyageMP.LauncherForm -ArgumentList (Split-Path -Parent $here), ([bool]$AfterUpdate)))
        return
    }
} catch {
    if (-not $windowed) { throw }
    # The window runs hidden, so a failure would otherwise just flash and vanish: say what went wrong, and keep a
    # copy (local only, never sent) next to the launcher's other logs.
    $msg = "VoyageMP could not start.`r`n`r`n" + $_.Exception.Message
    try {
        $dir = Join-Path ([Environment]::GetFolderPath("MyDocuments")) "VoyageMP\Logs"
        New-Item -ItemType Directory -Force $dir | Out-Null
        Set-Content (Join-Path $dir "launcher-crash.txt") ((Get-Date -Format s) + "`r`n" + ($_ | Out-String)) -Encoding UTF8
        $msg += "`r`n`r`nDetails were saved to Documents\VoyageMP\Logs\launcher-crash.txt"
    } catch {}
    Add-Type -AssemblyName System.Windows.Forms
    [void][System.Windows.Forms.MessageBox]::Show($msg, "VoyageMP", "OK", "Error")
    exit 1
}

# ---- headless relay
if (-not $GameDir) { $GameDir = [VoyageMP.Game]::Find() }
$o = New-Object VoyageMP.RelayOptions
$o.Host = ($Role -eq "host")
$o.Steam = ($Transport -eq "steam")
$o.ListenPort = $Listen
$o.Connect = $Connect
$o.GameDir = $GameDir
$o.IoDir = $(if ($IoDir) { $IoDir } else { [VoyageMP.Game]::IoDir($GameDir) })
$o.IoName = $IoName
$o.SelfTestOnly = [bool]$SelfTest
$o.Code = $env:VMP_CODE
$generated = -not $o.Code   # a code handed in (tests) is never printed
Remove-Item Env:VMP_CODE -ErrorAction SilentlyContinue
if (-not $o.Steam -and (($o.Host -and $Listen -le 0) -or (-not $o.Host -and -not $Connect))) { Write-Host "udp: host needs -Listen PORT, client needs -Connect HOST:PORT"; exit 2 }
if (-not $o.Host -and -not $o.Code -and -not $SelfTest) {
    $sec = Read-Host -AsSecureString "Session code from the host"
    $o.Code = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
}
# Bind .NET's console writer to the real stdout NOW: the Steam transport points the process's stdout at NUL
# before loading steam_api64.dll (which prints the user's SteamID), and .NET would otherwise pick up NUL later.
[Console]::Out.Write("")
$log = New-Object VoyageMP.QueueLog
$r = New-Object VoyageMP.Relay -ArgumentList $o, $log.Sink
function Drain { $m = $null; while ($log.Q.TryDequeue([ref]$m)) { [Console]::Out.WriteLine($m) }; [Console]::Out.Flush() }
try { $r.Prepare() } catch { Drain; [Console]::Out.WriteLine("[relay] " + $_.Exception.InnerException.Message + $_.Exception.Message); exit 3 }
Drain
if ($SelfTest) { exit 0 }
if ($r.Code -and $generated) {
    [Console]::Out.WriteLine("=" * 64); [Console]::Out.WriteLine("  Session code: " + $r.Code); [Console]::Out.WriteLine("=" * 64)
}
$r.Start()
try {
    while ($r.State -ne "failed" -and $r.State -ne "stopped") { Drain; Start-Sleep -Milliseconds 100 }
} finally { $r.Stop(); Drain }
