using System.Text.Json.Nodes;
using Englishwords.Core.Lookup;
using Englishwords.Core.Notebook;
using Microsoft.Data.Sqlite;
using Xunit;

namespace Englishwords.Core.Tests;

public sealed class NotebookProgressTests : IDisposable
{
    private readonly string _folder = Directory.CreateTempSubdirectory("ew-review-").FullName;
    private string Database => Path.Combine(_folder, "user.sqlite");
    public void Dispose() => Directory.Delete(_folder, true);

    [Fact]
    public async Task RemindersExcludeCurrentLookupAndProgressSurvivesReopening()
    {
        using var store = new NotebookStore(Database);
        var now = DateTimeOffset.FromUnixTimeSeconds(1_800_000_000);
        var yesterday = now.AddDays(-1);
        var first = await store.RecordLookupAsync("foil", "内置词库", LookupTrigger.Hotkey, yesterday);
        var second = await store.RecordLookupAsync("foil", "内置词库", LookupTrigger.Hotkey, now);
        Assert.Equal(0, first.Count);
        Assert.Null(first.LastDate);
        Assert.Equal(1, second.Count);
        Assert.Equal(yesterday, second.LastDate);
        await store.ReviewAsync("give up", ReviewAction.Focus, now);
        Assert.Equal(["give up", "foil"], await store.GetReviewWordsAsync(now));
        await store.ReviewAsync("give up", ReviewAction.Forgotten, now);
        await store.ReviewAsync("foil", ReviewAction.Mastered, now);
        using var reopened = new NotebookStore(Database);
        Assert.True((await reopened.GetLookupReminderAsync("foil")).Mastered);
        Assert.Empty(await reopened.GetReviewWordsAsync(now.AddSeconds(599)));
        var current = now.AddMinutes(10);
        Assert.Equal(["give up"], await reopened.GetReviewWordsAsync(current));
        foreach (var days in new[] { 3, 7, 14, 30, 30 })
        {
            var next = new DateTimeOffset(current.LocalDateTime.AddDays(days));
            Assert.Equal(next, await reopened.ReviewAsync("give up", ReviewAction.Known, current));
            current = next;
        }
        Assert.Equal(new DateTimeOffset(current.LocalDateTime.AddDays(1)),
            await reopened.ReviewAsync("give up", ReviewAction.Fuzzy, current));
        await reopened.ReviewAsync("foil", ReviewAction.Focus, current);
        Assert.Equal(["foil"], await reopened.GetReviewWordsAsync(current));
        Assert.Equal(2, (await reopened.GetStatsAsync()).Total);
    }

    [Fact]
    public async Task ReviewWholePhraseWithOptionalObjectOrArticleWithoutPastLookups()
    {
        using var store = new NotebookStore(Database);
        await store.SaveExampleAsync("give up", new LookupContext("I gave it up.", 2, 10), "放弃");
        await store.SaveExampleAsync("make a decision", new LookupContext("They made decisions.", 5, 14), "作出决定");
        Assert.Equal(["give up", "make a decision"], (await store.GetReviewWordsAsync()).Order());
        var example = Assert.Single(await store.GetExamplesAsync("give up"));
        var card = ReviewCard.Create("give up", example, null);
        Assert.Equal("I _____.", card?.Prompt);
        Assert.Equal("gave it up · give up · 放弃", card?.Answer);
        await Assert.ThrowsAsync<ArgumentException>(() =>
            store.SaveExampleAsync("give up", new LookupContext("I gave it up.", 2, 4), "放弃"));
        await store.ReviewAsync("give up", ReviewAction.Mastered);
        Assert.Equal(["make a decision"], await store.GetReviewWordsAsync());
    }

    [Fact]
    public async Task BackupPreservesHistoryExamplesReviewsAndRollbackOnInvalidInput()
    {
        using var store = new NotebookStore(Database);
        await store.SaveExampleAsync("give up", new LookupContext("🌱 I gave it up.", 5, 10), "放弃");
        await store.RecordLookupAsync("give up", "内置短语", LookupTrigger.Hotkey);
        await store.ReviewAsync("give up", ReviewAction.Focus);
        await store.ReviewAsync("foil", ReviewAction.Mastered);
        var path = Path.Combine(_folder, "backup.json");
        await store.ExportBackupAsync(path);
        var before = await File.ReadAllTextAsync(path);
        await store.SetFavoriteAsync("give up", false);
        await store.SetFavoriteAsync("old", true);
        await Assert.ThrowsAsync<IOException>(() => store.ExportBackupAsync(path));
        Assert.Equal(before, await File.ReadAllTextAsync(path));
        var rollback = await store.RestoreBackupAsync(path);
        Assert.NotNull(rollback);
        Assert.Equal(["give up"], await store.GetFavoritesAsync());
        Assert.Equal("🌱 I _____.", Assert.Single(await store.GetExamplesAsync("give up")).Prompt);
        Assert.True((await store.GetLookupReminderAsync("give up")).Focused);
        Assert.True((await store.GetLookupReminderAsync("foil")).Mastered);
        await store.RestoreBackupAsync(rollback);
        Assert.Equal(["old"], await store.GetFavoritesAsync());
        foreach (var key in new[] { "version", "examples", "lookups" })
        {
            var data = JsonNode.Parse(before)!;
            if (key == "version") data[key] = 99;
            else if (key == "examples") data[key]![0]!["length"] = int.MaxValue;
            else data[key]!.AsArray().Add(data[key]![0]!.DeepClone());
            await File.WriteAllTextAsync(path, data.ToJsonString());
            if (key == "lookups")
                await Assert.ThrowsAsync<SqliteException>(() => store.RestoreBackupAsync(path));
            else
                await Assert.ThrowsAsync<InvalidDataException>(() => store.RestoreBackupAsync(path));
            Assert.Equal(["old"], await store.GetFavoritesAsync());
            Assert.Single(await store.GetHistoryAsync());
        }
    }
}
