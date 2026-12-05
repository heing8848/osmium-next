using System.ComponentModel;
using System.Diagnostics;
using System.Net.Http;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Osmium.App.Helpers;
using Osmium.App.Services;
using Osmium.Core.Network;

namespace Osmium.App.Views;

internal sealed class UpdateAnnouncementWindow : Window
{
    private static readonly HttpClient DownloadClient = new(new HttpClientHandler
    {
        AllowAutoRedirect = true,
        Proxy = LocalProxyPolicy.Instance
    })
    {
        Timeout = TimeSpan.FromMinutes(10)
    };

    private readonly UpdateRelease _release;
    private readonly Button? _autoUpdateBtn;
    private readonly Button _closeBtn;
    private readonly ProgressBar _progressBar;
    private readonly TextBlock _statusText;
    private CancellationTokenSource? _downloadCts;
    private bool _isDownloading;

    internal bool IsUpdateDownloading => _isDownloading;

    public UpdateAnnouncementWindow(UpdateRelease release, ElementTheme? theme)
    {
        _release = release;
        Title = LocalizationService.GetString("Update_WindowTitle");
        var heading = new TextBlock
        {
            Text = LocalizationService.Format("Update_TitleFmt", release.Version),
            FontSize = 23,
            TextWrapping = TextWrapping.Wrap
        };
        var notes = new TextBlock
        {
            Text = string.IsNullOrWhiteSpace(release.Notes)
                ? LocalizationService.GetString("Update_NoNotes")
                : release.Notes,
            TextWrapping = TextWrapping.Wrap
        };

        _progressBar = new ProgressBar
        {
            Minimum = 0,
            Maximum = 100,
            Value = 0,
            Visibility = Visibility.Collapsed
        };
        _statusText = new TextBlock
        {
            FontSize = 12,
            Opacity = 0.85,
            TextWrapping = TextWrapping.Wrap,
            Visibility = Visibility.Collapsed
        };

        var primaryRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        var cnMirror = release.GetChinaMirrorUri("installer");
        var directInstaller = release.GetDownloadUri("installer");
        if (cnMirror != null || directInstaller != null)
        {
            var autoBtn = new Button
            {
                Content = "一键下载并自动更新"
            };
            if (Application.Current.Resources.TryGetValue("AccentButtonStyle", out object? accentObj) &&
                accentObj is Style accentStyle)
            {
                autoBtn.Style = accentStyle;
            }
            autoBtn.Click += AutoUpdateBtn_Click;
            _autoUpdateBtn = autoBtn;
            primaryRow.Children.Add(autoBtn);
        }

        _closeBtn = new Button { Content = LocalizationService.GetString("Update_Close") };
        _closeBtn.Click += (_, _) =>
        {
            _downloadCts?.Cancel();
            Close();
        };
        primaryRow.Children.Add(_closeBtn);

        var linksRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12 };
        if (cnMirror != null)
        {
            linksRow.Children.Add(new HyperlinkButton
            {
                Content = "国内镜像手动下载",
                NavigateUri = cnMirror,
                Padding = new Thickness(0, 2, 0, 2)
            });
        }
        AddDownload(linksRow, directInstaller, "Update_DownloadInstaller");
        AddDownload(linksRow, release.GetDownloadUri("portable"), "Update_DownloadPortable");

        var footer = new StackPanel { Spacing = 8 };
        footer.Children.Add(_progressBar);
        footer.Children.Add(_statusText);
        footer.Children.Add(primaryRow);
        if (linksRow.Children.Count > 0)
        {
            footer.Children.Add(linksRow);
        }

        var body = new Grid
        {
            RequestedTheme = theme ?? ElementTheme.Default,
            Padding = new Thickness(24),
            RowSpacing = 14,
            RowDefinitions =
            {
                new RowDefinition { Height = GridLength.Auto },
                new RowDefinition { Height = new GridLength(1, GridUnitType.Star) },
                new RowDefinition { Height = GridLength.Auto }
            }
        };
        var scroll = new ScrollViewer { Content = notes };
        Grid.SetRow(scroll, 1);
        Grid.SetRow(footer, 2);
        body.Children.Add(heading);
        body.Children.Add(scroll);
        body.Children.Add(footer);
        Content = body;

        Closed += (_, _) =>
        {
            try { _downloadCts?.Cancel(); } catch { }
            _downloadCts?.Dispose();
            _downloadCts = null;
        };

        try
        {
            string iconPath = Path.Combine(AppContext.BaseDirectory, "Assets", "osmium.ico");
            if (File.Exists(iconPath))
            {
                AppWindow.SetIcon(iconPath);
            }
        }
        catch
        {
        }

        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.IsMaximizable = false;
            presenter.IsMinimizable = false;
            presenter.IsResizable = false;
        }

        WindowManagerHelper.ResizeWithDpi(AppWindow, this, 500, 420);
        WindowManagerHelper.CenterWindowOnScreen(AppWindow, 500, 420);

        try
        {
            bool isDark = theme == ElementTheme.Dark ||
                          (theme != ElementTheme.Light &&
                           Application.Current.RequestedTheme == ApplicationTheme.Dark);
            ImmersiveWindowHelper.ApplyDialogFrame(this, isDark);
        }
        catch
        {
        }
    }

    private async void AutoUpdateBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_isDownloading || _autoUpdateBtn == null) return;
        _isDownloading = true;
        _autoUpdateBtn.IsEnabled = false;
        _progressBar.Visibility = Visibility.Visible;
        _progressBar.IsIndeterminate = true;
        _progressBar.Value = 0;
        _statusText.Visibility = Visibility.Visible;
        _statusText.Text = $"正在下载 {_release.Version} 安装包，下载后将自动关闭并完成更新重启...";

        _downloadCts?.Cancel();
        _downloadCts?.Dispose();
        var cts = new CancellationTokenSource();
        _downloadCts = cts;

        try
        {
            var candidates = new List<(Uri Uri, string Label)>();
            var cn = _release.GetChinaMirrorUri("installer");
            var direct = _release.GetDownloadUri("installer");
            if (cn != null) candidates.Add((cn, "国内镜像"));
            if (direct != null && (cn == null || !Uri.Equals(cn, direct)))
            {
                candidates.Add((direct, "GitHub 直连"));
            }

            string safeVer = string.Concat(_release.Version.Select(ch =>
                char.IsLetterOrDigit(ch) || ch is '.' or '-' or '_' ? ch : '_'));
            string updateDir = Path.Combine(Path.GetTempPath(), "OsmiumUpdate");
            Directory.CreateDirectory(updateDir);
            string installerPath = Path.Combine(updateDir, $"Osmium-{safeVer}-Windows-Setup.exe");
            string partPath = installerPath + ".part";

            bool downloaded = false;
            string? lastError = null;
            foreach (var (uri, label) in candidates)
            {
                cts.Token.ThrowIfCancellationRequested();
                SetStatus($"正在通过{label}下载 {_release.Version}...", indeterminate: true, percent: 0);
                try
                {
                    await DownloadInstallerAsync(uri, partPath, label, cts.Token);
                    if (File.Exists(installerPath)) File.Delete(installerPath);
                    File.Move(partPath, installerPath);
                    downloaded = true;
                    break;
                }
                catch (OperationCanceledException)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    lastError = $"{label}: {ex.Message}";
                    try { if (File.Exists(partPath)) File.Delete(partPath); } catch { }
                }
            }

            if (!downloaded)
            {
                SetStatus($"自动下载失败（{lastError ?? "网络错误"}），请重试或点击下方手动下载。", indeterminate: false, percent: 0);
                _autoUpdateBtn.IsEnabled = true;
                _isDownloading = false;
                return;
            }

            SetStatus("下载完成，正在无人值守安装更新（完成后将自动重新打开 Osmium）...", indeterminate: true, percent: 100);
            try
            {
                var proc = Process.Start(new ProcessStartInfo
                {
                    FileName = installerPath,
                    Arguments = "/SILENT /SUPPRESSMSGBOXES /NORESTART /CLOSEAPPLICATIONS /FORCECLOSEAPPLICATIONS",
                    WorkingDirectory = updateDir,
                    UseShellExecute = true,
                    Verb = "runas"
                });

                if (proc == null)
                {
                    throw new InvalidOperationException("无法启动安装程序");
                }

                // Wait briefly to confirm the elevated installer stayed alive, then gracefully
                // exit Osmium so file handles & single-instance lock release cleanly before
                // the installer copies new binaries and relaunches Osmium automatically.
                await Task.Delay(450);
                if (proc.HasExited && proc.ExitCode != 0)
                {
                    throw new InvalidOperationException($"安装程序异常退出（代码 {proc.ExitCode}）");
                }

                App.CurrentApp?.BeginGracefulExitForUpdate();
            }
            catch (Win32Exception wex) when (wex.NativeErrorCode == 1223)
            {
                SetStatus("已取消管理员授权，可再次点击按钮或手动运行安装包。", indeterminate: false, percent: 100);
                _autoUpdateBtn.IsEnabled = true;
                _isDownloading = false;
            }
        }
        catch (OperationCanceledException)
        {
            _isDownloading = false;
        }
        catch (Exception ex)
        {
            SetStatus($"更新启动失败：{ex.Message}", indeterminate: false, percent: 0);
            if (_autoUpdateBtn != null) _autoUpdateBtn.IsEnabled = true;
            _isDownloading = false;
        }
    }

    private async Task DownloadInstallerAsync(Uri uri, string destPartPath, string sourceLabel, CancellationToken token)
    {
        using var req = new HttpRequestMessage(HttpMethod.Get, uri);
        req.Headers.TryAddWithoutValidation("User-Agent", "Osmium-Desktop-Updater");
        using var resp = await DownloadClient.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, token)
            .ConfigureAwait(false);
        resp.EnsureSuccessStatusCode();

        long? totalBytes = resp.Content.Headers.ContentLength;
        await using var netStream = await resp.Content.ReadAsStreamAsync(token).ConfigureAwait(false);
        await using var fs = new FileStream(destPartPath, FileMode.Create, FileAccess.Write, FileShare.None, 65536, true);

        byte[] buf = new byte[65536];
        long readTotal = 0;
        long lastUiMs = 0;
        bool checkedHeader = false;
        int n;
        while ((n = await netStream.ReadAsync(buf.AsMemory(0, buf.Length), token).ConfigureAwait(false)) > 0)
        {
            if (!checkedHeader)
            {
                checkedHeader = true;
                if (n < 2 || buf[0] != (byte)'M' || buf[1] != (byte)'Z')
                {
                    throw new InvalidDataException("镜像返回非可执行安装包");
                }
            }

            await fs.WriteAsync(buf.AsMemory(0, n), token).ConfigureAwait(false);
            readTotal += n;

            long now = Environment.TickCount64;
            if (now - lastUiMs >= 120)
            {
                lastUiMs = now;
                double mb = readTotal / (1024.0 * 1024.0);
                if (totalBytes is > 0)
                {
                    double pct = Math.Clamp(readTotal * 100.0 / totalBytes.Value, 0, 100);
                    double totMb = totalBytes.Value / (1024.0 * 1024.0);
                    SetStatus($"正在通过{sourceLabel}下载 {_release.Version}：{pct:F0}% ({mb:F1} / {totMb:F1} MB)",
                        indeterminate: false, percent: pct);
                }
                else
                {
                    SetStatus($"正在通过{sourceLabel}下载 {_release.Version}：{mb:F1} MB",
                        indeterminate: true, percent: 0);
                }
            }
        }

        await fs.FlushAsync(token).ConfigureAwait(false);
        if (readTotal < 5L * 1024 * 1024)
        {
            throw new InvalidDataException($"安装包不完整 ({readTotal} 字节)");
        }
    }

    private void SetStatus(string text, bool indeterminate, double percent)
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            _statusText.Visibility = Visibility.Visible;
            _statusText.Text = text;
            _progressBar.Visibility = Visibility.Visible;
            _progressBar.IsIndeterminate = indeterminate;
            if (!indeterminate)
            {
                _progressBar.Value = percent;
            }
        });
    }

    private static void AddDownload(Panel actions, Uri? uri, string label)
    {
        if (uri != null)
        {
            actions.Children.Add(new HyperlinkButton
            {
                Content = LocalizationService.GetString(label),
                NavigateUri = uri,
                Padding = new Thickness(0, 2, 0, 2)
            });
        }
    }
}
