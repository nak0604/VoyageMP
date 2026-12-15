"""Helper for test_launcher_crypto.ps1: the reference (Python relay.py) side of the cross-check.
Usage: python -I cross_crypto.py <relay.py> <command> [args]
  newcodes                      -> "<udp code> <steam code for a synthetic SteamID>"
  parse <code>                  -> "<sid or 0> <secret hex>"
  seal <code> <dir> <hex>       -> packet hex
  open <code> <dir> <hex>...    -> one line per packet: plaintext hex or NONE (same channel, in order)
  hkdf <ikm hex> <salt hex> <info hex> <len> -> hex
"""
import importlib.util, struct, sys

spec = importlib.util.spec_from_file_location("relay", sys.argv[1])
relay = importlib.util.module_from_spec(spec)
spec.loader.exec_module(relay)
cmd, args = sys.argv[2], sys.argv[3:]


def channel(code):
    clean = "".join(ch for ch in code if ch.isalnum())
    if len(clean) == 39:
        sid, secret = relay.parse_steam_code(code)
        return relay.Channel(secret, bind=struct.pack(">Q", sid))
    return relay.Channel(relay.code_to_bytes(code))


if cmd == "newcodes":
    print(relay.new_code(), relay.new_steam_code(76561190000000001))
elif cmd == "parse":
    clean = "".join(ch for ch in args[0] if ch.isalnum())
    if len(clean) == 39:
        sid, secret = relay.parse_steam_code(args[0])
        print(sid, secret.hex())
    else:
        print(0, relay.code_to_bytes(args[0]).hex())
elif cmd == "seal":
    print(channel(args[0]).seal(int(args[1]), bytes.fromhex(args[2])).hex())
elif cmd == "open":
    ch = channel(args[0])
    for h in args[2:]:
        pt = ch.open(int(args[1]), bytes.fromhex(h))
        print("NONE" if pt is None else pt.hex())
elif cmd == "hkdf":
    print(relay.hkdf(bytes.fromhex(args[0]), bytes.fromhex(args[1]), bytes.fromhex(args[2]), int(args[3])).hex())
