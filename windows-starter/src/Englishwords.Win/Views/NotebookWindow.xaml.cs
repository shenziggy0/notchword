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
    private bool IsWide => ActualWidth >= 660;

    public event Action<string>? WordSelected;

    public NotebookWindow(NotebookStore store, DictionaryStore? dictionary)
    {
        _store = store;
        _dictionary = dictionary;
        InitializeComponent();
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

            var history = await _store.GetHistoryAsync(200);
            HistoryList.ItemsSource = history
                .Select(h => new HistoryRowVm(h.Word, h.Source, h.Date.ToLocalTime().ToString("MM-dd HH:mm")))
                .ToArray();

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

    private async Task ShowSelectionAsync()
    {
        var word = SelectedWord();
        if (_detailWord == word)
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
            var entry = _dictionary is null ? null : (await _dictionary.LookupAsync(word)).Entry;
            var examples = await _store.GetExamplesAsync(word);
            if (request != _detailRequest) return;

            if (!string.IsNullOrWhiteSpace(entry?.Phonetic))
            {
                NotebookDetailPhonetic.Text = entry.Phonetic;
                NotebookDetailPhonetic.Visibility = Visibility.Visible;
            }
            if (!string.IsNullOrWhiteSpace(entry?.Translation))
                NotebookDetailBody.Children.Add(new TextBlock
                {
                    Text = entry.Translation, TextWrapping = TextWrapping.Wrap, FontSize = 15
                });
            foreach (var example in examples)
                NotebookDetailBody.Children.Add(ExampleText(example));
        }
        catch (Exception ex)
        {
            if (request != _detailRequest) return;
            Interop.FileLog.Write($"读取单词详情失败：{ex.Message}");
            NotebookDetailBody.Children.Add(new TextBlock { Text = "暂时无法读取详情", FontSize = 13 });
        }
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
        start.IsEnabled = false;
        try
        {
            var words = await _store.GetReviewWordsAsync();
            if (!IsLoaded) return;
            ReviewContent.Children.Clear();
            if (words.Count == 0)
                ReviewContent.Children.Add(new TextBlock
                {
                    Text = "最近七天在不同日期主动查过的词会出现在这里。", TextWrapping = TextWrapping.Wrap
                });
            foreach (var word in words)
            {
                var examples = await _store.GetExamplesAsync(word);
                var example = examples.FirstOrDefault();
                var meaning = example?.Meaning ?? _dictionary?.Lookup(word).Entry?.Translation;
                if (!IsLoaded) return;
                ReviewContent.Children.Add(new TextBlock
                {
                    Text = example?.Prompt ?? meaning ?? word, TextWrapping = TextWrapping.Wrap,
                    Margin = new Thickness(0, 8, 0, 0)
                });
                var answer = new Button
                {
                    Content = "显示答案", HorizontalAlignment = System.Windows.HorizontalAlignment.Left,
                    Margin = new Thickness(0, 8, 0, 12)
                };
                // 长释义换行显示，给下一题留出阅读空间。
                var revealed = new TextBlock { TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed, FontSize = 15 };
                answer.Click += (_, _) =>
                {
                    revealed.Text = example is null ? word : $"{word} · {meaning}";
                    revealed.Visibility = Visibility.Visible;
                    answer.IsEnabled = false;
                };
                ReviewContent.Children.Add(answer);
                ReviewContent.Children.Add(revealed);
            }
            NotebookWorkspace.Visibility = Visibility.Collapsed;
            ReviewSurface.Visibility = Visibility.Visible;
            ReviewButton.Visibility = Visibility.Collapsed;
            DesktopAppearance.Reveal(ReviewSurface);
            ReviewBackButton.Focus();
        }
        catch (Exception ex)
        {
            System.Windows.MessageBox.Show(this, ex.Message, "读取复习词失败");
        }
        finally { start.IsEnabled = true; }
    }

    private void CloseReview_Click(object sender, RoutedEventArgs e)
    {
        ReviewSurface.Visibility = Visibility.Collapsed;
        NotebookWorkspace.Visibility = Visibility.Visible;
        ReviewButton.Visibility = Visibility.Visible;
        DesktopAppearance.Reveal(NotebookWorkspace);
        ReviewButton.Focus();
    }
}
