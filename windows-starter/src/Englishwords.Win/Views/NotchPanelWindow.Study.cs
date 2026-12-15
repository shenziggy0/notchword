using System.Windows;
using Englishwords.Core.Lookup;
using Englishwords.Core.Notebook;
using Englishwords.Core.Translate;

namespace Englishwords.Win.Views;

public partial class NotchPanelWindow
{
    internal NotebookStore? Notebook { get; init; }
    internal TranslationCoordinator? Translator { get; init; }
    internal Action? OpenSettings { get; init; }
    private CancellationTokenSource? _explanation;
    internal bool IsExplaining => _explanation != null;

    private void ShowStudy(LookupState state, LookupReminder? reminder, string? savedSentence, bool phraseSaved)
    {
        PhraseBox.Visibility = StudyBox.Visibility = ExplanationBox.Visibility = Visibility.Collapsed;
        ExplainButton.Content = "AI 讲解";
        ExplainButton.IsEnabled = true;
        SendActions.Visibility = Visibility.Visible;
        if (state is LookupState.Loading || state.Request.Trigger == LookupTrigger.Example ||
            TextFilter.Classify(state.Request.Text) is TextClassification.Rejected) return;

        StudyBox.Visibility = Visibility.Visible;
        var result = (state as LookupState.Result)?.Value;
        if (result?.PhraseMatch is { } phrase)
        {
            if (result.Phrase != null)
            {
                PhraseBox.Visibility = Visibility.Visible;
                PhraseText.Text = phrase.Text;
                PhraseMeaning.Text = phrase.Text.Equals(phrase.Canonical, StringComparison.OrdinalIgnoreCase)
                    ? phrase.Gloss : $"原形 {phrase.Canonical} · {phrase.Gloss}";
                PhraseSaveButton.Content = phraseSaved ? "短语已收藏" : "收藏短语";
                PhraseSaveButton.IsEnabled = !phraseSaved && SaveFavoriteAsync != null;
            }
            else if (!phrase.Text.Equals(phrase.Canonical, StringComparison.OrdinalIgnoreCase))
                BodyText.Text = $"原形 {phrase.Canonical}\n{result.Body}";
        }

        ReminderText.Text = reminder?.LastDate is { } last
            ? $"第 {reminder.Count + 1} 次查询 · 上次 {last.LocalDateTime:yyyy-MM-dd HH:mm}" : "";
        ReminderText.Visibility = ReminderText.Text.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        SavedSentence.Text = savedSentence == null ? "" : $"收藏过的原句  {savedSentence}";
        SavedSentence.Visibility = savedSentence == null ? Visibility.Collapsed : Visibility.Visible;
        MasteredButton.Visibility = FocusButton.Visibility = reminder == null ? Visibility.Collapsed : Visibility.Visible;
        SetProgress(reminder?.Mastered == true, reminder?.Focused == true);
        PassageText.Text = state.Request.Context is { Selected: not null } context ? context.Sentence : state.Request.Text;
        ExplanationText.Text = "将以上内容发送至设置中的翻译服务，可能产生费用。";
    }

    private void SetProgress(bool mastered, bool focused)
    {
        MasteredButton.Content = mastered ? "已掌握" : "标为已掌握";
        MasteredButton.IsEnabled = !mastered;
        FocusButton.Content = focused ? "已加入重点" : "加入重点复习";
        FocusButton.IsEnabled = !focused;
    }

    private async void Mastered_Click(object sender, RoutedEventArgs e) => await MarkAsync(ReviewAction.Mastered);
    private async void Focus_Click(object sender, RoutedEventArgs e) => await MarkAsync(ReviewAction.Focus);

    private async Task MarkAsync(ReviewAction action)
    {
        if (Notebook == null || _currentState is not LookupState.Result { Value.NotebookWord: { } word } state) return;
        var mastered = !MasteredButton.IsEnabled;
        var focused = !FocusButton.IsEnabled;
        MasteredButton.IsEnabled = FocusButton.IsEnabled = false;
        try
        {
            await Notebook.ReviewAsync(word, action);
            if (ReferenceEquals(state, _currentState)) SetProgress(action == ReviewAction.Mastered, action == ReviewAction.Focus);
        }
        catch
        {
            if (!ReferenceEquals(state, _currentState)) return;
            SetProgress(mastered, focused);
            NoteText.Text = "未能保存复习进度，请重试。";
            NoteText.Visibility = Visibility.Visible;
        }
    }

    private void PhraseSpeak_Click(object sender, RoutedEventArgs e) =>
        PlayOrStop((_currentState as LookupState.Result)?.Value.PhraseMatch?.Text);

    private async void PhraseSave_Click(object sender, RoutedEventArgs e)
    {
        if (_currentState is not LookupState.Result { Value.PhraseMatch: { } phrase } state ||
            SaveFavoriteAsync is not { } save) return;
        PhraseSaveButton.IsEnabled = false;
        try
        {
            await save(phrase.Canonical, true);
            if (ReferenceEquals(state, _currentState)) PhraseSaveButton.Content = "短语已收藏";
        }
        catch
        {
            if (!ReferenceEquals(state, _currentState)) return;
            PhraseSaveButton.Content = "重试收藏";
            PhraseSaveButton.IsEnabled = true;
        }
    }

    private void Explain_Click(object sender, RoutedEventArgs e)
    {
        var preview = ExplanationBox.Visibility != Visibility.Visible;
        ExplanationBox.Visibility = preview ? Visibility.Visible : Visibility.Collapsed;
        ExplainButton.Content = preview ? "收起讲解" : "AI 讲解";
        if (preview) ExplanationBox.BringIntoView();
    }

    private void Settings_Click(object sender, RoutedEventArgs e)
    {
        HidePanel(cancelActive: true);
        OpenSettings?.Invoke();
    }

    private void CancelExplanation()
    {
        _explanation?.Cancel();
        _explanation = null;
    }

    private async void Send_Click(object sender, RoutedEventArgs e)
    {
        if (Translator == null || _currentState is not { } state || IsExplaining) return;
        using var token = new CancellationTokenSource();
        _explanation = token;
        _autoHideTimer.Stop();
        ExplainButton.IsEnabled = false;
        SendActions.Visibility = Visibility.Collapsed;
        ExplanationText.Text = "正在讲解…";
        var target = (state as LookupState.Result)?.Value.PhraseMatch?.Text ?? state.Request.Context?.Selected ??
            (TextFilter.Classify(state.Request.Text) is TextClassification.Word ? state.Request.Text : "");
        try
        {
            var result = await Translator.ExplainAsync(PassageText.Text, target, token.Token);
            if (!token.IsCancellationRequested) ExplanationText.Text = result.Text;
        }
        catch (Exception ex)
        {
            if (token.IsCancellationRequested) return;
            ExplanationText.Text = $"{ex.Message}\n重新发送可能产生费用。";
            SendActions.Visibility = Visibility.Visible;
        }
        finally
        {
            if (ReferenceEquals(_explanation, token))
            {
                _explanation = null;
                ExplainButton.IsEnabled = true;
                RestartHideTimerIfEligible();
            }
        }
    }
}
