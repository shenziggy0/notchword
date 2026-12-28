using System.Net.Http.Json;
using System.Text.Json.Serialization;

namespace Englishwords.Core.Updates;

public sealed record WindowsRelease(
    [property: JsonPropertyName("tag_name")] string Tag,
    [property: JsonPropertyName("draft")] bool Draft,
    [property: JsonPropertyName("prerelease")] bool Prerelease,
    [property: JsonPropertyName("assets")] WindowsRelease.Asset[] Assets)
{
    public sealed record Asset([property: JsonPropertyName("name")] string Name);

    public Version? PackageVersion
    {
        get
        {
            if (Draft || Prerelease || !Tag.StartsWith('v')) return null;
            var text = Tag[1..];
            var parts = text.Split('.');
            if (parts.Length != 3 ||
                parts.Any(p => p.Length == 0 || (p.Length > 1 && p[0] == '0') || p.Any(c => !char.IsAsciiDigit(c))) ||
                !Version.TryParse(text, out var version) || version.Build < 0 || version.Revision >= 0)
                return null;

            return Assets.Any(asset => asset.Name == $"Englishwords-{text}-win-x64.zip") ? version : null;
        }
    }

    private static readonly HttpClient Client = new() { Timeout = TimeSpan.FromSeconds(15) };

    public static async Task<WindowsRelease> LatestAsync(CancellationToken cancellationToken)
    {
        WindowsRelease? latest = null;
        Version? latestVersion = null;
        for (var page = 1; ; page++)
        {
            var url = $"https://api.github.com/repos/shenziggy0/notchword/releases?per_page=100&page={page}";
            using var request = new HttpRequestMessage(HttpMethod.Get, url);
            request.Headers.UserAgent.ParseAdd("Englishwords-UpdateCheck");
            using var response = await Client.SendAsync(request, cancellationToken).ConfigureAwait(false);
            response.EnsureSuccessStatusCode();
            var releases = await response.Content.ReadFromJsonAsync<WindowsRelease[]>(cancellationToken)
                .ConfigureAwait(false) ?? throw new InvalidDataException("发布列表为空。");
            foreach (var release in releases)
            {
                if (release.PackageVersion is { } version && version > latestVersion)
                {
                    latest = release;
                    latestVersion = version;
                }
            }
            if (releases.Length < 100) break;
        }
        return latest ?? throw new InvalidDataException("未找到 Windows 安装包。");
    }
}
