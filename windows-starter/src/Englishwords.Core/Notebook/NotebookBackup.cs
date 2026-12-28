using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using Microsoft.Data.Sqlite;

namespace Englishwords.Core.Notebook;

// 两端只交换这四类数据。时间为 Unix 秒，例句位置以 UTF-16 为单位。
public sealed class NotebookBackup
{
    internal sealed record Favorite(string Word, [property: JsonRequired] long CreatedAt);
    internal sealed record Lookup(long Id, string Word, string Source, string Trigger, [property: JsonRequired] long CreatedAt);
    internal sealed record Example(string Word, string Sentence, [property: JsonRequired] int Start, int Length,
        string Meaning, [property: JsonRequired] long SavedAt, string? VideoRef, double? VideoSeconds);
    internal sealed record Review(string Word, [property: JsonRequired] int Level, [property: JsonRequired] int Focused,
        [property: JsonRequired] long DueAt); // -1 表示已掌握
    internal sealed record Data(string Format, int Version, List<Favorite> Favorites, List<Lookup> Lookups,
        List<Example> Examples, List<Review> Reviews);

    internal Data Snapshot { get; }
    internal NotebookBackup(Data snapshot) => Snapshot = snapshot;
    internal bool IsEmpty => Snapshot.Favorites.Count + Snapshot.Lookups.Count + Snapshot.Examples.Count + Snapshot.Reviews.Count == 0;
    public string Summary => $"收藏 {Snapshot.Favorites.Count} 项、原句 {Snapshot.Examples.Count} 条、查词 {Snapshot.Lookups.Count} 次、复习进度 {Snapshot.Reviews.Count} 项";

    private const int MaxSize = 64 * 1024 * 1024;
    private const string Invalid = "请选择非空的 Englishwords 备份（JSON，最大 64 MB），并检查版本及数据是否完整。";
    private static readonly JsonSerializerOptions Options = new() { PropertyNamingPolicy = JsonNamingPolicy.CamelCase };

    public static Task<NotebookBackup> ReadAsync(string path) => Task.Run(() =>
    {
        using var stream = File.OpenRead(path);
        if (stream.Length > MaxSize) throw new InvalidDataException(Invalid);
        try
        {
            var data = JsonSerializer.Deserialize<Data>(stream, Options) ?? throw new InvalidDataException(Invalid);
            var backup = new NotebookBackup(data);
            backup.Validate();
            return backup;
        }
        catch (JsonException ex) { throw new InvalidDataException(Invalid, ex); }
    });

    private void Validate()
    {
        static bool Valid(string? text) => !string.IsNullOrWhiteSpace(text) && !text.Contains('\0');
        static bool Date(long value) => value is >= 0 and <= 253_402_300_799;
        var data = Snapshot;
        if (data.Format != "Englishwords" || data.Version != 1 || data.Favorites is null || data.Examples is null ||
            data.Lookups is null || data.Reviews is null || IsEmpty ||
            data.Favorites.Any(x => x is null || !Valid(x.Word) || !Date(x.CreatedAt)) ||
            data.Lookups.Any(x => x is null || x.Id is <= 0 or long.MaxValue || !Valid(x.Word) || x.Source is null ||
                x.Source.Contains('\0') || !Date(x.CreatedAt) || x.Trigger is not ("hotkey" or "translate" or "menu" or
                    "clipboard" or "region" or "selection" or "hover" or "subtitle" or "manualSearch" or "notebook" or "example")) ||
            data.Reviews.Any(x => x is null || !Valid(x.Word) || x.Level is < 0 or > 4 || x.Focused is < 0 or > 1 ||
                (!Date(x.DueAt) && (x.DueAt != -1 || x.Focused != 0))))
            throw new InvalidDataException(Invalid);
        var words = data.Favorites.Select(x => x.Word).ToHashSet(StringComparer.Ordinal);
        var lookupIds = data.Lookups.Select(x => x.Id).ToHashSet();
        var reviewWords = data.Reviews.Select(x => x.Word).ToHashSet(StringComparer.Ordinal);
        if (words.Count != data.Favorites.Count || lookupIds.Count != data.Lookups.Count ||
            reviewWords.Count != data.Reviews.Count)
            throw new InvalidDataException(Invalid);
        var seenExamples = new HashSet<(string Word, string Sentence, int Start)>();
        foreach (var item in data.Examples)
        {
            if (item is null || !seenExamples.Add((item.Word, item.Sentence, item.Start)) ||
                !words.Contains(item.Word) || !Valid(item.Sentence) || !Valid(item.Meaning) || !Date(item.SavedAt))
                throw new InvalidDataException(Invalid);
            var context = new Englishwords.Core.Lookup.LookupContext(item.Sentence, item.Start, item.Length);
            if (context.Start != item.Start || context.Length != item.Length || context.Selected is not { } selected ||
                !NotebookStore.ValidSelection(selected, item.Word)) throw new InvalidDataException(Invalid);
            if ((item.VideoRef is not null || item.VideoSeconds is not null) &&
                (item.VideoRef is null || !Regex.IsMatch(item.VideoRef, @"^youtube:[A-Za-z0-9_-]{11}\z") ||
                 item.VideoSeconds is not (>= 0 and <= 1_000_000_000))) throw new InvalidDataException(Invalid);
        }
    }

    internal void Write(string path)
    {
        Validate();
        if (!string.Equals(Path.GetExtension(path), ".json", StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException(Invalid);
        var temporary = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            using (var stream = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                JsonSerializer.Serialize(stream, Snapshot, Options);
                if (stream.Length > MaxSize) throw new InvalidDataException(Invalid);
                stream.Flush(flushToDisk: true);
            }
            File.Move(temporary, path);
        }
        finally { File.Delete(temporary); }
    }
}

public sealed partial class NotebookStore
{
    public Task ExportBackupAsync(string path, CancellationToken cancellationToken = default)
        => PerformAsync(conn =>
        {
            using var transaction = conn.BeginTransaction(deferred: true);
            var data = Snapshot(conn, transaction);
            transaction.Commit();
            data.Write(path);
            return 0;
        }, cancellationToken);

    public async Task<string?> RestoreBackupAsync(string path, CancellationToken cancellationToken = default)
        => await RestoreBackupAsync(await NotebookBackup.ReadAsync(path).ConfigureAwait(false), cancellationToken).ConfigureAwait(false);

    // 直接恢复用户确认的快照，避免确认后重新读取已被替换的文件。
    public Task<string?> RestoreBackupAsync(NotebookBackup backup, CancellationToken cancellationToken = default)
        => PerformAsync(conn =>
        {
            using var transaction = conn.BeginTransaction(deferred: false);
            var old = Snapshot(conn, transaction);
            var rollback = old.IsEmpty ? null : Path.Combine(Path.GetDirectoryName(Path.GetFullPath(_dbPath))!,
                $"Englishwords-before-restore-{Guid.NewGuid():N}.json");
            if (rollback is not null) old.Write(rollback);
            using var cmd = conn.CreateCommand();
            cmd.Transaction = transaction;
            cmd.CommandText = "DELETE FROM favorites; DELETE FROM lookups; DELETE FROM reviews";
            cmd.ExecuteNonQuery();

            void Insert<T>(string table, List<T> rows, Func<T, object?[]> fields)
            {
                if (rows.Count == 0) return;
                cmd.Parameters.Clear();
                for (var i = 0; i < fields(rows[0]).Length; i++)
                    cmd.Parameters.AddWithValue("$p" + i, DBNull.Value);
                var placeholders = string.Join(",", cmd.Parameters.Cast<SqliteParameter>().Select(p => p.ParameterName));
                cmd.CommandText = $"INSERT INTO {table} VALUES ({placeholders})";
                cmd.Prepare();
                foreach (var row in rows)
                {
                    var values = fields(row);
                    for (var i = 0; i < values.Length; i++) cmd.Parameters[i].Value = values[i] ?? DBNull.Value;
                    cmd.ExecuteNonQuery();
                }
            }
            var data = backup.Snapshot;
            Insert("favorites", data.Favorites, f => [f.Word, f.CreatedAt]);
            Insert("lookups", data.Lookups, x => [x.Id, x.Word, x.Source, x.Trigger, x.CreatedAt]);
            Insert("favorite_examples", data.Examples, x =>
                [x.Word, x.Sentence, x.Start, x.Length, x.Meaning, x.SavedAt, x.VideoRef, x.VideoSeconds]);
            Insert("reviews", data.Reviews, r => [r.Word, r.Level, r.Focused, r.DueAt == -1 ? null : r.DueAt]);
            transaction.Commit();
            return rollback;
        }, cancellationToken);

    private static NotebookBackup Snapshot(SqliteConnection conn, SqliteTransaction transaction)
    {
        List<T> Read<T>(string sql, Func<SqliteDataReader, T> row)
        {
            using var cmd = conn.CreateCommand();
            cmd.Transaction = transaction;
            cmd.CommandText = sql;
            using var rows = cmd.ExecuteReader();
            var list = new List<T>();
            while (rows.Read()) list.Add(row(rows));
            return list;
        }
        var favorites = Read("SELECT word, created_at FROM favorites", r =>
            new NotebookBackup.Favorite(r.GetString(0), r.GetInt64(1)));
        var lookups = Read("SELECT id, word, source, trigger, created_at FROM lookups ORDER BY id", r =>
            new NotebookBackup.Lookup(r.GetInt64(0), r.GetString(1), r.GetString(2), r.GetString(3), r.GetInt64(4)));
        var examples = Read("""
            SELECT word, sentence, word_start, word_length, meaning, saved_at, video_ref, video_seconds FROM favorite_examples
            """, r => new NotebookBackup.Example(r.GetString(0), r.GetString(1), r.GetInt32(2), r.GetInt32(3),
                r.GetString(4), r.GetInt64(5), r.IsDBNull(6) ? null : r.GetString(6), r.IsDBNull(7) ? null : r.GetDouble(7)));
        var reviews = Read("SELECT word, level, focused, coalesce(due_at, -1) FROM reviews", r =>
            new NotebookBackup.Review(r.GetString(0), r.GetInt32(1), r.GetInt32(2), r.GetInt64(3)));
        return new NotebookBackup(new("Englishwords", 1, favorites, lookups, examples, reviews));
    }
}
