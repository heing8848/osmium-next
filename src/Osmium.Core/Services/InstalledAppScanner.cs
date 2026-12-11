using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text;
using Microsoft.Win32;

namespace Osmium.Core.Services;

public sealed record ScannedAppItem(
    string Name,
    string ExePath,
    string Source,
    string? IconDataUri = null);

/// <summary>
/// Fast, STA/COM-free Windows installed application scanner (Start Menu shortcuts, Desktop shortcuts,
/// Registry App Paths, and %LOCALAPPDATA%\Programs) with binary Shell Link (.lnk) target parsing
/// and exe-to-icon lookup for both Quick Launch Auto-Scan mode and Notification app logos.
/// </summary>
public static class InstalledAppScanner
{
    private static readonly object CacheLock = new();
    private static List<ScannedAppItem>? _cachedApps;
    private static long _cachedAtTickMs;
    private static readonly ConcurrentDictionary<string, string> IconCacheByExe = new(StringComparer.OrdinalIgnoreCase);

    private static readonly string[] IgnoredNameKeywords =
    [
        "uninstall", "卸载", "unins0", "setup", "installer", "updater", "update",
        "readme", "help", "manual", "license", "documentation", "website", "url",
        "crashhandler", "crashpad", "helper", "redistributable", "vcredist",
        "repair", "modify", "remove", "诊断", "自述"
    ];

    public static async Task<List<ScannedAppItem>> ScanInstalledAppsAsync(
        bool forceRefresh = false,
        bool includeIcons = true,
        int maxResults = 120,
        CancellationToken ct = default)
    {
        List<ScannedAppItem>? snapshot = null;
        if (!forceRefresh)
        {
            lock (CacheLock)
            {
                if (_cachedApps != null && Environment.TickCount64 - _cachedAtTickMs < 60_000)
                {
                    snapshot = _cachedApps.ToList();
                }
            }
        }

        if (snapshot == null)
        {
            snapshot = await Task.Run(() => ScanRawInstalledApps(ct), ct);
            lock (CacheLock)
            {
                _cachedApps = snapshot.ToList();
                _cachedAtTickMs = Environment.TickCount64;
            }
        }

        var trimmed = snapshot.Take(Math.Clamp(maxResults, 10, 300)).ToList();
        if (!includeIcons) return trimmed;

        // Extract icons concurrently with bounded parallelism (cached across calls)
        var results = new ScannedAppItem[trimmed.Count];
        using var sem = new SemaphoreSlim(6, 6);
        var tasks = trimmed.Select(async (item, idx) =>
        {
            if (IconCacheByExe.TryGetValue(item.ExePath, out string? cachedIcon))
            {
                results[idx] = item with { IconDataUri = cachedIcon };
                return;
            }
            await sem.WaitAsync(ct);
            try
            {
                string? icon = await QuickLaunchHostService.TryExtractExeIconDataUriAsync(item.ExePath);
                if (!string.IsNullOrWhiteSpace(icon))
                {
                    IconCacheByExe[item.ExePath] = icon;
                }
                results[idx] = item with { IconDataUri = icon };
            }
            catch
            {
                results[idx] = item;
            }
            finally
            {
                sem.Release();
            }
        });
        await Task.WhenAll(tasks);
        return results.ToList();
    }

    public static async Task<string?> TryResolveIconDataUriForNotificationAsync(string? appId, string? friendlyAppName)
    {
        string? exePath = TryFindExeForApp(appId, friendlyAppName);
        if (string.IsNullOrWhiteSpace(exePath)) return null;
        if (IconCacheByExe.TryGetValue(exePath, out string? cached)) return cached;
        try
        {
            string? icon = await QuickLaunchHostService.TryExtractExeIconDataUriAsync(exePath);
            if (!string.IsNullOrWhiteSpace(icon))
            {
                IconCacheByExe[exePath] = icon;
            }
            return icon;
        }
        catch
        {
            return null;
        }
    }

    public static string? TryFindExeForApp(string? appId, string? friendlyAppName)
    {
        string idLower = (appId ?? string.Empty).Trim().ToLowerInvariant();
        string nameLower = (friendlyAppName ?? string.Empty).Trim().ToLowerInvariant();
        if (string.IsNullOrEmpty(idLower) && string.IsNullOrEmpty(nameLower)) return null;

        // 0. If appId itself is an existing .exe path
        if (!string.IsNullOrWhiteSpace(appId) &&
            appId.EndsWith(".exe", StringComparison.OrdinalIgnoreCase) &&
            File.Exists(appId))
        {
            return appId;
        }

        // 1. Check live running processes first (fastest & exact for Codex, Antigravity, Hermes, Claude, WeChat, etc.)
        try
        {
            foreach (var proc in Process.GetProcesses())
            {
                try
                {
                    string pn = proc.ProcessName.ToLowerInvariant();
                    bool match =
                        (nameLower == "antigravity" && pn.Contains("antigravity")) ||
                        (nameLower == "codex" && (pn == "codex" || pn == "codex-plus-plus")) ||
                        (nameLower == "hermes" && pn.Contains("hermes")) ||
                        (nameLower == "claude" && pn.Contains("claude")) ||
                        (nameLower is "微信" or "wechat" && (pn == "wechat" || pn == "weixin")) ||
                        (nameLower == "qq" && pn == "qq") ||
                        (nameLower == "vs code" && pn == "code") ||
                        (nameLower == "cursor" && pn == "cursor") ||
                        (nameLower == "chrome" && pn == "chrome") ||
                        (nameLower == "edge" && pn == "msedge") ||
                        (nameLower == "telegram" && pn.Contains("telegram")) ||
                        (nameLower == "discord" && pn.Contains("discord")) ||
                        (!string.IsNullOrEmpty(nameLower) && nameLower.Length >= 3 && pn == nameLower) ||
                        (!string.IsNullOrEmpty(idLower) && pn.Length >= 3 && idLower.Contains(pn));

                    if (!match) continue;
                    string? path = proc.MainModule?.FileName;
                    if (!string.IsNullOrWhiteSpace(path) && File.Exists(path))
                    {
                        return path;
                    }
                }
                catch
                {
                }
                finally
                {
                    proc.Dispose();
                }
            }
        }
        catch
        {
        }

        // 2. Known direct locations for AI harnesses
        string local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        if (nameLower.Contains("antigravity") || idLower.Contains("antigravity"))
        {
            string p = Path.Combine(local, "Programs", "antigravity", "Antigravity.exe");
            if (File.Exists(p)) return p;
        }
        if (nameLower.Contains("hermes") || idLower.Contains("hermes"))
        {
            string p = Path.Combine(local, "hermes", "hermes-agent", "apps", "desktop", "release", "win-unpacked", "Hermes.exe");
            if (File.Exists(p)) return p;
        }
        if (nameLower.Contains("codex") || idLower.Contains("codex"))
        {
            string p = Path.Combine(local, "Programs", "Codex++", "codex-plus-plus.exe");
            if (File.Exists(p)) return p;
        }

        // 3. Fallback to cached scanned Start Menu / App Paths apps
        List<ScannedAppItem>? apps;
        lock (CacheLock)
        {
            apps = _cachedApps;
        }
        if (apps == null)
        {
            apps = ScanRawInstalledApps(CancellationToken.None);
            lock (CacheLock)
            {
                _cachedApps = apps;
                _cachedAtTickMs = Environment.TickCount64;
            }
        }

        foreach (var app in apps)
        {
            string an = app.Name.ToLowerInvariant();
            string fn = Path.GetFileNameWithoutExtension(app.ExePath).ToLowerInvariant();
            if ((!string.IsNullOrEmpty(nameLower) && (an == nameLower || an.Contains(nameLower) || fn == nameLower)) ||
                (!string.IsNullOrEmpty(idLower) && fn.Length >= 3 && idLower.Contains(fn)))
            {
                return app.ExePath;
            }
        }

        return null;
    }

    private static List<ScannedAppItem> ScanRawInstalledApps(CancellationToken ct)
    {
        var byExe = new Dictionary<string, ScannedAppItem>(StringComparer.OrdinalIgnoreCase);

        void TryAdd(string name, string exePath, string source)
        {
            if (string.IsNullOrWhiteSpace(exePath)) return;
            string cleanExe = exePath.Trim().Trim('"');
            if (!cleanExe.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) return;
            if (!File.Exists(cleanExe)) return;

            string fileName = Path.GetFileNameWithoutExtension(cleanExe);
            string displayName = string.IsNullOrWhiteSpace(name) ? fileName : name.Trim();
            if (IsIgnoredEntry(displayName, cleanExe)) return;

            string normKey = Path.GetFullPath(cleanExe);
            if (!byExe.ContainsKey(normKey))
            {
                byExe[normKey] = new ScannedAppItem(displayName, normKey, source);
            }
        }

        // 1. Start Menu shortcuts (Common + User)
        string[] shortcutRoots =
        [
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonStartMenu), "Programs"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.StartMenu), "Programs"),
            Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory),
            Environment.GetFolderPath(Environment.SpecialFolder.CommonDesktopDirectory)
        ];

        foreach (string root in shortcutRoots)
        {
            if (ct.IsCancellationRequested) break;
            if (string.IsNullOrWhiteSpace(root) || !Directory.Exists(root)) continue;
            string srcLabel = root.Contains("Desktop", StringComparison.OrdinalIgnoreCase) ? "桌面快捷方式" : "开始菜单";
            try
            {
                foreach (string lnk in Directory.EnumerateFiles(root, "*.lnk", SearchOption.AllDirectories))
                {
                    if (ct.IsCancellationRequested) break;
                    string? target = TryResolveLnkTarget(lnk);
                    if (string.IsNullOrWhiteSpace(target)) continue;
                    string shortcutName = Path.GetFileNameWithoutExtension(lnk);
                    TryAdd(shortcutName, target, srcLabel);
                }
            }
            catch
            {
            }
        }

        // 2. Registry App Paths (HKLM & HKCU)
        if (OperatingSystem.IsWindows())
        {
            ScanRegistryAppPaths(Registry.LocalMachine, TryAdd);
            ScanRegistryAppPaths(Registry.CurrentUser, TryAdd);
        }

        // 3. %LOCALAPPDATA%\Programs top-level apps (Antigravity, VS Code, Cursor, Codex++, etc.)
        string localPrograms = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs");
        if (Directory.Exists(localPrograms))
        {
            try
            {
                foreach (string dir in Directory.EnumerateDirectories(localPrograms))
                {
                    if (ct.IsCancellationRequested) break;
                    foreach (string exe in Directory.EnumerateFiles(dir, "*.exe", SearchOption.TopDirectoryOnly))
                    {
                        string friendly = TryGetFileDescription(exe) ?? Path.GetFileNameWithoutExtension(exe);
                        TryAdd(friendly, exe, "用户程序");
                    }
                }
            }
            catch
            {
            }
        }

        // 4. Hermes desktop app if present
        string hermesExe = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "hermes", "hermes-agent", "apps", "desktop", "release", "win-unpacked", "Hermes.exe");
        if (File.Exists(hermesExe))
        {
            TryAdd("Hermes", hermesExe, "本地程序");
        }

        var list = byExe.Values.ToList();
        list.Sort((a, b) => Osmium.Core.Models.FileBrowserSorter.CompareNatural(a.Name, b.Name));
        return list;
    }

    private static void ScanRegistryAppPaths(RegistryKey root, Action<string, string, string> tryAdd)
    {
        try
        {
            using var key = root.OpenSubKey(@"SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths");
            if (key == null) return;
            foreach (string subName in key.GetSubKeyNames())
            {
                try
                {
                    using var sub = key.OpenSubKey(subName);
                    string? rawVal = sub?.GetValue(null) as string;
                    if (string.IsNullOrWhiteSpace(rawVal)) continue;
                    string expanded = Environment.ExpandEnvironmentVariables(rawVal.Trim().Trim('"'));
                    if (!File.Exists(expanded)) continue;
                    string friendly = TryGetFileDescription(expanded) ?? Path.GetFileNameWithoutExtension(subName);
                    tryAdd(friendly, expanded, "系统已安装");
                }
                catch
                {
                }
            }
        }
        catch
        {
        }
    }

    private static string? TryGetFileDescription(string exePath)
    {
        try
        {
            var info = FileVersionInfo.GetVersionInfo(exePath);
            if (!string.IsNullOrWhiteSpace(info.FileDescription)) return info.FileDescription.Trim();
            if (!string.IsNullOrWhiteSpace(info.ProductName)) return info.ProductName.Trim();
        }
        catch
        {
        }
        return null;
    }

    private static bool IsIgnoredEntry(string displayName, string exePath)
    {
        string lowerName = displayName.ToLowerInvariant();
        string lowerExe = Path.GetFileName(exePath).ToLowerInvariant();
        string lowerFull = exePath.ToLowerInvariant();

        if (lowerFull.Contains(@"\windows\system32\", StringComparison.Ordinal) ||
            lowerFull.Contains(@"\windows\syswow64\", StringComparison.Ordinal) ||
            lowerFull.Contains(@"\windows\installer\", StringComparison.Ordinal))
        {
            return true;
        }

        foreach (string kw in IgnoredNameKeywords)
        {
            if (lowerName.Contains(kw, StringComparison.Ordinal) ||
                lowerExe.Contains(kw, StringComparison.Ordinal))
            {
                return true;
            }
        }
        return false;
    }

    /// <summary>
    /// Parses a Windows Shell Link (.lnk) binary file to extract its LocalBasePath (.exe) without requiring COM STA.
    /// Implements MS-SHLLINK ShellLinkHeader + LinkTargetIDList skip + LinkInfo LocalBasePath / Unicode offset.
    /// </summary>
    public static string? TryResolveLnkTarget(string lnkPath)
    {
        try
        {
            byte[] data = File.ReadAllBytes(lnkPath);
            if (data.Length < 76) return null;
            // HeaderSize must be 0x4C (76)
            if (BitConverter.ToUInt32(data, 0) != 0x0000004C) return null;

            uint linkFlags = BitConverter.ToUInt32(data, 20);
            bool hasTargetIdList = (linkFlags & 0x01) != 0;
            bool hasLinkInfo = (linkFlags & 0x02) != 0;

            int offset = 76;
            if (hasTargetIdList)
            {
                if (offset + 2 > data.Length) return null;
                ushort idListSize = BitConverter.ToUInt16(data, offset);
                offset += 2 + idListSize;
            }

            if (hasLinkInfo && offset + 28 <= data.Length)
            {
                int linkInfoStart = offset;
                uint linkInfoSize = BitConverter.ToUInt32(data, linkInfoStart);
                uint linkInfoHeaderSize = BitConverter.ToUInt32(data, linkInfoStart + 4);
                uint linkInfoFlags = BitConverter.ToUInt32(data, linkInfoStart + 8);
                uint localBasePathOffset = BitConverter.ToUInt32(data, linkInfoStart + 16);
                uint commonPathSuffixOffset = BitConverter.ToUInt32(data, linkInfoStart + 24);

                if ((linkInfoFlags & 0x01) != 0 && linkInfoSize > 0 && linkInfoStart + linkInfoSize <= data.Length)
                {
                    // Prefer Unicode LocalBasePathOffsetUnicode when LinkInfoHeaderSize >= 0x24
                    if (linkInfoHeaderSize >= 0x24 && linkInfoStart + 36 <= data.Length)
                    {
                        uint unicodePathOff = BitConverter.ToUInt32(data, linkInfoStart + 28);
                        uint unicodeSuffixOff = BitConverter.ToUInt32(data, linkInfoStart + 32);
                        if (unicodePathOff > 0 && linkInfoStart + unicodePathOff < data.Length)
                        {
                            string baseU = ReadNullTerminatedUtf16(data, linkInfoStart + (int)unicodePathOff);
                            string sufU = (unicodeSuffixOff > 0 && linkInfoStart + unicodeSuffixOff < data.Length)
                                ? ReadNullTerminatedUtf16(data, linkInfoStart + (int)unicodeSuffixOff)
                                : string.Empty;
                            string combinedU = string.IsNullOrEmpty(sufU) ? baseU : Path.Combine(baseU, sufU);
                            if (File.Exists(combinedU)) return combinedU;
                        }
                    }

                    if (localBasePathOffset > 0 && linkInfoStart + localBasePathOffset < data.Length)
                    {
                        string baseA = ReadNullTerminatedAnsi(data, linkInfoStart + (int)localBasePathOffset);
                        string sufA = (commonPathSuffixOffset > 0 && linkInfoStart + commonPathSuffixOffset < data.Length)
                            ? ReadNullTerminatedAnsi(data, linkInfoStart + (int)commonPathSuffixOffset)
                            : string.Empty;
                        string combinedA = string.IsNullOrEmpty(sufA) ? baseA : Path.Combine(baseA, sufA);
                        if (File.Exists(combinedA)) return combinedA;
                    }
                }
            }

            // Fallback: scan UTF-16LE for an existing drive-rooted .exe path embedded in ExtraData/EnvironmentVariableDataBlock
            string utf16 = Encoding.Unicode.GetString(data);
            int exeIdx = utf16.IndexOf(".exe", StringComparison.OrdinalIgnoreCase);
            while (exeIdx > 3)
            {
                int colon = utf16.LastIndexOf(":\\", exeIdx, Math.Min(exeIdx, 260), StringComparison.Ordinal);
                if (colon > 0 && char.IsAsciiLetter(utf16[colon - 1]))
                {
                    string cand = utf16.Substring(colon - 1, exeIdx - (colon - 1) + 4);
                    if (cand.IndexOf('\0') < 0 && File.Exists(cand))
                    {
                        return cand;
                    }
                }
                exeIdx = utf16.IndexOf(".exe", exeIdx + 4, StringComparison.OrdinalIgnoreCase);
            }
        }
        catch
        {
        }
        return null;
    }

    private static string ReadNullTerminatedAnsi(byte[] data, int start)
    {
        int end = start;
        while (end < data.Length && data[end] != 0) end++;
        return Encoding.Default.GetString(data, start, end - start);
    }

    private static string ReadNullTerminatedUtf16(byte[] data, int start)
    {
        int end = start;
        while (end + 1 < data.Length && (data[end] != 0 || data[end + 1] != 0)) end += 2;
        return Encoding.Unicode.GetString(data, start, end - start);
    }
}
