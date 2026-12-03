import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:phosphoricons_flutter/phosphoricons_flutter.dart';

import '../../../core/theme/reader_theme.dart';
import '../../../core/theme/spacing.dart';
import '../../../core/theme/typography.dart';
import '../../../core/utils/logger.dart';
import '../../tts/models/tts_models.dart';
import '../../tts/providers/tts_provider.dart';
import '../../tts/providers/voice_manager_provider.dart';
import '../../tts/screens/voice_manager_screen.dart';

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
  });

  final VoidCallback onClose;
  final VoidCallback? onPlay;
  final ValueListenable<int>? collapseTrigger;

  static const List<double> _speeds = [0.75, 1.0, 1.25, 1.5, 2.0];

  @override
  ConsumerState<TtsControlBar> createState() => _TtsControlBarState();
}

class _TtsControlBarState extends ConsumerState<TtsControlBar> {
  bool _isCollapsed = false;
  Timer? _inactivityTimer;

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
    _inactivityTimer?.cancel();
    _inactivityTimer = Timer(_inactivityDuration, () {
      if (!mounted) return;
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
    final ttsState = ref.watch(ttsStateProvider);
    final ttsNotifier = ref.read(ttsNotifierProvider.notifier);
    final hasInstalledModels = ref.watch(hasInstalledTtsModelsProvider);

    final isPlaying = ttsState.isPlaying;
    final hasSentences = ttsState.totalSentences > 0;
    final currentSpeed = ttsState.speechRate;

    final isCompact = MediaQuery.sizeOf(context).width < 420.0;
    final maxPillWidth = (MediaQuery.sizeOf(context).width - 16.0).clamp(
      240.0,
      560.0,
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
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 250),
                curve: Curves.easeInOutCubic,
                height: _isCollapsed ? 36.0 : (isCompact ? 56.0 : 52.0),
                padding: _isCollapsed
                    ? const EdgeInsets.symmetric(
                        horizontal: Spacing.sm,
                        vertical: 2.0,
                      )
                    : EdgeInsets.symmetric(
                        horizontal: isCompact ? 6.0 : Spacing.md,
                        vertical: Spacing.xs,
                      ),
              decoration: BoxDecoration(
                color: theme.bgCard.withValues(alpha: 0.96),
                borderRadius: BorderRadius.circular(_isCollapsed ? 18.0 : 32.0),
                border: Border.all(color: theme.borderSubtle, width: 1.2),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.12),
                    blurRadius: 16,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 250),
                switchInCurve: Curves.easeInOutCubic,
                switchOutCurve: Curves.easeInOutCubic,
                child: _isCollapsed
                    ? SizedBox(
                        width: 130.0,
                        child: _buildMiniCapsule(
                          theme: theme,
                          ttsState: ttsState,
                          ttsNotifier: ttsNotifier,
                          isPlaying: isPlaying,
                          hasSentences: hasSentences,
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
                      ),
              ),
            ),
          ),
        ),
        ),
      ),
    );
  }

  Widget _buildMiniCapsule({
    required ReaderThemeData theme,
    required TtsState ttsState,
    required dynamic ttsNotifier,
    required bool isPlaying,
    required bool hasSentences,
  }) {
    return Row(
      key: const ValueKey('tts_mini_capsule'),
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        // Compact Play / Pause Button
        SizedBox(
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
        const SizedBox(width: Spacing.xs),

        // Subtle Sentence / Playback Indicator
        Flexible(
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
  }) {
    final btnWidth = isCompact ? 34.0 : 36.0;
    final btnHeight = 44.0;
    final btnIconSize = isCompact ? 18.0 : 19.0;
    final playWidth = isCompact ? 42.0 : 44.0;
    final playHeight = 44.0;
    final playIconSize = isCompact ? 22.0 : 23.0;
    final trailingWidth = isCompact ? 34.0 : 36.0;
    final gap = isCompact ? 0.0 : Spacing.xxs;
    final divGap = isCompact ? 3.0 : Spacing.xs;
    final compactButtonStyle = IconButton.styleFrom(
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      padding: EdgeInsets.zero,
    );

    return Row(
      key: const ValueKey('tts_expanded_pill'),
      mainAxisSize: MainAxisSize.min,
      children: [
        // Previous Sentence Button
        IconButton(
          tooltip: 'Previous Sentence',
          style: compactButtonStyle,
          iconSize: btnIconSize,
          padding: EdgeInsets.zero,
          constraints: BoxConstraints(minWidth: btnWidth, minHeight: btnHeight),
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
        SizedBox(width: gap),

        // Play / Pause Button
        Container(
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
        SizedBox(width: gap),

        // Next Sentence Button
        IconButton(
          tooltip: 'Next Sentence',
          style: compactButtonStyle,
          iconSize: btnIconSize,
          padding: EdgeInsets.zero,
          constraints: BoxConstraints(minWidth: btnWidth, minHeight: btnHeight),
          icon: PhosphorIcon(
            PhosphorIconsLight.skipForward,
            color:
                hasSentences &&
                    ttsState.currentSentenceIndex + 1 < ttsState.totalSentences
                ? theme.textPrimary
                : theme.textMuted.withValues(alpha: 0.4),
          ),
          onPressed:
              hasSentences &&
                  ttsState.currentSentenceIndex + 1 < ttsState.totalSentences
              ? ttsNotifier.nextSentence
              : null,
        ),
        SizedBox(width: gap),

        // Stop Button
        IconButton(
          tooltip: 'Stop',
          style: compactButtonStyle,
          iconSize: btnIconSize,
          padding: EdgeInsets.zero,
          constraints: BoxConstraints(minWidth: btnWidth, minHeight: btnHeight),
          icon: PhosphorIcon(
            PhosphorIconsLight.stop,
            color: ttsState.isStopped
                ? theme.textMuted.withValues(alpha: 0.4)
                : theme.textPrimary,
          ),
          onPressed: ttsState.isStopped ? null : ttsNotifier.stop,
        ),

        if (hasSentences) ...[
          SizedBox(width: divGap),
          Container(width: 1, height: 18, color: theme.borderSubtle),
          SizedBox(width: divGap),

          // Progress Indicator: Sentence X / Total
          Flexible(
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
        ],

        SizedBox(width: divGap),
        Container(width: 1, height: 18, color: theme.borderSubtle),
        SizedBox(width: divGap),

        // Speech Rate Toggle Button
        InkWell(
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

        SizedBox(width: gap),

        // Voice Manager / Settings Button
        IconButton(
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

        SizedBox(width: gap),

        // Close / Dismiss Control Bar Button
        IconButton(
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
      ],
    );
  }
}
