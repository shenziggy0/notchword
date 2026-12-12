using System.Diagnostics;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

namespace Englishwords.Core.Audio;

public static partial class CommonsPronunciation
{
    public const int MaxBytes = 256 * 1024;
    public const string UserAgent = "Englishwords/0.9.0 (https://github.com/shenziggy0/notchword)";
    private static long _nextRequest;
    private static readonly HttpClient Client = new(new HttpClientHandler
    {
        AllowAutoRedirect = false,
        UseCookies = false,
        UseDefaultCredentials = false
    }) { Timeout = TimeSpan.FromSeconds(2) };

    [GeneratedRegex(@"\A[a-z]+(?:['-][a-z]+)*\z", RegexOptions.CultureInvariant)]
    private static partial Regex WordPattern();

    [GeneratedRegex(@"\A[a-z\p{IsLatin-1Supplement}\p{IsLatinExtended-A}\p{IsLatinExtended-B}\p{IsLatinExtendedAdditional}]+(?:['-][a-z\p{IsLatin-1Supplement}\p{IsLatinExtended-A}\p{IsLatinExtended-B}\p{IsLatinExtendedAdditional}]+)*\z", RegexOptions.CultureInvariant)]
    private static partial Regex SpokenWordPattern();

    public static string? PlaybackKey(string input)
    {
        var word = Normalize(input).Normalize();
        return word.Length <= 128 && SpokenWordPattern().IsMatch(word) &&
            word.All(c => char.IsLetter(c) || c is '\'' or '-') ? word : null;
    }

    private static string Normalize(string input) => input.ToLowerInvariant().Replace('’', '\'');

    public static string? Key(string input)
    {
        var word = Normalize(input);
        return word.Length <= 64 && WordPattern().IsMatch(word) ? word : null;
    }

    public static (Uri Audio, Uri Credit)? GetUrls(string input)
    {
        if (Key(input) is not { } word) return null;
        var name = $"En-us-{word}.ogg";
        // MD5 用于计算 Commons 的分桶路径，与安全校验无关。
        var hash = Convert.ToHexString(MD5.HashData(Encoding.UTF8.GetBytes(name))).ToLowerInvariant();
        return (new Uri($"https://upload.wikimedia.org/wikipedia/commons/transcoded/{hash[..1]}/{hash[..2]}/{name}/{name}.mp3"),
                new Uri($"https://commons.wikimedia.org/wiki/File:{name}"));
    }

    public static async Task<byte[]?> DownloadAsync(string word, CancellationToken cancellation)
    {
        if (GetUrls(word) is not { } urls) return null;
        var next = Interlocked.Read(ref _nextRequest);
        var now = Stopwatch.GetTimestamp();
        if (next > now || Interlocked.CompareExchange(ref _nextRequest, now + Stopwatch.Frequency, next) != next)
            return null;

        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        deadline.CancelAfter(TimeSpan.FromSeconds(2));
        using var request = new HttpRequestMessage(HttpMethod.Get, urls.Audio);
        request.Headers.UserAgent.ParseAdd(UserAgent);
        request.Headers.Accept.ParseAdd("audio/mpeg");
        try
        {
            using var response = await Client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, deadline.Token)
                .ConfigureAwait(false);
            if (response.StatusCode is HttpStatusCode.TooManyRequests or HttpStatusCode.ServiceUnavailable)
            {
                var retry = response.Headers.RetryAfter;
                var delay = retry?.Delta ?? (retry?.Date - DateTimeOffset.UtcNow) ?? TimeSpan.FromMinutes(1);
                Interlocked.Exchange(ref _nextRequest, Stopwatch.GetTimestamp() +
                    (long)(Math.Clamp(delay.TotalSeconds, 60, 86400) * Stopwatch.Frequency));
            }
            if (response.StatusCode != HttpStatusCode.OK ||
                response.Content.Headers.ContentType?.MediaType != "audio/mpeg" ||
                response.Content.Headers.ContentLength > MaxBytes)
                return null;

            await using var stream = await response.Content.ReadAsStreamAsync(deadline.Token).ConfigureAwait(false);
            using var audio = new MemoryStream();
            var buffer = new byte[8192];
            int read;
            while ((read = await stream.ReadAsync(buffer, deadline.Token).ConfigureAwait(false)) != 0)
            {
                if (audio.Length + read > MaxBytes) return null;
                audio.Write(buffer, 0, read);
            }
            return audio.Length > 0 ? audio.ToArray() : null;
        }
        catch (Exception error) when (error is HttpRequestException or IOException or OperationCanceledException)
        {
            return null;
        }
    }
}
