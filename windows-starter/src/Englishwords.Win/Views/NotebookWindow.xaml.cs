using System.Windows;
using System.Windows.Input;
using Englishwords.Core.Notebook;
using Englishwords.Core.Dictionary;
using System.Windows.Documents;
using StackPanel = System.Windows.Controls.StackPanel;
using TextBlock = System.Windows.Controls.TextBlock;
using Button = System.Windows.Controls.Button;
using ListBox = System.Windows.Controls.ListBox;
using ListBoxItem = System.Windows.Controls.ListBoxItem;
using ItemsControl = System.Windows.Controls.ItemsControl;

namespace Englishwords.Win.Views;

public sealed record HistoryRowVm(string Word, string Source, string DateText);
public sealed record FavoriteRowVm(string Word);
public sealed record DailyBarVm(string Label, int Count, double Fraction);

public partial class NotebookWindow : Window
{
    private readonly NotebookStore _store;
    private readonly DictionaryStore? _dictionary;
    private bool _narrowDetailsOpen;
    private string? _detailWord;
    private long _detailRequest;
    private const int HistoryPageSize = 200;
    private long _historyRequest;
    private NotebookLookup? _historyCursor;
    private readonly System.Collections.ObjectModel.ObservableCollection<HistoryRowVm> _history = new();
    private bool IsWide => ActualWidth >= 660;

    public event Action<string>? WordSelected;
    public event Action? NotebookRestored;

    public NotebookWindow(NotebookStore store, DictionaryStore? dictionary)
    {
        _store = store;
        _dictionary = dictionary;
        InitializeComponent();
        HistoryList.ItemsSource = _history;
        Pages.SelectionChanged += DesktopAppearance.PageChanged;
        Pages.SelectionChanged += (_, e) =>
        {
            if (!ReferenceEquals(e.OriginalSource, Pages)) return;
            _narrowDetailsOpen = false;
            _ = ShowSelectionAsync();
        };
        SizeChanged += (_, _) => ApplyNotebookLayout();
        SourceInitialized += (_, _) => (System.Windows.Application.Current as App)?.Appearance?.ApplyTitleBar(this);
        Loaded += async (_, _) => await RefreshAsync();
    }

    public async Task RefreshAsync()
    {
        try
        {
            var favs = await _store.GetFavoritesAsync();
            FavoritesList.ItemsSource = favs.Select(word => new FavoriteRowVm(word)).ToArray();

            await LoadHistoryAsync(append: false);

            var stats = await _store.GetStatsAsync();
            TotalCountText.Text = $"{stats.Total:N0} 次";

            var maxDaily = Math.Max(1, stats.Daily.Max(d => d.Count));
            DailyList.ItemsSource = stats.Daily
                .Select(d => new DailyBarVm(
                    d.Date.ToLocalTime().ToString("MM-dd"),
                    d.Count,
                    (double)d.Count / maxDaily))
                .ToArray();

            FrequentList.ItemsSource = stats.Frequent;
        }
        catch (Exception ex)
        {
            System.Windows.MessageBox.Show(this, $"读取笔记本失败：{ex.Message}", "Englishwords",
                MessageBoxButton.OK, MessageBoxImage.Warning);
        }
    }

    private void BackupMenu_Click(object sender, RoutedEventArgs e)
    {
        BackupButton.ContextMenu.PlacementTarget = BackupButton;
        BackupButton.ContextMenu.Placement = System.Windows.Controls.Primitives.PlacementMode.Bottom;
        BackupButton.ContextMenu.IsOpen = true;
    }

    private async void ExportBackup_Click(object sender, RoutedEventArgs e)
    {
        var dialog = new Microsoft.Win32.SaveFileDialog
        {
            Title = "明文备份收藏、原句、历史和复习进度（不含服务密钥），请选择新文件名",
            FileName = $"Englishwords-{DateTime.Now:yyyyMMdd-HHmmss}.json",
            Filter = "Englishwords 备份 (*.json)|*.json", DefaultExt = ".json"
        };
        if (dialog.ShowDialog(this) != true) return;
        BackupButton.IsEnabled = false;
        try
        {
            await _store.ExportBackupAsync(dialog.FileName);
            if (IsLoaded) System.Windows.MessageBox.Show(this, $"笔记本已备份至 {dialog.FileName}", "备份完成");
        }
        catch (Exception ex)
        {
            if (IsLoaded) System.Windows.MessageBox.Show(this, ex.Message, "备份失败");
        }
        finally { BackupButton.IsEnabled = true; }
    }

    private async void RestoreBackup_Click(object sender, RoutedEventArgs e)
    {
        var dialog = new Microsoft.Win32.OpenFileDialog { Title = "从备份恢复", Filter = "Englishwords 备份 (*.json)|*.json" };
        if (dialog.ShowDialog(this) != true) return;
        IsEnabled = false;
        try
        {
            var backup = await NotebookBackup.ReadAsync(dialog.FileName);
            if (!IsLoaded || System.Windows.MessageBox.Show(this,
                $"{dialog.SafeFileName}\n{backup.Summary}。\n将先自动备份当前数据，再用以上内容替换全部笔记本记录。",
                "替换当前笔记本？", MessageBoxButton.YesNo, MessageBoxImage.Warning, MessageBoxResult.No) != MessageBoxResult.Yes)
                return;
            var rollback = await _store.RestoreBackupAsync(backup);
            NotebookRestored?.Invoke();
            if (!IsLoaded) return;
            HistorySearch.Clear();
            FavoritesList.SelectedIndex = HistoryList.SelectedIndex = -1;
            ReviewContent.Children.Clear();
            await RefreshAsync();
            if (IsLoaded) System.Windows.MessageBox.Show(this,
                $"已恢复{backup.Summary}。" + (rollback is null ? "" : $"\n原数据备份在 {rollback}"), "恢复完成");
        }
        catch (Exception ex)
        {
            if (IsLoaded) System.Windows.MessageBox.Show(this, ex.Message, "恢复失败");
        }
        finally { IsEnabled = true; }
    }

    private async void ExportFavorites_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button button) return;
        button.IsEnabled = false;
        try
        {
            var book = new FavoriteWordbook(await _store.GetFavoritesAsync());
            if (!IsLoaded) return;
            if (book.Words.Count == 0)
            {
                System.Windows.MessageBox.Show(this, "收藏中没有可导出的英文单词。", "导出收藏");
                return;
            }
            var dialog = new Microsoft.Win32.SaveFileDialog
            {
                Title = $"导出 {book.Words.Count} 个单词",
                FileName = "Englishwords-收藏.txt",
                Filter = "文本文件 (*.txt)|*.txt",
                DefaultExt = ".txt"
            };
            if (dialog.ShowDialog(this) != true) return;
            await book.WriteAsync(dialog.FileName);
            if (IsLoaded)
                System.Windows.MessageBox.Show(this,
                    $"已导出 {book.Words.Count} 个单词。可在不背单词官网的「自制词书」中上传 {dialog.SafeFileName}。", "导出收藏");
        }
        catch (Exception ex)
        {
            if (IsLoaded)
                System.Windows.MessageBox.Show(this, ex.Message, "导出收藏失败", MessageBoxButton.OK, MessageBoxImage.Warning);
        }
        finally { button.IsEnabled = true; }
    }

    private async void HistorySearch_Changed(object sender, System.Windows.Controls.TextChangedEventArgs e)
    {
        if (IsLoaded) await LoadHistoryAsync(append: false);
    }

    private async void MoreHistory_Click(object sender, RoutedEventArgs e)
    {
        await LoadHistoryAsync(append: true);
    }

    private async Task LoadHistoryAsync(bool append)
    {
        var request = ++_historyRequest;
        MoreHistory.IsEnabled = false;
        var query = HistorySearch.Text.Trim();
        if (!append)
        {
            _historyCursor = null;
            _history.Clear();
            HistoryEmpty.Text = "正在读取历史";
        }
        try
        {
            var rows = await _store.GetHistoryAsync(HistoryPageSize + 1, search: query, before: _historyCursor);
            if (request != _historyRequest) return;
            foreach (var row in rows.Take(HistoryPageSize))
            {
                _history.Add(new HistoryRowVm(row.Word, row.Source, row.Date.ToLocalTime().ToString("MM-dd HH:mm")));
                _historyCursor = row;
            }
            MoreHistory.Visibility = rows.Count > HistoryPageSize ? Visibility.Visible : Visibility.Collapsed;
            HistoryEmpty.Text = query.Length == 0 ? "还没有查词记录" : "找不到匹配的历史记录";
        }
        catch (Exception ex)
        {
            if (request != _historyRequest) return;
            HistoryEmpty.Text = "读取历史失败";
            MoreHistory.Visibility = Visibility.Visible;
            System.Windows.MessageBox.Show(this, ex.Message, "读取查词历史失败");
        }
        finally
        {
            if (request == _historyRequest) MoreHistory.IsEnabled = true;
        }
    }

    private async void LookupList_KeyDown(object sender, System.Windows.Input.KeyEventArgs e)
    {
        if (e.Key != Key.Enter || SelectedWord() is null) return;
        e.Handled = true;
        await OpenDetailsAsync();
    }

    private async void LookupList_MouseUp(object sender, MouseButtonEventArgs e)
    {
        if (sender is ListBox list && e.OriginalSource is DependencyObject clicked &&
            ItemsControl.ContainerFromElement(list, clicked) is ListBoxItem)
            await OpenDetailsAsync();
    }

    private async void LookupList_SelectionChanged(object sender, System.Windows.Controls.SelectionChangedEventArgs e)
    {
        if (!IsLoaded) return;
        await ShowSelectionAsync();
    }

    private string? SelectedWord() => Pages.SelectedIndex switch
    {
        0 => (FavoritesList.SelectedItem as FavoriteRowVm)?.Word,
        1 => (HistoryList.SelectedItem as HistoryRowVm)?.Word,
        _ => null
    };

    private async Task OpenDetailsAsync()
    {
        if (SelectedWord() is null) return;
        _narrowDetailsOpen = !IsWide;
        await ShowSelectionAsync();
        if (_narrowDetailsOpen) BackToListButton.Focus();
    }

    private async Task ShowSelectionAsync(bool retry = false)
    {
        var word = SelectedWord();
        if (!retry && _detailWord == word)
        {
            ApplyNotebookLayout();
            return;
        }

        _detailWord = word;
        var request = ++_detailRequest;
        ApplyNotebookLayout();
        if (word is null) return;

        NotebookDetailTitle.Text = word;
        NotebookDetailPhonetic.Text = string.Empty;
        NotebookDetailPhonetic.Visibility = Visibility.Collapsed;
        NotebookDetailBody.Children.Clear();
        try
        {
            var result = _dictionary is null ? null : await _dictionary.LookupAsync(word, retryOpening: retry);
            var entry = result?.Entry;
            var gloss = word.Contains(' ') ? _dictionary?.LookupPhrase(word)?.Gloss : null;
            var meaning = gloss ?? entry?.Translation;
            var examples = await _store.GetExamplesAsync(word);
            if (request != _detailRequest) return;

            if (!string.IsNullOrWhiteSpace(entry?.Phonetic))
            {
                NotebookDetailPhonetic.Text = entry.Phonetic;
                NotebookDetailPhonetic.Visibility = Visibility.Visible;
            }
            if (!string.IsNullOrWhiteSpace(meaning))
                NotebookDetailBody.Children.Add(new TextBlock
                {
                    Text = meaning, TextWrapping = TextWrapping.Wrap, FontSize = 15
                });
            else
                AddDetailRetry(result is null || result.Error is not null ? "暂时无法读取词库" : "内置词库暂无这个词的释义");
            foreach (var example in examples)
                NotebookDetailBody.Children.Add(ExampleText(example));
        }
        catch (Exception ex)
        {
            if (request != _detailRequest) return;
            Interop.FileLog.Write($"读取单词详情失败：{ex.Message}");
            AddDetailRetry("暂时无法读取详情");
        }
    }

    private void AddDetailRetry(string message)
    {
        NotebookDetailBody.Children.Add(new TextBlock { Text = message, FontSize = 13, TextWrapping = TextWrapping.Wrap });
        var retry = new Button { Content = "重试", HorizontalAlignment = System.Windows.HorizontalAlignment.Left };
        retry.Click += async (_, _) => await ShowSelectionAsync(retry: true);
        NotebookDetailBody.Children.Add(retry);
    }

    private void ApplyNotebookLayout()
    {
        var hasDetails = _detailWord is not null && (IsWide || _narrowDetailsOpen);
        var before = NotebookDetails.Visibility;
        NotebookDetails.Visibility = hasDetails ? Visibility.Visible : Visibility.Collapsed;
        Pages.Visibility = hasDetails && !IsWide ? Visibility.Collapsed : Visibility.Visible;
        BackToListButton.Visibility = IsWide ? Visibility.Collapsed : Visibility.Visible;
        NotebookListColumn.Width = hasDetails && !IsWide ? new GridLength(0) : new GridLength(1, GridUnitType.Star);
        NotebookDetailsColumn.Width = hasDetails ? new GridLength(1, GridUnitType.Star) : new GridLength(0);
        NotebookDetails.Margin = IsWide ? new Thickness(16, 0, 0, 0) : new Thickness(0);
        if (hasDetails && before != Visibility.Visible) DesktopAppearance.Reveal(NotebookDetails);
    }

    private void BackToList_Click(object sender, RoutedEventArgs e)
    {
        _narrowDetailsOpen = false;
        ApplyNotebookLayout();
        var list = Pages.SelectedIndex == 0 ? FavoritesList : HistoryList;
        if (list.ItemContainerGenerator.ContainerFromItem(list.SelectedItem) is ListBoxItem item)
            item.Focus();
        else
            list.Focus();
    }

    private void OpenDetailLookup_Click(object sender, RoutedEventArgs e)
    {
        if (_detailWord is { } word) WordSelected?.Invoke(word);
    }

    private static TextBlock ExampleText(FavoriteExample example)
    {
        var text = new TextBlock { FontSize = 13, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 4, 0, 0) };
        text.Inlines.Add(new Run(example.Meaning));
        text.Inlines.Add(new LineBreak());
        var context = example.Context;
        if (context.Selected is { } selected)
        {
            text.Inlines.Add(new Run(context.Sentence[..context.Start]));
            text.Inlines.Add(new Bold(new Run(selected)));
            text.Inlines.Add(new Run(context.Sentence[(context.Start + context.Length)..]));
        }
        else text.Inlines.Add(new Run(context.Sentence));
        return text;
    }

    private async void Review_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button start) return;
        start.IsEnabled = BackupButton.IsEnabled = false;
        try
        {
            var words = await _store.GetReviewWordsAsync(limit: int.MaxValue);
            var cards = 0;
            if (!IsLoaded) return;
            ReviewContent.Children.Clear();
            foreach (var word in words)
            {
                if (cards == 3) break;
                var examples = await _store.GetExamplesAsync(word);
                var example = examples.FirstOrDefault();
                var lookup = example is null && _dictionary is not null ? await _dictionary.LookupAsync(word) : null;
                if (lookup?.Error is { } error) throw error;
                var phrase = example is null && word.Contains(' ') ? _dictionary?.LookupPhrase(word) : null;
                var card = ReviewCard.Create(word, example, phrase?.Gloss ?? lookup?.Entry?.Translation);
                if (card is null) continue;
                if (!IsLoaded) return;
                ReviewContent.Children.Add(new TextBlock
                {
                    Text = card.Prompt, TextWrapping = TextWrapping.Wrap,
                    Margin = new Thickness(0, 8, 0, 0)
                });
                var answer = new Button
                {
                    Content = "显示答案", HorizontalAlignment = System.Windows.HorizontalAlignment.Left,
                    Margin = new Thickness(0, 8, 0, 12)
                };
                // 长释义换行显示，给下一题留出阅读空间。
                var revealed = new TextBlock { TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed, FontSize = 15 };
                var feedback = new System.Windows.Controls.WrapPanel { Visibility = Visibility.Collapsed };
                var progress = new TextBlock { TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 6, 0, 12) };
                void AddChoice(string label, ReviewAction action)
                {
                    var choice = new Button { Content = label, Margin = new Thickness(0, 6, 6, 0) };
                    choice.Click += async (_, _) =>
                    {
                        feedback.IsEnabled = false;
                        try
                        {
                            var due = await _store.ReviewAsync(word, action);
                            progress.Text = due is null ? "已掌握，暂停复习" : $"下次复习 {due.Value.ToLocalTime():g}";
                            feedback.Visibility = Visibility.Collapsed;
                        }
                        catch (Exception ex)
                        {
                            feedback.IsEnabled = true;
                            progress.Text = $"复习进度保存失败，请重试。{ex.Message}";
                        }
                    };
                    feedback.Children.Add(choice);
                }
                AddChoice("认识", ReviewAction.Known);
                AddChoice("模糊", ReviewAction.Fuzzy);
                AddChoice("忘记", ReviewAction.Forgotten);
                AddChoice("已掌握", ReviewAction.Mastered);
                answer.Click += (_, _) =>
                {
                    revealed.Text = card.Answer;
                    revealed.Visibility = Visibility.Visible;
                    answer.Visibility = Visibility.Collapsed;
                    feedback.Visibility = Visibility.Visible;
                };
                ReviewContent.Children.Add(answer);
                ReviewContent.Children.Add(revealed);
                ReviewContent.Children.Add(feedback);
                ReviewContent.Children.Add(progress);
                cards++;
            }
            if (ReviewContent.Children.Count == 0)
                ReviewContent.Children.Add(new TextBlock
                {
                    Text = "优先复习已到期的重点词和其他到期词，再补充近七天跨日主动查询、有释义或例句的词。", TextWrapping = TextWrapping.Wrap
                });
            NotebookWorkspace.Visibility = Visibility.Collapsed;
            ReviewSurface.Visibility = Visibility.Visible;
            ReviewButton.Visibility = BackupButton.Visibility = Visibility.Collapsed;
            DesktopAppearance.Reveal(ReviewSurface);
            ReviewBackButton.Focus();
        }
        catch (Exception ex)
        {
            System.Windows.MessageBox.Show(this, ex.Message, "读取复习词失败");
        }
        finally { start.IsEnabled = BackupButton.IsEnabled = true; }
    }

    private void CloseReview_Click(object sender, RoutedEventArgs e)
    {
        ReviewSurface.Visibility = Visibility.Collapsed;
        NotebookWorkspace.Visibility = Visibility.Visible;
        ReviewButton.Visibility = BackupButton.Visibility = Visibility.Visible;
        DesktopAppearance.Reveal(NotebookWorkspace);
        ReviewButton.Focus();
    }
}
