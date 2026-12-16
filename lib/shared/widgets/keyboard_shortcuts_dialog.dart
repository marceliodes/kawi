import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:phosphoricons_flutter/phosphoricons_flutter.dart';

import '../../core/theme/reader_theme.dart';
import '../../core/theme/reader_theme_data.dart';
import '../../core/theme/spacing.dart';
import '../../core/theme/typography.dart';

/// Returns `true` when running on a desktop target platform (Linux, Windows, or
/// macOS). Used to gate desktop-only keyboard shortcut UI and hotkeys.
bool isDesktopShortcutPlatform([TargetPlatform? platform]) {
  if (kIsWeb) return false;
  final effectivePlatform = platform ?? defaultTargetPlatform;
  return switch (effectivePlatform) {
    TargetPlatform.linux ||
    TargetPlatform.windows ||
    TargetPlatform.macOS => true,
    TargetPlatform.android ||
    TargetPlatform.iOS ||
    TargetPlatform.fuchsia => false,
  };
}

/// Returns `true` when [node] or any of its ancestors is an [EditableText].
bool _isEditableFocused(FocusNode? node) {
  final focusContext = node?.context;
  if (focusContext == null) return false;
  if (focusContext.widget is EditableText) return true;
  return focusContext.findAncestorWidgetOfExactType<EditableText>() != null;
}

/// Returns `true` when [event] represents an unmodified `?` key press.
bool isQuestionMarkShortcutEvent(KeyEvent event) {
  if (event is! KeyDownEvent) return false;
  final kb = HardwareKeyboard.instance;
  if (kb.isControlPressed || kb.isMetaPressed || kb.isAltPressed) {
    return false;
  }
  return event.logicalKey == LogicalKeyboardKey.question ||
      event.character == '?' ||
      (kb.isShiftPressed && event.logicalKey == LogicalKeyboardKey.slash);
}

/// Opens [KeyboardShortcutsDialog] on desktop when `?` is pressed and no
/// text input currently holds focus.
KeyEventResult handleKeyboardShortcutsTrigger(
  BuildContext context,
  KeyEvent event,
) {
  if (!isDesktopShortcutPlatform()) return KeyEventResult.ignored;
  if (!isQuestionMarkShortcutEvent(event)) return KeyEventResult.ignored;
  if (_isEditableFocused(FocusManager.instance.primaryFocus)) {
    return KeyEventResult.ignored;
  }
  if (KeyboardShortcutsDialog.isOpen) return KeyEventResult.handled;
  KeyboardShortcutsDialog.show(context);
  return KeyEventResult.handled;
}

const _mediaPlayPauseKey = '__media_play_pause__';

/// A single shortcut entry displayed inside [KeyboardShortcutsDialog].
class _ShortcutItem {
  const _ShortcutItem({required this.label, required this.bindings});

  final String label;

  /// One or more alternative key combinations (e.g. `[['Ctrl', 'F']]` or
  /// `[['F3'], ['Ctrl', 'G']]`).
  final List<List<String>> bindings;
}

class _ShortcutCategory {
  const _ShortcutCategory({required this.title, required this.items});

  final String title;
  final List<_ShortcutItem> items;
}

/// Desktop-only modal cheat sheet displaying Kawi's active keyboard shortcuts.
class KeyboardShortcutsDialog extends StatefulWidget {
  const KeyboardShortcutsDialog({super.key});

  static bool _isOpen = false;

  /// Whether a [KeyboardShortcutsDialog] is currently presented.
  static bool get isOpen => _isOpen;

  /// Presents [KeyboardShortcutsDialog] if one is not already open.
  static Future<void> show(BuildContext context) async {
    if (_isOpen) return;
    await showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.35),
      builder: (_) => const KeyboardShortcutsDialog(),
    );
  }

  @override
  State<KeyboardShortcutsDialog> createState() =>
      _KeyboardShortcutsDialogState();
}

class _KeyboardShortcutsDialogState extends State<KeyboardShortcutsDialog> {
  @override
  void initState() {
    super.initState();
    KeyboardShortcutsDialog._isOpen = true;
  }

  @override
  void dispose() {
    KeyboardShortcutsDialog._isOpen = false;
    super.dispose();
  }

  List<_ShortcutCategory> _buildCategories(bool isMac) {
    final mod = isMac ? '⌘' : 'Ctrl';
    return <_ShortcutCategory>[
      _ShortcutCategory(
        title: 'READING NAVIGATION',
        items: [
          const _ShortcutItem(
            label: 'Next page / Scroll down',
            bindings: [
              ['→'],
              ['↓'],
              ['PgDn'],
              ['Space'],
            ],
          ),
          const _ShortcutItem(
            label: 'Previous page / Scroll up',
            bindings: [
              ['←'],
              ['↑'],
              ['PgUp'],
              ['Shift', 'Space'],
            ],
          ),
          const _ShortcutItem(
            label: 'First / Last page',
            bindings: [
              ['Home'],
              ['End'],
            ],
          ),
          _ShortcutItem(
            label: 'Toggle navigation drawer',
            bindings: [
              [mod, 'T'],
            ],
          ),
          _ShortcutItem(
            label: 'Toggle bookmark',
            bindings: [
              [mod, 'D'],
            ],
          ),
        ],
      ),
      _ShortcutCategory(
        title: 'SEARCH',
        items: [
          _ShortcutItem(
            label: 'Find in book',
            bindings: [
              [mod, 'F'],
            ],
          ),
          _ShortcutItem(
            label: 'Next match',
            bindings: [
              ['F3'],
              [mod, 'G'],
              ['Enter'],
            ],
          ),
          _ShortcutItem(
            label: 'Previous match',
            bindings: [
              ['Shift', 'F3'],
              [mod, 'Shift', 'G'],
              ['Shift', 'Enter'],
            ],
          ),
          const _ShortcutItem(
            label: 'Close search / Clear query',
            bindings: [
              ['Esc'],
            ],
          ),
        ],
      ),
      _ShortcutCategory(
        title: 'TEXT-TO-SPEECH',
        items: [
          _ShortcutItem(
            label: 'Play / Pause',
            bindings: [
              [mod, 'Space'],
              [_mediaPlayPauseKey],
            ],
          ),
          const _ShortcutItem(
            label: 'Next sentence',
            bindings: [
              ['Alt', '→'],
            ],
          ),
          const _ShortcutItem(
            label: 'Previous sentence',
            bindings: [
              ['Alt', '←'],
            ],
          ),
        ],
      ),
      _ShortcutCategory(
        title: 'PDF ZOOM (ORIGINAL LAYOUT)',
        items: [
          _ShortcutItem(
            label: 'Zoom in',
            bindings: [
              [mod, '+'],
            ],
          ),
          _ShortcutItem(
            label: 'Zoom out',
            bindings: [
              [mod, '−'],
            ],
          ),
          _ShortcutItem(
            label: 'Reset zoom',
            bindings: [
              [mod, '0'],
            ],
          ),
        ],
      ),
      _ShortcutCategory(
        title: 'LIBRARY & GENERAL',
        items: [
          _ShortcutItem(
            label: 'Multi-select books',
            bindings: [
              [mod, 'Click'],
            ],
          ),
          const _ShortcutItem(
            label: 'Exit selection / Close dialog',
            bindings: [
              ['Esc'],
            ],
          ),
          const _ShortcutItem(
            label: 'Keyboard shortcuts',
            bindings: [
              ['?'],
            ],
          ),
        ],
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final theme = ReaderTheme.of(context);
    final isMac = defaultTargetPlatform == TargetPlatform.macOS;
    final categories = _buildCategories(isMac);

    return Shortcuts(
      shortcuts: const <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.escape): DismissIntent(),
      },
      child: Actions(
        actions: <Type, Action<Intent>>{
          DismissIntent: CallbackAction<DismissIntent>(
            onInvoke: (_) => Navigator.of(context).pop(),
          ),
        },
        child: Focus(
          autofocus: true,
          onKeyEvent: (node, event) {
            if (event is KeyDownEvent &&
                (event.logicalKey == LogicalKeyboardKey.escape ||
                    isQuestionMarkShortcutEvent(event))) {
              Navigator.of(context).pop();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: Dialog(
            backgroundColor: theme.bgCard,
            surfaceTintColor: Colors.transparent,
            clipBehavior: Clip.antiAlias,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(Radii.lg),
              side: BorderSide(color: theme.borderSubtle),
            ),
            insetPadding: const EdgeInsets.symmetric(
              horizontal: Spacing.md,
              vertical: Spacing.xl,
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520, maxHeight: 640),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _buildHeader(context, theme),
                  const Divider(height: 1),
                  Flexible(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(Spacing.lg),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (var i = 0; i < categories.length; i++) ...[
                            _ShortcutCategorySection(
                              category: categories[i],
                              theme: theme,
                            ),
                            if (i < categories.length - 1)
                              const SizedBox(height: Spacing.md),
                          ],
                        ],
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

  Widget _buildHeader(BuildContext context, ReaderThemeData theme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Spacing.lg,
        Spacing.md,
        Spacing.sm,
        Spacing.sm,
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(
            children: [
              PhosphorIcon(
                PhosphorIconsLight.keyboard,
                size: 20,
                color: theme.accent,
              ),
              const SizedBox(width: Spacing.sm),
              Text(
                'Keyboard Shortcuts',
                style: AppTypography.headline.copyWith(
                  color: theme.textPrimary,
                  fontSize: 18,
                ),
              ),
            ],
          ),
          IconButton(
            tooltip: 'Close (Esc)',
            icon: PhosphorIcon(
              PhosphorIconsLight.x,
              size: 20,
              color: theme.textMuted,
            ),
            onPressed: () => Navigator.of(context).pop(),
          ),
        ],
      ),
    );
  }
}

class _ShortcutCategorySection extends StatelessWidget {
  const _ShortcutCategorySection({required this.category, required this.theme});

  final _ShortcutCategory category;
  final ReaderThemeData theme;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: Spacing.xxs, bottom: Spacing.xs),
          child: Text(
            category.title,
            style: AppTypography.sectionHeader.copyWith(color: theme.textMuted),
          ),
        ),
        Container(
          decoration: BoxDecoration(
            color: theme.bgCanvas,
            borderRadius: BorderRadius.circular(Radii.md),
            border: Border.all(color: theme.borderSubtle),
          ),
          child: Column(
            children: [
              for (var i = 0; i < category.items.length; i++) ...[
                _ShortcutRow(item: category.items[i], theme: theme),
                if (i < category.items.length - 1)
                  Divider(
                    height: 1,
                    thickness: 1,
                    color: theme.borderSubtle.withValues(alpha: 0.7),
                  ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _ShortcutRow extends StatelessWidget {
  const _ShortcutRow({required this.item, required this.theme});

  final _ShortcutItem item;
  final ReaderThemeData theme;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.sm,
        vertical: Spacing.xs + 2,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Text(
              item.label,
              style: AppTypography.body.copyWith(
                color: theme.textPrimary,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          const SizedBox(width: Spacing.sm),
          Flexible(
            child: Wrap(
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: Spacing.xs,
              runSpacing: Spacing.xxs,
              children: [
                for (var i = 0; i < item.bindings.length; i++) ...[
                  if (i > 0)
                    Text(
                      '/',
                      style: AppTypography.micro.copyWith(
                        color: theme.textMuted,
                      ),
                    ),
                  _KeyCombo(keys: item.bindings[i], theme: theme),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _KeyCombo extends StatelessWidget {
  const _KeyCombo({required this.keys, required this.theme});

  final List<String> keys;
  final ReaderThemeData theme;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < keys.length; i++) ...[
          if (i > 0)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: Text(
                '+',
                style: AppTypography.micro.copyWith(
                  color: theme.textMuted,
                  fontSize: 10,
                ),
              ),
            ),
          _KeycapBadge(label: keys[i], theme: theme),
        ],
      ],
    );
  }
}

class _KeycapBadge extends StatelessWidget {
  const _KeycapBadge({required this.label, required this.theme});

  final String label;
  final ReaderThemeData theme;

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(minWidth: 22),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: theme.bgCard,
        borderRadius: BorderRadius.circular(Radii.sm),
        border: Border.all(color: theme.borderSubtle),
        boxShadow: [
          BoxShadow(
            color: theme.borderSubtle.withValues(alpha: 0.9),
            offset: const Offset(0, 1.5),
            blurRadius: 0,
          ),
        ],
      ),
      child: label == _mediaPlayPauseKey
          ? SizedBox(
              height: 14,
              child: Center(
                widthFactor: 1,
                child: PhosphorIcon(
                  PhosphorIconsLight.playPause,
                  size: 13,
                  color: theme.textPrimary,
                ),
              ),
            )
          : Text(
              label,
              textAlign: TextAlign.center,
              style: AppTypography.micro.copyWith(
                color: theme.textPrimary,
                fontFamily: 'monospace',
                fontWeight: FontWeight.w600,
                height: 1.25,
              ),
            ),
    );
  }
}
