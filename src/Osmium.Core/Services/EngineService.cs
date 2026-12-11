using Osmium.Core.Interop;
using Osmium.Core.Models;
using Osmium.Core.Network;

namespace Osmium.Core.Services;

public sealed class RemotePowerActionOutcome
{
    public bool Ok
    {
        get;
        init;
    }

    public int Code
    {
        get;
        init;
    }

    public string Action
    {
        get;
        init;
    } = string.Empty;

    public bool AlreadyOnline
    {
        get;
        init;
    }

    public int DelaySeconds
    {
        get;
        init;
    }

    public int RelayedCount
    {
        get;
        init;
    }

    public int SameSubnetRelayedCount
    {
        get;
        init;
    }

    public int LocalPacketsSent
    {
        get;
        init;
    }

    public string ErrorMessage
    {
        get;
        init;
    } = string.Empty;
}

public sealed class EngineService : IDisposable
{
    private readonly OsmiumLogDelegate _nativeLogDelegate;
    private readonly Timer _ltokenRefreshTimer;
    private int _rotatingWsAuth;
    private long _lastWsAuthRotateTickMs;
    private bool _initialized;
    private int _disposed;

    public SettingsService SettingsService
    {
        get;
    }

    public LoggingService Logging
    {
        get;
    }

    public SignalingClient Signaling
    {
        get;
    }

    public AccountService AccountService
    {
        get;
    }

    public P2PCoordinator Coordinator
    {
        get;
    }

    public DeviceWallpaperStore DeviceWallpapers
    {
        get;
    }

    public PeerCredentialStore PeerCredentials
    {
        get;
    }

    public RemotePowerService RemotePower
    {
        get;
    }

    public QuickLaunchHostService QuickLaunch
    {
        get;
    }

    public AgentHarnessService AgentHarness
    {
        get;
    }

    public NotificationMirrorService NotificationMirror
    {
        get;
    }

    public NetworkAutoConfigService NetworkAutoConfig
    {
        get;
    }

    public OsmiumCapabilities Capabilities
    {
        get;
        private set;
    }

    public IReadOnlyList<OsmiumDisplayInfo> Displays
    {
        get;
        private set;
    } = [];

    public IReadOnlyList<OsmiumGpuInfo> Gpus
    {
        get;
        private set;
    } = [];

    public EngineService(string? overrideDataDirectory = null, bool isServiceHostMode = false)
    {
        SettingsService = new SettingsService(overrideDataDirectory, isServiceHostMode);
        Logging = new LoggingService(SettingsService.DataDirectory);
        LocalProxyPolicy.Bypass = SettingsService.Settings.BypassLocalProxy;
        Signaling = new SignalingClient(Logging);
        Signaling.ConfigureDirectPeerStore(SettingsService.DataDirectory);
        AccountService = new AccountService(SettingsService, Logging);
        Signaling.DirectSameAccountProvider = () =>
        {
            if (!AccountService.IsLoggedIn ||
                string.IsNullOrWhiteSpace(AccountService.CurrentUserId) ||
                string.IsNullOrWhiteSpace(AccountService.CurrentEmail))
            {
                return null;
            }

            return new DirectSameAccountIdentity(
                AccountService.CurrentUserId,
                AccountService.CurrentEmail,
                AccountService.CurrentUsername,
                AccountService.SameAccountDevices.Select(d => d.DeviceId).ToList());
        };
        Coordinator = new P2PCoordinator(SettingsService, Signaling, AccountService, Logging);
        DeviceWallpapers = new DeviceWallpaperStore(SettingsService.DataDirectory, Logging);
        PeerCredentials = new PeerCredentialStore(SettingsService.DataDirectory, Logging);
        RemotePower = new RemotePowerService(SettingsService, AccountService, Coordinator, Logging);
        QuickLaunch = new QuickLaunchHostService(SettingsService, AccountService, Signaling, Coordinator, Logging);
        AgentHarness = new AgentHarnessService(SettingsService.DataDirectory, Logging);
        NotificationMirror = new NotificationMirrorService(SettingsService, AccountService, Signaling, Logging);
        NetworkAutoConfig = new NetworkAutoConfigService(SettingsService, Logging);
        QuickLaunch.AgentHarness = AgentHarness;
        QuickLaunch.NotificationMirror = NotificationMirror;
        Signaling.DirectAgentRpcHandler = async reqJson =>
        {
            var (ok, respJson, reason) = await QuickLaunch.ExecuteLocalAgentOrQuickRpcAsync(reqJson);
            return ok && !string.IsNullOrWhiteSpace(respJson)
                ? respJson
                : System.Text.Json.JsonSerializer.Serialize(new { ok = false, error = reason ?? "RPC_FAILED" });
        };
        Signaling.DirectNotifySyncHandler = sinceMs => NotificationMirror.BuildRecentSyncPayloadJson(sinceMs);

        AgentHarness.ApprovalRequested += alert =>
        {
            bool isInfo = string.Equals(alert.Kind, "info", StringComparison.OrdinalIgnoreCase);
            string kind = alert.Kind switch
            {
                "question" => "agent_question",
                "info" => "notification",
                _ => "agent_approval"
            };
            string appLabel = isInfo
                ? (string.IsNullOrWhiteSpace(alert.Harness) ? "AI Agent" : alert.Harness)
                : $"AI Agent ({alert.Harness})";
            string fallbackBody = isInfo
                ? "任务已完成，请在电脑端或 Osmium 中查看"
                : "请在 Osmium AI Agent 控制台查看并审批";
            _ = NotificationMirror.BroadcastLocalNotificationAsync(
                appName: appLabel,
                title: alert.Title,
                body: string.IsNullOrWhiteSpace(alert.Detail) ? fallbackBody : alert.Detail,
                kind: kind,
                extraJson: System.Text.Json.JsonSerializer.Serialize(new
                {
                    requestId = alert.RequestId,
                    harness = alert.Harness,
                    sessionId = alert.SessionId
                }),
                forceEvenIfMirrorDisabled: !isInfo);
        };

        AccountService.DeviceRemoved += deviceId => DeviceWallpapers.RemoveWallpaper(deviceId);
        AccountService.CanAdoptDeviceId = deviceId => !Signaling.IsDeviceIdRejectedForAuth(deviceId);
        AccountService.LoginSessionApplied += () => Signaling.ClearRejectedAuthDeviceId();

        Signaling.AccountDevicesSyncReceived += devices =>
        {
            AccountService.UpdateSameAccountDevicesFromPush(devices);
            if (devices.Any(d => d.IsOnline))
            {
                _ = NotificationMirror.FlushPendingRetryQueueAsync();
            }
        };

        Signaling.DirectSameAccountPeerDiscovered += peer =>
        {
            AccountService.MergeDirectDiscoveredPeers([peer]);
            _ = NotificationMirror.FlushPendingRetryQueueAsync();
        };

        Signaling.AccountRevokedReceived += _ =>
            AccountService.HandleRemoteRevoked();

        Signaling.DeviceIdReassigned += (newDeviceId, newDeviceSecret) =>
            SettingsService.AdoptAssignedDeviceId(newDeviceId, newDeviceSecret);

        SettingsService.DeviceIdChanged += newDeviceId =>
            Signaling.UpdateDeviceIdentity(
                newDeviceId,
                SettingsService.Identity.DeviceSecret,
                AccountService.CurrentLtoken);

        Signaling.PowerCommandReceived += RemotePower.HandlePowerCommand;
        Signaling.PowerWolRelayReceived += RemotePower.HandleWolRelay;
        Signaling.NetworkAddressUpdated += () => _ = SyncSignalingStatusAsync();

        AccountService.SessionChanged += () =>
        {
            _ = Signaling.UpdateAuthTokenAsync(AccountService.CurrentLtoken);
            _ = SyncSignalingStatusAsync();
        };

        Signaling.AccountAuthStatusChanged += authed =>
        {
            if (!authed && AccountService.IsLoggedIn)
            {
                if (Signaling.IsDeviceIdRejectedForAuth(AccountService.BoundDeviceId))
                {
                    Logging.Warn(
                        $"Skipping automatic signaling auth refresh: account session device ID {AccountService.BoundDeviceId} was rejected by signaling server");
                    return;
                }

                long nowTick = Environment.TickCount64;
                long lastTick = Volatile.Read(ref _lastWsAuthRotateTickMs);
                if (lastTick == 0 || nowTick - lastTick >= 15_000)
                {
                    _ = EnsureFreshLtokenForSignalingAsync();
                }
            }
            else if (authed && AccountService.IsLoggedIn)
            {
                _ = SyncSignalingStatusAsync();
                _ = AccountService.RefreshDevicesAsync();
            }
        };

        _ltokenRefreshTimer = new Timer(_ =>
        {
            if (Volatile.Read(ref _disposed) != 0) return;
            if (!AccountService.IsLoggedIn) return;
            long nowTick = Environment.TickCount64;
            if (!Signaling.IsDeviceIdRejectedForAuth(AccountService.BoundDeviceId) &&
                (AccountService.IsLtokenExpiringSoon ||
                 (Signaling.IsCloudReadyForRequests && !Signaling.IsAccountAuthenticated)))
            {
                long lastTick = Volatile.Read(ref _lastWsAuthRotateTickMs);
                if (lastTick == 0 || nowTick - lastTick >= 25_000)
                {
                    _ = EnsureFreshLtokenForSignalingAsync();
                }
            }

            // Keep LAN/Tailscale same-account peer presence & cached endpoints fresh
            // both when cloud signaling is degraded AND while notification mirroring is active.
            if (!Signaling.IsCloudReadyForRequests || !Signaling.IsAccountAuthenticated ||
                SettingsService.Settings.EnableNotificationMirroring)
            {
                _ = DiscoverDirectSameAccountPeersSafeAsync();
            }
        }, null, TimeSpan.FromSeconds(12), TimeSpan.FromSeconds(25));

        _nativeLogDelegate = message => Logging.RawNative(message);
    }

    public bool Initialize()
    {
        if (_initialized) return true;

        try
        {
            string dbPath = Path.Combine(AppContext.BaseDirectory, "gamecontrollerdb.txt");
            if (!File.Exists(dbPath)) dbPath = string.Empty;

            if (NativeMethods.Osmium_Init(dbPath, _nativeLogDelegate) == 0)
            {
                Logging.Error("Failed to initialize OsmiumEngine.dll");
                return false;
            }

            _initialized = true;
            RefreshDisplays();
            RefreshGpus();
            _ = Task.Run(ProbeCapabilitiesSafe);
            NetworkAutoConfig.StartBackgroundAutoConfig();

            ConnectSignaling();
            if (AccountService.IsLoggedIn)
            {
                _ = Task.Run(async () =>
                {
                    await Task.Delay(1200);
                    await DiscoverDirectSameAccountPeersSafeAsync();
                });
            }

            return true;
        }
        catch (Exception ex)
        {
            Logging.Error($"Native engine initialization failed: {ex.GetType().Name}: {ex.Message}");
            return false;
        }
    }

    private int _directDiscoveryInFlight;

    public async Task DiscoverDirectSameAccountPeersSafeAsync()
    {
        if (Volatile.Read(ref _disposed) != 0 || !AccountService.IsLoggedIn) return;
        if (Interlocked.CompareExchange(ref _directDiscoveryInFlight, 1, 0) != 0) return;
        try
        {
            var found = await Signaling.DiscoverDirectSameAccountPeersAsync();
            if (found.Count > 0)
            {
                AccountService.MergeDirectDiscoveredPeers(found);
            }
        }
        catch
        {
        }
        finally
        {
            Interlocked.Exchange(ref _directDiscoveryInFlight, 0);
        }
    }

    public void RefreshDisplays()
    {
        if (!_initialized) return;

        try
        {
            var displays = new OsmiumDisplayInfo[16];
            int count = NativeMethods.Osmium_EnumDisplays(displays, displays.Length);
            Displays = displays.Take(count).ToArray();
        }
        catch (Exception ex)
        {
            Logging.Warn($"Failed to enumerate displays: {ex.Message}");
        }
    }

    public void RefreshGpus()
    {
        if (!_initialized) return;

        try
        {
            var gpus = new OsmiumGpuInfo[16];
            int count = NativeMethods.Osmium_EnumGpus(gpus, gpus.Length);
            Gpus = count > 0 ? gpus.Take(count).ToArray() : [];
        }
        catch (Exception ex)
        {
            Logging.Warn($"Failed to enumerate GPUs: {ex.Message}");
        }
    }

    private void ProbeCapabilitiesSafe()
    {
        if (!_initialized) return;

        try
        {
            if (NativeMethods.Osmium_ProbeCapabilities(out var caps) != 0)
            {
                Capabilities = caps;
                Logging.Info(
                    $"Capabilities: HWDecode={caps.HasHardwareDecoder != 0} ({caps.PreferredDecoderName}), HWEncode={caps.HasHardwareEncoder != 0} ({caps.PreferredEncoderName})");
            }
        }
        catch (Exception ex)
        {
            Logging.Warn($"Hardware capability probe failed: {ex.Message}");
        }
    }

    public void RefreshHardwareInfo()
    {
        if (!_initialized) return;

        RefreshDisplays();
        RefreshGpus();
        ProbeCapabilitiesSafe();
    }

    public LocalPowerProfile GetLocalPowerProfile()
    {
        bool allowRemotePower = SettingsService.Settings.HostAllowRemotePower &&
                                (!AccountService.IsLoggedIn || AccountService.IsProfileComplete);
        return WakeOnLanService.CollectLocalPowerProfile(allowRemotePower);
    }

    public void ConnectSignaling()
    {
        var id = SettingsService.Identity;
        var powerProfile = GetLocalPowerProfile();
        var network = SettingsService.Settings.Network;
        string signalingUrl;
        if (NetworkSettings.IsValidSignalingUrl(network.SignalingServerUrl))
        {
            signalingUrl = SignalingClient.NormalizeServerUrl(network.SignalingServerUrl);
        }
        else
        {
            Logging.Warn("Invalid signaling server URL; using the upstream default.");
            signalingUrl = NetworkSettings.DefaultSignalingServerUrl;
        }

        Signaling.Start(signalingUrl, id.DeviceId, id.DeviceName,
            Coordinator.EffectiveAllowRemoteControl,
            AccountService.CurrentLtoken,
            powerProfile,
            SettingsService.Settings.HostAllowQuickLaunch,
            id.DeviceSecret);
    }

    public Task SyncSignalingStatusAsync()
    {
        var powerProfile = GetLocalPowerProfile();
        return Signaling.UpdateStatusAsync(
            Coordinator.EffectiveAllowRemoteControl,
            SettingsService.Identity.DeviceName,
            powerProfile,
            SettingsService.Settings.HostAllowQuickLaunch);
    }

    public async Task<RemotePowerActionOutcome> RequestRemotePowerAsync(
        AccountDeviceDto target,
        string action,
        CancellationToken ct = default)
    {
        string normAction = (action ?? string.Empty).Trim().ToLowerInvariant();
        if (!AccountService.IsLoggedIn)
        {
            return new RemotePowerActionOutcome
            {
                Ok = false,
                Code = OsmiumErrorCode.AccountAuthRequired,
                Action = normAction,
                ErrorMessage = AccountService.FormatFriendlyError(OsmiumErrorCode.AccountAuthRequired, 401)
            };
        }

        if (!AccountService.IsProfileComplete)
        {
            return new RemotePowerActionOutcome
            {
                Ok = false,
                Code = OsmiumErrorCode.AccountProfileIncomplete,
                Action = normAction,
                ErrorMessage = AccountService.FormatFriendlyError(OsmiumErrorCode.AccountProfileIncomplete, 403)
            };
        }

        var apiRes = await AccountService.SendDevicePowerCommandAsync(target.DeviceId, normAction);
        if (!apiRes.Ok || apiRes.Data == null)
        {
            return new RemotePowerActionOutcome
            {
                Ok = false,
                Code = apiRes.Code,
                Action = normAction,
                ErrorMessage = AccountService.FormatFriendlyError(apiRes.Code, apiRes.HttpStatusCode)
            };
        }

        int localPacketsSent = 0;
        if (normAction == "wake" && !apiRes.Data.AlreadyOnline)
        {
            var macs = apiRes.Data.WolMacs.Count > 0 ? apiRes.Data.WolMacs : target.WolMacs;
            var broadcasts = apiRes.Data.WolBroadcasts.Count > 0 ? apiRes.Data.WolBroadcasts : target.WolBroadcasts;
            if (macs.Count > 0)
            {
                try
                {
                    var report = await WakeOnLanService.SendMagicPacketsAsync(
                        macs,
                        broadcasts,
                        [9, 7],
                        repeatCount: 3,
                        ct: ct);
                    localPacketsSent = report.PacketsSent;
                }
                catch (Exception ex)
                {
                    Logging.Warn($"Local Wake-on-LAN broadcast failed for {target.DeviceId}: {ex.Message}");
                }
            }
        }

        return new RemotePowerActionOutcome
        {
            Ok = true,
            Code = OsmiumErrorCode.Ok,
            Action = normAction,
            AlreadyOnline = apiRes.Data.AlreadyOnline,
            DelaySeconds = apiRes.Data.DelaySeconds,
            RelayedCount = apiRes.Data.RelayedCount,
            SameSubnetRelayedCount = apiRes.Data.SameSubnetRelayedCount,
            LocalPacketsSent = localPacketsSent
        };
    }

    public IReadOnlyList<OsmiumGamepadInfo> GetConnectedGamepads()
    {
        if (!_initialized) return [];
        var list = new OsmiumGamepadInfo[16];
        int count = NativeMethods.Osmium_GetConnectedGamepads(list, list.Length);
        return list.Take(count).ToArray();
    }

    public bool PollGamepadState(int joystickIndex, out OsmiumGamepadLiveState state)
    {
        if (!_initialized)
        {
            state = default;
            return false;
        }

        return NativeMethods.Osmium_PollGamepadState(joystickIndex, out state) != 0;
    }

    public bool AddGamepadMapping(string mapping)
    {
        if (!_initialized || string.IsNullOrWhiteSpace(mapping)) return false;
        return NativeMethods.Osmium_AddGamepadMapping(mapping) != 0;
    }

    private async Task EnsureFreshLtokenForSignalingAsync()
    {
        if (!AccountService.IsLoggedIn) return;
        if (Signaling.IsDeviceIdRejectedForAuth(AccountService.BoundDeviceId)) return;
        if (Interlocked.CompareExchange(ref _rotatingWsAuth, 1, 0) != 0) return;

        Volatile.Write(ref _lastWsAuthRotateTickMs, Environment.TickCount64);
        try
        {
            var res = await AccountService.RotateLtokenAsync();
            if (res.Ok && AccountService.HasLtoken)
            {
                await Signaling.UpdateAuthTokenAsync(AccountService.CurrentLtoken);
                _ = AccountService.RefreshDevicesAsync();
            }
        }
        catch (Exception ex)
        {
            Logging.Warn($"Signaling auth token refresh failed: {ex.Message}");
        }
        finally
        {
            Interlocked.Exchange(ref _rotatingWsAuth, 0);
        }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;

        _ltokenRefreshTimer.Dispose();
        QuickLaunch.Dispose();
        AgentHarness.Dispose();
        NotificationMirror.Dispose();
        NetworkAutoConfig.Dispose();
        Coordinator.Dispose();
        Signaling.Dispose();
        AccountService.Dispose();
        if (_initialized)
        {
            NativeMethods.Osmium_Shutdown();
            _initialized = false;
        }

        Logging.Dispose();
    }
}