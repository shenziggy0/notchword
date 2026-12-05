using System.Windows;
using System.Windows.Automation;
using System.Windows.Automation.Peers;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Threading;
using Englishwords.Core.Dictionary;
using Englishwords.Win.Interop;

namespace Englishwords.Win.Views;

internal partial class ManualSearchWindow : Window
{
    private sealed record CandidateRow(EnglishWordMatch Match, int PrefixLength)
    {
        public string Prefix => Match.Word[..PrefixLength];
        public string Suffix => Match.Word[PrefixLength..];
        public string Summary => Match.Summary;
        public string AccessibleName => $"{Match.Word}，{Summary}";
    }

    private readonly IntPtr _previousWindow;
    private readonly Func<bool> _builtinEnabled;
    private readonly Func<string, CancellationToken, Task<IReadOnlyList<EnglishWordMatch>>> _search;
    private readonly Action<string> _submit;
    private CancellationTokenSource? _pendingSearch;
    private bool _composing;
    private bool _revealed;

    public ManualSearchWindow(
        IntPtr previousWindow,
        Func<bool> builtinEnabled,
        Func<string, CancellationToken, Task<IReadOnlyList<EnglishWordMatch>>> search,
        Action<string> submit)
    {
        _previousWindow = previousWindow;
        _builtinEnabled = builtinEnabled;
        _search = search;
        _submit = submit;
        InitializeComponent();
        WordInput.TextChanged += OnInputChanged;
        TextCompositionManager.AddPreviewTextInputStartHandler(WordInput, (_, _) => BeginComposition());
        TextCompositionManager.AddPreviewTextInputUpdateHandler(WordInput, (_, _) => BeginComposition());
        TextCompositionManager.AddPreviewTextInputHandler(WordInput, (_, _) => FinishComposition());
        Activated += (_, _) =>
        {
            if (!_builtinEnabled()) ClearCandidates();
        };
        SourceInitialized += (_, _) => (System.Windows.Application.Current as App)?.Appearance?.ApplyTitleBar(this);
    }

    public void FocusInput()
    {
        Activate();
        WordInput.Focus();
        WordInput.SelectAll();
    }

    protected override void OnClosing(System.ComponentModel.CancelEventArgs e)
    {
        base.OnClosing(e);
        if (e.Cancel) return;
        _pendingSearch?.Cancel();
        if (IsActive && _previousWindow != IntPtr.Zero)
            NativeMethods.SetForegroundWindow(_previousWindow);
    }

    private void BeginComposition()
    {
        _composing = true;
        _pendingSearch?.Cancel();
        ClearCandidates();
    }

    private void FinishComposition()
    {
        if (!_composing) return;
        _composing = false;
        _ = RefreshCandidatesAsync();
    }

    private void OnInputChanged(object sender, TextChangedEventArgs e)
    {
        SearchButton.IsEnabled = !string.IsNullOrWhiteSpace(WordInput.Text);
        _ = RefreshCandidatesAsync();
    }

    private async Task RefreshCandidatesAsync()
    {
        _pendingSearch?.Cancel();
        ClearCandidates();
        if (_composing || !_builtinEnabled()) return;
        var input = WordInput.Text.Trim();
        if (input.Length is < 1 or > 32 || !input.All(char.IsAsciiLetter)) return;

        using var request = new CancellationTokenSource();
        _pendingSearch = request;
        try
        {
            await Task.Delay(110, request.Token);
            var matches = await _search(input, request.Token);
            if (request.IsCancellationRequested || !_builtinEnabled()) return;

            var rows = matches.Select(match => new CandidateRow(match,
                match.Word.StartsWith(input, StringComparison.OrdinalIgnoreCase) ? input.Length : 0)).ToArray();
            CandidateList.ItemsSource = rows;
            if (rows.Length == 0) return;

            CandidateSurface.Visibility = Visibility.Visible;
            ShowStatus("回车查原文，按 ↓ 选择候选词",
                $"有 {rows.Length} 个候选词。按回车查询原文，或按下键选择候选词。", announce: !_revealed);
            if (!_revealed)
                _ = Dispatcher.BeginInvoke(DispatcherPriority.Loaded, () => RevealCandidates(rows));
        }
        catch (OperationCanceledException) when (request.IsCancellationRequested) { }
        catch (DictionaryException ex)
        {
            if (request.IsCancellationRequested) return;
            FileLog.Write(ex.Message);
            ShowStatus("候选暂不可用，仍可按回车查原文");
        }
        finally
        {
            if (ReferenceEquals(request, _pendingSearch)) _pendingSearch = null;
        }
    }

    private void RevealCandidates(CandidateRow[] rows)
    {
        if (!IsVisible || !ReferenceEquals(CandidateList.ItemsSource, rows)) return;
        for (var index = 0; index < rows.Length; index++)
        {
            if (CandidateList.ItemContainerGenerator.ContainerFromIndex(index) is UIElement row)
                DesktopAppearance.Reveal(row, index * 34);
        }
        _revealed = true;
    }

    private void ShowStatus(string message, string? accessibleMessage = null, bool announce = true)
    {
        SearchStatus.Text = message;
        SearchStatus.Visibility = Visibility.Visible;
        AutomationProperties.SetName(SearchStatus, accessibleMessage ?? message);
        if (announce && AutomationPeer.ListenerExists(AutomationEvents.LiveRegionChanged))
            UIElementAutomationPeer.CreatePeerForElement(SearchStatus)?.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
    }

    private void ClearCandidates()
    {
        CandidateList.ItemsSource = null;
        CandidateSurface.Visibility = Visibility.Collapsed;
        SearchStatus.Visibility = Visibility.Collapsed;
    }

    private void OnKeyDown(object sender, System.Windows.Input.KeyEventArgs e)
    {
        if (_composing || e.Key == Key.ImeProcessed) return;
        if (e.Key == Key.Escape)
        {
            e.Handled = true;
            Close();
        }
        else if (e.Key == Key.Enter && WordInput.IsKeyboardFocused)
        {
            e.Handled = true;
            var selected = _builtinEnabled() ? CandidateList.SelectedItem as CandidateRow : null;
            SubmitWord(selected?.Match.Word ?? WordInput.Text);
        }
        else if (e.Key is Key.Down or Key.Up && WordInput.IsKeyboardFocused && CandidateList.HasItems)
        {
            e.Handled = true;
            CandidateList.SelectedIndex = Math.Clamp(
                CandidateList.SelectedIndex + (e.Key == Key.Down ? 1 : -1), -1, CandidateList.Items.Count - 1);
            if (CandidateList.SelectedItem is CandidateRow chosen)
            {
                CandidateList.ScrollIntoView(chosen);
                ShowStatus($"回车查询 {chosen.Match.Word}", $"已选 {chosen.AccessibleName}。按回车查询。");
            }
            else
            {
                ShowStatus("回车查原文，按 ↓ 选择候选词");
            }
        }
    }

    private void Candidate_Click(object sender, MouseButtonEventArgs e)
    {
        if (e.OriginalSource is not DependencyObject target || !_builtinEnabled()) return;
        if (ItemsControl.ContainerFromElement(CandidateList, target) is not ListBoxItem { Content: CandidateRow row }) return;
        e.Handled = true;
        SubmitWord(row.Match.Word);
    }

    private void SearchButton_Click(object sender, RoutedEventArgs e)
    {
        if (!_composing) SubmitWord(WordInput.Text);
    }

    private void SubmitWord(string input)
    {
        var word = input.Trim();
        if (word.Length == 0) return;
        Close();
        _submit(word);
    }
}
