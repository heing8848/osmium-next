using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using Osmium.App.Services;
using Osmium.Core.Interop;

namespace Osmium.App.Helpers;

public static partial class DisplayHelper
{
    private const uint QdcOnlyActivePaths = 2;
    private const int DisplayConfigDeviceInfoGetSourceName = 1;
    private const int DisplayConfigDeviceInfoGetTargetName = 2;

    [GeneratedRegex(@"(\\\\\.\\DISPLAY\d+)", RegexOptions.IgnoreCase)]
    private static partial Regex GdiDeviceRegex();

    [StructLayout(LayoutKind.Sequential)]
    private struct Luid
    {
        public uint LowPart;
        public int HighPart;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DisplayConfigDeviceInfoHeader
    {
        public int Type;
        public uint Size;
        public Luid AdapterId;
        public uint Id;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct DisplayConfigSourceDeviceName
    {
        public DisplayConfigDeviceInfoHeader Header;

        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string ViewGdiDeviceName;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct DisplayConfigTargetDeviceName
    {
        public DisplayConfigDeviceInfoHeader Header;
        public uint Flags;
        public uint OutputTechnology;
        public ushort EdidManufactureId;
        public ushort EdidProductCodeId;
        public uint ConnectorInstance;

        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)]
        public string MonitorFriendlyDeviceName;

        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string MonitorDevicePath;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DisplayConfigPathSourceInfo
    {
        public Luid AdapterId;
        public uint Id;
        public uint ModeInfoIdx;
        public uint StatusFlags;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DisplayConfigPathTargetInfo
    {
        public Luid AdapterId;
        public uint Id;
        public uint ModeInfoIdx;
        public uint OutputTechnology;
        public uint Rotation;
        public uint Scaling;
        public ulong RefreshRate;
        public uint ScanLineOrdering;
        public int TargetAvailable;
        public uint StatusFlags;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DisplayConfigPathInfo
    {
        public DisplayConfigPathSourceInfo SourceInfo;
        public DisplayConfigPathTargetInfo TargetInfo;
        public uint Flags;
    }

    [StructLayout(LayoutKind.Sequential, Size = 64)]
    private struct DisplayConfigModeInfoRaw
    {
        private long _alignment;
    }

    [DllImport("user32.dll")]
    private static extern int GetDisplayConfigBufferSizes(
        uint flags,
        out uint numPathArrayElements,
        out uint numModeInfoArrayElements);

    [DllImport("user32.dll")]
    private static extern int QueryDisplayConfig(
        uint flags,
        ref uint numPathArrayElements,
        [Out] DisplayConfigPathInfo[] pathArray,
        ref uint numModeInfoArrayElements,
        [Out] DisplayConfigModeInfoRaw[] modeInfoArray,
        IntPtr currentTopologyId);

    [DllImport("user32.dll")]
    private static extern int DisplayConfigGetDeviceInfo(ref DisplayConfigSourceDeviceName requestPacket);

    [DllImport("user32.dll")]
    private static extern int DisplayConfigGetDeviceInfo(ref DisplayConfigTargetDeviceName requestPacket);

    private const uint MonitorDefaultToNearest = 2;
    private const int EnumCurrentSettings = -1;

    [StructLayout(LayoutKind.Sequential)]
    private struct NativeRect
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct MonitorInfoEx
    {
        public int CbSize;
        public NativeRect RcMonitor;
        public NativeRect RcWork;
        public uint DwFlags;

        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string SzDevice;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct DevModeW
    {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string DmDeviceName;
        public ushort DmSpecVersion;
        public ushort DmDriverVersion;
        public ushort DmSize;
        public ushort DmDriverExtra;
        public uint DmFields;
        public int DmPositionX;
        public int DmPositionY;
        public uint DmDisplayOrientation;
        public uint DmDisplayFixedOutput;
        public short DmColor;
        public short DmDuplex;
        public short DmYResolution;
        public short DmTTOption;
        public short DmCollate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string DmFormName;
        public ushort DmLogPixels;
        public uint DmBitsPerPel;
        public uint DmPelsWidth;
        public uint DmPelsHeight;
        public uint DmDisplayFlags;
        public uint DmDisplayFrequency;
        public uint DmICMMethod;
        public uint DmICMIntent;
        public uint DmMediaType;
        public uint DmDitherType;
        public uint DmReserved1;
        public uint DmReserved2;
        public uint DmPanningWidth;
        public uint DmPanningHeight;
    }

    [DllImport("user32.dll")]
    private static extern IntPtr MonitorFromWindow(IntPtr hwnd, uint dwFlags);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern bool GetMonitorInfoW(IntPtr hMonitor, ref MonitorInfoEx lpmi);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern bool EnumDisplaySettingsExW(
        string? lpszDeviceName,
        int iModeNum,
        ref DevModeW lpDevMode,
        uint dwFlags);

    [DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(IntPtr hwnd);

    public readonly record struct ClientMonitorMetrics(
        int LandscapeWidth,
        int LandscapeHeight,
        int CurrentWidth,
        int CurrentHeight,
        int DpiPercent,
        int Orientation,
        int RefreshRate);

    private static readonly int[] WindowsScaleSteps = [100, 125, 150, 175, 200, 225, 250, 300, 350];

    public static int SnapToWindowsScalePercent(int rawPercent)
    {
        int best = 100;
        int bestDiff = int.MaxValue;
        foreach (int step in WindowsScaleSteps)
        {
            int diff = Math.Abs(rawPercent - step);
            if (diff < bestDiff)
            {
                bestDiff = diff;
                best = step;
            }
        }

        return best;
    }

    public static ClientMonitorMetrics GetMonitorMetricsForWindow(IntPtr hwnd)
    {
        int curW = 1920;
        int curH = 1080;
        int orient = 0;
        int hz = 60;
        int dpiPct = 100;

        try
        {
            uint dpi = hwnd != IntPtr.Zero ? GetDpiForWindow(hwnd) : 96u;
            if (dpi >= 96u)
            {
                dpiPct = SnapToWindowsScalePercent((int)Math.Round(dpi * 100.0 / 96.0));
            }

            IntPtr hMon = MonitorFromWindow(hwnd, MonitorDefaultToNearest);
            if (hMon != IntPtr.Zero)
            {
                var mi = new MonitorInfoEx { CbSize = Marshal.SizeOf<MonitorInfoEx>() };
                if (GetMonitorInfoW(hMon, ref mi) && !string.IsNullOrWhiteSpace(mi.SzDevice))
                {
                    var dm = new DevModeW { DmSize = (ushort)Marshal.SizeOf<DevModeW>() };
                    if (EnumDisplaySettingsExW(mi.SzDevice, EnumCurrentSettings, ref dm, 0))
                    {
                        if (dm.DmPelsWidth >= 640 && dm.DmPelsHeight >= 480)
                        {
                            curW = (int)(dm.DmPelsWidth & ~1u);
                            curH = (int)(dm.DmPelsHeight & ~1u);
                        }

                        orient = (int)(dm.DmDisplayOrientation & 3u);
                        if (dm.DmDisplayFrequency >= 30 && dm.DmDisplayFrequency <= 240)
                        {
                            hz = (int)dm.DmDisplayFrequency;
                        }
                    }
                }
            }
        }
        catch
        {
        }

        int landW = Math.Max(curW, curH);
        int landH = Math.Min(curW, curH);
        return new ClientMonitorMetrics(landW, landH, curW, curH, dpiPct, orient, hz);
    }

    public static IReadOnlyDictionary<string, string> GetFriendlyMonitorNamesByGdiDevice()
    {
        var map = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        try
        {
            if (GetDisplayConfigBufferSizes(QdcOnlyActivePaths, out uint pathCount, out uint modeCount) != 0 ||
                pathCount == 0 || modeCount == 0)
            {
                return map;
            }

            var paths = new DisplayConfigPathInfo[pathCount];
            var modes = new DisplayConfigModeInfoRaw[modeCount];
            if (QueryDisplayConfig(QdcOnlyActivePaths, ref pathCount, paths, ref modeCount, modes, IntPtr.Zero) != 0)
            {
                return map;
            }

            for (int i = 0; i < pathCount; i++)
            {
                var path = paths[i];
                var srcReq = new DisplayConfigSourceDeviceName
                {
                    Header = new DisplayConfigDeviceInfoHeader
                    {
                        Type = DisplayConfigDeviceInfoGetSourceName,
                        Size = (uint)Marshal.SizeOf<DisplayConfigSourceDeviceName>(),
                        AdapterId = path.SourceInfo.AdapterId,
                        Id = path.SourceInfo.Id
                    }
                };
                if (DisplayConfigGetDeviceInfo(ref srcReq) != 0 || string.IsNullOrWhiteSpace(srcReq.ViewGdiDeviceName))
                {
                    continue;
                }

                var tgtReq = new DisplayConfigTargetDeviceName
                {
                    Header = new DisplayConfigDeviceInfoHeader
                    {
                        Type = DisplayConfigDeviceInfoGetTargetName,
                        Size = (uint)Marshal.SizeOf<DisplayConfigTargetDeviceName>(),
                        AdapterId = path.TargetInfo.AdapterId,
                        Id = path.TargetInfo.Id
                    }
                };
                if (DisplayConfigGetDeviceInfo(ref tgtReq) != 0 ||
                    string.IsNullOrWhiteSpace(tgtReq.MonitorFriendlyDeviceName))
                {
                    continue;
                }

                string friendly = tgtReq.MonitorFriendlyDeviceName.Trim();
                if (friendly.Contains("Generic", StringComparison.OrdinalIgnoreCase))
                {
                    continue;
                }

                map[srcReq.ViewGdiDeviceName.Trim()] = friendly;
            }
        }
        catch
        {
        }

        return map;
    }

    public static string FormatDisplayOption(
        OsmiumDisplayInfo display,
        IReadOnlyDictionary<string, string> friendlyMap)
    {
        string? friendlyName = null;
        if (!string.IsNullOrWhiteSpace(display.Name))
        {
            var m = GdiDeviceRegex().Match(display.Name);
            if (m.Success)
            {
                friendlyMap.TryGetValue(m.Groups[1].Value, out friendlyName);
            }
            else if (friendlyMap.TryGetValue(display.Name.Trim(), out var direct))
            {
                friendlyName = direct;
            }
        }

        string primarySuffix = display.IsPrimary != 0
            ? LocalizationService.GetString("Host_PrimaryTag")
            : string.Empty;

        int number = display.Index + 1;
        if (!string.IsNullOrWhiteSpace(friendlyName))
        {
            return LocalizationService.Format(
                "Host_DisplayItemNamedFmt",
                number,
                friendlyName,
                display.Width,
                display.Height,
                display.RefreshRate,
                primarySuffix);
        }

        return LocalizationService.Format(
            "Host_DisplayItemSimpleFmt",
            number,
            display.Width,
            display.Height,
            display.RefreshRate,
            primarySuffix);
    }
}