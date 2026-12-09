import 'package:flutter/foundation.dart';

/// Sleep timer operating modes.
enum TtsSleepTimerMode { off, fixedDuration, endOfUnit }

/// Standard fixed-duration presets for the TTS sleep timer.
const List<Duration> kSleepTimerPresets = <Duration>[
  Duration(minutes: 15),
  Duration(minutes: 30),
  Duration(minutes: 45),
  Duration(minutes: 60),
];

/// Increment applied by the quick-extend (+5 min) button.
const Duration kSleepTimerExtendStep = Duration(minutes: 5);

/// Immutable state for the TTS sleep timer.
@immutable
class TtsSleepTimerState {
  const TtsSleepTimerState({
    this.mode = TtsSleepTimerMode.off,
    this.targetEndTime,
    this.pausedRemaining,
    this.isAwaitingSentenceEnd = false,
    this.armedDocumentId,
  });

  final TtsSleepTimerMode mode;
  final DateTime? targetEndTime;
  final Duration? pausedRemaining;
  final bool isAwaitingSentenceEnd;
  final String? armedDocumentId;

  bool get isActive => mode != TtsSleepTimerMode.off;
  bool get isFixedDuration => mode == TtsSleepTimerMode.fixedDuration;
  bool get isEndOfUnit => mode == TtsSleepTimerMode.endOfUnit;
  bool get isCountingDown =>
      mode == TtsSleepTimerMode.fixedDuration &&
      targetEndTime != null &&
      !isAwaitingSentenceEnd;

  /// Computes remaining duration at [now] for fixed-duration timers.
  Duration? remainingAt(DateTime now) {
    if (mode != TtsSleepTimerMode.fixedDuration) return null;
    if (isAwaitingSentenceEnd) return Duration.zero;
    if (targetEndTime == null) return pausedRemaining;
    final diff = targetEndTime!.difference(now);
    return diff.isNegative ? Duration.zero : diff;
  }

  TtsSleepTimerState copyWith({
    TtsSleepTimerMode? mode,
    DateTime? targetEndTime,
    bool clearTargetEndTime = false,
    Duration? pausedRemaining,
    bool clearPausedRemaining = false,
    bool? isAwaitingSentenceEnd,
    String? armedDocumentId,
    bool clearArmedDocumentId = false,
  }) {
    return TtsSleepTimerState(
      mode: mode ?? this.mode,
      targetEndTime: clearTargetEndTime
          ? null
          : (targetEndTime ?? this.targetEndTime),
      pausedRemaining: clearPausedRemaining
          ? null
          : (pausedRemaining ?? this.pausedRemaining),
      isAwaitingSentenceEnd:
          isAwaitingSentenceEnd ?? this.isAwaitingSentenceEnd,
      armedDocumentId: clearArmedDocumentId
          ? null
          : (armedDocumentId ?? this.armedDocumentId),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TtsSleepTimerState &&
          runtimeType == other.runtimeType &&
          mode == other.mode &&
          targetEndTime == other.targetEndTime &&
          pausedRemaining == other.pausedRemaining &&
          isAwaitingSentenceEnd == other.isAwaitingSentenceEnd &&
          armedDocumentId == other.armedDocumentId;

  @override
  int get hashCode => Object.hash(
    mode,
    targetEndTime,
    pausedRemaining,
    isAwaitingSentenceEnd,
    armedDocumentId,
  );
}

/// Formats a remaining sleep timer [Duration] as `MM:SS` using ceiling seconds.
String formatSleepTimerDuration(Duration duration) {
  final totalSeconds = duration <= Duration.zero
      ? 0
      : (duration.inMilliseconds + 999) ~/ 1000;
  final minutes = totalSeconds ~/ 60;
  final seconds = totalSeconds % 60;
  final minStr = minutes.toString().padLeft(2, '0');
  final secStr = seconds.toString().padLeft(2, '0');
  return '$minStr:$secStr';
}
