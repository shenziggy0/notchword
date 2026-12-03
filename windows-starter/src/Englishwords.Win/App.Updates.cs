using System.Diagnostics;
using System.Reflection;
using System.Windows;
using System.Windows.Forms;
using Englishwords.Core.Updates;
using Englishwords.Win.Interop;

namespace Englishwords.Win;

public partial class App
{
    private readonly CancellationTokenSource _updateLifetime = new();
    private ToolStripItem? _updateMenuItem;
    private bool _checkingForUpdates;
    private bool _showUpdateResult;
    private WindowsRelease? _availableUpdate;

    private void AddUpdateMenu(ContextMenuStrip menu)
    {
        _updateMenuItem = menu.Items.Add("检查更新…", null,
            (_, _) => Dispatcher.InvokeAsync(() => CheckUpdatesAsync(manual: true)));
        _ = ScheduleUpdateChecksAsync(_updateLifetime.Token);
    }

    private async Task ScheduleUpdateChecksAsync(CancellationToken token)
    {
        try
        {
            while (!token.IsCancellationRequested)
            {
                await CheckUpdatesAsync(manual: false);
                await Task.Delay(TimeSpan.FromDays(1), token);
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
    }

    private async Task CheckUpdatesAsync(bool manual)
    {
        _showUpdateResult |= manual;
        if (_checkingForUpdates || _updateMenuItem is null) return;
        _checkingForUpdates = true;
        _updateMenuItem.Text = "正在检查更新…";
        var token = _updateLifetime.Token;
        try
        {
            // 打包脚本通过 -p:Version 写入产品版本；AssemblyVersion 是固定的兼容版本。
            var text = typeof(App).Assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()
                ?.InformationalVersion.Split('+')[0];
            if (!Version.TryParse(text, out var current))
            {
                if (_showUpdateResult) ShowUpdateMessage("当前构建缺少有效版本号。", "无法检查更新");
                return;
            }
            var latest = await WindowsRelease.LatestAsync(token);
            if (token.IsCancellationRequested) return;
            _availableUpdate = latest.PackageVersion > current ? latest : null;
            if (!_showUpdateResult) return;
            if (_availableUpdate is null)
            {
                ShowUpdateMessage($"当前 Windows 版本为 {current}。", "已是最新版本");
                return;
            }

            var answer = System.Windows.MessageBox.Show($"当前版本为 {current}。是否前往发布页下载安装包？",
                $"发现新版本 {latest.Tag[1..]}", MessageBoxButton.YesNo, MessageBoxImage.Information);
            if (answer == MessageBoxResult.Yes)
            {
                try
                {
                    Process.Start(new ProcessStartInfo($"https://github.com/shenziggy0/notchword/releases/tag/{latest.Tag}")
                        { UseShellExecute = true });
                }
                catch (System.ComponentModel.Win32Exception)
                {
                    ShowUpdateMessage("请在浏览器中打开 github.com/shenziggy0/notchword/releases。", "无法打开发布页");
                }
            }
        }
        catch (Exception ex)
        {
            if (!token.IsCancellationRequested)
            {
                FileLog.Write($"检查更新失败：{ex.Message}");
                if (_showUpdateResult) ShowUpdateMessage("未能获取 Windows 发布信息，请稍后重试。", "暂时无法检查更新");
            }
        }
        finally
        {
            _showUpdateResult = false;
            _checkingForUpdates = false;
            if (!token.IsCancellationRequested)
                _updateMenuItem.Text = _availableUpdate is null ? "检查更新…" : $"发现新版本 {_availableUpdate.Tag[1..]}…";
        }
    }

    private static void ShowUpdateMessage(string message, string title) =>
        System.Windows.MessageBox.Show(message, title, MessageBoxButton.OK, MessageBoxImage.Information);
}
