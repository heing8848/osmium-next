using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Osmium.Core.Models;

namespace Osmium.App.Helpers;

public static class PeerPasswordDialogHelper
{
    public static async Task<bool> ShowAsync(
        XamlRoot xamlRoot,
        ElementTheme theme,
        string targetDeviceId,
        string? peerDisplayName = null)
    {
        string normId = DeviceIdentity.NormalizeDeviceId(targetDeviceId);
        if (string.IsNullOrEmpty(normId)) return false;

        var existing = App.Engine.PeerCredentials.Get(normId);
        bool hasSaved = existing.HasWindowsPassword;

        var pwdBox = new PasswordBox
        {
            Header = "远程电脑解锁密码 / Windows Hello PIN",
            PlaceholderText = hasSaved
                ? "已保存密码（留空则保留原密码，输入新密码可覆盖）"
                : "输入远程电脑锁屏密码或 PIN"
        };

        var autoUnlockSwitch = new ToggleSwitch
        {
            Header = "检测到锁屏时自动输入密码",
            OnContent = "已开启（锁屏时自动唤醒并输入密码）",
            OffContent = "已关闭（仅在手动点击“一键解锁”时输入）",
            IsOn = hasSaved ? existing.AutoUnlockOnLockScreen : true
        };

        var infoText = new TextBlock
        {
            Text = "安全说明：密码仅通过 Windows DPAPI 加密存储在当前控制端本机（与本机当前 Windows 账户绑定），绝不会同步或上传至任何服务器。",
            FontSize = 12,
            TextWrapping = TextWrapping.Wrap,
            Opacity = 0.72
        };

        var panel = new StackPanel
        {
            Spacing = 14,
            MinWidth = 360,
            MaxWidth = 440
        };
        panel.Children.Add(pwdBox);
        panel.Children.Add(autoUnlockSwitch);
        panel.Children.Add(infoText);

        string titlePeer = string.IsNullOrWhiteSpace(peerDisplayName)
            ? DeviceIdentity.FormatDeviceId(normId)
            : peerDisplayName;

        var dialog = new ContentDialog
        {
            XamlRoot = xamlRoot,
            RequestedTheme = theme,
            Title = $"自动输入密码 · {titlePeer}",
            Content = panel,
            PrimaryButtonText = "保存",
            SecondaryButtonText = hasSaved ? "清除已保存密码" : string.Empty,
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary
        };

        var result = await dialog.ShowAsync();
        if (result == ContentDialogResult.Secondary && hasSaved)
        {
            App.Engine.PeerCredentials.ClearWindowsPassword(normId);
            return true;
        }

        if (result == ContentDialogResult.Primary)
        {
            string entered = pwdBox.Password;
            if (!string.IsNullOrEmpty(entered))
            {
                App.Engine.PeerCredentials.SaveWindowsPassword(normId, entered, autoUnlockSwitch.IsOn);
                return true;
            }

            if (hasSaved)
            {
                App.Engine.PeerCredentials.SetAutoUnlock(normId, autoUnlockSwitch.IsOn);
                return true;
            }
        }

        return false;
    }
}
