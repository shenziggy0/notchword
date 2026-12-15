using System.IO;
using System.Security.Cryptography;
using System.Speech.Synthesis;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Windows.Media;
using System.Windows.Threading;
using Englishwords.Core.Audio;

namespace Englishwords.Win.Interop;

/// <summary>查词与设置共用一个点读任务，可随时取消下载、录音和合成。</summary>
public sealed class PronunciationPlayer : IDisposable
{
    public sealed record Reading([property: JsonPropertyName("label")] string Label,
                                 [property: JsonPropertyName("ipa")] string Ipa);
    private sealed record Recording([property: JsonPropertyName("file")] string File);
    private sealed record Catalog(
        [property: JsonPropertyName("recordings")] Dictionary<string, Recording> Recordings,
        [property: JsonPropertyName("ambiguousWords")] HashSet<string>? AmbiguousWords);

    private enum Source { Bundled, Commons, System }
    private static readonly TimeSpan MediaTimeout = TimeSpan.FromSeconds(1);
    private const string Unavailable = "无法播放，请检查音频输出或在系统设置中安装英语语音。";
    private readonly string _directory = Path.Combine(AppContext.BaseDirectory, "Resources", "Pronunciations");
    private readonly string _cache;
    private readonly Dispatcher _dispatcher = Dispatcher.CurrentDispatcher;
    private readonly Catalog? _catalog;
    private readonly Dictionary<string, Reading[]> _readings;
    private MediaPlayer? _player;
    private SpeechSynthesizer? _speech;
    private Prompt? _prompt;
    private CancellationTokenSource? _request;
    private bool _downloading;
    private string? _statusWord;
    private string? _activeIpa;
    private object? _owner;
    private string? _failure;
    private Source? _source;

    public string? PlayingWord { get; private set; }
    public bool OnlineEnabled { get; private set; }
    public event Action? Changed;

    public PronunciationPlayer(string cacheDirectory, bool onlineEnabled)
    {
        _cache = cacheDirectory;
        OnlineEnabled = onlineEnabled;
        _catalog = Load<Catalog>("manifest.json");
        _readings = Load<Dictionary<string, Reading[]>>("readings.json") ?? [];
        RemoveExpiredStaging();
    }

    private T? Load<T>(string file)
    {
        try { return JsonSerializer.Deserialize<T>(File.ReadAllText(Path.Combine(_directory, file))); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException) { return default; }
    }

    public IReadOnlyList<Reading> Readings(string word) => _readings.GetValueOrDefault(word) ?? [];

    public (string? Text, Uri? Credit) Status(string word)
    {
        if (word != _statusWord) return (null, null);
        if (_failure is not null) return (_failure, null);
        return _source switch
        {
            Source.Bundled => ("随包真人录音", null),
            Source.Commons => ("Wikimedia Commons 真人录音", CommonsPronunciation.GetUrls(word)?.Credit),
            Source.System => ("系统合成语音", null),
            _ => (PlayingWord == word ? "正在获取发音…" : null, null)
        };
    }

    public void SetOnline(bool enabled)
    {
        OnlineEnabled = enabled;
        if (!enabled && _downloading && PlayingWord is { } word)
        {
            var owner = _owner;
            Stop();
            Begin(word, null, owner);
            Synthesize(word, null);
        }
    }

    public bool ClearCache()
    {
        Stop();
        _statusWord = null;
        Changed?.Invoke();
        try
        {
            if (Directory.Exists(_cache)) Directory.Delete(_cache, recursive: true);
            return true;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return false; }
    }

    public bool IsPlaying(string word, object? owner = null) =>
        word == PlayingWord && ReferenceEquals(_owner, owner);

    public void Play(string input, Reading? reading = null, object? owner = null)
    {
        if (CommonsPronunciation.PlaybackKey(input) is not { } word) return;
        var ipa = reading?.Ipa ?? Readings(word).FirstOrDefault()?.Ipa;
        var toggleOff = IsPlaying(word, owner) && ipa == _activeIpa;
        Stop();
        if (toggleOff) return;
        Begin(word, ipa, owner);
        if (ipa is not null || _catalog?.AmbiguousWords?.Contains(word) == true)
            Synthesize(word, ipa);
        else
            _ = StartRecordingAsync(word, _request!.Token);
    }

    // 多词短语只使用系统语音，不向录音站点发送原句。
    public void PlayPhrase(string phrase, object owner)
    {
        var toggleOff = IsPlaying(phrase, owner);
        Stop();
        if (toggleOff || string.IsNullOrWhiteSpace(phrase)) return;
        Begin(phrase, null, owner);
        Synthesize(phrase, null);
    }

    private void Begin(string word, string? ipa, object? owner)
    {
        _owner = owner;
        _request = new CancellationTokenSource();
        _statusWord = PlayingWord = word;
        _activeIpa = ipa;
        _source = null;
        _failure = null;
        Changed?.Invoke();
    }

    private async Task StartRecordingAsync(string word, CancellationToken token, bool bundled = true)
    {
        if (bundled && _catalog?.Recordings?.TryGetValue(word, out var recording) == true &&
            recording.File == word + ".m4a" &&
            await TryPlayAsync(Path.Combine(_directory, recording.File), word, Source.Bundled, token)) return;

        if (token.IsCancellationRequested) return;
        var cached = CachePath(word);
        if (IsCacheFile(cached))
        {
            if (await TryPlayAsync(cached, word, Source.Commons, token))
            {
                try { File.SetLastWriteTimeUtc(cached, DateTime.UtcNow); }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
                return;
            }
            if (!token.IsCancellationRequested) Delete(cached);
        }

        if (token.IsCancellationRequested) return;
        if (OnlineEnabled && CommonsPronunciation.Key(word) is not null)
        {
            _downloading = true;
            _source = null;
            Changed?.Invoke();
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
            deadline.CancelAfter(TimeSpan.FromSeconds(2));
            var data = await CommonsPronunciation.DownloadAsync(word, deadline.Token);
            if (token.IsCancellationRequested) return;
            if (data is not null && !deadline.IsCancellationRequested)
            {
                // WPF 解码器需要文件。通过 MediaOpened 检查后才保留为缓存。
                var staged = Stage(data);
                if (staged is not null)
                {
                    if (await TryPlayAsync(staged, word, Source.Commons, deadline.Token))
                    {
                        _downloading = false;
                        Save(staged, cached);
                        return;
                    }
                    Delete(staged);
                }
            }
            if (token.IsCancellationRequested) return;
            _downloading = false;
        }
        Synthesize(word, null);
    }

    private async Task<bool> TryPlayAsync(string path, string word, Source source, CancellationToken token)
    {
        if (token.IsCancellationRequested || !File.Exists(path)) return false;
        var player = new MediaPlayer();
        _player = player;
        var opened = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var started = false;
        player.MediaOpened += (_, _) => opened.TrySetResult(player.HasAudio && player.NaturalDuration.HasTimeSpan &&
            player.NaturalDuration.TimeSpan.TotalSeconds is >= 0.08 and <= 15);
        player.MediaFailed += (_, _) =>
        {
            if (!started) { opened.TrySetResult(false); return; }
            if (!ReferenceEquals(_player, player)) return;
            ClosePlayer();
            if (source == Source.Bundled) _ = StartRecordingAsync(word, token, bundled: false);
            else
            {
                Delete(CachePath(word));
                Synthesize(word, null);
            }
        };
        player.MediaEnded += (_, _) =>
        {
            if (ReferenceEquals(_player, player)) Stop();
        };
        try
        {
            player.Open(new Uri(path, UriKind.Absolute));
            if (!await opened.Task.WaitAsync(MediaTimeout, token) || token.IsCancellationRequested ||
                !ReferenceEquals(_player, player)) return false;
            player.Play();
            started = true;
            _source = source;
            Changed?.Invoke();
            return true;
        }
        catch (Exception error) when (error is OperationCanceledException or TimeoutException or InvalidOperationException or
            ArgumentException or System.Runtime.InteropServices.COMException) { return false; }
        finally
        {
            if (!started && ReferenceEquals(_player, player)) ClosePlayer();
        }
    }

    private void Synthesize(string word, string? ipa)
    {
        try
        {
            if (_speech is null)
            {
                _speech = CreateSpeechSynthesizer();
                _speech.SpeakCompleted += (_, args) => _dispatcher.InvokeAsync(() =>
                {
                    if (!ReferenceEquals(_prompt, args.Prompt)) return;
                    _prompt = null;
                    if (args.Error is not null || args.Cancelled) Fail(); else Stop();
                });
            }
            if (ipa is null)
                _prompt = _speech.SpeakAsync(word);
            else
            {
                var prompt = new PromptBuilder(_speech.Voice.Culture);
                prompt.AppendTextWithPronunciation(word, ipa);
                _prompt = _speech.SpeakAsync(prompt);
            }
            _source = Source.System;
            Changed?.Invoke();
        }
        catch (Exception error) when (error is InvalidOperationException or ArgumentException or
            PlatformNotSupportedException or System.Runtime.InteropServices.COMException)
        {
            Fail();
        }
    }

    private static SpeechSynthesizer CreateSpeechSynthesizer()
    {
        var synthesizer = new SpeechSynthesizer();
        try
        {
            var english = synthesizer.GetInstalledVoices().Where(voice => voice.Enabled &&
                voice.VoiceInfo.Culture.TwoLetterISOLanguageName == "en")
                .OrderBy(voice => voice.VoiceInfo.Culture.Name != "en-US").FirstOrDefault();
            if (english is null) throw new InvalidOperationException();
            synthesizer.SelectVoice(english.VoiceInfo.Name);
            synthesizer.SetOutputToDefaultAudioDevice();
            return synthesizer;
        }
        catch
        {
            synthesizer.Dispose();
            throw;
        }
    }

    private string CachePath(string word) => Path.Combine(_cache,
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(word))).ToLowerInvariant() + ".mp3");

    private static bool IsCacheFile(string path)
    {
        try
        {
            var file = new FileInfo(path);
            if (!file.Exists) return false;
            if (file.Length is > 0 and <= CommonsPronunciation.MaxBytes &&
                !file.Attributes.HasFlag(FileAttributes.ReparsePoint)) return true;
            Delete(path);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        return false;
    }

    private string? _stagedPlaying;

    private string? Stage(byte[] data)
    {
        var path = Path.Combine(_cache, "." + Guid.NewGuid().ToString("N") + ".mp3");
        try
        {
            Directory.CreateDirectory(_cache);
            File.WriteAllBytes(path, data);
            return path;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            Delete(path);
            return null;
        }
    }

    private void Save(string staged, string cached)
    {
        _stagedPlaying = staged;
        try
        {
            // The decoder can keep the staging file open for playback.
            File.Copy(staged, cached, overwrite: true);
            var files = new DirectoryInfo(_cache).EnumerateFiles("*.mp3").Where(file => !file.Name.StartsWith('.'))
                .OrderByDescending(file => file.LastWriteTimeUtc).ToArray();
            long bytes = 0;
            for (var index = 0; index < files.Length; index++)
            {
                bytes += files[index].Length;
                if (index >= 512 || bytes > 32L * 1024 * 1024) Delete(files[index].FullName);
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private void RemoveExpiredStaging()
    {
        try
        {
            if (!Directory.Exists(_cache)) return;
            foreach (var file in new DirectoryInfo(_cache).EnumerateFiles(".*.mp3"))
            {
                var name = Path.GetFileNameWithoutExtension(file.Name);
                if (name.Length == 33 && Guid.TryParseExact(name[1..], "N", out _) &&
                    file.LastWriteTimeUtc < DateTime.UtcNow.AddDays(-1)) Delete(file.FullName);
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private static void Delete(string path)
    {
        try { File.Delete(path); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private void Fail()
    {
        _failure = Unavailable;
        _source = null;
        Stop();
    }

    public void Stop(object? owner = null)
    {
        if (owner is not null && !ReferenceEquals(owner, _owner)) return;
        _owner = null;
        var wasActive = PlayingWord is not null;
        _request?.Cancel();
        _request?.Dispose();
        _request = null;
        _downloading = false;
        ClosePlayer();
        if (_prompt is not null)
        {
            _prompt = null;
            _speech?.SpeakAsyncCancelAll();
        }
        PlayingWord = null;
        _activeIpa = null;
        if (wasActive) Changed?.Invoke();
    }

    private void ClosePlayer()
    {
        var previous = _player;
        _player = null;
        previous?.Close();
        if (_stagedPlaying is { } staged)
        {
            _stagedPlaying = null;
            Delete(staged);
        }
    }

    public void Dispose()
    {
        Stop();
        _speech?.Dispose();
    }
}
