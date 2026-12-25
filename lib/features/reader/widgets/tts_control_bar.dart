import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:phosphoricons_flutter/phosphoricons_flutter.dart';

import '../../../core/theme/reader_theme.dart';
import '../../../core/theme/spacing.dart';
import '../../../core/theme/typography.dart';
import '../../../core/utils/logger.dart';
import '../../../shared/widgets/frosted_surface.dart';
import '../../../shared/widgets/orbiting_border_spinner.dart';
import '../../tts/models/tts_models.dart';
import '../../tts/models/tts_sleep_timer_state.dart';
import '../../tts/providers/tts_provider.dart';
import '../../tts/providers/tts_sleep_timer_provider.dart';
import '../../tts/providers/voice_manager_provider.dart';
import '../../tts/screens/voice_manager_screen.dart';
import 'tts_sleep_timer_sheet.dart';

/// A compact floating pill media control bar for real-time TTS playback.
///
/// Anchored at the bottom-center of the reader screen, providing
/// play, pause, stop, previous, next, speed toggle, voice selector, and progress display.
///
/// Supports auto-collapsing to a low-profile mini capsule during playback inactivity (3.5s),
/// and expands immediately on hover, touch, or click.
class TtsControlBar extends ConsumerStatefulWidget {
  const TtsControlBar({
    super.key,
    required this.onClose,
    this.onPlay,
    this.collapseTrigger,
    this.isReflowable = true,
    this.documentId,
    this.suspendBlur = false,
  });

  final VoidCallback onClose;
  final VoidCallback? onPlay;
  final ValueListenable<int>? collapseTrigger;
  final bool isReflowable;
  final String? documentId;
  final bool suspendBlur;

  static const List<double> _speeds = [0.75, 1.0, 1.25, 1.5, 2.0];

  @override
  ConsumerState<TtsControlBar> createState() => _TtsControlBarState();
}

class _TtsControlBarState extends ConsumerState<TtsControlBar> {
  bool _isCollapsed = false;
  bool _isSleepTimerMenuOpen = false;
  Timer? _inactivityTimer;
  final GlobalKey _sleepTimerButtonKey = GlobalKey();

  static const Duration _inactivityDuration = Duration(milliseconds: 3500);

  @override
  void initState() {
    super.initState();
    widget.collapseTrigger?.addListener(_handleCollapseTrigger);
    final ttsState = ref.read(ttsStateProvider);
    if (ttsState.isPlaying) {
      _startInactivityTimer();
    }
  }

  @override
  void didUpdateWidget(covariant TtsControlBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.collapseTrigger != widget.collapseTrigger) {
      oldWidget.collapseTrigger?.removeListener(_handleCollapseTrigger);
      widget.collapseTrigger?.addListener(_handleCollapseTrigger);
    }
  }

  void _handleCollapseTrigger() {
    if (!mounted) return;
    final ttsState = ref.read(ttsStateProvider);
    if (ttsState.isPlaying && !_isCollapsed) {
      _cancelInactivityTimer();
      setState(() {
        _isCollapsed = true;
      });
    }
  }

  void _startInactivityTimer() {
    if (_isSleepTimerMenuOpen) return;
    _inactivityTimer?.cancel();
    _inactivityTimer = Timer(_inactivityDuration, () {
      if (!mounted || _isSleepTimerMenuOpen) return;
      final ttsState = ref.read(ttsStateProvider);
      if (ttsState.isPlaying) {
        setState(() {
          _isCollapsed = true;
        });
      }
    });
  }

  void _cancelInactivityTimer() {
    _inactivityTimer?.cancel();
    _inactivityTimer = null;
  }

  void _expandAndResetTimer() {
    if (_isCollapsed) {
      setState(() {
        _isCollapsed = false;
      });
    }
    final ttsState = ref.read(ttsStateProvider);
    if (ttsState.isPlaying) {
      _startInactivityTimer();
    } else {
      _cancelInactivityTimer();
    }
  }

  @override
  void dispose() {
    widget.collapseTrigger?.removeListener(_handleCollapseTrigger);
    _cancelInactivityTimer();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<TtsState>(ttsStateProvider, (previous, next) {
      if (next.isPlaying) {
        if (previous?.isPlaying != true) {
          _startInactivityTimer();
        }
      } else {
        _cancelInactivityTimer();
        if (_isCollapsed) {
          setState(() {
            _isCollapsed = false;
          });
        }
      }
    });

    final theme = ReaderTheme.of(context);
    final ttsView = ref.watch(
      ttsStateProvider.select(
        (s) => (
          playbackState: s.playbackState,
          currentSentenceIndex: s.currentSentenceIndex,
          totalSentences: s.totalSentences,
          speechRate: s.speechRate,
          isLoadingAudio: s.isLoadingAudio,
        ),
      ),
    );
    final ttsState = TtsState(
      playbackState: ttsView.playbackState,
      currentSentenceIndex: ttsView.currentSentenceIndex,
      totalSentences: ttsView.totalSentences,
      speechRate: ttsView.speechRate,
      isLoadingAudio: ttsView.isLoadingAudio,
    );
    final ttsNotifier = ref.read(ttsStateProvider.notifier);
    final hasInstalledModels = ref.watch(hasInstalledTtsModelsProvider);

    final isPlaying = ttsState.isPlaying;
    final hasSentences = ttsState.totalSentences > 0;
    final currentSpeed = ttsState.speechRate;

    final isCompact = MediaQuery.sizeOf(context).width < 420.0;
    final maxPillWidth = (MediaQuery.sizeOf(context).width - (isCompact ? 12.0 : 16.0))
        .clamp(240.0, 620.0);
    final isSleepTimerActive = ref.watch(
      ttsSleepTimerProvider.select((s) => s.isActive),
    );

    return MouseRegion(
      onEnter: (_) => _expandAndResetTimer(),
      onHover: (_) => _expandAndResetTimer(),
      child: Listener(
        onPointerDown: (_) => _expandAndResetTimer(),
        child: Material(
          color: Colors.transparent,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: maxPillWidth),
            child: AnimatedSize(
              duration: const Duration(milliseconds: 250),
              curve: Curves.easeInOutCubic,
              child: OrbitingBorderSpinner(
                isLoading: ttsState.isLoadingAudio,
                borderRadius: _isCollapsed ? 18.0 : 32.0,
                color: theme.accent,
                strokeWidth: 2.0,
                child: FrostedSurface(
                  suspendBlur: widget.suspendBlur,
                  blurSigma: FrostedSurface.defaultBlurSigma,
                  tintOpacity: FrostedSurface.defaultBarTintOpacity,
                  borderRadius: BorderRadius.circular(
                    _isCollapsed ? 18.0 : 32.0,
                  ),
                  solidBorder: Border.all(
                    color: theme.borderSubtle,
                    width: 1.2,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.12),
                      blurRadius: 16,
                      offset: const Offset(0, 4),
                    ),
                  ],
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 250),
                    curve: Curves.easeInOutCubic,
                    constraints: BoxConstraints(
                      minHeight: _isCollapsed
                          ? 36.0
                          : (isCompact ? 56.0 : 52.0),
                    ),
                    padding: _isCollapsed
                        ? const EdgeInsets.symmetric(
                            horizontal: Spacing.sm,
                            vertical: 2.0,
                          )
                        : EdgeInsets.symmetric(
                            horizontal: isCompact ? 6.0 : Spacing.md,
                            vertical: Spacing.xs,
                          ),
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 250),
                      switchInCurve: Curves.easeInOutCubic,
                      switchOutCurve: Curves.easeInOutCubic,
                      child: _isCollapsed
                          ? ConstrainedBox(
                              constraints: BoxConstraints(
                                minWidth: isSleepTimerActive ? 176.0 : 130.0,
                                maxWidth: (maxPillWidth - 24.0).clamp(
                                  130.0,
                                  maxPillWidth,
                                ),
                              ),
                              child: _buildMiniCapsule(
                                theme: theme,
                                ttsState: ttsState,
                                ttsNotifier: ttsNotifier,
                                isPlaying: isPlaying,
                                hasSentences: hasSentences,
                                isSleepTimerActive: isSleepTimerActive,
                              ),
                            )
                          : _buildExpandedPill(
                              theme: theme,
                              ttsState: ttsState,
                              ttsNotifier: ttsNotifier,
                              hasInstalledModels: hasInstalledModels,
                              isPlaying: isPlaying,
                              hasSentences: hasSentences,
                              currentSpeed: currentSpeed,
                              isCompact: isCompact,
                              isSleepTimerActive: isSleepTimerActive,
                            ),
                    ),
                  ),
                ),
              ),
            ),
        ),
        ),
      ),
    );
  }

  Future<void> _openSleepTimerPicker() async {
    _isSleepTimerMenuOpen = true;
    _cancelInactivityTimer();
    try {
      await TtsSleepTimerPicker.show(
        context: context,
        anchorKey: _sleepTimerButtonKey,
        isReflowable: widget.isReflowable,
        documentId: widget.documentId,
      );
    } finally {
      _isSleepTimerMenuOpen = false;
      if (mounted && ref.read(ttsStateProvider).isPlaying) {
        _startInactivityTimer();
      }
    }
  }

  Widget _buildMiniCapsule({
    required ReaderThemeData theme,
    required TtsState ttsState,
    required dynamic ttsNotifier,
    required bool isPlaying,
    required bool hasSentences,
    required bool isSleepTimerActive,
  }) {
    return Row(
      key: const ValueKey('tts_mini_capsule'),
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        // Compact Play / Pause Button
        Semantics(
          button: true,
          label: isPlaying ? 'Pause audio' : 'Play audio',
          excludeSemantics: true,
          child: SizedBox(
            width: 24,
            height: 24,
            child: IconButton(
              key: const ValueKey('tts_mini_play_pause'),
              tooltip: isPlaying ? 'Pause' : 'Play',
              iconSize: 14,
              padding: EdgeInsets.zero,
              icon: PhosphorIcon(
                isPlaying ? PhosphorIconsFill.pause : PhosphorIconsFill.play,
                size: 14,
                color: theme.textPrimary,
              ),
              onPressed: () {
                _expandAndResetTimer();
                if (isPlaying) {
                  ttsNotifier.pause();
                } else {
                  ttsNotifier.play();
                }
              },
            ),
          ),
        ),
        const SizedBox(width: Spacing.xs),

        // Subtle Sentence / Playback Indicator
        Flexible(
          child: Semantics(
            label: hasSentences
                ? 'Sentence ${ttsState.currentSentenceIndex + 1} of ${ttsState.totalSentences}'
                : 'Audio ready',
            excludeSemantics: true,
            child: Text(
              hasSentences
                  ? '${ttsState.currentSentenceIndex + 1}/${ttsState.totalSentences}'
                  : 'TTS',
              key: const ValueKey('tts_mini_sentence_indicator'),
              style: AppTypography.micro.copyWith(
                color: theme.textMuted,
                fontWeight: FontWeight.w600,
                fontSize: 11,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),

        if (isSleepTimerActive) ...[
          const SizedBox(width: 6),
          _MiniSleepTimerIndicator(
            theme: theme,
            isReflowable: widget.isReflowable,
          ),
        ],
      ],
    );
  }

  Widget _buildExpandedPill({
    required ReaderThemeData theme,
    required TtsState ttsState,
    required dynamic ttsNotifier,
    required bool hasInstalledModels,
    required bool isPlaying,
    required bool hasSentences,
    required double currentSpeed,
    required bool isCompact,
    required bool isSleepTimerActive,
  }) {
    final btnWidth = isCompact ? 30.0 : 36.0;
    const btnHeight = 44.0;
    final btnIconSize = isCompact ? 17.0 : 19.0;
    final playWidth = isCompact ? 38.0 : 44.0;
    const playHeight = 44.0;
    final playIconSize = isCompact ? 20.0 : 23.0;
    final trailingWidth = isCompact ? 30.0 : 36.0;
    final gap = isCompact ? 0.0 : Spacing.xxs;
    final divGap = isCompact ? 3.0 : Spacing.xs;
    final showSentenceCounter =
        hasSentences && !(isCompact && isSleepTimerActive);
    final compactButtonStyle = IconButton.styleFrom(
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      padding: EdgeInsets.zero,
      minimumSize: Size.zero,
    );

    return Row(
      key: const ValueKey('tts_expanded_pill'),
      mainAxisSize: MainAxisSize.min,
      children: [
        // Previous Sentence Button
        Semantics(
          button: true,
          enabled: hasSentences && ttsState.currentSentenceIndex > 0,
          label: 'Previous sentence',
          excludeSemantics: true,
          child: IconButton(
            tooltip: 'Previous Sentence',
            style: compactButtonStyle,
            iconSize: btnIconSize,
            padding: EdgeInsets.zero,
            constraints: BoxConstraints(
              minWidth: btnWidth,
              minHeight: btnHeight,
            ),
            icon: PhosphorIcon(
              PhosphorIconsLight.skipBack,
              color: hasSentences && ttsState.currentSentenceIndex > 0
                  ? theme.textPrimary
                  : theme.textMuted.withValues(alpha: 0.4),
            ),
            onPressed: hasSentences && ttsState.currentSentenceIndex > 0
                ? ttsNotifier.previousSentence
                : null,
          ),
        ),
        SizedBox(width: gap),

        // Play / Pause Button
        Semantics(
          button: true,
          label: !hasInstalledModels
              ? 'Download voice model to play audio'
              : (isPlaying ? 'Pause audio' : 'Play audio'),
          excludeSemantics: true,
          child: Container(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: theme.textPrimary.withValues(alpha: 0.08),
            ),
            child: IconButton(
              tooltip: !hasInstalledModels
                  ? 'No TTS engine downloaded.'
                  : (isPlaying ? 'Pause' : 'Play'),
              style: compactButtonStyle,
              iconSize: playIconSize,
              padding: EdgeInsets.zero,
              constraints: BoxConstraints(
                minWidth: playWidth,
                minHeight: playHeight,
              ),
              icon: PhosphorIcon(
                isPlaying ? PhosphorIconsFill.pause : PhosphorIconsFill.play,
                color: !hasInstalledModels
                    ? theme.textMuted.withValues(alpha: 0.4)
                    : theme.textPrimary,
              ),
              onPressed: () {
                AppLogger.d(
                  '>>> [ACTIVE UI BAR] Clicked play button on screen <<<',
                );
                AppLogger.d(
                  '>>> [TTS UI] PLAY BUTTON PRESSED (isPlaying=$isPlaying, hasSentences=$hasSentences, onPlay=${widget.onPlay != null}) <<<',
                );
                if (!hasInstalledModels) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('No TTS engine downloaded.'),
                      duration: Duration(seconds: 2),
                    ),
                  );
                  VoiceManagerScreen.show(context);
                  return;
                }
                if (isPlaying) {
                  ttsNotifier.pause();
                } else {
                  if (ttsState.isPaused) {
                    ttsNotifier.play();
                  } else if (hasSentences && !ttsState.isStopped) {
                    ttsNotifier.play();
                  } else if (widget.onPlay != null) {
                    widget.onPlay!();
                  } else {
                    ttsNotifier.play();
                  }
                }
              },
            ),
          ),
        ),
        SizedBox(width: gap),

        // Next Sentence Button
        Semantics(
          button: true,
          enabled:
              hasSentences &&
              ttsState.currentSentenceIndex + 1 < ttsState.totalSentences,
          label: 'Next sentence',
          excludeSemantics: true,
          child: IconButton(
            tooltip: 'Next Sentence',
            style: compactButtonStyle,
            iconSize: btnIconSize,
            padding: EdgeInsets.zero,
            constraints: BoxConstraints(
              minWidth: btnWidth,
              minHeight: btnHeight,
            ),
            icon: PhosphorIcon(
              PhosphorIconsLight.skipForward,
              color:
                  hasSentences &&
                      ttsState.currentSentenceIndex + 1 <
                          ttsState.totalSentences
                  ? theme.textPrimary
                  : theme.textMuted.withValues(alpha: 0.4),
            ),
            onPressed:
                hasSentences &&
                    ttsState.currentSentenceIndex + 1 < ttsState.totalSentences
                ? ttsNotifier.nextSentence
                : null,
          ),
        ),
        SizedBox(width: gap),

        // Stop Button
        Semantics(
          button: true,
          enabled: !(ttsState.isStopped && !ttsState.isLoadingAudio),
          label: 'Stop audio',
          excludeSemantics: true,
          child: IconButton(
            tooltip: 'Stop',
            style: compactButtonStyle,
            iconSize: btnIconSize,
            padding: EdgeInsets.zero,
            constraints: BoxConstraints(
              minWidth: btnWidth,
              minHeight: btnHeight,
            ),
            icon: PhosphorIcon(
              PhosphorIconsLight.stop,
              color: ttsState.isStopped && !ttsState.isLoadingAudio
                  ? theme.textMuted.withValues(alpha: 0.4)
                  : theme.textPrimary,
            ),
            onPressed: ttsState.isStopped && !ttsState.isLoadingAudio
                ? null
                : ttsNotifier.stop,
          ),
        ),

        if (showSentenceCounter) ...[
          SizedBox(width: divGap),
          Container(width: 1, height: 18, color: theme.borderSubtle),
          SizedBox(width: divGap),

          // Progress Indicator: Sentence X / Total
          Flexible(
            child: Semantics(
              label:
                  'Sentence ${ttsState.currentSentenceIndex + 1} of ${ttsState.totalSentences}',
              excludeSemantics: true,
              child: Text(
                '${ttsState.currentSentenceIndex + 1}/${ttsState.totalSentences}',
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: AppTypography.micro.copyWith(
                  color: theme.textMuted,
                  fontWeight: FontWeight.w600,
                  fontSize: 12,
                ),
              ),
            ),
          ),
        ],

        SizedBox(width: divGap),
        Container(width: 1, height: 18, color: theme.borderSubtle),
        SizedBox(width: divGap),

        // Speech Rate Toggle Button
        Semantics(
          button: true,
          label:
              'Speech rate ${currentSpeed.toStringAsFixed(currentSpeed.truncateToDouble() == currentSpeed ? 0 : 2)} times, tap to change',
          excludeSemantics: true,
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () {
              final nextIndex =
                  (TtsControlBar._speeds.indexWhere(
                        (s) => (s - currentSpeed).abs() < 0.05,
                      ) +
                      1) %
                  TtsControlBar._speeds.length;
              ttsNotifier.setRate(TtsControlBar._speeds[nextIndex]);
            },
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: isCompact ? 4.0 : Spacing.xs,
                vertical: Spacing.xs,
              ),
              child: Text(
                '${currentSpeed.toStringAsFixed(currentSpeed.truncateToDouble() == currentSpeed ? 0 : 2)}x',
                maxLines: 1,
                softWrap: false,
                style: AppTypography.micro.copyWith(
                  color: theme.textPrimary,
                  fontWeight: FontWeight.w700,
                  fontSize: 12,
                ),
              ),
            ),
          ),
        ),

        SizedBox(width: gap),

        // Sleep Timer Button & Active Countdown Badge
        _SleepTimerButton(
          key: _sleepTimerButtonKey,
          theme: theme,
          isReflowable: widget.isReflowable,
          isCompact: isCompact,
          btnIconSize: btnIconSize,
          trailingWidth: trailingWidth,
          btnHeight: btnHeight,
          compactButtonStyle: compactButtonStyle,
          onPressed: _openSleepTimerPicker,
        ),

        SizedBox(width: gap),

        // Voice Manager / Settings Button
        Semantics(
          button: true,
          label: 'Voice settings',
          excludeSemantics: true,
          child: IconButton(
            tooltip: 'Voice Settings',
            style: compactButtonStyle,
            iconSize: btnIconSize,
            padding: EdgeInsets.zero,
            constraints: BoxConstraints(
              minWidth: trailingWidth,
              minHeight: btnHeight,
            ),
            icon: PhosphorIcon(
              PhosphorIconsLight.waveform,
              color: theme.accent,
            ),
            onPressed: () {
              VoiceManagerScreen.show(context);
            },
          ),
        ),

        SizedBox(width: gap),

        // Close / Dismiss Control Bar Button
        Semantics(
          button: true,
          label: 'Close audio controls',
          excludeSemantics: true,
          child: IconButton(
            tooltip: 'Close TTS Bar',
            style: compactButtonStyle,
            iconSize: isCompact ? 18.0 : 17.0,
            padding: EdgeInsets.zero,
            constraints: BoxConstraints(
              minWidth: trailingWidth,
              minHeight: btnHeight,
            ),
            icon: PhosphorIcon(PhosphorIconsLight.x, color: theme.textMuted),
            onPressed: () {
              ttsNotifier.stop();
              widget.onClose();
            },
          ),
        ),
      ],
    );
  }
}

class _SleepTimerButton extends ConsumerWidget {
  const _SleepTimerButton({
    super.key,
    required this.theme,
    required this.isReflowable,
    required this.isCompact,
    required this.btnIconSize,
    required this.trailingWidth,
    required this.btnHeight,
    required this.compactButtonStyle,
    required this.onPressed,
  });

  final ReaderThemeData theme;
  final bool isReflowable;
  final bool isCompact;
  final double btnIconSize;
  final double trailingWidth;
  final double btnHeight;
  final ButtonStyle compactButtonStyle;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final timerState = ref.watch(ttsSleepTimerProvider);
    final notifier = ref.read(ttsSleepTimerProvider.notifier);

    if (!timerState.isActive) {
      return Semantics(
        button: true,
        label: 'Sleep timer',
        excludeSemantics: true,
        child: IconButton(
          key: const ValueKey('tts_sleep_timer_button'),
          tooltip: 'Sleep Timer',
          style: compactButtonStyle,
          iconSize: btnIconSize,
          padding: EdgeInsets.zero,
          constraints: BoxConstraints(
            minWidth: trailingWidth,
            minHeight: btnHeight,
          ),
          icon: PhosphorIcon(PhosphorIconsLight.moon, color: theme.textPrimary),
          onPressed: onPressed,
        ),
      );
    }

    return Semantics(
      button: true,
      label: timerState.isEndOfUnit
          ? 'Sleep timer active, end of ${isReflowable ? 'chapter' : 'page'}'
          : 'Sleep timer active',
      child: Tooltip(
        message: 'Sleep Timer',
        child: InkWell(
          key: const ValueKey('tts_sleep_timer_button'),
          borderRadius: BorderRadius.circular(14),
          onTap: onPressed,
          child: Container(
            constraints: const BoxConstraints(minHeight: 30),
            padding: EdgeInsets.symmetric(
              horizontal: isCompact ? 7 : 9,
              vertical: 4,
            ),
          decoration: BoxDecoration(
            color: theme.accent.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: theme.accent.withValues(alpha: 0.35),
              width: 1,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              PhosphorIcon(
                PhosphorIconsFill.moon,
                size: isCompact ? 13 : 14,
                color: theme.accent,
              ),
              const SizedBox(width: 4),
              if (timerState.isEndOfUnit)
                Text(
                  isReflowable ? 'End of Ch.' : 'End of Pg.',
                  key: const ValueKey('tts_sleep_timer_badge'),
                  maxLines: 1,
                  softWrap: false,
                  style: AppTypography.micro.copyWith(
                    color: theme.accent,
                    fontWeight: FontWeight.w700,
                    fontSize: 11,
                  ),
                )
              else
                ValueListenableBuilder<Duration?>(
                  valueListenable: notifier.remainingListenable,
                  builder: (context, remaining, _) {
                    final label = timerState.isAwaitingSentenceEnd
                        ? '00:00'
                        : formatSleepTimerDuration(
                            remaining ??
                                timerState.pausedRemaining ??
                                Duration.zero,
                          );
                    return Text(
                      label,
                      key: const ValueKey('tts_sleep_timer_badge'),
                      maxLines: 1,
                      softWrap: false,
                      style: AppTypography.micro.copyWith(
                        color: theme.accent,
                        fontWeight: FontWeight.w700,
                        fontSize: 11,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    );
                  },
                ),
            ],
          ),
        ),
      ),
      ),
    );
  }
}

class _MiniSleepTimerIndicator extends ConsumerWidget {
  const _MiniSleepTimerIndicator({
    required this.theme,
    required this.isReflowable,
  });

  final ReaderThemeData theme;
  final bool isReflowable;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final timerState = ref.watch(ttsSleepTimerProvider);
    final notifier = ref.read(ttsSleepTimerProvider.notifier);

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        PhosphorIcon(
          PhosphorIconsFill.moon,
          size: 11,
          color: theme.accent,
        ),
        const SizedBox(width: 2),
        if (timerState.isEndOfUnit)
          Text(
            isReflowable ? 'Ch.' : 'Pg.',
            style: AppTypography.micro.copyWith(
              color: theme.accent,
              fontWeight: FontWeight.w700,
              fontSize: 10,
            ),
          )
        else
          ValueListenableBuilder<Duration?>(
            valueListenable: notifier.remainingListenable,
            builder: (context, remaining, _) {
              final label = timerState.isAwaitingSentenceEnd
                  ? '00:00'
                  : formatSleepTimerDuration(
                      remaining ?? timerState.pausedRemaining ?? Duration.zero,
                    );
              return Text(
                label,
                style: AppTypography.micro.copyWith(
                  color: theme.accent,
                  fontWeight: FontWeight.w700,
                  fontSize: 10,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              );
            },
          ),
      ],
    );
  }
}
