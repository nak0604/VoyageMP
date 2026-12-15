# Signs a built release. Run it yourself: it asks for your passphrase.
#   .\sign_release.ps1 -Version 0.14.0 -Notes "First change", "Second change"
param([Parameter(Mandatory = $true)][ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version, [string[]]$Notes = @())
$ErrorActionPreference = "Stop"
. "$PSScriptRoot\common.ps1"
$root = Split-Path (Split-Path $PSScriptRoot)
$zip = "$root\dist\VoyageMP-$Version.zip"
if (-not (Test-Path $zip)) { throw "Not built yet: $zip" }
if (-not (Test-Path $DefaultKeyFile)) { throw "No release key on this PC. Run setup_updates.ps1 first." }
Add-Type -AssemblyName System.IO.Compression.FileSystem
$a = [IO.Compression.ZipFile]::OpenRead($zip)
$e = $a.Entries | Where-Object { $_.FullName -replace '\\', '/' -eq "VoyageMP-$Version/launcher/VoyageMP.UpdateConfig.cs" }
if (-not $e) { $a.Dispose(); throw "The zip has no update settings." }
$r = New-Object IO.StreamReader $e.Open(); $cfg = $r.ReadToEnd(); $r.Close(); $a.Dispose()
$xml = Unprotect-Key ([IO.File]::ReadAllBytes($DefaultKeyFile)) (Read-Host -AsSecureString "Release key passphrase")
$rsa = New-Object Security.Cryptography.RSACryptoServiceProvider; $rsa.PersistKeyInCsp = $false; $rsa.FromXmlString($xml); $pub = $rsa.ToXmlString($false); $rsa.Dispose()
if (-not $cfg.Contains("`"$pub`"")) { throw "That zip was built for a different key: players who install it could not get later updates. Run setup_updates.ps1, then build it again." }
$out = "$root\dist\release-$Version"
New-Item -ItemType Directory -Force $out | Out-Null
$m = Get-ManifestBytes $Version $zip $Notes
[IO.File]::WriteAllBytes("$out\VoyageMP-update.txt", $m)
[IO.File]::WriteAllText("$out\VoyageMP-update.sig", (Get-Signature $xml $m))
Copy-Item $zip $out -Force
Write-Host "Signed. Upload these three files to the GitHub release v${Version}:"
Get-ChildItem $out | ForEach-Object { Write-Host "  $($_.FullName)" }