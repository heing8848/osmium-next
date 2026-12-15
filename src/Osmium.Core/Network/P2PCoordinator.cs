using System.Collections.Concurrent;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Serialization;
using Osmium.Core.Interop;
using Osmium.Core.Models;
using Osmium.Core.Services;

namespace Osmium.Core.Network;

public sealed class HostStatusDisplayDto
{
    [JsonPropertyName("index")]
    public int Index
    {
        get;
        set;
    }

    [JsonPropertyName("width")]
    public int Width
    {
        get;
        set;
    }

    [JsonPropertyName("height")]
    public int Height
    {
        get;
        set;
    }

    [JsonPropertyName("refreshRate")]
    public int RefreshRate
    {
        get;
        set;
    }

    [JsonPropertyName("isPrimary")]
    public bool IsPrimary
    {
        get;
        set;
    }

    [JsonPropertyName("name")]
    public string Name
    {
        get;
        set;
    } = string.Empty;

    [JsonPropertyName("deviceName")]
    public string DeviceName
    {
        get;
        set;
    } = string.Empty;
}

public sealed class HostSessionStatusDto
{
    [JsonPropertyName("activeDisplayIndex")]
    public int ActiveDisplayIndex
    {
        get;
        set;
    }

    [JsonPropertyName("nativeWidth")]
    public int NativeWidth
    {
        get;
        set;
    }

    [JsonPropertyName("nativeHeight")]
    public int NativeHeight
    {
        get;
        set;
    }

    [JsonPropertyName("streamWidth")]
    public int StreamWidth
    {
        get;
        set;
    }

    [JsonPropertyName("streamHeight")]
    public int StreamHeight
    {
        get;
        set;
    }

    [JsonPropertyName("fps")]
    public int Fps
    {
        get;
        set;
    }

    [JsonPropertyName("bitrateKbps")]
    public int BitrateKbps
    {
        get;
        set;
    }

    [JsonPropertyName("hostHdrEnabled")]
    public bool HostHdrEnabled
    {
        get;
        set;
    }

    [JsonPropertyName("hdr")]
    public bool Hdr
    {
        get;
        set;
    }

    [JsonPropertyName("yuv444")]
    public bool Yuv444
    {
        get;
        set;
    }

    [JsonPropertyName("mouseMode")]
    public int MouseMode
    {
        get;
        set;
    }

    [JsonPropertyName("virtualMouseEngaged")]
    public bool VirtualMouseEngaged
    {
        get;
        set;
    }

    [JsonPropertyName("virtualMouseHardware")]
    public bool VirtualMouseHardware
    {
        get;
        set;
    }

    [JsonPropertyName("virtualKeyboardHardware")]
    public bool VirtualKeyboardHardware
    {
        get;
        set;
    }

    [JsonPropertyName("smartFullscreenEngaged")]
    public bool SmartFullscreenEngaged
    {
        get;
        set;
    }

    [JsonPropertyName("virtualSpeakerActive")]
    public bool VirtualSpeakerActive
    {
        get;
        set;
    }

    [JsonPropertyName("virtualMicActive")]
    public bool VirtualMicActive
    {
        get;
        set;
    }

    [JsonPropertyName("screenLocked")]
    public bool ScreenLocked
    {
        get;
        set;
    }

    [JsonPropertyName("credentialPromptActive")]
    public bool CredentialPromptActive
    {
        get;
        set;
    }

    [JsonPropertyName("authPromptKind")]
    public string AuthPromptKind
    {
        get;
        set;
    } = "none";

    [JsonPropertyName("lockScreenPrefersPin")]
    public bool LockScreenPrefersPin
    {
        get;
        set;
    }

    [JsonPropertyName("helloFaceSuppressed")]
    public bool HelloFaceSuppressed
    {
        get;
        set;
    }

    [JsonPropertyName("allowPrivacyScreen")]
    public bool AllowPrivacyScreen
    {
        get;
        set;
    }

    [JsonPropertyName("privacyScreenActive")]
    public bool PrivacyScreenActive
    {
        get;
        set;
    }

    [JsonPropertyName("hasUsbIpDriver")]
    public bool HasUsbIpDriver
    {
        get;
        set;
    }

    [JsonPropertyName("hasVirtualDisplayDriver")]
    public bool HasVirtualDisplayDriver
    {
        get;
        set;
    }

    [JsonPropertyName("virtualDisplayActive")]
    public bool VirtualDisplayActive
    {
        get;
        set;
    }

    [JsonPropertyName("virtualDisplayPrimary")]
    public bool VirtualDisplayPrimary
    {
        get;
        set;
    }

    [JsonPropertyName("virtualDisplayProjectionMode")]
    public int VirtualDisplayProjectionMode
    {
        get;
        set;
    }

    [JsonPropertyName("virtualDisplayDpiPercent")]
    public int VirtualDisplayDpiPercent
    {
        get;
        set;
    } = 100;

    [JsonPropertyName("virtualDisplayOrientation")]
    public int VirtualDisplayOrientation
    {
        get;
        set;
    }

    [JsonPropertyName("virtualDisplayDevice")]
    public string VirtualDisplayDevice
    {
        get;
        set;
    } = string.Empty;

    [JsonPropertyName("allowRemoteDriverMgmt")]
    public bool AllowRemoteDriverMgmt
    {
        get;
        set;
    } = true;

    [JsonPropertyName("lastAction")]
    public string LastAction
    {
        get;
        set;
    } = string.Empty;

    [JsonPropertyName("lastActionSeq")]
    public uint LastActionSeq
    {
        get;
        set;
    }

    [JsonPropertyName("blockedOverlayProcess")]
    public string BlockedOverlayProcess
    {
        get;
        set;
    } = string.Empty;

    [JsonPropertyName("blockedOverlaySeq")]
    public uint BlockedOverlaySeq
    {
        get;
        set;
    }

    [JsonPropertyName("imeChineseMode")]
    public bool ImeChineseMode
    {
        get;
        set;
    }

    [JsonPropertyName("imeNativePunctuation")]
    public bool ImeNativePunctuation
    {
        get;
        set;
    }

    [JsonPropertyName("imeCapsLock")]
    public bool ImeCapsLock
    {
        get;
        set;
    }

    [JsonPropertyName("imeLangTag")]
    public string ImeLangTag
    {
        get;
        set;
    } = "en-US";

    [JsonPropertyName("displays")]
    public List<HostStatusDisplayDto> Displays
    {
        get;
        set;
    } = [];
}

public sealed class RemoteSessionLaunchArgs
{
    public required IntPtr Transport
    {
        get;
        init;
    }

    public required string SessionId
    {
        get;
        init;
    }

    public required string TargetDeviceId
    {
        get;
        init;
    }

    public required string HostName
    {
        get;
        init;
    }

    public string TargetDeviceName
    {
        get;
        init;
    } = string.Empty;

    public required int TransportRoute
    {
        get;
        init;
    }

    public required string ActiveEndpoint
    {
        get;
        init;
    }

    public required string SignalingServerUrl
    {
        get;
        init;
    }

    public required string SignalingServerHost
    {
        get;
        init;
    }

    public required string SignalingServerIp
    {
        get;
        init;
    }

    public required OsmiumClientConfig InitialConfig
    {
        get;
        init;
    }

    public bool KcpEnabled
    {
        get;
        init;
    }

    public bool FileTransferOnly
    {
        get;
        init;
    }

    public string AccessCode
    {
        get;
        init;
    } = string.Empty;

    public bool SameAccountConnect
    {
        get;
        init;
    }

    public bool ViewOnly
    {
        get;
        init;
    }

    public Action<IntPtr>? OnClientHandleReady
    {
        get;
        init;
    }
}

public sealed class HostSessionActiveInfo
{
    public required string SessionId
    {
        get;
        init;
    }

    public required string PeerDeviceId
    {
        get;
        init;
    }

    public required string PeerName
    {
        get;
        init;
    }

    public string? ControllerUserId
    {
        get;
        init;
    }

    public string ControllerDeviceName
    {
        get;
        init;
    } = string.Empty;

    public bool IsSameAccount
    {
        get;
        init;
    }

    public string ControllerDisplayName
    {
        get;
        init;
    } = string.Empty;

    public string HostDisplayName
    {
        get;
        init;
    } = string.Empty;

    public required string ActiveEndpoint
    {
        get;
        init;
    }

    public required int TransportRoute
    {
        get;
        init;
    }

    public bool IsFileTransferOnly
    {
        get;
        set;
    }
}

public sealed partial class P2PCoordinator : IDisposable
{
    private readonly SettingsService _settings;
    private readonly SignalingClient _signaling;
    private readonly AccountService _account;
    private readonly LoggingService _log;

    private readonly object _hostLock = new();
    private IntPtr _activeHostHandle = IntPtr.Zero;
    private IntPtr _activeHostTransport = IntPtr.Zero;
    private IntPtr _activeHostAudioTransport = IntPtr.Zero;
    private CloudRelayTransport? _activeHostRelay;
    private CloudRelayTransport? _activeHostAudioRelay;
    private CancellationTokenSource? _activeHostAudioCts;
    private Task? _activeHostAudioTask;
    private WebRtcPeerTransport? _activeHostWebRtc;
    private string? _activeHostSessionId;
    private string? _activeHostPeerId;
    private volatile bool _hostSessionEstablished;
    private long _hostSessionGeneration;
    private HostSessionActiveInfo? _pendingHostSessionInfo;
    private bool _pendingHostRefreshTempCode;
    private CancellationTokenSource? _hostConfirmTimeoutCts;

    private sealed class StandaloneFileClientState
    {
        public volatile bool PeerEnded;
        public volatile bool Established;
    }

    private readonly ConcurrentDictionary<string, StandaloneFileClientState> _activeFileClientSessions =
        new(StringComparer.Ordinal);

    private readonly object _clientLock = new();
    private string? _activeClientSessionId;
    private string? _activeClientTargetId;
    private bool _peerEndedClientSession;
    private bool _activeClientSessionEstablished;
    private bool _activeClientDirectRoute;
    private int _activeClientSessionCount;
    private long _connectCooldownUntilTickMs;
    private readonly ReaderWriterLockSlim _hostNativeHandleLock = new(LockRecursionPolicy.NoRecursion);

    private OsmiumHostStatsDelegate? _hostStatsDelegate;
    private OsmiumHostEndedDelegate? _hostEndedDelegate;
    private OsmiumHostDriverConfirmDelegate? _hostDriverConfirmDelegate;
    private OsmiumAuxDataDelegate? _hostAuxDataDelegate;
    private AuxTransferChannel? _hostAuxChannel;
    private CancellationTokenSource? _hostClipboardWatchCts;
    private CancellationTokenSource? _hostForegroundWatchCts;
    private volatile bool _hostViewOnlySession;
    private volatile bool _hostRemoteSharedClipboardEnabled;
    private volatile bool _hostRemoteFileTransferEnabled;
    private volatile int _hostRemoteFileTransferDirection;
    private volatile int _hostRemoteMaxFileTransferMb = 256;
    private volatile int _hostRemoteMaxClipboardMb = 16;
    private long _lastHostWrittenClipboardSeq = -1;
    private OsmiumClientStartedDelegate? _clientStartedDelegate;
    private OsmiumClientStatsDelegate? _clientStatsDelegate;
    private OsmiumClientEndedDelegate? _clientEndedDelegate;

    public Func<IncomingConnectEventArgs, Task<bool>>? ConfirmIncomingConnectionAsync
    {
        get;
        set;
    }

    public Func<bool, string, Task<bool>>? ConfirmDriverActionAsync
    {
        get;
        set;
    }

    public Func<RemoteSessionLaunchArgs, Task>? LaunchRemoteSessionAsync
    {
        get;
        set;
    }

    public Func<AccountChallengeInfo, Task<bool>>? SolveRemoteCaptchaAsync
    {
        get;
        set;
    }

    public Func<string, object[], string>? Localizer
    {
        get;
        set;
    }

    private string Tr(string key, string fallback, params object[] args)
    {
        if (Localizer != null)
        {
            string res = Localizer(key, args);
            if (!string.IsNullOrEmpty(res) && res != key) return res;
        }

        return args.Length > 0 ? string.Format(fallback, args) : fallback;
    }

    public event Action<HostSessionActiveInfo>? HostSessionStarted;
    public event Action<OsmiumHostStats>? HostStatsUpdated;
    public event Action<string>? HostSessionEnded;
    public event Action? FileTransferHostChanged;

    public event Action<string>? ClientStageUpdated;
    public event Action? ClientStreamStarted;
    public event Action<string, long>? ClientSessionEstablished;
    public event Action<OsmiumClientStats>? ClientStatsUpdated;
    public event Action<string>? ClientSessionEnded;
    public event Action<string, string>? FileTransferClientSessionEnded;
    public event Action<int>? ConnectCooldownChanged;
    public event Action? RemoteSessionStateChanged;

    public bool HasActiveHostPipeline => _activeHostHandle != IntPtr.Zero;
    public bool IsHostStreaming => _activeHostHandle != IntPtr.Zero && _hostSessionEstablished;
    public bool IsHostViewOnly => _hostViewOnlySession;
    public bool IsClientSessionActive => Volatile.Read(ref _activeClientSessionCount) > 0;
    public bool IsAnyRemoteSessionActive => IsHostStreaming || IsClientSessionActive;
    public ConnectionDiagnostics? ClientConnectionDiagnostics { get; private set; }
    public ConnectionDiagnostics? HostConnectionDiagnostics { get; private set; }
    public ConnectionDiagnostics? ActiveConnectionDiagnostics => ClientConnectionDiagnostics ?? HostConnectionDiagnostics;
    // Controlling another PC (or opening standalone File Transfer) must NOT disable incoming
    // remote control to this PC; only direct A<->B circular loops are rejected in HostSession.
    public bool EffectiveAllowRemoteControl => _settings.Settings.AllowRemoteControl;
    private volatile string? _activeClientDesktopTargetId;

    public bool IsClientSessionEstablished(string sessionId)
    {
        lock (_clientLock)
        {
            return _activeClientSessionEstablished &&
                   string.Equals(_activeClientSessionId, sessionId, StringComparison.Ordinal);
        }
    }

    public Task ConfirmClientSessionAsync(string sessionId)
        => string.IsNullOrWhiteSpace(sessionId) ? Task.CompletedTask : _signaling.SendSessionConfirmAsync(sessionId);

    public DateTimeOffset? HostSessionStartedAtUtc
    {
        get;
        private set;
    }

    public HostSessionActiveInfo? ActiveHostSessionInfo
    {
        get;
        private set;
    }

    public int RemainingConnectCooldownMs
    {
        get
        {
            long until = Interlocked.Read(ref _connectCooldownUntilTickMs);
            if (until <= 0) return 0;
            long remaining = until - Environment.TickCount64;
            return remaining > 0 ? (int)Math.Min(int.MaxValue, remaining) : 0;
        }
    }

    public P2PCoordinator(SettingsService settings, SignalingClient signaling, AccountService account,
        LoggingService log)
    {
        _settings = settings;
        _signaling = signaling;
        _account = account;
        _log = log;

        _signaling.IncomingConnect += OnIncomingConnect;
        _signaling.SessionEnded += OnSignalingSessionEnded;
        _signaling.SessionEstablishedReceived += OnSignalingSessionEstablished;
        _signaling.ConnectCooldownUpdated += OnSignalingConnectCooldownUpdated;
    }

    public async Task ForceDisconnectAccountDeviceAsync(string targetHostDeviceId)
    {
        string norm = DeviceIdentity.NormalizeDeviceId(targetHostDeviceId);
        await _signaling.SendAccountForceDisconnectAsync(norm);
        if (norm == _settings.Identity.DeviceId && HasActiveHostPipeline)
        {
            StopHostSession();
        }
    }

    public async Task BlacklistControllerOnDeviceAsync(string targetHostDeviceId)
    {
        string norm = DeviceIdentity.NormalizeDeviceId(targetHostDeviceId);
        await _signaling.SendAccountBlacklistUserAsync(norm);
        if (norm == _settings.Identity.DeviceId && HasActiveHostPipeline)
        {
            StopHostSession();
        }
    }

    private void OnSignalingConnectCooldownUpdated(int remainingMs, string reason)
    {
        if (remainingMs <= 0)
        {
            if (string.Equals(reason, "REGISTERED", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(reason, "CLEARED", StringComparison.OrdinalIgnoreCase))
            {
                Interlocked.Exchange(ref _connectCooldownUntilTickMs, 0);
                ConnectCooldownChanged?.Invoke(0);
            }

            return;
        }

        long until = Environment.TickCount64 + remainingMs;
        Interlocked.Exchange(ref _connectCooldownUntilTickMs, until);
        _log.Info($"Server granted controller connect cooldown: {remainingMs}ms ({reason})");
        ConnectCooldownChanged?.Invoke(remainingMs);
    }

    private async Task SendClientSessionEndAndAwaitCooldownAsync(string sessionId, string targetDeviceId, string reason)
    {
        if (_signaling.State != SignalingConnectionState.Connected)
        {
            return;
        }

        var ackTcs = new TaskCompletionSource<int>(TaskCreationOptions.RunContinuationsAsynchronously);

        void OnCooldown(int remainingMs, string _)
        {
            if (remainingMs > 0)
            {
                ackTcs.TrySetResult(remainingMs);
            }
        }

        _signaling.ConnectCooldownUpdated += OnCooldown;
        try
        {
            await _signaling.SendSessionEndAsync(sessionId, targetDeviceId, reason, role: "client");
            using var timeoutCts = new CancellationTokenSource(TimeSpan.FromMilliseconds(500));
            using var reg = timeoutCts.Token.Register(() => ackTcs.TrySetResult(0));
            await ackTcs.Task;
        }
        catch
        {
        }
        finally
        {
            _signaling.ConnectCooldownUpdated -= OnCooldown;
        }
    }

    private (string host, ushort stunPort) GetStunEndpoint()
    {
        var network = _settings.Settings.Network;
        if (network.TryGetPrimaryStunEndpoint(out string configuredHost, out ushort configuredPort))
        {
            ushort portOverride = _settings.Settings.StunPortOverride > 0
                ? (ushort)_settings.Settings.StunPortOverride
                : configuredPort;
            return (configuredHost, portOverride);
        }

        var uri = new Uri(SignalingClient.NormalizeServerUrl(network.SignalingServerUrl));
        if (_settings.Settings.StunPortOverride > 0)
        {
            return (uri.Host, (ushort)_settings.Settings.StunPortOverride);
        }

        string host = !string.IsNullOrWhiteSpace(_signaling.AdvertisedStunHost)
            ? _signaling.AdvertisedStunHost
            : uri.Host;
        return (host, _signaling.AdvertisedStunPort);
    }

    private static string FormatNativeRouteName(int route) => route switch
    {
        1 => "LAN IPv4",
        2 => "IPv6 Direct",
        3 => "UDP P2P",
        4 => "WSS Cloud Relay",
        5 => "Tailscale",
        _ => "Direct"
    };

    private static byte[] DeriveSessionAesKey(
        ECDiffieHellman localEcdh,
        byte[] peerPublicKeyBytes,
        byte[] sessionToken16)
    {
        using var peerEcdh = ECDiffieHellman.Create();
        peerEcdh.ImportSubjectPublicKeyInfo(peerPublicKeyBytes, out _);
        byte[] rawSecret = localEcdh.DeriveRawSecretAgreement(peerEcdh.PublicKey);
        try
        {
            byte[] info = Encoding.ASCII.GetBytes("OSM1-SESSION-KEY-V1");
            return HKDF.DeriveKey(HashAlgorithmName.SHA256, rawSecret, 32, sessionToken16, info);
        }
        finally
        {
            CryptographicOperations.ZeroMemory(rawSecret);
        }
    }

    private static byte[] DeriveAudioSessionToken(byte[] sessionToken16)
    {
        byte[] tok = (byte[])sessionToken16.Clone();
        if (tok.Length >= 16)
        {
            tok[15] ^= 0xA5;
        }
        return tok;
    }

    private static byte[] DeriveAudioAesKey(byte[] sessionAesKey32)
    {
        using var hmac = new HMACSHA256(sessionAesKey32);
        return hmac.ComputeHash(Encoding.ASCII.GetBytes("OSM2-AUDIO-KEY"));
    }

    private static byte[] ComputeAccessAuthTag(
        string accessCode,
        byte[] sessionToken16,
        byte[] challengeNonce,
        byte[] clientPub,
        byte[] hostPub)
    {
        byte[] codeBytes = Encoding.UTF8.GetBytes(accessCode.Trim().ToUpperInvariant());
        byte[] codeHash = SHA256.HashData(codeBytes);
        try
        {
            using var hmac = new HMACSHA256(codeHash);
            using var ms = new MemoryStream();
            ms.Write(sessionToken16);
            ms.Write(challengeNonce);
            ms.Write(clientPub);
            ms.Write(hostPub);
            return hmac.ComputeHash(ms.ToArray());
        }
        finally
        {
            CryptographicOperations.ZeroMemory(codeBytes);
            CryptographicOperations.ZeroMemory(codeHash);
        }
    }

    public Task<(bool success, string message)> ConnectToSameAccountDeviceAsync(
        string targetDeviceId,
        bool viewOnly,
        CancellationToken ct = default,
        bool fileTransferOnly = false)
        => ConnectToRemoteAsync(targetDeviceId, string.Empty, ct, sameAccountConnect: true, viewOnly: viewOnly,
            fileTransferOnly: fileTransferOnly);

    private async Task<bool> RefreshSignalingAuthAsync(CancellationToken ct)
    {
        if (!_account.IsLoggedIn) return false;
        if (_signaling.IsDeviceIdRejectedForAuth(_account.BoundDeviceId))
        {
            _log.Warn(
                $"Skipping connect auth refresh: account device ID {_account.BoundDeviceId} was rejected by signaling server");
            return false;
        }

        var rotate = await _account.RotateLtokenAsync();
        if (!rotate.Ok || !_account.HasLtoken) return false;
        if (_signaling.IsDeviceIdRejectedForAuth(_account.BoundDeviceId)) return false;

        await _signaling.UpdateAuthTokenAsync(_account.CurrentLtoken);
        if (_signaling.State == SignalingConnectionState.Connected && !_signaling.IsAccountAuthenticated)
        {
            await _signaling.WaitForAccountAuthAsync(TimeSpan.FromSeconds(3), ct);
        }

        return _account.IsLoggedIn && _account.HasLtoken &&
               !_signaling.IsDeviceIdRejectedForAuth(_account.BoundDeviceId);
    }

    public async Task<(bool success, string message)> ConnectToRemoteAsync(
        string targetDeviceId,
        string accessCode,
        CancellationToken ct = default,
        bool sameAccountConnect = false,
        bool viewOnly = false,
        bool captchaRetried = false,
        bool authRetried = false,
        bool fileTransferOnly = false)
    {
        if (IsHostStreaming)
        {
            return (false,
                Tr("Conn_BlockedWhileHost",
                    "Cannot control other devices while this computer is being remotely controlled"));
        }

        bool isExplicitIp = SignalingClient.TryParseIpAndOptionalPort(targetDeviceId, out _, out _);
        string normalizedTarget = isExplicitIp
            ? targetDeviceId.Trim()
            : DeviceIdentity.NormalizeDeviceId(targetDeviceId);
        if (!isExplicitIp && normalizedTarget.Length < 6)
        {
            return (false, Tr("Conn_InvalidId", "Please enter a valid target Device ID"));
        }

        if (!sameAccountConnect && string.IsNullOrWhiteSpace(accessCode))
        {
            return (false, Tr("Conn_EmptyCode", "Please enter an access code"));
        }

        string configuredSigNorm = SignalingClient.NormalizeServerUrl(_settings.Settings.Network.SignalingServerUrl);
        bool isDefaultSignalingServer = string.Equals(
            configuredSigNorm,
            NetworkSettings.DefaultSignalingServerUrl,
            StringComparison.OrdinalIgnoreCase);
        // Allow Mainland China login-free Direct LAN / Tailscale connections by Device ID too:
        // only require cloud account when using same-account passwordless connect, OR when
        // direct peer probing fails on the default cloud signaling server.
        bool loginFreeDirectOnly = !isExplicitIp && !sameAccountConnect &&
                                   isDefaultSignalingServer && !_signaling.GuestControllerEnabled &&
                                   !_account.IsLoggedIn;
        bool requireCloudAccount = !isExplicitIp && !loginFreeDirectOnly &&
                                   ((isDefaultSignalingServer && !_signaling.GuestControllerEnabled) || sameAccountConnect);
        bool cloudOnlineNow = _signaling.IsCloudReadyForRequests;
        bool forceDirectDueToCloudAuthFailure = false;

        if (requireCloudAccount)
        {
            if (!_account.IsLoggedIn)
            {
                return (false,
                    Tr("Conn_AccountRequired", "Please sign in to an Osmium account before initiating remote control"));
            }

            if (cloudOnlineNow)
            {
                if (!authRetried && (_account.IsLtokenExpiringSoon || !_signaling.IsAccountAuthenticated))
                {
                    await RefreshSignalingAuthAsync(ct);
                }
                else if (!await _account.EnsureAuthenticatedAsync())
                {
                    if (!_account.IsLoggedIn)
                    {
                        return (false,
                            Tr("Conn_AccountRequired", "Please sign in to an Osmium account before initiating remote control"));
                    }
                    // Cloud API temporarily failed (e.g. 502) while local session is still valid:
                    // fall back cleanly to zero-server DirectPeer instead of failing terminally.
                    forceDirectDueToCloudAuthFailure = true;
                }

                if (!_account.IsLoggedIn)
                {
                    return (false, Tr("Acc_ErrAuthRequired", "Session expired; please sign in again"));
                }

                if (!_account.HasLtoken)
                {
                    forceDirectDueToCloudAuthFailure = true;
                }

                if (!forceDirectDueToCloudAuthFailure &&
                    _signaling.IsDeviceIdRejectedForAuth(_account.BoundDeviceId) &&
                    !_signaling.IsAccountAuthenticated)
                {
                    return (false, Tr("Acc_ErrAuthRequired", "Session expired; please sign in again"));
                }
            }

            if (_account.IsLocked)
            {
                return (false, Tr("Acc_ErrLocked", "Account is currently locked"));
            }
        }

        bool countedActiveClient = false;
        string? prevDesktopTarget = null;
        void MarkClientSessionActive()
        {
            // Standalone file transfer runs in an independent aux-only channel and must NEVER
            // mark this PC as "controlling another device" or disable local incoming controls.
            if (fileTransferOnly || countedActiveClient) return;
            countedActiveClient = true;
            Interlocked.Increment(ref _activeClientSessionCount);
            prevDesktopTarget = Interlocked.Exchange(ref _activeClientDesktopTargetId, normalizedTarget);
            RemoteSessionStateChanged?.Invoke();
        }

        try
        {
            bool curCaptchaRetried = captchaRetried;
            bool curAuthRetried = authRetried;
            // Standalone File Transfer prefers DirectPeerSignaling (LAN/Tailscale TCP 47991) FIRST so it
            // preserves `fileTransferOnly: true` verbatim and never collides with an active cloud remote
            // desktop session on the same host (falls back seamlessly to Cloud Signaling if unreachable).
            bool preferDirectFallback = loginFreeDirectOnly || forceDirectDueToCloudAuthFailure || fileTransferOnly;
            string? peerNameHint = isExplicitIp ? null : _account.FindPeerDevice(normalizedTarget)?.DeviceName;

            for (int round = 1; !ct.IsCancellationRequested; round++)
            {
                byte[]? directSessionToken = null;
                string effectiveTarget = normalizedTarget;

                if (isExplicitIp || preferDirectFallback || !_signaling.IsCloudReadyForRequests)
                {
                    bool skipCloudWait = isExplicitIp || preferDirectFallback || _signaling.IsUpstreamGatewayError ||
                                         _signaling.GetCachedDirectPeerIps(normalizedTarget).Count > 0;
                    if (!skipCloudWait)
                    {
                        ClientStageUpdated?.Invoke($"信令重连中，准备开始第 {round} 轮连接...");
                        long waitEnd = Environment.TickCount64 + 2500;
                        while (!_signaling.IsCloudReadyForRequests &&
                               Environment.TickCount64 < waitEnd && !ct.IsCancellationRequested)
                        {
                            await Task.Delay(250, ct);
                        }
                    }

                    if (isExplicitIp || preferDirectFallback || !_signaling.IsCloudReadyForRequests)
                    {
                        ClientStageUpdated?.Invoke(isExplicitIp
                            ? $"正在直连目标地址 {normalizedTarget}..."
                            : (fileTransferOnly && round == 1 && _signaling.IsCloudReadyForRequests
                                ? "正在优先建立独立文件传输直连通道..."
                                : (preferDirectFallback
                                    ? "云端暂不可用或目标离线，正在探测 Tailscale / 局域网无中心直连..."
                                    : (_signaling.IsUpstreamGatewayError
                                        ? "官方信令服务器暂时异常（429/502），正在立即启用 Tailscale / 局域网无中心直连..."
                                        : "云端信令暂不可用，正在探测 Tailscale / 局域网无中心直连..."))));

                        byte[] probeToken = RandomNumberGenerator.GetBytes(16);
                        string probeSid = Convert.ToHexString(probeToken);
                        DirectPeerConnectResult directRes;
                        if (fileTransferOnly && !isExplicitIp && !loginFreeDirectOnly && _signaling.IsCloudReadyForRequests)
                        {
                            using var quickDirectCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                            quickDirectCts.CancelAfter(TimeSpan.FromMilliseconds(1800));
                            try
                            {
                                directRes = await _signaling.TryOpenDirectPeerSessionAsync(
                                    probeSid, normalizedTarget, peerNameHint, ct: quickDirectCts.Token);
                            }
                            catch (OperationCanceledException) when (!ct.IsCancellationRequested)
                            {
                                _signaling.CloseDirectSession(probeSid);
                                directRes = new DirectPeerConnectResult(false);
                            }
                        }
                        else
                        {
                            directRes = await _signaling.TryOpenDirectPeerSessionAsync(
                                probeSid, normalizedTarget, peerNameHint, ct: ct);
                        }

                        if (directRes.Success)
                        {
                            directSessionToken = probeToken;
                            if (!string.IsNullOrWhiteSpace(directRes.MatchedDeviceId))
                            {
                                effectiveTarget = directRes.MatchedDeviceId;
                            }
                            ClientStageUpdated?.Invoke(
                                $"已建立无中心直连信令（{directRes.PeerIp}），正在安全握手...");
                        }
                        else if (loginFreeDirectOnly)
                        {
                            return (false,
                                "未登录云账号，且未在局域网 / Tailscale 发现该设备。可直接输入对方局域网或 Tailscale IP（如 100.x.x.x）、配置自建信令服务器，或登录账号通过云端连接。");
                        }
                        else if (preferDirectFallback && _signaling.IsCloudReadyForRequests)
                        {
                            // DirectPeer fallback didn't find peer; continue normal cloud retry cleanly
                            preferDirectFallback = false;
                        }
                        else if (round == 1)
                        {
                            if (isExplicitIp)
                            {
                                return (false,
                                    $"无法连接直连地址 {normalizedTarget}（请确认目标电脑已启动 Osmium 且在同一 Tailscale / 局域网）");
                            }

                            if (_signaling.IsUpstreamGatewayError)
                            {
                                return (false,
                                    "官方信令服务器暂时异常（HTTP 429/502/503），且未在 Tailscale / 局域网发现目标直连服务。请确保两端已启动最新版 Osmium（监听 47991 端口）并处于同一 Tailscale / 局域网，或稍候等待官方服务器恢复。");
                            }

                            return (false, Tr("Conn_Offline", "Device is offline; please check network connection or server URL"));
                        }
                        else
                        {
                            ClientStageUpdated?.Invoke($"信令暂未就绪，3 秒后重试第 {round + 1} 轮连接...");
                            await Task.Delay(3000, ct);
                            continue;
                        }
                    }
                    else if (requireCloudAccount && (!_account.HasLtoken || !_signaling.IsAccountAuthenticated))
                    {
                        await RefreshSignalingAuthAsync(ct);
                    }
                }

                preferDirectFallback = false;
                MarkClientSessionActive();

                int remCd = directSessionToken != null ? 0 : RemainingConnectCooldownMs;
                if (remCd > 0)
                {
                    int cdWait = Math.Min(remCd + 250, 10000);
                    int cdSecs = Math.Max(1, (int)Math.Ceiling(cdWait / 1000.0));
                    ClientStageUpdated?.Invoke($"等待冷却 {cdSecs} 秒后开始第 {round} 轮连接...");
                    await Task.Delay(cdWait, ct);
                }

                var roundRes = await ConnectToRemoteSingleRoundAsync(
                    effectiveTarget,
                    accessCode,
                    ct,
                    sameAccountConnect,
                    viewOnly,
                    curCaptchaRetried,
                    curAuthRetried,
                    fileTransferOnly,
                    round,
                    directSessionToken);

                curCaptchaRetried = roundRes.CaptchaRetried;
                curAuthRetried = roundRes.AuthRetried;

                if (roundRes.Success || !roundRes.Retryable || ct.IsCancellationRequested)
                {
                    return (roundRes.Success, roundRes.Message);
                }

                // If cloud signaling reported target offline, disconnected, or timed out, immediately try
                // Tailscale/LAN zero-server direct signaling on the next round before waiting on cloud recovery.
                if (directSessionToken == null && !isExplicitIp &&
                    (roundRes.Message.Contains("离线", StringComparison.OrdinalIgnoreCase) ||
                     roundRes.Message.Contains("offline", StringComparison.OrdinalIgnoreCase) ||
                     roundRes.Message.Contains("断开", StringComparison.OrdinalIgnoreCase) ||
                     roundRes.Message.Contains("disconnected", StringComparison.OrdinalIgnoreCase) ||
                     roundRes.Message.Contains("超时", StringComparison.OrdinalIgnoreCase) ||
                     roundRes.Message.Contains("timed out", StringComparison.OrdinalIgnoreCase)))
                {
                    preferDirectFallback = true;
                }

                int delayMs = preferDirectFallback ? 350 : Math.Clamp(roundRes.RetryDelayMs, 300, 10000);
                int waitSecs = Math.Max(1, (int)Math.Ceiling(delayMs / 1000.0));
                _log.Info($"Connect round {round} did not succeed ({roundRes.Message}); retrying round {round + 1} in {delayMs}ms (directFallback={preferDirectFallback})");
                if (delayMs >= 1000)
                {
                    ClientStageUpdated?.Invoke(
                        $"第 {round} 轮连接未通（{roundRes.Message}），{waitSecs} 秒后刷新直连 / Tailscale / 中继方案并开始第 {round + 1} 轮重连...");
                }
                await Task.Delay(delayMs, ct);
            }

            return (false, Tr("Conn_Timeout", "Connection timed out or canceled"));
        }
        catch (OperationCanceledException)
        {
            return (false, Tr("Conn_Timeout", "Connection timed out or canceled"));
        }
        finally
        {
            if (countedActiveClient)
            {
                if (!fileTransferOnly)
                {
                    Interlocked.CompareExchange(ref _activeClientDesktopTargetId, prevDesktopTarget, normalizedTarget);
                }
                Interlocked.Decrement(ref _activeClientSessionCount);

                RemoteSessionStateChanged?.Invoke();
            }
        }
    }

    private readonly record struct ConnectRoundResult(
        bool Success,
        string Message,
        bool Retryable,
        int RetryDelayMs,
        bool CaptchaRetried,
        bool AuthRetried);

    private static bool IsRetryableRejectCode(ConnectRejectEventArgs rej, int fallbackCooldownMs, out int retryDelayMs)
    {
        retryDelayMs = 2500;
        if (int.TryParse(rej.Code, out int numericCode))
        {
            switch (numericCode)
            {
                case OsmiumErrorCode.ConnectCooldown:
                    retryDelayMs = Math.Clamp((rej.CooldownMs > 0 ? rej.CooldownMs : fallbackCooldownMs) + 300, 1500, 10000);
                    return true;
                case OsmiumErrorCode.RateLimited:
                    retryDelayMs = 4000;
                    return true;
                case OsmiumErrorCode.DeviceOffline:
                    retryDelayMs = 3500;
                    return true;
                case OsmiumErrorCode.RemoteDisabled:
                case OsmiumErrorCode.SelfConnect:
                case OsmiumErrorCode.AccountLocked:
                case OsmiumErrorCode.BlacklistedByHost:
                case OsmiumErrorCode.AccountAuthRequired:
                case OsmiumErrorCode.CaptchaRequired:
                    return false;
            }
        }

        string code = (rej.Code ?? string.Empty).Trim();
        if (code.Equals("HOST_BUSY", StringComparison.OrdinalIgnoreCase) ||
            code.Equals("SESSION_BUSY", StringComparison.OrdinalIgnoreCase) ||
            code.Equals("BUSY", StringComparison.OrdinalIgnoreCase) ||
            code.Equals("TARGET_OFFLINE", StringComparison.OrdinalIgnoreCase))
        {
            retryDelayMs = 2500;
            return true;
        }

        if (code.Equals("INVALID_ACCESS_CODE", StringComparison.OrdinalIgnoreCase) ||
            code.Equals("REMOTE_DISABLED", StringComparison.OrdinalIgnoreCase) ||
            code.Equals("CIRCULAR_SESSION", StringComparison.OrdinalIgnoreCase) ||
            code.Equals("ENCRYPTION_MISMATCH", StringComparison.OrdinalIgnoreCase) ||
            code.Equals("USER_DECLINED", StringComparison.OrdinalIgnoreCase) ||
            code.Equals("DECLINED", StringComparison.OrdinalIgnoreCase) ||
            code.Equals("REJECTED_BY_HOST", StringComparison.OrdinalIgnoreCase) ||
            code.Equals("BLACKLISTED", StringComparison.OrdinalIgnoreCase) ||
            code.Equals("SELF_CONNECT", StringComparison.OrdinalIgnoreCase) ||
            code.Equals("VERSION_INCOMPATIBLE", StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        return false;
    }

    private async Task<ConnectRoundResult> ConnectToRemoteSingleRoundAsync(
        string normalizedTarget,
        string accessCode,
        CancellationToken ct,
        bool sameAccountConnect,
        bool viewOnly,
        bool captchaRetried,
        bool authRetried,
        bool fileTransferOnly,
        int round,
        byte[]? preAllocatedSessionToken = null)
    {
        ConnectRoundResult FailTerminal(string msg) => new(false, msg, false, 0, captchaRetried, authRetried);
        ConnectRoundResult FailRetry(string msg, int delayMs = 2500) => new(false, msg, true, delayMs, captchaRetried, authRetried);
        ConnectRoundResult Succeed(string msg) => new(true, msg, false, 0, captchaRetried, authRetried);

        byte[] sessionToken = preAllocatedSessionToken is { Length: 16 }
            ? preAllocatedSessionToken
            : RandomNumberGenerator.GetBytes(16);
        byte[] audioSessionToken = DeriveAudioSessionToken(sessionToken);
        string sessionId = Convert.ToHexString(sessionToken);
        bool isDirectSignaling = _signaling.IsDirectSession(sessionId);
        bool relayOnly = !isDirectSignaling && _settings.Settings.RelayOnly;
        var (stunHost, stunPort) = relayOnly ? (null, (ushort)0) : GetStunEndpoint();
        IntPtr transport = IntPtr.Zero;
        IntPtr audioTransport = IntPtr.Zero;
        Task<(IntPtr Handle, string CandidatesJson)>? preTransportTask = null;
        Task<(IntPtr Handle, string CandidatesJson)>? preAudioTransportTask = null;
        CloudRelayTransport? clientRelay = null;
        CloudRelayTransport? clientAudioRelay = null;
        WebRtcPeerTransport? clientWebRtc = null;
        var sessionDiag = new ConnectionDiagnostics("NativeP2P");
        sessionDiag.SetStage(ConnectionStage.Signaling, $"Round {round}: connecting to {DeviceIdentity.FormatDeviceId(normalizedTarget)}");
        if (!fileTransferOnly || !IsClientSessionActive)
        {
            ClientConnectionDiagnostics = sessionDiag;
        }
        using var audioSetupCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        Task? audioConnectTask = null;
        var audioAttachLock = new object();
        IntPtr activeClientHandleForAudio = IntPtr.Zero;
        bool audioTransportConnected = false;
        bool audioTransportAttached = false;
        bool bridgeReadyReached = false;
        bool launchedSessionHandledEnd = false;

        try
        {
            using var clientEcdh = ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);
            byte[] clientPubBytes = clientEcdh.PublicKey.ExportSubjectPublicKeyInfo();
            string clientPubB64 = Convert.ToBase64String(clientPubBytes);

            var challengeTcs =
                new TaskCompletionSource<ConnectChallengeEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
            var bridgeReadyTcs =
                new TaskCompletionSource<BridgeReadyEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
            var relayFallbackTcs =
                new TaskCompletionSource<RelayFallbackEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
            var rejectTcs =
                new TaskCompletionSource<ConnectRejectEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
            var cloudLostTcs =
                new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);

            void OnCloudStateChanged(SignalingConnectionState s, string _)
            {
                if (!isDirectSignaling && s != SignalingConnectionState.Connected)
                {
                    cloudLostTcs.TrySetResult(true);
                }
            }

            void OnChallenge(ConnectChallengeEventArgs c)
            {
                if (c.SessionId == sessionId) challengeTcs.TrySetResult(c);
            }

            void OnBridgeReady(BridgeReadyEventArgs br)
            {
                if (br.SessionId == sessionId) bridgeReadyTcs.TrySetResult(br);
            }

            void OnRelayFallback(RelayFallbackEventArgs rf)
            {
                if (rf.SessionId == sessionId && !string.Equals(rf.Channel, "audio", StringComparison.OrdinalIgnoreCase))
                {
                    relayFallbackTcs.TrySetResult(rf);
                }
            }

            void OnReject(ConnectRejectEventArgs r)
            {
                if (r.SessionId == sessionId) rejectTcs.TrySetResult(r);
            }

            if (!isDirectSignaling)
            {
                _signaling.StateChanged += OnCloudStateChanged;
            }
            _signaling.ConnectChallengeReceived += OnChallenge;
            _signaling.BridgeReady += OnBridgeReady;
            _signaling.RelayFallbackReceived += OnRelayFallback;
            _signaling.ConnectRejected += OnReject;

            byte[]? aesKey = null;
            byte[]? authTag = null;
            try
            {
                bool clientEncrypt = _signaling.EncryptionRequired || _settings.Settings.EnableEncryption;
                ClientStageUpdated?.Invoke(Tr("Conn_Requesting", "Connecting to {0}...",
                    DeviceIdentity.FormatDeviceId(normalizedTarget)));

                preTransportTask = Task.Run(() =>
                {
                    var sb = new StringBuilder(4096);
                    int ok = NativeMethods.Osmium_CreateTransport(stunHost, stunPort, _settings.Settings.Network.PreferTailscale ? 1 : 0, out IntPtr h, sb, sb.Capacity);
                    return ok != 0 && h != IntPtr.Zero ? (h, sb.ToString()) : (IntPtr.Zero, string.Empty);
                });
                if (!fileTransferOnly)
                {
                    preAudioTransportTask = Task.Run(() =>
                    {
                        var sb = new StringBuilder(4096);
                        int ok = NativeMethods.Osmium_CreateTransport(stunHost, stunPort, _settings.Settings.Network.PreferTailscale ? 1 : 0, out IntPtr h, sb, sb.Capacity);
                        return ok != 0 && h != IntPtr.Zero ? (h, sb.ToString()) : (IntPtr.Zero, string.Empty);
                    });
                }

                bool reqSent = await _signaling.SendConnectRequestAsync(
                    sessionId,
                    normalizedTarget,
                    clientPubB64,
                    "[]",
                    clientEncrypt,
                    _account.CurrentLtoken,
                    sameAccountConnect,
                    viewOnly,
                    relayOnly,
                    fileTransferOnly);
                if (!reqSent)
                {
                    ReleasePreTransportsForRetry();
                    return FailRetry("信令连接已断开", 350);
                }

                (bool rejected, string rejectMsg) FormatReject(ConnectRejectEventArgs rej)
                {
                    if (int.TryParse(rej.Code, out int numericCode))
                    {
                        switch (numericCode)
                        {
                            case OsmiumErrorCode.AccountAuthRequired:
                                return (true,
                                    Tr("Acc_ErrAuthRequired", "Session expired; please sign in again"));
                            case OsmiumErrorCode.AccountLocked:
                                return (true, Tr("Acc_ErrLocked", "Account is currently locked"));
                            case OsmiumErrorCode.BlacklistedByHost:
                                return (true,
                                    Tr("Conn_BlacklistedByHost", "Your account has been blocked by the target device"));
                            case OsmiumErrorCode.CaptchaRequired:
                                return (true,
                                    Tr("Conn_CaptchaRequired",
                                        "Daily remote control limit reached; please complete security verification"));
                            case OsmiumErrorCode.ConnectCooldown:
                            {
                                int cdMs = rej.CooldownMs > 0 ? rej.CooldownMs : RemainingConnectCooldownMs;
                                int waitSeconds = Math.Max(1, (int)Math.Ceiling(Math.Max(1000, cdMs) / 1000.0));
                                return (true,
                                    Tr("Conn_CooldownWait", "Please wait {0}s before connecting again", waitSeconds));
                            }
                            case OsmiumErrorCode.DeviceOffline:
                                return (true, Tr("Conn_TargetOffline", "Target device is currently offline"));
                            case OsmiumErrorCode.RemoteDisabled:
                                return (true,
                                    Tr("Conn_TargetRemoteDisabled", "Target device has disabled remote control"));
                            case OsmiumErrorCode.SelfConnect:
                                return (true, Tr("Conn_SelfConnect", "Cannot connect to this device itself"));
                            case OsmiumErrorCode.RateLimited:
                                return (true, Tr("Acc_ErrRateLimited", "Too many requests; please try again shortly"));
                        }
                    }

                    if (string.Equals(rej.Code, "REMOTE_DISABLED", StringComparison.OrdinalIgnoreCase))
                    {
                        return (true, Tr("Conn_TargetRemoteDisabled", "Target device has disabled remote control"));
                    }

                    if (string.Equals(rej.Code, "CIRCULAR_SESSION", StringComparison.OrdinalIgnoreCase))
                    {
                        return (true, "双方正在互相控制，无法建立循环远程连接");
                    }

                    if (string.Equals(rej.Code, "HOST_BUSY", StringComparison.OrdinalIgnoreCase) ||
                        string.Equals(rej.Code, "SESSION_BUSY", StringComparison.OrdinalIgnoreCase))
                    {
                        return (true, "目标设备正在被其他设备远程控制");
                    }

                    if (string.Equals(rej.Code, "ENCRYPTION_MISMATCH", StringComparison.OrdinalIgnoreCase))
                    {
                        return (true,
                            Tr("Conn_EncryptionMismatch",
                                "Encryption setting mismatch: both host and controller must enable or disable encrypted transport"));
                    }

                    if (string.Equals(rej.Code, "INVALID_ACCESS_CODE", StringComparison.OrdinalIgnoreCase))
                    {
                        return (true, Tr("Conn_InvalidCode", "Incorrect access code"));
                    }

                    return string.IsNullOrWhiteSpace(rej.Reason)
                        ? (true, Tr("Conn_RejectedCode", "Connection rejected - {0}", rej.Code))
                        : (true, Tr("Conn_Rejected", "Connection rejected {0}: {1}", rej.Code, rej.Reason));
                }

                void ReleasePreTransportsForRetry()
                {
                    if (preTransportTask != null)
                    {
                        var orphanTask = preTransportTask;
                        preTransportTask = null;
                        _ = orphanTask.ContinueWith(t =>
                        {
                            if (t.IsCompletedSuccessfully && t.Result.Handle != IntPtr.Zero)
                            {
                                NativeMethods.Osmium_DestroyTransport(t.Result.Handle);
                            }
                        }, TaskScheduler.Default);
                    }

                    if (preAudioTransportTask != null)
                    {
                        var orphanAudioTask = preAudioTransportTask;
                        preAudioTransportTask = null;
                        _ = orphanAudioTask.ContinueWith(t =>
                        {
                            if (t.IsCompletedSuccessfully && t.Result.Handle != IntPtr.Zero)
                            {
                                NativeMethods.Osmium_DestroyTransport(t.Result.Handle);
                            }
                        }, TaskScheduler.Default);
                    }
                }

                ConnectChallengeEventArgs challenge;
                using (var challengeTimeout = CancellationTokenSource.CreateLinkedTokenSource(ct))
                {
                    challengeTimeout.CancelAfter(TimeSpan.FromSeconds(15));
                    using var reg =
                        challengeTimeout.Token.Register(() => challengeTcs.TrySetCanceled(challengeTimeout.Token));
                    var finished = isDirectSignaling
                        ? await Task.WhenAny(challengeTcs.Task, rejectTcs.Task)
                        : await Task.WhenAny(challengeTcs.Task, rejectTcs.Task, cloudLostTcs.Task);
                    if (ReferenceEquals(finished, cloudLostTcs.Task))
                    {
                        ReleasePreTransportsForRetry();
                        return FailRetry("信令连接已断开", 350);
                    }
                    if (finished == rejectTcs.Task)
                    {
                        var rej = await rejectTcs.Task;
                        bool hasNumericCode = int.TryParse(rej.Code, out int rejNum);
                        if (!authRetried &&
                            hasNumericCode &&
                            rejNum == OsmiumErrorCode.AccountAuthRequired &&
                            _account.IsLoggedIn)
                        {
                            _log.Warn(
                                "Connect rejected with AccountAuthRequired (2010); refreshing ltoken and retrying");
                            bool refreshed = await RefreshSignalingAuthAsync(ct);
                            if (refreshed)
                            {
                                ReleasePreTransportsForRetry();
                                return new ConnectRoundResult(false, "Refreshing auth", true, 300, captchaRetried, true);
                            }
                        }

                        bool isCaptchaReject = hasNumericCode &&
                                               rejNum == OsmiumErrorCode.CaptchaRequired;
                        if (!captchaRetried &&
                            isCaptchaReject &&
                            rej.Challenge != null &&
                            SolveRemoteCaptchaAsync != null)
                        {
                            ClientStageUpdated?.Invoke(Tr("Conn_CaptchaRequired",
                                "Daily remote control limit reached; please complete security verification"));
                            bool solved = await SolveRemoteCaptchaAsync(rej.Challenge);
                            if (solved)
                            {
                                ReleasePreTransportsForRetry();
                                return new ConnectRoundResult(false, "Captcha verified", true, 300, true, authRetried);
                            }

                            return FailTerminal(Tr("Conn_CaptchaCancelled", "Security verification was canceled"));
                        }

                        string rejCodeUpper = (rej.Code ?? string.Empty).Trim().ToUpperInvariant();
                        if (!fileTransferOnly && sameAccountConnect &&
                            (rejCodeUpper == "HOST_BUSY" || rejCodeUpper == "SESSION_BUSY" || rejCodeUpper == "BUSY"))
                        {
                            var peerDev = _account.FindPeerDevice(normalizedTarget);
                            bool controlledByDifferentAccount =
                                peerDev is { IsBeingControlled: true } &&
                                !string.IsNullOrWhiteSpace(peerDev.ControllerUserId) &&
                                !string.IsNullOrWhiteSpace(_account.CurrentUserId) &&
                                !string.Equals(peerDev.ControllerUserId, _account.CurrentUserId,
                                    StringComparison.OrdinalIgnoreCase);
                            if (!controlledByDifferentAccount)
                            {
                                _log.Info(
                                    $"Same-account connect to {normalizedTarget} got {rejCodeUpper}; requesting seamless takeover via account_force_disconnect");
                                ClientStageUpdated?.Invoke("检测到同账号其他设备正在连接，正在自动接管控制权...");
                                try
                                {
                                    await _signaling.SendAccountForceDisconnectAsync(normalizedTarget);
                                }
                                catch
                                {
                                }
                                ReleasePreTransportsForRetry();
                                return FailRetry("正在接管控制权", 950);
                            }
                        }

                        var (_, msg) = FormatReject(rej);
                        return IsRetryableRejectCode(rej, RemainingConnectCooldownMs, out int rejDelay)
                            ? FailRetry(msg, rejDelay)
                            : FailTerminal(msg);
                    }

                    challenge = await challengeTcs.Task;
                }

                if (challenge.EnableEncryption != clientEncrypt ||
                    (challenge.EncryptionRequired && !challenge.EnableEncryption))
                {
                    return FailTerminal(
                        Tr("Conn_EncryptionMismatch",
                            "Encryption setting mismatch: both host and controller must enable or disable encrypted transport"));
                }

                string effectiveCode = sameAccountConnect && !string.IsNullOrEmpty(challenge.SameAccountAuthSecret)
                    ? challenge.SameAccountAuthSecret
                    : accessCode;
                if (string.IsNullOrWhiteSpace(effectiveCode))
                {
                    return FailTerminal(Tr("Conn_InvalidCode", "Incorrect access code"));
                }

                byte[] hostPubBytes = Convert.FromBase64String(challenge.HostPublicKeyBase64);
                byte[] challengeNonce = Convert.FromBase64String(challenge.HostChallengeNonceBase64);
                aesKey = DeriveSessionAesKey(clientEcdh, hostPubBytes, sessionToken);
                authTag = ComputeAccessAuthTag(effectiveCode, sessionToken, challengeNonce, clientPubBytes,
                    hostPubBytes);

                relayOnly |= challenge.RelayOnly;
                if (!relayOnly) ClientStageUpdated?.Invoke(Tr("Conn_Probing", "Detecting network endpoints..."));
                string localCandidatesJson;
                if (preTransportTask != null)
                {
                    var pre = await preTransportTask.WaitAsync(ct);
                    preTransportTask = null;
                    transport = pre.Handle;
                    localCandidatesJson = pre.CandidatesJson;

                    string chStunHost = !string.IsNullOrWhiteSpace(challenge.StunHost) ? challenge.StunHost : (stunHost ?? string.Empty);
                    ushort chStunPort = challenge.StunPort > 0 ? challenge.StunPort : stunPort;
                    if (!relayOnly && transport != IntPtr.Zero &&
                        !localCandidatesJson.Contains("\"srflx\"", StringComparison.Ordinal) &&
                        (!string.Equals(chStunHost, stunHost, StringComparison.OrdinalIgnoreCase) ||
                         chStunPort != stunPort))
                    {
                        NativeMethods.Osmium_DestroyTransport(transport);
                        transport = IntPtr.Zero;
                        var candSb = new StringBuilder(4096);
                        if (NativeMethods.Osmium_CreateTransport(
                                chStunHost,
                                chStunPort,
                                _settings.Settings.Network.PreferTailscale ? 1 : 0,
                                out transport,
                                candSb,
                                candSb.Capacity) != 0 && transport != IntPtr.Zero)
                        {
                            localCandidatesJson = candSb.ToString();
                        }
                    }
                }
                else
                {
                    var candSb = new StringBuilder(4096);
                    if (NativeMethods.Osmium_CreateTransport(
                            stunHost,
                            stunPort,
                            _settings.Settings.Network.PreferTailscale ? 1 : 0,
                            out transport,
                            candSb,
                            candSb.Capacity) == 0 || transport == IntPtr.Zero)
                    {
                        sessionDiag.MarkFailed(ConnectionStage.IceGathering, "Failed to bind local UDP transport port");
                        return FailRetry(Tr("Conn_BindFailed", "Unable to bind local UDP transport port"));
                    }

                    localCandidatesJson = candSb.ToString();
                }

                if (transport == IntPtr.Zero)
                {
                    sessionDiag.MarkFailed(ConnectionStage.IceGathering, "Local UDP transport unavailable");
                    return FailRetry(Tr("Conn_BindFailed", "Unable to bind local UDP transport port"));
                }

                sessionDiag.SetStage(ConnectionStage.IceGathering, relayOnly ? "Relay-only mode" : "Local UDP candidates gathered");
                sessionDiag.AddCandidatesFromJson(localCandidatesJson, isLocal: true);

                string localAudioCandidatesJson = "[]";
                if (preAudioTransportTask != null)
                {
                    try
                    {
                        var preAudio = await preAudioTransportTask.WaitAsync(ct);
                        preAudioTransportTask = null;
                        audioTransport = preAudio.Handle;
                        if (audioTransport != IntPtr.Zero && !string.IsNullOrWhiteSpace(preAudio.CandidatesJson))
                        {
                            localAudioCandidatesJson = preAudio.CandidatesJson;
                        }
                    }
                    catch
                    {
                        preAudioTransportTask = null;
                    }
                }

                ClientStageUpdated?.Invoke(Tr("Conn_VerifyingAuth", "Verifying access code..."));
                if (!await _signaling.SendConnectAuthAsync(
                        sessionId,
                        normalizedTarget,
                        Convert.ToBase64String(authTag),
                        relayOnly ? "[]" : localCandidatesJson,
                        (relayOnly || fileTransferOnly) ? "[]" : localAudioCandidatesJson,
                        ct,
                        includeAudioCap: !fileTransferOnly))
                {
                    return FailRetry(Tr("Conn_Offline", "Device is offline; please check network connection or server URL"));
                }

                BridgeReadyEventArgs bridge;
                for (int bWait = 0; bWait < 5 && !bridgeReadyTcs.Task.IsCompleted; bWait++)
                {
                    ct.ThrowIfCancellationRequested();
                    var bridgeWait = Task.WhenAny(bridgeReadyTcs.Task, rejectTcs.Task,
                        Task.Delay(TimeSpan.FromMilliseconds(3500), ct));
                    var done = await bridgeWait;
                    if (ReferenceEquals(done, bridgeReadyTcs.Task)) break;
                    if (ReferenceEquals(done, rejectTcs.Task))
                    {
                        var rej = await rejectTcs.Task;
                        string rejCodeUpper = (rej.Code ?? string.Empty).Trim().ToUpperInvariant();
                        if (!fileTransferOnly && sameAccountConnect &&
                            (rejCodeUpper == "HOST_BUSY" || rejCodeUpper == "SESSION_BUSY" || rejCodeUpper == "BUSY"))
                        {
                            var peerDev = _account.FindPeerDevice(normalizedTarget);
                            bool controlledByDifferentAccount =
                                peerDev is { IsBeingControlled: true } &&
                                !string.IsNullOrWhiteSpace(peerDev.ControllerUserId) &&
                                !string.IsNullOrWhiteSpace(_account.CurrentUserId) &&
                                !string.Equals(peerDev.ControllerUserId, _account.CurrentUserId,
                                    StringComparison.OrdinalIgnoreCase);
                            if (!controlledByDifferentAccount)
                            {
                                _log.Info(
                                    $"Same-account connect to {normalizedTarget} got {rejCodeUpper}; requesting seamless takeover via account_force_disconnect");
                                ClientStageUpdated?.Invoke("检测到同账号其他设备正在连接，正在自动接管控制权...");
                                try
                                {
                                    await _signaling.SendAccountForceDisconnectAsync(normalizedTarget);
                                }
                                catch
                                {
                                }
                                ReleasePreTransportsForRetry();
                                return FailRetry("正在接管控制权", 950);
                            }
                        }

                        var (_, msg) = FormatReject(rej);
                        return IsRetryableRejectCode(rej, RemainingConnectCooldownMs, out int rejDelay)
                            ? FailRetry(msg, rejDelay)
                            : FailTerminal(msg);
                    }

                    await _signaling.SendBridgeCandidatesAsync(
                        sessionId,
                        relayOnly ? "[]" : localCandidatesJson,
                        relayOnly ? "[]" : localAudioCandidatesJson,
                        ct);
                }

                if (!bridgeReadyTcs.Task.IsCompleted)
                {
                    return FailRetry("等待主机候选超时");
                }

                bridge = await bridgeReadyTcs.Task;
                bridgeReadyReached = true;
                sessionDiag.AddCandidatesFromJson(bridge.CandidatesJson, isLocal: false);
                sessionDiag.SetStage(ConnectionStage.IceConnectivity, "Bridge candidates exchanged");

                // Configure and start independent audio channel setup IN PARALLEL with video punching
                // so audio adds ZERO connection latency and can never affect video!
                // Standalone file-transfer sessions skip audio completely.
                if (!fileTransferOnly && audioTransport != IntPtr.Zero)
                {
                    byte[] audioAesKey = DeriveAudioAesKey(aesKey);
                    try
                    {
                        NativeMethods.Osmium_SetTransportEncryption(audioTransport, clientEncrypt ? 1 : 0);
                        if (clientEncrypt)
                        {
                            NativeMethods.Osmium_SetTransportKey(audioTransport, audioAesKey);
                        }
                        NativeMethods.Osmium_SetTransportKcpEnabled(audioTransport, 0);
                    }
                    finally
                    {
                        CryptographicOperations.ZeroMemory(audioAesKey);
                    }

                    CancellationToken audioCt = audioSetupCts.Token;
                    audioConnectTask = Task.Run(async () =>
                    {
                        var audioFbTcs = new TaskCompletionSource<RelayFallbackEventArgs>(
                            TaskCreationOptions.RunContinuationsAsynchronously);
                        void OnAudioFb(RelayFallbackEventArgs rf)
                        {
                            if (rf.SessionId == sessionId &&
                                string.Equals(rf.Channel, "audio", StringComparison.OrdinalIgnoreCase))
                            {
                                audioFbTcs.TrySetResult(rf);
                            }
                        }

                        _signaling.RelayFallbackReceived += OnAudioFb;
                        try
                        {
                            int audioRoute = 0;
                            var audioEpSb = new StringBuilder(128);
                            int audioPunchOk = 0;
                            bool skipDirectAudio = relayOnly || string.IsNullOrWhiteSpace(bridge.AudioCandidatesJson) ||
                                bridge.AudioCandidatesJson == "[]";
                            if (!skipDirectAudio)
                            {
                                bool hasAudioTs =
                                    localAudioCandidatesJson.Contains("\"ts4\"", StringComparison.OrdinalIgnoreCase) ||
                                    bridge.AudioCandidatesJson.Contains("\"ts4\"", StringComparison.OrdinalIgnoreCase);
                                for (int aAttempt = 1; aAttempt <= 2 && !audioCt.IsCancellationRequested; aAttempt++)
                                {
                                    audioCt.ThrowIfCancellationRequested();
                                    if (audioFbTcs.Task.IsCompleted) break;
                                    int audioPunchTimeoutMs = hasAudioTs ? (aAttempt == 1 ? 3200 : 2600) : 1400;
                                    audioEpSb.Clear();
                                    audioPunchOk = NativeMethods.Osmium_ConnectPeerP2P(
                                        audioTransport,
                                        audioSessionToken,
                                        1,
                                        bridge.AudioCandidatesJson,
                                        audioPunchTimeoutMs,
                                        out audioRoute,
                                        audioEpSb,
                                        audioEpSb.Capacity);
                                    if (audioPunchOk != 0 || audioFbTcs.Task.IsCompleted) break;
                                    if (aAttempt < 2) await Task.Delay(200, audioCt);
                                }
                            }

                            bool audioReady = audioPunchOk != 0;
                            if (!audioReady && !isDirectSignaling && !audioCt.IsCancellationRequested)
                            {
                                try
                                {
                                    if (!skipDirectAudio || string.IsNullOrWhiteSpace(bridge.AudioRelayToken))
                                    {
                                        await _signaling.SendRelayFallbackAsync(sessionId, "audio");
                                    }
                                }
                                catch
                                {
                                }

                                RelayFallbackEventArgs? allocation = null;
                                string arToken = bridge.AudioRelayToken;
                                string arPath = string.IsNullOrWhiteSpace(bridge.AudioRelayPath)
                                    ? "/relay-audio"
                                    : bridge.AudioRelayPath;
                                if (string.IsNullOrWhiteSpace(arToken))
                                {
                                    try
                                    {
                                        var rf = allocation = await _signaling.WaitForRelayAllocationAsync(
                                            audioFbTcs.Task, sessionId, "audio", audioCt);
                                        arToken = rf.AudioRelayToken;
                                        if (!string.IsNullOrWhiteSpace(rf.AudioRelayPath)) arPath = rf.AudioRelayPath;
                                    }
                                    catch
                                    {
                                    }
                                }

                                if (!string.IsNullOrWhiteSpace(arToken) && !audioCt.IsCancellationRequested)
                                {
                                    string sigNorm = SignalingClient.NormalizeServerUrl(_settings.Settings.Network.SignalingServerUrl);
                                    var relayUri = CloudRelayTransport.BuildRelayUri(
                                        sigNorm, arPath, sessionId, "client", arToken);
                                    string relayLabel = allocation?.RouteId is { Length: > 0 }
                                        ? "Audio Relay"
                                        : $"{relayUri.Host} (WSS Audio Relay)";
                                    var audioRelay = new CloudRelayTransport(audioTransport, relayLabel, _log);
                                    bool relayOk = await audioRelay.ConnectAndBindAsync(
                                        relayUri, audioSessionToken, 1, 12000, audioCt, _signaling, allocation);
                                    if (relayOk && !audioCt.IsCancellationRequested)
                                    {
                                        clientAudioRelay = audioRelay;
                                        audioReady = true;
                                        _log.Info($"Client independent audio connected via {arPath}");
                                    }
                                    else
                                    {
                                        audioRelay.Dispose();
                                    }
                                }
                            }
                            else if (audioReady)
                            {
                                _log.Info($"Client independent audio connected direct (route={audioRoute}, ep={audioEpSb})");
                            }

                            if (audioReady && !audioCt.IsCancellationRequested)
                            {
                                IntPtr attachHandle = IntPtr.Zero;
                                lock (audioAttachLock)
                                {
                                    audioTransportConnected = true;
                                    if (activeClientHandleForAudio != IntPtr.Zero && !audioTransportAttached)
                                    {
                                        attachHandle = activeClientHandleForAudio;
                                        audioTransportAttached = true;
                                    }
                                }

                                if (attachHandle != IntPtr.Zero)
                                {
                                    NativeMethods.Osmium_AttachClientAudioTransport(attachHandle, audioTransport);
                                }
                            }
                        }
                        catch (Exception ex)
                        {
                            _log.Warn($"Client independent audio setup failed (video unaffected): {ex.Message}");
                        }
                        finally
                        {
                            _signaling.RelayFallbackReceived -= OnAudioFb;
                        }
                    }, CancellationToken.None);
                }

                bool skipDirectVideo = relayOnly || string.IsNullOrWhiteSpace(bridge.CandidatesJson) ||
                    bridge.CandidatesJson == "[]";
                static int CountCandidates(string json)
                {
                    try
                    {
                        using var doc = System.Text.Json.JsonDocument.Parse(json);
                        return doc.RootElement.ValueKind == System.Text.Json.JsonValueKind.Array
                            ? doc.RootElement.GetArrayLength()
                            : 0;
                    }
                    catch
                    {
                        return 0;
                    }
                }

                var epSb = new StringBuilder(128);
                int transportRoute = 0;
                int punchOk = 0;
                for (int attempt = 1; !skipDirectVideo && attempt <= 2; attempt++)
                {
                    ct.ThrowIfCancellationRequested();
                    if (relayFallbackTcs.Task.IsCompleted) break;

                    if (attempt == 2)
                    {
                        string refreshStunHost = !string.IsNullOrWhiteSpace(challenge.StunHost)
                            ? challenge.StunHost
                            : (stunHost ?? string.Empty);
                        ushort refreshStunPort = challenge.StunPort > 0 ? challenge.StunPort : stunPort;
                        var refreshedSb = new StringBuilder(4096);
                        if (NativeMethods.Osmium_RefreshTransportCandidates(
                                transport,
                                refreshStunHost,
                                refreshStunPort,
                                refreshedSb,
                                refreshedSb.Capacity) != 0)
                        {
                            localCandidatesJson = refreshedSb.ToString();
                            sessionDiag.AddCandidatesFromJson(localCandidatesJson, isLocal: true);
                        }
                    }

                    ClientStageUpdated?.Invoke(round > 1
                        ? $"第 {round} 轮：正在建立直连（第 {attempt}/2 次，候选 {CountCandidates(localCandidatesJson)} 个）..."
                        : Tr("Conn_PunchingProgressFmt",
                            "Establishing direct connection (attempt {0}, refreshed candidates: {1})...",
                            attempt, CountCandidates(localCandidatesJson)));
                    try
                    {
                        await _signaling.SendBridgeCandidatesAsync(sessionId, localCandidatesJson,
                            localAudioCandidatesJson);
                    }
                    catch
                    {
                    }

                    bool hasTailscaleCand =
                        localCandidatesJson.Contains("\"ts4\"", StringComparison.OrdinalIgnoreCase) ||
                        bridge.CandidatesJson.Contains("\"ts4\"", StringComparison.OrdinalIgnoreCase);
                    int videoPunchTimeoutMs = hasTailscaleCand ? (attempt == 1 ? 3200 : 2600) : 1400;

                    epSb.Clear();
                    punchOk = await Task.Run(() => NativeMethods.Osmium_ConnectPeerP2P(
                        transport,
                        sessionToken,
                        1,
                        bridge.CandidatesJson,
                        videoPunchTimeoutMs,
                        out transportRoute,
                        epSb,
                        epSb.Capacity), ct);

                    if (punchOk != 0 || relayFallbackTcs.Task.IsCompleted) break;
                    if (attempt < 2) await Task.Delay(150, ct);
                }

                async Task<bool> SwitchToWebRtcTurnAsync()
                {
                    var netCfg = _settings.Settings.Network;
                    if (relayOnly || !netCfg.HasConfiguredTurnServers) return false;

                    ClientStageUpdated?.Invoke(Tr("Conn_SwitchingRelay",
                        "Direct connection unavailable, switching to Cloud Relay..."));
                    sessionDiag.SetTransportKind("WebRTC");
                    sessionDiag.SetStage(ConnectionStage.IceGathering, "Negotiating WebRTC/TURN relay fallback");

                    // Cancel direct UDP audio setup before WebRTC attaches the audioTransport handle.
                    try { audioSetupCts?.Cancel(); } catch { }
                    var answerTcs =
                        new TaskCompletionSource<WebRtcSdpEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
                    var rtc = new WebRtcPeerTransport(transport, audioTransport, _signaling, sessionId, _log, sessionDiag);

                    void OnWebRtcAnswer(WebRtcSdpEventArgs ans)
                    {
                        if (ans.SessionId == sessionId) answerTcs.TrySetResult(ans);
                    }

                    void OnWebRtcIce(WebRtcIceEventArgs ice)
                    {
                        if (ice.SessionId == sessionId)
                        {
                            rtc.AddRemoteIceCandidate(ice.Candidate, ice.SdpMid, ice.SdpMLineIndex);
                        }
                    }

                    _signaling.WebRtcAnswerReceived += OnWebRtcAnswer;
                    _signaling.WebRtcIceReceived += OnWebRtcIce;
                    try
                    {
                        if (!rtc.InitializePeerConnection(
                                stunHost ?? string.Empty,
                                stunPort,
                                sessionToken,
                                audioSessionToken,
                                netCfg,
                                localRole: 1))
                        {
                            rtc.Dispose();
                            return false;
                        }

                        string? offerSdp = await rtc.CreateOfferAndChannelsAsync();
                        if (string.IsNullOrWhiteSpace(offerSdp))
                        {
                            rtc.Dispose();
                            return false;
                        }

                        await _signaling.SendWebRtcOfferAsync(sessionId, offerSdp, normalizedTarget);

                        WebRtcSdpEventArgs answer;
                        using (var ansCts = CancellationTokenSource.CreateLinkedTokenSource(ct))
                        {
                            ansCts.CancelAfter(TimeSpan.FromSeconds(10));
                            using var reg = ansCts.Token.Register(() => answerTcs.TrySetCanceled(ansCts.Token));
                            try
                            {
                                answer = await answerTcs.Task;
                            }
                            catch
                            {
                                rtc.Dispose();
                                return false;
                            }
                        }

                        if (!rtc.HandleRemoteAnswer(answer.Sdp))
                        {
                            rtc.Dispose();
                            return false;
                        }

                        bool ready = await rtc.WaitForChannelsReadyAsync(14000, ct);
                        if (!ready)
                        {
                            rtc.Dispose();
                            return false;
                        }

                        clientWebRtc?.Dispose();
                        clientWebRtc = rtc;
                        transportRoute = rtc.NegotiatedTransportRoute;
                        epSb.Clear();
                        epSb.Append(rtc.EndpointLabel);
                        if (audioTransport != IntPtr.Zero)
                        {
                            lock (audioAttachLock)
                            {
                                audioTransportConnected = true;
                            }
                        }
                        return true;
                    }
                    finally
                    {
                        _signaling.WebRtcAnswerReceived -= OnWebRtcAnswer;
                        _signaling.WebRtcIceReceived -= OnWebRtcIce;
                    }
                }

                async Task<bool> SwitchToCloudRelayAsync()
                {
                    ClientStageUpdated?.Invoke(skipDirectVideo
                        ? Tr("Conn_ConnectingRelay", "Connecting to Cloud Relay…")
                        : Tr("Conn_SwitchingRelay", "Direct connection unavailable, switching to Cloud Relay..."));
                    sessionDiag.SetTransportKind("CloudRelay");
                    sessionDiag.SetStage(ConnectionStage.CloudRelay, "Requesting WSS relay token");
                    try
                    {
                        if (!skipDirectVideo || string.IsNullOrWhiteSpace(bridge.RelayToken))
                        {
                            await _signaling.SendRelayFallbackAsync(sessionId);
                        }
                    }
                    catch
                    {
                    }

                    RelayFallbackEventArgs? allocation = null;
                    string rToken = bridge.RelayToken;
                    string rPath = string.IsNullOrWhiteSpace(bridge.RelayPath) ? "/relay" : bridge.RelayPath;
                    if (string.IsNullOrWhiteSpace(rToken))
                    {
                        try
                        {
                            var rf = allocation = await _signaling.WaitForRelayAllocationAsync(
                                relayFallbackTcs.Task, sessionId, "video", ct, queue =>
                                {
                                    ClientStageUpdated?.Invoke($"中继节点排队中（第 {queue.Position}/{queue.Total} 位）...");
                                });
                            rToken = rf.RelayToken;
                            if (!string.IsNullOrWhiteSpace(rf.RelayPath)) rPath = rf.RelayPath;
                        }
                        catch
                        {
                        }
                    }

                    if (string.IsNullOrWhiteSpace(rToken))
                    {
                        sessionDiag.MarkFailed(ConnectionStage.CloudRelay, "Relay token unavailable");
                        return false;
                    }

                    clientWebRtc?.Dispose();
                    clientRelay?.Dispose();
                    string sigNorm = SignalingClient.NormalizeServerUrl(_settings.Settings.Network.SignalingServerUrl);
                    var relayUri = CloudRelayTransport.BuildRelayUri(sigNorm, rPath, sessionId, "client", rToken);
                    string relayLabel = allocation?.RouteId is { Length: > 0 }
                        ? "Relay"
                        : $"{relayUri.Host} (WSS Relay)";
                    clientRelay = new CloudRelayTransport(transport, relayLabel, _log);
                    bool relayOk = await clientRelay.ConnectAndBindAsync(
                        relayUri, sessionToken, 1, 12000, ct, _signaling, allocation);
                    if (!relayOk)
                    {
                        clientRelay.Dispose();
                        clientRelay = null;
                        sessionDiag.MarkFailed(ConnectionStage.CloudRelay, $"Failed connecting to {relayLabel}");
                        return false;
                    }

                    transportRoute = 4;
                    epSb.Clear();
                    epSb.Append(clientRelay.EndpointLabel);
                    sessionDiag.MarkCloudRelay(clientRelay.EndpointLabel);
                    return true;
                }

                if (punchOk != 0)
                {
                    _signaling.RecordDirectPeerEndpoint(normalizedTarget, epSb.ToString());
                    string routeLabel = FormatNativeRouteName(transportRoute);
                    sessionDiag.MarkCandidateSelected("local-udp", epSb.ToString(), routeLabel,
                        isTurnRelay: false, isTailscale: transportRoute == 5);
                }
                else
                {
                    bool fallbackConnected = !isDirectSignaling &&
                                             (await SwitchToWebRtcTurnAsync() || await SwitchToCloudRelayAsync());
                    if (!fallbackConnected)
                    {
                        sessionDiag.MarkFailed(
                            skipDirectVideo ? ConnectionStage.CloudRelay : ConnectionStage.IceConnectivity,
                            skipDirectVideo ? "Relay connection failed" : "Direct P2P, TURN, and WSS relay all failed");
                        return FailRetry(isDirectSignaling
                            ? "无中心直连 UDP 握手失败（请检查双方防火墙是否放行 Osmium）"
                            : (skipDirectVideo
                                ? Tr("Conn_RelayFailed", "Could not connect to Cloud Relay")
                                : Tr("Conn_PunchFailed", "Failed to establish connection (direct and relay failed)")));
                    }
                }

                NativeMethods.Osmium_SetTransportEncryption(transport, clientEncrypt ? 1 : 0);
                if (clientEncrypt)
                {
                    NativeMethods.Osmium_SetTransportKey(transport, aesKey);
                }

                bool clientWebRtcActive = (clientWebRtc != null && transportRoute != 4);
                NativeMethods.Osmium_SetTransportKcpEnabled(transport,
                    (bridge.KcpEnabled && transportRoute != 4 && !clientWebRtcActive) ? 1 : 0);

                var s = _settings.Settings;
                var clientCfg = new OsmiumClientConfig
                {
                    WindowTitle = $"Osmium - {challenge.HostName} ({DeviceIdentity.FormatDeviceId(normalizedTarget)})",
                    TargetWidth = fileTransferOnly ? 320 : s.TargetWidth,
                    TargetHeight = fileTransferOnly ? 180 : s.TargetHeight,
                    Fps = fileTransferOnly ? 2 : Math.Clamp(s.Fps > 0 ? s.Fps : 60, OsmiumSettings.MinStreamFps, OsmiumSettings.MaxStreamFps),
                    BitrateKbps = fileTransferOnly ? 64 : (transportRoute == 4 ? Math.Min(s.BitrateKbps, _signaling.RelayBitrateLimitKbps(sessionId)) : s.BitrateKbps),
                    WindowMode = (int)s.WindowMode,
                    CodecPreference = (int)s.VideoCodec,
                    DecoderPreference = (int)s.VideoDecoderMode,
                    CaptureSysKeysMode = (int)s.CaptureSysKeys,
                    EnableVsync = s.EnableVsync ? 1 : 0,
                    EnableHdr = s.EnableHdr ? 1 : 0,
                    EnableYuv444 = s.EnableYuv444 ? 1 : 0,
                    ShowPerformanceOverlay = 0,
                    AbsoluteMouseMode = s.AbsoluteMouseMode ? 1 : 0,
                    MouseMode = (int)s.PreferredMouseMode,
                    AbsoluteTouchMode = s.AbsoluteTouchMode ? 1 : 0,
                    SwapMouseButtons = s.SwapMouseButtons ? 1 : 0,
                    ReverseScrollDirection = s.ReverseScrollDirection ? 1 : 0,
                    MultiController = s.MultiController ? 1 : 0,
                    SwapFaceButtons = s.SwapFaceButtons ? 1 : 0,
                    GamepadMouse = s.GamepadMouse ? 1 : 0,
                    BackgroundGamepad = s.BackgroundGamepad ? 1 : 0,
                    MuteOnFocusLoss = s.MuteOnFocusLoss ? 1 : 0,
                    KeepAwake = s.KeepAwake ? 1 : 0,
                    EnableVirtualSpeaker = (!fileTransferOnly && s.MuteHostSpeakers) ? 1 : 0,
                    EnableVirtualMic = (!fileTransferOnly && s.EnableVirtualMic) ? 1 : 0,
                    LocalMicDeviceId = string.IsNullOrWhiteSpace(s.PreferredLocalMicDeviceId)
                        ? null
                        : s.PreferredLocalMicDeviceId,
                    PreferredDecoderGpuId = string.IsNullOrWhiteSpace(s.PreferredDecoderGpuId)
                        ? null
                        : s.PreferredDecoderGpuId.Trim()
                };

                ClientStageUpdated?.Invoke(transportRoute == 4
                    ? Tr("Conn_VerifyingRelay", "Cloud relay active, verifying access code...")
                    : Tr("Conn_VerifyingDirect", "Direct channel active, verifying access code..."));
                int authRes;
                try
                {
                    int authTimeoutMs = transportRoute == 4
                        ? 10000
                        : (transportRoute == 5
                            ? (relayFallbackTcs.Task.IsCompleted ? 5000 : 8500)
                            : (relayFallbackTcs.Task.IsCompleted ? 3000 : 6500));
                    authRes = await Task.Run(
                        () => NativeMethods.Osmium_AuthenticateClient(transport, authTag, in clientCfg, authTimeoutMs),
                        ct);

                    if (authRes == 0 && transportRoute != 4)
                    {
                        if (await SwitchToCloudRelayAsync())
                        {
                            clientCfg.BitrateKbps = Math.Min(clientCfg.BitrateKbps, 16000);
                            ClientStageUpdated?.Invoke(
                                Tr("Conn_VerifyingRelay", "Cloud relay active, verifying access code..."));
                            authRes = await Task.Run(
                                () => NativeMethods.Osmium_AuthenticateClient(transport, authTag, in clientCfg, 10000),
                                ct);
                        }
                    }
                }
                finally
                {
                    if (aesKey != null)
                    {
                        CryptographicOperations.ZeroMemory(aesKey);
                        aesKey = null;
                    }

                    if (authTag != null)
                    {
                        CryptographicOperations.ZeroMemory(authTag);
                        authTag = null;
                    }
                }

                if (authRes == -1)
                {
                    sessionDiag.MarkFailed(ConnectionStage.Dtls, "Invalid remote access code");
                    return FailTerminal(Tr("Conn_InvalidCode", "Incorrect access code"));
                }

                if (authRes == 0)
                {
                    sessionDiag.MarkFailed(ConnectionStage.Dtls, "Tunnel authentication timed out");
                    return FailRetry(Tr("Conn_AuthTimeout", "Verification timed out"));
                }

                sessionDiag.MarkConnected($"Authenticated via {epSb}");

                bool isSameAccountSession = !string.IsNullOrWhiteSpace(challenge.SameAccountAuthSecret) ||
                                            _account.FindPeerDevice(normalizedTarget) != null;
                string hostWhom = isSameAccountSession
                    ? _account.ResolveAccountDeviceName(normalizedTarget, challenge.HostName)
                    : challenge.HostName;
                string targetDeviceName = hostWhom;
                if (!isSameAccountSession && !string.IsNullOrWhiteSpace(hostWhom))
                {
                    int sepIdx = hostWhom.IndexOf(" - ", StringComparison.Ordinal);
                    if (sepIdx >= 0 && sepIdx + 3 < hostWhom.Length)
                    {
                        targetDeviceName = hostWhom[(sepIdx + 3)..];
                    }
                }

                if (!fileTransferOnly)
                {
                    _settings.RecordRecentSession(normalizedTarget, hostWhom);
                }
                ClientStageUpdated?.Invoke(fileTransferOnly
                    ? "正在打开独立文件传输通道..."
                    : Tr("Conn_Starting", "Starting remote desktop..."));

                if (LaunchRemoteSessionAsync != null)
                {
                    string sigUrl = SignalingClient.NormalizeServerUrl(s.Network.SignalingServerUrl);
                    string sigHost = new Uri(sigUrl).Host;
                    string sigIp = sigHost;
                    string controllerWho = isSameAccountSession
                        ? _account.GetEffectiveLocalDeviceName()
                        : (!string.IsNullOrWhiteSpace(_account.CurrentUsername)
                            ? _account.CurrentUsername
                            : (!string.IsNullOrWhiteSpace(challenge.ControllerUserName)
                                ? challenge.ControllerUserName
                                : _account.GetEffectiveLocalDeviceName()));
                    string displayHeader = Tr("Session_WhoControllingWhomFmt", "{0} is controlling {1}", controllerWho,
                        hostWhom);
                    if (!string.IsNullOrWhiteSpace(_signaling.ResolvedServerIp))
                    {
                        sigIp = _signaling.ResolvedServerIp;
                    }

                    var launchArgs = new RemoteSessionLaunchArgs
                    {
                        Transport = transport,
                        SessionId = sessionId,
                        TargetDeviceId = normalizedTarget,
                        HostName = displayHeader,
                        TargetDeviceName = targetDeviceName,
                        TransportRoute = transportRoute,
                        ActiveEndpoint = epSb.ToString(),
                        SignalingServerUrl = sigUrl,
                        SignalingServerHost = sigHost,
                        SignalingServerIp = sigIp,
                        InitialConfig = clientCfg,
                        KcpEnabled = (bridge.KcpEnabled && transportRoute != 4) || clientWebRtcActive,
                        FileTransferOnly = fileTransferOnly,
                        AccessCode = accessCode,
                        SameAccountConnect = sameAccountConnect,
                        ViewOnly = viewOnly,
                        OnClientHandleReady = handle =>
                        {
                            bool attachNow = false;
                            lock (audioAttachLock)
                            {
                                activeClientHandleForAudio = handle;
                                if (handle != IntPtr.Zero && audioTransportConnected && !audioTransportAttached &&
                                    audioTransport != IntPtr.Zero)
                                {
                                    audioTransportAttached = true;
                                    attachNow = true;
                                }
                            }

                            if (attachNow)
                            {
                                NativeMethods.Osmium_AttachClientAudioTransport(handle, audioTransport);
                            }
                        }
                    };

                    if (fileTransferOnly)
                    {
                        // Track standalone file transfer independently so opening/closing it NEVER
                        // clobbers an active RemoteSessionWindow's `_activeClientSessionId`!
                        var ftTrack = new StandaloneFileClientState();
                        _activeFileClientSessions[sessionId] = ftTrack;
                        try
                        {
                            await LaunchRemoteSessionAsync(launchArgs);
                        }
                        finally
                        {
                            launchedSessionHandledEnd = true;
                            _activeFileClientSessions.TryRemove(sessionId, out _);
                            if (!ftTrack.PeerEnded)
                            {
                                await _signaling.SendSessionEndAsync(
                                    sessionId,
                                    normalizedTarget,
                                    "Client closed file transfer channel",
                                    role: "client",
                                    failed: !ftTrack.Established);
                            }
                        }

                        return Succeed(Tr("Conn_SessionEnded", "Session ended"));
                    }

                    lock (_clientLock)
                    {
                        _activeClientSessionId = sessionId;
                        _activeClientTargetId = normalizedTarget;
                        _peerEndedClientSession = false;
                        _activeClientSessionEstablished = false;
                        _activeClientDirectRoute = transportRoute != 4;
                    }

                    try
                    {
                        ClientStreamStarted?.Invoke();
                        await LaunchRemoteSessionAsync(launchArgs);
                    }
                    finally
                    {
                        launchedSessionHandledEnd = true;
                        bool peerEnded;
                        bool wasEstablished;
                        lock (_clientLock)
                        {
                            peerEnded = _peerEndedClientSession;
                            wasEstablished = _activeClientSessionEstablished;
                            if (string.Equals(_activeClientSessionId, sessionId, StringComparison.Ordinal))
                            {
                                _activeClientSessionId = null;
                                _activeClientTargetId = null;
                                _peerEndedClientSession = false;
                                _activeClientSessionEstablished = false;
                            }
                        }

                        if (!peerEnded)
                        {
                            if (wasEstablished)
                            {
                                await SendClientSessionEndAndAwaitCooldownAsync(sessionId, normalizedTarget,
                                    "Client closed session");
                            }
                            else
                            {
                                await _signaling.SendSessionEndAsync(sessionId, normalizedTarget,
                                    "Client closed before mutual confirmation", role: "client", failed: true);
                            }
                        }
                    }

                    return Succeed(Tr("Conn_SessionEnded", "Session ended"));
                }

                _clientStartedDelegate = (w, h, codec, dec) =>
                {
                    _log.Info($"Client stream started: {w}x{h} {codec} via {dec}");
                    _ = ConfirmClientSessionAsync(sessionId);
                    ClientStreamStarted?.Invoke();
                };
                _clientStatsDelegate = (in OsmiumClientStats stats) =>
                {
                    ClientStatsUpdated?.Invoke(stats);
                };
                _clientEndedDelegate = (code, msg) =>
                {
                    _log.Info($"Client stream ended ({code}): {msg}");
                    ClientSessionEnded?.Invoke(msg);
                };

                var callbacks = new OsmiumClientCallbacks
                {
                    OnStarted =
                        System.Runtime.InteropServices.Marshal.GetFunctionPointerForDelegate(_clientStartedDelegate),
                    OnStatsUpdated =
                        System.Runtime.InteropServices.Marshal.GetFunctionPointerForDelegate(_clientStatsDelegate),
                    OnEnded =
                        System.Runtime.InteropServices.Marshal.GetFunctionPointerForDelegate(_clientEndedDelegate),
                    OnLog = IntPtr.Zero,
                    OnStatusJson = IntPtr.Zero
                };

                clientCfg.ShowPerformanceOverlay = s.ShowPerformanceOverlay ? 1 : 0;
                lock (_clientLock)
                {
                    _activeClientSessionId = sessionId;
                    _activeClientTargetId = normalizedTarget;
                    _peerEndedClientSession = false;
                    _activeClientSessionEstablished = false;
                    _activeClientDirectRoute = transportRoute != 4;
                }

                try
                {
                    await Task.Run(() => NativeMethods.Osmium_RunClientSession(transport, in clientCfg, in callbacks),
                        CancellationToken.None);
                }
                finally
                {
                    launchedSessionHandledEnd = true;
                    bool wasEstablished;
                    lock (_clientLock)
                    {
                        wasEstablished = _activeClientSessionEstablished;
                        _activeClientSessionId = null;
                        _activeClientTargetId = null;
                        _peerEndedClientSession = false;
                        _activeClientSessionEstablished = false;
                    }

                    if (wasEstablished)
                    {
                        await SendClientSessionEndAndAwaitCooldownAsync(sessionId, normalizedTarget,
                            "Client closed session");
                    }
                    else
                    {
                        await _signaling.SendSessionEndAsync(sessionId, normalizedTarget,
                            "Client closed before mutual confirmation", role: "client", failed: true);
                    }
                }

                return Succeed(Tr("Conn_SessionEnded", "Session ended"));
            }
            finally
            {
                if (aesKey != null) CryptographicOperations.ZeroMemory(aesKey);
                if (authTag != null) CryptographicOperations.ZeroMemory(authTag);
                if (!isDirectSignaling)
                {
                    _signaling.StateChanged -= OnCloudStateChanged;
                }
                _signaling.ConnectChallengeReceived -= OnChallenge;
                _signaling.BridgeReady -= OnBridgeReady;
                _signaling.RelayFallbackReceived -= OnRelayFallback;
                _signaling.ConnectRejected -= OnReject;
            }
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            return FailRetry(Tr("Conn_Timeout", "Connection timed out or canceled"));
        }
        catch (OperationCanceledException)
        {
            return FailTerminal(Tr("Conn_Timeout", "Connection timed out or canceled"));
        }
        catch (Exception ex)
        {
            _log.Error($"ConnectToRemoteSingleRoundAsync error: {ex}");
            return FailRetry(ex.Message);
        }
        finally
        {
            if (bridgeReadyReached && !launchedSessionHandledEnd)
            {
                _ = _signaling.SendSessionEndAsync(sessionId, normalizedTarget,
                    "Client connection failed before session established", role: "client", failed: true);
            }
            else if (isDirectSignaling && !launchedSessionHandledEnd)
            {
                _signaling.CloseDirectSession(sessionId);
            }

            try
            {
                audioSetupCts.Cancel();
            }
            catch
            {
            }

            if (audioConnectTask != null)
            {
                try
                {
                    await Task.WhenAny(audioConnectTask, Task.Delay(500));
                }
                catch
                {
                }
            }

            clientWebRtc?.Dispose();
            clientRelay?.Dispose();
            if (preTransportTask != null)
            {
                var orphanTask = preTransportTask;
                preTransportTask = null;
                _ = orphanTask.ContinueWith(t =>
                {
                    if (t.IsCompletedSuccessfully && t.Result.Handle != IntPtr.Zero)
                    {
                        NativeMethods.Osmium_DestroyTransport(t.Result.Handle);
                    }
                }, TaskScheduler.Default);
            }

            if (preAudioTransportTask != null)
            {
                var orphanAudioTask = preAudioTransportTask;
                preAudioTransportTask = null;
                _ = orphanAudioTask.ContinueWith(t =>
                {
                    if (t.IsCompletedSuccessfully && t.Result.Handle != IntPtr.Zero)
                    {
                        NativeMethods.Osmium_DestroyTransport(t.Result.Handle);
                    }
                }, TaskScheduler.Default);
            }

            if (audioTransport != IntPtr.Zero)
            {
                IntPtr audioToDestroy = audioTransport;
                audioTransport = IntPtr.Zero;
                if (audioConnectTask != null && !audioConnectTask.IsCompleted)
                {
                    _ = audioConnectTask.ContinueWith(_ =>
                    {
                        clientAudioRelay?.Dispose();
                        NativeMethods.Osmium_DestroyTransport(audioToDestroy);
                    }, TaskScheduler.Default);
                }
                else
                {
                    clientAudioRelay?.Dispose();
                    NativeMethods.Osmium_DestroyTransport(audioToDestroy);
                }
            }
            else
            {
                clientAudioRelay?.Dispose();
            }

            if (transport != IntPtr.Zero)
            {
                NativeMethods.Osmium_DestroyTransport(transport);
            }
        }
    }
}