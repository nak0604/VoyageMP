"""Outside attacker without the session code. Usage: python -I net_attacker.py <relay.py> <port>
Sends garbage, forged packets (wrong code) and oversized datagrams to the host relay, then listens
for ANY reply. A secure host must stay completely silent towards us."""
import importlib.util, os, socket, sys, time

spec = importlib.util.spec_from_file_location("relay", sys.argv[1])
relay = importlib.util.module_from_spec(spec)
spec.loader.exec_module(relay)
port = int(sys.argv[2])
target = ("127.0.0.1", port)

s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("127.0.0.1", 0))
s.settimeout(0.2)

wrong = relay.Channel(relay.code_to_bytes(relay.new_code()))
sent = 0
for i in range(300):
    s.sendto(os.urandom(64), target); sent += 1                                         # garbage
    s.sendto(wrong.seal(relay.DIR_C2H, b"HELLO\nEND\n"), target); sent += 1            # forged HELLO
    s.sendto(wrong.seal(relay.DIR_C2H, b"P 1 0 0 0 0\nS 1 1 W 1.00 0\nEND\n"), target); sent += 1  # forged state
    s.sendto(b"VMP2" + b"\x01" + os.urandom(6000), target); sent += 1                   # oversized
    s.sendto(b"VMP1\nP 1 0 0 0 0\nEND\n", target); sent += 1                            # old plaintext protocol
print(f"sent {sent} hostile datagrams; listening 5 s for any reply...")
replies = 0
end = time.time() + 5
while time.time() < end:
    try:
        data, addr = s.recvfrom(65535)
        replies += 1
    except socket.timeout:
        pass
    except ConnectionResetError:
        pass
print(f"replies received: {replies}")
print("PASS: host stayed silent" if replies == 0 else "FAIL: host replied to an unauthenticated sender")
