# Idle soak: with nobody doing anything for 2 minutes, nothing may be synced and nothing may be rejected.
# Catches false pickups/drops from the environment (ocean trash despawning, physics) and protocol noise.
function Counters([string]$role) {
    $s = Status $role
    $c = @{}
    foreach ($k in 'drops', 'pickups', 'rejected', 'errors', 'remoteRemovals', 'remoteDrops') {
        if ($s -match "items [^\n]*\b$k=(\d+)") { $c[$k] = [int]$Matches[1] }
    }
    if ($s -match "world [^\n]*localChanges=(\d+)") { $c['worldChanges'] = [int]$Matches[1] }
    if ($s -match "world [^\n]*\brejected=(\d+)") { $c['worldRejected'] = [int]$Matches[1] }
    return $c
}
Start-Sleep 5
$h0 = Counters 'host'; $c0 = Counters 'client'
Start-Sleep 120
$h1 = Counters 'host'; $c1 = Counters 'client'
$diff = @()
foreach ($side in @(@('host', $h0, $h1), @('client', $c0, $c1))) {
    foreach ($k in $side[1].Keys) {
        if ($side[2][$k] -ne $side[1][$k]) { $diff += "$($side[0]).$k $($side[1][$k])->$($side[2][$k])" }
    }
}
Record "idle-soak-2min-no-sync-noise" ($diff.Count -eq 0) $(if ($diff) { $diff -join ', ' } else { "no counters changed on either side" })
