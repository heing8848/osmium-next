using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using Osmium.Core.Models;

namespace Osmium.Core.Services;

public sealed class PeerSavedCredentials
{
    public string DeviceId { get; init; } = string.Empty;
    public string? WindowsPassword { get; init; }
    public string? WindowsHelloPin { get; init; }
    public bool AutoUnlockOnLockScreen { get; init; }
    public string? AccessCode { get; init; }

    public bool HasWindowsPassword => !string.IsNullOrEmpty(WindowsPassword);
    public bool HasWindowsPin => !string.IsNullOrEmpty(WindowsHelloPin);
    public bool HasAnyWindowsSecret => HasWindowsPassword || HasWindowsPin;
    public bool HasAccessCode => !string.IsNullOrEmpty(AccessCode);

    public string? ResolveSecret(bool preferPin) =>
        preferPin
            ? (HasWindowsPin ? WindowsHelloPin : WindowsPassword)
            : (HasWindowsPassword ? WindowsPassword : WindowsHelloPin);

    public static bool ShouldPreferPin(string? authPromptKind, bool screenLocked, bool lockScreenPrefersPin)
        => RemoteSessionInputPolicy.ShouldPreferPinForAuthPrompt(authPromptKind, screenLocked, lockScreenPrefersPin);

    public (string? Secret, bool UsedPin) ResolveSecretForPrompt(
        string? authPromptKind,
        bool screenLocked,
        bool lockScreenPrefersPin)
        => RemoteSessionInputPolicy.ResolveWindowsCredentialForPrompt(
            WindowsPassword,
            WindowsHelloPin,
            authPromptKind,
            screenLocked,
            lockScreenPrefersPin);
}

public sealed class PeerCredentialStore
{
    private const uint CryptProtectUiForbidden = 0x1;
    private static readonly byte[] Entropy = Encoding.UTF8.GetBytes("OsmiumNext.LocalPeerCredentials.v1");

    private readonly object _lock = new();
    private readonly string _filePath;
    private readonly LoggingService? _log;
    private Dictionary<string, PersistedEntry> _entries = new(StringComparer.Ordinal);

    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        WriteIndented = true
    };

    private sealed class PersistedEntry
    {
        public string? ProtectedWindowsPasswordB64 { get; set; }
        public string? ProtectedWindowsHelloPinB64 { get; set; }
        public bool AutoUnlockOnLockScreen { get; set; }
        public string? ProtectedAccessCodeB64 { get; set; }
        public long UpdatedAtUtcMs { get; set; }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DataBlob
    {
        public int cbData;
        public IntPtr pbData;
    }

    [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool CryptProtectData(
        ref DataBlob pDataIn,
        string? szDataDescr,
        ref DataBlob pOptionalEntropy,
        IntPtr pvReserved,
        IntPtr pPromptStruct,
        uint dwFlags,
        out DataBlob pDataOut);

    [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool CryptUnprotectData(
        ref DataBlob pDataIn,
        IntPtr ppszDataDescr,
        ref DataBlob pOptionalEntropy,
        IntPtr pvReserved,
        IntPtr pPromptStruct,
        uint dwFlags,
        out DataBlob pDataOut);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr LocalFree(IntPtr hMem);

    public PeerCredentialStore(string dataDirectory, LoggingService? log = null)
    {
        _log = log;
        Directory.CreateDirectory(dataDirectory);
        _filePath = Path.Combine(dataDirectory, "peer_credentials.json");
        Load();
    }

    public PeerSavedCredentials Get(string deviceId)
    {
        string key = DeviceIdentity.NormalizeDeviceId(deviceId);
        if (string.IsNullOrEmpty(key)) return new PeerSavedCredentials();

        lock (_lock)
        {
            if (!_entries.TryGetValue(key, out var entry))
            {
                return new PeerSavedCredentials { DeviceId = key };
            }

            return new PeerSavedCredentials
            {
                DeviceId = key,
                WindowsPassword = UnprotectString(entry.ProtectedWindowsPasswordB64),
                WindowsHelloPin = UnprotectString(entry.ProtectedWindowsHelloPinB64),
                AutoUnlockOnLockScreen = entry.AutoUnlockOnLockScreen,
                AccessCode = UnprotectString(entry.ProtectedAccessCodeB64)
            };
        }
    }

    public bool HasWindowsPassword(string deviceId) => Get(deviceId).HasAnyWindowsSecret;

    public void SaveWindowsPassword(string deviceId, string password, bool autoUnlockOnLockScreen)
        => SaveWindowsCredentials(deviceId, password, null, autoUnlockOnLockScreen);

    public void SaveWindowsCredentials(string deviceId, string? password, string? pin, bool autoUnlockOnLockScreen)
    {
        string key = DeviceIdentity.NormalizeDeviceId(deviceId);
        if (string.IsNullOrEmpty(key)) return;

        lock (_lock)
        {
            if (!_entries.TryGetValue(key, out var entry))
            {
                entry = new PersistedEntry();
                _entries[key] = entry;
            }

            if (!string.IsNullOrEmpty(password))
            {
                entry.ProtectedWindowsPasswordB64 = ProtectString(password);
            }

            if (!string.IsNullOrEmpty(pin))
            {
                entry.ProtectedWindowsHelloPinB64 = ProtectString(pin);
            }

            entry.AutoUnlockOnLockScreen = autoUnlockOnLockScreen;
            entry.UpdatedAtUtcMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            SaveLocked();
        }
    }

    public void SetAutoUnlock(string deviceId, bool enabled)
    {
        string key = DeviceIdentity.NormalizeDeviceId(deviceId);
        if (string.IsNullOrEmpty(key)) return;

        lock (_lock)
        {
            if (!_entries.TryGetValue(key, out var entry))
            {
                entry = new PersistedEntry();
                _entries[key] = entry;
            }

            entry.AutoUnlockOnLockScreen = enabled;
            entry.UpdatedAtUtcMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            SaveLocked();
        }
    }

    public void ClearWindowsPassword(string deviceId)
    {
        string key = DeviceIdentity.NormalizeDeviceId(deviceId);
        if (string.IsNullOrEmpty(key)) return;

        lock (_lock)
        {
            if (!_entries.TryGetValue(key, out var entry)) return;
            entry.ProtectedWindowsPasswordB64 = null;
            entry.ProtectedWindowsHelloPinB64 = null;
            entry.AutoUnlockOnLockScreen = false;
            if (string.IsNullOrEmpty(entry.ProtectedAccessCodeB64))
            {
                _entries.Remove(key);
            }

            SaveLocked();
        }
    }

    public void SaveAccessCode(string deviceId, string accessCode)
    {
        string key = DeviceIdentity.NormalizeDeviceId(deviceId);
        if (string.IsNullOrEmpty(key)) return;

        string clean = (accessCode ?? string.Empty).Trim();
        lock (_lock)
        {
            if (string.IsNullOrEmpty(clean))
            {
                ClearAccessCodeLocked(key);
                return;
            }

            if (!_entries.TryGetValue(key, out var entry))
            {
                entry = new PersistedEntry();
                _entries[key] = entry;
            }

            entry.ProtectedAccessCodeB64 = ProtectString(clean);
            entry.UpdatedAtUtcMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            SaveLocked();
        }
    }

    public void ClearAccessCode(string deviceId)
    {
        string key = DeviceIdentity.NormalizeDeviceId(deviceId);
        if (string.IsNullOrEmpty(key)) return;
        lock (_lock)
        {
            ClearAccessCodeLocked(key);
        }
    }

    private void ClearAccessCodeLocked(string key)
    {
        if (!_entries.TryGetValue(key, out var entry)) return;
        entry.ProtectedAccessCodeB64 = null;
        if (string.IsNullOrEmpty(entry.ProtectedWindowsPasswordB64))
        {
            _entries.Remove(key);
        }

        SaveLocked();
    }

    private void Load()
    {
        lock (_lock)
        {
            try
            {
                if (!File.Exists(_filePath)) return;
                string json = File.ReadAllText(_filePath);
                var parsed = JsonSerializer.Deserialize<Dictionary<string, PersistedEntry>>(json);
                if (parsed != null)
                {
                    _entries = new Dictionary<string, PersistedEntry>(parsed, StringComparer.Ordinal);
                }
            }
            catch (Exception ex)
            {
                _log?.Warn($"PeerCredentialStore load failed: {ex.Message}");
            }
        }
    }

    private void SaveLocked()
    {
        try
        {
            string tmp = _filePath + ".tmp";
            string json = JsonSerializer.Serialize(_entries, JsonOpts);
            File.WriteAllText(tmp, json);
            File.Move(tmp, _filePath, overwrite: true);
        }
        catch (Exception ex)
        {
            _log?.Warn($"PeerCredentialStore save failed: {ex.Message}");
        }
    }

    private static string? ProtectString(string plainText)
    {
        if (string.IsNullOrEmpty(plainText)) return null;
        byte[] plainBytes = Encoding.UTF8.GetBytes(plainText);
        IntPtr inPtr = Marshal.AllocHGlobal(plainBytes.Length);
        IntPtr entPtr = Marshal.AllocHGlobal(Entropy.Length);
        DataBlob outBlob = default;
        try
        {
            Marshal.Copy(plainBytes, 0, inPtr, plainBytes.Length);
            Marshal.Copy(Entropy, 0, entPtr, Entropy.Length);

            var inBlob = new DataBlob { cbData = plainBytes.Length, pbData = inPtr };
            var entBlob = new DataBlob { cbData = Entropy.Length, pbData = entPtr };

            if (!CryptProtectData(ref inBlob, "OsmiumPeerCred", ref entBlob, IntPtr.Zero, IntPtr.Zero,
                    CryptProtectUiForbidden, out outBlob))
            {
                return null;
            }

            byte[] cipher = new byte[outBlob.cbData];
            Marshal.Copy(outBlob.pbData, cipher, 0, outBlob.cbData);
            return Convert.ToBase64String(cipher);
        }
        finally
        {
            Array.Clear(plainBytes, 0, plainBytes.Length);
            Marshal.FreeHGlobal(inPtr);
            Marshal.FreeHGlobal(entPtr);
            if (outBlob.pbData != IntPtr.Zero) LocalFree(outBlob.pbData);
        }
    }

    private static string? UnprotectString(string? cipherB64)
    {
        if (string.IsNullOrWhiteSpace(cipherB64)) return null;
        byte[] cipherBytes;
        try
        {
            cipherBytes = Convert.FromBase64String(cipherB64);
        }
        catch
        {
            return null;
        }

        if (cipherBytes.Length == 0) return null;

        IntPtr inPtr = Marshal.AllocHGlobal(cipherBytes.Length);
        IntPtr entPtr = Marshal.AllocHGlobal(Entropy.Length);
        DataBlob outBlob = default;
        try
        {
            Marshal.Copy(cipherBytes, 0, inPtr, cipherBytes.Length);
            Marshal.Copy(Entropy, 0, entPtr, Entropy.Length);

            var inBlob = new DataBlob { cbData = cipherBytes.Length, pbData = inPtr };
            var entBlob = new DataBlob { cbData = Entropy.Length, pbData = entPtr };

            if (!CryptUnprotectData(ref inBlob, IntPtr.Zero, ref entBlob, IntPtr.Zero, IntPtr.Zero,
                    CryptProtectUiForbidden, out outBlob))
            {
                return null;
            }

            byte[] plain = new byte[outBlob.cbData];
            Marshal.Copy(outBlob.pbData, plain, 0, outBlob.cbData);
            try
            {
                return Encoding.UTF8.GetString(plain);
            }
            finally
            {
                Array.Clear(plain, 0, plain.Length);
            }
        }
        finally
        {
            Marshal.FreeHGlobal(inPtr);
            Marshal.FreeHGlobal(entPtr);
            if (outBlob.pbData != IntPtr.Zero) LocalFree(outBlob.pbData);
        }
    }
}
