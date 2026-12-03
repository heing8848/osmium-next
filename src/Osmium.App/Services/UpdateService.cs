using System.Net.Http.Json;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Osmium.App.Services;

internal sealed record UpdateRelease(string Version, string? Notes, Dictionary<string, string>? Downloads)
{
    public Uri? GetDownloadUri(string kind)
    {
        return Downloads != null &&
               Downloads.TryGetValue(kind, out var link) &&
               Uri.TryCreate(link, UriKind.Absolute, out var uri) &&
               uri.Scheme == Uri.UriSchemeHttps &&
               uri.Host.Length > 0 && uri.UserInfo.Length == 0
            ? uri
            : null;
    }

    public Uri? GetChinaMirrorUri(string kind)
    {
        var explicitMirror = GetDownloadUri($"{kind}_cn");
        if (explicitMirror != null) return explicitMirror;

        var direct = GetDownloadUri(kind);
        if (direct != null &&
            (string.Equals(direct.Host, "github.com", StringComparison.OrdinalIgnoreCase) ||
             string.Equals(direct.Host, "raw.githubusercontent.com", StringComparison.OrdinalIgnoreCase)))
        {
            if (Uri.TryCreate($"https://ghfast.top/{direct.AbsoluteUri}", UriKind.Absolute, out var mirrored))
            {
                return mirrored;
            }
        }
        return null;
    }
}

internal static partial class UpdateService
{
    private sealed record UpdateResponse(bool Ok, UpdateRelease? Data);

    private sealed record GitHubStaticManifest(
        string? Version,
        int? BuildNumber,
        string? Notes,
        Dictionary<string, string>? Windows,
        Dictionary<string, string>? Downloads);

    private static readonly HttpClient Client = new(new HttpClientHandler
    {
        AllowAutoRedirect = true,
        Proxy = Osmium.Core.Network.LocalProxyPolicy.Instance
    })
    {
        Timeout = TimeSpan.FromSeconds(8),
        MaxResponseContentBufferSize = 256 * 1024
    };

    [GeneratedRegex(@"^(?:next-|[vV])?(\d+)(?:\.(\d+))?(?:\.(\d+))?(?:\.(\d+))?$")]
    private static partial Regex VersionTokenRegex();

    public static bool IsNewerVersion(string? candidateRaw, string? currentRaw)
    {
        if (string.IsNullOrWhiteSpace(candidateRaw) || string.IsNullOrWhiteSpace(currentRaw))
            return false;

        string cTrim = candidateRaw.Trim();
        string curTrim = currentRaw.Trim();
        bool cIsNext = cTrim.StartsWith("next-", StringComparison.OrdinalIgnoreCase);
        bool curIsNext = curTrim.StartsWith("next-", StringComparison.OrdinalIgnoreCase);

        if (cIsNext && curIsNext)
        {
            return CompareNumericTuple(cTrim, curTrim) > 0;
        }

        if (Version.TryParse(cTrim.TrimStart('v', 'V'), out var latest) &&
            Version.TryParse(curTrim.TrimStart('v', 'V'), out var current))
        {
            return latest > current;
        }

        return CompareNumericTuple(cTrim, curTrim) > 0;
    }

    private static int CompareNumericTuple(string a, string b)
    {
        var ma = VersionTokenRegex().Match(a);
        var mb = VersionTokenRegex().Match(b);
        if (!ma.Success || !mb.Success) return 0;

        for (int i = 1; i <= 4; i++)
        {
            int va = ma.Groups[i].Success && int.TryParse(ma.Groups[i].Value, out int pa) ? pa : 0;
            int vb = mb.Groups[i].Success && int.TryParse(mb.Groups[i].Value, out int pb) ? pb : 0;
            if (va != vb) return va.CompareTo(vb);
        }
        return 0;
    }

    public static IReadOnlyList<Uri> BuildGitHubManifestMirrors(string repoSlug, string branch = "main")
    {
        string clean = repoSlug.Trim().Trim('/');
        if (string.IsNullOrWhiteSpace(clean) || !clean.Contains('/') || clean.Contains(' '))
            return Array.Empty<Uri>();

        string[] urls =
        [
            $"https://fastly.jsdelivr.net/gh/{clean}@{branch}/updates/latest.json",
            $"https://ghfast.top/https://raw.githubusercontent.com/{clean}/{branch}/updates/latest.json",
            $"https://raw.githubusercontent.com/{clean}/{branch}/updates/latest.json"
        ];
        var list = new List<Uri>(urls.Length);
        foreach (string u in urls)
        {
            if (Uri.TryCreate(u, UriKind.Absolute, out var uri)) list.Add(uri);
        }
        return list;
    }

    public static async Task<UpdateRelease?> CheckWithGitHubFallbackAsync(
        string? githubRepoSlug,
        Uri? legacyEndpoint,
        string currentDisplayVersion,
        string currentNumericVersion,
        CancellationToken token)
    {
        if (!string.IsNullOrWhiteSpace(githubRepoSlug))
        {
            foreach (var mirrorUri in BuildGitHubManifestMirrors(githubRepoSlug))
            {
                try
                {
                    using var req = new HttpRequestMessage(HttpMethod.Get, mirrorUri);
                    req.Headers.TryAddWithoutValidation("User-Agent", "Osmium-Desktop");
                    using var resp = await Client.SendAsync(req, token).ConfigureAwait(false);
                    if (!resp.IsSuccessStatusCode) continue;

                    var gh = await resp.Content.ReadFromJsonAsync<GitHubStaticManifest>(
                        new JsonSerializerOptions { PropertyNameCaseInsensitive = true },
                        token).ConfigureAwait(false);
                    if (gh == null || string.IsNullOrWhiteSpace(gh.Version)) continue;

                    string baseline = gh.Version.StartsWith("next-", StringComparison.OrdinalIgnoreCase)
                        ? currentDisplayVersion
                        : currentNumericVersion;
                    if (!IsNewerVersion(gh.Version, baseline))
                    {
                        return null; // Reachable and already up to date
                    }

                    var links = gh.Windows ?? gh.Downloads ?? new Dictionary<string, string>();
                    return new UpdateRelease(gh.Version.Trim(), gh.Notes, links);
                }
                catch (OperationCanceledException)
                {
                    throw;
                }
                catch
                {
                    // Try next China-accessible mirror
                }
            }
        }

        if (legacyEndpoint != null)
        {
            return await CheckAsync(legacyEndpoint, currentNumericVersion, token).ConfigureAwait(false);
        }

        return null;
    }

    public static async Task<UpdateRelease?> CheckAsync(Uri endpoint, string currentVersion, CancellationToken token)
    {
        using var response = await Client.GetAsync(endpoint, token).ConfigureAwait(false);
        response.EnsureSuccessStatusCode();
        var manifest = await response.Content.ReadFromJsonAsync<UpdateResponse>(cancellationToken: token)
            .ConfigureAwait(false);
        var release = manifest is { Ok: true } ? manifest.Data : null;
        return release != null && IsNewerVersion(release.Version, currentVersion)
            ? release
            : null;
    }
}
