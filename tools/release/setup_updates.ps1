# One time: makes the key that signs VoyageMP updates, and builds its public half into the launcher.
#   .\setup_updates.ps1 -Repo yourname/VoyageMP
# Run it yourself: it asks for a passphrase that nobody else should know. The key never leaves this PC.
param([Parameter(Mandatory = $true)][ValidatePattern('^[A-Za-z0-9-]{1,39}/[A-Za-z0-9._-]{1,100}$')][string]$Repo)
$ErrorActionPreference = "Stop"
. "$PSScriptRoot\common.ps1"
$cfg = Join-Path (Split-Path (Split-Path $PSScriptRoot)) "launcher\VoyageMP.UpdateConfig.cs"
if (Test-Path $DefaultKeyFile) {
    Write-Host "You already have a release key: $DefaultKeyFile"
    $xml = Unprotect-Key ([IO.File]::ReadAllBytes($DefaultKeyFile)) (Read-Host -AsSecureString "Its passphrase")
} else {
    Write-Host "This makes your release key. Pick a passphrase of 16 or more characters (four or five random words works well)."
    $p1 = Read-Host -AsSecureString "New passphrase"
    if ($p1.Length -lt 16) { throw "Too short: use at least 16 characters." }
    $p2 = Read-Host -AsSecureString "Same passphrase again"
    if (@(Compare-Object (Get-PassBytes $p1) (Get-PassBytes $p2) -SyncWindow 0).Count -ne 0) { throw "Those don't match. Nothing was made." }
    $k = New-SigningKey
    $bytes = Protect-Key $k.Private $p1
    if ((Unprotect-Key $bytes $p2) -ne $k.Private) { throw "The key could not be read back. Nothing was made." }
    New-Item -ItemType Directory -Force (Split-Path $DefaultKeyFile) | Out-Null
    $fs = New-Object IO.FileStream $DefaultKeyFile, 'CreateNew'; $fs.Write($bytes, 0, $bytes.Length); $fs.Close()
    $xml = $k.Private
}
$rsa = New-Object Security.Cryptography.RSACryptoServiceProvider; $rsa.PersistKeyInCsp = $false; $rsa.FromXmlString($xml); $pub = $rsa.ToXmlString($false); $rsa.Dispose()
$t = [IO.File]::ReadAllText($cfg)
$t = $t -replace 'Repo = "[^"]*"', "Repo = `"$Repo`"" -replace 'PublicKey = "[^"]*"', "PublicKey = `"$pub`""
[IO.File]::WriteAllText($cfg, $t)
Write-Host ""
Write-Host "Done. Updates will come from github.com/$Repo and must be signed with:"
Write-Host "  $DefaultKeyFile"
Write-Host "Now copy that file to a USB stick or another safe place, and keep the passphrase somewhere separate (a password manager)."
Write-Host "Never put the key file on GitHub or send it to anyone."