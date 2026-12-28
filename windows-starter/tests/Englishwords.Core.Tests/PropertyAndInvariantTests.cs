using System.Buffers.Binary;
using System.Diagnostics;
using System.Text;
using System.Text.Json;
using Englishwords.Core.Dictionary;
using Englishwords.Core.Lookup;
using Englishwords.Core.Notebook;
using Englishwords.Core.Updates;
using Xunit;

namespace Englishwords.Core.Tests;

public sealed class PropertyAndInvariantTests : IDisposable
{
    private readonly string _tempDir = Path.Combine(Path.GetTempPath(), "ew-prop-" + Guid.NewGuid().ToString("N"));

    [Fact]
    public void TextFilter_NormalizeWord_IsIdempotent_AndHandlesEdgePunctuation()
    {
        var rng = new Random(0x1A2B3C4D);
        string[] pieces = ["apple", "don't", "don’t", "café", "cafe\u0301", "well-being",
            "Alice's", "「", "」", "《", "》", "\"", "'", "’", "(", ")", "!", "?", ".", ",", " "];
        for (var i = 0; i < 200; i++)
        {
            var count = rng.Next(1, 6);
            var sample = string.Concat(Enumerable.Range(0, count).Select(_ => pieces[rng.Next(pieces.Length)]));
            var norm1 = TextFilter.NormalizeWord(sample);
            var norm2 = TextFilter.NormalizeWord(norm1);
            Assert.Equal(norm1, norm2);
        }

        Assert.Equal("alice", TextFilter.NormalizeWord("Alice's'"));
        Assert.IsType<TextClassification.Word>(TextFilter.Classify("「serendipity」"));
        Assert.IsType<TextClassification.Word>(TextFilter.Classify("item(s)"));
        Assert.IsType<TextClassification.Word>(TextFilter.Classify("box(es)"));
        Assert.IsType<TextClassification.Sentence>(TextFilter.Classify("50% off"));
    }

    [Fact]
    public void WindowsRelease_RejectsLeadingZeros()
    {
        var assets = new[] { new WindowsRelease.Asset("Englishwords-01.02.03-win-x64.zip") };
        Assert.Null(new WindowsRelease("v01.02.03", false, false, assets).PackageVersion);
        Assert.Null(new WindowsRelease("v1.02.3", false, false,
            [new WindowsRelease.Asset("Englishwords-1.02.3-win-x64.zip")]).PackageVersion);
        Assert.Equal(new Version(0, 0, 0), new WindowsRelease("v0.0.0", false, false,
            [new WindowsRelease.Asset("Englishwords-0.0.0-win-x64.zip")]).PackageVersion);
    }

    [Fact]
    public async Task NotebookStore_RejectsInvalidWords_AndBackupRejectsDuplicatePrimaryKeys()
    {
        Directory.CreateDirectory(_tempDir);
        var store = new NotebookStore(Path.Combine(_tempDir, "user.sqlite"));

        foreach (var bad in new[] { "", "   ", "\n\t", "foo\0bar" })
        {
            await Assert.ThrowsAsync<ArgumentException>(() => store.SetFavoriteAsync(bad, true));
            await Assert.ThrowsAsync<ArgumentException>(() =>
                store.RecordLookupAsync(bad, "内置词库", LookupTrigger.Hotkey));
        }
        await Assert.ThrowsAsync<ArgumentException>(() =>
            store.RecordLookupAsync("apple", "bad\0src", LookupTrigger.Hotkey));
        // 允许清理历史遗留的脏收藏
        await store.SetFavoriteAsync("   ", false);

        await store.SetFavoriteAsync("apple", true);
        await store.RecordLookupAsync("apple", "内置词库", LookupTrigger.Hotkey);
        var backupPath = Path.Combine(_tempDir, "backup.json");
        await store.ExportBackupAsync(backupPath);

        var root = JsonSerializer.Deserialize<Dictionary<string, JsonElement>>(await File.ReadAllTextAsync(backupPath))!;

        var dupLookup = new Dictionary<string, object?>
        {
            ["format"] = "Englishwords",
            ["version"] = 1,
            ["favorites"] = root["favorites"],
            ["lookups"] = new[]
            {
                new { id = 1, word = "apple", source = "内置词库", trigger = "hotkey", createdAt = 1760000000L },
                new { id = 1, word = "apple", source = "内置词库", trigger = "hotkey", createdAt = 1760000001L }
            },
            ["examples"] = Array.Empty<object>(),
            ["reviews"] = Array.Empty<object>()
        };
        var dupLookupPath = Path.Combine(_tempDir, "dup-lookup.json");
        await File.WriteAllTextAsync(dupLookupPath, JsonSerializer.Serialize(dupLookup));
        await Assert.ThrowsAsync<InvalidDataException>(() => NotebookBackup.ReadAsync(dupLookupPath));

        var dupReview = new Dictionary<string, object?>
        {
            ["format"] = "Englishwords",
            ["version"] = 1,
            ["favorites"] = root["favorites"],
            ["lookups"] = Array.Empty<object>(),
            ["examples"] = Array.Empty<object>(),
            ["reviews"] = new[]
            {
                new { word = "apple", level = 1, focused = 1, dueAt = 1760000000L },
                new { word = "apple", level = 2, focused = 0, dueAt = 1760000100L }
            }
        };
        var dupReviewPath = Path.Combine(_tempDir, "dup-review.json");
        await File.WriteAllTextAsync(dupReviewPath, JsonSerializer.Serialize(dupReview));
        await Assert.ThrowsAsync<InvalidDataException>(() => NotebookBackup.ReadAsync(dupReviewPath));

        var dupExample = new Dictionary<string, object?>
        {
            ["format"] = "Englishwords",
            ["version"] = 1,
            ["favorites"] = root["favorites"],
            ["lookups"] = Array.Empty<object>(),
            ["examples"] = new[]
            {
                new { word = "apple", sentence = "I ate an apple.", start = 9, length = 5, meaning = "苹果", savedAt = 1760000000L },
                new { word = "apple", sentence = "I ate an apple.", start = 9, length = 5, meaning = "红苹果", savedAt = 1760000001L }
            },
            ["reviews"] = Array.Empty<object>()
        };
        var dupExamplePath = Path.Combine(_tempDir, "dup-example.json");
        await File.WriteAllTextAsync(dupExamplePath, JsonSerializer.Serialize(dupExample));
        await Assert.ThrowsAsync<InvalidDataException>(() => NotebookBackup.ReadAsync(dupExamplePath));
    }

    [Fact]
    public async Task StarDict_UnclosedScriptTags_RunInLinearTime()
    {
        Directory.CreateDirectory(_tempDir);
        var sourceDir = Path.Combine(_tempDir, "source");
        var libDir = Path.Combine(_tempDir, "lib");
        Directory.CreateDirectory(sourceDir);

        var body = string.Concat(Enumerable.Repeat("<script>", 2000)) + "safe<SCRIPT>bad()</SCRIPT >ok<scripting>keep</scripting>";
        var dictBytes = Encoding.UTF8.GetBytes(body);
        var wordBytes = Encoding.UTF8.GetBytes("probe");

        var idxStream = new MemoryStream();
        idxStream.Write(wordBytes);
        idxStream.WriteByte(0);
        var buf = new byte[4];
        BinaryPrimitives.WriteUInt32BigEndian(buf, 0);
        idxStream.Write(buf);
        BinaryPrimitives.WriteUInt32BigEndian(buf, (uint)dictBytes.Length);
        idxStream.Write(buf);
        var idxBytes = idxStream.ToArray();

        await File.WriteAllBytesAsync(Path.Combine(sourceDir, "d.idx"), idxBytes);
        await File.WriteAllBytesAsync(Path.Combine(sourceDir, "d.dict"), dictBytes);
        await File.WriteAllTextAsync(Path.Combine(sourceDir, "d.ifo"), $"""
            StarDict's dict ifo file
            version=2.4.2
            bookname=LinearMarkup
            wordcount=1
            idxfilesize={idxBytes.Length}
            sametypesequence=h
            """);

        var library = new StarDictLibrary(libDir);
        var source = await library.ImportDictionaryAsync(Path.Combine(sourceDir, "d.ifo"));
        var sw = Stopwatch.StartNew();
        var entry = await library.LookupAsync("probe", source);
        sw.Stop();
        Assert.NotNull(entry);
        // 第一个 <script> 会匹配到后面的 </SCRIPT >，中间内容一并移除。
        Assert.Equal("okkeep", entry.Translation);
        Assert.True(sw.ElapsedMilliseconds < 250, $"elapsed={sw.ElapsedMilliseconds}ms");
    }

    [Fact]
    public void BundledDictionary_TwoHopMorphology_AndBatchedRelatedWords()
    {
        var root = new DirectoryInfo(AppContext.BaseDirectory);
        while (root != null && !File.Exists(Path.Combine(root.FullName, "macos-starter/Sources/Englishwords/Resources/dictionary.sqlite")))
            root = root.Parent;
        if (root is null) return;

        var res = Path.Combine(root.FullName, "macos-starter/Sources/Englishwords/Resources");
        using var store = new DictionaryStore(Path.Combine(res, "dictionary.sqlite"), Path.Combine(res, "wordparts.sqlite"));
        foreach (var word in new[] { "begans", "addressings", "besiegings", "gentlemens", "inhalings" })
            Assert.NotNull(store.GetMorphology(word));
        var related = store.RelatedWords(1754, "unbelievable");
        Assert.Equal(3, related.Count);
        Assert.Equal("question", related[0].Word);
    }

    public void Dispose()
    {
        try
        {
            if (Directory.Exists(_tempDir)) Directory.Delete(_tempDir, recursive: true);
        }
        catch { /* best effort */ }
    }
}
