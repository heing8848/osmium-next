using Microsoft.Windows.AppNotifications;
using Microsoft.Windows.AppNotifications.Builder;
using Osmium.Core.Services;

namespace Osmium.App.Helpers;

/// <summary>
/// Native Windows 11/10 interactive AppNotification Toast helper via Windows App SDK
/// (supports unpackaged WinUI 3 apps, inline OTP copy action button, and click-to-open).
/// Falls back cleanly to <see cref="TrayIconHelper.ShowNotification"/> if registration fails.
/// </summary>
public sealed class WindowsToastHelper : IDisposable
{
    private readonly Action _onOpenNotifications;
    private readonly Action<string> _onCopyOtp;
    private readonly LoggingService _log;
    private bool _registered;
    private bool _disposed;

    public bool IsAvailable => _registered && !_disposed;

    public WindowsToastHelper(
        Action onOpenNotifications,
        Action<string> onCopyOtp,
        LoggingService log)
    {
        _onOpenNotifications = onOpenNotifications;
        _onCopyOtp = onCopyOtp;
        _log = log;
        TryRegister();
    }

    private void TryRegister()
    {
        try
        {
            var manager = AppNotificationManager.Default;
            manager.NotificationInvoked += OnNotificationInvoked;
            manager.Register();
            _registered = true;
            _log.Info("[NotifyToast] Windows AppNotificationManager registered (native Toast ready)");
        }
        catch (Exception ex)
        {
            _registered = false;
            _log.Info($"[NotifyToast] Native AppNotification unavailable, falling back to tray balloon ({ex.Message})");
        }
    }

    public bool TryShowMirroredNotification(MirroredNotificationDto dto)
    {
        if (!_registered || _disposed || dto == null) return false;
        try
        {
            string header = string.IsNullOrWhiteSpace(dto.AppName)
                ? dto.SourceDeviceName
                : $"{dto.SourceDeviceName} · {dto.AppName}";
            string title = string.IsNullOrWhiteSpace(dto.Title) ? header : dto.Title;
            string body = string.IsNullOrWhiteSpace(dto.Body) ? string.Empty : dto.Body;

            var builder = new AppNotificationBuilder()
                .AddArgument("action", "open_notifications")
                .AddArgument("id", dto.Id)
                .AddText(header)
                .AddText(title);

            if (!string.IsNullOrWhiteSpace(body) && !string.Equals(body, title, StringComparison.Ordinal))
            {
                builder.AddText(body);
            }

            builder.SetAttributionText($"Osmium Next · {dto.TransportLabel}");

            if (!string.IsNullOrWhiteSpace(dto.OtpCode))
            {
                builder.AddButton(new AppNotificationButton($"复制验证码 {dto.OtpCode}")
                    .AddArgument("action", "copy_otp")
                    .AddArgument("otp", dto.OtpCode));
            }

            builder.AddButton(new AppNotificationButton("查看通知中心")
                .AddArgument("action", "open_notifications"));

            var notification = builder.BuildNotification();
            notification.Tag = string.IsNullOrWhiteSpace(dto.Id) ? "osmium_mirror" : dto.Id;
            notification.Group = "osmium_mirror";
            AppNotificationManager.Default.Show(notification);
            return true;
        }
        catch (Exception ex)
        {
            _log.Warn($"[NotifyToast] Failed to show native AppNotification: {ex.Message}");
            return false;
        }
    }

    private void OnNotificationInvoked(AppNotificationManager sender, AppNotificationActivatedEventArgs args)
    {
        try
        {
            var dict = args.Arguments;
            if (dict != null &&
                dict.TryGetValue("action", out string? action) &&
                string.Equals(action, "copy_otp", StringComparison.OrdinalIgnoreCase) &&
                dict.TryGetValue("otp", out string? otp) &&
                !string.IsNullOrWhiteSpace(otp))
            {
                _onCopyOtp(otp);
                return;
            }
            _onOpenNotifications();
        }
        catch
        {
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        if (_registered)
        {
            try
            {
                var manager = AppNotificationManager.Default;
                manager.NotificationInvoked -= OnNotificationInvoked;
                manager.Unregister();
            }
            catch
            {
            }
            _registered = false;
        }
    }
}
