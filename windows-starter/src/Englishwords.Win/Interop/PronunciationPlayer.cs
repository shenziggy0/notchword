using System.IO;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Windows.Media;

namespace Englishwords.Win.Interop;

/// <summary>查词与设置试听共用一个本地录音播放器。</summary>
public sealed class PronunciationPlayer : IDisposable
{
    private sealed record Recording([property: JsonPropertyName("file")] string File);
    private sealed record Catalog(
        [property: JsonPropertyName("recordings")] Dictionary<string, Recording> Recordings,
        [property: JsonPropertyName("ambiguousWords")] HashSet<string>? AmbiguousWords);

    private readonly string _directory = Path.Combine(AppContext.BaseDirectory, "Resources", "Pronunciations");
    private readonly Catalog? _catalog;
    private MediaPlayer? _player;
    public string? PlayingWord { get; private set; }
    public string? FailedWord { get; private set; }
    public string? FailureMessage { get; private set; }
    public event Action? Changed;

    public PronunciationPlayer()
    {
        try
        {
            _catalog = JsonSerializer.Deserialize<Catalog>(File.ReadAllText(Path.Combine(_directory, "manifest.json")));
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException)
        {
            FileLog.Write($"真人发音清单读取失败：{ex.Message}");
        }
    }

    public void Play(string word)
    {
        var key = word.Trim().ToLowerInvariant();
        if (key.Length == 0) return;
        var toggleOff = key == PlayingWord;
        Reset();
        if (toggleOff)
        {
            Changed?.Invoke();
            return;
        }

        if (_catalog?.Recordings is null)
        {
            Fail(key, "录音播放失败");
            return;
        }
        if (_catalog.AmbiguousWords?.Contains(key) == true)
        {
            Fail(key, "需区分读音");
            return;
        }
        if (!_catalog.Recordings.TryGetValue(key, out var recording))
        {
            Fail(key, "暂无真人发音");
            return;
        }
        if (string.IsNullOrWhiteSpace(recording.File) || recording.File != Path.GetFileName(recording.File) ||
            !string.Equals(Path.GetExtension(recording.File), ".m4a", StringComparison.OrdinalIgnoreCase))
        {
            Fail(key, "录音播放失败");
            return;
        }
        var path = Path.Combine(_directory, recording.File);
        if (!File.Exists(path))
        {
            Fail(key, "录音播放失败");
            return;
        }

        var player = new MediaPlayer();
        _player = player;
        PlayingWord = key;
        player.MediaEnded += (_, _) =>
        {
            if (!ReferenceEquals(player, _player)) return;
            Reset();
            Changed?.Invoke();
        };
        player.MediaFailed += (_, e) =>
        {
            if (!ReferenceEquals(player, _player)) return;
            FileLog.Write($"录音播放失败：{e.ErrorException.Message}");
            Fail(key, "录音播放失败");
        };
        try
        {
            player.Open(new Uri(path, UriKind.Absolute));
            player.Play();
            Changed?.Invoke();
        }
        catch (Exception ex) when (ex is InvalidOperationException or ArgumentException or System.Runtime.InteropServices.COMException)
        {
            FileLog.Write($"录音播放失败：{ex.Message}");
            Fail(key, "录音播放失败");
        }
    }

    private void Fail(string word, string message)
    {
        Reset();
        FailedWord = word;
        FailureMessage = message;
        Changed?.Invoke();
    }

    private void Reset()
    {
        var previous = _player;
        _player = null;
        PlayingWord = null;
        FailedWord = null;
        FailureMessage = null;
        previous?.Close();
    }

    public void Dispose() => Reset();
}
