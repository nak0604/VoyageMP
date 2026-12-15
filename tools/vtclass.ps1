# Map vtable slot RVAs (from xrefs.py "ptr in .rdata at rva X") to the UClass whose CDO uses that vtable.
# Requires a fresh UE4SS_ObjectDump.txt taken from the same running process.
# Usage: .\vtclass.ps1 -ProcId 1234 -Slots 0x9b6a258,0x9b698f8
param([int]$ProcId, [long[]]$Slots)
Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class VtMem {
  [DllImport("kernel32.dll")] public static extern IntPtr OpenProcess(int a, bool b, int pid);
  [DllImport("kernel32.dll")] public static extern bool ReadProcessMemory(IntPtr h, IntPtr addr, byte[] buf, int size, out IntPtr read);
  public static long ReadQ(IntPtr h, long addr) { var b = new byte[8]; IntPtr r; if (!ReadProcessMemory(h, (IntPtr)addr, b, 8, out r)) return 0; return BitConverter.ToInt64(b, 0); }
}
'@ -ErrorAction SilentlyContinue
$proc = Get-Process -Id $ProcId
$base = [int64]$proc.MainModule.BaseAddress
$h = [VtMem]::OpenProcess(0x10, $false, $ProcId)
$rx = [regex]'^\[([0-9A-F]+)\] \S+ (/Script/[^\s]+\.Default__\w+) '
$vts = @{}
foreach ($line in [IO.File]::ReadLines("D:\SteamLibrary\steamapps\common\Voyage\Voyage\Binaries\Win64\ue4ss\UE4SS_ObjectDump.txt")) {
    $m = $rx.Match($line)
    if ($m.Success) {
        $vt = [VtMem]::ReadQ($h, [Convert]::ToInt64($m.Groups[1].Value, 16)) - $base
        if ($vt -gt 0) { $vts[$m.Groups[2].Value] = $vt }
    }
}
"CDOs read: $($vts.Count)"
foreach ($s in $Slots) {
    $c = $vts.GetEnumerator() | Where-Object { $_.Value -le $s -and ($s - $_.Value) -lt 0x2000 } | Sort-Object { $s - $_.Value } | Select-Object -First 2
    if (-not $c) { "slot 0x{0:x} -> (no UObject vtable; likely a tick-function/struct vtable)" -f $s }
    foreach ($e in $c) { "slot 0x{0:x} -> {1} index {2}" -f $s, $e.Key, (($s - $e.Value) / 8) }
}
