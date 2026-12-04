using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Serialization;
using Osmium.Core.Helpers;

namespace Osmium.Core.Models;

public sealed class NetworkSettings
{
    public const string DefaultSignalingServerUrl = "wss://api.osmiumremote.org";
    private const string LegacyOfficialSignalingHost = "osmium.fufu.skin";
    private static readonly byte[] TurnEntropy = Encoding.UTF8.GetBytes("Osmium.Network.TurnCredential.v1");

    public static string MigrateLegacySignalingUrl(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return DefaultSignalingServerUrl;
        string trimmed = raw.Trim();
        string probe = trimmed.Contains("://", StringComparison.Ordinal) ? trimmed : "wss://" + trimmed;
        if (Uri.TryCreate(probe, UriKind.Absolute, out var uri) &&
            string.Equals(uri.Host, LegacyOfficialSignalingHost, StringComparison.OrdinalIgnoreCase))
        {
            return DefaultSignalingServerUrl;
        }

        return trimmed;
    }

    public string SignalingServerUrl { get; set; } = DefaultSignalingServerUrl;

    public bool PreferTailscale { get; set; } = true;

    public bool EnableConnectionDiagnostics { get; set; } = true;

    /// <summary>
    /// Persistent local UDP port (51200-59999) reused across launches for UPnP IGD and firewall stability.
    /// 0 means auto-assign once and save.
    /// </summary>
    public int PersistentDirectUdpPort { get; set; } = 0;

    /// <summary>
    /// Automatically discover the home router via UPnP IGD and map the persistent UDP port.
    /// </summary>
    public bool AutoUpnpPortMapping { get; set; } = true;

    /// <summary>
    /// Automatically ensure Windows Firewall inbound allow rules exist when elevated or during one-click setup.
    /// </summary>
    public bool AutoConfigureFirewall { get; set; } = true;

    public List<string> StunServerUrls { get; set; } = [];

    public List<string> TurnServerUrls { get; set; } = [];

    public string TurnUsername { get; set; } = string.Empty;

    [JsonIgnore]
    public string TurnPassword
    {
        get => DecryptTurnPassword();
        set => EncryptedTurnPassword = string.IsNullOrEmpty(value)
            ? string.Empty
            : ProtectTurnPassword(value);
    }

    public string EncryptedTurnPassword { get; set; } = string.Empty;

    [JsonIgnore]
    public bool HasTurnCredentials =>
        !string.IsNullOrWhiteSpace(TurnUsername) && !string.IsNullOrWhiteSpace(TurnPassword);

    [JsonIgnore]
    public bool HasConfiguredTurnServers =>
        HasTurnCredentials && TurnServerUrls.Any(IsTurnServerUrl);

    public static bool IsValidSignalingUrl(string? value)
    {
        if (string.IsNullOrWhiteSpace(value)) return false;
        if (!Uri.TryCreate(value.Trim(), UriKind.Absolute, out var uri)) return false;
        if (uri.Scheme != Uri.UriSchemeWs && uri.Scheme != Uri.UriSchemeWss) return false;
        if (string.IsNullOrEmpty(uri.Host) || !string.IsNullOrEmpty(uri.UserInfo) ||
            !string.IsNullOrEmpty(uri.Query) || !string.IsNullOrEmpty(uri.Fragment))
        {
            return false;
        }

        return uri.Port is -1 or (> 0 and <= 65535);
    }

    public static bool IsStunServerUrl(string? value)
    {
        return TryParseIceServerUri(value, out string scheme, out _, out _, out string query) &&
               query.Length == 0 &&
               (string.Equals(scheme, "stun", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(scheme, "stuns", StringComparison.OrdinalIgnoreCase));
    }

    public static bool IsTurnServerUrl(string? value)
    {
        return TryParseIceServerUri(value, out string scheme, out _, out _, out _) &&
               (string.Equals(scheme, "turn", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(scheme, "turns", StringComparison.OrdinalIgnoreCase));
    }

    public static bool IsValidIceServerUrl(string? value)
    {
        return TryParseIceServerUri(value, out _, out _, out _, out _);
    }

    public static bool TryParseStunEndpoint(string? value, out string host, out ushort port)
    {
        host = string.Empty;
        port = 0;
        if (!TryParseIceServerUri(value, out string scheme, out string parsedHost, out ushort parsedPort, out string query))
        {
            return false;
        }

        if (query.Length != 0 ||
            (!string.Equals(scheme, "stun", StringComparison.OrdinalIgnoreCase) &&
             !string.Equals(scheme, "stuns", StringComparison.OrdinalIgnoreCase)))
        {
            return false;
        }

        host = parsedHost;
        port = parsedPort;
        return true;
    }

    private static bool TryParseIceServerUri(
        string? value,
        out string scheme,
        out string host,
        out ushort port,
        out string query)
    {
        scheme = string.Empty;
        host = string.Empty;
        port = 0;
        query = string.Empty;

        if (string.IsNullOrWhiteSpace(value)) return false;
        string trimmed = value.Trim();
        if (trimmed.Contains('@', StringComparison.Ordinal) ||
            trimmed.Contains('#', StringComparison.Ordinal))
        {
            return false;
        }

        int colonIdx = trimmed.IndexOf(':');
        if (colonIdx <= 0) return false;

        string candidateScheme = trimmed[..colonIdx];
        bool isStun = string.Equals(candidateScheme, "stun", StringComparison.OrdinalIgnoreCase) ||
                      string.Equals(candidateScheme, "stuns", StringComparison.OrdinalIgnoreCase);
        bool isTurn = string.Equals(candidateScheme, "turn", StringComparison.OrdinalIgnoreCase) ||
                      string.Equals(candidateScheme, "turns", StringComparison.OrdinalIgnoreCase);
        if (!isStun && !isTurn) return false;

        string rest = trimmed[(colonIdx + 1)..];
        if (rest.StartsWith("//", StringComparison.Ordinal))
        {
            rest = rest[2..];
        }
        else if (rest.StartsWith("/", StringComparison.Ordinal))
        {
            return false;
        }

        if (string.IsNullOrWhiteSpace(rest)) return false;
        if (!Uri.TryCreate("http://" + rest, UriKind.Absolute, out var authorityUri))
        {
            return false;
        }

        if (string.IsNullOrWhiteSpace(authorityUri.Host) ||
            !string.IsNullOrEmpty(authorityUri.UserInfo) ||
            !string.IsNullOrEmpty(authorityUri.Fragment))
        {
            return false;
        }

        if (!string.IsNullOrEmpty(authorityUri.AbsolutePath) && authorityUri.AbsolutePath != "/")
        {
            return false;
        }

        bool isTls = string.Equals(candidateScheme, "stuns", StringComparison.OrdinalIgnoreCase) ||
                     string.Equals(candidateScheme, "turns", StringComparison.OrdinalIgnoreCase);
        int defaultPort = isTls ? 5349 : 3478;
        bool hasExplicitPort = rest.Split('?')[0].Contains(':', StringComparison.Ordinal) &&
                               (!rest.StartsWith('[') || rest.Split('?')[0].Contains("]:", StringComparison.Ordinal));
        int resolvedPort = hasExplicitPort ? authorityUri.Port : defaultPort;
        if (resolvedPort is <= 0 or > 65535) return false;

        string rawQuery = authorityUri.Query.TrimStart('?');
        if (rawQuery.Length > 0)
        {
            if (!isTurn) return false;
            if (!string.Equals(rawQuery, "transport=udp", StringComparison.OrdinalIgnoreCase) &&
                !string.Equals(rawQuery, "transport=tcp", StringComparison.OrdinalIgnoreCase) &&
                !string.Equals(rawQuery, "transport=tls", StringComparison.OrdinalIgnoreCase))
            {
                return false;
            }
        }

        scheme = candidateScheme.ToLowerInvariant();
        host = authorityUri.Host;
        port = (ushort)resolvedPort;
        query = rawQuery;
        return true;
    }

    public bool TryGetPrimaryStunEndpoint(out string host, out ushort port)
    {
        foreach (string? url in StunServerUrls)
        {
            if (TryParseStunEndpoint(url, out host, out port))
            {
                return true;
            }
        }

        host = string.Empty;
        port = 0;
        return false;
    }

    private static string ProtectTurnPassword(string value)
    {
        byte[] plain = Encoding.UTF8.GetBytes(value);
        try
        {
            byte[]? cipher = DpapiStorageHelper.ProtectBytes(
                plain,
                TurnEntropy,
                "OsmiumTurnCredential",
                localMachineScope: true);
            if (cipher == null || cipher.Length == 0)
            {
                cipher = DpapiStorageHelper.ProtectBytes(
                    plain,
                    TurnEntropy,
                    "OsmiumTurnCredential",
                    localMachineScope: false);
            }

            return cipher is { Length: > 0 } ? Convert.ToBase64String(cipher) : string.Empty;
        }
        finally
        {
            CryptographicOperations.ZeroMemory(plain);
        }
    }

    private string DecryptTurnPassword()
    {
        if (string.IsNullOrEmpty(EncryptedTurnPassword)) return string.Empty;
        try
        {
            byte[] cipher = Convert.FromBase64String(EncryptedTurnPassword);
            byte[]? plain = DpapiStorageHelper.UnprotectBytes(cipher, TurnEntropy);
            if (plain == null || plain.Length == 0) return string.Empty;
            try
            {
                return Encoding.UTF8.GetString(plain);
            }
            finally
            {
                CryptographicOperations.ZeroMemory(plain);
            }
        }
        catch (FormatException)
        {
            return string.Empty;
        }
    }
}
