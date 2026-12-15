"""Check VoyageMP's ctypes Steam structs against the offsets implied by Valve's steamnetworkingtypes.h
(Windows: callback structs packed to 8, IPAddr/Identity packed to 1).
Usage: python -I test_steam_layout.py <path to steam_transport.py>"""
import ctypes, importlib.util, sys

spec = importlib.util.spec_from_file_location("st", sys.argv[1])
st = importlib.util.module_from_spec(spec)
spec.loader.exec_module(st)

fails = 0
def check(name, got, want):
    global fails
    ok = got == want
    print(("PASS " if ok else "FAIL ") + f"{name}: {got} (expected {want})")
    if not ok:
        fails += 1

C = st.SteamNetConnectionInfo
check("sizeof SteamNetworkingIPAddr", ctypes.sizeof(st.SteamNetworkingIPAddr), 18)
check("sizeof SteamNetworkingIdentity", ctypes.sizeof(st.SteamNetworkingIdentity), 136)
check("sizeof packed identity", ctypes.sizeof(st._PackedIdentity), 136)
for field, off in [("identityRemote", 0), ("nUserData", 136), ("hListenSocket", 144), ("addrRemote", 148),
                   ("pad1", 166), ("idPOPRemote", 168), ("idPOPRelay", 172), ("eState", 176),
                   ("eEndReason", 180), ("szEndDebug", 184), ("szConnectionDescription", 312),
                   ("nFlags", 440), ("reserved", 444)]:
    check(f"SteamNetConnectionInfo.{field} offset", getattr(C, field).offset, off)
check("sizeof SteamNetConnectionInfo", ctypes.sizeof(C), 696)
M = st.SteamNetworkingMessage
for field, off in [("pData", 0), ("cbSize", 8), ("conn", 12), ("identityPeer", 16), ("nConnUserData", 152),
                   ("usecTimeReceived", 160), ("nMessageNumber", 168), ("pfnFreeData", 176), ("pfnRelease", 184),
                   ("nChannel", 192), ("nFlags", 196), ("nUserData", 200), ("idxLane", 208)]:
    check(f"SteamNetworkingMessage.{field} offset", getattr(M, field).offset, off)
check("ICE config id", st.CFG_P2P_TRANSPORT_ICE_ENABLE, 104)
check("ICE disable value", st.ICE_DISABLE, 0)
check("session request callback", st.CB_SESSION_REQUEST, 1251)
check("session failed callback", st.CB_SESSION_FAILED, 1252)
check("relayed flag", st.CONN_FLAG_RELAYED, 16)
check("connected state", st.CONN_STATE_CONNECTED, 3)
check("send flags unreliable|autorestart", st.SEND_UNRELIABLE_AUTORESTART, 32)
print("ALL PASSED" if fails == 0 else f"{fails} FAILED")
sys.exit(1 if fails else 0)
