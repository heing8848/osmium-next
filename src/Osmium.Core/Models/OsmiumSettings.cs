using System.Text.Json.Serialization;

namespace Osmium.Core.Models;

public enum VideoCodecPreference
{
    Auto = 0,
    H264 = 1,
    Hevc = 2,
    Av1 = 3
}

public enum HardwarePreference
{
    Auto = 0,
    ForceHardware = 1,
    ForceSoftware = 2
}

public enum StreamWindowMode
{
    Fullscreen = 0,
    BorderlessWindowed = 1,
    Windowed = 2
}

public enum CaptureSysKeysMode
{
    Off = 0,
    FullscreenOnly = 1,
    Always = 2
}

public enum AudioChannelConfig
{
    Stereo = 0,
    Surround51 = 1,
    Surround71 = 2
}

public enum UiWindowDisplayMode
{
    Windowed = 0,
    Maximized = 1,
    Fullscreen = 2
}

public enum AppThemePreference
{
    Light = 0,
    Dark = 1,
    System = 2
}

public enum OsdDetailLevel
{
    Compact = 0,
    Standard = 1,
    Detailed = 2
}

public enum RemoteMouseMode
{
    ControllerMouse = 0,
    VirtualMouse = 1,
    SmartMode = 2
}

public enum FileTransferDirection
{
    Bidirectional = 0,
    ControllerToHostOnly = 1,
    HostToControllerOnly = 2
}

public enum PeerPreviewMode
{
    LiveScreen = 0,
    Wallpaper = 1
}

public sealed class RecentSessionRecord
{
    public string DeviceId
    {
        get;
        set;
    } = string.Empty;

    public string Alias
    {
        get;
        set;
    } = string.Empty;

    public DateTimeOffset LastConnectedAt
    {
        get;
        set;
    } = DateTimeOffset.UtcNow;

    public string FormattedId => DeviceIdentity.FormatDeviceId(DeviceId);
}

public sealed class OsmiumSettings
{
    public const int MinStreamFps = 10;
    public const int MaxStreamFps = 240;

    public NetworkSettings Network { get; set; } = new();

    public string? LastAnnouncedUpdateVersion { get; set; }

    /// Optional GitHub "owner/repo" slug for auto-updates via China-accessible CDN/raw mirrors
    /// (fastly.jsdelivr.net -> ghfast.top -> raw.githubusercontent.com). No GitHub API key required.
    public string GitHubUpdateRepo { get; set; } = string.Empty;

    public int StunPortOverride
    {
        get;
        set;
    } = 0;

    [JsonIgnore] public bool AutoConnectSignaling => true;

    public bool RelayOnly { get; set; }

    public bool BypassLocalProxy { get; set; } = true;

    public bool EnableEncryption
    {
        get;
        set;
    } = true;

    public bool AllowRemoteControl
    {
        get;
        set;
    } = true;

    public bool RequireApprovalDialog
    {
        get;
        set;
    } = false;

    public int HostDisplayIndex
    {
        get;
        set;
    } = 0;

    public bool HostEnableVirtualDisplay
    {
        get;
        set;
    } = false;

    public int HostVirtualDisplayDpiPercent
    {
        get;
        set;
    } = 100;

    public int HostVirtualDisplayOrientation
    {
        get;
        set;
    } = 0;

    public bool ClientVirtualDisplayEnabled
    {
        get;
        set;
    } = false;

    public bool ClientVirtualDisplayMatchClientScreen
    {
        get;
        set;
    } = true;

    public bool ClientVirtualDisplayAutoOrientation
    {
        get;
        set;
    } = true;

    public int ClientVirtualDisplayWidth
    {
        get;
        set;
    } = 0;

    public int ClientVirtualDisplayHeight
    {
        get;
        set;
    } = 0;

    public int ClientVirtualDisplayDpiPercent
    {
        get;
        set;
    } = 0;

    public int ClientVirtualDisplayOrientation
    {
        get;
        set;
    } = 0;

    // 0 = VirtualOnly (single primary, all apps open on super display), 1 = Clone, 2 = ExtendPrimary,
    // 3 = ExtendedSecondDisplay (non-primary wireless second monitor beside host physical screens)
    public int ClientVirtualDisplayProjectionMode
    {
        get;
        set;
    } = 0;

    public int HostMaxWidth
    {
        get;
        set;
    } = 0;

    public int HostMaxHeight
    {
        get;
        set;
    } = 0;

    public bool HostLimitVideoRates
    {
        get;
        set;
    }

    public int HostMaxFps
    {
        get;
        set;
    } = 120;

    public int HostMaxBitrateKbps
    {
        get;
        set;
    } = 60000;

    public VideoCodecPreference HostCodec
    {
        get;
        set;
    } = VideoCodecPreference.Auto;

    public HardwarePreference HostEncoderMode
    {
        get;
        set;
    } = HardwarePreference.Auto;

    public bool HostCaptureAudio
    {
        get;
        set;
    } = true;

    public bool HostAllowInputControl
    {
        get;
        set;
    } = true;

    public bool HostCaptureCursor
    {
        get;
        set;
    } = true;

    public bool HostAllowPrivacyScreen
    {
        get;
        set;
    } = true;

    // 0 = ControlledStatusShield ("正在被控保护屏" + clickable "脱离被控"), 1 = PureBlack, 2 = CustomWallpaper
    public int HostPrivacyMode
    {
        get;
        set;
    } = 0;

    public bool HostAutoEnablePrivacyOnConnect
    {
        get;
        set;
    } = false;

    public bool HostLockWorkstationOnDisconnect
    {
        get;
        set;
    } = false;

    public bool HostUsePrivacyWallpaper
    {
        get;
        set;
    }

    public bool HostAllowRemoteDriverMgmt
    {
        get;
        set;
    } = true;

    public bool HostRequireDriverConfirm
    {
        get;
        set;
    } = false;

    public int SettingsSchemaVersion
    {
        get;
        set;
    } = 0;

    public int TargetWidth
    {
        get;
        set;
    } = 0;

    public int TargetHeight
    {
        get;
        set;
    } = 0;

    public int Fps
    {
        get;
        set;
    } = 60;

    public int BitrateKbps
    {
        get;
        set;
    } = 20000;

    public bool UnlockBitrate
    {
        get;
        set;
    } = false;

    public bool AutoAdjustBitrate
    {
        get;
        set;
    } = true;

    public int PacketSize
    {
        get;
        set;
    } = 1240;

    public StreamWindowMode WindowMode
    {
        get;
        set;
    } = StreamWindowMode.Fullscreen;

    public VideoCodecPreference VideoCodec
    {
        get;
        set;
    } = VideoCodecPreference.Auto;

    public HardwarePreference VideoDecoderMode
    {
        get;
        set;
    } = HardwarePreference.Auto;

    public string PreferredEncoderGpuId
    {
        get;
        set;
    } = string.Empty;

    public string PreferredEncoderGpuName
    {
        get;
        set;
    } = string.Empty;

    public string PreferredDecoderGpuId
    {
        get;
        set;
    } = string.Empty;

    public string PreferredDecoderGpuName
    {
        get;
        set;
    } = string.Empty;

    public bool EnableVsync
    {
        get;
        set;
    } = true;

    public bool EnableFramePacing
    {
        get;
        set;
    } = false;

    public bool EnableHdr
    {
        get;
        set;
    } = false;

    public bool EnableYuv444
    {
        get;
        set;
    } = false;

    public bool ShowPerformanceOverlay
    {
        get;
        set;
    } = false;

    public OsdDetailLevel OsdDetailLevel
    {
        get;
        set;
    } = OsdDetailLevel.Detailed;

    public int ClientScalePercent
    {
        get;
        set;
    } = 100;

    public bool ShowConnectionWarnings
    {
        get;
        set;
    } = true;

    public bool ShowConfigurationWarnings
    {
        get;
        set;
    } = true;

    public AudioChannelConfig AudioChannels
    {
        get;
        set;
    } = AudioChannelConfig.Stereo;

    public bool MuteHostSpeakers
    {
        get;
        set;
    } = true;

    public bool EnableVirtualMic
    {
        get;
        set;
    } = false;

    public bool MuteRemoteAudio
    {
        get;
        set;
    } = false;

    public bool ClientAutoPrivacyScreen
    {
        get;
        set;
    } = false;

    public bool MuteOnFocusLoss
    {
        get;
        set;
    } = false;

    public string PreferredLocalMicDeviceId
    {
        get;
        set;
    } = string.Empty;

    public bool AbsoluteMouseMode
    {
        get;
        set;
    } = true;

    public RemoteMouseMode PreferredMouseMode
    {
        get;
        set;
    } = RemoteMouseMode.SmartMode;

    private double _clientDesktopMouseSensitivity = RemoteSessionInputPolicy.DefaultMouseSensitivity;
    public double ClientDesktopMouseSensitivity
    {
        get => _clientDesktopMouseSensitivity;
        set => _clientDesktopMouseSensitivity = RemoteSessionInputPolicy.ClampSensitivity(value);
    }

    private double _client3DMouseSensitivity = RemoteSessionInputPolicy.DefaultMouseSensitivity;
    public double Client3DMouseSensitivity
    {
        get => _client3DMouseSensitivity;
        set => _client3DMouseSensitivity = RemoteSessionInputPolicy.ClampSensitivity(value);
    }

    public bool AbsoluteTouchMode
    {
        get;
        set;
    } = true;

    public bool SwapMouseButtons
    {
        get;
        set;
    } = false;

    public bool ReverseScrollDirection
    {
        get;
        set;
    } = false;

    public CaptureSysKeysMode CaptureSysKeys
    {
        get;
        set;
    } = CaptureSysKeysMode.FullscreenOnly;

    public bool MultiController
    {
        get;
        set;
    } = true;

    public bool SwapFaceButtons
    {
        get;
        set;
    } = false;

    public bool GamepadMouse
    {
        get;
        set;
    } = true;

    public bool BackgroundGamepad
    {
        get;
        set;
    } = false;

    public UiWindowDisplayMode UiDisplayMode
    {
        get;
        set;
    } = UiWindowDisplayMode.Windowed;

    public AppThemePreference UiTheme
    {
        get;
        set;
    } = AppThemePreference.Light;

    public bool KeepAwake
    {
        get;
        set;
    } = true;

    public bool CloseToTray
    {
        get;
        set;
    } = false;

    public bool HideToTrayOnMinimize
    {
        get;
        set;
    } = false;

    public bool HostNotifyOnConnect
    {
        get;
        set;
    } = true;

    public bool HostFlashTaskbarOnConnect
    {
        get;
        set;
    } = true;

    public bool HostLockWindowDuringRemote
    {
        get;
        set;
    } = false;

    public bool HostMinimizeOnConnect
    {
        get;
        set;
    } = true;

    public bool EnableNotificationMirroring
    {
        get;
        set;
    } = true;

    public bool HostAllowFileTransfer
    {
        get;
        set;
    } = true;

    public bool HostAllowRemotePower
    {
        get;
        set;
    } = false;

    public bool HostAllowQuickLaunch
    {
        get;
        set;
    } = false;

    public bool EnableSharedClipboard
    {
        get;
        set;
    } = true;

    public bool SharedClipboardSyncImages
    {
        get;
        set;
    } = true;

    public int SharedClipboardMaxSizeMb
    {
        get;
        set;
    } = 32;

    // Local Client-Side AI Video Enhancement (0=Off, 1=GPU HLSL, 2=CPU)
    public int ClientEnhanceEngine
    {
        get;
        set;
    } = 0;

    public bool ClientEnhanceUpscale
    {
        get;
        set;
    } = true;

    public int ClientEnhanceSharpen
    {
        get;
        set;
    } = 45;

    public int ClientEnhanceClarity
    {
        get;
        set;
    } = 30;

    public int ClientEnhanceDenoise
    {
        get;
        set;
    } = 20;

    // 0 = Off, 1 = Optical-Flow 2x Smooth Frame Interpolation
    public int ClientEnhanceFrameInterp
    {
        get;
        set;
    } = 0;

    public bool EnableFileTransfer
    {
        get;
        set;
    } = true;

    // Default false: prevent Ctrl+C / Ctrl+X on local files in Explorer from
    // silently starting multi-GB transfers that saturate video bandwidth.
    public bool AutoSyncClipboardFiles
    {
        get;
        set;
    } = false;

    // Strict safety cap (MB, 1..100) when AutoSyncClipboardFiles is explicitly enabled.
    public int ClipboardFileAutoSyncMaxMb
    {
        get;
        set;
    } = 20;

    public FileTransferDirection FileTransferDirection
    {
        get;
        set;
    } = FileTransferDirection.Bidirectional;

    // 0 = Unlimited file transfer size
    public int FileTransferMaxSizeMb
    {
        get;
        set;
    } = 0;

    // 0 = Auto (Standalone 6 / Remote 3), 1..12 = explicit concurrency threads
    public int FileTransferThreads
    {
        get;
        set;
    } = 0;

    // 0 = Auto (Yield in remote session, FullSpeed in standalone), 1 = Force FullSpeed, 2 = Force Yield
    public int FileTransferBandwidthProfileMode
    {
        get;
        set;
    } = 0;

    // Disk sequential read/write coalescing buffer size in KB (64..1024, default 256)
    public int FileTransferBufferSizeKb
    {
        get;
        set;
    } = 256;

    // In-flight sliding window scale preset: 0 = Balanced (1x), 1 = Conservative (0.5x), 2 = High-Throughput (2x)
    public int FileTransferWindowScale
    {
        get;
        set;
    } = 0;

    // Segment split threshold in MB (0 = Auto [2MB standalone / 4MB remote], 1..32)
    public int FileTransferMultiThreadMinMb
    {
        get;
        set;
    } = 0;

    // Cross-device notification center history cap (20..500, default 200)
    public int NotificationHistoryLimit
    {
        get;
        set;
    } = 200;

    // Automatically detect and highlight 4-8 digit OTP codes for 1-click copy
    public bool AutoExtractOtp
    {
        get;
        set;
    } = true;

    /// <summary>
    /// Configurable destination directory for incoming files received by this device
    /// (e.g. AirDrop-style mobile shares or direct sends). Empty defaults to Downloads\Osmium.
    /// </summary>
    public string FileReceiveDirectory
    {
        get;
        set;
    } = string.Empty;

    public string ResolveFileReceiveDirectory()
    {
        string raw = (FileReceiveDirectory ?? string.Empty).Trim();
        if (!string.IsNullOrEmpty(raw))
        {
            try
            {
                string full = Path.GetFullPath(raw);
                Directory.CreateDirectory(full);
                return full;
            }
            catch
            {
            }
        }
        string defDir = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
            "Downloads", "Osmium");
        try { Directory.CreateDirectory(defDir); } catch { }
        return defDir;
    }

    public bool ShowSameAccountDevicesInSidebar
    {
        get;
        set;
    } = true;

    // 0 = Auto responsive columns, 2 = 2 columns, 3 = 3 columns on Home Multi-Screen Wall
    public int DeviceWallColumns
    {
        get;
        set;
    } = 0;

    public PeerPreviewMode DefaultPeerPreviewMode
    {
        get;
        set;
    } = PeerPreviewMode.LiveScreen;

    public Dictionary<string, PeerPreviewMode> PeerPreviewModes
    {
        get;
        set;
    } = new(StringComparer.Ordinal);

    public PeerPreviewMode GetEffectivePeerPreviewMode(string deviceId)
    {
        string key = DeviceIdentity.NormalizeDeviceId(deviceId);
        if (!string.IsNullOrEmpty(key) && PeerPreviewModes != null &&
            PeerPreviewModes.TryGetValue(key, out var overrideMode))
        {
            return overrideMode;
        }

        return DefaultPeerPreviewMode;
    }

    public HashSet<string> HiddenSidebarDeviceIds
    {
        get;
        set;
    } = new(StringComparer.Ordinal);

    public string LastLocalFileTransferPath
    {
        get;
        set;
    } = string.Empty;

    public Dictionary<string, string> LastRemoteFileTransferPaths
    {
        get;
        set;
    } = new(StringComparer.OrdinalIgnoreCase);

    public string Language
    {
        get;
        set;
    } = "auto";

    public List<RecentSessionRecord> RecentSessions
    {
        get;
        set;
    } = [];

    public static int GetDefaultBitrateKbps(int width, int height, int fps, bool yuv444 = false)
    {
        int effW = width > 0 ? width : 1920;
        int effH = height > 0 ? height : 1080;
        double fpsFactor = (fps <= 60 ? fps : Math.Sqrt(fps / 60.0) * 60.0) / 30.0;
        long pixels = (long)Math.Max(1, effW) * Math.Max(1, effH);
        (long px, double factor)[] table =
        [
            (640L * 360L, 1.0),
            (854L * 480L, 2.0),
            (1280L * 720L, 5.0),
            (1920L * 1080L, 10.0),
            (2560L * 1440L, 20.0),
            (3840L * 2160L, 40.0),
            (5120L * 2880L, 65.0),
            (7680L * 4320L, 120.0)
        ];

        double resFactor = table[^1].factor;
        for (int i = 0; i < table.Length; i++)
        {
            if (pixels == table[i].px)
            {
                resFactor = table[i].factor;
                break;
            }

            if (pixels < table[i].px)
            {
                if (i == 0)
                {
                    resFactor = table[0].factor;
                }
                else
                {
                    double t = (double)(pixels - table[i - 1].px) / (table[i].px - table[i - 1].px);
                    resFactor = table[i - 1].factor + t * (table[i].factor - table[i - 1].factor);
                }

                break;
            }
        }

        if (yuv444) resFactor *= 2.0;

        return Math.Clamp((int)Math.Round(resFactor * fpsFactor) * 1000, 1000, 500000);
    }
}