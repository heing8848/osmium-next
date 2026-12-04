using System.Net;
using System.Net.Http;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Text;
using System.Text.RegularExpressions;

namespace Osmium.Core.Network;

public static class RelayDiagnostics
{
    private static readonly string[] CorrelationHeaderKeys =
    [
        "x-request-id", "x-correlation-id", "cf-ray", "x-trace-id", "request-id", "traceparent"
    ];

    public static string SanitizeErrorText(string? text)
    {
        if (string.IsNullOrWhiteSpace(text)) return string.Empty;
        return Regex.Replace(
            text,
            @"([?&]token=)[^&\s""']+",
            "$1<redacted>",
            RegexOptions.IgnoreCase);
    }

    public static string FormatFailure(
        Uri relayUri,
        int localRole,
        string stage,
        HttpStatusCode statusCode,
        IReadOnlyDictionary<string, IEnumerable<string>>? responseHeaders,
        Exception? ex)
    {
        string role = localRole == 2 ? "host" : "client";
        string node = $"{relayUri.Scheme}://{relayUri.Authority}{relayUri.AbsolutePath}";
        string sessionId = ExtractQueryParam(relayUri.Query, "sessionId");
        string corrId = ExtractCorrelationId(responseHeaders);

        int httpStatus = (int)statusCode;
        string wsErr = string.Empty;
        string sockErr = string.Empty;
        for (Exception? cur = ex; cur != null; cur = cur.InnerException)
        {
            if (cur is WebSocketException wse && string.IsNullOrEmpty(wsErr))
            {
                wsErr = wse.WebSocketErrorCode.ToString();
            }
            else if (cur is HttpRequestException hre && httpStatus == 0 && hre.StatusCode.HasValue)
            {
                httpStatus = (int)hre.StatusCode.Value;
            }
            else if (cur is SocketException se && string.IsNullOrEmpty(sockErr))
            {
                sockErr = $"{se.SocketErrorCode}({(int)se.SocketErrorCode})";
            }
        }

        var sb = new StringBuilder(256);
        sb.Append($"CloudRelayTransport {stage} failed (role={role}, node={node}");
        if (!string.IsNullOrEmpty(sessionId)) sb.Append($", session={sessionId}");
        if (httpStatus > 0) sb.Append($", http={httpStatus}");
        if (!string.IsNullOrEmpty(corrId)) sb.Append($", reqId={corrId}");
        if (!string.IsNullOrEmpty(wsErr)) sb.Append($", wsErr={wsErr}");
        if (!string.IsNullOrEmpty(sockErr)) sb.Append($", sockErr={sockErr}");
        sb.Append(')');
        if (ex != null)
        {
            sb.Append(": ");
            sb.Append(SanitizeErrorText(ex.Message));
        }

        return sb.ToString();
    }

    private static string ExtractQueryParam(string query, string key)
    {
        if (string.IsNullOrEmpty(query)) return string.Empty;
        ReadOnlySpan<char> span = query.AsSpan();
        if (span.Length > 0 && span[0] == '?') span = span[1..];
        foreach (string part in span.ToString().Split('&', StringSplitOptions.RemoveEmptyEntries))
        {
            int eq = part.IndexOf('=');
            if (eq <= 0) continue;
            if (string.Equals(part[..eq], key, StringComparison.OrdinalIgnoreCase))
            {
                return Uri.UnescapeDataString(part[(eq + 1)..]);
            }
        }

        return string.Empty;
    }

    private static string ExtractCorrelationId(IReadOnlyDictionary<string, IEnumerable<string>>? headers)
    {
        if (headers == null || headers.Count == 0) return string.Empty;
        foreach (string wanted in CorrelationHeaderKeys)
        {
            foreach (var kv in headers)
            {
                if (!string.Equals(kv.Key, wanted, StringComparison.OrdinalIgnoreCase)) continue;
                string? first = kv.Value?.FirstOrDefault(v => !string.IsNullOrWhiteSpace(v));
                if (!string.IsNullOrWhiteSpace(first))
                {
                    return $"{kv.Key}={first.Trim()}";
                }
            }
        }

        return string.Empty;
    }
}
