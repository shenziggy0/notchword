using Englishwords.Core.Lookup;
using Englishwords.Core.Notebook;
using Xunit;
using Microsoft.Data.Sqlite;

namespace Englishwords.Core.Tests;

public sealed class NotebookStoreTests : IDisposable
{
    private readonly string _dbPath = Path.Combine(Path.GetTempPath(), $"ew-notebook-{Guid.NewGuid():N}.sqlite");

    [Fact]
    public async Task ExportFavorites_OnlyIncludesSavedWordsInNotebookOrder()
    {
        using var store = new NotebookStore(_dbPath);
        await store.SetFavoriteAsync("believe", true);
        await store.RecordLookupAsync("run", "内置词库", LookupTrigger.Hotkey);
        await store.SaveExampleAsync("foil", new LookupContext("They foiled it.", 5, 6), "挫败");
        var favorites = await store.GetFavoritesAsync();
        var book = new FavoriteWordbook(favorites);
        Assert.Equal(["believe", "foil"], book.Words.Order());
        var path = Path.ChangeExtension(_dbPath, ".txt");
        try
        {
            await book.WriteAsync(path);
            Assert.Equal(System.Text.Encoding.UTF8.GetBytes(string.Join("\n", favorites)), await File.ReadAllBytesAsync(path));
            Assert.Equal(favorites, await store.GetFavoritesAsync());
        }
        finally { File.Delete(path); }
    }

    [Fact]
    public async Task ExportFavorites_DeduplicatesAndProtectsExistingFileOnInvalidInput()
    {
        var book = new FavoriteWordbook(["  Apple ", "apple", "can’t", "can't", "well-being", "café",
                                         "", "apple\nrun", "中文", "run\t跑"]);
        var path = Path.ChangeExtension(_dbPath, ".txt");
        try
        {
            await book.WriteAsync(path);
            await Assert.ThrowsAsync<InvalidOperationException>(() => new FavoriteWordbook([]).WriteAsync(path));
            await Assert.ThrowsAsync<ArgumentException>(() => book.WriteAsync(_dbPath));
            Assert.Equal("Apple\ncan't\nwell-being\ncafé"u8.ToArray(), await File.ReadAllBytesAsync(path));
        }
        finally { File.Delete(path); }
    }

    [Fact]
    public async Task History_AcrossPagesWithIdenticalTimestampsAndNewInsert()
    {
        using var store = new NotebookStore(_dbPath);
        var now = DateTimeOffset.Now;
        await store.RecordLookupAsync("believe", "100%_词库", LookupTrigger.Hotkey, now);
        for (var i = 0; i < 201; i++)
            await store.RecordLookupAsync("run", "内置词库", LookupTrigger.Hotkey, now);
        var page = await store.GetHistoryAsync();
        Assert.Equal(200, page.Count);
        await store.RecordLookupAsync("apple", "内置词库", LookupTrigger.Hotkey, now);
        var tail = await store.GetHistoryAsync(before: page.Last());
        Assert.Equal(2, tail.Count);
        Assert.Equal(202, page.Concat(tail).Select(row => row.Id).Distinct().Count());
        foreach (var query in new[] { " BeLie ", "%_" })
            Assert.Equal("believe", Assert.Single(await store.GetHistoryAsync(search: query)).Word);
    }

    [Theory]
    [InlineData("2026-03-08T00:00:00-05:00", 23)]
    [InlineData("2026-11-01T00:00:00-04:00", 25)]
    public async Task Stats_GroupByLocalCalendarDayThroughDst(string midnight, int hours)
    {
        using var store = new NotebookStore(_dbPath);
        var start = DateTimeOffset.Parse(midnight);
        var end = start.AddHours(hours);
        foreach (var date in new[] { start.AddSeconds(-1), start, end.AddSeconds(-1), end })
            await store.RecordLookupAsync("believe", "内置词库", LookupTrigger.Hotkey, date);
        var stats = await store.GetStatsAsync(start.AddHours(10), timeZone: TimeZoneInfo.FindSystemTimeZoneById("America/New_York"));
        Assert.Equal([0, 0, 0, 0, 0, 1, 2], stats.Daily.Select(day => day.Count));
        Assert.Equal(4, stats.Total);
    }

    [Fact]
    public async Task Review_UsesSavedExampleAndSkipsMissingOrDuplicateClues()
    {
        using var store = new NotebookStore(_dbPath);
        await store.SaveExampleAsync("foil", new LookupContext("They foiled it.", 5, 6), "挫败");
        var example = Assert.Single(await store.GetExamplesAsync("foil"));
        Assert.Equal("They _____ it.", ReviewCard.Create("foil", example, null)?.Prompt);
        Assert.Null(ReviewCard.Create("foil", null, null));
        Assert.Null(ReviewCard.Create("foil", null, " FOIL "));
        Assert.Equal("foil", ReviewCard.Create("foil", null, "挫败")?.Answer);
    }

    [Fact]
    public async Task NotebookStore_RecordsHistoryFavoritesAndStats()
    {
        using var store = new NotebookStore(_dbPath);
        var now = DateTimeOffset.Now;

        await store.RecordLookupAsync("abandon", "内置词库", LookupTrigger.Hotkey, now.AddDays(-1));
        await store.RecordLookupAsync("abandon", "内置词库", LookupTrigger.Selection, now);
        await store.RecordLookupAsync("probe", "内置词库", LookupTrigger.Region, now);

        await store.SetFavoriteAsync("abandon", true);
        Assert.Equal(["abandon"], await store.GetFavoritesAsync());
        await store.SetFavoriteAsync("abandon", false);
        Assert.Empty(await store.GetFavoritesAsync());

        var history = await store.GetHistoryAsync();
        Assert.Equal(3, history.Count);
        Assert.Equal("probe", history[0].Word);

        var stats = await store.GetStatsAsync(now);
        Assert.Equal(3, stats.Total);
        Assert.Equal(7, stats.Daily.Count);
        Assert.Equal("abandon", stats.Frequent[0].Word);
        Assert.Equal(2, stats.Frequent[0].Count);
    }

    [Fact]
    public async Task NotebookStore_MigratesV1AndReopensExamplesAndReview()
    {
        using (var v1 = new SqliteConnection($"Data Source={_dbPath};Pooling=false"))
        {
            v1.Open();
            using var cmd = v1.CreateCommand();
            cmd.CommandText = """
                CREATE TABLE lookups(id INTEGER PRIMARY KEY, word TEXT NOT NULL,
                  source TEXT NOT NULL, trigger TEXT NOT NULL, created_at INTEGER NOT NULL);
                CREATE INDEX lookups_created_at ON lookups(created_at);
                CREATE INDEX lookups_word ON lookups(word);
                CREATE TABLE favorites(word TEXT PRIMARY KEY, created_at INTEGER NOT NULL) WITHOUT ROWID;
                INSERT INTO favorites VALUES ('abduct', 1);
                INSERT INTO lookups VALUES (1, 'abduct', '内置词库', 'hotkey', 1);
                PRAGMA user_version = 1;
                """;
            cmd.ExecuteNonQuery();
        }
        using var store = new NotebookStore(_dbPath);
        Assert.Equal(["abduct"], await store.GetFavoritesAsync());
        var snapshot = Assert.Single(Directory.GetFiles(Path.GetDirectoryName(_dbPath)!,
            Path.GetFileNameWithoutExtension(_dbPath) + ".before-v1-*.sqlite"));
        try
        {
            using var old = new SqliteConnection($"Data Source={snapshot};Pooling=false;Mode=ReadOnly");
            old.Open();
            using var query = old.CreateCommand();
            query.CommandText = "PRAGMA user_version";
            Assert.Equal(1L, query.ExecuteScalar());
            query.CommandText = "SELECT word FROM favorites";
            Assert.Equal("abduct", query.ExecuteScalar());
        }
        finally { File.Delete(snapshot); }
        Assert.Single(await store.GetHistoryAsync());
        var context = new LookupContext("They foiled it, then foiled it again.", 21, 6);
        await store.SaveExampleAsync("foil", context, "挫败");
        await store.SaveExampleAsync("foil", context, "阻止");
        using var reopened = new NotebookStore(_dbPath);
        var example = Assert.Single(await reopened.GetExamplesAsync("foil"));
        Assert.Equal("They foiled it, then _____ it again.", example.Prompt);
        Assert.Equal("阻止", example.Meaning);
        var date = DateTimeOffset.Now;
        foreach (var day in new[] { date, date.AddDays(-1) })
        {
            await store.RecordLookupAsync("foil", "内置词库", LookupTrigger.Hotkey, day);
            await store.RecordLookupAsync("noise", "内置词库", LookupTrigger.Selection, day);
        }
        Assert.Equal(["foil"], await reopened.GetReviewWordsAsync(date));
        Assert.Equal(5, (await reopened.GetStatsAsync(date)).Total);
        await store.SetFavoriteAsync("foil", false);
        Assert.Empty(await reopened.GetExamplesAsync("foil"));
    }

    [Fact]
    public async Task NotebookStore_ManualSearchCountsOnDifferentDays()
    {
        using var store = new NotebookStore(_dbPath);
        var today = DateTimeOffset.Now;
        var source = Enum.Parse<LookupTrigger>("ManualSearch");
        await store.RecordLookupAsync("abandon", "内置词库", source, today.AddDays(-1));
        await store.RecordLookupAsync("abandon", "内置词库", source, today);
        await store.RecordLookupAsync("probe", "内置词库", source, today);
        await store.RecordLookupAsync("probe", "内置词库", source, today);
        Assert.Equal(["abandon"], await store.GetReviewWordsAsync(today));
    }

    public void Dispose()
    {
        if (File.Exists(_dbPath)) File.Delete(_dbPath);
    }
}
