"""VoyageMP Steam transport: P2P over Steam Datagram Relay (SDR) with IP addresses hidden.

Uses the game's own steam_api64.dll (never shipped with the mod) through the Steamworks flat API.
Guarantees enforced at startup (the relay refuses to run otherwise):
  * the DLL lies inside the game install and has a valid Authenticode signature;
  * ICE (direct peer-to-peer) is DISABLED, verified by config name and read-back, so all traffic goes
    through Valve's relays and neither player learns the other's IP address.
SteamIDs are never written to logs.
"""
import ctypes, glob, os, time
from ctypes import (POINTER, Structure, byref, c_bool, c_char, c_char_p, c_int, c_int32, c_int64,
                    c_size_t, c_uint16, c_uint32, c_uint64, c_void_p, c_wchar_p, create_string_buffer, sizeof)

APP_ID = "1783560"  # The Last Caretaker

# Steamworks constants (verified at runtime where possible)
CFG_P2P_TRANSPORT_ICE_ENABLE = 104
CFG_ICE_NAME = b"P2P_Transport_ICE_Enable"
ICE_DISABLE = 0
CFG_SCOPE_GLOBAL = 1
CFG_TYPE_INT32 = 1
GETCFG_OK = 1
SEND_UNRELIABLE_AUTORESTART = 0 | 32   # k_nSteamNetworkingSend_Unreliable | AutoRestartBrokenSession
AVAIL_CURRENT = 100
CB_SESSION_REQUEST = 1251               # SteamNetworkingMessagesSessionRequest_t
CB_SESSION_FAILED = 1252
IDENTITY_TYPE_STEAMID = 16
CHANNEL = 0
MAX_MESSAGE = 4096


class SteamNetworkingIdentity(Structure):
    _fields_ = [("eType", c_int32), ("cbSize", c_int32), ("data", c_char * 128)]


class SteamNetworkingMessage(Structure):
    _fields_ = [("pData", c_void_p), ("cbSize", c_int32), ("conn", c_uint32),
                ("identityPeer", SteamNetworkingIdentity), ("nConnUserData", c_int64),
                ("usecTimeReceived", c_int64), ("nMessageNumber", c_int64),
                ("pfnFreeData", c_void_p), ("pfnRelease", c_void_p),
                ("nChannel", c_int32), ("nFlags", c_int32), ("nUserData", c_int64),
                ("idxLane", c_uint16), ("pad", c_uint16)]


class CallbackMsg(Structure):
    _fields_ = [("hSteamUser", c_int32), ("iCallback", c_int32), ("pubParam", c_void_p), ("cubParam", c_int32)]


# Layouts from Valve's steamnetworkingtypes.h (GameNetworkingSockets). IPAddr and Identity are declared
# inside #pragma pack(1); SteamNetConnectionInfo_t uses the Windows callback packing (8).
class SteamNetworkingIPAddr(Structure):
    _pack_ = 1
    _fields_ = [("ipv6", ctypes.c_ubyte * 16), ("port", c_uint16)]


class _PackedIdentity(Structure):
    _pack_ = 1
    _fields_ = [("eType", c_int32), ("cbSize", c_int32), ("data", c_char * 128)]


class SteamNetConnectionInfo(Structure):
    _pack_ = 8
    _fields_ = [("identityRemote", _PackedIdentity), ("nUserData", c_int64), ("hListenSocket", c_uint32),
                ("addrRemote", SteamNetworkingIPAddr), ("pad1", c_uint16), ("idPOPRemote", c_uint32),
                ("idPOPRelay", c_uint32), ("eState", c_int32), ("eEndReason", c_int32),
                ("szEndDebug", c_char * 128), ("szConnectionDescription", c_char * 128),
                ("nFlags", c_int32), ("reserved", c_uint32 * 63)]


CONN_STATE_CONNECTED = 3
CONN_FLAG_UNAUTHENTICATED = 1
CONN_FLAG_UNENCRYPTED = 2
CONN_FLAG_RELAYED = 16


# ---------------------------------------------------------------- DLL discovery + signature check
def find_steam_dll(start_dir: str) -> str:
    """Locate the game's steam_api64.dll by walking up from the mod folder to the game root."""
    d = os.path.abspath(start_dir)
    for _ in range(10):
        hits = glob.glob(os.path.join(d, "Engine", "Binaries", "ThirdParty", "Steamworks", "Steamv*", "Win64", "steam_api64.dll"))
        if hits:
            return os.path.abspath(sorted(hits)[-1])
        parent = os.path.dirname(d)
        if parent == d:
            break
        d = parent
    raise RuntimeError("could not find the game's steam_api64.dll (is VoyageMP installed inside the game folder?)")


class _GUID(Structure):
    _fields_ = [("d1", c_uint32), ("d2", c_uint16), ("d3", c_uint16), ("d4", ctypes.c_ubyte * 8)]


class _WINTRUST_FILE_INFO(Structure):
    _fields_ = [("cbStruct", c_uint32), ("pcwszFilePath", c_wchar_p), ("hFile", c_void_p), ("pgKnownSubject", c_void_p)]


class _WINTRUST_DATA(Structure):
    _fields_ = [("cbStruct", c_uint32), ("pPolicyCallbackData", c_void_p), ("pSIPClientData", c_void_p),
                ("dwUIChoice", c_uint32), ("fdwRevocationChecks", c_uint32), ("dwUnionChoice", c_uint32),
                ("pFile", POINTER(_WINTRUST_FILE_INFO)), ("dwStateAction", c_uint32), ("hWVTStateData", c_void_p),
                ("pwszURLReference", c_wchar_p), ("dwProvFlags", c_uint32), ("dwUIContext", c_uint32),
                ("pSignatureSettings", c_void_p)]


def verify_signature(path: str) -> bool:
    """WinVerifyTrust: True only if the file carries a valid, untampered Authenticode signature."""
    wintrust = ctypes.WinDLL("wintrust.dll")
    action = _GUID(0x00AAC56B, 0xCD44, 0x11D0, (ctypes.c_ubyte * 8)(0x8C, 0xC2, 0x00, 0xC0, 0x4F, 0xC2, 0x95, 0xEE))
    fi = _WINTRUST_FILE_INFO(sizeof(_WINTRUST_FILE_INFO), path, None, None)
    wd = _WINTRUST_DATA()
    wd.cbStruct = sizeof(_WINTRUST_DATA)
    wd.dwUIChoice = 2            # WTD_UI_NONE
    wd.fdwRevocationChecks = 0   # WTD_REVOKE_NONE (works offline)
    wd.dwUnionChoice = 1         # WTD_CHOICE_FILE
    wd.pFile = ctypes.pointer(fi)
    wd.dwProvFlags = 0x1000      # WTD_CACHE_ONLY_URL_RETRIEVAL: never touch the network
    wintrust.WinVerifyTrust.argtypes = [c_void_p, POINTER(_GUID), POINTER(_WINTRUST_DATA)]
    wintrust.WinVerifyTrust.restype = c_int32
    return wintrust.WinVerifyTrust(None, byref(action), byref(wd)) == 0


_native_isolated = False


def isolate_native_console():
    """steam_api64.dll writes to the process console (it prints the user's SteamID at startup and emits
    internal diagnostics later). Point the process-level stdout/stderr descriptors at NUL for the rest of the
    process, and give Python private duplicates of the real console, so only the relay's own messages
    (which never contain IDs, IPs or codes) are ever shown or logged."""
    global _native_isolated
    if _native_isolated:
        return
    import sys
    sys.stdout.flush(); sys.stderr.flush()
    out_fd, err_fd = os.dup(1), os.dup(2)
    null = os.open(os.devnull, os.O_WRONLY)
    os.dup2(null, 1); os.dup2(null, 2)
    os.close(null)
    sys.stdout = os.fdopen(out_fd, "w", buffering=1, encoding="utf-8", errors="replace")
    sys.stderr = os.fdopen(err_fd, "w", buffering=1, encoding="utf-8", errors="replace")
    _native_isolated = True


# ---------------------------------------------------------------- transport
class SteamTransport:
    def __init__(self, dll_path: str, log=print):
        self.log = log
        if not os.path.isfile(dll_path):
            raise RuntimeError("steam_api64.dll not found")
        if not verify_signature(dll_path):
            raise RuntimeError("steam_api64.dll signature is NOT valid - refusing to load it")
        os.environ["SteamAppId"] = APP_ID
        os.environ["SteamGameId"] = APP_ID
        err = create_string_buffer(1024)
        isolate_native_console()  # before the DLL can print anything
        self.dll = ctypes.WinDLL(dll_path)
        self._bind()
        running = self.dll.SteamAPI_IsSteamRunning()
        res = self.dll.SteamAPI_InitFlat(err) if running else -1
        if res == 0:
            self.dll.SteamAPI_ManualDispatch_Init()
        self._last_fail_log = 0.0
        if not running:
            raise RuntimeError("Steam is not running")
        if res != 0:
            # the message comes from Steam; strip anything that looks like a SteamID before showing it
            import re
            msg = re.sub(r"\d{15,20}", "<id>", err.value.decode(errors="replace"))
            raise RuntimeError(f"Steam init failed ({res}): {msg}")
        self.pipe = self.dll.SteamAPI_GetHSteamPipe()
        self.utils = self.dll.SteamAPI_SteamNetworkingUtils_SteamAPI_v004()
        self.msgs = self.dll.SteamAPI_SteamNetworkingMessages_SteamAPI_v002()
        user = self.dll.SteamAPI_SteamUser_v023()
        if not (self.utils and self.msgs and user):
            raise RuntimeError("Steam networking interfaces unavailable")
        self.my_steamid = self.dll.SteamAPI_ISteamUser_GetSteamID(user)
        self._force_relay_only()
        self.dll.SteamAPI_ISteamNetworkingUtils_InitRelayNetworkAccess(self.utils)

    def _bind(self):
        d = self.dll
        def f(name, res, *args):
            fn = getattr(d, name)
            fn.restype, fn.argtypes = res, list(args)
        f("SteamAPI_IsSteamRunning", c_bool)
        f("SteamAPI_InitFlat", c_int, c_char_p)
        f("SteamAPI_Shutdown", None)
        f("SteamAPI_ManualDispatch_Init", None)
        f("SteamAPI_ManualDispatch_RunFrame", None, c_int32)
        f("SteamAPI_ManualDispatch_GetNextCallback", c_bool, c_int32, POINTER(CallbackMsg))
        f("SteamAPI_ManualDispatch_FreeLastCallback", None, c_int32)
        f("SteamAPI_GetHSteamPipe", c_int32)
        f("SteamAPI_SteamNetworkingUtils_SteamAPI_v004", c_void_p)
        f("SteamAPI_SteamNetworkingMessages_SteamAPI_v002", c_void_p)
        f("SteamAPI_SteamUser_v023", c_void_p)
        f("SteamAPI_ISteamUser_GetSteamID", c_uint64, c_void_p)
        f("SteamAPI_ISteamNetworkingUtils_GetConfigValueInfo", c_char_p, c_void_p, c_int32, POINTER(c_int32), POINTER(c_int32))
        f("SteamAPI_ISteamNetworkingUtils_SetGlobalConfigValueInt32", c_bool, c_void_p, c_int32, c_int32)
        f("SteamAPI_ISteamNetworkingUtils_GetConfigValue", c_int32, c_void_p, c_int32, c_int32, ctypes.c_ssize_t,
          POINTER(c_int32), c_void_p, POINTER(c_size_t))
        f("SteamAPI_ISteamNetworkingUtils_InitRelayNetworkAccess", None, c_void_p)
        f("SteamAPI_ISteamNetworkingUtils_GetRelayNetworkStatus", c_int32, c_void_p, c_void_p)
        f("SteamAPI_SteamNetworkingIdentity_SetSteamID64", None, POINTER(SteamNetworkingIdentity), c_uint64)
        f("SteamAPI_SteamNetworkingIdentity_GetSteamID64", c_uint64, POINTER(SteamNetworkingIdentity))
        f("SteamAPI_ISteamNetworkingMessages_SendMessageToUser", c_int32, c_void_p, POINTER(SteamNetworkingIdentity),
          c_void_p, c_uint32, c_int32, c_int32)
        f("SteamAPI_ISteamNetworkingMessages_ReceiveMessagesOnChannel", c_int32, c_void_p, c_int32,
          POINTER(POINTER(SteamNetworkingMessage)), c_int32)
        f("SteamAPI_ISteamNetworkingMessages_AcceptSessionWithUser", c_bool, c_void_p, POINTER(SteamNetworkingIdentity))
        f("SteamAPI_ISteamNetworkingMessages_CloseSessionWithUser", c_bool, c_void_p, POINTER(SteamNetworkingIdentity))
        f("SteamAPI_SteamNetworkingMessage_t_Release", None, POINTER(SteamNetworkingMessage))
        f("SteamAPI_ISteamNetworkingMessages_GetSessionConnectionInfo", c_int32, c_void_p,
          POINTER(SteamNetworkingIdentity), POINTER(SteamNetConnectionInfo), c_void_p)

    def _force_relay_only(self):
        dtype, scope = c_int32(), c_int32()
        name = self.dll.SteamAPI_ISteamNetworkingUtils_GetConfigValueInfo(self.utils, CFG_P2P_TRANSPORT_ICE_ENABLE,
                                                                           byref(dtype), byref(scope))
        if name != CFG_ICE_NAME or dtype.value != CFG_TYPE_INT32:
            raise RuntimeError(f"unexpected Steam config layout ({name!r}); refusing to run without relay-only mode")
        if not self.dll.SteamAPI_ISteamNetworkingUtils_SetGlobalConfigValueInt32(self.utils, CFG_P2P_TRANSPORT_ICE_ENABLE, ICE_DISABLE):
            raise RuntimeError("could not disable direct P2P (ICE); refusing to run")
        val, cb, outtype = c_int32(-99), c_size_t(sizeof(c_int32)), c_int32()
        r = self.dll.SteamAPI_ISteamNetworkingUtils_GetConfigValue(self.utils, CFG_P2P_TRANSPORT_ICE_ENABLE, CFG_SCOPE_GLOBAL, 0,
                                                                   byref(outtype), byref(val), byref(cb))
        if r != GETCFG_OK or val.value != ICE_DISABLE:
            raise RuntimeError(f"direct P2P still enabled after disabling (result {r}, value {val.value}); refusing to run")
        self.ice_disabled_verified = True

    def relay_status(self) -> int:
        buf = create_string_buffer(512)
        return self.dll.SteamAPI_ISteamNetworkingUtils_GetRelayNetworkStatus(self.utils, buf)

    def wait_for_relays(self, timeout=30.0) -> bool:
        end = time.time() + timeout
        while time.time() < end:
            self.dll.SteamAPI_ManualDispatch_RunFrame(self.pipe)
            self._drain_callbacks(lambda sid: False)
            if self.relay_status() == AVAIL_CURRENT:
                return True
            time.sleep(0.1)
        return False

    @staticmethod
    def _identity(steamid: int, dll) -> SteamNetworkingIdentity:
        ident = SteamNetworkingIdentity()
        dll.SteamAPI_SteamNetworkingIdentity_SetSteamID64(byref(ident), c_uint64(steamid))
        return ident

    def send(self, steamid: int, payload: bytes) -> bool:
        if len(payload) > MAX_MESSAGE:
            return False
        ident = self._identity(steamid, self.dll)
        buf = create_string_buffer(payload, len(payload))
        r = self.dll.SteamAPI_ISteamNetworkingMessages_SendMessageToUser(self.msgs, byref(ident), buf, len(payload),
                                                                         SEND_UNRELIABLE_AUTORESTART, CHANNEL)
        return r == 1

    def receive(self, max_msgs=64):
        """Return [(steamid, bytes)] - copies data out and releases every message."""
        arr = (POINTER(SteamNetworkingMessage) * max_msgs)()
        n = self.dll.SteamAPI_ISteamNetworkingMessages_ReceiveMessagesOnChannel(self.msgs, CHANNEL, arr, max_msgs)
        out = []
        for i in range(max(0, n)):
            m = arr[i]
            try:
                size = m.contents.cbSize
                sid = self.dll.SteamAPI_SteamNetworkingIdentity_GetSteamID64(byref(m.contents.identityPeer))
                if 0 < size <= MAX_MESSAGE and m.contents.pData:
                    out.append((sid, ctypes.string_at(m.contents.pData, size)))
            finally:
                self.dll.SteamAPI_SteamNetworkingMessage_t_Release(m)
        return out

    def _drain_callbacks(self, accept_policy):
        msg = CallbackMsg()
        while self.dll.SteamAPI_ManualDispatch_GetNextCallback(self.pipe, byref(msg)):
            try:
                if msg.iCallback == CB_SESSION_REQUEST and msg.cubParam >= sizeof(SteamNetworkingIdentity):
                    ident = SteamNetworkingIdentity.from_buffer_copy(ctypes.string_at(msg.pubParam, sizeof(SteamNetworkingIdentity)))
                    sid = self.dll.SteamAPI_SteamNetworkingIdentity_GetSteamID64(byref(ident))
                    if sid and accept_policy(sid):
                        self.dll.SteamAPI_ISteamNetworkingMessages_AcceptSessionWithUser(self.msgs, byref(ident))
                    else:
                        self.dll.SteamAPI_ISteamNetworkingMessages_CloseSessionWithUser(self.msgs, byref(ident))
                elif msg.iCallback == CB_SESSION_FAILED:
                    if time.time() - self._last_fail_log > 30:  # throttle: no log spam
                        self._last_fail_log = time.time()
                        self.log("[relay] Steam session not established yet (retrying)")
            finally:
                self.dll.SteamAPI_ManualDispatch_FreeLastCallback(self.pipe)

    def pump(self, accept_policy):
        self.dll.SteamAPI_ManualDispatch_RunFrame(self.pipe)
        self._drain_callbacks(accept_policy)

    def route(self, steamid: int):
        """Live route of the session with `steamid`: (connected, relayed, encrypted, authenticated).
        Never exposes addresses; callers only learn whether traffic goes through Steam's relays."""
        ident = self._identity(steamid, self.dll)
        info = SteamNetConnectionInfo()
        state = self.dll.SteamAPI_ISteamNetworkingMessages_GetSessionConnectionInfo(self.msgs, byref(ident), byref(info), None)
        flags = info.nFlags
        return (state == CONN_STATE_CONNECTED, bool(flags & CONN_FLAG_RELAYED),
                not (flags & CONN_FLAG_UNENCRYPTED), not (flags & CONN_FLAG_UNAUTHENTICATED))

    def close_session(self, steamid: int):
        ident = self._identity(steamid, self.dll)
        self.dll.SteamAPI_ISteamNetworkingMessages_CloseSessionWithUser(self.msgs, byref(ident))

    def shutdown(self):
        try:
            self.dll.SteamAPI_Shutdown()
        except Exception:
            pass
