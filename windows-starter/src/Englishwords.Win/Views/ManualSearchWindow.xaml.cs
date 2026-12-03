using System.Windows;
using System.Windows.Input;
using Englishwords.Win.Interop;

namespace Englishwords.Win.Views;

internal partial class ManualSearchWindow : Window
{
    private readonly IntPtr _previousWindow;
    private readonly Action<string> _submit;

    public ManualSearchWindow(IntPtr previousWindow, Action<string> submit)
    {
        _previousWindow = previousWindow;
        _submit = submit;
        InitializeComponent();
        WordInput.TextChanged += (_, _) => SearchButton.IsEnabled = !string.IsNullOrWhiteSpace(WordInput.Text);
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
        if (!e.Cancel && IsActive && _previousWindow != IntPtr.Zero)
        {
            NativeMethods.SetForegroundWindow(_previousWindow);
        }
    }

    private void OnKeyDown(object sender, System.Windows.Input.KeyEventArgs e)
    {
        // 输入法处理的按键会以 ImeProcessed 报告，继续交给输入法。
        if (e.Key == Key.Escape)
        {
            e.Handled = true;
            Close();
        }
        else if (e.Key == Key.Enter && WordInput.IsKeyboardFocused)
        {
            e.Handled = true;
            SubmitWord();
        }
    }

    private void SearchButton_Click(object sender, RoutedEventArgs e) => SubmitWord();

    private void SubmitWord()
    {
        var word = WordInput.Text.Trim();
        if (word.Length == 0) return;
        Close();
        _submit(word);
    }
}
