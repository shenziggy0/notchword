using Englishwords.Core.Lookup;
using Microsoft.Data.Sqlite;

namespace Englishwords.Core.Notebook;

public sealed record LookupReminder(int Count, DateTimeOffset? LastDate, bool Mastered, bool Focused,
                                    DateTimeOffset? Due, int Level);

public enum ReviewAction { Focus, Mastered, Known, Fuzzy, Forgotten }

public sealed partial class NotebookStore
{
    public Task<LookupReminder> GetLookupReminderAsync(string word, CancellationToken cancellationToken = default)
        => PerformAsync(conn => ReadReminder(conn, word), cancellationToken);

    private static LookupReminder ReadReminder(SqliteConnection conn, string word)
    {
        using var cmd = conn.CreateCommand();
        cmd.CommandText = """
            SELECT history.n, history.latest, r.level, r.focused, r.due_at
            FROM (SELECT count(*) n, max(created_at) latest FROM lookups WHERE word = $word) history
            LEFT JOIN reviews r ON r.word = $word
            """;
        cmd.Parameters.AddWithValue("$word", word);
        using var row = cmd.ExecuteReader();
        row.Read();
        DateTimeOffset? Date(int index) => row.IsDBNull(index) ? null : DateTimeOffset.FromUnixTimeSeconds(row.GetInt64(index));
        var due = Date(4);
        return new(row.GetInt32(0), Date(1), !row.IsDBNull(2) && due == null,
            !row.IsDBNull(3) && row.GetBoolean(3), due, row.IsDBNull(2) ? 0 : row.GetInt32(2));
    }

    public Task<DateTimeOffset?> ReviewAsync(string word, ReviewAction action, DateTimeOffset? now = null,
        CancellationToken cancellationToken = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(word);
        return PerformAsync(conn =>
        {
            var previous = ReadReminder(conn, word);
            var instant = now ?? DateTimeOffset.Now;
            var level = 0;
            var focused = previous.Focused;
            DateTimeOffset? due;
            switch (action)
            {
                case ReviewAction.Focus:
                    focused = true;
                    due = instant;
                    break;
                case ReviewAction.Mastered:
                    focused = false;
                    due = null;
                    break;
                case ReviewAction.Forgotten:
                    due = instant.AddMinutes(10);
                    break;
                case ReviewAction.Fuzzy:
                    due = new DateTimeOffset(instant.LocalDateTime.AddDays(1));
                    break;
                case ReviewAction.Known:
                    int[] days = [3, 7, 14, 30];
                    level = Math.Min(previous.Level + 1, days.Length);
                    due = new DateTimeOffset(instant.LocalDateTime.AddDays(days[level - 1]));
                    break;
                default: throw new ArgumentOutOfRangeException(nameof(action));
            }
            using var cmd = conn.CreateCommand();
            cmd.CommandText = """
                INSERT INTO reviews(word, level, focused, due_at) VALUES ($word, $level, $focused, $due)
                ON CONFLICT(word) DO UPDATE SET level=excluded.level, focused=excluded.focused, due_at=excluded.due_at
                """;
            cmd.Parameters.AddWithValue("$word", word);
            cmd.Parameters.AddWithValue("$level", level);
            cmd.Parameters.AddWithValue("$focused", focused);
            cmd.Parameters.AddWithValue("$due", (object?)due?.ToUnixTimeSeconds() ?? DBNull.Value);
            cmd.ExecuteNonQuery();
            return due;
        }, cancellationToken);
    }

    internal static bool ValidSelection(string selected, string word)
    {
        var tokens = selected.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        var parts = word.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length == 1) return tokens.Length == 1 && TextFilter.IsSingleWord(selected);
        // give it up → give up；made decisions → make a decision。按整段短语存，不按词数对齐。
        return parts.Length is >= 2 and <= 6 && tokens.Length is >= 2 and <= 6 &&
            tokens.All(token => token.All(char.IsAsciiLetter));
    }
}
