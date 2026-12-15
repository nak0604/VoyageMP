// VoyageMP launcher - Steam transport: messages through Steam Datagram Relay, IP addresses hidden.
// Same guarantees as the original steam_transport.py; the launcher refuses to use Steam otherwise:
//   * the game's own steam_api64.dll is used (never shipped with VoyageMP); it must lie inside the game
//     folder and carry a valid Authenticode signature;
//   * direct peer-to-peer (ICE) is DISABLED, verified by config name and read back, so all traffic goes through
//     Valve's relays and neither player learns the other's IP address;
//   * the DLL prints the user's SteamID to the process console: stdout/stderr point at NUL before it loads;
//   * SteamIDs are never written to logs.
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

namespace VoyageMP
{
    public sealed class SteamTransport : IDisposable
    {
        const string AppId = "1783560";   // The Last Caretaker
        const int CfgIceEnable = 104;
        const string CfgIceName = "P2P_Transport_ICE_Enable";
        const int CfgScopeGlobal = 1, CfgTypeInt32 = 1, GetCfgOk = 1, IceDisable = 0;
        const int SendUnreliableAutoRestart = 0 | 32;
        public const int AvailCurrent = 100;
        const int CbSessionRequest = 1251, CbSessionFailed = 1252;
        const int Channel0 = 0;
        public const int MaxMessage = 4096;
        const int IdentitySize = 136;                       // SteamNetworkingIdentity (pack 1)
        const int MsgDataOffset = 0, MsgSizeOffset = 8, MsgIdentityOffset = 16;   // SteamNetworkingMessage_t
        const int InfoSize = 696, InfoStateOffset = 176, InfoFlagsOffset = 440;  // SteamNetConnectionInfo_t
        const int ConnStateConnected = 3, FlagUnauthenticated = 1, FlagUnencrypted = 2, FlagRelayed = 16;

        // ---------------------------------------------------------------- native plumbing
        [DllImport("kernel32", SetLastError = true, CharSet = CharSet.Unicode)] static extern IntPtr LoadLibraryW(string path);
        [DllImport("kernel32", CharSet = CharSet.Ansi)] static extern IntPtr GetProcAddress(IntPtr mod, string name);
        [DllImport("kernel32")] static extern bool SetStdHandle(int which, IntPtr handle);
        [DllImport("kernel32", CharSet = CharSet.Unicode)]
        static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sec, uint disposition, uint flags, IntPtr template);

        [StructLayout(LayoutKind.Sequential)]
        struct CallbackMsg { public int hSteamUser; public int iCallback; public IntPtr pubParam; public int cubParam; }

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] [return: MarshalAs(UnmanagedType.I1)] delegate bool DBool();
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DInitFlat(IntPtr err);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate void DVoid();
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate void DVoidInt(int a);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] [return: MarshalAs(UnmanagedType.I1)] delegate bool DNextCb(int pipe, ref CallbackMsg msg);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DInt();
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate IntPtr DPtr();
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate ulong DU64Ptr(IntPtr self);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate IntPtr DCfgInfo(IntPtr self, int value, out int dataType, out int scope);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] [return: MarshalAs(UnmanagedType.I1)] delegate bool DSetCfgI32(IntPtr self, int value, int val);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DGetCfg(IntPtr self, int value, int scope, IntPtr scopeObj, out int outType, ref int result, ref UIntPtr cb);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate void DVoidPtr(IntPtr self);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DIntPtrPtr(IntPtr self, IntPtr a);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate void DSetSid(IntPtr identity, ulong sid);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate ulong DGetSid(IntPtr identity);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DSend(IntPtr self, IntPtr identity, IntPtr data, uint size, int flags, int channel);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DRecv(IntPtr self, int channel, [Out] IntPtr[] msgs, int max);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] [return: MarshalAs(UnmanagedType.I1)] delegate bool DSession(IntPtr self, IntPtr identity);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate void DRelease(IntPtr msg);
        [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int DConnInfo(IntPtr self, IntPtr identity, IntPtr info, IntPtr quickStatus);

        IntPtr lib;
        T Fn<T>(string name) where T : class
        {
            IntPtr p = GetProcAddress(lib, name);
            if (p == IntPtr.Zero) throw new InvalidOperationException("Steam API function missing: " + name);
            return Marshal.GetDelegateForFunctionPointer(p, typeof(T)) as T;
        }

        DVoid shutdown, manualInit; DVoidInt runFrame, freeLastCb; DNextCb nextCb;
        DCfgInfo cfgInfo; DSetCfgI32 setCfg; DGetCfg getCfg; DVoidPtr initRelay; DIntPtrPtr relayStatus;
        DSetSid setSid; DGetSid getSid; DSend send; DRecv recv; DSession accept, close; DRelease release; DConnInfo connInfo;

        IntPtr utils, msgs;
        int pipe;
        public ulong MySteamId { get; private set; }
        readonly Action<string> log;
        DateTime lastFailLog = DateTime.MinValue;
        readonly IntPtr identityBuf = Marshal.AllocHGlobal(IdentitySize);
        readonly IntPtr infoBuf = Marshal.AllocHGlobal(1024);
        static bool consoleIsolated;

        // ---------------------------------------------------------------- discovery and signature check
        public static string FindSteamDll(string gameDir)
        {
            string root = Path.Combine(gameDir, "Engine", "Binaries", "ThirdParty", "Steamworks");
            if (!Directory.Exists(root)) return null;
            var hits = new List<string>();
            foreach (string d in Directory.GetDirectories(root, "Steamv*"))
            {
                string f = Path.Combine(d, "Win64", "steam_api64.dll");
                if (File.Exists(f)) hits.Add(f);
            }
            hits.Sort(StringComparer.OrdinalIgnoreCase);
            return hits.Count > 0 ? hits[hits.Count - 1] : null;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct WinTrustFileInfo { public uint cbStruct; public string pcwszFilePath; public IntPtr hFile; public IntPtr pgKnownSubject; }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct WinTrustData
        {
            public uint cbStruct; public IntPtr pPolicyCallbackData; public IntPtr pSIPClientData; public uint dwUIChoice;
            public uint fdwRevocationChecks; public uint dwUnionChoice; public IntPtr pFile; public uint dwStateAction;
            public IntPtr hWVTStateData; public string pwszURLReference; public uint dwProvFlags; public uint dwUIContext;
            public IntPtr pSignatureSettings;
        }

        [DllImport("wintrust.dll", CharSet = CharSet.Unicode)]
        static extern int WinVerifyTrust(IntPtr hwnd, ref Guid action, ref WinTrustData data);

        // True only if the file carries a valid, untampered Authenticode signature (offline check).
        public static bool VerifySignature(string path)
        {
            var fi = new WinTrustFileInfo();
            fi.cbStruct = (uint)Marshal.SizeOf(typeof(WinTrustFileInfo));
            fi.pcwszFilePath = path;
            IntPtr pFi = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(WinTrustFileInfo)));
            try
            {
                Marshal.StructureToPtr(fi, pFi, false);
                var wd = new WinTrustData();
                wd.cbStruct = (uint)Marshal.SizeOf(typeof(WinTrustData));
                wd.dwUIChoice = 2;             // WTD_UI_NONE
                wd.fdwRevocationChecks = 0;    // WTD_REVOKE_NONE (works offline)
                wd.dwUnionChoice = 1;          // WTD_CHOICE_FILE
                wd.pFile = pFi;
                wd.dwStateAction = 0;
                wd.dwProvFlags = 0x1000;       // WTD_CACHE_ONLY_URL_RETRIEVAL: never touch the network
                var action = new Guid("00AAC56B-CD44-11D0-8CC2-00C04FC295EE");   // WINTRUST_ACTION_GENERIC_VERIFY_V2
                return WinVerifyTrust(IntPtr.Zero, ref action, ref wd) == 0;
            }
            finally
            {
                Marshal.DestroyStructure(pFi, typeof(WinTrustFileInfo));
                Marshal.FreeHGlobal(pFi);
            }
        }

        // The DLL writes to the process's standard output (including the user's SteamID). Point the process-level
        // stdout/stderr at NUL before it loads; the launcher's own messages go through its log, not the console.
        static void IsolateNativeConsole()
        {
            if (consoleIsolated) return;
            IntPtr nul = CreateFileW("NUL", 0x40000000 /* GENERIC_WRITE */, 3, IntPtr.Zero, 3 /* OPEN_EXISTING */, 0, IntPtr.Zero);
            if (nul != IntPtr.Zero && nul != new IntPtr(-1))
            {
                SetStdHandle(-11, nul);   // STD_OUTPUT_HANDLE
                SetStdHandle(-12, nul);   // STD_ERROR_HANDLE
            }
            consoleIsolated = true;
        }

        // ---------------------------------------------------------------- setup
        public SteamTransport(string dllPath, string gameDir, Action<string> log)
        {
            this.log = log ?? (s => { });
            if (dllPath == null || !File.Exists(dllPath)) throw new InvalidOperationException("the game's steam_api64.dll was not found");
            string full = Path.GetFullPath(dllPath);
            if (!full.StartsWith(Path.GetFullPath(gameDir).TrimEnd('\\') + "\\", StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("steam_api64.dll is not inside the game folder - refusing to load it");
            if (!VerifySignature(full)) throw new InvalidOperationException("steam_api64.dll signature is NOT valid - refusing to load it");
            Environment.SetEnvironmentVariable("SteamAppId", AppId);
            Environment.SetEnvironmentVariable("SteamGameId", AppId);
            IsolateNativeConsole();   // before the DLL can print anything
            lib = LoadLibraryW(full);
            if (lib == IntPtr.Zero) throw new InvalidOperationException("could not load steam_api64.dll");

            var isRunning = Fn<DBool>("SteamAPI_IsSteamRunning");
            var initFlat = Fn<DInitFlat>("SteamAPI_InitFlat");
            shutdown = Fn<DVoid>("SteamAPI_Shutdown");
            manualInit = Fn<DVoid>("SteamAPI_ManualDispatch_Init");
            runFrame = Fn<DVoidInt>("SteamAPI_ManualDispatch_RunFrame");
            nextCb = Fn<DNextCb>("SteamAPI_ManualDispatch_GetNextCallback");
            freeLastCb = Fn<DVoidInt>("SteamAPI_ManualDispatch_FreeLastCallback");
            var getPipe = Fn<DInt>("SteamAPI_GetHSteamPipe");
            var getUtils = Fn<DPtr>("SteamAPI_SteamNetworkingUtils_SteamAPI_v004");
            var getMsgs = Fn<DPtr>("SteamAPI_SteamNetworkingMessages_SteamAPI_v002");
            var getUser = Fn<DPtr>("SteamAPI_SteamUser_v023");
            var getMySid = Fn<DU64Ptr>("SteamAPI_ISteamUser_GetSteamID");
            cfgInfo = Fn<DCfgInfo>("SteamAPI_ISteamNetworkingUtils_GetConfigValueInfo");
            setCfg = Fn<DSetCfgI32>("SteamAPI_ISteamNetworkingUtils_SetGlobalConfigValueInt32");
            getCfg = Fn<DGetCfg>("SteamAPI_ISteamNetworkingUtils_GetConfigValue");
            initRelay = Fn<DVoidPtr>("SteamAPI_ISteamNetworkingUtils_InitRelayNetworkAccess");
            relayStatus = Fn<DIntPtrPtr>("SteamAPI_ISteamNetworkingUtils_GetRelayNetworkStatus");
            setSid = Fn<DSetSid>("SteamAPI_SteamNetworkingIdentity_SetSteamID64");
            getSid = Fn<DGetSid>("SteamAPI_SteamNetworkingIdentity_GetSteamID64");
            send = Fn<DSend>("SteamAPI_ISteamNetworkingMessages_SendMessageToUser");
            recv = Fn<DRecv>("SteamAPI_ISteamNetworkingMessages_ReceiveMessagesOnChannel");
            accept = Fn<DSession>("SteamAPI_ISteamNetworkingMessages_AcceptSessionWithUser");
            close = Fn<DSession>("SteamAPI_ISteamNetworkingMessages_CloseSessionWithUser");
            release = Fn<DRelease>("SteamAPI_SteamNetworkingMessage_t_Release");
            connInfo = Fn<DConnInfo>("SteamAPI_ISteamNetworkingMessages_GetSessionConnectionInfo");

            if (!isRunning()) throw new InvalidOperationException("Steam is not running");
            IntPtr err = Marshal.AllocHGlobal(1024);
            try
            {
                for (int i = 0; i < 1024; i++) Marshal.WriteByte(err, i, 0);
                int res = initFlat(err);
                if (res != 0)
                {
                    // the message comes from Steam; strip anything that looks like a SteamID before showing it
                    string m = Marshal.PtrToStringAnsi(err) ?? "";
                    m = System.Text.RegularExpressions.Regex.Replace(m, @"\d{15,20}", "<id>");
                    throw new InvalidOperationException("Steam init failed (" + res + "): " + m);
                }
            }
            finally { Marshal.FreeHGlobal(err); }
            manualInit();
            pipe = getPipe();
            utils = getUtils();
            msgs = getMsgs();
            IntPtr user = getUser();
            if (utils == IntPtr.Zero || msgs == IntPtr.Zero || user == IntPtr.Zero) throw new InvalidOperationException("Steam networking interfaces unavailable");
            MySteamId = getMySid(user);
            ForceRelayOnly();
            initRelay(utils);
        }

        void ForceRelayOnly()
        {
            int dtype, scope;
            IntPtr namePtr = cfgInfo(utils, CfgIceEnable, out dtype, out scope);
            string name = namePtr == IntPtr.Zero ? null : Marshal.PtrToStringAnsi(namePtr);
            if (name != CfgIceName || dtype != CfgTypeInt32)
                throw new InvalidOperationException("unexpected Steam config layout; refusing to run without relay-only mode");
            if (!setCfg(utils, CfgIceEnable, IceDisable)) throw new InvalidOperationException("could not disable direct P2P (ICE); refusing to run");
            int outType, val = -99;
            UIntPtr cb = new UIntPtr(4);
            int r = getCfg(utils, CfgIceEnable, CfgScopeGlobal, IntPtr.Zero, out outType, ref val, ref cb);
            if (r != GetCfgOk || val != IceDisable)
                throw new InvalidOperationException("direct P2P still enabled after disabling (result " + r + ", value " + val + "); refusing to run");
        }

        public int RelayStatus() { return relayStatus(utils, IntPtr.Zero); }

        public bool WaitForRelays(double seconds)
        {
            DateTime end = DateTime.UtcNow.AddSeconds(seconds);
            while (DateTime.UtcNow < end)
            {
                Pump(sid => false);
                if (RelayStatus() == AvailCurrent) return true;
                System.Threading.Thread.Sleep(100);
            }
            return false;
        }

        // ---------------------------------------------------------------- messaging
        void SetIdentity(ulong sid)
        {
            for (int i = 0; i < IdentitySize; i++) Marshal.WriteByte(identityBuf, i, 0);
            setSid(identityBuf, sid);
        }

        public bool Send(ulong sid, byte[] payload)
        {
            if (payload.Length > MaxMessage) return false;
            SetIdentity(sid);
            IntPtr buf = Marshal.AllocHGlobal(payload.Length);
            try
            {
                Marshal.Copy(payload, 0, buf, payload.Length);
                return send(msgs, identityBuf, buf, (uint)payload.Length, SendUnreliableAutoRestart, Channel0) == 1;
            }
            finally { Marshal.FreeHGlobal(buf); }
        }

        // Copies data out and releases every message.
        public List<KeyValuePair<ulong, byte[]>> Receive(int max)
        {
            var arr = new IntPtr[max];
            int n = recv(msgs, Channel0, arr, max);
            var outp = new List<KeyValuePair<ulong, byte[]>>();
            for (int i = 0; i < Math.Max(0, n); i++)
            {
                IntPtr m = arr[i];
                try
                {
                    int size = Marshal.ReadInt32(m, MsgSizeOffset);
                    IntPtr data = Marshal.ReadIntPtr(m, MsgDataOffset);
                    ulong sid = getSid(new IntPtr(m.ToInt64() + MsgIdentityOffset));
                    if (size > 0 && size <= MaxMessage && data != IntPtr.Zero)
                    {
                        var b = new byte[size];
                        Marshal.Copy(data, b, 0, size);
                        outp.Add(new KeyValuePair<ulong, byte[]>(sid, b));
                    }
                }
                finally { release(m); }
            }
            return outp;
        }

        public void Pump(Func<ulong, bool> acceptPolicy)
        {
            runFrame(pipe);
            var msg = new CallbackMsg();
            while (nextCb(pipe, ref msg))
            {
                try
                {
                    if (msg.iCallback == CbSessionRequest && msg.cubParam >= IdentitySize)
                    {
                        // copy the identity out of the callback before using it
                        var tmp = new byte[IdentitySize];
                        Marshal.Copy(msg.pubParam, tmp, 0, IdentitySize);
                        Marshal.Copy(tmp, 0, identityBuf, IdentitySize);
                        ulong sid = getSid(identityBuf);
                        if (sid != 0 && acceptPolicy(sid)) accept(msgs, identityBuf);
                        else close(msgs, identityBuf);
                    }
                    else if (msg.iCallback == CbSessionFailed)
                    {
                        if ((DateTime.UtcNow - lastFailLog).TotalSeconds > 30)
                        {
                            lastFailLog = DateTime.UtcNow;
                            log("Steam session not established yet (retrying)");
                        }
                    }
                }
                finally { freeLastCb(pipe); }
            }
        }

        // Live route of the session: never exposes addresses, only whether traffic goes through Steam's relays.
        public void Route(ulong sid, out bool connected, out bool relayed, out bool encrypted, out bool authenticated)
        {
            SetIdentity(sid);
            for (int i = 0; i < 1024; i++) Marshal.WriteByte(infoBuf, i, 0);
            int state = connInfo(msgs, identityBuf, infoBuf, IntPtr.Zero);
            int flags = Marshal.ReadInt32(infoBuf, InfoFlagsOffset);
            connected = state == ConnStateConnected;
            relayed = (flags & FlagRelayed) != 0;
            encrypted = (flags & FlagUnencrypted) == 0;
            authenticated = (flags & FlagUnauthenticated) == 0;
        }

        public void CloseSession(ulong sid)
        {
            SetIdentity(sid);
            close(msgs, identityBuf);
        }

        public void Dispose()
        {
            try { if (shutdown != null) shutdown(); } catch { }
        }
    }
}
