// VoyageMP launcher - collecting diagnostic logs and sending them to the host.
// Logs are scrubbed BEFORE they are zipped: SteamIDs, IP addresses, session codes, the Windows user name and
// e-mail addresses are replaced with placeholders. Nothing is sent without the player clicking "Send"; the host
// must accept. Received logs are only stored (size-capped, under a name the receiving launcher picks), never
// opened or run.
// Control lines (inside the relay's encrypted channel):
//   sender -> host   LOGS OFFER <sha256> <size>
//   host -> sender   LOGS WANT <sha256> | LOGS NO <sha256>
//   sender -> host   LOGS CHUNK <index> <base64>
//   host -> sender   LOGS ACK <next chunk needed>  |  LOGS DONE <sha256>
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Text;
using System.Text.RegularExpressions;

namespace VoyageMP
{
    // Keeps logs across launcher restarts and game restarts, in Documents\VoyageMP\Logs (this PC only):
    //   launcher-<time>.log   everything the launcher window logs, one file per launcher run (newest 10 kept)
    //   game-<time>.log       a copy of UE4SS.log taken before the game can overwrite it (newest 5 kept)
    //   status-<time>.txt     VoyageMP's status file from the same moment
    // These stay unscrubbed on the player's own PC; they are scrubbed when collected or sent.
    public static class LogArchive
    {
        static readonly object gate = new object();
        static StreamWriter writer;
        public static string Dir { get { return Diagnostics.Folder("Logs"); } }

        public static void Start()
        {
            lock (gate)
            {
                if (writer != null) return;
                try
                {
                    string path = Path.Combine(Dir, "launcher-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + ".log");
                    writer = new StreamWriter(new FileStream(path, FileMode.Append, FileAccess.Write, FileShare.ReadWrite), new UTF8Encoding(false));
                    writer.AutoFlush = true;
                    Prune("launcher-*.log", 10);
                }
                catch { writer = null; }
            }
        }

        public static void Write(string line)
        {
            lock (gate) { try { if (writer != null) writer.WriteLine(line); } catch { } }
        }

        static void Prune(string pattern, int keep)
        {
            var all = new List<string>(Directory.GetFiles(Dir, pattern));
            all.Sort(StringComparer.Ordinal);
            for (int i = 0; i < all.Count - keep; i++) { try { File.Delete(all[i]); } catch { } }
        }

        // Copy the game's current logs unless this exact log was copied already. Safe to call often.
        public static string SnapshotGameLogs(string gameDir)
        {
            if (!Game.LooksLikeGame(gameDir)) return null;
            string ue = Path.Combine(Game.Win64(gameDir), "ue4ss", "UE4SS.log");
            if (!File.Exists(ue)) return null;
            var fi = new FileInfo(ue);
            if (fi.Length == 0) return null;
            string stamp = fi.LastWriteTime.ToString("yyyyMMdd-HHmmss");
            string dst = Path.Combine(Dir, "game-" + stamp + ".log");
            if (File.Exists(dst)) return null;
            try
            {
                using (var src = new FileStream(ue, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                using (var o = new FileStream(dst, FileMode.CreateNew)) src.CopyTo(o);
                string io = Game.IoDir(gameDir);
                if (Directory.Exists(io))
                {
                    var sb = new StringBuilder();
                    foreach (string f in Directory.GetFiles(io, "*status.txt"))
                    {
                        sb.AppendLine("== " + Path.GetFileName(f));
                        using (var s = new FileStream(f, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                        using (var r = new StreamReader(s)) sb.Append(r.ReadToEnd());
                    }
                    if (sb.Length > 0) File.WriteAllText(Path.Combine(Dir, "status-" + stamp + ".txt"), sb.ToString(), new UTF8Encoding(false));
                }
                Prune("game-*.log", 5);
                Prune("status-*.txt", 5);
                return dst;
            }
            catch { return null; }
        }

        // newest first
        public static List<string> Recent(string pattern, int n)
        {
            var all = new List<string>(Directory.GetFiles(Dir, pattern));
            all.Sort(StringComparer.Ordinal);
            all.Reverse();
            return all.GetRange(0, Math.Min(n, all.Count));
        }
    }

    public static class Diagnostics
    {
        public const long MaxLogZip = 8L * 1024 * 1024;
        const int MaxUe4ssLines = 4000;

        public static string Folder(string name)
        {
            string d = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), "VoyageMP", name);
            Directory.CreateDirectory(d);
            return d;
        }

        // Replace anything that could identify the player or their network.
        public static string Scrub(string text)
        {
            if (string.IsNullOrEmpty(text)) return text ?? "";
            string s = text;
            string user = Environment.UserName;
            string profile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            if (!string.IsNullOrEmpty(profile)) s = s.Replace(profile, "<profile>").Replace(profile.Replace('\\', '/'), "<profile>");
            if (!string.IsNullOrEmpty(user) && user.Length >= 3)
                s = Regex.Replace(s, @"(?<![A-Za-z0-9])" + Regex.Escape(user) + @"(?![A-Za-z0-9])", "<user>", RegexOptions.IgnoreCase);
            s = Regex.Replace(s, @"(?<!\d)7656\d{13}(?!\d)", "<steamid>");                          // SteamID64
            s = Regex.Replace(s, @"(?<!\d)\d{15,20}(?!\d)", "<number>");                              // other long ids
            s = Regex.Replace(s, @"(?<![\d.])(\d{1,3}\.){3}\d{1,3}(?![\d.])", "<ip>");               // IPv4
            s = Regex.Replace(s, @"\b(?:[0-9a-fA-F]{1,4}:){3,7}[0-9a-fA-F]{1,4}\b", "<ip>");         // IPv6
            s = Regex.Replace(s, @"\b[A-Z2-7]{5}(?:-[A-Z2-7]{1,5}){4,7}\b", "<code>");               // session codes
            s = Regex.Replace(s, @"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}", "<email>");
            return s;
        }

        static string Tail(string path, int lines)
        {
            if (!File.Exists(path)) return null;
            string[] all;
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            using (var sr = new StreamReader(fs)) all = sr.ReadToEnd().Split('\n');
            int start = Math.Max(0, all.Length - lines);
            var sb = new StringBuilder();
            for (int i = start; i < all.Length; i++) sb.Append(all[i]).Append('\n');
            return sb.ToString();
        }

        // Build the scrubbed zip in Documents\VoyageMP\MyLogs and return its path.
        public static string Collect(string gameDir, string role, string launcherLog, string launcherVersion)
        {
            var parts = new List<KeyValuePair<string, string>>();
            var info = new StringBuilder();
            info.AppendLine("VoyageMP launcher " + launcherVersion);
            info.AppendLine("role: " + role);
            info.AppendLine("collected: " + DateTime.UtcNow.ToString("yyyy-MM-dd HH:mm:ss") + " UTC");
            info.AppendLine("Windows: " + Environment.OSVersion.VersionString);
            info.AppendLine("Smart App Control on: " + Game.SmartAppControlOn());
            if (Game.LooksLikeGame(gameDir))
            {
                var exe = new FileInfo(Path.Combine(gameDir, Game.ExeRel));
                info.AppendLine("game exe: " + exe.Length + " bytes, " + exe.LastWriteTimeUtc.ToString("yyyy-MM-dd HH:mm") + " UTC");
                info.AppendLine("VoyageMP installed: " + (Installer.InstalledVersion(gameDir) ?? "no"));
                info.AppendLine("UE4SS present: " + Installer.Ue4ssPresent(gameDir));
            }
            parts.Add(new KeyValuePair<string, string>("info.txt", info.ToString()));
            parts.Add(new KeyValuePair<string, string>("launcher-now.log", launcherLog ?? ""));
            // earlier launcher runs and game sessions kept in Documents\VoyageMP\Logs (newest 3 of each)
            try
            {
                foreach (string f in LogArchive.Recent("launcher-*.log", 3)) parts.Add(new KeyValuePair<string, string>("earlier/" + Path.GetFileName(f), Tail(f, MaxUe4ssLines)));
                foreach (string f in LogArchive.Recent("game-*.log", 3)) parts.Add(new KeyValuePair<string, string>("earlier/" + Path.GetFileName(f), Tail(f, MaxUe4ssLines)));
                foreach (string f in LogArchive.Recent("status-*.txt", 3)) parts.Add(new KeyValuePair<string, string>("earlier/" + Path.GetFileName(f), Tail(f, 400)));
            }
            catch { }
            if (Game.LooksLikeGame(gameDir))
            {
                string io = Game.IoDir(gameDir);
                if (Directory.Exists(io))
                    foreach (string f in Directory.GetFiles(io, "*status.txt"))
                        parts.Add(new KeyValuePair<string, string>("voyagemp-" + Path.GetFileName(f), File.ReadAllText(f)));
                string ue = Tail(Path.Combine(Game.Win64(gameDir), "ue4ss", "UE4SS.log"), MaxUe4ssLines);
                if (ue != null) parts.Add(new KeyValuePair<string, string>("UE4SS-tail.log", ue));
            }
            string zip = Path.Combine(Folder("MyLogs"), "VoyageMP-logs-" + role + "-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + ".zip");
            using (var fs = new FileStream(zip, FileMode.CreateNew))
            using (var z = new ZipArchive(fs, ZipArchiveMode.Create))
            {
                foreach (var p in parts)
                {
                    var e = z.CreateEntry(p.Key, CompressionLevel.Optimal);
                    using (var w = new StreamWriter(e.Open(), new UTF8Encoding(false))) w.Write(Scrub(p.Value));
                }
            }
            return zip;
        }
    }

    // Sending side (usually the joining player).
    public sealed class LogSender
    {
        readonly Relay relay;
        byte[] data;
        string sha;
        int chunks, acked, nextToSend;
        bool sending;
        DateTime lastOffer = DateTime.MinValue, lastProgress = DateTime.MinValue;
        public string Status = "";
        const int Window = 48, MaxChunksPerTick = 12;

        public LogSender(Relay relay) { this.relay = relay; }

        public void Offer(string zipPath)
        {
            byte[] d = File.ReadAllBytes(zipPath);
            if (d.Length > Diagnostics.MaxLogZip) throw new InvalidOperationException("the log bundle is too large to send");
            data = d; sha = Crypto.Sha256Hex(d);
            chunks = (d.Length + Saves.ChunkBytes - 1) / Saves.ChunkBytes;
            acked = 0; nextToSend = 0; sending = false; lastOffer = DateTime.MinValue;
            Status = "Offering your logs to the host...";
        }

        public void Tick()
        {
            if (data == null || relay.State != "connected") return;
            DateTime now = DateTime.UtcNow;
            if (!sending && (now - lastOffer).TotalSeconds > 3) { lastOffer = now; relay.SendControl("LOGS OFFER " + sha + " " + data.Length); }
            if (!sending) return;
            if ((now - lastProgress).TotalSeconds > 1.0) { nextToSend = acked; lastProgress = now; }
            int sent = 0;
            while (sent < MaxChunksPerTick && nextToSend < chunks && nextToSend < acked + Window && relay.ControlBacklog < 64)
            {
                int off = nextToSend * Saves.ChunkBytes;
                relay.SendControl("LOGS CHUNK " + nextToSend + " " + Convert.ToBase64String(data, off, Math.Min(Saves.ChunkBytes, data.Length - off)));
                nextToSend++; sent++;
            }
        }

        public void OnControl(string line)
        {
            if (data == null) return;
            string[] p = line.Split(' ');
            if (p.Length != 3 || p[0] != "LOGS") return;
            if (p[1] == "ACK")
            {
                int n;
                if (sending && int.TryParse(p[2], out n) && n > acked && n <= chunks) { acked = n; lastProgress = DateTime.UtcNow; if (nextToSend < acked) nextToSend = acked; }
                Status = "Sending your logs: " + (100 * acked / Math.Max(1, chunks)) + "%";
                return;
            }
            if (p[2] != sha) return;
            if (p[1] == "WANT" && !sending) { sending = true; acked = 0; nextToSend = 0; lastProgress = DateTime.UtcNow; Status = "Sending your logs: 0%"; }
            else if (p[1] == "NO") { data = null; Status = "The host declined your logs"; }
            else if (p[1] == "DONE") { data = null; sending = false; Status = "Your logs were delivered to the host"; }
        }
    }

    // Receiving side (usually the host).
    public sealed class LogReceiver
    {
        readonly Relay relay;
        public string OfferSha;
        public long OfferSize;
        byte[] buf;
        int chunks, next;
        bool answered;
        DateTime lastAck = DateTime.MinValue;
        public string Status = "";
        public event Action OfferArrived;
        public event Action<string> Saved;

        public LogReceiver(Relay relay) { this.relay = relay; }

        public void OnControl(string line)
        {
            string[] p = line.Split(' ');
            if (p.Length < 3 || p[0] != "LOGS") return;
            if (p[1] == "OFFER")
            {
                long size;
                if (p.Length != 4 || !Regex.IsMatch(p[2], "^[0-9a-f]{64}$") || !long.TryParse(p[3], out size) || size < 22 || size > Diagnostics.MaxLogZip) return;
                if (answered && p[2] == OfferSha) return;
                OfferSha = p[2]; OfferSize = size; answered = false; buf = null;
                Status = "Your friend wants to send you their logs (" + (size / 1024.0).ToString("0") + " KB)";
                var h = OfferArrived; if (h != null) h();
            }
            else if (p[1] == "CHUNK" && buf != null && p.Length == 4)
            {
                int idx;
                if (!int.TryParse(p[2], out idx) || idx != next || idx >= chunks) return;
                byte[] part;
                try { part = Convert.FromBase64String(p[3]); } catch { return; }
                int off = idx * Saves.ChunkBytes;
                if (part.Length != (int)Math.Min(Saves.ChunkBytes, OfferSize - off)) return;
                Buffer.BlockCopy(part, 0, buf, off, part.Length);
                next++;
                if (next == chunks) Finish();
                else if ((DateTime.UtcNow - lastAck).TotalMilliseconds > 150) Ack();
            }
        }

        void Ack() { lastAck = DateTime.UtcNow; relay.SendControl("LOGS ACK " + next); Status = "Receiving logs: " + (100 * next / Math.Max(1, chunks)) + "%"; }

        public void Tick() { if (buf != null && next < chunks && (DateTime.UtcNow - lastAck).TotalMilliseconds > 400) Ack(); }

        public void Accept()
        {
            if (OfferSha == null || answered) return;
            answered = true; buf = new byte[OfferSize]; chunks = (int)((OfferSize + Saves.ChunkBytes - 1) / Saves.ChunkBytes); next = 0;
            relay.SendControl("LOGS WANT " + OfferSha);
            Status = "Receiving logs: 0%";
        }

        public void Decline()
        {
            if (OfferSha == null || answered) return;
            answered = true; relay.SendControl("LOGS NO " + OfferSha); Status = "You declined the logs";
        }

        void Finish()
        {
            relay.SendControl("LOGS ACK " + next);
            byte[] data = buf; buf = null;
            // must be the offered bytes and a zip ("PK\x03\x04"); stored under our own name, never opened
            if (Crypto.Sha256Hex(data) != OfferSha || data.Length < 4 || data[0] != 'P' || data[1] != 'K' || data[2] != 3 || data[3] != 4)
            {
                Status = "The logs arrived damaged; asking again";
                answered = false; Accept();
                return;
            }
            string path = Path.Combine(Diagnostics.Folder("ReceivedLogs"), "friend-logs-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + ".zip");
            File.WriteAllBytes(path, data);
            relay.SendControl("LOGS DONE " + OfferSha);
            Status = "Logs received: Documents\\VoyageMP\\ReceivedLogs\\" + Path.GetFileName(path);
            var h = Saved; if (h != null) h(path);
        }
    }
}
