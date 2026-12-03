using System.Text.Json;
using System.Text.RegularExpressions;

namespace Osmium.Core.Network;

public enum ConnectionStage
{
    Signaling,
    IceGathering,
    IceConnectivity,
    CandidateSelected,
    TurnRelay,
    CloudRelay,
    Dtls,
    DataChannel,
    Connected,
    Failed
}

public sealed class ConnectionDiagnostics
{
    private const int MaxStageHistoryEntries = 24;

    private static readonly Regex SensitiveKeyValueRegex = new(
        @"(?i)(password|passwd|credential|secret|ltoken|token)\s*([:=])\s*[^\s,;&]+",
        RegexOptions.Compiled | RegexOptions.CultureInvariant);

    private static readonly Regex SensitiveUriUserInfoRegex = new(
        @"(?i)((?:ws|wss|http|https|turn|turns|stun|stuns)://)[^/\s@]+@",
        RegexOptions.Compiled | RegexOptions.CultureInvariant);

    private readonly object _gate = new();
    private readonly List<string> _localCandidates = [];
    private readonly List<string> _remoteCandidates = [];
    private readonly List<string> _stageHistory = [];
    private string _transportKind;
    private ConnectionStage _stage = ConnectionStage.Signaling;
    private ConnectionStage? _failureStage;
    private string _detail = string.Empty;
    private string _failureReason = string.Empty;
    private string _selectedCandidatePair = string.Empty;
    private string _selectedRoute = string.Empty;
    private bool _isTurnRelay;
    private bool _isTailscale;
    private DateTimeOffset _updatedAt = DateTimeOffset.UtcNow;

    public ConnectionDiagnostics(string transportKind = "WebRTC")
    {
        _transportKind = string.IsNullOrWhiteSpace(transportKind) ? "WebRTC" : transportKind.Trim();
    }

    public string TransportKind
    {
        get { lock (_gate) return _transportKind; }
        init => _transportKind = string.IsNullOrWhiteSpace(value) ? "WebRTC" : value.Trim();
    }

    public ConnectionStage Stage
    {
        get { lock (_gate) return _stage; }
    }

    public ConnectionStage? FailureStage
    {
        get { lock (_gate) return _failureStage; }
    }

    public string FailureReason
    {
        get { lock (_gate) return _failureReason; }
    }

    public string SelectedCandidatePair
    {
        get { lock (_gate) return _selectedCandidatePair; }
    }

    public string SelectedRoute
    {
        get { lock (_gate) return _selectedRoute; }
    }

    public bool IsTurnRelay
    {
        get { lock (_gate) return _isTurnRelay; }
    }

    public bool IsTailscale
    {
        get { lock (_gate) return _isTailscale; }
    }

    public DateTimeOffset UpdatedAt
    {
        get { lock (_gate) return _updatedAt; }
    }

    public IReadOnlyList<string> LocalCandidates
    {
        get { lock (_gate) return [.. _localCandidates]; }
    }

    public IReadOnlyList<string> RemoteCandidates
    {
        get { lock (_gate) return [.. _remoteCandidates]; }
    }

    public IReadOnlyList<string> StageHistory
    {
        get { lock (_gate) return [.. _stageHistory]; }
    }

    public void SetTransportKind(string transportKind)
    {
        if (string.IsNullOrWhiteSpace(transportKind)) return;
        lock (_gate)
        {
            _transportKind = transportKind.Trim();
            _updatedAt = DateTimeOffset.UtcNow;
        }
    }

    public void SetStage(ConnectionStage stage, string detail = "")
    {
        string clean = SanitizeDetail(detail);
        lock (_gate)
        {
            if (stage == ConnectionStage.Failed && _stage != ConnectionStage.Failed && _failureStage == null)
            {
                _failureStage = _stage;
                _failureReason = clean;
            }
            else if (stage != ConnectionStage.Failed)
            {
                _failureStage = null;
                _failureReason = string.Empty;
            }

            if (stage == ConnectionStage.TurnRelay)
            {
                _isTurnRelay = true;
                if (string.IsNullOrEmpty(_selectedRoute)) _selectedRoute = "TURN Relay";
            }
            else if (stage == ConnectionStage.CloudRelay && string.IsNullOrEmpty(_selectedRoute))
            {
                _selectedRoute = "WSS Cloud Relay";
            }

            _stage = stage;
            _detail = clean;
            _updatedAt = DateTimeOffset.UtcNow;
            AppendHistoryLocked(stage, clean);
        }
    }

    public void MarkCandidateSelected(
        string localCandidateOrEndpoint,
        string remoteCandidateOrEndpoint,
        string routeLabel,
        bool isTurnRelay = false,
        bool isTailscale = false)
    {
        string cleanLocal = SanitizeDetail(localCandidateOrEndpoint);
        string cleanRemote = SanitizeDetail(remoteCandidateOrEndpoint);
        string cleanRoute = SanitizeDetail(routeLabel);
        string pair = string.IsNullOrEmpty(cleanLocal)
            ? cleanRemote
            : (string.IsNullOrEmpty(cleanRemote) ? cleanLocal : $"{cleanLocal} <-> {cleanRemote}");

        lock (_gate)
        {
            _selectedCandidatePair = pair;
            _selectedRoute = cleanRoute;
            _isTurnRelay = isTurnRelay;
            _isTailscale = isTailscale;
            _stage = isTurnRelay ? ConnectionStage.TurnRelay : ConnectionStage.CandidateSelected;
            _detail = string.IsNullOrEmpty(cleanRoute) ? pair : $"{cleanRoute} ({pair})";
            _failureStage = null;
            _failureReason = string.Empty;
            _updatedAt = DateTimeOffset.UtcNow;
            AppendHistoryLocked(_stage, _detail);
        }
    }

    public void MarkTurnRelay(string relayEndpointOrPair)
    {
        string clean = SanitizeDetail(relayEndpointOrPair);
        lock (_gate)
        {
            _isTurnRelay = true;
            _selectedRoute = "TURN Relay";
            if (!string.IsNullOrEmpty(clean))
            {
                _selectedCandidatePair = clean;
            }

            _stage = ConnectionStage.TurnRelay;
            _detail = string.IsNullOrEmpty(clean) ? "TURN relay active" : clean;
            _failureStage = null;
            _failureReason = string.Empty;
            _updatedAt = DateTimeOffset.UtcNow;
            AppendHistoryLocked(ConnectionStage.TurnRelay, _detail);
        }
    }

    public void MarkCloudRelay(string relayEndpoint)
    {
        string clean = SanitizeDetail(relayEndpoint);
        lock (_gate)
        {
            _isTurnRelay = false;
            _selectedRoute = "WSS Cloud Relay";
            _selectedCandidatePair = clean;
            _stage = ConnectionStage.CloudRelay;
            _detail = string.IsNullOrEmpty(clean) ? "WSS relay active" : clean;
            _failureStage = null;
            _failureReason = string.Empty;
            _updatedAt = DateTimeOffset.UtcNow;
            AppendHistoryLocked(ConnectionStage.CloudRelay, _detail);
        }
    }

    public void MarkConnected(string detail = "")
    {
        string clean = SanitizeDetail(detail);
        lock (_gate)
        {
            _stage = ConnectionStage.Connected;
            if (!string.IsNullOrEmpty(clean)) _detail = clean;
            _failureStage = null;
            _failureReason = string.Empty;
            _updatedAt = DateTimeOffset.UtcNow;
            AppendHistoryLocked(ConnectionStage.Connected, _detail);
        }
    }

    public void MarkFailed(ConnectionStage failedAtStage, string reason)
    {
        string clean = SanitizeDetail(reason);
        lock (_gate)
        {
            _failureStage = failedAtStage;
            _failureReason = clean;
            _stage = ConnectionStage.Failed;
            _detail = string.IsNullOrEmpty(clean)
                ? $"Failed at {failedAtStage}"
                : $"Failed at {failedAtStage}: {clean}";
            _updatedAt = DateTimeOffset.UtcNow;
            AppendHistoryLocked(ConnectionStage.Failed, _detail);
        }
    }

    public void AddLocalCandidate(string candidate)
    {
        string clean = SanitizeDetail(candidate);
        if (string.IsNullOrWhiteSpace(clean)) return;
        lock (_gate)
        {
            if (!_localCandidates.Contains(clean, StringComparer.Ordinal))
            {
                _localCandidates.Add(clean);
            }

            _updatedAt = DateTimeOffset.UtcNow;
        }
    }

    public void AddRemoteCandidate(string candidate)
    {
        string clean = SanitizeDetail(candidate);
        if (string.IsNullOrWhiteSpace(clean)) return;
        lock (_gate)
        {
            if (!_remoteCandidates.Contains(clean, StringComparer.Ordinal))
            {
                _remoteCandidates.Add(clean);
            }

            _updatedAt = DateTimeOffset.UtcNow;
        }
    }

    public void AddCandidatesFromJson(string? candidatesJson, bool isLocal)
    {
        if (string.IsNullOrWhiteSpace(candidatesJson)) return;
        try
        {
            using var doc = JsonDocument.Parse(candidatesJson);
            if (doc.RootElement.ValueKind != JsonValueKind.Array) return;
            foreach (var item in doc.RootElement.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object) continue;
                string ip = item.TryGetProperty("ip", out var ipEl) && ipEl.ValueKind == JsonValueKind.String
                    ? ipEl.GetString() ?? string.Empty
                    : string.Empty;
                int port = item.TryGetProperty("port", out var pEl) && pEl.ValueKind == JsonValueKind.Number &&
                           pEl.TryGetInt32(out int p)
                    ? p
                    : 0;
                string type = item.TryGetProperty("type", out var tEl) && tEl.ValueKind == JsonValueKind.String
                    ? tEl.GetString() ?? "host"
                    : "host";
                if (string.IsNullOrEmpty(ip) || port <= 0) continue;
                string formatted = ip.Contains(':', StringComparison.Ordinal)
                    ? $"{type} [{ip}]:{port}"
                    : $"{type} {ip}:{port}";
                if (isLocal) AddLocalCandidate(formatted);
                else AddRemoteCandidate(formatted);
            }
        }
        catch
        {
        }
    }

    public static bool IsIceCandidateRelay(string? candidateSdp)
    {
        if (string.IsNullOrWhiteSpace(candidateSdp)) return false;
        return candidateSdp.Contains(" typ relay", StringComparison.OrdinalIgnoreCase);
    }

    public static bool IsEndpointTailscale(string? text)
    {
        if (string.IsNullOrWhiteSpace(text)) return false;
        if (text.Contains("ts4", StringComparison.OrdinalIgnoreCase) ||
            text.Contains("tailscale", StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }

        // Match 100.(64..127).x.y CGNAT/Tailscale range
        var match = Regex.Match(text, @"\b100\.(\d{1,3})\.\d{1,3}\.\d{1,3}\b");
        return match.Success && int.TryParse(match.Groups[1].Value, out int secondOctet) &&
               secondOctet is >= 64 and <= 127;
    }

    public static string SanitizeDetail(string? detail)
    {
        if (string.IsNullOrWhiteSpace(detail)) return string.Empty;
        string trimmed = detail.Trim();
        string step1 = SensitiveUriUserInfoRegex.Replace(trimmed, "$1[REDACTED]@");
        return SensitiveKeyValueRegex.Replace(step1, "$1$2[REDACTED]");
    }

    public string ToDisplayText()
    {
        lock (_gate)
        {
            string candidates = $"本地候选 {_localCandidates.Count}，远端候选 {_remoteCandidates.Count}";
            string stagePart = _stage == ConnectionStage.Failed && _failureStage != null
                ? $"{_stage}(阶段:{_failureStage})"
                : _stage.ToString();
            var parts = new List<string>(5)
            {
                _transportKind,
                stagePart,
                candidates
            };

            if (!string.IsNullOrEmpty(_selectedRoute))
            {
                parts.Add(_isTurnRelay ? $"路径:{_selectedRoute}[中继]" : $"路径:{_selectedRoute}");
            }

            if (!string.IsNullOrEmpty(_selectedCandidatePair))
            {
                parts.Add($"候选对:{_selectedCandidatePair}");
            }
            else if (!string.IsNullOrEmpty(_detail))
            {
                parts.Add(_detail);
            }

            if (_stage == ConnectionStage.Failed && !string.IsNullOrEmpty(_failureReason) &&
                !parts[^1].Contains(_failureReason, StringComparison.Ordinal))
            {
                parts.Add(_failureReason);
            }

            return string.Join(" / ", parts);
        }
    }

    private void AppendHistoryLocked(ConnectionStage stage, string detail)
    {
        string entry = string.IsNullOrEmpty(detail) ? stage.ToString() : $"{stage}:{detail}";
        if (_stageHistory.Count > 0 && string.Equals(_stageHistory[^1], entry, StringComparison.Ordinal))
        {
            return;
        }

        if (_stageHistory.Count >= MaxStageHistoryEntries)
        {
            _stageHistory.RemoveAt(0);
        }

        _stageHistory.Add(entry);
    }
}
