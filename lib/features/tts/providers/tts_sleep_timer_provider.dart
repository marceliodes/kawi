import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/tts_models.dart';
import '../models/tts_sleep_timer_state.dart';
import '../services/audio_playback_service.dart';
import 'tts_provider.dart';
import 'tts_session_provider.dart';

/// Injectable clock for deterministic sleep-timer tests.
final sleepTimerClockProvider = Provider<Clock>((ref) => const Clock());

/// Manages TTS sleep timer state, countdown lifecycle, and graceful pause hooks.
class TtsSleepTimerNotifier extends Notifier<TtsSleepTimerState> {
  Timer? _expirationTimer;
  Timer? _tickTimer;
  final ValueNotifier<Duration?> _remainingNotifier = ValueNotifier<Duration?>(
    null,
  );
  AudioPlaybackService? _service;
  TtsPlaybackState _lastPlaybackState = TtsPlaybackState.stopped;

  /// Lightweight listenable emitting remaining duration every second while
  /// counting down, avoiding rebuilds of unrelated widgets.
  ValueListenable<Duration?> get remainingListenable => _remainingNotifier;

  Clock get _clock => ref.read(sleepTimerClockProvider);

  @override
  TtsSleepTimerState build() {
    final service = ref.watch(ttsServiceProvider);
    _service = service;
    _lastPlaybackState = ref.read(ttsStateProvider).playbackState;

    service.bindSleepTimerCallbacks(
      shouldGracefullyPauseNow: _shouldGracefullyPauseNow,
      onGracefulPauseCompleted: _handleGracefulPauseCompleted,
    );

    ref.listen<TtsState>(ttsStateProvider, (previous, next) {
      _handleTtsStateChanged(next);
    });

    ref.onDispose(() {
      _cancelTimers();
      service.bindSleepTimerCallbacks();
      _remainingNotifier.dispose();
    });

    return const TtsSleepTimerState();
  }

  /// Arms a fixed-duration timer (e.g., 15, 30, 45, or 60 minutes).
  void setFixedDuration(Duration duration, {String? documentId}) {
    if (duration <= Duration.zero) {
      cancel();
      return;
    }

    _cancelTimers();
    _service?.cancelPauseAfterCurrentSentence();

    final ttsState = ref.read(ttsStateProvider);
    final resolvedDocId =
        documentId ?? ref.read(ttsSessionProvider).activeDocument?.id;

    if (ttsState.isPlaying) {
      final targetEnd = _clock.now().add(duration);
      state = TtsSleepTimerState(
        mode: TtsSleepTimerMode.fixedDuration,
        targetEndTime: targetEnd,
        armedDocumentId: resolvedDocId,
      );
      _scheduleFixedTimers(duration);
    } else {
      state = TtsSleepTimerState(
        mode: TtsSleepTimerMode.fixedDuration,
        pausedRemaining: duration,
        armedDocumentId: resolvedDocId,
      );
    }
    _syncRemainingNotifier();
  }

  /// Extends an active fixed-duration timer by [delta] (default +5 min).
  void extendBy([Duration delta = kSleepTimerExtendStep]) {
    if (state.mode != TtsSleepTimerMode.fixedDuration || delta <= Duration.zero) {
      return;
    }

    if (state.isAwaitingSentenceEnd) {
      _service?.cancelPauseAfterCurrentSentence();
      final ttsState = ref.read(ttsStateProvider);
      if (ttsState.isPlaying) {
        final targetEnd = _clock.now().add(delta);
        state = state.copyWith(
          targetEndTime: targetEnd,
          clearPausedRemaining: true,
          isAwaitingSentenceEnd: false,
        );
        _scheduleFixedTimers(delta);
      } else {
        state = state.copyWith(
          clearTargetEndTime: true,
          pausedRemaining: delta,
          isAwaitingSentenceEnd: false,
        );
      }
      _syncRemainingNotifier();
      return;
    }

    if (state.targetEndTime != null) {
      final now = _clock.now();
      final baseRemaining = state.targetEndTime!.difference(now);
      final clampedBase = baseRemaining.isNegative
          ? Duration.zero
          : baseRemaining;
      final nextRemaining = clampedBase + delta;
      final nextEnd = now.add(nextRemaining);
      state = state.copyWith(targetEndTime: nextEnd);
      _scheduleFixedTimers(nextRemaining);
      _syncRemainingNotifier();
      return;
    }

    final currentPaused = state.pausedRemaining ?? Duration.zero;
    state = state.copyWith(pausedRemaining: currentPaused + delta);
    _syncRemainingNotifier();
  }

  /// Arms the End of Chapter / End of Current Page sleep timer.
  void setEndOfUnit({String? documentId}) {
    _cancelTimers();
    _service?.cancelPauseAfterCurrentSentence();

    final resolvedDocId =
        documentId ?? ref.read(ttsSessionProvider).activeDocument?.id;
    state = TtsSleepTimerState(
      mode: TtsSleepTimerMode.endOfUnit,
      armedDocumentId: resolvedDocId,
    );
    _syncRemainingNotifier();
  }

  /// Cancels any active sleep timer and resets to [TtsSleepTimerMode.off].
  void cancel() {
    _cancelTimers();
    _service?.cancelPauseAfterCurrentSentence();
    if (state.mode != TtsSleepTimerMode.off) {
      state = const TtsSleepTimerState();
    }
    _syncRemainingNotifier();
  }

  /// Cancels the timer on reader exit unless background TTS continues playing.
  void cancelOnReaderExit(String documentId) {
    final session = ref.read(ttsSessionProvider);
    final ttsState = ref.read(ttsStateProvider);
    final continuesInBackground =
        session.activeDocument?.id == documentId &&
        (ttsState.isPlaying || ttsState.isPaused);
    if (continuesInBackground) {
      return;
    }
    if (state.armedDocumentId == null || state.armedDocumentId == documentId) {
      cancel();
    }
  }

  /// Reconciles the target end timestamp with the wall clock (e.g., on resume).
  void syncWithClock() {
    if (!state.isCountingDown) {
      _syncRemainingNotifier();
      return;
    }
    final remaining = state.remainingAt(_clock.now());
    if (remaining == null) return;
    if (remaining <= Duration.zero) {
      _onDeadlineReached();
    } else {
      _scheduleFixedTimers(remaining);
      _syncRemainingNotifier();
    }
  }

  /// Called by [TtsSessionNotifier] when a chapter or page finishes.
  ///
  /// Returns `true` and resets the timer if playback should stop at this
  /// boundary instead of advancing to the next chapter/page.
  bool consumeChapterBoundaryStop() {
    if (state.mode == TtsSleepTimerMode.endOfUnit ||
        state.isAwaitingSentenceEnd) {
      _cancelTimers();
      _service?.cancelPauseAfterCurrentSentence();
      state = const TtsSleepTimerState();
      _syncRemainingNotifier();
      return true;
    }
    return false;
  }

  bool _shouldGracefullyPauseNow() {
    if (state.mode != TtsSleepTimerMode.fixedDuration) return false;
    if (state.isAwaitingSentenceEnd) return true;
    final target = state.targetEndTime;
    if (target == null) return false;
    return !_clock.now().isBefore(target);
  }

  void _handleGracefulPauseCompleted(int nextSentenceIndex) {
    _cancelTimers();
    if (state.mode != TtsSleepTimerMode.off) {
      state = const TtsSleepTimerState();
    }
    _syncRemainingNotifier();
    unawaited(
      ref
          .read(ttsSessionProvider.notifier)
          .persistCurrentProgress(sentenceIndex: nextSentenceIndex),
    );
  }

  void _handleTtsStateChanged(TtsState next) {
    final prevPlayback = _lastPlaybackState;
    _lastPlaybackState = next.playbackState;

    if (prevPlayback != TtsPlaybackState.paused &&
        next.playbackState == TtsPlaybackState.paused) {
      if (state.isAwaitingSentenceEnd) {
        cancel();
        return;
      }
      if (state.mode == TtsSleepTimerMode.fixedDuration &&
          state.targetEndTime != null) {
        final remaining = state.remainingAt(_clock.now()) ?? Duration.zero;
        _cancelTimers();
        if (remaining <= Duration.zero) {
          state = const TtsSleepTimerState();
        } else {
          state = state.copyWith(
            clearTargetEndTime: true,
            pausedRemaining: remaining,
          );
        }
        _syncRemainingNotifier();
      }
      return;
    }

    if (prevPlayback != TtsPlaybackState.playing &&
        next.playbackState == TtsPlaybackState.playing) {
      if (state.mode == TtsSleepTimerMode.fixedDuration &&
          state.targetEndTime == null &&
          state.pausedRemaining != null) {
        final remaining = state.pausedRemaining!;
        final targetEnd = _clock.now().add(remaining);
        state = state.copyWith(
          targetEndTime: targetEnd,
          clearPausedRemaining: true,
        );
        _scheduleFixedTimers(remaining);
        _syncRemainingNotifier();
      }
      return;
    }

    if (prevPlayback != TtsPlaybackState.stopped &&
        next.playbackState == TtsPlaybackState.stopped) {
      final isAdvancing = ref.read(ttsSessionProvider.notifier).isAdvancingChapter;
      if (!isAdvancing) {
        cancel();
      }
    }
  }

  void _scheduleFixedTimers(Duration remaining) {
    _cancelTimers();
    if (remaining <= Duration.zero) {
      _onDeadlineReached();
      return;
    }

    _expirationTimer = Timer(remaining, _onDeadlineReached);
    _tickTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!ref.mounted) {
        _cancelTimers();
        return;
      }
      final currentRemaining = state.remainingAt(_clock.now());
      if (currentRemaining == null || currentRemaining <= Duration.zero) {
        _onDeadlineReached();
        return;
      }
      _remainingNotifier.value = currentRemaining;
    });
  }

  void _onDeadlineReached() {
    _cancelTimers();
    if (!ref.mounted || state.mode != TtsSleepTimerMode.fixedDuration) return;

    final ttsState = ref.read(ttsStateProvider);
    if (!ttsState.isPlaying) {
      cancel();
      return;
    }

    state = state.copyWith(
      clearTargetEndTime: true,
      clearPausedRemaining: true,
      isAwaitingSentenceEnd: true,
    );
    _syncRemainingNotifier();
    _service?.requestPauseAfterCurrentSentence();
  }

  void _syncRemainingNotifier() {
    _remainingNotifier.value = state.remainingAt(_clock.now());
  }

  void _cancelTimers() {
    _expirationTimer?.cancel();
    _expirationTimer = null;
    _tickTimer?.cancel();
    _tickTimer = null;
  }
}

final ttsSleepTimerProvider =
    NotifierProvider<TtsSleepTimerNotifier, TtsSleepTimerState>(
      TtsSleepTimerNotifier.new,
    );
