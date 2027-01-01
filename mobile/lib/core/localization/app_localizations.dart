import 'dart:ui' as ui;

import 'package:flutter/material.dart';

/// Lightweight app localization used by the mobile client.
///
/// Chinese remains the default and source language so existing settings and
/// error messages stay stable. English overrides are keyed by the original
/// Chinese text, which lets the UI migrate incrementally without changing
/// persisted data or server payloads.
class AppLocalizations {
  const AppLocalizations(this.locale);

  final Locale locale;

  static const supportedLocales = <Locale>[
    Locale('zh', 'CN'),
    Locale('en', 'US'),
  ];

  static const delegate = _AppLocalizationsDelegate();

  static AppLocalizations of(BuildContext context) {
    return Localizations.of<AppLocalizations>(context, AppLocalizations) ??
        const AppLocalizations(Locale('zh', 'CN'));
  }

  static Locale localeFromCode(String? code) {
    final normalized = (code ?? '').trim().toLowerCase();
    if (normalized.startsWith('zh')) return const Locale('zh', 'CN');
    if (normalized.startsWith('en')) return const Locale('en', 'US');
    return const Locale('en', 'US');
  }

  /// A null locale lets Flutter provide the device locale to the resolver.
  /// The resolver below keeps Chinese and English, with English as the safe
  /// fallback for every other system language.
  static Locale? localeFromPreference(String? preference) {
    final normalized = (preference ?? '').trim().toLowerCase();
    if (normalized.isEmpty || normalized == 'system') return null;
    return localeFromCode(normalized);
  }

  static Locale resolveSystemLocale(Locale? systemLocale) {
    final language = systemLocale?.languageCode.toLowerCase() ?? '';
    return language == 'zh'
        ? const Locale('zh', 'CN')
        : const Locale('en', 'US');
  }

  static String apiLanguageCode(String? preference, {Locale? systemLocale}) {
    final locale =
        localeFromPreference(preference) ??
        resolveSystemLocale(
          systemLocale ?? ui.PlatformDispatcher.instance.locale,
        );
    return locale.languageCode == 'zh' ? 'zh-CN' : 'en-US';
  }

  String text(String source) {
    if (locale.languageCode != 'en') return source;
    return _english[source] ?? source;
  }

  String format(String source, Map<String, String> values) {
    var output = text(source);
    for (final entry in values.entries) {
      output = output.replaceAll('{${entry.key}}', entry.value);
    }
    return output;
  }

  static const Map<String, String> _english = {
    '设置': 'Settings',
    '设备连接': 'Devices',
    '跨设备通知': 'Notifications',
    '快速启动': 'Quick launch',
    '扫码登录': 'Scan to sign in',
    '登录': 'Sign in',
    '注册': 'Register',
    '注册并登录': 'Register and sign in',
    '邮箱': 'Email',
    '昵称': 'Nickname',
    '验证码': 'Verification code',
    '密码': 'Password',
    '登录密钥': 'Login key',
    '两步验证': 'Two factor authentication',
    '6位动态验证码': '6 digit verification code',
    '找回账号': 'Recover account',
    '获取': 'Get code',
    '重试': 'Retry',
    '取消': 'Cancel',
    '关闭': 'Close',
    '发送': 'Send',
    '确认': 'Confirm',
    '完成': 'Done',
    '下一步': 'Next',
    '返回': 'Back',
    '未登录': 'Not signed in',
    '使用登录密钥登录': 'Sign in with a login key',
    '使用Google登录': 'Sign in with Google',
    '使用QQ登录': 'Sign in with QQ',
    '使用微信登录': 'Sign in with WeChat',
    '当前无法连接到服务器，暂不支持登录，请检查网络后重试。': 'The server is unavailable. Sign in is temporarily unavailable. Check your network and try again.',
    '发起登录失败，请重试': 'Could not start sign in. Try again.',
    '未能打开浏览器，请检查系统默认浏览器设置':
        'Could not open the browser. Check your default browser settings.',
    '登录授权未完成，请重试': 'Sign in authorization did not complete. Try again.',
    '请输入6位动态验证码': 'Enter the 6 digit verification code.',
    '两步验证已超时，请重新登录': 'Two factor authentication timed out. Sign in again.',
    '动态验证码不正确，请重试': 'The verification code is incorrect. Try again.',
    '密码已重置，请使用新密码登录': 'Your password was reset. Sign in with the new password.',
    '设备': 'Devices',
    '电脑连接': 'Computers',
    '设备控制台': 'Device console',
    '搜索设备': 'Search devices',
    '暂无设备': 'No devices',
    '无匹配设备': 'No matching devices',
    '在线': 'Online',
    '离线': 'Offline',
    '检测中…': 'Checking…',
    '下拉刷新': 'Pull to refresh',
    '松开刷新': 'Release to refresh',
    '刷新中…': 'Refreshing…',
    '已刷新': 'Refreshed',
    '文件传输': 'File transfer',
    'AI Agent': 'AI Agent',
    '仅观看': 'View only',
    '仅观看模式': 'View only mode',
    '更多操作': 'More actions',
    '远程控制': 'Remote control',
    '接管远程控制': 'Take over remote control',
    '远程开机': 'Wake up',
    '远程重启': 'Restart',
    '远程关机': 'Shut down',
    '重命名': 'Rename',
    '复制设备码': 'Copy device code',
    '强制断开远控': 'Force disconnect',
    '移除设备': 'Remove device',
    '确认移除设备': 'Remove device?',
    '设备名称': 'Device name',
    '设置登录密码': 'Set sign in password',
    '本机': 'This device',
    '本机设备码': 'Device code',
    '本机名称': 'Device name',
    '安全与外观': 'Security and appearance',
    '端到端加密': 'End to end encryption',
    '性能浮窗': 'Performance overlay',
    '外观': 'Appearance',
    '浅色': 'Light',
    '深色': 'Dark',
    '语言': 'Language',
    '选择语言': 'Choose a language',
    '首次使用语言设置': 'Choose the language for your first launch',
    '以后可在设置中更改。': 'You can change this later in Settings.',
    '系统语言支持时自动跟随，否则使用 English。':
        'Follow the system language when supported; otherwise use English.',
    '继续使用 Osmium': 'Continue to Osmium',
    '跟随系统': 'Follow system',
    '中文': 'Chinese',
    '英文': 'English',
    '当前版本': 'Current version',
    '退出登录': 'Sign out',
    '信息传递助手': 'Message assistant',
    '输入文字、链接或验证码，直连发送到同网段电脑...': 'Enter text, a link, or a code to send directly to a computer on the same network…',
    '无法打开下载链接': 'Could not open the download link.',
    '中文界面': 'Chinese interface',
    '英文界面': 'English interface',
    'Osmium {version} 已发布': 'Osmium {version} is available',
    '有新版本可用。': 'A new version is available.',
    '下载 APK': 'Download APK',
    '使用': 'Use ',
    '请在浏览器中完成': 'Complete ',
    '登录授权，完成后将自动返回Osmium。':
        ' sign in in the browser. You will return to Osmium automatically.',
    '重新授权': 'Try again',
    '授权链接已失效或已取消，请重新授权。': 'This link expired or authorization was canceled. Try again for a new link.',
    '登录授权已超时，请重试': 'Sign in timed out. Please try again.',
    '账号绑定未完成，请重试': 'Could not link the account. Please try again.',
    '登录凭证缺失，请重试': 'The sign-in response was incomplete. Try again.',
    '发起绑定失败，请重试': 'Could not start account linking. Try again.',
    '使用{provider}登录': 'Sign in with {provider}',
    '请在浏览器中完成{provider}登录授权，完成后将自动返回Osmium。': 'Finish signing in with {provider} in your browser to return to Osmium.',
    '输入已创建的登录密钥即可快速登录账号。': 'Enter a login key you created to sign in quickly.',
    '登录中…': 'Signing in…',
    '当前账号已开启2FA，请输入身份验证器中的6位动态验证码。': 'Two factor authentication is enabled. Enter the 6 digit code from your authenticator.',
    '验证中…': 'Verifying…',
    '验证并登录': 'Verify and sign in',
    '输入账号邮箱或保密邮箱': 'Enter your account email or recovery email.',
    '邮箱地址': 'Email address',
    '验证邮箱': 'Verification email',
    '保密邮箱': 'Recovery email',
    '主邮箱': 'Primary email',
    '验证后操作': 'After verification',
    '重置密码': 'Reset password',
    '登录账号': 'Sign in to account',
    '接收邮箱：': 'Receiving email: ',
    '验证码已发送至': 'Code sent to ',
    '6位邮箱验证码': '6 digit email code',
    '新密码（8-128位）': 'New password (8–128 characters)',
    '确认新密码': 'Confirm new password',
    '重发': 'Resend',
    '查询中…': 'Looking up…',
    '发送中…': 'Sending…',
    '发送验证码': 'Send code',
    '提交中…': 'Submitting…',
    '请输入6位邮箱验证码': 'Enter the 6 digit email code.',
    '登录失败': 'Sign in failed',
    '通过设备码连接': 'Connect with a device code',
    'AI Agent 控制台': 'AI Agent console',
    '远程开机（网卡唤醒）': 'Wake up remotely (Wake-on-LAN)',
    '从当前账号解绑此设备（需二次确认）':
        'Unlink this device from the current account (confirmation required).',
    '重命名设备': 'Rename device',
    'Osmium用户': 'Osmium user',
    '未绑定邮箱': 'No email bound',
    '待完善': 'Incomplete',
    '已锁定': 'Locked',
    '修改头像': 'Change avatar',
    '移除头像': 'Remove avatar',
    '修改昵称': 'Change nickname',
    '更换绑定邮箱': 'Change bound email',
    '绑定邮箱': 'Bind email',
    '未设置': 'Not set',
    '请先绑定邮箱': 'Bind an email first',
    '请先完善账号': 'Complete the account first',
    '需先设密码': 'Set a password first',
    '第三方平台绑定': 'Third party account links',
    '点击重试': 'Tap to retry',
    '加载中…': 'Loading…',
    'Google账号': 'Google account',
    'QQ账号': 'QQ account',
    '微信账号': 'WeChat account',
    '已绑定': 'Bound',
    '去绑定': 'Bind now',
  };
}

extension AppLocalizationContext on BuildContext {
  String tr(String source) => AppLocalizations.of(this).text(source);
}

class _AppLocalizationsDelegate
    extends LocalizationsDelegate<AppLocalizations> {
  const _AppLocalizationsDelegate();

  @override
  bool isSupported(Locale locale) => AppLocalizations.supportedLocales.any(
    (item) => item.languageCode == locale.languageCode,
  );

  @override
  Future<AppLocalizations> load(Locale locale) async =>
      AppLocalizations(AppLocalizations.resolveSystemLocale(locale));

  @override
  bool shouldReload(_AppLocalizationsDelegate old) => false;
}
