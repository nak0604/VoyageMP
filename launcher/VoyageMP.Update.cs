// VoyageMP launcher - updates.
// Each release on GitHub carries VoyageMP-update.txt (version, zip name, size, SHA-256, notes) and VoyageMP-update.sig, an
// RSA signature over it made with a key that is kept off GitHub. Whatever the server sends, nothing is used unless
//   * the signature fits the public key built into this launcher,
//   * the version is newer than this one (an old, signed release can't be passed off as an update), and
//   * the zip has exactly the signed size and SHA-256.
// Nothing is installed unless the player clicks Update. The version being replaced is kept in the "previous" folder.
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

namespace VoyageMP
{
    public interface IFetcher
    {
        void Fetch(string name, Stream to, long maxBytes);   // throws unless the whole file arrived
    }

    // https only, GitHub's hosts only
    public sealed class GitHubFetcher : IFetcher
    {
        readonly string repo;
        public GitHubFetcher(string repo)
        {
            if (!Regex.IsMatch(repo, @"^[A-Za-z0-9-]{1,39}/[A-Za-z0-9._-]{1,100}$")) throw new ArgumentException("bad repository name");
            this.repo = repo;
        }

        public static bool Allowed(Uri u)
        {
            string h = u.Host.ToLowerInvariant();
            return u.Scheme == "https" && u.IsDefaultPort && u.UserInfo == "" && (h == "github.com" || h.EndsWith(".githubusercontent.com"));
        }

        public void Fetch(string name, Stream to, long maxBytes)
        {
            if (!Regex.IsMatch(name, @"^[A-Za-z0-9._-]+$")) throw new ArgumentException("bad file name");
            Get(new Uri("https://github.com/" + repo + "/releases/latest/download/" + name), to, maxBytes);
        }

        // GitHub drops a connection now and then: try again as long as nothing has arrived yet
        public static void Get(Uri url, Stream to, long maxBytes)
        {
            long start = to.Position;
            for (int attempt = 1; ; attempt++)
            {
                try { GetOnce(url, to, maxBytes); return; }
                catch (WebException e)
                {
                    var r = e.Response as HttpWebResponse;
                    if (r != null && r.StatusCode == HttpStatusCode.NotFound) throw new InvalidOperationException("no release was found (404)");
                    if (attempt >= 4 || to.Position != start || (r != null && (int)r.StatusCode < 500)) throw;
                    System.Threading.Thread.Sleep(500 * attempt);
                }
            }
        }

        static void GetOnce(Uri url, Stream to, long maxBytes)
        {
            ServicePointManager.SecurityProtocol |= (SecurityProtocolType)3072;   // TLS 1.2, for older .NET defaults
            DateTime giveUp = DateTime.UtcNow.AddMinutes(10);
            for (int hop = 0; hop < 6; hop++)
            {
                if (!Allowed(url)) throw new InvalidOperationException("the update server pointed somewhere unexpected");
                var q = (HttpWebRequest)WebRequest.Create(url);
                q.AllowAutoRedirect = false;
                q.KeepAlive = false;
                q.UserAgent = "VoyageMP-launcher";
                q.Timeout = 20000;
                q.ReadWriteTimeout = 20000;
                using (var r = (HttpWebResponse)q.GetResponse())
                {
                    int code = (int)r.StatusCode;
                    if (code >= 300 && code < 400)
                    {
                        url = new Uri(url, r.Headers["Location"]);
                        continue;
                    }
                    if (code != 200) throw new InvalidOperationException("the update server answered " + code);
                    if (r.ContentLength > maxBytes) throw new InvalidOperationException("the update is larger than it should be");
                    using (var s = r.GetResponseStream())
                    {
                        var buf = new byte[65536];
                        long total = 0;
                        int n;
                        while ((n = s.Read(buf, 0, buf.Length)) > 0)
                        {
                            total += n;
                            if (total > maxBytes) throw new InvalidOperationException("the update is larger than it should be");
                            if (DateTime.UtcNow > giveUp) throw new InvalidOperationException("the download took too long");
                            to.Write(buf, 0, n);
                        }
                    }
                    return;
                }
            }
            throw new InvalidOperationException("too many redirects");
        }
    }

    public sealed class UpdateInfo
    {
        public string Version, ZipName, Sha256, Notes;
        public long Size;
    }

    public sealed class Updater
    {
        public const string ManifestName = "VoyageMP-update.txt", SignatureName = "VoyageMP-update.sig";
        public const string Header = "VoyageMP update 1";
        const long MaxManifest = 16384, MaxZip = 100L * 1024 * 1024, MaxUnpacked = 400L * 1024 * 1024;
        const int MaxFiles = 500;
        // what belongs to a release; nothing else in the player's folder is touched
        static readonly string[] Parts = { "launcher", "payload", "payload.sha256", "Launch VoyageMP.cmd", "README.md", "SECURITY.md", "THIRD-PARTY-NOTICES.txt" };
        const string PreviousName = "previous";

        readonly string root, publicKey;
        readonly IFetcher fetcher;
        bool keepWork;      // an update failed and could not be undone completely: leave every file where it is

        public Updater(string launcherRoot, string publicKeyXml, IFetcher fetcher)
        {
            root = launcherRoot.TrimEnd('\\');
            publicKey = publicKeyXml;
            this.fetcher = fetcher;
        }

        public static Updater Create(string launcherRoot)
        {
            if (UpdateConfig.Repo.Length == 0 || UpdateConfig.PublicKey.Length == 0 || !IsRelease(launcherRoot)) return null;
            return new Updater(launcherRoot, UpdateConfig.PublicKey, new GitHubFetcher(UpdateConfig.Repo));
        }

        // only ever a complete, unpacked release folder
        public static bool IsRelease(string dir)
        {
            foreach (string p in Parts)
            {
                string f = Path.Combine(dir, p);
                if (!File.Exists(f) && !Directory.Exists(f)) return false;
            }
            return VersionOf(dir) != null;
        }

        public static string VersionOf(string dir)
        {
            string f = Path.Combine(dir, "payload", "ue4ss", "Mods", "VoyageMP", "VERSION");
            if (!File.Exists(f)) return null;
            string v = File.ReadAllText(f).Trim();
            return Regex.IsMatch(v, @"^\d{1,4}\.\d{1,4}\.\d{1,4}$") ? v : null;
        }

        public string CurrentVersion { get { return VersionOf(root); } }
        public string PreviousVersion
        {
            get { string p = Path.Combine(root, PreviousName); return Directory.Exists(p) && IsRelease(p) ? VersionOf(p) : null; }
        }

        // ------------------------------------------------------------ checking
        public static bool VerifySignature(string publicKeyXml, byte[] data, byte[] signature)
        {
            using (var rsa = new RSACryptoServiceProvider())
            {
                rsa.PersistKeyInCsp = false;
                rsa.FromXmlString(publicKeyXml);
                if (rsa.KeySize < 3072) return false;
                return rsa.VerifyData(data, CryptoConfig.MapNameToOID("SHA256"), signature);
            }
        }

        static UpdateInfo Parse(byte[] manifest)
        {
            string[] lines = Encoding.UTF8.GetString(manifest).Replace("\r", "").Split('\n');
            if (lines[0] != Header) throw new InvalidOperationException("the update information is damaged");
            var f = new Dictionary<string, string>();
            var notes = new StringBuilder();
            for (int i = 1; i < lines.Length; i++)
            {
                int eq = lines[i].IndexOf('=');
                if (eq <= 0) continue;
                string k = lines[i].Substring(0, eq), v = lines[i].Substring(eq + 1).Trim();
                if (k == "note") notes.AppendLine("- " + v); else f[k] = v;
            }
            var u = new UpdateInfo();
            string size;
            if (!f.TryGetValue("version", out u.Version) || !f.TryGetValue("file", out u.ZipName) || !f.TryGetValue("sha256", out u.Sha256)
                || !f.TryGetValue("size", out size) || !long.TryParse(size, out u.Size) || u.Size <= 0 || u.Size > MaxZip
                || !Regex.IsMatch(u.Version, @"^\d{1,4}\.\d{1,4}\.\d{1,4}$") || u.ZipName != "VoyageMP-" + u.Version + ".zip"
                || !Regex.IsMatch(u.Sha256, "^[0-9a-f]{64}$")) throw new InvalidOperationException("the update information is damaged");
            u.Notes = notes.ToString();
            return u;
        }

        // the newest release if it is newer than this one, else null
        public UpdateInfo Check()
        {
            byte[] manifest, sig;
            using (var m = new MemoryStream()) { fetcher.Fetch(ManifestName, m, MaxManifest); manifest = m.ToArray(); }
            using (var m = new MemoryStream()) { fetcher.Fetch(SignatureName, m, MaxManifest); sig = m.ToArray(); }
            byte[] raw;
            try { raw = Convert.FromBase64String(Encoding.ASCII.GetString(sig).Trim()); }
            catch (FormatException) { throw new InvalidOperationException("the update is not signed correctly, so it was refused"); }
            if (!VerifySignature(publicKey, manifest, raw)) throw new InvalidOperationException("the update is not signed correctly, so it was refused");
            var u = Parse(manifest);
            return new Version(u.Version) > new Version(CurrentVersion) ? u : null;
        }

        // ------------------------------------------------------------ installing
        static string Sha256(Stream s)
        {
            s.Position = 0;
            using (var h = SHA256.Create()) return BitConverter.ToString(h.ComputeHash(s)).Replace("-", "").ToLowerInvariant();
        }

        static void Unpack(Stream zip, string to)
        {
            string full = Path.GetFullPath(to).TrimEnd('\\') + "\\";
            long total = 0;
            using (var z = new ZipArchive(zip, ZipArchiveMode.Read, true))
            {
                if (z.Entries.Count > MaxFiles) throw new InvalidOperationException("the update has too many files");
                foreach (var e in z.Entries)
                {
                    string rel = e.FullName.Replace('/', '\\');
                    if (rel.EndsWith("\\")) continue;
                    if (rel.Contains(":")) throw new InvalidOperationException("the update has a file outside its folder");
                    string dest = Path.GetFullPath(Path.Combine(full, rel));
                    if (!dest.StartsWith(full, StringComparison.OrdinalIgnoreCase)) throw new InvalidOperationException("the update has a file outside its folder");
                    Directory.CreateDirectory(Path.GetDirectoryName(dest));
                    using (var i = e.Open())
                    using (var o = new FileStream(dest, FileMode.CreateNew))
                    {
                        var buf = new byte[65536];
                        int n;
                        while ((n = i.Read(buf, 0, buf.Length)) > 0)
                        {
                            total += n;
                            if (total > MaxUnpacked) throw new InvalidOperationException("the update is larger than it should be");
                            o.Write(buf, 0, n);
                        }
                    }
                }
            }
        }

        static void MoveAny(string from, string to)
        {
            if (Directory.Exists(from)) Directory.Move(from, to); else File.Move(from, to);
        }

        // Puts the release in <from> in place and leaves the one it replaces in <old>. All or nothing.
        void Swap(string from, string old)
        {
            Directory.CreateDirectory(old);
            var done = new List<string[]>();
            try
            {
                foreach (string p in Parts)
                {
                    string cur = Path.Combine(root, p), o = Path.Combine(old, p), n = Path.Combine(from, p);
                    MoveAny(cur, o); done.Add(new[] { o, cur });
                    MoveAny(n, cur); done.Add(new[] { cur, n });
                }
            }
            catch
            {
                for (int i = done.Count - 1; i >= 0; i--) { try { MoveAny(done[i][0], done[i][1]); } catch { keepWork = true; } }
                throw;
            }
        }

        // Keeps what was just replaced as "previous". The update itself is already in place, so this must not fail it.
        void KeepAsPrevious(string old)
        {
            try
            {
                string prev = Path.Combine(root, PreviousName);
                if (Directory.Exists(prev)) Directory.Delete(prev, true);
                Directory.Move(old, prev);
            }
            catch { }
        }

        public void Apply(UpdateInfo u)
        {
            if (!IsRelease(root)) throw new InvalidOperationException("this is not a complete VoyageMP folder");
            if (new Version(u.Version) <= new Version(CurrentVersion)) throw new InvalidOperationException("that is not a newer version");
            string work = Path.Combine(root, "update-" + Guid.NewGuid().ToString("N").Substring(0, 8));
            Directory.CreateDirectory(work);
            try
            {
                string zip = Path.Combine(work, "update.zip"), dir = Path.Combine(work, "new");
                // held open from the check to the unpacking, so the file that was checked is the one that is used
                using (var fs = new FileStream(zip, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None))
                {
                    fetcher.Fetch(u.ZipName, fs, u.Size);
                    if (fs.Length != u.Size || Sha256(fs) != u.Sha256) throw new InvalidOperationException("the download does not match its signature, so it was refused");
                    fs.Position = 0;
                    Unpack(fs, dir);
                }
                string top = Path.Combine(dir, "VoyageMP-" + u.Version);
                if (!Directory.Exists(top) || !IsRelease(top) || VersionOf(top) != u.Version) throw new InvalidOperationException("the update is incomplete");
                string old = Path.Combine(work, "old");
                Swap(top, old);
                KeepAsPrevious(old);
            }
            finally { if (!keepWork) { try { Directory.Delete(work, true); } catch { } } }
        }

        public void GoBack()
        {
            string prev = Path.Combine(root, PreviousName);
            if (PreviousVersion == null) throw new InvalidOperationException("there is no earlier version to go back to");
            string work = Path.Combine(root, "update-" + Guid.NewGuid().ToString("N").Substring(0, 8));
            Directory.CreateDirectory(work);
            try
            {
                string old = Path.Combine(work, "old");
                Swap(prev, old);
                KeepAsPrevious(old);
            }
            finally { if (!keepWork) { try { Directory.Delete(work, true); } catch { } } }
        }
    }

    // the launcher's few settings (this PC only)
    public static class Settings
    {
        static string PathOf { get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "VoyageMP", "settings.txt"); } }
        public static bool CheckForUpdates
        {
            get { try { return !File.Exists(PathOf) || !File.ReadAllText(PathOf).Contains("updates=off"); } catch { return false; } }
            set { Directory.CreateDirectory(Path.GetDirectoryName(PathOf)); File.WriteAllText(PathOf, "updates=" + (value ? "on" : "off") + "\r\n"); }
        }
    }
}