"""VoyageMP relay - authenticated, encrypted transport between two players.

The UE4SS Lua mod has no sockets, so it exchanges state with this process through two local files:
  <io>/<role>_out.txt  written by the game, sent to the peer
  <io>/<role>_in.txt   written here (atomically) with the newest packet from the peer

Transports:
  steam (default)  Steam Datagram Relay via the game's steam_api64.dll. Direct P2P is disabled and verified,
                   so neither player learns the other's IP address. Steam must be running.
  udp              Direct UDP. Each player can see the other's IP address. Opt-in only.

Security model (see SECURITY.md):
  * The host creates a random session code (128-bit secret). Share it privately with one person.
  * Every message is encrypted and authenticated (encrypt-then-MAC: HMAC-SHA256 keystream + HMAC-SHA256
    tag) with per-direction keys derived via HKDF-SHA256. Python standard library only.
  * Unauthenticated input is dropped silently; nothing is ever sent to an unauthenticated peer.
  * Replay protection with strictly increasing, time-based counters. Hard size limits everywhere.
  * Logs never contain IP addresses, SteamIDs or the session code.

Host:    python -I relay.py --role host
Client:  python -I relay.py --role client               (asks for the code, or reads VMP_CODE)
Direct:  python -I relay.py --role host --transport udp --listen 7778
         python -I relay.py --role client --transport udp --connect HOST_IP:7778
"""
import argparse, base64, getpass, hashlib, hmac, importlib.util, os, re, secrets, socket, struct, sys, time

PROTO = b"VMP2"
MAX_DATAGRAM = 4096          # anything bigger is dropped unread
MAX_PAYLOAD = 3800           # largest plaintext we will send
MAX_FILE = 8192              # largest local out-file we will read
PEER_IDLE_TIMEOUT = 15.0     # forget the peer (stop sending) after this long without a valid packet
MAX_PACKETS_PER_LOOP = 256   # bound CPU spent on floods
MAX_NEW_SESSIONS_PER_MIN = 16
TAG_LEN = 16
HDR = struct.Struct(">4sBQ")  # proto, direction, counter
DIR_C2H, DIR_H2C = 1, 2
SECRET_LEN = 16
STEAM_CODE_LEN = 8 + SECRET_LEN


# ---------------------------------------------------------------- crypto (stdlib only)
def hkdf(ikm: bytes, salt: bytes, info: bytes, length: int = 32) -> bytes:
    prk = hmac.new(salt, ikm, hashlib.sha256).digest()
    out, block, i = b"", b"", 1
    while len(out) < length:
        block = hmac.new(prk, block + info + bytes([i]), hashlib.sha256).digest()
        out += block
        i += 1
    return out[:length]


def keystream(key: bytes, header: bytes, n: int) -> bytes:
    # HMAC-SHA256 in counter mode keyed per direction; header (direction+counter) is unique per packet.
    out = bytearray()
    block = 0
    while len(out) < n:
        out += hmac.new(key, header + struct.pack(">I", block), hashlib.sha256).digest()
        block += 1
    return bytes(out[:n])


class Channel:
    def __init__(self, secret: bytes, bind: bytes = b""):
        # `bind` ties the keys to the session context (e.g. the host's SteamID) so a code only works there.
        salt = b"VoyageMP relay v2" + bind
        self.keys = {}
        for d, name in ((DIR_C2H, b"c2h"), (DIR_H2C, b"h2c")):
            self.keys[d] = (hkdf(secret, salt, b"enc " + name), hkdf(secret, salt, b"mac " + name))
        self.last_counter = {DIR_C2H: 0, DIR_H2C: 0}
        self.send_counter = 0

    def _next_counter(self) -> int:
        c = max(time.time_ns() // 1000, self.send_counter + 1)  # microseconds, strictly increasing
        self.send_counter = c
        return c

    def seal(self, direction: int, payload: bytes) -> bytes:
        enc_key, mac_key = self.keys[direction]
        header = HDR.pack(PROTO, direction, self._next_counter())
        ct = bytes(a ^ b for a, b in zip(payload, keystream(enc_key, header, len(payload))))
        tag = hmac.new(mac_key, header + ct, hashlib.sha256).digest()[:TAG_LEN]
        return header + ct + tag

    def open(self, expected_direction: int, data: bytes):
        """Return plaintext, or None if the message is not authentic/fresh. Never raises on bad input."""
        if len(data) < HDR.size + TAG_LEN or len(data) > MAX_DATAGRAM:
            return None
        header, ct, tag = data[:HDR.size], data[HDR.size:-TAG_LEN], data[-TAG_LEN:]
        proto, direction, counter = HDR.unpack(header)
        if proto != PROTO or direction != expected_direction:
            return None
        enc_key, mac_key = self.keys[direction]
        expect = hmac.new(mac_key, header + ct, hashlib.sha256).digest()[:TAG_LEN]
        if not hmac.compare_digest(expect, tag):
            return None
        if counter <= self.last_counter[direction]:
            return None  # replay or reordering
        self.last_counter[direction] = counter
        return bytes(a ^ b for a, b in zip(ct, keystream(enc_key, header, len(ct))))


# ---------------------------------------------------------------- session codes
def _fmt(raw: bytes) -> str:
    b32 = base64.b32encode(raw).decode().rstrip("=")
    return "-".join(b32[i:i + 5] for i in range(0, len(b32), 5))


def _unfmt(code: str) -> bytes:
    s = "".join(ch for ch in code.upper() if ch.isalnum())
    return base64.b32decode(s + "=" * (-len(s) % 8))


def new_code() -> str:
    """Direct-UDP code: 128-bit secret only (26 characters)."""
    return _fmt(secrets.token_bytes(SECRET_LEN))


def code_to_bytes(code: str) -> bytes:
    raw = _unfmt(code) if sum(ch.isalnum() for ch in code) == 26 else b""
    if len(raw) != SECRET_LEN:
        raise ValueError("direct-UDP session code must contain 26 letters/digits")
    return raw


def new_steam_code(host_steamid: int) -> str:
    """Steam code: host SteamID (needed to reach the host via Steam) + 128-bit secret (39 characters)."""
    return _fmt(struct.pack(">Q", host_steamid) + secrets.token_bytes(SECRET_LEN))


def parse_steam_code(code: str):
    try:
        raw = _unfmt(code) if sum(ch.isalnum() for ch in code) == 39 else b""
    except Exception:
        raw = b""
    if len(raw) != STEAM_CODE_LEN:
        raise ValueError("Steam session code must contain 39 letters/digits")
    sid = struct.unpack(">Q", raw[:8])[0]
    if sid == 0:
        raise ValueError("invalid session code")
    return sid, raw[8:]


# ---------------------------------------------------------------- links (transport adapters)
class UdpLink:
    name = "udp"

    def __init__(self, role, listen=None, connect=None):
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.setblocking(False)
        self.fixed = None
        if role == "host":
            self.sock.bind(("0.0.0.0", listen))
        else:
            host, port = connect.rsplit(":", 1)
            self.fixed = (socket.gethostbyname(host), int(port))
            self.sock.bind(("0.0.0.0", 0))

    def send(self, peer, data):
        try:
            self.sock.sendto(data, peer)
        except OSError:
            pass

    def recv(self):
        out = []
        for _ in range(MAX_PACKETS_PER_LOOP):
            try:
                data, addr = self.sock.recvfrom(MAX_DATAGRAM + 1)
            except BlockingIOError:
                break
            except OSError:
                continue  # ICMP resets, oversized datagrams
            if self.fixed is None or addr == self.fixed:
                out.append((addr, data))
        return out

    def pump(self):
        pass

    def close(self):
        self.sock.close()


class SteamLink:
    name = "steam"

    def __init__(self, transport, role, host_steamid=None):
        self.t = transport
        self.role = role
        self.fixed = host_steamid      # client: only ever talk to the host
        self.locked = None             # host: the one player who proved the code
        self.recent_accepts = []

    def _accept(self, sid):
        if self.role == "client":
            return sid == self.fixed
        if self.locked is not None:
            return sid == self.locked
        now = time.time()
        self.recent_accepts = [t for t in self.recent_accepts if now - t < 60]
        if len(self.recent_accepts) >= MAX_NEW_SESSIONS_PER_MIN:
            return False
        self.recent_accepts.append(now)
        return True

    def send(self, peer, data):
        self.t.send(peer, data)

    def recv(self):
        out = []
        for sid, data in self.t.receive(64):
            if self.role == "client" and sid != self.fixed:
                continue
            if self.role == "host" and self.locked is not None and sid != self.locked:
                continue
            out.append((sid, data))
        return out

    def pump(self):
        self.t.pump(self._accept)

    def close(self):
        self.t.shutdown()


def load_steam_transport_module():
    # Loaded by explicit path: works under `python -I` and cannot be shadowed by another module.
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "steam_transport.py")
    spec = importlib.util.spec_from_file_location("voyagemp_steam_transport", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


# ---------------------------------------------------------------- main
def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--role", required=True, choices=["host", "client"])
    ap.add_argument("--transport", choices=["steam", "udp"], default="steam")
    ap.add_argument("--listen", type=int, help="UDP port to listen on (host, --transport udp)")
    ap.add_argument("--connect", help="HOST:PORT (client, --transport udp)")
    ap.add_argument("--steam-dll", help="path to the game's steam_api64.dll (auto-detected)")
    ap.add_argument("--selftest", action="store_true", help="steam: verify setup (relay-only, relays reachable) and exit")
    ap.add_argument("--copy-code", action="store_true",
                    help="host: put the session code on the clipboard instead of showing it (safe for streaming)")
    ap.add_argument("--io", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "io"))
    ap.add_argument("--io-name", default="", help="dev only: prefix for the exchange files (two games on one PC)")
    ap.add_argument("--rate", type=float, default=60.0, help="max sends per second")
    a = ap.parse_args()
    if a.transport == "udp" and ((a.role == "host") != bool(a.listen) or (a.role == "client") != bool(a.connect)):
        ap.error("udp: host needs --listen PORT, client needs --connect HOST:PORT")
    if a.transport == "steam" and (a.listen or a.connect):
        ap.error("--listen/--connect are only for --transport udp")
    if not re.fullmatch(r"[a-z0-9_]{0,16}", a.io_name):
        ap.error("--io-name may only contain a-z, 0-9 and _")

    def say(msg):
        print(msg, flush=True)

    # ---- transport setup
    steam = None
    if a.transport == "steam":
        st = load_steam_transport_module()
        dll = a.steam_dll or st.find_steam_dll(os.path.dirname(os.path.abspath(__file__)))
        try:
            steam = st.SteamTransport(dll, log=say)
        except RuntimeError as e:
            say(f"[relay] Steam transport unavailable: {e}")
            sys.exit(3)
        say("[relay] Steam relay mode: direct P2P disabled (verified) - IP addresses stay hidden")
        if not steam.wait_for_relays(30):
            say("[relay] warning: Steam relay network not ready yet (still trying)")
        if a.selftest:
            say(f"[relay] selftest OK: signature valid, ICE disabled, relay status={steam.relay_status()}")
            steam.shutdown()
            return
    else:
        say("[relay] WARNING: direct UDP mode - the other player can see your IP address")

    # ---- session code
    code = os.environ.pop("VMP_CODE", None)
    if a.role == "host" and not code:
        code = new_steam_code(steam.my_steamid) if steam else new_code()
        shown = False
        if a.copy_code:
            import subprocess
            root = os.environ.get("SystemRoot", "")
            clip = os.path.join(root, "System32", "clip.exe") if root else ""
            try:
                if not (clip and os.path.isfile(clip)):
                    raise FileNotFoundError("clip.exe")
                subprocess.run([clip], input=code.encode("ascii"), check=True, timeout=5)
                say("[relay:host] session code copied to the clipboard (not shown on screen)")
            except Exception:
                say("[relay:host] could not copy to clipboard; showing the code instead")
                shown = True
        else:
            shown = True
        if shown:
            say("=" * 64)
            say(f"  Session code: {code}")
            say("  Share it privately with the one player you invite.")
            say("  Streaming? Restart with --copy-code to keep it off screen.")
            say("=" * 64)
    elif not code:
        code = getpass.getpass("Session code from the host: ")
    try:
        if steam:
            host_sid, key_material = parse_steam_code(code)
            if a.role == "host" and host_sid != steam.my_steamid:
                raise ValueError("this code belongs to a different host")
            chan = Channel(key_material, bind=struct.pack(">Q", host_sid))
            del key_material
        else:
            chan = Channel(code_to_bytes(code))
    except ValueError as e:
        say(f"[relay] {e}")
        sys.exit(2)
    del code

    link = SteamLink(steam, a.role, host_sid if a.role == "client" else None) if steam \
        else UdpLink(a.role, a.listen, a.connect)
    fixed_peer = link.fixed

    send_dir = DIR_H2C if a.role == "host" else DIR_C2H
    recv_dir = DIR_C2H if a.role == "host" else DIR_H2C
    io_dir = os.path.abspath(a.io)
    os.makedirs(io_dir, exist_ok=True)
    # One game + one relay per PC use plain names; --io-name separates two local instances (dev only).
    prefix = f"{a.io_name}_" if a.io_name else ""
    out_path = os.path.join(io_dir, f"{prefix}out.txt")
    in_path = os.path.join(io_dir, f"{prefix}in.txt")
    tmp_path = in_path + ".tmp"
    session_path = os.path.join(io_dir, f"{prefix}session.txt")

    def write_session(state: str):
        # Tells the game which side it is on and whether a player is connected. No identities in here.
        try:
            with open(session_path + ".tmp", "w", encoding="ascii") as f:
                f.write(f"role={a.role}\nstate={state}\n")
            os.replace(session_path + ".tmp", session_path)
        except OSError:
            pass
    write_session("waiting")
    session_state = "waiting"

    say("[relay:host] waiting for a player with the code" if a.role == "host" else "[relay:client] connecting to host")

    peer, peer_seen = fixed_peer, 0.0
    last_route_check, route_reported = 0.0, None
    last_sent, last_send_t, last_hello = None, 0.0, 0.0
    rx, tx, rejected, last_report = 0, 0, 0, time.time()
    pending_in = None
    min_gap = 1.0 / a.rate

    try:
        while True:
            now = time.time()
            link.pump()

            if a.role == "host" and peer and now - peer_seen > PEER_IDLE_TIMEOUT:
                say("[relay:host] player timed out")
                if steam:
                    steam.close_session(peer)
                    link.locked = None
                peer = None

            # Steam: verify the live route. Anything not relayed through Steam is closed, never used.
            if steam and peer and now - last_route_check > 5.0:
                last_route_check = now
                try:
                    connected, relayed, encrypted, authenticated = steam.route(peer)
                except Exception:
                    connected = False
                if connected:
                    state = "relayed" if relayed else "DIRECT"
                    if not relayed:
                        say("[relay] WARNING: Steam reported a direct (non-relayed) route - closing it to keep IPs hidden")
                        steam.close_session(peer)
                        if a.role == "host":
                            link.locked = None
                            peer = None
                    elif route_reported != state:
                        say(f"[relay] route check: relayed through Steam (IP addresses hidden), "
                            f"steam-encrypted={'yes' if encrypted else 'no'}, steam-authenticated={'yes' if authenticated else 'no'}")
                    route_reported = state

            # game -> peer
            body = None
            try:
                with open(out_path, "rb") as f:
                    body = f.read(MAX_FILE + 1)
            except OSError:
                pass
            if (peer and body and len(body) <= MAX_PAYLOAD and body.endswith(b"END\n")
                    and body != last_sent and now - last_send_t >= min_gap):
                link.send(peer, chan.seal(send_dir, body))
                last_sent, last_send_t = body, now
                tx += 1
            if a.role == "client" and now - last_hello > 1.0:
                link.send(fixed_peer, chan.seal(send_dir, b"HELLO\nEND\n"))
                last_hello = now

            # peer -> game (authenticated only; keep the newest)
            for src, data in link.recv():
                payload = chan.open(recv_dir, data)
                if payload is None:
                    rejected += 1
                    continue
                if a.role == "host" and peer != src:
                    say("[relay:host] player connected" if peer is None else "[relay:host] player reconnected")
                    peer = src
                    if steam:
                        link.locked = src
                peer_seen = now
                if payload.startswith(b"HELLO"):
                    continue
                if payload.endswith(b"END\n") and len(payload) <= MAX_PAYLOAD:
                    pending_in = payload
                    rx += 1

            if pending_in is not None:
                try:
                    with open(tmp_path, "wb") as f:
                        f.write(pending_in)
                    os.replace(tmp_path, in_path)
                    pending_in = None
                except PermissionError:
                    pass  # game is reading the file this instant; retry next loop

            live_now = peer is not None and peer_seen > 0 and now - peer_seen < PEER_IDLE_TIMEOUT
            if ("connected" if live_now else "waiting") != session_state:
                session_state = "connected" if live_now else "waiting"
                write_session(session_state)

            if now - last_report > 10:
                live = peer is not None and now - peer_seen < PEER_IDLE_TIMEOUT
                say(f"[relay:{a.role}] {'connected' if live else 'waiting'} via {link.name} tx={tx} rx={rx} rejected={rejected}")
                last_report = now
            time.sleep(0.004)
    finally:
        write_session("stopped")
        link.close()


if __name__ == "__main__":
    main()
