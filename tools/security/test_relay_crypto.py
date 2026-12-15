"""Offline tests for VoyageMP relay crypto. Usage: python -I test_relay_crypto.py <path to relay.py>"""
import importlib.util, os, sys, time

spec = importlib.util.spec_from_file_location("relay", sys.argv[1])
relay = importlib.util.module_from_spec(spec)
spec.loader.exec_module(relay)

fails = 0
def check(name, cond):
    global fails
    print(("PASS " if cond else "FAIL ") + name)
    if not cond:
        fails += 1

code = relay.new_code()
check("code format 26 chars + dashes", len(code.replace("-", "")) == 26)
key = relay.code_to_bytes(code)
check("code decodes to 16 bytes (128-bit)", len(key) == 16)
check("lowercase/spaces accepted", relay.code_to_bytes(code.lower().replace("-", " ")) == key)
try:
    relay.code_to_bytes("ABC")
    check("short code rejected", False)
except ValueError:
    check("short code rejected", True)

host = relay.Channel(key)
client = relay.Channel(key)
msg = b"P 1 1.00 2.00 3.00 4.00\nEND\n"

pkt = client.seal(relay.DIR_C2H, msg)
check("ciphertext does not contain plaintext", msg[:10] not in pkt)
check("roundtrip c2h", host.open(relay.DIR_C2H, pkt) == msg)
check("replay rejected", host.open(relay.DIR_C2H, pkt) is None)

pkt2 = client.seal(relay.DIR_C2H, msg)
tampered = bytearray(pkt2); tampered[relay.HDR.size + 2] ^= 1
check("tampered ciphertext rejected", host.open(relay.DIR_C2H, bytes(tampered)) is None)
tampered = bytearray(pkt2); tampered[-1] ^= 1
check("tampered tag rejected", host.open(relay.DIR_C2H, bytes(tampered)) is None)
tampered = bytearray(pkt2); tampered[6] ^= 1
check("tampered counter rejected", host.open(relay.DIR_C2H, bytes(tampered)) is None)
check("untampered fresh packet still accepted", host.open(relay.DIR_C2H, pkt2) == msg)

# reflection: a host->client packet bounced back at the host must not be accepted as client->host
h2c = host.seal(relay.DIR_H2C, msg)
check("own-direction reflection rejected", host.open(relay.DIR_C2H, h2c) is None)
check("h2c accepted by client", client.open(relay.DIR_H2C, h2c) == msg)

other = relay.Channel(relay.code_to_bytes(relay.new_code()))
check("wrong code rejected", host.open(relay.DIR_C2H, other.seal(relay.DIR_C2H, msg)) is None)

check("oversized datagram rejected", host.open(relay.DIR_C2H, b"VMP2" + b"\x01" + b"\x00" * 5000) is None)
check("truncated datagram rejected", host.open(relay.DIR_C2H, pkt2[:10]) is None)
ok = True
for n in range(200):
    try:
        relay.Channel(key).open(relay.DIR_C2H, os.urandom(n))
    except Exception:
        ok = False
check("random garbage never raises", ok)

# keystream uniqueness: two packets with identical plaintext must differ
a = client.seal(relay.DIR_C2H, msg); b = client.seal(relay.DIR_C2H, msg)
check("identical plaintexts encrypt differently", a[relay.HDR.size:] != b[relay.HDR.size:])

# ---- Steam join codes
sid = 76561190000000001  # synthetic, not a real account
sc = relay.new_steam_code(sid)
check("steam code is 39 chars + dashes", len(sc.replace("-", "")) == 39)
psid, psecret = relay.parse_steam_code(sc)
check("steam code round-trips SteamID", psid == sid)
check("steam code secret is 128-bit", len(psecret) == 16)
check("two steam codes differ", relay.new_steam_code(sid) != sc)
for bad in ("", "ABC", sc[:-3], sc + "AAAA", relay.new_code()):
    try:
        relay.parse_steam_code(bad)
        check(f"bad steam code rejected ({len(bad)})", False)
    except ValueError:
        check(f"bad steam code rejected ({len(bad)})", True)
# keys are bound to the host SteamID: same secret, different host -> cannot talk
h = relay.Channel(psecret, bind=relay.struct.pack(">Q", sid))
x = relay.Channel(psecret, bind=relay.struct.pack(">Q", sid + 1))
check("key bound to host SteamID", h.open(relay.DIR_C2H, x.seal(relay.DIR_C2H, msg)) is None)
c = relay.Channel(psecret, bind=relay.struct.pack(">Q", sid))
check("same code + same host works", h.open(relay.DIR_C2H, c.seal(relay.DIR_C2H, msg)) == msg)

print("ALL PASSED" if fails == 0 else f"{fails} FAILED")
sys.exit(1 if fails else 0)
