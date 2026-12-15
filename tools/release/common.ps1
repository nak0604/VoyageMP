# Release signing: key file handling. Dot-sourced by the other scripts here.
#   key file: "VMPKEY1" | salt(16) | iv(16) | AES-256-CBC(private key XML) | HMAC-SHA256 of everything before it
#   keys:     PBKDF2-SHA256, 600000 rounds, over the passphrase -> 32 bytes AES + 32 bytes HMAC
$KeyMagic = [Text.Encoding]::ASCII.GetBytes("VMPKEY1")
function Get-PassBytes([Security.SecureString]$s) {
    $p = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)
    try { return ,[Text.Encoding]::UTF8.GetBytes([Runtime.InteropServices.Marshal]::PtrToStringBSTR($p)) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($p) }
}
function Get-WrapKeys([Security.SecureString]$pass, [byte[]]$salt) {
    $d = New-Object Security.Cryptography.Rfc2898DeriveBytes -ArgumentList (Get-PassBytes $pass), $salt, 600000, ([Security.Cryptography.HashAlgorithmName]::SHA256)
    try { return @{ Aes = [byte[]]$d.GetBytes(32); Mac = [byte[]]$d.GetBytes(32) } } finally { $d.Dispose() }
}
function Protect-Key([string]$xml, [Security.SecureString]$pass) {
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $salt = New-Object byte[] 16; $iv = New-Object byte[] 16; $rng.GetBytes($salt); $rng.GetBytes($iv)
    $k = Get-WrapKeys $pass $salt
    $aes = [Security.Cryptography.Aes]::Create(); $aes.Key = $k.Aes; $aes.IV = $iv
    $plain = [Text.Encoding]::UTF8.GetBytes($xml)
    $ct = $aes.CreateEncryptor().TransformFinalBlock($plain, 0, $plain.Length)
    $body = [byte[]]($KeyMagic + $salt + $iv + $ct)
    $h = New-Object Security.Cryptography.HMACSHA256 -ArgumentList (,$k.Mac)
    return ,[byte[]]($body + $h.ComputeHash($body))
}
function Unprotect-Key([byte[]]$file, [Security.SecureString]$pass) {
    if ($file.Length -lt 100 -or [Text.Encoding]::ASCII.GetString($file, 0, 7) -ne "VMPKEY1") { throw "That is not a VoyageMP release key file." }
    $k = Get-WrapKeys $pass ([byte[]]$file[7..22])
    $body = [byte[]]$file[0..($file.Length - 33)]; $tag = [byte[]]$file[($file.Length - 32)..($file.Length - 1)]
    $h = New-Object Security.Cryptography.HMACSHA256 -ArgumentList (,$k.Mac)
    if (@(Compare-Object $h.ComputeHash($body) $tag -SyncWindow 0).Count -ne 0) { throw "Wrong passphrase (or the key file is damaged)." }
    $aes = [Security.Cryptography.Aes]::Create(); $aes.Key = $k.Aes; $aes.IV = [byte[]]$file[23..38]
    $ct = [byte[]]$body[39..($body.Length - 1)]
    return [Text.Encoding]::UTF8.GetString($aes.CreateDecryptor().TransformFinalBlock($ct, 0, $ct.Length))
}
function New-SigningKey {
    $rsa = New-Object Security.Cryptography.RSACryptoServiceProvider 3072
    $rsa.PersistKeyInCsp = $false
    try { return @{ Private = $rsa.ToXmlString($true); Public = $rsa.ToXmlString($false) } } finally { $rsa.Dispose() }
}
function Get-Signature([string]$privateXml, [byte[]]$data) {
    $rsa = New-Object Security.Cryptography.RSACryptoServiceProvider; $rsa.PersistKeyInCsp = $false
    try { $rsa.FromXmlString($privateXml); return [Convert]::ToBase64String($rsa.SignData($data, "SHA256")) } finally { $rsa.Dispose() }
}
function Get-ManifestBytes([string]$version, [string]$zip, [string[]]$notes) {
    $lines = @("VoyageMP update 1", "version=$version", "file=VoyageMP-$version.zip", "size=$((Get-Item $zip).Length)", "sha256=$((Get-FileHash $zip -Algorithm SHA256).Hash.ToLower())")
    foreach ($n in $notes) { if ($n) { $lines += "note=" + ($n -replace '[\r\n]+', ' ') } }
    return ,[Text.Encoding]::UTF8.GetBytes(($lines -join "`n") + "`n")
}
$DefaultKeyFile = Join-Path $env:USERPROFILE "VoyageMP-ReleaseKey\release-key.vmpkey"