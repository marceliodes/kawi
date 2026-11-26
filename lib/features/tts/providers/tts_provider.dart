import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/utils/logger.dart';
import '../models/tts_models.dart';
import '../services/audio_playback_service.dart';
import 'voice_manager_provider.dart';

/// Provider for the singleton [AudioPlaybackService].
final ttsServiceProvider = Provider<AudioPlaybackService>((ref) {
  final service = AudioPlaybackService();
  ref.onDispose(service.dispose);
  return service;
});

/// Alias provider for readability.
final audioPlaybackServiceProvider = ttsServiceProvider;

/// Notifier exposing reactive [TtsState] to the UI.
class TtsStateNotifier extends Notifier<TtsState> {
  @override
  TtsState build() {
    final service = ref.watch(ttsServiceProvider);

    void listener() {
      state = service.stateNotifier.value;
    }

    service.stateNotifier.addListener(listener);
    ref.onDispose(() {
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

/// Alias provider for ttsStateProvider to support ttsNotifierProvider naming.
final ttsNotifierProvider = ttsStateProvider;

/// Alias provider for ttsStateProvider.
final ttsProvider = ttsStateProvider;

/// Stream provider for word boundary events for fine-grained highlighting.
final ttsWordBoundaryProvider = StreamProvider.autoDispose<WordBoundaryEvent>((
  ref,
) {
  final service = ref.watch(ttsServiceProvider);
  return service.wordBoundaryStream;
});

/// Listenable exposing the active spoken word anchor without rebuilding unrelated widgets.
final ttsActiveWordListenableProvider =
    Provider<ValueListenable<ActiveWordHighlight?>>((ref) {
      return ref.watch(ttsServiceProvider).activeWordNotifier;
    });
