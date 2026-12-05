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

    private sealed record GitHubReleaseAsset(
        string? Name,
        string? Browser_Download_Url);

    private sealed record GitHubLatestRelease(
        string? Tag_Name,
        string? Body,
        List<GitHubReleaseAsset>? Assets);

    private static readonly JsonSerializerOptions CaseInsensitiveJson = new()
    {
        PropertyNameCaseInsensitive = true
    };

    private static readonly HttpClient DirectClient = new(new HttpClientHandler
    {
        AllowAutoRedirect = true,
        Proxy = Osmium.Core.Network.LocalProxyPolicy.Instance
    })
    {
        Timeout = TimeSpan.FromSeconds(8),
        MaxResponseContentBufferSize = 512 * 1024
    };

    private static readonly HttpClient SystemProxyClient = new(new HttpClientHandler
    {
        AllowAutoRedirect = true,
        UseProxy = true
    })
    {
        Timeout = TimeSpan.FromSeconds(8),
        MaxResponseContentBufferSize = 512 * 1024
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

        long cb = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        // Query fresh/cache-busted origins BEFORE jsDelivr CDN so newly published releases are
        // detected immediately rather than masked by stale CDN edge caches.
        string[] urls =
        [
            $"https://ghfast.top/https://raw.githubusercontent.com/{clean}/{branch}/updates/latest.json?t={cb}",
            $"https://raw.githubusercontent.com/{clean}/{branch}/updates/latest.json?t={cb}",
            $"https://fastly.jsdelivr.net/gh/{clean}@{branch}/updates/latest.json?t={cb}"
        ];
        var list = new List<Uri>(urls.Length);
        foreach (string u in urls)
        {
            if (Uri.TryCreate(u, UriKind.Absolute, out var uri)) list.Add(uri);
        }
        return list;
    }

    private static async Task<HttpResponseMessage?> SendWithProxyFallbackAsync(Uri uri, CancellationToken token)
    {
        HttpClient[] clients = [DirectClient, SystemProxyClient];
        foreach (var http in clients)
        {
            try
            {
                using var req = new HttpRequestMessage(HttpMethod.Get, uri);
                req.Headers.TryAddWithoutValidation("User-Agent", "Osmium-Desktop");
                req.Headers.TryAddWithoutValidation("Cache-Control", "no-cache, no-store");
                req.Headers.TryAddWithoutValidation("Pragma", "no-cache");
                var resp = await http.SendAsync(req, token).ConfigureAwait(false);
                if (resp.IsSuccessStatusCode) return resp;
                resp.Dispose();
            }
            catch (OperationCanceledException)
            {
                throw;
            }
            catch
            {
                // Try next transport/proxy path
            }
        }
        return null;
    }

    private static async Task<UpdateRelease?> TryCheckGitHubReleasesApiAsync(
        string repoSlug,
        CancellationToken token)
    {
        string clean = repoSlug.Trim().Trim('/');
        if (string.IsNullOrWhiteSpace(clean) || !clean.Contains('/')) return null;
        if (!Uri.TryCreate($"https://api.github.com/repos/{clean}/releases/latest", UriKind.Absolute, out var apiUri))
            return null;

        using var resp = await SendWithProxyFallbackAsync(apiUri, token).ConfigureAwait(false);
        if (resp == null) return null;

        var rel = await resp.Content.ReadFromJsonAsync<GitHubLatestRelease>(CaseInsensitiveJson, token)
            .ConfigureAwait(false);
        if (rel == null || string.IsNullOrWhiteSpace(rel.Tag_Name)) return null;

        var downloads = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        if (rel.Assets != null)
        {
            foreach (var asset in rel.Assets)
            {
                if (string.IsNullOrWhiteSpace(asset.Name) || string.IsNullOrWhiteSpace(asset.Browser_Download_Url))
                    continue;
                if (asset.Name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase) &&
                    asset.Name.Contains("Setup", StringComparison.OrdinalIgnoreCase))
                {
                    downloads["installer"] = asset.Browser_Download_Url;
                    downloads["installer_cn"] = $"https://ghfast.top/{asset.Browser_Download_Url}";
                }
                else if (asset.Name.EndsWith(".zip", StringComparison.OrdinalIgnoreCase))
                {
                    downloads["portable"] = asset.Browser_Download_Url;
                    downloads["portable_cn"] = $"https://ghfast.top/{asset.Browser_Download_Url}";
                }
            }
        }
        return new UpdateRelease(rel.Tag_Name.Trim(), rel.Body, downloads);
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
            UpdateRelease? highestRelease = null;
            bool anyReachable = false;

            foreach (var mirrorUri in BuildGitHubManifestMirrors(githubRepoSlug))
            {
                try
                {
                    using var resp = await SendWithProxyFallbackAsync(mirrorUri, token).ConfigureAwait(false);
                    if (resp == null) continue;

                    var gh = await resp.Content.ReadFromJsonAsync<GitHubStaticManifest>(
                        CaseInsensitiveJson,
                        token).ConfigureAwait(false);
                    if (gh == null || string.IsNullOrWhiteSpace(gh.Version)) continue;

                    anyReachable = true;
                    string ver = gh.Version.Trim();
                    var links = gh.Windows ?? gh.Downloads ?? new Dictionary<string, string>();
                    var candidate = new UpdateRelease(ver, gh.Notes, links);

                    string baseline = ver.StartsWith("next-", StringComparison.OrdinalIgnoreCase)
                        ? currentDisplayVersion
                        : currentNumericVersion;
                    if (IsNewerVersion(ver, baseline))
                    {
                        if (highestRelease == null || IsNewerVersion(ver, highestRelease.Version))
                        {
                            highestRelease = candidate;
                        }
                        // Already found a newer version on a fresh origin — return immediately.
                        return highestRelease;
                    }
                    // Do NOT early-return null here: a stale CDN mirror (e.g. jsDelivr) may still
                    // serve an older version while ghfast / raw.githubusercontent.com / Releases API
                    // already has the newest release!
                }
                catch (OperationCanceledException)
                {
                    throw;
                }
                catch
                {
                    // Try next mirror
                }
            }

            try
            {
                var apiRel = await TryCheckGitHubReleasesApiAsync(githubRepoSlug, token).ConfigureAwait(false);
                if (apiRel != null)
                {
                    anyReachable = true;
                    string baseline = apiRel.Version.StartsWith("next-", StringComparison.OrdinalIgnoreCase)
                        ? currentDisplayVersion
                        : currentNumericVersion;
                    if (IsNewerVersion(apiRel.Version, baseline))
                    {
                        return apiRel;
                    }
                }
            }
            catch (OperationCanceledException)
            {
                throw;
            }
            catch
            {
            }

            if (anyReachable)
            {
                return null; // Verified against fresh GitHub origins/API and truly up to date.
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
        using var response = await DirectClient.GetAsync(endpoint, token).ConfigureAwait(false);
        response.EnsureSuccessStatusCode();
        var manifest = await response.Content.ReadFromJsonAsync<UpdateResponse>(cancellationToken: token)
            .ConfigureAwait(false);
        var release = manifest is { Ok: true } ? manifest.Data : null;
        return release != null && IsNewerVersion(release.Version, currentVersion)
            ? release
            : null;
    }
}
