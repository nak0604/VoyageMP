// VoyageMP launcher - the relay: carries the game's sync packets between the two players.
// The UE4SS Lua mod has no sockets; it exchanges state with this relay through files in the mod's io folder:
//   out.txt      written by the game, sent to the other player
//   in.txt       written here (atomically) with the newest packet from the other player
//   session.txt  role and link state for the game (no identities)
// Launcher-to-launcher control messages (the save check and transfer) travel inside the same encrypted
// channel with a "#VMP " prefix and are never written to the game's files.
// Same limits and checks as the original relay.py.
using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

namespace VoyageMP
{
    public interface ILink : IDisposable
    {
        string Name { get; }
        object Fixed { get; }                       // the only peer a client talks to
        void Send(object peer, byte[] data);
        List<KeyValuePair<object, byte[]>> Recv();
        void Pump();
    }

    public sealed class UdpLink : ILink
    {
        readonly Socket sock;
        readonly IPEndPoint fixedPeer;
        public string Name { get { return "udp"; } }
        public object Fixed { get { return fixedPeer; } }

        public UdpLink(bool host, int listenPort, string connect)
        {
            sock = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
            sock.Blocking = false;
            try { sock.IOControl(-1744830452 /* SIO_UDP_CONNRESET */, new byte[] { 0 }, null); } catch { }
            if (host)
            {
                sock.Bind(new IPEndPoint(IPAddress.Any, listenPort));
            }
            else
            {
                int colon = connect.LastIndexOf(':');
                if (colon <= 0) throw new FormatException("connect must be HOST:PORT");
                string h = connect.Substring(0, colon);
                int port = int.Parse(connect.Substring(colon + 1));
                IPAddress ip = null;
                foreach (var a in Dns.GetHostAddresses(h)) if (a.AddressFamily == AddressFamily.InterNetwork) { ip = a; break; }
                if (ip == null) throw new InvalidOperationException("could not resolve the host address");
                fixedPeer = new IPEndPoint(ip, port);
                sock.Bind(new IPEndPoint(IPAddress.Any, 0));
            }
        }

        public void Send(object peer, byte[] data)
        {
            try { sock.SendTo(data, (EndPoint)peer); } catch (SocketException) { }
        }

        public List<KeyValuePair<object, byte[]>> Recv()
        {
            var outp = new List<KeyValuePair<object, byte[]>>();
            var buf = new byte[Channel.MaxDatagram + 1];
            for (int i = 0; i < Relay.MaxPacketsPerLoop; i++)
            {
                EndPoint from = new IPEndPoint(IPAddress.Any, 0);
                int n;
                try
                {
                    if (sock.Available <= 0) break;
                    n = sock.ReceiveFrom(buf, ref from);
                }
                catch (SocketException) { continue; }   // ICMP resets, oversized datagrams
                var ep = (IPEndPoint)from;
                if (fixedPeer != null && !ep.Equals(fixedPeer)) continue;
                var d = new byte[n];
                Buffer.BlockCopy(buf, 0, d, 0, n);
                outp.Add(new KeyValuePair<object, byte[]>(ep, d));
            }
            return outp;
        }

        public void Pump() { }
        public void Dispose() { try { sock.Close(); } catch { } }
    }

    public sealed class SteamLink : ILink
    {
        public readonly SteamTransport T;
        readonly bool host;
        readonly ulong fixedSid;
        public ulong Locked;                          // host: the one player who proved the code
        readonly List<DateTime> recentAccepts = new List<DateTime>();
        const int MaxNewSessionsPerMin = 16;

        public string Name { get { return "steam"; } }
        public object Fixed { get { return host ? null : (object)fixedSid; } }

        public SteamLink(SteamTransport t, bool host, ulong hostSid)
        {
            T = t; this.host = host; fixedSid = hostSid;
        }

        bool AcceptPolicy(ulong sid)
        {
            if (!host) return sid == fixedSid;
            if (Locked != 0) return sid == Locked;
            DateTime now = DateTime.UtcNow;
            recentAccepts.RemoveAll(t => (now - t).TotalSeconds >= 60);
            if (recentAccepts.Count >= MaxNewSessionsPerMin) return false;
            recentAccepts.Add(now);
            return true;
        }

        public void Send(object peer, byte[] data) { T.Send((ulong)peer, data); }

        public List<KeyValuePair<object, byte[]>> Recv()
        {
            var outp = new List<KeyValuePair<object, byte[]>>();
            foreach (var kv in T.Receive(64))
            {
                if (!host && kv.Key != fixedSid) continue;
                if (host && Locked != 0 && kv.Key != Locked) continue;
                outp.Add(new KeyValuePair<object, byte[]>(kv.Key, kv.Value));
            }
            return outp;
        }

        public void Pump() { T.Pump(AcceptPolicy); }
        public void Dispose() { T.Dispose(); }
    }

    // thread-safe log sink for headless use (PowerShell cannot run script code on the relay's thread)
    public sealed class QueueLog
    {
        public readonly System.Collections.Concurrent.ConcurrentQueue<string> Q = new System.Collections.Concurrent.ConcurrentQueue<string>();
        public Action<string> Sink { get { var q = Q; return s => q.Enqueue(s); } }
    }

    // collects a relay's control lines for a caller that handles them on its own thread (tests, headless use)
    public sealed class ControlInbox
    {
        public readonly System.Collections.Concurrent.ConcurrentQueue<string> Q = new System.Collections.Concurrent.ConcurrentQueue<string>();
        public void Attach(Relay r) { var q = Q; r.Control += line => q.Enqueue(line); }
    }

    public sealed class RelayOptions
    {
        public bool Host;
        public bool Steam = true;
        public int ListenPort;
        public string Connect;
        public string GameDir;                        // the game's install folder (for steam_api64.dll)
        public string IoDir;                          // the mod's io folder
        public string IoName = "";                    // dev only: two games on one PC
        public string Code;                           // joining player: the code from the host
        public double Rate = 60.0;
        public string Version;                        // our VoyageMP version: both must have the same (null: not checked)
        public bool SelfTestOnly;
    }

    public sealed class Relay
    {
        public const int MaxPayload = 3800, MaxFile = 8192, MaxPacketsPerLoop = 256;
        const double PeerIdleTimeout = 15.0;
        static readonly byte[] EndMark = Encoding.ASCII.GetBytes("END\n");
        static readonly byte[] Hello = Encoding.ASCII.GetBytes("HELLO\nEND\n");
        public const string ControlPrefix = "#VMP ";

        readonly RelayOptions o;
        readonly Action<string> log;
        Thread thread;
        volatile bool stopping;
        ILink link;
        Channel chan;
        SteamTransport steam;
        readonly object controlGate = new object();
        readonly Queue<byte[]> controlOut = new Queue<byte[]>();

        public string Code { get; private set; }          // host: the session code (never logged)
        public volatile string State = "starting";          // starting, waiting, mismatch, connected, stopped, failed
        public volatile string PeerVersion;                 // the other player's VoyageMP version, once they said so
        const double VersionWait = 5.0;                     // s: launchers before 0.14.0 never say
        public volatile string Route = "";                   // "relayed" once Steam confirms it
        public int Tx, Rx, Rejected;
        public string Error { get; private set; }
        public ulong MySteamId { get { return steam != null ? steam.MySteamId : 0; } }
        public event Action<string> Control;                // control lines from the other player
        public event Action PeerConnected;

        public Relay(RelayOptions options, Action<string> log)
        {
            o = options;
            this.log = log ?? (s => { });
        }

        string Tag { get { return o.Host ? "[relay:host] " : "[relay:client] "; } }

        // Sets up the transport and the session code. Throws with a user-facing message on failure.
        public void Prepare()
        {
            if (o.Steam)
            {
                string dll = SteamTransport.FindSteamDll(o.GameDir);
                steam = new SteamTransport(dll, o.GameDir, s => log("[relay] " + s));
                log("[relay] Steam relay mode: direct P2P disabled (verified) - IP addresses stay hidden");
                if (!steam.WaitForRelays(30)) log("[relay] warning: Steam relay network not ready yet (still trying)");
                if (o.SelfTestOnly)
                {
                    log("[relay] selftest OK: signature valid, ICE disabled, relay status=" + steam.RelayStatus());
                    return;
                }
            }
            else
            {
                log("[relay] WARNING: direct UDP mode - the other player can see your IP address");
            }

            ulong hostSid = 0;
            string code = o.Code;
            if (o.Host && string.IsNullOrEmpty(code)) code = steam != null ? Codes.NewSteamCode(steam.MySteamId) : Codes.NewUdpCode();
            if (string.IsNullOrEmpty(code)) throw new InvalidOperationException("no session code");
            if (steam != null)
            {
                byte[] secret;
                Codes.ParseSteamCode(code, out hostSid, out secret);
                if (o.Host && hostSid != steam.MySteamId) throw new InvalidOperationException("this code belongs to a different host");
                chan = new Channel(secret, Crypto.BE64(hostSid));
                link = new SteamLink(steam, o.Host, o.Host ? 0 : hostSid);
            }
            else
            {
                chan = new Channel(Codes.ParseUdpCode(code), null);
                link = new UdpLink(o.Host, o.ListenPort, o.Connect);
            }
            if (o.Host) Code = code;
            o.Code = null;
        }

        public void Start()
        {
            thread = new Thread(Loop);
            thread.IsBackground = true;
            thread.Name = "VoyageMP relay";
            thread.Start();
        }

        public void Stop()
        {
            stopping = true;
            if (thread != null) thread.Join(3000);
        }

        // queue a launcher control line for the other player (sent inside the encrypted channel)
        public void SendControl(string line)
        {
            byte[] b = Encoding.UTF8.GetBytes(ControlPrefix + line + "\n");
            if (b.Length > MaxPayload) throw new ArgumentException("control line too long");
            lock (controlGate) { if (controlOut.Count < 512) controlOut.Enqueue(b); }
        }

        public int ControlBacklog { get { lock (controlGate) return controlOut.Count; } }

        [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool MoveFileExW(string from, string to, int flags);

        static bool EndsWith(byte[] b, byte[] tail)
        {
            if (b.Length < tail.Length) return false;
            for (int i = 0; i < tail.Length; i++) if (b[b.Length - tail.Length + i] != tail[i]) return false;
            return true;
        }

        static bool StartsWith(byte[] b, string head)
        {
            if (b.Length < head.Length) return false;
            for (int i = 0; i < head.Length; i++) if (b[i] != (byte)head[i]) return false;
            return true;
        }

        // "HELLO 1.2.3\n..." -> "1.2.3"; anything else -> null
        static string HelloVersion(byte[] p)
        {
            if (p.Length > 64) return null;
            var m = System.Text.RegularExpressions.Regex.Match(Encoding.ASCII.GetString(p), @"^HELLO (\d{1,4}\.\d{1,4}\.\d{1,4})\n");
            return m.Success ? m.Groups[1].Value : null;
        }

        static bool Same(byte[] a, byte[] b)
        {
            if (a == null || b == null || a.Length != b.Length) return false;
            for (int i = 0; i < a.Length; i++) if (a[i] != b[i]) return false;
            return true;
        }

        void WriteSession(string paths, string state)
        {
            try
            {
                File.WriteAllText(paths + ".tmp", "role=" + (o.Host ? "host" : "client") + "\nstate=" + state + "\n", Encoding.ASCII);
                MoveFileExW(paths + ".tmp", paths, 1 /* REPLACE_EXISTING */);
            }
            catch { }
        }

        void Loop()
        {
            string ioDir = Path.GetFullPath(o.IoDir);
            Directory.CreateDirectory(ioDir);
            string prefix = string.IsNullOrEmpty(o.IoName) ? "" : o.IoName + "_";
            string outPath = Path.Combine(ioDir, prefix + "out.txt");
            string inPath = Path.Combine(ioDir, prefix + "in.txt");
            string tmpPath = inPath + ".tmp";
            string sessionPath = Path.Combine(ioDir, prefix + "session.txt");
            byte sendDir = o.Host ? Channel.H2C : Channel.C2H;
            byte recvDir = o.Host ? Channel.C2H : Channel.H2C;

            WriteSession(sessionPath, "waiting");
            string sessionState = "waiting";
            State = "waiting";
            log(o.Host ? "[relay:host] waiting for a player with the code" : "[relay:client] connecting to host");

            object peer = link.Fixed;
            DateTime peerSeen = DateTime.MinValue;
            DateTime lastRouteCheck = DateTime.MinValue, lastHello = DateTime.MinValue, lastSendT = DateTime.MinValue, lastReport = DateTime.UtcNow;
            string routeReported = null;
            byte[] lastSent = null, pendingIn = null;
            double minGap = 1.0 / Math.Max(1.0, o.Rate);
            var steamLink = link as SteamLink;
            byte[] hello = o.Version == null ? Hello : Encoding.ASCII.GetBytes("HELLO " + o.Version + "\nEND\n");
            DateTime liveSince = DateTime.MinValue;
            string mismatchLogged = null;

            try
            {
                while (!stopping)
                {
                    DateTime now = DateTime.UtcNow;
                    link.Pump();

                    if (o.Host && peer != null && (now - peerSeen).TotalSeconds > PeerIdleTimeout)
                    {
                        log("[relay:host] player timed out");
                        if (steamLink != null) { steam.CloseSession((ulong)peer); steamLink.Locked = 0; }
                        peer = null;
                    }

                    // Steam: verify the live route. Anything not relayed through Steam is closed, never used.
                    if (steam != null && peer != null && (now - lastRouteCheck).TotalSeconds > 5.0)
                    {
                        lastRouteCheck = now;
                        bool connected = false, relayed = false, encrypted = false, authenticated = false;
                        try { steam.Route((ulong)peer, out connected, out relayed, out encrypted, out authenticated); } catch { connected = false; }
                        if (connected)
                        {
                            string st = relayed ? "relayed" : "DIRECT";
                            if (!relayed)
                            {
                                log("[relay] WARNING: Steam reported a direct (non-relayed) route - closing it to keep IPs hidden");
                                steam.CloseSession((ulong)peer);
                                Route = "";
                                if (o.Host) { steamLink.Locked = 0; peer = null; }
                            }
                            else if (routeReported != st)
                            {
                                log("[relay] route check: relayed through Steam (IP addresses hidden), steam-encrypted=" + (encrypted ? "yes" : "no")
                                    + ", steam-authenticated=" + (authenticated ? "yes" : "no"));
                                Route = "relayed";
                            }
                            routeReported = st;
                        }
                    }

                    // until both are known to run the same version, nothing but hellos passes either way
                    bool versionOk = o.Version == null || PeerVersion == o.Version;

                    // (first, so the other side knows our version before anything else arrives)
                    if (!o.Host && (now - lastHello).TotalSeconds > 1.0)
                    {
                        link.Send(link.Fixed, chan.Seal(sendDir, hello));
                        lastHello = now;
                    }
                    else if (o.Host && o.Version != null && peer != null && (now - lastHello).TotalSeconds > 1.0)
                    {
                        link.Send(peer, chan.Seal(sendDir, hello));
                        lastHello = now;
                    }

                    // game -> peer
                    byte[] body = null;
                    try
                    {
                        using (var fs = new FileStream(outPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                        {
                            int len = (int)Math.Min(fs.Length, MaxFile + 1);
                            body = new byte[len];
                            int got = 0;
                            while (got < len) { int r = fs.Read(body, got, len - got); if (r <= 0) break; got += r; }
                            if (got != len) body = null;
                        }
                    }
                    catch { body = null; }
                    if (versionOk && peer != null && body != null && body.Length <= MaxPayload && EndsWith(body, EndMark)
                        && !Same(body, lastSent) && (now - lastSendT).TotalSeconds >= minGap)
                    {
                        link.Send(peer, chan.Seal(sendDir, body));
                        lastSent = body; lastSendT = now;
                        Tx++;
                    }
                    // launcher control lines (bounded per loop)
                    if (versionOk && peer != null)
                    {
                        for (int i = 0; i < 24; i++)
                        {
                            byte[] c = null;
                            lock (controlGate) { if (controlOut.Count > 0) c = controlOut.Dequeue(); }
                            if (c == null) break;
                            link.Send(peer, chan.Seal(sendDir, c));
                        }
                    }

                    // peer -> game (authenticated only; keep the newest)
                    foreach (var kv in link.Recv())
                    {
                        byte[] payload = chan.Open(recvDir, kv.Value);
                        if (payload == null) { Rejected++; continue; }
                        if (o.Host && (peer == null || !peer.Equals(kv.Key)))
                        {
                            log(peer == null ? "[relay:host] player connected" : "[relay:host] player reconnected");
                            peer = kv.Key;
                            PeerVersion = null; liveSince = now; lastHello = DateTime.MinValue;
                            versionOk = o.Version == null;
                            if (steamLink != null) steamLink.Locked = (ulong)kv.Key;
                            var pc = PeerConnected;
                            if (pc != null) { try { pc(); } catch { } }
                        }
                        peerSeen = now;
                        if (StartsWith(payload, "HELLO"))
                        {
                            if (o.Version != null)
                            {
                                PeerVersion = HelloVersion(payload);
                                versionOk = PeerVersion == o.Version;
                            }
                            continue;
                        }
                        if (!versionOk) continue;
                        if (StartsWith(payload, ControlPrefix))
                        {
                            if (payload.Length <= MaxPayload)
                            {
                                string line = Encoding.UTF8.GetString(payload, ControlPrefix.Length, payload.Length - ControlPrefix.Length).TrimEnd('\n');
                                var h = Control;
                                if (h != null) { try { h(line); } catch (Exception e) { log("[relay] control error: " + e.Message); } }
                            }
                            continue;
                        }
                        if (EndsWith(payload, EndMark) && payload.Length <= MaxPayload)
                        {
                            pendingIn = payload;
                            Rx++;
                        }
                    }

                    if (pendingIn != null)
                    {
                        try
                        {
                            File.WriteAllBytes(tmpPath, pendingIn);
                            if (MoveFileExW(tmpPath, inPath, 1)) pendingIn = null;   // else the game is reading it; retry
                        }
                        catch { }
                    }

                    bool liveNow = peer != null && peerSeen != DateTime.MinValue && (now - peerSeen).TotalSeconds < PeerIdleTimeout;
                    if (!liveNow) { PeerVersion = null; liveSince = now; mismatchLogged = null; }
                    versionOk = o.Version == null || PeerVersion == o.Version;
                    bool mismatch = liveNow && !versionOk && (PeerVersion != null || (now - liveSince).TotalSeconds > VersionWait);
                    string theirs = PeerVersion ?? "a version before 0.14.0";
                    if (mismatch && mismatchLogged != theirs)
                    {
                        mismatchLogged = theirs;
                        log("[relay] different versions: you have VoyageMP " + o.Version + ", the other player has " + theirs + " - not connecting");
                    }
                    liveNow = liveNow && versionOk;
                    string want = liveNow ? "connected" : "waiting";
                    if (want != sessionState)
                    {
                        sessionState = want;
                        State = want;
                        WriteSession(sessionPath, want);
                        if (!liveNow && !mismatch) Route = "";
                        if (liveNow && !o.Host)
                        {
                            var pc = PeerConnected;
                            if (pc != null) { try { pc(); } catch { } }
                        }
                    }

                    State = mismatch ? "mismatch" : want;

                    if ((now - lastReport).TotalSeconds > 10)
                    {
                        log(Tag + State + " via " + link.Name + " tx=" + Tx + " rx=" + Rx + " rejected=" + Rejected);
                        lastReport = now;
                    }
                    Thread.Sleep(4);
                }
            }
            catch (Exception e)
            {
                Error = e.Message;
                State = "failed";
                log("[relay] stopped after an error: " + e.Message);
            }
            finally
            {
                WriteSession(sessionPath, "stopped");
                if (State != "failed") State = "stopped";
                try { link.Dispose(); } catch { }
            }
        }

        public void DisposeSteamIfUnused()
        {
            if (link == null && steam != null) { steam.Dispose(); steam = null; }
        }
    }
}
