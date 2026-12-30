import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:phosphoricons_flutter/phosphoricons_flutter.dart';

import '../../../core/theme/reader_theme.dart';
import '../../../core/theme/spacing.dart';
import '../../../core/theme/typography.dart';
import '../../tts/models/tts_sleep_timer_state.dart';
import '../../tts/providers/tts_sleep_timer_provider.dart';

/// Shows the sleep timer preset selector as a compact bottom sheet on mobile
/// or an anchored popover above the control bar on desktop.
abstract final class TtsSleepTimerPicker {
  static Future<void> show({
    required BuildContext context,
    required GlobalKey anchorKey,
    required bool isReflowable,
    String? documentId,
  }) async {
    final theme = ReaderTheme.of(context);
    final isMobile = MediaQuery.sizeOf(context).width < 600.0;

    if (isMobile) {
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        backgroundColor: Colors.transparent,
        builder: (sheetContext) {
          return ReaderTheme(
            data: theme,
            child: SafeArea(
              top: false,
              child: Container(
                margin: const EdgeInsets.fromLTRB(
                  Spacing.sm,
                  0,
                  Spacing.sm,
                  Spacing.sm,
                ),
                decoration: BoxDecoration(
                  color: theme.bgCard,
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: theme.borderSubtle),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.16),
                      blurRadius: 20,
                      offset: const Offset(0, -2),
                    ),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox(height: Spacing.xs),
                    Container(
                      width: 36,
                      height: 4,
                      decoration: BoxDecoration(
                        color: theme.borderSubtle,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    Flexible(
                      child: SingleChildScrollView(
                        child: TtsSleepTimerMenuContent(
                          isReflowable: isReflowable,
                          documentId: documentId,
                          onClose: () => Navigator.of(sheetContext).pop(),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      );
      return;
    }

    final anchorContext = anchorKey.currentContext;
    Rect? anchorRect;
    if (anchorContext != null) {
      final renderObj = anchorContext.findRenderObject();
      if (renderObj is RenderBox && renderObj.hasSize) {
        final origin = renderObj.localToGlobal(Offset.zero);
        anchorRect = origin & renderObj.size;
      }
    }

    await Navigator.of(context).push<void>(
      _SleepTimerPopoverRoute(
        theme: theme,
        anchorRect: anchorRect,
        isReflowable: isReflowable,
        documentId: documentId,
      ),
    );
  }
}

class _SleepTimerPopoverRoute extends PopupRoute<void> {
  _SleepTimerPopoverRoute({
    required this.theme,
    required this.anchorRect,
    required this.isReflowable,
    this.documentId,
  });

  final ReaderThemeData theme;
  final Rect? anchorRect;
  final bool isReflowable;
  final String? documentId;

  @override
  Color? get barrierColor => Colors.transparent;

  @override
  bool get barrierDismissible => true;

  @override
  String? get barrierLabel => 'Dismiss sleep timer menu';

  @override
  Duration get transitionDuration => const Duration(milliseconds: 160);

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    final screen = MediaQuery.sizeOf(context);
    final mediaPadding = MediaQuery.paddingOf(context);
    const double popoverWidth = 264.0;
    const double margin = 12.0;

    final double minLeft = mediaPadding.left + margin;
    final double maxLeft = math.max(
      minLeft,
      screen.width - mediaPadding.right - popoverWidth - margin,
    );
    final double minBottom = mediaPadding.bottom + margin;
    final double maxBottom = math.max(
      minBottom,
      screen.height - mediaPadding.top - 100.0,
    );

    final double left;
    final double bottom;
    if (anchorRect != null) {
      left = (anchorRect!.center.dx - popoverWidth / 2).clamp(minLeft, maxLeft);
      bottom = (screen.height - anchorRect!.top + 10.0).clamp(
        minBottom,
        maxBottom,
      );
    } else {
      left = ((screen.width - popoverWidth) / 2).clamp(minLeft, maxLeft);
      bottom = math.max(minBottom, 96.0);
    }

    return ReaderTheme(
      data: theme,
      child: FadeTransition(
        opacity: CurvedAnimation(parent: animation, curve: Curves.easeOutCubic),
        child: Stack(
          children: [
            Positioned(
              left: left,
              bottom: bottom,
              width: popoverWidth,
              child: Material(
                color: Colors.transparent,
                child: Container(
                  decoration: BoxDecoration(
                    color: theme.bgCard,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: theme.borderSubtle, width: 1.2),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.18),
                        blurRadius: 20,
                        offset: const Offset(0, 6),
                      ),
                    ],
                  ),
                  child: TtsSleepTimerMenuContent(
                    isReflowable: isReflowable,
                    documentId: documentId,
                    onClose: () => Navigator.of(context).pop(),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Shared menu content rendered inside both the desktop popover and mobile sheet.
class TtsSleepTimerMenuContent extends ConsumerWidget {
  const TtsSleepTimerMenuContent({
    super.key,
    required this.isReflowable,
    required this.onClose,
    this.documentId,
  });

  final bool isReflowable;
  final String? documentId;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = ReaderTheme.of(context);
    final timerState = ref.watch(ttsSleepTimerProvider);
    final notifier = ref.read(ttsSleepTimerProvider.notifier);

    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.md,
        vertical: Spacing.sm,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Header + Active Status
          Row(
            children: [
              PhosphorIcon(
                timerState.isActive
                    ? PhosphorIconsFill.moon
                    : PhosphorIconsLight.moon,
                size: 18,
                color: timerState.isActive ? theme.accent : theme.textPrimary,
              ),
              const SizedBox(width: Spacing.xs),
              Expanded(
                child: Text(
                  'Sleep Timer',
                  style: AppTypography.headline.copyWith(
                    color: theme.textPrimary,
                    fontSize: 15,
                  ),
                ),
              ),
              if (timerState.isFixedDuration)
                ValueListenableBuilder<Duration?>(
                  valueListenable: notifier.remainingListenable,
                  builder: (context, remaining, _) {
                    final label = timerState.isAwaitingSentenceEnd
                        ? 'Finishing…'
                        : formatSleepTimerDuration(
                            remaining ??
                                timerState.pausedRemaining ??
                                Duration.zero,
                          );
                    return Text(
                      label,
                      key: const ValueKey('sleep_timer_menu_remaining'),
                      style: AppTypography.micro.copyWith(
                        color: theme.accent,
                        fontWeight: FontWeight.w700,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    );
                  },
                )
              else if (timerState.isEndOfUnit)
                Text(
                  isReflowable ? 'End of Chapter' : 'End of Page',
                  style: AppTypography.micro.copyWith(
                    color: theme.accent,
                    fontWeight: FontWeight.w700,
                  ),
                ),
            ],
          ),

          if (timerState.isFixedDuration) ...[
            const SizedBox(height: Spacing.xs),
            Align(
              alignment: Alignment.centerRight,
              child: InkWell(
                key: const ValueKey('sleep_timer_extend_5m'),
                borderRadius: BorderRadius.circular(10),
                onTap: notifier.extendBy,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Spacing.sm,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: theme.accent.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: theme.accent.withValues(alpha: 0.3),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      PhosphorIcon(
                        PhosphorIconsLight.plus,
                        size: 14,
                        color: theme.accent,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '5 min',
                        style: AppTypography.micro.copyWith(
                          color: theme.accent,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],

          const SizedBox(height: Spacing.xs),
          Divider(height: 1, color: theme.borderSubtle),
          const SizedBox(height: Spacing.xs),

          // Off Option
          _PresetOptionRow(
            key: const ValueKey('sleep_timer_option_off'),
            label: 'Off',
            selected: !timerState.isActive,
            theme: theme,
            onTap: () {
              notifier.cancel();
              onClose();
            },
          ),

          // Fixed Duration Presets (15, 30, 45, 60 min)
          for (final preset in kSleepTimerPresets)
            _PresetOptionRow(
              key: ValueKey('sleep_timer_option_${preset.inMinutes}m'),
              label: '${preset.inMinutes} min',
              selected: false,
              theme: theme,
              onTap: () {
                notifier.setFixedDuration(preset, documentId: documentId);
                onClose();
              },
            ),

          // End of Chapter / End of Current Page
          _PresetOptionRow(
            key: const ValueKey('sleep_timer_option_end_of_unit'),
            label: isReflowable ? 'End of Chapter' : 'End of Current Page',
            selected: timerState.isEndOfUnit,
            theme: theme,
            onTap: () {
              notifier.setEndOfUnit(documentId: documentId);
              onClose();
            },
          ),
        ],
      ),
    );
  }
}

class _PresetOptionRow extends StatelessWidget {
  const _PresetOptionRow({
    super.key,
    required this.label,
    required this.selected,
    required this.theme,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final ReaderThemeData theme;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      hoverColor: theme.hoverOverlay,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Spacing.sm,
          vertical: 9,
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: AppTypography.body.copyWith(
                  color: selected ? theme.accent : theme.textPrimary,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  fontSize: 14,
                ),
              ),
            ),
            if (selected)
              PhosphorIcon(
                PhosphorIconsLight.check,
                size: 16,
                color: theme.accent,
              ),
          ],
        ),
      ),
    );
  }
}
