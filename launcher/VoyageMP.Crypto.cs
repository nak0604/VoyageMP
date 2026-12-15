// VoyageMP launcher - session codes and the encrypted, authenticated channel.
// Byte-for-byte the same protocol as the original relay.py ("VMP2"):
//   keys:    HKDF-SHA256(secret, salt = "VoyageMP relay v2" + bind, info = "enc c2h" | "mac c2h" | "enc h2c" | "mac h2c")
//   packet:  header = "VMP2" | direction (1 byte) | counter (uint64, big endian, microseconds, strictly increasing)
//            ciphertext = plaintext XOR HMAC-SHA256(enc_key, header | block_index_be32) keystream
//            tag = HMAC-SHA256(mac_key, header | ciphertext)[0..16]   (encrypt-then-MAC)
//   replay:  a packet is accepted only if its counter is higher than every earlier one in that direction.
// Written for C# 5 / .NET Framework 4 so Windows PowerShell can compile it on the player's PC.
using System;
using System.Collections.Generic;
using System.Security.Cryptography;
using System.Text;

namespace VoyageMP
{
    public static class Crypto
    {
        public static byte[] Hmac(byte[] key, byte[] data)
        {
            using (var h = new HMACSHA256(key)) return h.ComputeHash(data);
        }

        public static byte[] Concat(params byte[][] parts)
        {
            int n = 0;
            foreach (var p in parts) n += p.Length;
            var r = new byte[n];
            int o = 0;
            foreach (var p in parts) { Buffer.BlockCopy(p, 0, r, o, p.Length); o += p.Length; }
            return r;
        }

        public static byte[] Ascii(string s) { return Encoding.ASCII.GetBytes(s); }

        public static byte[] BE32(uint v) { return new byte[] { (byte)(v >> 24), (byte)(v >> 16), (byte)(v >> 8), (byte)v }; }

        public static byte[] BE64(ulong v)
        {
            var b = new byte[8];
            for (int i = 7; i >= 0; i--) { b[i] = (byte)v; v >>= 8; }
            return b;
        }

        public static ulong ReadBE64(byte[] b, int o)
        {
            ulong v = 0;
            for (int i = 0; i < 8; i++) v = (v << 8) | b[o + i];
            return v;
        }

        public static byte[] Hkdf(byte[] ikm, byte[] salt, byte[] info, int length)
        {
            byte[] prk = Hmac(salt, ikm);
            var outp = new List<byte>();
            byte[] block = new byte[0];
            int i = 1;
            while (outp.Count < length)
            {
                block = Hmac(prk, Concat(block, info, new byte[] { (byte)i }));
                outp.AddRange(block);
                i++;
            }
            return outp.GetRange(0, length).ToArray();
        }

        public static byte[] Keystream(byte[] key, byte[] header, int n)
        {
            var r = new byte[n];
            int pos = 0;
            uint block = 0;
            using (var h = new HMACSHA256(key))
            {
                while (pos < n)
                {
                    byte[] blk = h.ComputeHash(Concat(header, BE32(block)));
                    int c = Math.Min(blk.Length, n - pos);
                    Buffer.BlockCopy(blk, 0, r, pos, c);
                    pos += c;
                    block++;
                }
            }
            return r;
        }

        public static bool ConstantTimeEquals(byte[] a, byte[] b)
        {
            if (a.Length != b.Length) return false;
            int d = 0;
            for (int i = 0; i < a.Length; i++) d |= a[i] ^ b[i];
            return d == 0;
        }

        public static byte[] RandomBytes(int n)
        {
            var b = new byte[n];
            using (var rng = new RNGCryptoServiceProvider()) rng.GetBytes(b);
            return b;
        }

        public static string Sha256Hex(byte[] data)
        {
            using (var s = SHA256.Create()) return Hex(s.ComputeHash(data));
        }

        public static string Hex(byte[] b)
        {
            var sb = new StringBuilder(b.Length * 2);
            foreach (var x in b) sb.Append(x.ToString("x2"));
            return sb.ToString();
        }
    }

    public sealed class Channel
    {
        public const byte C2H = 1, H2C = 2;
        public const int HeaderSize = 13, TagLen = 16, MaxDatagram = 4096;
        static readonly byte[] Proto = Crypto.Ascii("VMP2");
        static readonly long UnixEpochTicks = new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc).Ticks;

        readonly byte[][] encKey = new byte[3][];
        readonly byte[][] macKey = new byte[3][];
        readonly ulong[] lastCounter = new ulong[3];
        ulong sendCounter;
        readonly object gate = new object();

        // bind ties the keys to the session context (the host's SteamID in Steam mode).
        public Channel(byte[] secret, byte[] bind)
        {
            byte[] salt = Crypto.Concat(Crypto.Ascii("VoyageMP relay v2"), bind ?? new byte[0]);
            encKey[C2H] = Crypto.Hkdf(secret, salt, Crypto.Ascii("enc c2h"), 32);
            macKey[C2H] = Crypto.Hkdf(secret, salt, Crypto.Ascii("mac c2h"), 32);
            encKey[H2C] = Crypto.Hkdf(secret, salt, Crypto.Ascii("enc h2c"), 32);
            macKey[H2C] = Crypto.Hkdf(secret, salt, Crypto.Ascii("mac h2c"), 32);
        }

        ulong NextCounter()
        {
            ulong us = (ulong)((DateTime.UtcNow.Ticks - UnixEpochTicks) / 10);   // microseconds
            ulong c = Math.Max(us, sendCounter + 1);
            sendCounter = c;
            return c;
        }

        public byte[] Seal(byte direction, byte[] payload)
        {
            lock (gate)
            {
                byte[] header = Crypto.Concat(Proto, new byte[] { direction }, Crypto.BE64(NextCounter()));
                byte[] ks = Crypto.Keystream(encKey[direction], header, payload.Length);
                var ct = new byte[payload.Length];
                for (int i = 0; i < ct.Length; i++) ct[i] = (byte)(payload[i] ^ ks[i]);
                byte[] tag = Crypto.Hmac(macKey[direction], Crypto.Concat(header, ct));
                var outp = new byte[HeaderSize + ct.Length + TagLen];
                Buffer.BlockCopy(header, 0, outp, 0, HeaderSize);
                Buffer.BlockCopy(ct, 0, outp, HeaderSize, ct.Length);
                Buffer.BlockCopy(tag, 0, outp, HeaderSize + ct.Length, TagLen);
                return outp;
            }
        }

        // Plaintext, or null if the packet is not authentic and fresh. Never throws on bad input.
        public byte[] Open(byte expectedDirection, byte[] data)
        {
            try
            {
                if (data == null || data.Length < HeaderSize + TagLen || data.Length > MaxDatagram) return null;
                for (int i = 0; i < 4; i++) if (data[i] != Proto[i]) return null;
                byte direction = data[4];
                if (direction != expectedDirection || (direction != C2H && direction != H2C)) return null;
                ulong counter = Crypto.ReadBE64(data, 5);
                int ctLen = data.Length - HeaderSize - TagLen;
                var header = new byte[HeaderSize];
                Buffer.BlockCopy(data, 0, header, 0, HeaderSize);
                var ct = new byte[ctLen];
                Buffer.BlockCopy(data, HeaderSize, ct, 0, ctLen);
                var tag = new byte[TagLen];
                Buffer.BlockCopy(data, HeaderSize + ctLen, tag, 0, TagLen);
                byte[] expect = Crypto.Hmac(macKey[direction], Crypto.Concat(header, ct));
                var expect16 = new byte[TagLen];
                Buffer.BlockCopy(expect, 0, expect16, 0, TagLen);
                if (!Crypto.ConstantTimeEquals(expect16, tag)) return null;
                lock (gate)
                {
                    if (counter <= lastCounter[direction]) return null;   // replay or reordering
                    lastCounter[direction] = counter;
                }
                byte[] ks = Crypto.Keystream(encKey[direction], header, ctLen);
                var pt = new byte[ctLen];
                for (int i = 0; i < ctLen; i++) pt[i] = (byte)(ct[i] ^ ks[i]);
                return pt;
            }
            catch
            {
                return null;
            }
        }
    }

    // Session codes: base32 (RFC 4648, no padding) in groups of five letters.
    //   direct UDP: 128-bit secret (26 characters)
    //   Steam:      host SteamID (8 bytes, needed to reach the host via Steam) + 128-bit secret (39 characters)
    public static class Codes
    {
        public const int SecretLen = 16;
        const string Alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";

        static string Base32(byte[] data)
        {
            var sb = new StringBuilder();
            int buffer = 0, bits = 0;
            foreach (byte b in data)
            {
                buffer = (buffer << 8) | b;
                bits += 8;
                while (bits >= 5) { sb.Append(Alphabet[(buffer >> (bits - 5)) & 31]); bits -= 5; }
            }
            if (bits > 0) sb.Append(Alphabet[(buffer << (5 - bits)) & 31]);
            return sb.ToString();
        }

        static byte[] Unbase32(string s)
        {
            var outp = new List<byte>();
            int buffer = 0, bits = 0;
            foreach (char ch in s)
            {
                int v = Alphabet.IndexOf(ch);
                if (v < 0) return null;
                buffer = (buffer << 5) | v;
                bits += 5;
                if (bits >= 8) { outp.Add((byte)(buffer >> (bits - 8))); bits -= 8; }
                buffer &= (1 << bits) - 1;
            }
            return outp.ToArray();
        }

        static string Format(byte[] raw)
        {
            string b32 = Base32(raw);
            var parts = new List<string>();
            for (int i = 0; i < b32.Length; i += 5) parts.Add(b32.Substring(i, Math.Min(5, b32.Length - i)));
            return string.Join("-", parts.ToArray());
        }

        static string Clean(string code)
        {
            var sb = new StringBuilder();
            foreach (char ch in (code ?? "").ToUpperInvariant()) if (char.IsLetterOrDigit(ch) && ch < 128) sb.Append(ch);
            return sb.ToString();
        }

        public static string NewUdpCode() { return Format(Crypto.RandomBytes(SecretLen)); }

        public static byte[] ParseUdpCode(string code)
        {
            string s = Clean(code);
            byte[] raw = s.Length == 26 ? Unbase32(s) : null;
            if (raw == null || raw.Length != SecretLen) throw new FormatException("direct-UDP session code must contain 26 letters/digits");
            return raw;
        }

        public static string NewSteamCode(ulong hostSteamId)
        {
            return Format(Crypto.Concat(Crypto.BE64(hostSteamId), Crypto.RandomBytes(SecretLen)));
        }

        public static void ParseSteamCode(string code, out ulong hostSteamId, out byte[] secret)
        {
            string s = Clean(code);
            byte[] raw = s.Length == 39 ? Unbase32(s) : null;
            if (raw == null || raw.Length != 8 + SecretLen) throw new FormatException("Steam session code must contain 39 letters/digits");
            hostSteamId = Crypto.ReadBE64(raw, 0);
            if (hostSteamId == 0) throw new FormatException("invalid session code");
            secret = new byte[SecretLen];
            Buffer.BlockCopy(raw, 8, secret, 0, SecretLen);
        }
    }
}
