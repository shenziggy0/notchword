using System.Text.RegularExpressions;

namespace Englishwords.Core.Notebook;

public sealed partial class FavoriteWordbook
{
    // 整行匹配，避免将旧数据中的多行文本拆成额外的单词。
    [GeneratedRegex(@"^[A-Za-zÀ-ÖØ-öø-ž]+(?:['-][A-Za-zÀ-ÖØ-öø-ž]+)*$", RegexOptions.CultureInvariant)]
    private static partial Regex WordPattern();

    public IReadOnlyList<string> Words { get; }

    public FavoriteWordbook(IEnumerable<string> favorites)
    {
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        Words = favorites.Select(raw => raw.Trim().Normalize().Replace('’', '\''))
            .Where(word => WordPattern().IsMatch(word) && seen.Add(word))
            .ToArray();
    }

    public async Task WriteAsync(string path)
    {
        if (Words.Count == 0) throw new InvalidOperationException("收藏中没有可导出的英文单词。");
        if (!string.Equals(Path.GetExtension(path), ".txt", StringComparison.OrdinalIgnoreCase))
            throw new ArgumentException("请使用 .txt 文件扩展名。");

        // 同目录写完再替换，避免保存中断时清空原文件。
        var temp = Path.Combine(Path.GetDirectoryName(path) ?? "", Path.GetRandomFileName());
        try
        {
            await File.WriteAllTextAsync(temp, string.Join("\n", Words)).ConfigureAwait(false);
            File.Move(temp, path, overwrite: true);
        }
        finally
        {
            File.Delete(temp);
        }
    }
}
