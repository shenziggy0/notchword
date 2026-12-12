using Englishwords.Core.Dictionary;
using Englishwords.Core.Lookup;
using Xunit;

namespace Englishwords.Core.Tests;

public sealed class DictionaryStoreTests
{
    private static (string DictPath, string PartsPath) LocateRepoResources()
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir is not null)
        {
            var dict = Path.Combine(dir.FullName, "macos-starter", "Sources", "Englishwords", "Resources", "dictionary.sqlite");
            var parts = Path.Combine(dir.FullName, "macos-starter", "Sources", "Englishwords", "Resources", "wordparts.sqlite");
            if (File.Exists(dict) && File.Exists(parts))
            {
                return (dict, parts);
            }
            dir = dir.Parent;
        }
        throw new FileNotFoundException("未能定位 macos-starter/Sources/Englishwords/Resources/*.sqlite");
    }

    [Fact]
    public async Task RetryOpening_RecoversRestoredFileAndDistinguishesMissingWord()
    {
        var (dictionary, parts) = LocateRepoResources();
        var restored = Path.Combine(Path.GetTempPath(), $"ew-retry-{Guid.NewGuid():N}.sqlite");
        try
        {
            using var store = new DictionaryStore(restored, parts);
            Assert.NotNull((await store.LookupAsync("believe")).Error);
            File.Copy(dictionary, restored);
            var result = await store.LookupAsync("believe", retryOpening: true);
            Assert.Null(result.Error);
            Assert.Contains("相信", result.Entry?.Translation);
            var missing = await store.LookupAsync("zzzznoenglishentryzzzz");
            Assert.Null(missing.Error);
            Assert.Null(missing.Entry);
        }
        finally { File.Delete(restored); }
    }

    [Theory]
    [InlineData("apple", "apple", true)]
    [InlineData("  APPL  ", "apple", false)]
    [InlineData("aplpe", "apple", true)]
    [InlineData("aple", "apple", false)]
    [InlineData("appple", "apple", false)]
    [InlineData("apqle", "apple", false)]
    [InlineData("abandoning", "abandon", true)]
    [InlineData("abandoning", "abandoning", false)]
    [InlineData("finbacks", "finbacks", false)]
    [InlineData("finbacks", "finback", true)]
    public async Task SearchEnglish_UsesProductionDictionary(string input, string expected, bool first)
    {
        var (dictionary, parts) = LocateRepoResources();
        using var store = new DictionaryStore(dictionary, parts);
        var suggestions = await store.SearchEnglishAsync(input);

        Assert.InRange(suggestions.Count, 1, 8);
        Assert.Equal(suggestions.Count, suggestions.Select(match => match.Word).Distinct().Count());
        Assert.Contains(suggestions, match => match.Word == expected && !string.IsNullOrWhiteSpace(match.Summary));
        if (first) Assert.Equal(expected, suggestions[0].Word);
    }

    [Fact]
    public async Task SearchEnglish_LeavesPhrasesAndShortInputsWithoutTypoCorrections()
    {
        var (dictionary, parts) = LocateRepoResources();
        using var store = new DictionaryStore(dictionary, parts);
        Assert.Empty(await store.SearchEnglishAsync("walk through"));
        var shortMatches = await store.SearchEnglishAsync("ap");
        Assert.NotEmpty(shortMatches);
        Assert.All(shortMatches, match => Assert.StartsWith("ap", match.Word));
    }

    [Fact]
    public void Lookup_InflectedAndUnbelievable_ReturnsEntryMorphologyAndDistinguishesMiss()
    {
        var (dictPath, partsPath) = LocateRepoResources();
        using var store = new DictionaryStore(dictPath, partsPath);

        // 屈折还原：abandoning -> abandon
        var abandoning = store.Lookup("abandoning");
        Assert.Null(abandoning.Error);
        Assert.NotNull(abandoning.Entry);
        Assert.Equal("abandon", abandoning.Entry!.Word);
        Assert.NotEmpty(abandoning.Entry.Translation);
        Assert.NotEmpty(abandoning.Entry.Tags);

        // 词根词缀拆分：unbelievable -> un / believ / able
        var morphology = store.GetMorphology("unbelievable");
        Assert.NotNull(morphology);
        Assert.Equal(["un", "believ", "able"], morphology!.Segments.Select(s => s.Label).ToArray());

        // 正常未命中返回 Success(null)，而非异常
        var miss = store.Lookup("zzzznotaword");
        Assert.Null(miss.Error);
        Assert.Null(miss.Entry);
    }

    [Fact]
    public void Lookup_UppercaseAndInflections_ResolveToSameResultsAsLowercase()
    {
        var (dictPath, partsPath) = LocateRepoResources();
        using var store = new DictionaryStore(dictPath, partsPath);

        // 入口统一小写化：大写输入必须与 macOS 版一致
        var upper = store.Lookup("UNBELIEVABLE");
        Assert.Null(upper.Error);
        Assert.NotNull(upper.Entry);
        Assert.Equal("unbelievable", upper.Entry!.Word);

        var upperFounded = store.Lookup("FOUNDED");
        Assert.Null(upperFounded.Error);
        Assert.NotNull(upperFounded.Entry);
        Assert.Equal("found", upperFounded.Entry!.Word);

        // 屈折还原回归：founded → found、roses → rose、wounds → wound
        Assert.Equal("found", store.GetLemma("founded"));
        Assert.Equal("rose", store.GetLemma("roses"));
        Assert.Equal("wound", store.GetLemma("wounds"));

        // 大写词素查询与词素库缺失时均不应抛异常
        Assert.NotNull(store.GetMorphology("UNBELIEVABLE"));
        using var missingParts = new DictionaryStore(dictPath, null);
        Assert.Null(missingParts.GetMorphology("unbelievable"));
    }

    [Fact]
    public void Lookup_ProductionResourcesPreserveReadingsPhrasesAndRootIdentity()
    {
        var (dictionary, parts) = LocateRepoResources();
        using var store = new DictionaryStore(dictionary, parts);
        Assert.Contains("有叶形装饰", store.Lookup("foiled").Entry!.Translation);
        Assert.Equal(["foil 的过去式／过去分词 · 挫败、阻止"], store.ReadingHints("foiled", "foiled"));
        var sentence = "Let me walk you through what actually happened.";
        Assert.Equal("walk you through · 带某人逐步了解", store.FindPhrase(new LookupContext(sentence, 16, 7)));
        var punctuation = new LookupContext("I will walk you through.", 16, 8);
        Assert.Equal("through", punctuation.Selected);
        Assert.Equal("walk you through · 带某人逐步了解", store.FindPhrase(punctuation));
        Assert.Null(store.FindPhrase(new LookupContext("I walk to school.", 2, 4)));
        var root = store.GetMorphology("abduct")!.Segments.Last().PartId!.Value;
        Assert.Equal(3, store.RelatedWords(root, "abduct").Count);
    }

    [Fact]
    public void FullDictionaryKeepsSpellingInflectionsAndIndependentSenses()
    {
        var (dictionary, parts) = LocateRepoResources();
        using var store = new DictionaryStore(dictionary, parts);
        foreach (var (input, expected) in new[] { ("characterised", "characterise"), ("characterized", "characterize"),
                     ("finbacks", "finback"), ("founded", "found"), ("roses", "rose"), ("walked", "walk"),
                     ("characterising", "characterise"), ("characterises", "characterise"), ("cas", "cas") })
            Assert.Equal(expected, store.Lookup(input).Entry?.Word);
        Assert.Contains("长须鲸", store.Lookup("finback").Entry?.Translation);
        Assert.Contains(store.ReadingHints("glasses", "glass"), hint => hint.Contains("眼镜"));
        Assert.Contains(store.ReadingHints("flies", "fly"), hint => hint.Contains("裤子前面的开口"));
    }

    [Fact]
    public void Lookup_MissingDatabase_ReturnsUnavailableError()
    {
        using var store = new DictionaryStore("/nonexistent/dictionary.sqlite", null);
        var outcome = store.Lookup("test");
        Assert.Null(outcome.Entry);
        Assert.NotNull(outcome.Error);
        Assert.Equal(DictionaryErrorKind.Unavailable, outcome.Error!.Kind);
    }
}
