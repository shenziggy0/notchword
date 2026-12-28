using System.Text;
using Microsoft.Data.Sqlite;
using Englishwords.Core.Lookup;

namespace Englishwords.Core.Dictionary;

/// <summary>
/// 内置词库与词素库只读访问器。
/// <para>
/// 严格区分正常未命中（返回 <c>Entry == null</c>）与数据库故障（返回 <see cref="DictionaryException"/>）。
/// 所有 SQLite 访问通过串行锁保护，确保线程安全。
/// </para>
/// </summary>
public sealed class DictionaryStore : IDisposable
{
    private readonly string? _dictionaryPath;
    private SqliteConnection? _db;
    private bool _disposed;
    private readonly SqliteConnection? _partsDb;
    private DictionaryException? _openError;
    private readonly DictionaryException? _partsError;

    private readonly object _sync = new();
    private readonly Dictionary<int, Morpheme> _parts = new();
    private readonly Dictionary<string, Morphology> _morphologyCache = new(StringComparer.Ordinal);
    private bool _partsLoaded;
    private bool _corePrefixLoaded;
    private readonly Dictionary<char, List<(string Word, long Rank)>> _corePrefix1 = new();
    private readonly Dictionary<int, List<(string Word, long Rank)>> _corePrefix2 = new();

    public DictionaryStore(string? dictionaryPath, string? wordpartsPath)
    {
        _dictionaryPath = dictionaryPath;
        if (string.IsNullOrWhiteSpace(dictionaryPath) || !File.Exists(dictionaryPath))
        {
            _openError = new DictionaryException(DictionaryErrorKind.Unavailable, "未找到 dictionary.sqlite");
        }
        else
        {
            (_db, _openError) = OpenReadOnly(dictionaryPath, ["words", "forms"]);
        }

        if (string.IsNullOrWhiteSpace(wordpartsPath) || !File.Exists(wordpartsPath))
        {
            _partsError = new DictionaryException(DictionaryErrorKind.Unavailable, "未找到 wordparts.sqlite");
        }
        else
        {
            (_partsDb, _partsError) = OpenReadOnly(wordpartsPath, ["parts", "words"]);
        }
    }

    /// <summary>
    /// 同步查询单词释义。
    /// </summary>
    public DictionaryLookupOutcome Lookup(string word)
    {
        lock (_sync)
        {
            try
            {
                return DictionaryLookupOutcome.Success(FindEntry(NormalizeKey(word)));
            }
            catch (DictionaryException ex)
            {
                return DictionaryLookupOutcome.Failure(ex);
            }
            catch (Exception ex)
            {
                return DictionaryLookupOutcome.Failure(new DictionaryException(DictionaryErrorKind.Query, ex.Message));
            }
        }
    }

    /// <summary>
    /// 异步查询单词释义。
    /// </summary>
    public Task<DictionaryLookupOutcome> LookupAsync(string word, CancellationToken cancellationToken = default,
        bool retryOpening = false)
        => Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (retryOpening)
            {
                lock (_sync)
                {
                    if (!_disposed && _openError is not null && !string.IsNullOrWhiteSpace(_dictionaryPath))
                    {
                        _corePrefixLoaded = false;
                        _corePrefix1.Clear();
                        _corePrefix2.Clear();
                        (_db, _openError) = OpenReadOnly(_dictionaryPath, ["words", "forms"]);
                    }
                }
            }
            return Lookup(word);
        }, cancellationToken);

    /// <summary>从内置词库为单个英文词提供最多八条候选。</summary>
    public Task<IReadOnlyList<EnglishWordMatch>> SearchEnglishAsync(string input, CancellationToken cancellationToken = default)
        => Task.Run<IReadOnlyList<EnglishWordMatch>>(() =>
        {
            lock (_sync)
            {
                cancellationToken.ThrowIfCancellationRequested();
                try
                {
                    return SearchEnglish(NormalizeKey(input.Trim()), cancellationToken);
                }
                catch (SqliteException ex)
                {
                    throw new DictionaryException(DictionaryErrorKind.Query, ex.Message);
                }
            }
        }, cancellationToken);

    private IReadOnlyList<EnglishWordMatch> SearchEnglish(string word, CancellationToken cancellationToken)
    {
        if (word.Length is < 1 or > 32 || word.Any(letter => letter is < 'a' or > 'z')) return [];
        if (_openError is not null) throw _openError;
        if (_db is null) throw new DictionaryException(DictionaryErrorKind.Unavailable, "词库未打开");

        const long rareOffset = 2147483648;
        const string rank = """
            (CASE WHEN (frq BETWEEN 1 AND 60000 OR tag <> '') THEN 0 ELSE 2147483648 END)
            + (CASE WHEN frq > 0 THEN frq ELSE 2147483647 END)
            """;
        var suggestions = new List<EnglishWordMatch>();
        if (FindEntry(word) is { } resolved)
        {
            suggestions.Add(Suggestion(resolved.Word, resolved));
            if (resolved.Word != word) suggestions.Add(Suggestion(word, resolved));
        }

        var matches = new List<(string Word, long Rank, bool Correction)>();
        if (TryCorePrefixMatches(_db, word) is { } cached)
        {
            foreach (var (candidate, r) in cached) matches.Add((candidate, r, false));
        }
        else
        {
            // 对 BINARY 排序的 ASCII 查询，末字节加一就是前缀区间上界。
            using var prefix = _db.CreateCommand();
            prefix.CommandText = $"""
                SELECT word, {rank} FROM words
                WHERE word >= $word AND word < $upper AND word <> $word
                  AND NOT EXISTS (SELECT 1 FROM forms WHERE form = words.word)
                ORDER BY 2, word LIMIT 8
                """;
            prefix.Parameters.AddWithValue("$word", word);
            prefix.Parameters.AddWithValue("$upper", word[..^1] + (char)(word[^1] + 1));
            using var reader = prefix.ExecuteReader();
            while (reader.Read()) matches.Add((reader.GetString(0), reader.GetInt64(1), false));
        }

        var excluded = suggestions.Select(match => match.Word).ToHashSet(StringComparer.Ordinal);
        if (word.Length >= 3 && suggestions.Count + matches.Count(match => match.Rank < rareOffset) < 8)
        {
            var produced = matches.Select(match => match.Word).Concat(excluded).Append(word).ToHashSet(StringComparer.Ordinal);
            foreach (var batch in SingleEdits(word).Where(variant => !produced.Contains(variant)).Chunk(200))
            {
                cancellationToken.ThrowIfCancellationRequested();
                using var command = _db.CreateCommand();
                var parameters = batch.Select((_, index) => "$p" + index).ToArray();
                command.CommandText = $"""
                    SELECT word, {rank} FROM words WHERE word IN ({string.Join(",", parameters)})
                    AND NOT EXISTS (SELECT 1 FROM forms WHERE form = words.word)
                    ORDER BY 2, word LIMIT 8
                    """;
                for (var index = 0; index < batch.Length; index++)
                    command.Parameters.AddWithValue(parameters[index], batch[index]);
                using var reader = command.ExecuteReader();
                while (reader.Read()) matches.Add((reader.GetString(0), reader.GetInt64(1), true));
            }
        }
        foreach (var (candidate, _, _) in matches.Where(match => !excluded.Contains(match.Word))
                     .OrderBy(match => match.Rank >= rareOffset).ThenBy(match => match.Correction)
                     .ThenBy(match => match.Rank).ThenBy(match => match.Word, StringComparer.Ordinal).Take(8 - suggestions.Count))
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (QueryWord(_db, candidate) is { } entry) suggestions.Add(Suggestion(candidate, entry));
        }
        return suggestions;
    }

    private static EnglishWordMatch Suggestion(string word, Entry entry)
        => new(word, entry.Translation.Split('\n', StringSplitOptions.RemoveEmptyEntries).FirstOrDefault() ?? string.Empty);

    private static HashSet<string> SingleEdits(string word)
    {
        var variants = new HashSet<string>(StringComparer.Ordinal);
        for (var index = 0; index <= word.Length; index++)
        {
            var before = word[..index];
            var after = word[index..];
            for (var letter = 'a'; letter <= 'z'; letter++)
            {
                variants.Add(before + letter + after);
                if (after.Length > 0 && letter != after[0])
                    variants.Add(before + letter + after[1..]);
            }

            if (after.Length > 0) variants.Add(before + after[1..]);
            if (after.Length > 1 && after[0] != after[1])
                variants.Add(before + after[1] + after[0] + after[2..]);
        }
        return variants;
    }

    /// <summary>
    /// 词素补充查询。缺失或故障时返回 <c>null</c>，不阻断主释义展示。
    /// </summary>
    public Morphology? GetMorphology(string word)
    {
        var key = NormalizeKey(word);
        lock (_sync)
        {
            try
            {
                if (_morphologyCache.TryGetValue(key, out var cached))
                {
                    return cached;
                }

                var resolved = ResolveMorphology(key);
                if (resolved is not null)
                {
                    _morphologyCache[key] = resolved;
                }
                return resolved;
            }
            catch
            {
                // 词素库缺失、损坏或查询失败一律降级为「无词素」，绝不阻断主释义。
                return null;
            }
        }
    }

    /// <summary>
    /// 异步查询词素拆解。
    /// </summary>
    public Task<Morphology?> GetMorphologyAsync(string word, CancellationToken cancellationToken = default)
        => Task.Run(() =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            return GetMorphology(word);
        }, cancellationToken);

    /// <summary>
    /// 屈折还原：<c>abandoned</c> → <c>abandon</c>。未查到时返回 <c>null</c>。
    /// </summary>
    public string? GetLemma(string form)
    {
        var key = NormalizeKey(form);
        lock (_sync)
        {
            if (_db is null || _openError is not null)
            {
                return null;
            }

            try
            {
                return QuerySingleString(_db, "SELECT lemma FROM forms WHERE form = $form LIMIT 1", "$form", key);
            }
            catch
            {
                return null;
            }
        }
    }

    /// <summary>
    /// 词库统一小写 + NFC 归一化入口，保证大写或组合字符输入可一致命中。
    /// </summary>
    private static string NormalizeKey(string? word)
        => (word ?? string.Empty).ToLowerInvariant().Normalize(NormalizationForm.FormC);

    private IReadOnlyList<(string Word, long Rank)>? TryCorePrefixMatches(SqliteConnection db, string prefix)
    {
        if (prefix.Length is not (1 or 2) || prefix.Any(c => c is < 'a' or > 'z')) return null;
        EnsureCorePrefixIndex(db);
        List<(string Word, long Rank)>? bucket = prefix.Length == 1
            ? _corePrefix1.GetValueOrDefault(prefix[0])
            : _corePrefix2.GetValueOrDefault((prefix[0] << 8) | prefix[1]);
        if (bucket is null) return null;
        var filtered = bucket.Where(item => !string.Equals(item.Word, prefix, StringComparison.Ordinal)).Take(8).ToList();
        return filtered.Count >= 8 ? filtered : null;
    }

    private void EnsureCorePrefixIndex(SqliteConnection db)
    {
        if (_corePrefixLoaded) return;
        _corePrefixLoaded = true;
        try
        {
            using var cmd = db.CreateCommand();
            cmd.CommandText = """
                SELECT word, (CASE WHEN frq > 0 THEN frq ELSE 2147483647 END) AS r
                FROM words
                WHERE (frq BETWEEN 1 AND 60000 OR tag <> '')
                  AND NOT EXISTS (SELECT 1 FROM forms WHERE form = words.word)
                ORDER BY r, word
                """;
            using var reader = cmd.ExecuteReader();
            while (reader.Read())
            {
                var w = reader.GetString(0);
                if (w.Length == 0 || w[0] is < 'a' or > 'z') continue;
                var r = reader.GetInt64(1);
                if (!_corePrefix1.TryGetValue(w[0], out var list1))
                    _corePrefix1[w[0]] = list1 = new List<(string, long)>(9);
                if (list1.Count < 9) list1.Add((w, r));

                if (w.Length >= 2 && w[1] is >= 'a' and <= 'z')
                {
                    var key = (w[0] << 8) | w[1];
                    if (!_corePrefix2.TryGetValue(key, out var list2))
                        _corePrefix2[key] = list2 = new List<(string, long)>(9);
                    if (list2.Count < 9) list2.Add((w, r));
                }
            }
        }
        catch (SqliteException)
        {
            // 最小测试夹具可能没有 frq 列；回退到原 SQL 路径即可。
        }
    }

    public IReadOnlyList<string> ReadingHints(string form, string headword)
    {
        lock (_sync)
        {
            if (_db is null || !TableExists(_db, "form_readings")) return [];
            using var cmd = _db.CreateCommand();
            cmd.CommandText = """
                SELECT r.lemma, group_concat(r.kind), coalesce(max(r.short_gloss), w.translation)
                FROM form_readings r JOIN words w ON w.word = r.lemma
                WHERE r.form = $form AND r.lemma <> $head
                GROUP BY r.lemma ORDER BY max(r.short_gloss IS NOT NULL) DESC,
                coalesce(nullif(w.frq, 0), 9999999), r.lemma LIMIT 3
                """;
            cmd.Parameters.AddWithValue("$form", NormalizeKey(form));
            cmd.Parameters.AddWithValue("$head", headword);
            using var reader = cmd.ExecuteReader();
            var hints = new List<string>();
            while (reader.Read())
            {
                var kinds = reader.GetString(1).Split(',');
                if (kinds.Contains("x"))
                {
                    hints.Add($"{reader.GetString(0)} 的独立义项 · {reader.GetString(2)}");
                    continue;
                }
                var type = kinds.Contains("d") && kinds.Contains("p") ? "过去式／过去分词" :
                    kinds.SequenceEqual(["d"]) ? "过去式" : kinds.SequenceEqual(["p"]) ? "过去分词" : "词形";
                hints.Add($"{reader.GetString(0)} 的{type} · {reader.GetString(2)}");
            }
            return hints;
        }
    }

    public IReadOnlyList<Entry> RelatedWords(int partId, string word)
    {
        lock (_sync)
        {
            if (_partsDb is null || _db is null || !TableExists(_partsDb, "part_words")) return [];
            var candidates = new List<string>();
            using (var cmd = _partsDb.CreateCommand())
            {
                cmd.CommandText = "SELECT word FROM part_words WHERE part_id = $part AND word <> $word";
                cmd.Parameters.AddWithValue("$part", partId);
                cmd.Parameters.AddWithValue("$word", word);
                using var reader = cmd.ExecuteReader();
                while (reader.Read()) candidates.Add(reader.GetString(0));
            }
            if (candidates.Count == 0) return [];

            var entries = new List<(long Rank, Entry Entry)>();
            foreach (var batch in candidates.Chunk(500))
            {
                using var wordCmd = _db.CreateCommand();
                var parameters = batch.Select((_, i) => "$p" + i).ToArray();
                wordCmd.CommandText = $"""
                    SELECT word, phonetic, translation, pos, tag,
                           coalesce(nullif(frq, 0), 9223372036854775807) AS rank
                    FROM words WHERE word IN ({string.Join(",", parameters)})
                    ORDER BY rank, word LIMIT 3
                    """;
                for (var i = 0; i < batch.Length; i++)
                    wordCmd.Parameters.AddWithValue(parameters[i], batch[i]);
                using var reader = wordCmd.ExecuteReader();
                while (reader.Read())
                {
                    var rawTags = reader.IsDBNull(4) ? string.Empty : reader.GetString(4);
                    var entry = new Entry
                    {
                        Word = reader.IsDBNull(0) ? string.Empty : reader.GetString(0),
                        Phonetic = reader.IsDBNull(1) ? string.Empty : reader.GetString(1),
                        Translation = reader.IsDBNull(2) ? string.Empty : reader.GetString(2),
                        Pos = reader.IsDBNull(3) ? string.Empty : reader.GetString(3),
                        Tags = rawTags.Split(' ', StringSplitOptions.RemoveEmptyEntries).Select(PrettyTag).ToArray(),
                        Dictionary = "内置词库"
                    };
                    entries.Add((reader.GetInt64(5), entry));
                }
            }
            return entries.OrderBy(item => item.Rank).ThenBy(item => item.Entry.Word, StringComparer.Ordinal)
                .Take(3).Select(item => item.Entry).ToArray();
        }
    }

    public string? FindPhrase(LookupContext context) => FindPhraseMatch(context)?.Display;

    /// <summary>仅接受整段匹配，不会把包含短语的长句截成局部查询。</summary>
    public PhraseMatch? LookupPhrase(string text) => text.Length <= 800
        ? FindPhraseMatch(new LookupContext(text, 0, text.Length)) : null;

    public PhraseMatch? FindPhraseMatch(LookupContext context)
    {
        lock (_sync)
        {
            if (_disposed || _db is null) return null;
            using var cmd = _db.CreateCommand();
            cmd.CommandText = """
                SELECT p.canonical, p.gloss FROM phrase_forms f JOIN phrases p ON p.pattern = f.pattern
                WHERE f.form = $form
                """;
            var key = cmd.Parameters.Add("$form", SqliteType.Text);
            try
            {
                foreach (var (form, start, length) in context.PhraseCandidates())
                {
                    key.Value = form;
                    using var reader = cmd.ExecuteReader();
                    if (!reader.Read()) continue;
                    var match = new LookupContext(context.Sentence, start, length);
                    return new PhraseMatch(match.Selected!, reader.GetString(0), reader.GetString(1), match);
                }
            }
            catch (SqliteException)
            {
                // 旧词库没有短语索引。附加查询失败时保留主词条。
                return null;
            }
            return null;
        }
    }

    private Entry? FindEntry(string word)
    {
        if (_openError is not null) throw _openError;
        if (_db is null) throw new DictionaryException(DictionaryErrorKind.Unavailable, "词库未打开");

        var headword = QuerySingleString(_db, "SELECT lemma FROM forms WHERE form = $form LIMIT 1", "$form", word) ?? word;
        return QueryWord(_db, headword);
    }

    private static Entry? QueryWord(SqliteConnection db, string headword)
    {
        using var cmd = db.CreateCommand();
        cmd.CommandText = "SELECT word, phonetic, translation, pos, tag FROM words WHERE word = $word LIMIT 1";
        cmd.Parameters.AddWithValue("$word", headword);

        using var reader = cmd.ExecuteReader();
        if (!reader.Read()) return null;

        var wordText = reader.IsDBNull(0) ? string.Empty : reader.GetString(0);
        var phonetic = reader.IsDBNull(1) ? string.Empty : reader.GetString(1);
        var translation = reader.IsDBNull(2) ? string.Empty : reader.GetString(2);
        var pos = reader.IsDBNull(3) ? string.Empty : reader.GetString(3);
        var rawTags = reader.IsDBNull(4) ? string.Empty : reader.GetString(4);

        var tags = rawTags
            .Split(' ', StringSplitOptions.RemoveEmptyEntries)
            .Select(PrettyTag)
            .ToArray();

        return new Entry
        {
            Word = wordText,
            Phonetic = phonetic,
            Translation = translation,
            Pos = pos,
            Tags = tags,
            Dictionary = "内置词库"
        };
    }

    private Morphology? ResolveMorphology(string word)
    {
        if (_partsDb is null || _partsError is not null) return null;

        var current = word;
        var visited = new HashSet<string>(StringComparer.Ordinal) { current };
        for (var hop = 0; hop < 4; hop++)
        {
            var exact = QueryMorphologyExact(current);
            if (exact is not null) return exact;

            var lemma = GetLemma(current);
            if (string.IsNullOrEmpty(lemma) || !visited.Add(lemma)) break;
            current = lemma;
        }

        return null;
    }

    private Morphology? QueryMorphologyExact(string word)
    {
        if (_partsDb is null) return null;

        using var cmd = _partsDb.CreateCommand();
        cmd.CommandText = "SELECT segments, origin FROM words WHERE word = $word LIMIT 1";
        cmd.Parameters.AddWithValue("$word", word);

        using var reader = cmd.ExecuteReader();
        if (!reader.Read() || reader.IsDBNull(0)) return null;

        var rawSegments = reader.GetString(0);
        var origin = reader.IsDBNull(1) ? string.Empty : reader.GetString(1);

        if (!EnsurePartsLoaded()) return null;

        var segments = ParseSegments(rawSegments, id => _parts.TryGetValue(id, out var m) ? m : null);
        return segments.Count == 0 ? null : new Morphology(segments, origin);
    }

    private bool EnsurePartsLoaded()
    {
        if (_partsLoaded) return _parts.Count > 0;
        if (_partsDb is null) return false;

        using var cmd = _partsDb.CreateCommand();
        cmd.CommandText = "SELECT id, role, label, zh, en, lemma FROM parts";
        using var reader = cmd.ExecuteReader();

        while (reader.Read())
        {
            var id = reader.GetInt32(0);
            var role = reader.IsDBNull(1) ? string.Empty : reader.GetString(1);
            var label = reader.IsDBNull(2) ? string.Empty : reader.GetString(2);
            var zh = reader.IsDBNull(3) ? string.Empty : reader.GetString(3);
            var en = reader.IsDBNull(4) ? string.Empty : reader.GetString(4);
            var lemma = reader.IsDBNull(5) ? string.Empty : reader.GetString(5);
            _parts[id] = new Morpheme(role, label, zh, en, lemma);
        }

        _partsLoaded = true;
        return _parts.Count > 0;
    }

    private static (SqliteConnection? Connection, DictionaryException? Error) OpenReadOnly(
        string path,
        IEnumerable<string> requiredTables)
    {
        try
        {
            var builder = new SqliteConnectionStringBuilder
            {
                DataSource = path,
                Mode = SqliteOpenMode.ReadOnly,
                Pooling = false
            };
            var conn = new SqliteConnection(builder.ToString());
            conn.Open();

            foreach (var table in requiredTables)
            {
                if (!TableExists(conn, table))
                {
                    conn.Dispose();
                    return (null, new DictionaryException(DictionaryErrorKind.Schema, $"缺少表 {table}"));
                }
            }

            return (conn, null);
        }
        catch (Exception ex)
        {
            return (null, new DictionaryException(DictionaryErrorKind.Unavailable, ex.Message));
        }
    }

    private static bool TableExists(SqliteConnection conn, string tableName)
    {
        using var cmd = conn.CreateCommand();
        cmd.CommandText = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = $name LIMIT 1";
        cmd.Parameters.AddWithValue("$name", tableName);
        return cmd.ExecuteScalar() is not null;
    }

    private static string? QuerySingleString(SqliteConnection conn, string sql, string paramName, string paramValue)
    {
        using var cmd = conn.CreateCommand();
        cmd.CommandText = sql;
        cmd.Parameters.AddWithValue(paramName, paramValue);
        return cmd.ExecuteScalar() as string;
    }

    /// <summary>
    /// 解析 <c>"un:12 believ:34 able:56"</c> 格式的语素编码。
    /// </summary>
    public static IReadOnlyList<Segment> ParseSegments(string raw, Func<int, Morpheme?> resolve)
    {
        var result = new List<Segment>();
        foreach (var piece in raw.Split(' ', StringSplitOptions.RemoveEmptyEntries))
        {
            var colonIndex = piece.IndexOf(':');
            if (colonIndex < 0) continue;

            var spelling = piece[..colonIndex].Trim();
            if (!int.TryParse(piece[(colonIndex + 1)..], out var id)) continue;

            var morpheme = resolve(id);
            if (morpheme is null) continue;

            result.Add(new Segment(
                morpheme.Role,
                string.IsNullOrEmpty(spelling) ? morpheme.Label : spelling,
                morpheme.Zh, id));
        }
        return result;
    }

    /// <summary>
    /// 将考试标签缩写转为中文展示标签。
    /// </summary>
    public static string PrettyTag(string tag) => tag switch
    {
        "zk" => "中考",
        "gk" => "高考",
        "cet4" => "四级",
        "cet6" => "六级",
        "ky" => "考研",
        "toefl" => "托福",
        "ielts" => "雅思",
        "gre" => "GRE",
        _ => tag.ToUpperInvariant()
    };

    public void Dispose()
    {
        // 与后台查询/词素加载共用同一把锁，避免释放期间仍在使用连接。
        lock (_sync)
        {
            _disposed = true;
            _db?.Dispose();
            _partsDb?.Dispose();
        }
    }
}
