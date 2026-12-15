// VoyageMP launcher - checking that both players have the same save, and sending it to the joining player.
// Control lines (inside the relay's encrypted channel, see Relay.SendControl):
//   host -> joiner   SAVE OFFER <sha256> <size> <slot>        repeated until answered
//   joiner -> host   SAVE HAVE <sha256> | SAVE WANT <sha256> | SAVE NO <sha256>
//   host -> joiner   SAVE CHUNK <index> <base64 of up to 2048 bytes>
//   joiner -> host   SAVE ACK <next chunk needed>              cumulative
//   joiner -> host   SAVE DONE <sha256>                        verified and written
//   host -> joiner   SAVE NONE <reason>                        repeated: the host is not sharing a save
//                    (reason: nosave = no save picked/found, unreadable = the picked file could not be offered)
// Safety on the joining side: nothing is written unless the player accepted; the file must be a real Unreal
// save ("GVAS" or Unreal's compressed save format), at most 64 MB, and match the offered SHA-256; it is written under the player's OWN name and
// slot (nothing from the other side is used as a path); the game must be closed; all of the player's saves are
// zipped to Documents\VoyageMP\SaveBackups first.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Security.Cryptography;
using System.Text.RegularExpressions;

namespace VoyageMP
{
    public sealed class SaveSlot
    {
        public string Path, Token;         // Token: "0", "1", "AutoSave_0"...
        public long Size;
        public DateTime Modified;
        public string Label
        {
            get
            {
                return (Token.StartsWith("AutoSave_") ? "Autosave " + Token.Substring(9) : "Slot " + Token)
                    + "  (" + Modified.ToString("yyyy-MM-dd HH:mm") + ", " + (Size / 1048576.0).ToString("0.0") + " MB)";
            }
        }
        public override string ToString() { return Label; }
    }

    public static class Saves
    {
        public const long MaxSaveBytes = 64L * 1024 * 1024;
        public const int ChunkBytes = 2048;
        // the game accepts save slots 0-7 (UVoyageSaveGame::IsValidSaveGameSlot), regular and autosave
        static readonly Regex TokenRx = new Regex(@"^([0-7]|AutoSave_[0-7])$");

        public static string DefaultRoot()
        {
            return System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Voyage", "Saved", "SaveGames");
        }

        // The player's own save folder: <root>\<SteamID>. Without a SteamID, the only numeric folder there.
        public static string UserFolder(string root, ulong steamId)
        {
            if (steamId != 0) return System.IO.Path.Combine(root, steamId.ToString());
            if (!Directory.Exists(root)) return null;
            string found = null;
            foreach (string d in Directory.GetDirectories(root))
            {
                if (Regex.IsMatch(System.IO.Path.GetFileName(d), @"^\d{5,20}$")) { if (found != null) return null; found = d; }
            }
            return found;
        }

        public static List<SaveSlot> List(string userFolder)
        {
            var r = new List<SaveSlot>();
            if (userFolder == null || !Directory.Exists(userFolder)) return r;
            string id = System.IO.Path.GetFileName(userFolder);
            var rx = new Regex("^" + Regex.Escape(id) + @"_([0-7]|AutoSave_[0-7])\.sav$", RegexOptions.IgnoreCase);
            foreach (string f in Directory.GetFiles(userFolder, "*.sav"))
            {
                var m = rx.Match(System.IO.Path.GetFileName(f));
                if (!m.Success) continue;
                var fi = new FileInfo(f);
                r.Add(new SaveSlot { Path = f, Token = m.Groups[1].Value, Size = fi.Length, Modified = fi.LastWriteTime });
            }
            r.Sort((a, b) => b.Modified.CompareTo(a.Modified));
            return r;
        }

        public static string FileSha256(string path)
        {
            using (var s = SHA256.Create())
            using (var f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                return Crypto.Hex(s.ComputeHash(f));
        }

        // An Unreal save: either a plain "GVAS" file, or (what this game writes) Unreal's compressed-chunk format,
        // which starts with the package tag 0x9E2A83C1 followed by 0x22222222 (current) or 0 (older), little-endian.
        public static bool LooksLikeSave(byte[] data)
        {
            if (data == null || data.Length < 8) return false;
            if (data[0] == 'G' && data[1] == 'V' && data[2] == 'A' && data[3] == 'S') return true;
            if (data[0] != 0xC1 || data[1] != 0x83 || data[2] != 0x2A || data[3] != 0x9E) return false;
            bool v2 = data[4] == 0x22 && data[5] == 0x22 && data[6] == 0x22 && data[7] == 0x22;
            bool v1 = data[4] == 0 && data[5] == 0 && data[6] == 0 && data[7] == 0;
            return v1 || v2;
        }

        public static bool ValidToken(string t) { return t != null && TokenRx.IsMatch(t); }

        public static bool GameRunning()
        {
            return Process.GetProcessesByName("VoyageSteam-Win64-Shipping").Length > 0;
        }

        // Zip the player's whole save folder (keeps the newest 20 backups). Returns the zip path.
        public static string Backup(string userFolder)
        {
            string dir = System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), "VoyageMP", "SaveBackups");
            Directory.CreateDirectory(dir);
            string zip = System.IO.Path.Combine(dir, "saves-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + ".zip");
            if (Directory.Exists(userFolder)) ZipFile.CreateFromDirectory(userFolder, zip, CompressionLevel.Optimal, false);
            var all = new List<string>(Directory.GetFiles(dir, "saves-*.zip"));
            all.Sort(StringComparer.Ordinal);
            for (int i = 0; i < all.Count - 20; i++) { try { File.Delete(all[i]); } catch { } }
            return zip;
        }

        // Write a verified save into the player's own slot (temp file, then replace).
        public static string Install(string userFolder, string token, byte[] data)
        {
            if (!ValidToken(token)) throw new InvalidOperationException("invalid slot");
            if (!LooksLikeSave(data) || data.Length > MaxSaveBytes) throw new InvalidOperationException("not a save file");
            Directory.CreateDirectory(userFolder);
            string id = System.IO.Path.GetFileName(userFolder);
            string target = System.IO.Path.Combine(userFolder, id + "_" + token + ".sav");
            string tmp = target + ".vmp-tmp";
            File.WriteAllBytes(tmp, data);
            if (File.Exists(target)) File.Replace(tmp, target, null); else File.Move(tmp, target);
            return target;
        }
    }

    // Host side: offers one save and streams it when the joining player asks for it.
    public sealed class SaveSender
    {
        readonly Relay relay;
        readonly Action<string> log;
        byte[] data;
        string sha, token;
        int chunks, acked, nextToSend;
        DateTime lastOffer = DateTime.MinValue, lastProgress = DateTime.MinValue;
        bool sending;
        public string Status = "";
        public event Action Changed;
        const int Window = 48, MaxChunksPerTick = 12;

        public SaveSender(Relay relay, Action<string> log) { this.relay = relay; this.log = log; }

        public void Offer(SaveSlot slot)
        {
            byte[] d = File.ReadAllBytes(slot.Path);
            if (d.Length > Saves.MaxSaveBytes) throw new InvalidOperationException("save is larger than 64 MB");
            if (!Saves.LooksLikeSave(d)) throw new InvalidOperationException("this does not look like a save file");
            data = d; token = slot.Token; sha = Crypto.Sha256Hex(d); noneReason = null;
            chunks = (int)((d.Length + Saves.ChunkBytes - 1) / Saves.ChunkBytes);
            acked = 0; nextToSend = 0; sending = false;
            lastOffer = DateTime.MinValue;
            Set("Offering " + slot.Label);
        }

        // nothing to share: say so on both sides instead of leaving the joining player waiting
        string noneReason;
        public void NoSave(string reason, string status)
        {
            data = null; sending = false;
            noneReason = reason == "unreadable" ? "unreadable" : "nosave";
            lastOffer = DateTime.MinValue;
            Set(status);
        }

        void Set(string s) { Status = s; var h = Changed; if (h != null) h(); }

        // called often (UI timer); keeps offering and keeps the transfer moving
        public void Tick()
        {
            if (relay.State != "connected") return;
            DateTime now = DateTime.UtcNow;
            if (data == null)
            {
                if (noneReason != null && (now - lastOffer).TotalSeconds > 3) { lastOffer = now; relay.SendControl("SAVE NONE " + noneReason); }
                return;
            }
            if (!sending && (now - lastOffer).TotalSeconds > 3)
            {
                lastOffer = now;
                relay.SendControl("SAVE OFFER " + sha + " " + data.Length + " " + token);
            }
            if (sending)
            {
                // resend from the last acknowledged chunk if nothing moved for a second
                if ((now - lastProgress).TotalSeconds > 1.0) { nextToSend = acked; lastProgress = now; }
                int sent = 0;
                while (sent < MaxChunksPerTick && nextToSend < chunks && nextToSend < acked + Window && relay.ControlBacklog < 64)
                {
                    int off = nextToSend * Saves.ChunkBytes;
                    int len = Math.Min(Saves.ChunkBytes, data.Length - off);
                    relay.SendControl("SAVE CHUNK " + nextToSend + " " + Convert.ToBase64String(data, off, len));
                    nextToSend++; sent++;
                }
            }
        }

        public void OnControl(string line)
        {
            if (data == null) return;
            string[] p = line.Split(' ');
            if (p.Length < 3 || p[0] != "SAVE" || p[2] != sha) { if (p.Length >= 3 && p[0] == "SAVE" && p[1] == "ACK") OnAck(p); return; }
            switch (p[1])
            {
                case "HAVE": data = null; Set("Your friend already has this save"); break;
                case "NO": data = null; Set("Your friend declined the save"); break;
                case "WANT":
                    if (!sending) { sending = true; acked = 0; nextToSend = 0; lastProgress = DateTime.UtcNow; Set("Sending save: 0%"); log("[saves] sending the save to the other player"); }
                    break;
                case "DONE": data = null; sending = false; Set("Save sent and installed on your friend's PC"); log("[saves] the other player has the save now"); break;
            }
        }

        void OnAck(string[] p)
        {
            int n;
            if (!sending || p.Length != 3 || !int.TryParse(p[2], out n) || n < 0 || n > chunks) return;
            if (n > acked) { acked = n; lastProgress = DateTime.UtcNow; if (nextToSend < acked) nextToSend = acked; }
            Set("Sending save: " + (100 * acked / Math.Max(1, chunks)) + "%");
        }
    }

    // Joining side: answers an offer, receives, verifies and installs.
    public sealed class SaveReceiver
    {
        readonly Relay relay;
        readonly Action<string> log;
        readonly string root;
        public string OfferSha, OfferToken;
        public long OfferSize;
        byte[] buf;
        int chunks, next;
        DateTime lastAck = DateTime.MinValue;
        bool answered;
        public string Status = "";
        public event Action Changed;
        public event Action OfferArrived;     // UI asks the player
        public event Action<byte[]> Completed;

        public SaveReceiver(Relay relay, string saveRoot, Action<string> log)
        {
            this.relay = relay; root = saveRoot; this.log = log;
            Status = "Waiting for the host to share their save - don't start the game yet";
        }

        void Set(string s) { Status = s; var h = Changed; if (h != null) h(); }

        public string UserFolder { get { return Saves.UserFolder(root, relay.MySteamId); } }

        public void OnControl(string line)
        {
            string[] p = line.Split(' ');
            if (p.Length < 3 || p[0] != "SAVE") return;
            if (p[1] == "NONE")
            {
                if (OfferSha != null) return;    // an offer already arrived; ignore stale notices
                string why = p[2] == "unreadable" ? "the host's launcher could not read the save they picked"
                                                  : "the host has no save picked";
                string s = "The host is not sharing a save (" + why + "). Ask them to pick one in step 3 and host again.";
                if (Status != s) { Set(s); log("[saves] " + s); }
                return;
            }
            if (p[1] == "OFFER")
            {
                long size;
                if (p.Length != 5 || !Regex.IsMatch(p[2], "^[0-9a-f]{64}$") || !long.TryParse(p[3], out size) || size < 4
                    || size > Saves.MaxSaveBytes || !Saves.ValidToken(p[4])) return;
                if (answered && p[2] == OfferSha) return;
                OfferSha = p[2]; OfferSize = size; OfferToken = p[4]; answered = false; buf = null;
                // already have exactly this save (any slot)?
                foreach (var s in Saves.List(UserFolder))
                {
                    if (s.Size == size && Saves.FileSha256(s.Path) == OfferSha)
                    {
                        answered = true;
                        relay.SendControl("SAVE HAVE " + OfferSha);
                        Set("You already have the host's save (" + s.Label + ")");
                        return;
                    }
                }
                Set("The host is offering their save (" + (size / 1048576.0).ToString("0.0") + " MB)");
                var h = OfferArrived; if (h != null) h();
            }
            else if (p[1] == "CHUNK" && buf != null && p.Length == 4)
            {
                int idx;
                if (!int.TryParse(p[2], out idx) || idx < 0 || idx >= chunks || idx != next) return;   // in order only
                byte[] part;
                try { part = Convert.FromBase64String(p[3]); } catch { return; }
                int off = idx * Saves.ChunkBytes;
                int expect = (int)Math.Min(Saves.ChunkBytes, OfferSize - off);
                if (part.Length != expect) return;
                Buffer.BlockCopy(part, 0, buf, off, part.Length);
                next++;
                if (next == chunks) Finish();
                else if ((DateTime.UtcNow - lastAck).TotalMilliseconds > 150) SendAck();
            }
        }

        void SendAck()
        {
            lastAck = DateTime.UtcNow;
            relay.SendControl("SAVE ACK " + next);
            Set("Receiving save: " + (100 * next / Math.Max(1, chunks)) + "%");
        }

        public void Tick()
        {
            if (buf != null && next < chunks && (DateTime.UtcNow - lastAck).TotalMilliseconds > 400) SendAck();
        }

        public void Accept()
        {
            if (OfferSha == null || answered) return;
            answered = true;
            buf = new byte[OfferSize];
            chunks = (int)((OfferSize + Saves.ChunkBytes - 1) / Saves.ChunkBytes);
            next = 0;
            relay.SendControl("SAVE WANT " + OfferSha);
            Set("Receiving save: 0%");
        }

        public void Decline()
        {
            if (OfferSha == null || answered) return;
            answered = true;
            relay.SendControl("SAVE NO " + OfferSha);
            Set("You declined the host's save");
        }

        void Finish()
        {
            relay.SendControl("SAVE ACK " + next);
            byte[] data = buf;
            buf = null;
            if (Crypto.Sha256Hex(data) != OfferSha || !Saves.LooksLikeSave(data))
            {
                Set("The received save was damaged; asking again");
                log("[saves] received save failed its check; retrying");
                answered = false;
                Accept();
                return;
            }
            var h = Completed; if (h != null) h(data);
        }

        // after the UI installed it
        public void ConfirmInstalled() { relay.SendControl("SAVE DONE " + OfferSha); }
    }
}
