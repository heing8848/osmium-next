using System.Diagnostics;
using System.Net;
using System.Net.Http;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Xml.Linq;
using Microsoft.Win32;
using Osmium.Core.Models;
using Osmium.Core.Network;

namespace Osmium.Core.Services;

public sealed class NetworkReadinessSnapshot
{
    public DateTimeOffset LastCheckedAtUtc { get; init; } = DateTimeOffset.UtcNow;
    public int PreferredUdpPort { get; init; }
    public bool IsElevated { get; init; }

    public bool FirewallChecked { get; init; }
    public bool FirewallAllowed { get; init; }
    public string FirewallSummary { get; init; } = "检测中...";

    public bool UpnpAttempted { get; init; }
    public bool UpnpMapped { get; init; }
    public bool UpnpBehindCgnat { get; init; }
    public string UpnpExternalEndpoint { get; init; } = string.Empty;
    public string UpnpRouterName { get; init; } = string.Empty;
    public string UpnpSummary { get; init; } = "等待检测";

    public bool HasLanIpv4 { get; init; }
    public bool HasTailscale { get; init; }
    public bool HasOtherMesh { get; init; }
    public bool HasGlobalIpv6 { get; init; }
    public List<string> DetectedChannels { get; init; } = [];
    public string ChannelsSummary { get; init; } = "检测中...";

    public bool WolReady { get; init; }
    public bool FastStartupDisabled { get; init; }
    public string WolSummary { get; init; } = "检测中...";

    public bool NeedsAttention => (FirewallChecked && !FirewallAllowed) || !WolReady || !FastStartupDisabled;

    public string OverallSummary
    {
        get
        {
            var parts = new List<string>();
            if (FirewallChecked)
            {
                parts.Add(FirewallAllowed ? "防火墙已放行" : "防火墙待放行");
            }
            if (UpnpAttempted)
            {
                if (UpnpMapped)
                {
                    parts.Add($"UPnP 直连已映射 ({UpnpExternalEndpoint})");
                }
                else if (UpnpBehindCgnat)
                {
                    parts.Add("运营商 NAT（已启用对称打洞）");
                }
                else
                {
                    parts.Add("UPnP 未发现（已启用双端打洞）");
                }
            }
            if (DetectedChannels.Count > 0)
            {
                parts.Add(string.Join(" / ", DetectedChannels));
            }
            return parts.Count > 0 ? string.Join(" · ", parts) : "正在自动检测网络环境...";
        }
    }
}

public sealed class NetworkAutoConfigService : IDisposable
{
    private const string FirewallRuleUdp = "Osmium Direct P2P (UDP)";
    private const string FirewallRuleTcp = "Osmium Direct P2P (TCP)";

    private static readonly string[] ProxyAdapterTokens =
    [
        "clash", "mihomo", "sing-box", "singbox", "v2ray", "flclash",
        "stelliberty", "hiddify", "verge", "nekobox", "nekoray",
        "shadowsocks", "xray", "nordlynx", "mullvad", "proton", "surfshark",
        "vethernet", "hyper-v", "wsl", "docker", "vmware", "vmnet",
        "virtualbox", "vbox", "npcap", "wintun"
    ];

    private static readonly string[] MeshAdapterTokens =
    [
        "zerotier", "easytier", "wireguard", "nebula", "netbird", "headscale", "wg0", "wg-", "zt"
    ];

    private readonly SettingsService _settings;
    private readonly LoggingService _log;
    private readonly SemaphoreSlim _refreshLock = new(1, 1);
    private readonly HttpClient _upnpHttp;
    private readonly Timer _upnpRenewTimer;
    private int _disposed;

    private string? _activeUpnpControlUrl;
    private string? _activeUpnpServiceType;
    private int _activeUpnpExternalPort;
    private int _activeUpnpExternalTcpPort;
    private string? _activePcpGatewayIp;
    private string? _activePcpLocalIp;
    private byte[]? _activePcpNonceUdp;
    private byte[]? _activePcpNonceTcp;
    private int _activePcpInternalPort;
    private bool _activeMappedViaPcp;
    private bool _activeMappedViaNatPmp;

    public NetworkReadinessSnapshot CurrentSnapshot { get; private set; } = new();
    public event Action<NetworkReadinessSnapshot>? ReadinessChanged;

    public NetworkAutoConfigService(SettingsService settings, LoggingService log)
    {
        _settings = settings;
        _log = log;

        var handler = new HttpClientHandler
        {
            UseProxy = false,
            AllowAutoRedirect = true
        };
        _upnpHttp = new HttpClient(handler)
        {
            Timeout = TimeSpan.FromSeconds(3)
        };

        int port = EnsurePersistentUdpPort();
        PublishPreferredUdpPortEnv(port);

        CurrentSnapshot = new NetworkReadinessSnapshot
        {
            PreferredUdpPort = port,
            IsElevated = IsProcessElevated()
        };

        _upnpRenewTimer = new Timer(_ =>
        {
            if (Volatile.Read(ref _disposed) != 0) return;
            if (_settings.Settings.Network.AutoUpnpPortMapping)
            {
                _ = RefreshReadinessAsync(allowSilentAutoFix: false);
            }
        }, null, TimeSpan.FromMinutes(45), TimeSpan.FromMinutes(45));
    }

    public int EnsurePersistentUdpPort()
    {
        var net = _settings.Settings.Network;
        if (net.PersistentDirectUdpPort is >= 1024 and <= 65535)
        {
            return net.PersistentDirectUdpPort;
        }

        int generated = RandomNumberGenerator.GetInt32(51200, 60000);
        net.PersistentDirectUdpPort = generated;
        try
        {
            _settings.SaveSettings();
        }
        catch (Exception ex)
        {
            _log.Warn($"Failed to persist generated PersistentDirectUdpPort={generated}: {ex.Message}");
        }

        return generated;
    }

    public void PublishPreferredUdpPortEnv(int port)
    {
        if (port is >= 1024 and <= 65535)
        {
            Environment.SetEnvironmentVariable("OSMIUM_PREFERRED_UDP_PORT", port.ToString());
        }
        else
        {
            Environment.SetEnvironmentVariable("OSMIUM_PREFERRED_UDP_PORT", null);
        }
    }

    public void StartBackgroundAutoConfig()
    {
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(350);
                if (Volatile.Read(ref _disposed) != 0) return;
                await RefreshReadinessAsync(allowSilentAutoFix: true);
            }
            catch (Exception ex)
            {
                _log.Warn($"Background network auto-config failed: {ex.Message}");
            }
        });
    }

    public async Task<NetworkReadinessSnapshot> RefreshReadinessAsync(
        bool allowSilentAutoFix = false,
        CancellationToken ct = default)
    {
        if (Volatile.Read(ref _disposed) != 0) return CurrentSnapshot;

        await _refreshLock.WaitAsync(ct);
        try
        {
            int preferredPort = EnsurePersistentUdpPort();
            PublishPreferredUdpPortEnv(preferredPort);

            bool isElevated = IsProcessElevated();
            var net = _settings.Settings.Network;

            // 1. Scan local direct network channels
            var (hasLan, hasTs, hasMesh, hasV6, channels, primaryLanIp, primaryGatewayIp) = ScanDirectChannels();

            // 2. Check Windows Firewall rules (and auto-add silently if already elevated)
            bool fwAllowed = CheckFirewallRulesExist();
            string fwSummary;
            if (!fwAllowed && allowSilentAutoFix && net.AutoConfigureFirewall && isElevated)
            {
                if (TryAddFirewallRulesDirect())
                {
                    fwAllowed = CheckFirewallRulesExist();
                }
            }
            fwSummary = fwAllowed
                ? "已放行 UDP/TCP 直连入站规则"
                : (isElevated ? "规则未生效，点击一键修复重试" : "未添加放行规则（建议点击一键自动配好）");

            // 3. UPnP IGD router port mapping
            bool upnpAttempted = false;
            bool upnpMapped = false;
            bool upnpBehindCgnat = false;
            string upnpEndpoint = string.Empty;
            string upnpRouter = string.Empty;
            string upnpSummary;

            if (!net.AutoUpnpPortMapping)
            {
                ClearUpnpEnv();
                upnpSummary = "已关闭自动 UPnP（可在下方开启）";
            }
            else if (string.IsNullOrEmpty(primaryLanIp))
            {
                ClearUpnpEnv();
                upnpAttempted = true;
                upnpSummary = "未检测到活跃局域网接口";
            }
            else
            {
                upnpAttempted = true;
                var upnpRes = await TryMapUpnpPortAsync(primaryLanIp, preferredPort, ct);
                if (!upnpRes.Mapped && !string.IsNullOrEmpty(primaryGatewayIp))
                {
                    var pcpRes = await TryMapPcpOrNatPmpPortAsync(primaryLanIp, primaryGatewayIp, preferredPort, ct);
                    if (pcpRes.Mapped)
                    {
                        upnpRes = pcpRes;
                    }
                }
                upnpRouter = upnpRes.RouterName;
                if (upnpRes.Mapped && !string.IsNullOrEmpty(upnpRes.ExternalIp))
                {
                    int mappedUdpPort = upnpRes.ExternalUdpPort > 0 ? upnpRes.ExternalUdpPort : preferredPort;
                    upnpBehindCgnat = !IsPublicRoutableIpv4(upnpRes.ExternalIp);
                    if (!upnpBehindCgnat)
                    {
                        upnpMapped = true;
                        upnpEndpoint = $"{upnpRes.ExternalIp}:{mappedUdpPort}";
                        Environment.SetEnvironmentVariable("OSMIUM_UPNP_INTERNAL_PORT", preferredPort.ToString());
                        Environment.SetEnvironmentVariable("OSMIUM_UPNP_EXTERNAL_ENDPOINT", upnpEndpoint);
                        if (upnpRes.ExternalTcpPort > 0)
                        {
                            Environment.SetEnvironmentVariable("OSMIUM_UPNP_TCP_INTERNAL_PORT", preferredPort.ToString());
                            Environment.SetEnvironmentVariable("OSMIUM_UPNP_TCP_EXTERNAL_ENDPOINT", $"{upnpRes.ExternalIp}:{upnpRes.ExternalTcpPort}");
                        }
                        else
                        {
                            Environment.SetEnvironmentVariable("OSMIUM_UPNP_TCP_INTERNAL_PORT", null);
                            Environment.SetEnvironmentVariable("OSMIUM_UPNP_TCP_EXTERNAL_ENDPOINT", null);
                        }
                        string protoTag = string.IsNullOrEmpty(upnpRes.ProtocolLabel) ? "UPnP" : upnpRes.ProtocolLabel;
                        upnpSummary = string.IsNullOrEmpty(upnpRouter)
                            ? $"{protoTag} 映射成功 · {upnpEndpoint}"
                            : $"{protoTag} 映射成功 ({upnpRouter}) · {upnpEndpoint}";
                    }
                    else
                    {
                        ClearUpnpEnv();
                        upnpSummary = $"路由器处于运营商内网 ({upnpRes.ExternalIp})，已自动启用对称打洞与低 TTL 预打洞";
                    }
                }
                else
                {
                    ClearUpnpEnv();
                    upnpSummary = string.IsNullOrEmpty(upnpRes.Detail)
                        ? "未发现支持 UPnP / PCP / NAT-PMP 的路由器（将使用双端 STUN + 生日打洞）"
                        : upnpRes.Detail;
                }
            }

            // 4. Wake-on-LAN & Fast Startup readiness (read-only check)
            var (wolReady, fastStartupDisabled, wolSummary) = CheckWolReadiness();

            var snap = new NetworkReadinessSnapshot
            {
                LastCheckedAtUtc = DateTimeOffset.UtcNow,
                PreferredUdpPort = preferredPort,
                IsElevated = isElevated,
                FirewallChecked = true,
                FirewallAllowed = fwAllowed,
                FirewallSummary = fwSummary,
                UpnpAttempted = upnpAttempted,
                UpnpMapped = upnpMapped,
                UpnpBehindCgnat = upnpBehindCgnat,
                UpnpExternalEndpoint = upnpEndpoint,
                UpnpRouterName = upnpRouter,
                UpnpSummary = upnpSummary,
                HasLanIpv4 = hasLan,
                HasTailscale = hasTs,
                HasOtherMesh = hasMesh,
                HasGlobalIpv6 = hasV6,
                DetectedChannels = channels,
                ChannelsSummary = channels.Count > 0
                    ? string.Join(" · ", channels)
                    : "仅检测到回环或未知网络接口",
                WolReady = wolReady,
                FastStartupDisabled = fastStartupDisabled,
                WolSummary = wolSummary
            };

            CurrentSnapshot = snap;
            _log.Info($"Network readiness: FW={fwAllowed}, UPnP={upnpMapped} ({upnpEndpoint}), Port={preferredPort}, Channels=[{snap.ChannelsSummary}], WoL={wolReady}/{fastStartupDisabled}");
            ReadinessChanged?.Invoke(snap);
            return snap;
        }
        finally
        {
            _refreshLock.Release();
        }
    }

    public async Task<(bool Ok, string Message, NetworkReadinessSnapshot Snapshot)> ApplyOneClickOptimizationAsync(
        CancellationToken ct = default)
    {
        try
        {
            int port = EnsurePersistentUdpPort();
            PublishPreferredUdpPortEnv(port);

            bool needElevatedScript = !CheckFirewallRulesExist() || !CheckWolReadiness().FastStartupDisabled || !CheckWolReadiness().WolReady;
            bool scriptRan = false;
            if (needElevatedScript)
            {
                scriptRan = await RunOneClickElevatedSetupScriptAsync(ct);
                if (!scriptRan)
                {
                    var cancelledSnap = await RefreshReadinessAsync(allowSilentAutoFix: false, ct);
                    return (false, "已取消管理员授权，防火墙/远程开机系统配置未修改（已完成 UPnP 与通道检测）。", cancelledSnap);
                }
            }

            // Re-run UPnP and full check
            var snap = await RefreshReadinessAsync(allowSilentAutoFix: true, ct);
            string msg = scriptRan
                ? $"一键自动配置完成：{snap.OverallSummary}"
                : $"当前网络与远程配置已处于最佳状态：{snap.OverallSummary}";
            return (true, msg, snap);
        }
        catch (Exception ex)
        {
            _log.Warn($"ApplyOneClickOptimizationAsync failed: {ex.Message}");
            var snap = await RefreshReadinessAsync(allowSilentAutoFix: false, ct);
            return (false, $"自动配置过程中出现错误：{ex.Message}", snap);
        }
    }

    private static bool IsProcessElevated()
    {
        try
        {
            using var id = WindowsIdentity.GetCurrent();
            var principal = new WindowsPrincipal(id);
            return principal.IsInRole(WindowsBuiltInRole.Administrator);
        }
        catch
        {
            return false;
        }
    }

    private static string ResolveMainExePath()
    {
        string? p = Environment.ProcessPath;
        if (!string.IsNullOrWhiteSpace(p) && File.Exists(p)) return p;
        string fallback = Path.Combine(AppContext.BaseDirectory, "Osmium.exe");
        return File.Exists(fallback) ? fallback : string.Empty;
    }

    private bool CheckFirewallRuleMatchesCurrentExe(string ruleName, string exePath)
    {
        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = "netsh",
                Arguments = $"advfirewall firewall show rule name=\"{ruleName}\" verbose",
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            using var proc = Process.Start(psi);
            if (proc == null) return false;
            string output = proc.StandardOutput.ReadToEnd();
            proc.WaitForExit(3000);
            if (proc.ExitCode != 0) return false;
            if (!output.Contains(ruleName, StringComparison.OrdinalIgnoreCase)) return false;
            return string.IsNullOrEmpty(exePath) ||
                   output.Contains(exePath, StringComparison.OrdinalIgnoreCase);
        }
        catch
        {
            return false;
        }
    }

    private bool CheckFirewallRulesExist()
    {
        string exePath = ResolveMainExePath();
        return CheckFirewallRuleMatchesCurrentExe(FirewallRuleUdp, exePath) &&
               CheckFirewallRuleMatchesCurrentExe(FirewallRuleTcp, exePath);
    }

    private bool TryAddFirewallRulesDirect()
    {
        string exePath = ResolveMainExePath();
        if (string.IsNullOrEmpty(exePath)) return false;
        try
        {
            RunNetshSilent($"advfirewall firewall delete rule name=\"{FirewallRuleUdp}\"");
            RunNetshSilent($"advfirewall firewall delete rule name=\"{FirewallRuleTcp}\"");
            bool okUdp = RunNetshSilent(
                $"advfirewall firewall add rule name=\"{FirewallRuleUdp}\" dir=in action=allow program=\"{exePath}\" protocol=UDP profile=any enable=yes");
            bool okTcp = RunNetshSilent(
                $"advfirewall firewall add rule name=\"{FirewallRuleTcp}\" dir=in action=allow program=\"{exePath}\" protocol=TCP profile=any enable=yes");

            string svcPath = Path.Combine(Path.GetDirectoryName(exePath) ?? string.Empty, "OsmiumService.exe");
            if (File.Exists(svcPath))
            {
                RunNetshSilent($"advfirewall firewall delete rule name=\"Osmium Service Direct P2P (UDP)\"");
                RunNetshSilent(
                    $"advfirewall firewall add rule name=\"Osmium Service Direct P2P (UDP)\" dir=in action=allow program=\"{svcPath}\" protocol=UDP profile=any enable=yes");
            }
            return okUdp && okTcp;
        }
        catch (Exception ex)
        {
            _log.Warn($"TryAddFirewallRulesDirect failed: {ex.Message}");
            return false;
        }
    }

    private static bool RunNetshSilent(string args)
    {
        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = "netsh",
                Arguments = args,
                UseShellExecute = false,
                CreateNoWindow = true
            };
            using var p = Process.Start(psi);
            if (p == null) return false;
            p.WaitForExit(4000);
            return p.ExitCode == 0;
        }
        catch
        {
            return false;
        }
    }

    private async Task<bool> RunOneClickElevatedSetupScriptAsync(CancellationToken ct)
    {
        string exePath = ResolveMainExePath();
        string svcPath = string.IsNullOrEmpty(exePath)
            ? string.Empty
            : Path.Combine(Path.GetDirectoryName(exePath) ?? string.Empty, "OsmiumService.exe");

        string escapedExe = exePath.Replace("'", "''");
        string escapedSvc = svcPath.Replace("'", "''");

        // GTWall-inspired zero-downtime setup: Firewall rules + Wired NIC WoL (-NoRestart!) + Disable Fast Startup
        string psScript = $@"
$ErrorActionPreference = 'SilentlyContinue'
$exe = '{escapedExe}'
$svc = '{escapedSvc}'

if ($exe -and (Test-Path $exe)) {{
    netsh advfirewall firewall delete rule name='{FirewallRuleUdp}' | Out-Null
    netsh advfirewall firewall delete rule name='{FirewallRuleTcp}' | Out-Null
    netsh advfirewall firewall add rule name='{FirewallRuleUdp}' dir=in action=allow program=""$exe"" protocol=UDP profile=any enable=yes | Out-Null
    netsh advfirewall firewall add rule name='{FirewallRuleTcp}' dir=in action=allow program=""$exe"" protocol=TCP profile=any enable=yes | Out-Null
}}
if ($svc -and (Test-Path $svc)) {{
    netsh advfirewall firewall delete rule name='Osmium Service Direct P2P (UDP)' | Out-Null
    netsh advfirewall firewall add rule name='Osmium Service Direct P2P (UDP)' dir=in action=allow program=""$svc"" protocol=UDP profile=any enable=yes | Out-Null
}}

# Disable Windows Fast Startup so S5 Wake-on-LAN works reliably
try {{
    $powerReg = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power'
    if (Test-Path $powerReg) {{
        Set-ItemProperty -Path $powerReg -Name 'HiberbootEnabled' -Type DWord -Value 0 -Force
    }}
}} catch {{}}

# Configure physical wired NIC Wake-on-LAN properties WITHOUT restarting adapters (-NoRestart)
try {{
    $wired = Get-NetAdapter -Physical | Where-Object {{ $_.Status -eq 'Up' -or $_.PhysicalMediaType -like '*802.3*' }}
    foreach ($nic in $wired) {{
        $desc = ($nic.InterfaceDescription + ' ' + $nic.Name).ToLowerInvariant()
        if ($desc -match 'wi-?fi|wireless|wlan|bluetooth|virtual|hyper-v|vmware|vbox|tailscale|zerotier|wintun') {{ continue }}
        $name = $nic.Name
        foreach ($kw in @('*WakeOnMagicPacket', 'WakeOnMagicPacket', 'S5WakeOnLan', 'EnablePME', 'WakeOnMagicPacketFromS5', '*ModernStandbyWoLMagicPacket')) {{
            try {{
                $prop = Get-NetAdapterAdvancedProperty -Name $name -RegistryKeyword $kw -ErrorAction SilentlyContinue
                if ($prop) {{
                    Set-NetAdapterAdvancedProperty -Name $name -RegistryKeyword $kw -RegistryValue 1 -NoRestart -ErrorAction SilentlyContinue
                }}
            }} catch {{}}
        }}
        try {{
            $ls = Get-NetAdapterAdvancedProperty -Name $name -RegistryKeyword 'WolShutdownLinkSpeed' -ErrorAction SilentlyContinue
            if ($ls) {{
                Set-NetAdapterAdvancedProperty -Name $name -RegistryKeyword 'WolShutdownLinkSpeed' -RegistryValue 0 -NoRestart -ErrorAction SilentlyContinue
            }}
        }} catch {{}}
        try {{
            powercfg /deviceenablewake ""$($nic.InterfaceDescription)"" | Out-Null
        }} catch {{}}
    }}
}} catch {{}}
exit 0
";

        string tempScript = Path.Combine(Path.GetTempPath(), $"osmium_netprep_{Guid.NewGuid():N}.ps1");
        try
        {
            await File.WriteAllTextAsync(tempScript, psScript, new UTF8Encoding(encoderShouldEmitUTF8Identifier: true), ct);
            bool elevated = IsProcessElevated();
            var psi = new ProcessStartInfo
            {
                FileName = "powershell.exe",
                Arguments = $"-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"{tempScript}\"",
                UseShellExecute = !elevated,
                CreateNoWindow = true,
                WindowStyle = ProcessWindowStyle.Hidden
            };
            if (!elevated)
            {
                psi.Verb = "runas";
            }

            using var proc = Process.Start(psi);
            if (proc == null) return false;
            await proc.WaitForExitAsync(ct);
            return proc.ExitCode == 0;
        }
        catch (System.ComponentModel.Win32Exception ex) when (ex.NativeErrorCode == 1223)
        {
            // User declined UAC prompt
            return false;
        }
        finally
        {
            try { if (File.Exists(tempScript)) File.Delete(tempScript); } catch { }
        }
    }

    private static (bool HasLan, bool HasTailscale, bool HasOtherMesh, bool HasGlobalV6, List<string> Channels, string PrimaryLanIp, string PrimaryGatewayIp)
        ScanDirectChannels()
    {
        bool hasLan = false;
        bool hasTs = false;
        bool hasMesh = false;
        bool hasV6 = false;
        string primaryLanIp = string.Empty;
        string primaryGatewayIp = string.Empty;
        var meshNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        try
        {
            foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (nic.OperationalStatus != OperationalStatus.Up) continue;
                if (nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;

                string label = $"{nic.Name} {nic.Description}".ToLowerInvariant();
                bool isTs = label.Contains("tailscale");
                bool isMesh = !isTs && MeshAdapterTokens.Any(t => label.Contains(t)) &&
                              !ProxyAdapterTokens.Take(16).Any(p => label.Contains(p));
                bool isProxyOrVirt = !isTs && !isMesh && ProxyAdapterTokens.Any(t => label.Contains(t));
                if (isProxyOrVirt) continue;

                var ipProps = nic.GetIPProperties();
                var gwAddr = ipProps.GatewayAddresses
                    .Select(g => g.Address)
                    .FirstOrDefault(a => a.AddressFamily == AddressFamily.InterNetwork && !IPAddress.Any.Equals(a));
                bool hasGateway = gwAddr != null;

                foreach (var ua in ipProps.UnicastAddresses)
                {
                    if (ua.Address.AddressFamily == AddressFamily.InterNetwork)
                    {
                        byte[] b = ua.Address.GetAddressBytes();
                        if (b[0] == 127 || b[0] == 0) continue;
                        if (b[0] == 169 && b[1] == 254) continue;
                        if (b[0] == 198 && (b[1] == 18 || b[1] == 19)) continue; // Clash Fake-IP

                        bool isCgnat100 = b[0] == 100 && b[1] >= 64 && b[1] <= 127;
                        if (isTs && isCgnat100)
                        {
                            hasTs = true;
                        }
                        else if (isMesh)
                        {
                            hasMesh = true;
                            if (label.Contains("zerotier")) meshNames.Add("ZeroTier");
                            else if (label.Contains("easytier")) meshNames.Add("EasyTier");
                            else if (label.Contains("wireguard") || label.Contains("wg")) meshNames.Add("WireGuard");
                            else if (label.Contains("nebula")) meshNames.Add("Nebula");
                            else meshNames.Add("虚拟组网");
                        }
                        else if (b[0] == 10 || (b[0] == 172 && b[1] >= 16 && b[1] <= 31) || (b[0] == 192 && b[1] == 168))
                        {
                            hasLan = true;
                            if (string.IsNullOrEmpty(primaryLanIp) || hasGateway)
                            {
                                primaryLanIp = ua.Address.ToString();
                                if (gwAddr != null)
                                {
                                    primaryGatewayIp = gwAddr.ToString();
                                }
                            }
                        }
                    }
                    else if (ua.Address.AddressFamily == AddressFamily.InterNetworkV6)
                    {
                        byte[] b = ua.Address.GetAddressBytes();
                        if ((b[0] & 0xE0) == 0x20)
                        {
                            // Exclude Teredo (2001:0000::), 6to4 (2002::), doc (2001:db8::)
                            if (b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x00 && b[3] == 0x00) continue;
                            if (b[0] == 0x20 && b[1] == 0x02) continue;
                            if (b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0D && b[3] == 0xB8) continue;
                            hasV6 = true;
                        }
                    }
                }
            }
        }
        catch
        {
        }

        var channels = new List<string>();
        if (hasLan) channels.Add("局域网 LAN");
        if (hasTs) channels.Add("Tailscale");
        if (hasMesh) channels.Add(meshNames.Count > 0 ? string.Join("/", meshNames) : "虚拟组网");
        if (hasV6) channels.Add("公网 IPv6");
        channels.Add("P2P 打洞");

        return (hasLan, hasTs, hasMesh, hasV6, channels, primaryLanIp, primaryGatewayIp);
    }

    private static (bool WolReady, bool FastStartupDisabled, string Summary) CheckWolReadiness()
    {
        bool fastStartupDisabled = false;
        try
        {
            using var key = Registry.LocalMachine.OpenSubKey(
                @"SYSTEM\CurrentControlSet\Control\Session Manager\Power", writable: false);
            if (key != null)
            {
                object? val = key.GetValue("HiberbootEnabled");
                fastStartupDisabled = val is int i && i == 0;
            }
        }
        catch
        {
        }

        var profile = WakeOnLanService.CollectLocalPowerProfile(allowRemotePower: true);
        bool wolReady = profile.WolReady && profile.MacAddresses.Count > 0;
        string summary;
        if (wolReady && fastStartupDisabled)
        {
            summary = $"有线网卡 WoL 已就绪 · 快速启动已关闭 ({profile.PrimaryMac})";
        }
        else if (!wolReady && profile.MacAddresses.Count == 0)
        {
            summary = fastStartupDisabled
                ? "当前未连接有线网卡（仅 Wi-Fi 无法关机唤醒）"
                : "未连接有线网卡 · 快速启动未关闭";
        }
        else
        {
            var missing = new List<string>();
            if (!wolReady) missing.Add("网卡魔术包未就绪");
            if (!fastStartupDisabled) missing.Add("快速启动未关闭");
            summary = $"{string.Join(" / ", missing)}（点击一键自动配好）";
        }

        return (wolReady, fastStartupDisabled, summary);
    }

    private sealed record UpnpMapResult(
        bool Mapped,
        string ExternalIp,
        string RouterName,
        string Detail,
        int ExternalUdpPort = 0,
        int ExternalTcpPort = 0,
        string ProtocolLabel = "UPnP");

    private async Task<UpnpMapResult> TryMapUpnpPortAsync(string localLanIp, int port, CancellationToken ct)
    {
        try
        {
            string? locationUrl = await DiscoverIgdLocationAsync(localLanIp, ct);
            if (string.IsNullOrEmpty(locationUrl))
            {
                return new UpnpMapResult(false, string.Empty, string.Empty,
                    "未发现开启 UPnP 的路由器（将自动尝试 PCP / NAT-PMP 与双端打洞）");
            }

            string descXml = await _upnpHttp.GetStringAsync(locationUrl, ct);
            var (controlUrl, serviceType, friendlyName) = ParseIgdControlService(locationUrl, descXml);
            if (string.IsNullOrEmpty(controlUrl) || string.IsNullOrEmpty(serviceType))
            {
                return new UpnpMapResult(false, string.Empty, friendlyName,
                    "路由器未暴露 WANIPConnection UPnP 服务");
            }

            string extIp = await QueryUpnpExternalIpAsync(controlUrl, serviceType, ct);

            // Try 3600s lease first; some home routers require lease=0 (permanent until deleted)
            bool mappedUdp = await SendAddPortMappingAsync(controlUrl, serviceType, localLanIp, port, "UDP", 3600, ct) ||
                             await SendAddPortMappingAsync(controlUrl, serviceType, localLanIp, port, "UDP", 0, ct);
            if (!mappedUdp)
            {
                return new UpnpMapResult(false, extIp, friendlyName,
                    "路由器拒绝了 UPnP 映射（可能已关闭或端口冲突）");
            }

            // Also map TCP on the same port best-effort for FastP2P Direct Bulk TCP file transfer!
            bool mappedTcp = await SendAddPortMappingAsync(controlUrl, serviceType, localLanIp, port, "TCP", 3600, ct) ||
                             await SendAddPortMappingAsync(controlUrl, serviceType, localLanIp, port, "TCP", 0, ct);

            _activeUpnpControlUrl = controlUrl;
            _activeUpnpServiceType = serviceType;
            _activeUpnpExternalPort = port;
            _activeUpnpExternalTcpPort = mappedTcp ? port : 0;

            if (string.IsNullOrEmpty(extIp))
            {
                return new UpnpMapResult(false, string.Empty, friendlyName,
                    "已添加 UPnP 端口映射，但未获取到路由器公网 IP");
            }

            return new UpnpMapResult(true, extIp, friendlyName, string.Empty, port, mappedTcp ? port : 0, "UPnP");
        }
        catch (OperationCanceledException)
        {
            return new UpnpMapResult(false, string.Empty, string.Empty, "UPnP 探测超时");
        }
        catch (Exception ex)
        {
            _log.Warn($"UPnP IGD mapping failed: {ex.Message}");
            return new UpnpMapResult(false, string.Empty, string.Empty,
                "未发现可用 UPnP 路由器（将使用 PCP / NAT-PMP 与双端 STUN 打洞）");
        }
    }

    private async Task<UpnpMapResult> TryMapPcpOrNatPmpPortAsync(
        string localLanIp, string gatewayIp, int port, CancellationToken ct)
    {
        if (!IPAddress.TryParse(localLanIp, out var localAddr) ||
            !IPAddress.TryParse(gatewayIp, out var gwAddr) ||
            localAddr.AddressFamily != AddressFamily.InterNetwork ||
            gwAddr.AddressFamily != AddressFamily.InterNetwork)
        {
            return new UpnpMapResult(false, string.Empty, string.Empty, string.Empty);
        }

        var gwEp = new IPEndPoint(gwAddr, PcpNatPmpCodec.GatewayPort);

        async Task<byte[]?> UdpExchangeAsync(UdpClient client, byte[] payload, int timeoutMs)
        {
            try
            {
                await client.SendAsync(payload, payload.Length, gwEp);
                using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                cts.CancelAfter(timeoutMs);
                var res = await client.ReceiveAsync(cts.Token);
                if (res.RemoteEndPoint.Address.Equals(gwAddr))
                {
                    return res.Buffer;
                }
            }
            catch
            {
            }
            return null;
        }

        try
        {
            using var udp = new UdpClient(new IPEndPoint(localAddr, 0));

            // 1) Try PCP (RFC 6887) first: returns both external IP and mapped port in 1 RTT!
            byte[] nonceUdp = _activePcpNonceUdp is { Length: 12 } ? _activePcpNonceUdp : RandomNumberGenerator.GetBytes(12);
            byte[] pcpUdpReq = PcpNatPmpCodec.BuildPcpMapRequest(localAddr, port, port, isTcp: false, lifetimeSeconds: 3600, nonceUdp);
            byte[]? pcpUdpResp = await UdpExchangeAsync(udp, pcpUdpReq, 450);
            if (pcpUdpResp != null &&
                PcpNatPmpCodec.TryParsePcpMapResponse(pcpUdpResp, nonceUdp, isTcp: false, port,
                    out var pcpExtIp, out int pcpExtUdpPort, out _))
            {
                byte[] nonceTcp = _activePcpNonceTcp is { Length: 12 } ? _activePcpNonceTcp : RandomNumberGenerator.GetBytes(12);
                byte[] pcpTcpReq = PcpNatPmpCodec.BuildPcpMapRequest(localAddr, port, port, isTcp: true, lifetimeSeconds: 3600, nonceTcp);
                byte[]? pcpTcpResp = await UdpExchangeAsync(udp, pcpTcpReq, 350);
                int pcpExtTcpPort = 0;
                if (pcpTcpResp != null &&
                    PcpNatPmpCodec.TryParsePcpMapResponse(pcpTcpResp, nonceTcp, isTcp: true, port,
                        out _, out int mappedTcp, out _))
                {
                    pcpExtTcpPort = mappedTcp;
                }

                _activePcpGatewayIp = gatewayIp;
                _activePcpLocalIp = localLanIp;
                _activePcpNonceUdp = nonceUdp;
                _activePcpNonceTcp = pcpExtTcpPort > 0 ? nonceTcp : null;
                _activePcpInternalPort = port;
                _activeMappedViaPcp = true;
                _activeMappedViaNatPmp = false;
                _log.Info($"PCP (RFC 6887) mapped UDP={pcpExtIp}:{pcpExtUdpPort} TCP={pcpExtTcpPort} via {gatewayIp}");
                return new UpnpMapResult(true, pcpExtIp.ToString(), $"PCP {gatewayIp}", string.Empty,
                    pcpExtUdpPort, pcpExtTcpPort, "PCP");
            }

            // 2) Try NAT-PMP (RFC 6886) fallback
            byte[] pmpAddrResp = await UdpExchangeAsync(udp, PcpNatPmpCodec.BuildNatPmpPublicAddressRequest(), 400) ?? [];
            if (PcpNatPmpCodec.TryParseNatPmpPublicAddressResponse(pmpAddrResp, out var pmpExtIp))
            {
                byte[] pmpUdpReq = PcpNatPmpCodec.BuildNatPmpMapRequest(port, port, isTcp: false, lifetimeSeconds: 3600);
                byte[]? pmpUdpResp = await UdpExchangeAsync(udp, pmpUdpReq, 400);
                if (pmpUdpResp != null &&
                    PcpNatPmpCodec.TryParseNatPmpMapResponse(pmpUdpResp, isTcp: false, port, out int pmpExtUdpPort, out _))
                {
                    byte[] pmpTcpReq = PcpNatPmpCodec.BuildNatPmpMapRequest(port, port, isTcp: true, lifetimeSeconds: 3600);
                    byte[]? pmpTcpResp = await UdpExchangeAsync(udp, pmpTcpReq, 350);
                    int pmpExtTcpPort = 0;
                    if (pmpTcpResp != null &&
                        PcpNatPmpCodec.TryParseNatPmpMapResponse(pmpTcpResp, isTcp: true, port, out int mappedTcp, out _))
                    {
                        pmpExtTcpPort = mappedTcp;
                    }

                    _activePcpGatewayIp = gatewayIp;
                    _activePcpLocalIp = localLanIp;
                    _activePcpInternalPort = port;
                    _activeMappedViaPcp = false;
                    _activeMappedViaNatPmp = true;
                    _log.Info($"NAT-PMP (RFC 6886) mapped UDP={pmpExtIp}:{pmpExtUdpPort} TCP={pmpExtTcpPort} via {gatewayIp}");
                    return new UpnpMapResult(true, pmpExtIp.ToString(), $"NAT-PMP {gatewayIp}", string.Empty,
                        pmpExtUdpPort, pmpExtTcpPort, "NAT-PMP");
                }
            }
        }
        catch (Exception ex)
        {
            _log.Info($"PCP/NAT-PMP probe via {gatewayIp} did not succeed: {ex.Message}");
        }

        return new UpnpMapResult(false, string.Empty, string.Empty, string.Empty);
    }

    private static async Task<string?> DiscoverIgdLocationAsync(string localLanIp, CancellationToken ct)
    {
        if (!IPAddress.TryParse(localLanIp, out var bindIp)) bindIp = IPAddress.Any;
        using var udp = new UdpClient(new IPEndPoint(bindIp, 0));
        udp.Client.ReceiveTimeout = 600;
        var mcast = new IPEndPoint(IPAddress.Parse("239.255.255.250"), 1900);

        string[] targets =
        [
            "urn:schemas-upnp-org:device:InternetGatewayDevice:1",
            "urn:schemas-upnp-org:service:WANIPConnection:1",
            "urn:schemas-upnp-org:service:WANIPConnection:2",
            "urn:schemas-upnp-org:service:WANPPPConnection:1"
        ];

        foreach (string st in targets)
        {
            string req =
                "M-SEARCH * HTTP/1.1\r\n" +
                "HOST: 239.255.255.250:1900\r\n" +
                "MAN: \"ssdp:discover\"\r\n" +
                "MX: 1\r\n" +
                $"ST: {st}\r\n\r\n";
            byte[] bytes = Encoding.ASCII.GetBytes(req);
            try { await udp.SendAsync(bytes, bytes.Length, mcast); } catch { }
        }

        using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeoutCts.CancelAfter(1600);
        while (!timeoutCts.IsCancellationRequested)
        {
            try
            {
                var res = await udp.ReceiveAsync(timeoutCts.Token);
                string resp = Encoding.UTF8.GetString(res.Buffer);
                foreach (string rawLine in resp.Split('\n'))
                {
                    string line = rawLine.Trim();
                    if (line.StartsWith("LOCATION:", StringComparison.OrdinalIgnoreCase))
                    {
                        string loc = line["LOCATION:".Length..].Trim();
                        if (Uri.TryCreate(loc, UriKind.Absolute, out _))
                        {
                            return loc;
                        }
                    }
                }
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch
            {
                break;
            }
        }
        return null;
    }

    private static (string ControlUrl, string ServiceType, string FriendlyName) ParseIgdControlService(
        string locationUrl, string xml)
    {
        try
        {
            var doc = XDocument.Parse(xml);
            string friendlyName = doc.Descendants()
                .FirstOrDefault(e => e.Name.LocalName == "friendlyName")?.Value?.Trim() ?? string.Empty;

            string[] preferredServices =
            [
                "urn:schemas-upnp-org:service:WANIPConnection:2",
                "urn:schemas-upnp-org:service:WANIPConnection:1",
                "urn:schemas-upnp-org:service:WANPPPConnection:1"
            ];

            var services = doc.Descendants().Where(e => e.Name.LocalName == "service").ToList();
            foreach (string targetSt in preferredServices)
            {
                foreach (var svc in services)
                {
                    string st = svc.Elements().FirstOrDefault(e => e.Name.LocalName == "serviceType")?.Value?.Trim() ?? string.Empty;
                    if (!string.Equals(st, targetSt, StringComparison.OrdinalIgnoreCase)) continue;
                    string ctrl = svc.Elements().FirstOrDefault(e => e.Name.LocalName == "controlURL")?.Value?.Trim() ?? string.Empty;
                    if (string.IsNullOrEmpty(ctrl)) continue;

                    var baseUri = new Uri(locationUrl);
                    var fullCtrl = new Uri(baseUri, ctrl);
                    return (fullCtrl.ToString(), st, friendlyName);
                }
            }
            return (string.Empty, string.Empty, friendlyName);
        }
        catch
        {
            return (string.Empty, string.Empty, string.Empty);
        }
    }

    private async Task<string> QueryUpnpExternalIpAsync(string controlUrl, string serviceType, CancellationToken ct)
    {
        string body =
            "<?xml version=\"1.0\"?>" +
            "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">" +
            "<s:Body>" +
            $"<u:GetExternalIPAddress xmlns:u=\"{serviceType}\"/>" +
            "</s:Body></s:Envelope>";

        using var req = new HttpRequestMessage(HttpMethod.Post, controlUrl);
        req.Headers.Add("SOAPACTION", $"\"{serviceType}#GetExternalIPAddress\"");
        req.Content = new StringContent(body, Encoding.UTF8, "text/xml");
        using var resp = await _upnpHttp.SendAsync(req, ct);
        if (!resp.IsSuccessStatusCode) return string.Empty;
        string xml = await resp.Content.ReadAsStringAsync(ct);
        var doc = XDocument.Parse(xml);
        return doc.Descendants().FirstOrDefault(e => e.Name.LocalName == "NewExternalIPAddress")?.Value?.Trim() ?? string.Empty;
    }

    private async Task<bool> SendAddPortMappingAsync(
        string controlUrl, string serviceType, string internalIp, int port, string protocol, int leaseSeconds, CancellationToken ct)
    {
        string body =
            "<?xml version=\"1.0\"?>" +
            "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">" +
            "<s:Body>" +
            $"<u:AddPortMapping xmlns:u=\"{serviceType}\">" +
            "<NewRemoteHost></NewRemoteHost>" +
            $"<NewExternalPort>{port}</NewExternalPort>" +
            $"<NewProtocol>{protocol}</NewProtocol>" +
            $"<NewInternalPort>{port}</NewInternalPort>" +
            $"<NewInternalClient>{internalIp}</NewInternalClient>" +
            "<NewEnabled>1</NewEnabled>" +
            "<NewPortMappingDescription>Osmium P2P Direct</NewPortMappingDescription>" +
            $"<NewLeaseDuration>{leaseSeconds}</NewLeaseDuration>" +
            "</u:AddPortMapping>" +
            "</s:Body></s:Envelope>";

        using var req = new HttpRequestMessage(HttpMethod.Post, controlUrl);
        req.Headers.Add("SOAPACTION", $"\"{serviceType}#AddPortMapping\"");
        req.Content = new StringContent(body, Encoding.UTF8, "text/xml");
        using var resp = await _upnpHttp.SendAsync(req, ct);
        return resp.IsSuccessStatusCode;
    }

    private void TryDeleteActiveUpnpMappingBestEffort()
    {
        string? url = _activeUpnpControlUrl;
        string? st = _activeUpnpServiceType;
        int port = _activeUpnpExternalPort;
        int tcpPort = _activeUpnpExternalTcpPort;
        if (!string.IsNullOrEmpty(url) && !string.IsNullOrEmpty(st) && port > 0)
        {
            void DeleteProto(int extPort, string proto)
            {
                try
                {
                    string body =
                        "<?xml version=\"1.0\"?>" +
                        "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">" +
                        "<s:Body>" +
                        $"<u:DeletePortMapping xmlns:u=\"{st}\">" +
                        "<NewRemoteHost></NewRemoteHost>" +
                        $"<NewExternalPort>{extPort}</NewExternalPort>" +
                        $"<NewProtocol>{proto}</NewProtocol>" +
                        "</u:DeletePortMapping>" +
                        "</s:Body></s:Envelope>";
                    using var req = new HttpRequestMessage(HttpMethod.Post, url);
                    req.Headers.Add("SOAPACTION", $"\"{st}#DeletePortMapping\"");
                    req.Content = new StringContent(body, Encoding.UTF8, "text/xml");
                    using var cts = new CancellationTokenSource(800);
                    _upnpHttp.SendAsync(req, cts.Token).GetAwaiter().GetResult();
                }
                catch
                {
                }
            }
            DeleteProto(port, "UDP");
            if (tcpPort > 0) DeleteProto(tcpPort, "TCP");
        }

        if ((_activeMappedViaPcp || _activeMappedViaNatPmp) &&
            !string.IsNullOrEmpty(_activePcpGatewayIp) &&
            !string.IsNullOrEmpty(_activePcpLocalIp) &&
            _activePcpInternalPort > 0 &&
            IPAddress.TryParse(_activePcpGatewayIp, out var gwAddr) &&
            IPAddress.TryParse(_activePcpLocalIp, out var localAddr))
        {
            try
            {
                using var udp = new UdpClient(new IPEndPoint(localAddr, 0));
                var gwEp = new IPEndPoint(gwAddr, PcpNatPmpCodec.GatewayPort);
                if (_activeMappedViaPcp)
                {
                    if (_activePcpNonceUdp is { Length: 12 })
                    {
                        byte[] delUdp = PcpNatPmpCodec.BuildPcpMapRequest(localAddr, _activePcpInternalPort, 0, false, 0, _activePcpNonceUdp);
                        udp.Send(delUdp, delUdp.Length, gwEp);
                    }
                    if (_activePcpNonceTcp is { Length: 12 })
                    {
                        byte[] delTcp = PcpNatPmpCodec.BuildPcpMapRequest(localAddr, _activePcpInternalPort, 0, true, 0, _activePcpNonceTcp);
                        udp.Send(delTcp, delTcp.Length, gwEp);
                    }
                }
                else if (_activeMappedViaNatPmp)
                {
                    byte[] delUdp = PcpNatPmpCodec.BuildNatPmpMapRequest(_activePcpInternalPort, 0, false, 0);
                    udp.Send(delUdp, delUdp.Length, gwEp);
                    byte[] delTcp = PcpNatPmpCodec.BuildNatPmpMapRequest(_activePcpInternalPort, 0, true, 0);
                    udp.Send(delTcp, delTcp.Length, gwEp);
                }
            }
            catch
            {
            }
        }
    }

    private static void ClearUpnpEnv()
    {
        Environment.SetEnvironmentVariable("OSMIUM_UPNP_INTERNAL_PORT", null);
        Environment.SetEnvironmentVariable("OSMIUM_UPNP_EXTERNAL_ENDPOINT", null);
        Environment.SetEnvironmentVariable("OSMIUM_UPNP_TCP_INTERNAL_PORT", null);
        Environment.SetEnvironmentVariable("OSMIUM_UPNP_TCP_EXTERNAL_ENDPOINT", null);
    }

    private static bool IsPublicRoutableIpv4(string ipStr)
    {
        if (!IPAddress.TryParse(ipStr, out var ip) || ip.AddressFamily != AddressFamily.InterNetwork)
            return false;
        byte[] b = ip.GetAddressBytes();
        if (b[0] == 0 || b[0] == 10 || b[0] == 127 || b[0] >= 224) return false;
        if (b[0] == 100 && b[1] >= 64 && b[1] <= 127) return false; // CGNAT 100.64/10
        if (b[0] == 169 && b[1] == 254) return false;
        if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return false;
        if (b[0] == 192 && b[1] == 168) return false;
        if (b[0] == 198 && (b[1] == 18 || b[1] == 19)) return false;
        return true;
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        _upnpRenewTimer.Dispose();
        TryDeleteActiveUpnpMappingBestEffort();
        ClearUpnpEnv();
        _upnpHttp.Dispose();
        _refreshLock.Dispose();
    }
}
