import 'package:flutter/material.dart';

import '../../core/localization/app_localizations.dart';
import '../../core/theme/osmium_motion.dart';
import '../../core/theme/osmium_theme.dart';

/// First-launch language selection. The three choices stay visible so the
/// user can understand the fallback behavior before entering the app.
class InitialLanguagePickerSheet extends StatefulWidget {
  const InitialLanguagePickerSheet({super.key});

  @override
  State<InitialLanguagePickerSheet> createState() =>
      _InitialLanguagePickerSheetState();
}

class _InitialLanguagePickerSheetState extends State<InitialLanguagePickerSheet> {
  String _selected = 'system';

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final reduced = OsmiumMotion.reduced(context);
    final duration = reduced
        ? Duration.zero
        : const Duration(milliseconds: 220);
    final options = <_LanguageOption>[
      _LanguageOption(
        code: 'system',
        title: context.tr('跟随系统'),
        subtitle: context.tr('系统语言支持时自动跟随，否则使用 English。'),
        icon: Icons.auto_awesome_rounded,
      ),
      _LanguageOption(
        code: 'zh-CN',
        title: context.tr('中文'),
        subtitle: '简体中文',
        icon: Icons.translate_rounded,
      ),
      _LanguageOption(
        code: 'en-US',
        title: context.tr('英文'),
        subtitle: 'English',
        icon: Icons.language_rounded,
      ),
    ];

    return SafeArea(
      top: false,
      child: Align(
        alignment: Alignment.bottomCenter,
        child: Material(
          color: scheme.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 620),
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(
                20,
                12,
                20,
                20 + MediaQuery.paddingOf(context).bottom,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Container(
                      width: 38,
                      height: 4,
                      decoration: BoxDecoration(
                        color: scheme.outline.withValues(alpha: 0.38),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 22),
                  Row(
                    children: [
                      Container(
                        width: 52,
                        height: 52,
                        decoration: BoxDecoration(
                          color: scheme.primary.withValues(alpha: 0.13),
                          borderRadius: BorderRadius.circular(17),
                        ),
                        padding: const EdgeInsets.all(8),
                        child: Image.asset(
                          'assets/images/osmium_logo.png',
                          fit: BoxFit.contain,
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              context.tr('选择语言'),
                              style: TextStyle(
                                fontFamily: OsmiumTheme.fontFamily,
                                fontSize: 24,
                                fontWeight: FontWeight.w800,
                                color: scheme.onSurface,
                                letterSpacing: -0.4,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              context.tr('首次使用语言设置'),
                              style: TextStyle(
                                fontFamily: OsmiumTheme.fontFamily,
                                fontSize: 13.5,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    context.tr('以后可在设置中更改。'),
                    style: TextStyle(
                      fontFamily: OsmiumTheme.fontFamily,
                      fontSize: 13,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 18),
                  AnimatedSize(
                    duration: duration,
                    curve: Curves.easeOutCubic,
                    alignment: Alignment.topCenter,
                    child: Column(
                      key: ValueKey(_selected),
                      children: [
                        for (final option in options)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: _LanguageOptionTile(
                              option: option,
                              selected: _selected == option.code,
                              duration: duration,
                              onTap: () => setState(() => _selected = option.code),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 4),
                  FilledButton.icon(
                    onPressed: () => Navigator.of(context).pop(_selected),
                    icon: const Icon(Icons.arrow_forward_rounded),
                    label: Text(context.tr('继续使用 Osmium')),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(50),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                      textStyle: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _LanguageOption {
  const _LanguageOption({
    required this.code,
    required this.title,
    required this.subtitle,
    required this.icon,
  });

  final String code;
  final String title;
  final String subtitle;
  final IconData icon;
}

class _LanguageOptionTile extends StatelessWidget {
  const _LanguageOptionTile({
    required this.option,
    required this.selected,
    required this.duration,
    required this.onTap,
  });

  final _LanguageOption option;
  final bool selected;
  final Duration duration;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final background = selected
        ? scheme.primary.withValues(alpha: 0.11)
        : scheme.surfaceContainerHighest.withValues(alpha: 0.42);
    final border = selected ? scheme.primary : scheme.outlineVariant;
    return AnimatedContainer(
      duration: duration,
      curve: Curves.easeOutCubic,
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: border.withValues(alpha: selected ? 0.8 : 0.55),
          width: selected ? 1.35 : 0.8,
        ),
      ),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(18),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 14),
          child: Row(
            children: [
              AnimatedContainer(
                duration: duration,
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: selected
                      ? scheme.primary
                      : scheme.onSurface.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Icon(
                  option.icon,
                  size: 21,
                  color: selected ? scheme.onPrimary : scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 13),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      option.title,
                      style: TextStyle(
                        fontFamily: OsmiumTheme.fontFamily,
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: scheme.onSurface,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      option.subtitle,
                      style: TextStyle(
                        fontFamily: OsmiumTheme.fontFamily,
                        fontSize: 12.5,
                        height: 1.25,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              AnimatedSwitcher(
                duration: duration,
                transitionBuilder: (child, animation) => ScaleTransition(
                  scale: animation,
                  child: FadeTransition(opacity: animation, child: child),
                ),
                child: selected
                    ? Icon(
                        Icons.check_circle_rounded,
                        key: const ValueKey('selected'),
                        color: scheme.primary,
                        size: 24,
                      )
                    : Icon(
                        Icons.radio_button_unchecked_rounded,
                        key: const ValueKey('unselected'),
                        color: scheme.outline,
                        size: 24,
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
