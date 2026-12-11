using System.Diagnostics;
using System.IO.Pipes;
using System.Text;
using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;
using Osmium.App.Services;
using Osmium.App.Views;
using Osmium.Core.Models;
using Osmium.Core.Network;
using Osmium.Core.Services;

namespace Osmium.App;

public enum LanguageRestartAction
{
    None,
    RestartingNow,
    DeferredUntilSessionEnds
}

public partial class App : Application
{
    public static App? CurrentApp
    {
        get;
        private set;
    }

    public static EngineService Engine
    {
        get;
        private set;
    } = null!;

    public static MainWindow? MainWindowInstance
    {
        get;
        private set;
    }

    public static bool RestartRequested => Volatile.Read(ref _restartRequested) != 0;
    public static bool IsPendingLanguageRestart => Volatile.Read(ref _pendingLanguageRestart) != 0;

    private static int _restartRequested;
    private static int _restartProcessLaunched;
    private static int _pendingLanguageRestart;
    private readonly object _autoSendLock = new();
    private List<string>? _pendingAutoSendPaths;
    private CancellationTokenSource? _sendPipeCts;

    internal void SetPendingAutoSendPaths(IReadOnlyList<string> paths)
    {
        lock (_autoSendLock)
        {
            _pendingAutoSendPaths = paths.Count > 0 ? new List<string>(paths) : null;
        }
    }

    internal List<string>? TakePendingAutoSendPaths()
    {
        lock (_autoSendLock)
        {
            var cur = _pendingAutoSendPaths;
            _pendingAutoSendPaths = null;
            return cur;
        }
    }

    private void StartSendFilesPipeServer()
    {
        _sendPipeCts?.Cancel();
        var cts = new CancellationTokenSource();
        _sendPipeCts = cts;
        string pipeName = Program.GetSendFilesPipeName();
        _ = Task.Run(async () =>
        {
            while (!cts.IsCancellationRequested)
            {
                try
                {
                    using var server = new NamedPipeServerStream(
                        pipeName,
                        PipeDirection.In,
                        NamedPipeServerStream.MaxAllowedServerInstances,
                        PipeTransmissionMode.Byte,
                        PipeOptions.Asynchronous);
                    await server.WaitForConnectionAsync(cts.Token);
                    using var sr = new StreamReader(server, Encoding.UTF8, detectEncodingFromByteOrderMarks: true);
                    var batch = new List<string>();
                    string? line;
                    while ((line = await sr.ReadLineAsync(cts.Token)) != null)
                    {
                        string p = line.Trim();
                        if (!string.IsNullOrWhiteSpace(p) && (File.Exists(p) || Directory.Exists(p)))
                        {
                            batch.Add(p);
                        }
                    }
                    if (batch.Count > 0)
                    {
                        MainWindowInstance?.EnqueueContextMenuSendFiles(batch);
                    }
                }
                catch (OperationCanceledException)
                {
                    break;
                }
                catch
                {
                    try { await Task.Delay(150, cts.Token); } catch { break; }
                }
            }
        });
    }

    private RemoteSessionWindow? _activeRemoteWindow;
    private FileTransferWindow? _activeFileTransferWindow;
    private int _executingRestart;

    public bool IsRemoteControlInProgress =>
        (Engine?.Coordinator.IsAnyRemoteSessionActive ?? false) ||
        _activeRemoteWindow != null ||
        _activeFileTransferWindow != null;

    public bool TryOpenFileTransferForActiveSession(string targetDeviceId)
    {
        var win = _activeRemoteWindow;
        if (win == null) return false;
        string norm = DeviceIdentity.NormalizeDeviceId(targetDeviceId);
        if (!string.Equals(win.TargetDeviceId, norm, StringComparison.Ordinal)) return false;
        win.OpenOrFocusFileTransferWindow();
        return true;
    }

    public bool TrySendFilesToActiveFileTransferWindow(string targetDeviceId, IReadOnlyList<string> paths)
    {
        var ft = _activeFileTransferWindow;
        if (ft == null || paths == null || paths.Count == 0) return false;
        string norm = DeviceIdentity.NormalizeDeviceId(targetDeviceId);
        if (!string.Equals(ft.TargetDeviceId, norm, StringComparison.Ordinal)) return false;
        ft.Activate();
        ft.QueueAutoSendPaths(paths);
        return true;
    }

    public App()
    {
        CurrentApp = this;
        InitializeComponent();
        UnhandledException += OnAppUnhandledException;
        Engine = new EngineService();
        try
        {
            Engine.Initialize();
        }
        catch (Exception ex)
        {
            Engine.Logging.Error($"Engine initialization exception: {ex}");
        }

        LocalizationService.Initialize(Engine.SettingsService.Settings.Language);
        Engine.Coordinator.Localizer = (key, args) => LocalizationService.Format(key, args);
        Engine.AccountService.Localizer = (key, args) => LocalizationService.Format(key, args);

        if (Engine.SettingsService.Settings.UiTheme == AppThemePreference.Light)
            RequestedTheme = ApplicationTheme.Light;
        else if (Engine.SettingsService.Settings.UiTheme == AppThemePreference.Dark)
            RequestedTheme = ApplicationTheme.Dark;

        try
        {
            var appInstance = AppInstance.GetCurrent();
            appInstance.Activated += App_Activated;
        }
        catch
        {
        }
    }

    private void App_Activated(object? sender, AppActivationArguments e)
    {
        MainWindowInstance?.DispatcherQueue?.TryEnqueue(() =>
        {
            MainWindowInstance?.RestoreFromTray();
        });
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        Helpers.StartupHelper.SyncExecutablePathIfEnabled();
        MainWindowInstance = new MainWindow();
        Engine.Coordinator.LaunchRemoteSessionAsync = LaunchRemoteSessionWindowAsync;
        Engine.Coordinator.SolveRemoteCaptchaAsync = SolveRemoteCaptchaOnUiAsync;
        Engine.Coordinator.RemoteSessionStateChanged += OnRemoteSessionStateChanged;
        _ = Engine.AccountService.InitializeOnStartupAsync();
        MainWindowInstance.Activated += (_, _) => TryShowUpdateAnnouncement();
        StartSendFilesPipeServer();
        if (Program.InitialSendFilePaths.Count > 0)
        {
            var initialBatch = Program.InitialSendFilePaths.ToList();
            Program.InitialSendFilePaths.Clear();
            MainWindowInstance.EnqueueContextMenuSendFiles(initialBatch);
        }
        MainWindowInstance.Closed += (_, _) =>
        {
            try { _sendPipeCts?.Cancel(); } catch { }
            Engine.Coordinator.RemoteSessionStateChanged -= OnRemoteSessionStateChanged;
            StopUpdateAnnouncements();
            try
            {
                _activeRemoteWindow?.Close();
            }
            catch
            {
            }

            try
            {
                _activeFileTransferWindow?.Close();
            }
            catch
            {
            }

            Engine.Dispose();
        };

        var s = Engine.SettingsService.Settings;
        if (Program.LaunchedAtStartup && (s.CloseToTray || s.HideToTrayOnMinimize))
        {
            MainWindowInstance.HideToTray();
        }
        else
        {
            MainWindowInstance.Activate();
        }

        _ = CheckForUpdateAsync();
    }

    public LanguageRestartAction RequestLanguageRestart(string targetLanguage)
    {
        string resolved = LocalizationService.ResolveLanguage(targetLanguage);
        if (string.Equals(resolved, LocalizationService.ActiveLanguage, StringComparison.OrdinalIgnoreCase))
        {
            Interlocked.Exchange(ref _pendingLanguageRestart, 0);
            return LanguageRestartAction.None;
        }

        if (IsRemoteControlInProgress)
        {
            Interlocked.Exchange(ref _pendingLanguageRestart, 1);
            Engine?.Logging.Info($"Deferred language restart to '{resolved}' until active remote control session ends");
            return LanguageRestartAction.DeferredUntilSessionEnds;
        }

        Interlocked.Exchange(ref _pendingLanguageRestart, 0);
        Engine?.Logging.Info($"Scheduling clean application restart to apply language '{resolved}'");
        ScheduleRestartNow(delayMs: 140);
        return LanguageRestartAction.RestartingNow;
    }

    private void OnRemoteSessionStateChanged()
    {
        TryExecutePendingRestartIfIdle();
        OnUpdateSessionStateChanged();
    }

    private void TryExecutePendingRestartIfIdle()
    {
        if (Volatile.Read(ref _pendingLanguageRestart) == 0) return;
        if (IsRemoteControlInProgress) return;

        if (Interlocked.CompareExchange(ref _pendingLanguageRestart, 0, 1) == 1)
        {
            Engine?.Logging.Info("Remote control session ended; executing pending language restart");
            ScheduleRestartNow(delayMs: 260);
        }
    }

    private void ScheduleRestartNow(int delayMs)
    {
        if (Interlocked.Exchange(ref _executingRestart, 1) != 0) return;

        _ = Task.Run(async () =>
        {
            try
            {
                if (delayMs > 0)
                {
                    await Task.Delay(delayMs);
                }

                var queue = MainWindowInstance?.DispatcherQueue;
                if (queue != null)
                {
                    if (!queue.TryEnqueue(ExecuteRestartOnUiThread))
                    {
                        ExecuteRestartFallback();
                    }
                }
                else
                {
                    ExecuteRestartFallback();
                }
            }
            catch
            {
                ExecuteRestartFallback();
            }
        });
    }

    private void ExecuteRestartOnUiThread()
    {
        if (IsRemoteControlInProgress)
        {
            Interlocked.Exchange(ref _pendingLanguageRestart, 1);
            Interlocked.Exchange(ref _executingRestart, 0);
            return;
        }

        Interlocked.Exchange(ref _restartRequested, 1);

        _ = Task.Run(async () =>
        {
            await Task.Delay(1500);
            ExecuteRestartFallback();
        });

        try
        {
            AppInstance.GetCurrent().UnregisterKey();
        }
        catch
        {
        }

        try
        {
            _activeRemoteWindow?.Close();
        }
        catch
        {
        }

        try
        {
            MainWindowInstance?.ForceExit();
        }
        catch
        {
        }

        try
        {
            Engine?.Dispose();
        }
        catch
        {
        }

        try
        {
            Exit();
        }
        catch
        {
        }
    }

    private static void ExecuteRestartFallback()
    {
        Interlocked.Exchange(ref _restartRequested, 1);
        try
        {
            AppInstance.GetCurrent().UnregisterKey();
        }
        catch
        {
        }

        try
        {
            Engine?.Dispose();
        }
        catch
        {
        }

        LaunchRestartProcessOnce();
        Environment.Exit(0);
    }

    internal void BeginGracefulExitForUpdate()
    {
        if (Interlocked.Exchange(ref _executingRestart, 1) != 0) return;

        // Hard safety net: if UI teardown takes more than 2s, exit cleanly so the running
        // setup process can overwrite files immediately without waiting or prompting.
        _ = Task.Run(async () =>
        {
            await Task.Delay(2000);
            try { AppInstance.GetCurrent().UnregisterKey(); } catch { }
            try { Engine?.Dispose(); } catch { }
            Environment.Exit(0);
        });

        void DoExit()
        {
            try { AppInstance.GetCurrent().UnregisterKey(); } catch { }
            try { _activeRemoteWindow?.Close(); } catch { }
            try { _activeFileTransferWindow?.Close(); } catch { }
            try { MainWindowInstance?.ForceExit(); } catch { }
            try { Engine?.Dispose(); } catch { }
            try { Exit(); } catch { }
        }

        var queue = MainWindowInstance?.DispatcherQueue;
        if (queue != null)
        {
            if (!queue.TryEnqueue(DoExit))
            {
                DoExit();
            }
        }
        else
        {
            DoExit();
        }
    }

    internal static void LaunchRestartProcessOnce()
    {
        if (Interlocked.Exchange(ref _restartProcessLaunched, 1) != 0) return;

        string? exePath = Environment.ProcessPath;
        if (string.IsNullOrWhiteSpace(exePath))
        {
            try
            {
                exePath = Process.GetCurrentProcess().MainModule?.FileName;
            }
            catch
            {
            }
        }

        if (string.IsNullOrWhiteSpace(exePath) || !File.Exists(exePath)) return;

        string args = $"restart --wait-pid {Environment.ProcessId}";
        try
        {
            Process.Start(new ProcessStartInfo
            {
                FileName = exePath,
                Arguments = args,
                WorkingDirectory = AppContext.BaseDirectory,
                UseShellExecute = true
            });
        }
        catch
        {
            try
            {
                Process.Start(new ProcessStartInfo
                {
                    FileName = exePath,
                    Arguments = args,
                    WorkingDirectory = AppContext.BaseDirectory,
                    UseShellExecute = false
                });
            }
            catch
            {
            }
        }
    }

    private Task<bool> SolveRemoteCaptchaOnUiAsync(AccountChallengeInfo challenge)
    {
        var tcs = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var queue = MainWindowInstance?.DispatcherQueue;
        if (queue == null)
        {
            tcs.TrySetResult(false);
            return tcs.Task;
        }

        queue.TryEnqueue(async () =>
        {
            try
            {
                var res = await CloudCaptchaWindow.ShowChallengeAsync<object>(Engine.AccountService, challenge);
                tcs.TrySetResult(res is { Ok: true });
            }
            catch
            {
                tcs.TrySetResult(false);
            }
        });

        return tcs.Task;
    }

    internal Task<(bool success, string message)> ReconnectFromLaunchArgsAsync(
        RemoteSessionLaunchArgs args,
        CancellationToken ct = default)
    {
        if (args.SameAccountConnect && string.IsNullOrWhiteSpace(args.AccessCode))
        {
            return Engine.Coordinator.ConnectToSameAccountDeviceAsync(
                args.TargetDeviceId,
                args.ViewOnly,
                ct,
                fileTransferOnly: args.FileTransferOnly);
        }

        return Engine.Coordinator.ConnectToRemoteAsync(
            args.TargetDeviceId,
            args.AccessCode ?? string.Empty,
            ct,
            sameAccountConnect: args.SameAccountConnect,
            viewOnly: args.ViewOnly,
            fileTransferOnly: args.FileTransferOnly);
    }

    private Task LaunchRemoteSessionWindowAsync(RemoteSessionLaunchArgs launchArgs)
    {
        var tcs = new TaskCompletionSource<object?>(TaskCreationOptions.RunContinuationsAsynchronously);
        var queue = MainWindowInstance?.DispatcherQueue;
        if (queue == null)
        {
            tcs.TrySetException(new InvalidOperationException("Main UI DispatcherQueue unavailable"));
            return tcs.Task;
        }

        queue.TryEnqueue(() =>
        {
            try
            {
                if (!string.IsNullOrWhiteSpace(launchArgs.TargetDeviceId) && launchArgs.TransportRoute > 0)
                {
                    Engine.QuickLaunch.RecordVerifiedPeerRoute(launchArgs.TargetDeviceId, launchArgs.TransportRoute);
                }

                if (launchArgs.FileTransferOnly)
                {
                    if (_activeFileTransferWindow != null)
                    {
                        var prevFt = _activeFileTransferWindow;
                        _activeFileTransferWindow = null;
                        prevFt.MarkReplacedByNewSession();
                        try { prevFt.Close(); } catch { }
                    }

                    var initialSend = TakePendingAutoSendPaths();
                    var ftWin = FileTransferWindow.CreateStandalone(launchArgs, initialSend);
                    _activeFileTransferWindow = ftWin;
                    ftWin.Closed += (_, _) =>
                    {
                        if (ReferenceEquals(_activeFileTransferWindow, ftWin))
                        {
                            _activeFileTransferWindow = null;
                        }

                        tcs.TrySetResult(null);
                        TryExecutePendingRestartIfIdle();
                        TryShowUpdateAnnouncement();
                    };
                    ftWin.Activate();
                    return;
                }

                if (_activeRemoteWindow != null)
                {
                    var prevWin = _activeRemoteWindow;
                    _activeRemoteWindow = null;
                    prevWin.MarkReplacedByNewSession();
                    try
                    {
                        prevWin.Close();
                    }
                    catch
                    {
                    }
                }

                var win = new RemoteSessionWindow(launchArgs);
                _activeRemoteWindow = win;
                win.Closed += (_, _) =>
                {
                    if (ReferenceEquals(_activeRemoteWindow, win))
                    {
                        _activeRemoteWindow = null;
                    }

                    tcs.TrySetResult(null);
                    TryExecutePendingRestartIfIdle();
                    TryShowUpdateAnnouncement();
                };
                win.Activate();
            }
            catch (Exception ex)
            {
                tcs.TrySetException(ex);
            }
        });

        return tcs.Task;
    }

    private void OnAppUnhandledException(object sender, Microsoft.UI.Xaml.UnhandledExceptionEventArgs e)
    {
        e.Handled = true;
        try { Engine?.Coordinator.StopHostSession("Application crashed"); } catch { }
        try { Osmium.Core.Interop.NativeMethods.Osmium_DetachIdleVirtualDisplays(); } catch { }
        Program.ReportFatalError("WinUI.UnhandledException", e.Exception, showDialog: true,
            startup: MainWindowInstance == null);
        Environment.Exit(-1);
    }
}
