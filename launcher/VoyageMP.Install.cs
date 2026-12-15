// VoyageMP launcher - finding the game and installing/removing VoyageMP (and, if needed, the bundled UE4SS).
// The release carries a "payload" folder laid out like the game's Voyage\Binaries\Win64 folder, plus
// payload.sha256 listing every payload file with its SHA-256. Install verifies every file before copying.
//   * No UE4SS in the game yet: the bundled UE4SS is installed with VoyageMP's locked-down settings (debug
//     console/GUI and hot reload off) and only VoyageMP enabled.
//   * UE4SS already installed (the player uses other mods): only the VoyageMP mod folder is added and enabled
//     in mods.txt; the player's UE4SS, its settings and their other mods are left alone.
// An install record (VoyageMP\install-record.txt) lists exactly what was placed, so Uninstall removes only that.
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using Microsoft.Win32;

namespace VoyageMP
{
    public static class Game
    {
        public const string AppId = "1783560";
        public const string ExeRel = @"Voyage\Binaries\Win64\VoyageSteam-Win64-Shipping.exe";

        public static string Win64(string gameDir) { return Path.Combine(gameDir, "Voyage", "Binaries", "Win64"); }
        public static string ModDir(string gameDir) { return Path.Combine(Win64(gameDir), "ue4ss", "Mods", "VoyageMP"); }
        public static string IoDir(string gameDir) { return Path.Combine(ModDir(gameDir), "io"); }

        public static bool LooksLikeGame(string dir)
        {
            return !string.IsNullOrEmpty(dir) && File.Exists(Path.Combine(dir, ExeRel));
        }

        // The game's folder from Steam's library list, or null.
        public static string Find()
        {
            var libs = new List<string>();
            try
            {
                using (var k = Registry.CurrentUser.OpenSubKey(@"Software\Valve\Steam"))
                {
                    string steam = k == null ? null : k.GetValue("SteamPath") as string;
                    if (!string.IsNullOrEmpty(steam))
                    {
                        steam = steam.Replace('/', '\\');
                        libs.Add(steam);
                        string vdf = Path.Combine(steam, "steamapps", "libraryfolders.vdf");
                        if (File.Exists(vdf))
                        {
                            foreach (Match m in Regex.Matches(File.ReadAllText(vdf), "\"path\"\\s+\"([^\"]+)\""))
                                libs.Add(m.Groups[1].Value.Replace(@"\\", @"\"));
                        }
                    }
                }
            }
            catch { }
            foreach (string lib in libs)
            {
                try
                {
                    string acf = Path.Combine(lib, "steamapps", "appmanifest_" + AppId + ".acf");
                    string installDir = "Voyage";
                    if (File.Exists(acf))
                    {
                        var m = Regex.Match(File.ReadAllText(acf), "\"installdir\"\\s+\"([^\"]+)\"");
                        if (m.Success) installDir = m.Groups[1].Value;
                    }
                    string dir = Path.Combine(lib, "steamapps", "common", installDir);
                    if (LooksLikeGame(dir)) return dir;
                }
                catch { }
            }
            return null;
        }

        // Smart App Control can block parts of the game (see README); -nocef avoids the browser helper.
        public static bool SmartAppControlOn()
        {
            try
            {
                using (var k = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\CI\Policy"))
                {
                    object v = k == null ? null : k.GetValue("VerifiedAndReputablePolicyState");
                    return v is int && (int)v == 1;
                }
            }
            catch { return false; }
        }

        public static System.Diagnostics.Process Start(string gameDir, bool noCef)
        {
            var psi = new System.Diagnostics.ProcessStartInfo(Path.Combine(gameDir, ExeRel));
            psi.WorkingDirectory = Win64(gameDir);
            psi.Arguments = noCef ? "-nocef" : "";
            psi.UseShellExecute = false;
            return System.Diagnostics.Process.Start(psi);
        }
    }

    public sealed class Installer
    {
        readonly string payloadDir, manifestPath;
        public readonly string PayloadVersion;
        const string RecordName = "install-record.txt";
        static readonly string[] Ue4ssCore = { "dwmapi.dll", @"ue4ss\UE4SS.dll", @"ue4ss\UE4SS-settings.ini", @"ue4ss\LICENSE" };

        public Installer(string launcherRoot)
        {
            payloadDir = Path.Combine(launcherRoot, "payload");
            manifestPath = Path.Combine(launcherRoot, "payload.sha256");
            string vf = Path.Combine(payloadDir, "ue4ss", "Mods", "VoyageMP", "VERSION");
            PayloadVersion = File.Exists(vf) ? File.ReadAllText(vf).Trim() : "?";
        }

        public bool HasPayload { get { return Directory.Exists(payloadDir) && File.Exists(manifestPath); } }

        public static string InstalledVersion(string gameDir)
        {
            string vf = Path.Combine(Game.ModDir(gameDir), "VERSION");
            return File.Exists(vf) ? File.ReadAllText(vf).Trim() : null;
        }

        public static bool Ue4ssPresent(string gameDir)
        {
            string w = Game.Win64(gameDir);
            return File.Exists(Path.Combine(w, "dwmapi.dll")) || File.Exists(Path.Combine(w, "ue4ss", "UE4SS.dll"));
        }

        // manifest: "<sha256>  <relative path>" per line; every listed file must exist and match, and nothing
        // outside the list is ever copied
        Dictionary<string, string> VerifyPayload()
        {
            var files = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (string raw in File.ReadAllLines(manifestPath))
            {
                string line = raw.Trim();
                if (line.Length == 0) continue;
                var m = Regex.Match(line, @"^([0-9a-f]{64})\s+(\S.*)$");
                if (!m.Success) throw new InvalidOperationException("payload list is damaged");
                string rel = m.Groups[2].Value.Replace('/', '\\');
                if (rel.Contains("..") || Path.IsPathRooted(rel)) throw new InvalidOperationException("payload list is damaged");
                string full = Path.Combine(payloadDir, rel);
                if (!File.Exists(full) || Saves.FileSha256(full) != m.Groups[1].Value)
                    throw new InvalidOperationException("a payload file is missing or damaged (" + rel + ") - please download VoyageMP again");
                files[rel] = full;
            }
            return files;
        }

        public string Install(string gameDir, Action<string> log)
        {
            if (!Game.LooksLikeGame(gameDir)) throw new InvalidOperationException("that is not The Last Caretaker's folder");
            if (Saves.GameRunning()) throw new InvalidOperationException("close the game first");
            var files = VerifyPayload();
            string w = Game.Win64(gameDir);
            string modDir = Game.ModDir(gameDir);
            bool ue4ssWasThere = Ue4ssPresent(gameDir);
            var oldRecord = ReadRecord(gameDir);
            bool ownUe4ss = !ue4ssWasThere || (oldRecord != null && oldRecord.Contains("ue4ss=ours"));

            // replace the mod folder's code, keep nothing stale (the io folder is runtime-only); anything in it that
            // this launcher did not put there (the player's own edits or notes) is zipped to a backup first
            if (Directory.Exists(modDir))
            {
                string backup = BackupUnknownModFiles(modDir, oldRecord);
                if (backup != null) log("[install] files in the mod folder that VoyageMP did not install were backed up to " + backup);
                foreach (string d in Directory.GetDirectories(modDir)) if (!d.EndsWith("\\io", StringComparison.OrdinalIgnoreCase)) Directory.Delete(d, true);
                foreach (string f in Directory.GetFiles(modDir)) File.Delete(f);
            }
            var placed = new List<string>();
            foreach (var kv in files)
            {
                string rel = kv.Key;
                bool isCore = Array.IndexOf(Ue4ssCore, rel) >= 0 || rel.Equals(@"ue4ss\Mods\mods.txt", StringComparison.OrdinalIgnoreCase);
                if (isCore && !ownUe4ss) continue;      // never touch a UE4SS the player installed themselves
                string dest = Path.Combine(w, rel);
                Directory.CreateDirectory(Path.GetDirectoryName(dest));
                File.Copy(kv.Value, dest, true);
                placed.Add(rel);
            }
            if (!ownUe4ss) EnableInModsTxt(Path.Combine(w, "ue4ss", "Mods", "mods.txt"));
            var rec = new StringBuilder();
            rec.AppendLine("version=" + PayloadVersion);
            rec.AppendLine("ue4ss=" + (ownUe4ss ? "ours" : "theirs"));
            foreach (string p in placed) rec.AppendLine("file=" + p);
            File.WriteAllText(Path.Combine(modDir, RecordName), rec.ToString(), Encoding.UTF8);
            string msg = ownUe4ss ? "Installed VoyageMP " + PayloadVersion + " with its bundled UE4SS"
                                  : "Installed VoyageMP " + PayloadVersion + " into your existing UE4SS (your other mods are untouched)";
            log("[install] " + msg);
            return msg;
        }

        static void EnableInModsTxt(string modsTxt)
        {
            var lines = new List<string>(File.Exists(modsTxt) ? File.ReadAllLines(modsTxt) : new string[0]);
            for (int i = 0; i < lines.Count; i++)
            {
                if (Regex.IsMatch(lines[i], @"^\s*VoyageMP\s*:")) { lines[i] = "VoyageMP : 1"; File.WriteAllLines(modsTxt, lines.ToArray()); return; }
            }
            int at = lines.FindIndex(l => l.TrimStart().StartsWith("; Built-in keybinds"));
            if (at < 0) at = lines.Count;
            lines.Insert(at, "VoyageMP : 1");
            File.WriteAllLines(modsTxt, lines.ToArray());
        }

        public static string ModBackupDir
        {
            get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), "VoyageMP", "ModBackups"); }
        }

        // Zips every file in the mod folder (except the runtime io folder and the record itself) that the previous
        // install record does not list, before the folder is replaced or removed. Returns the zip path, or null
        // when there was nothing unknown. Throws (so nothing is deleted) if the backup cannot be written.
        public static string BackupUnknownModFiles(string modDir, string record)
        {
            var known = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            if (record != null)
                foreach (string line in record.Split('\n'))
                {
                    string l = line.Trim();
                    if (l.StartsWith("file=") && l.StartsWith(@"file=ue4ss\Mods\VoyageMP\", StringComparison.OrdinalIgnoreCase))
                        known.Add(l.Substring(@"file=ue4ss\Mods\VoyageMP\".Length));
                }
            string root = modDir.TrimEnd('\\') + "\\";
            var unknown = new List<string>();
            foreach (string f in Directory.GetFiles(modDir, "*", SearchOption.AllDirectories))
            {
                string rel = f.Substring(root.Length);
                if (rel.StartsWith("io\\", StringComparison.OrdinalIgnoreCase) || rel.Equals(RecordName, StringComparison.OrdinalIgnoreCase)) continue;
                if (!known.Contains(rel)) unknown.Add(rel);
            }
            if (unknown.Count == 0) return null;
            string dir = ModBackupDir;
            Directory.CreateDirectory(dir);
            string stamp = "VoyageMP-mod-" + DateTime.Now.ToString("yyyyMMdd-HHmmss");
            string zip = Path.Combine(dir, stamp + ".zip");
            for (int k = 2; File.Exists(zip); k++) zip = Path.Combine(dir, stamp + "-" + k + ".zip");
            using (var fs = new FileStream(zip, FileMode.CreateNew))
            using (var za = new System.IO.Compression.ZipArchive(fs, System.IO.Compression.ZipArchiveMode.Create))
                foreach (string rel in unknown)
                {
                    var e = za.CreateEntry(rel.Replace('\\', '/'));
                    using (var o = e.Open())
                    using (var i = File.OpenRead(Path.Combine(modDir, rel))) i.CopyTo(o);
                }
            var old = new List<string>(Directory.GetFiles(dir, "VoyageMP-mod-*.zip"));
            old.Sort(StringComparer.Ordinal);
            for (int n = 0; n < old.Count - 10; n++) { try { File.Delete(old[n]); } catch { } }
            return zip;
        }

        static string ReadRecord(string gameDir)
        {
            string f = Path.Combine(Game.ModDir(gameDir), RecordName);
            return File.Exists(f) ? File.ReadAllText(f) : null;
        }

        public string Uninstall(string gameDir, Action<string> log)
        {
            if (Saves.GameRunning()) throw new InvalidOperationException("close the game first");
            string rec = ReadRecord(gameDir);
            if (rec == null) throw new InvalidOperationException("VoyageMP was not installed by this launcher; nothing removed");
            string w = Game.Win64(gameDir);
            bool ownUe4ss = rec.Contains("ue4ss=ours");
            foreach (string line in rec.Split('\n'))
            {
                string l = line.Trim();
                if (!l.StartsWith("file=")) continue;
                string rel = l.Substring(5);
                if (rel.Contains("..") || Path.IsPathRooted(rel)) continue;
                string f = Path.Combine(w, rel);
                try { if (File.Exists(f)) File.Delete(f); } catch { }
            }
            string modDir = Game.ModDir(gameDir);
            if (Directory.Exists(modDir))
            {
                string backup = BackupUnknownModFiles(modDir, rec);
                if (backup != null) log("[install] files in the mod folder that VoyageMP did not install were backed up to " + backup);
            }
            try { if (Directory.Exists(modDir)) Directory.Delete(modDir, true); } catch { }
            if (ownUe4ss)
            {
                // remove the UE4SS we installed, and its own logs; keep the folder only if the player added other mods
                string ue = Path.Combine(w, "ue4ss");
                foreach (string n in new[] { "UE4SS.log", "imgui.ini" }) { try { File.Delete(Path.Combine(ue, n)); } catch { } }
                string mods = Path.Combine(ue, "Mods");
                bool others = Directory.Exists(mods) && Directory.GetDirectories(mods).Length > 0;
                if (!others) { try { Directory.Delete(ue, true); } catch { } }
            }
            else
            {
                string modsTxt = Path.Combine(w, "ue4ss", "Mods", "mods.txt");
                if (File.Exists(modsTxt))
                {
                    var keep = new List<string>();
                    foreach (string l in File.ReadAllLines(modsTxt)) if (!Regex.IsMatch(l, @"^\s*VoyageMP\s*:")) keep.Add(l);
                    File.WriteAllLines(modsTxt, keep.ToArray());
                }
            }
            log("[install] VoyageMP removed" + (ownUe4ss ? " (with its bundled UE4SS)" : " (your UE4SS and other mods were kept)"));
            return "VoyageMP removed";
        }
    }
}
