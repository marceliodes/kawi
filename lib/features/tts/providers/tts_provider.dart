import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/utils/logger.dart';
import '../../reader/providers/reader_settings_provider.dart';
import '../models/tts_models.dart';
import '../services/audio_playback_service.dart';
import '../services/tts_acceleration_guard.dart';
import 'voice_manager_provider.dart';

/// Standalone reactive notifier mirroring active TTS engine telemetry
/// (backend EP, init latency, rolling median RTF, fallback reason) without
/// forcing lightweight consumers like `AboutTab` to instantiate `AudioPlayer`.
class TtsTelemetryNotifier extends Notifier<TtsTelemetrySnapshot> {
  ValueNotifier<TtsTelemetrySnapshot>? _boundNotifier;
  VoidCallback? _boundListener;
  Future<void> Function()? _onResetBlacklist;

  @override
  TtsTelemetrySnapshot build() {
    ref.onDispose(_detach);
    return const TtsTelemetrySnapshot();
  }

  void attach(
    ValueNotifier<TtsTelemetrySnapshot> notifier, {
    Future<void> Function()? onResetBlacklist,
  }) {
    if (identical(_boundNotifier, notifier) &&
        _onResetBlacklist == onResetBlacklist) {
      return;
    }
    _detach();
    _boundNotifier = notifier;
    _onResetBlacklist = onResetBlacklist;
    _boundListener = () {
      state = notifier.value;
    };
    notifier.addListener(_boundListener!);
    state = notifier.value;
  }

  /// Clears persisted EP blacklist state safely even if the audio playback
  /// service has not been instantiated yet.
  Future<void> resetBlacklist() async {
    final handler = _onResetBlacklist;
    if (handler != null) {
      await handler();
    } else {
      await TtsAccelerationGuard.clearPersistedFiles();
      state = state.copyWith(
        hasBlacklistedEp: false,
        blacklistedEps: const [],
        clearFallbackReason: true,
      );
    }
    ref.invalidate(ttsPersistedBlacklistedEpsProvider);
  }

  void _detach() {
    if (_boundNotifier != null && _boundListener != null) {
      _boundNotifier!.removeListener(_boundListener!);
    }
    _boundNotifier = null;
    _boundListener = null;
    _onResetBlacklist = null;
  }
}

final ttsTelemetryProvider =
    NotifierProvider<TtsTelemetryNotifier, TtsTelemetrySnapshot>(
      TtsTelemetryNotifier.new,
    );

/// Reads persisted blacklisted EPs asynchronously from `tts_ep_blacklist.json`
/// without instantiating [AudioPlaybackService] or `AudioPlayer`.
final ttsPersistedBlacklistedEpsProvider = FutureProvider<List<String>>((ref) {
  return TtsAccelerationGuard.readPersistedBlacklistedEps();
});

/// Provider for the singleton [AudioPlaybackService].
final ttsServiceProvider = Provider<AudioPlaybackService>((ref) {
  final service = AudioPlaybackService();
  var disposed = false;

  final initialMode = ref.read(readerSettingsProvider).ttsAccelerationMode;
  service.setAccelerationMode(initialMode);

  ref.listen<TtsAccelerationMode>(
    readerSettingsProvider.select((s) => s.ttsAccelerationMode),
    (_, next) {
      service.setAccelerationMode(next);
    },
  );

  Future.microtask(() {
    if (!disposed) {
      ref
          .read(ttsTelemetryProvider.notifier)
          .attach(
            service.telemetryNotifier,
            onResetBlacklist: service.resetAccelerationBlacklist,
          );
    }
  });

  ref.onDispose(() {
    disposed = true;
    service.dispose();
  });
  return service;
});

/// Notifier exposing reactive [TtsState] to the UI.
class TtsStateNotifier extends Notifier<TtsState> {
  @override
  TtsState build() {
    final service = ref.watch(ttsServiceProvider);
    var disposed = false;

    void listener() {
      state = service.stateNotifier.value;
    }

    service.stateNotifier.addListener(listener);
    Future.microtask(() {
      if (!disposed) {
        ref
            .read(ttsTelemetryProvider.notifier)
            .attach(
              service.telemetryNotifier,
              onResetBlacklist: service.resetAccelerationBlacklist,
            );
      }
    });
    ref.onDispose(() {
      disposed = true;
      service.stateNotifier.removeListener(listener);
    });

    return service.currentState;
  }

  void loadText(String text, {int startSentenceIndex = 0}) {
    AppLogger.d('>>> [TTS NOTIFIER] loadText (${text.length} chars) <<<');
    ref
        .read(ttsServiceProvider)
        .loadText(text, startSentenceIndex: startSentenceIndex);
  }

  void loadChunks(List<SentenceChunk> chunks, {int startSentenceIndex = 0}) {
    AppLogger.d('>>> [TTS NOTIFIER] loadChunks (${chunks.length} chunks) <<<');
    ref
        .read(ttsServiceProvider)
        .loadChunks(chunks, startSentenceIndex: startSentenceIndex);
  }

  void speak(String text, {int startSentenceIndex = 0}) {
    AppLogger.d('>>> [TTS NOTIFIER] speak (${text.length} chars) <<<');
    final activeVoice = ref.read(voiceManagerProvider).activeVoice;
    if (activeVoice != null) {
      ref.read(ttsServiceProvider).setActiveVoice(activeVoice);
    }
    ref
        .read(ttsServiceProvider)
        .speak(text, startSentenceIndex: startSentenceIndex);
  }

  void speakChunks(List<SentenceChunk> chunks, {int startSentenceIndex = 0}) {
    AppLogger.d(
      '>>> [TTS NOTIFIER] speakChunks (${chunks.length} chunks, start: $startSentenceIndex) <<<',
    );
    final activeVoice = ref.read(voiceManagerProvider).activeVoice;
    if (activeVoice != null) {
      ref.read(ttsServiceProvider).setActiveVoice(activeVoice);
    }
    ref
        .read(ttsServiceProvider)
        .speakChunks(chunks, startSentenceIndex: startSentenceIndex);
  }

  void play() {
    AppLogger.d('>>> [TTS NOTIFIER] play() <<<');
    final activeVoice = ref.read(voiceManagerProvider).activeVoice;
    if (activeVoice != null) {
      ref.read(ttsServiceProvider).setActiveVoice(activeVoice);
    }
    ref.read(ttsServiceProvider).play();
  }

  void pause() {
    AppLogger.d('>>> [TTS NOTIFIER] pause() <<<');
    ref.read(ttsServiceProvider).pause();
  }

  void stop() {
    AppLogger.d('>>> [TTS NOTIFIER] stop() <<<');
    ref.read(ttsServiceProvider).stop();
  }

  void nextSentence() {
    ref.read(ttsServiceProvider).nextSentence();
  }

  void previousSentence() {
    ref.read(ttsServiceProvider).previousSentence();
  }

  void seekSentence(int index) {
    ref.read(ttsServiceProvider).seekSentence(index);
  }

  void setRate(double rate) {
    ref.read(ttsServiceProvider).setSpeechRate(rate);
  }

  void setPitch(double pitch) {
    ref.read(ttsServiceProvider).setPitch(pitch);
  }
}

final ttsStateProvider = NotifierProvider<TtsStateNotifier, TtsState>(
  TtsStateNotifier.new,
);
