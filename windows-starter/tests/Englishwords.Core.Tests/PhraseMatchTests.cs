using Englishwords.Core.Config;
using Englishwords.Core.Translate;
using Englishwords.Core.Dictionary;
using Englishwords.Core.Lookup;
using Xunit;

namespace Englishwords.Core.Tests;

public sealed class PhraseMatchTests
{
    private static DictionaryStore OpenStore([System.Runtime.CompilerServices.CallerFilePath] string file = "")
    {
        var root = Path.GetFullPath(Path.Combine(Path.GetDirectoryName(file)!, "../../.."));
        var resources = Path.Combine(root, "macos-starter", "Sources", "Englishwords", "Resources");
        return new DictionaryStore(Path.Combine(resources, "dictionary.sqlite"), Path.Combine(resources, "wordparts.sqlite"));
    }

    [Fact]
    public void LongestMatchContainsActualSelectionAndPreservesUtf16Range()
    {
        using var store = OpenStore();
        const string sentence = "🪙 We ran out of time, then ran  out of money.";
        var context = new LookupContext(sentence, sentence.LastIndexOf("out", StringComparison.Ordinal), 3);
        var match = Assert.IsType<PhraseMatch>(store.FindPhraseMatch(context));
        Assert.Equal("run out of", match.Canonical);
        Assert.Equal("ran  out of", match.Text);
        Assert.Equal(match.Text, match.Context.Selected);
        Assert.Equal(sentence.IndexOf(match.Text, StringComparison.Ordinal), match.Context.Start);
        Assert.Equal(sentence, match.Context.Sentence);
        Assert.Equal("ran  out of · 用完", store.FindPhrase(context));
        Assert.Null(store.FindPhraseMatch(new LookupContext(sentence, sentence.IndexOf("money", StringComparison.Ordinal), 5)));
    }

    [Fact]
    public void WholePhraseResolvesPronounsInflectionsAndPluralsToSaveableKeys()
    {
        using var store = OpenStore();
        foreach (var (input, key) in new[]
        {
            ("Ran out of", "run out of"), ("running out of", "run out of"),
            ("give it up", "give up"), ("GAVE IT UP!", "give up"), ("given up", "give up"),
            ("walked them through", "walk someone through"), ("looking forward to", "look forward to"),
            ("took care of", "take care of"), ("made mistakes", "make a mistake"),
            ("made decisions", "make a decision"), ("are interested in", "be interested in"),
            ("looked it up", "look up"), ("took it off", "take off"),
            ("credit cards", "credit card"), ("traffic lights", "traffic light")
        })
        {
            var match = Assert.IsType<PhraseMatch>(store.LookupPhrase(input));
            Assert.Equal(key, match.Canonical);
            Assert.Equal(match.Gloss, store.LookupPhrase(key)?.Gloss);
            var entry = new Entry { Word = match.Canonical, Translation = match.Gloss };
            var result = LookupResult.FromWord(input, entry, null, null);
            result.PhraseMatch = match;
            Assert.Equal(key, result.NotebookWord);
        }
        foreach (var input in new[] { "I ran out of time.", "give, up", "give up2", "walk it through", "turn an up", "takeoff" })
            Assert.Null(store.LookupPhrase(input));
        const string sentence = "They gave it up.";
        var context = new LookupContext(sentence, sentence.IndexOf("it", StringComparison.Ordinal), 2);
        Assert.Equal("gave it up", store.FindPhraseMatch(context)?.Text);
        Assert.Null(store.FindPhraseMatch(new LookupContext(sentence, 40, 1)));
    }

    [Fact]
    public async Task OfflineLookups_KeepPhraseAndHeadwordSeparateAndRespectTranslateMode()
    {
        using var store = OpenStore();
        var prefs = new Preferences { OnlineEnabled = false };
        var lookup = new LookupCoordinator(store, new TranslationCoordinator(prefs, null!), prefs,
            new StarDictLibrary(Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString("N"))));
        async Task<LookupState> Query(LookupRequest request)
        {
            var result = new TaskCompletionSource<LookupState>(TaskCreationOptions.RunContinuationsAsynchronously);
            void Capture(LookupState state)
            {
                if (state is not LookupState.Loading) result.TrySetResult(state);
            }
            lookup.StateChanged += Capture;
            try
            {
                Assert.True(lookup.Submit(request));
                return await result.Task.WaitAsync(TimeSpan.FromSeconds(5));
            }
            finally { lookup.StateChanged -= Capture; }
        }

        var request = new LookupRequest("ran out of", LookupTrigger.ManualSearch);
        var direct = Assert.IsType<LookupState.Result>(await Query(request)).Value;
        Assert.Equal("run out of", direct.NotebookWord);
        Assert.Equal("用完", direct.Body);
        Assert.Null(direct.Phrase);
        var context = new LookupContext("I ran out of money.", 2, 3);
        var word = Assert.IsType<LookupState.Result>(await Query(new LookupRequest("ran", LookupTrigger.Hotkey, Context: context))).Value;
        Assert.Equal("run", word.NotebookWord);
        Assert.Equal("ran out of · 用完", word.Phrase);
        Assert.IsType<LookupState.Failure>(await Query(request with { Mode = LookupMode.Translate }));
        prefs.DictionarySources.Clear();
        Assert.IsType<LookupState.Failure>(await Query(request));
    }
}
