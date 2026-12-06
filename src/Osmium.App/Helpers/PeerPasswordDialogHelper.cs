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
        bool hasSaved = existing.HasAnyWindowsSecret;

        var pwdBox = new PasswordBox
        {
            Header = "远程电脑锁屏密码 / 主密码",
            PlaceholderText = existing.HasWindowsPassword
                ? "已保存密码（留空则保留原密码，输入新密码可覆盖）"
                : "输入远程电脑锁屏密码（或直接只填下方 PIN）"
        };

        var pinBox = new PasswordBox
        {
            Header = "Windows Hello PIN（可选，用于「Windows 安全性」验证弹窗）",
            PlaceholderText = existing.HasWindowsPin
                ? "已保存 PIN（留空则保留原 PIN，输入新 PIN 可覆盖）"
                : "如果 PIN 与锁屏密码不同，可在此单独填写"
        };

        var autoUnlockSwitch = new ToggleSwitch
        {
            Header = "检测到锁屏时自动输入密码",
            OnContent = "已开启（锁屏时自动唤醒并输入；Windows 安全性/UAC 弹窗始终需手动点击一键填入）",
            OffContent = "已关闭（锁屏与安全弹窗均在手动点击后输入）",
            IsOn = hasSaved ? existing.AutoUnlockOnLockScreen : true
        };

        var infoText = new TextBlock
        {
            Text = "安全说明：密码与 PIN 仅通过 Windows DPAPI 加密存储在当前控制端本机（与本机当前 Windows 账户绑定），绝不会同步或上传至任何服务器。",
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
        panel.Children.Add(pinBox);
        panel.Children.Add(autoUnlockSwitch);
        panel.Children.Add(infoText);

        string titlePeer = string.IsNullOrWhiteSpace(peerDisplayName)
            ? DeviceIdentity.FormatDeviceId(normId)
            : peerDisplayName;

        var dialog = new ContentDialog
        {
            XamlRoot = xamlRoot,
            RequestedTheme = theme,
            Title = $"自动输入密码 / PIN · {titlePeer}",
            Content = panel,
            PrimaryButtonText = "保存",
            SecondaryButtonText = hasSaved ? "清除已保存凭据" : string.Empty,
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
            string enteredPwd = pwdBox.Password;
            string enteredPin = pinBox.Password;
            if (!string.IsNullOrEmpty(enteredPwd) || !string.IsNullOrEmpty(enteredPin))
            {
                App.Engine.PeerCredentials.SaveWindowsCredentials(normId, enteredPwd, enteredPin, autoUnlockSwitch.IsOn);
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
