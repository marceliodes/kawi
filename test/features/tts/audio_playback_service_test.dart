import 'dart:async';
import 'dart:isolate';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/utils/wav_encoder.dart';
import 'package:kawi/features/reader/models/reading_anchor.dart';
import 'package:kawi/features/tts/models/tts_models.dart';
import 'package:kawi/features/tts/services/audio_playback_service.dart';
import 'package:kawi/features/tts/services/tts_engine_bridge.dart';
import 'package:kawi/features/tts/services/tts_isolate_worker.dart';

class _SlowSecondSentenceBridge extends MockTtsEngineBridge {
  @override
  Future<void> speak(
    String text, {
    double rate = 1.0,
    double pitch = 1.0,
    List<WordOffsetSpan> wordSpans = const [],
    bool Function()? isCancelled,
    required WordBoundaryCallback onWordBoundary,
    required UtteranceDoneCallback onDone,
    AudioBufferCallback? onAudioBuffer,
    AudioBytesCallback? onAudioBytes,
  }) async {
    if (text.contains('Sentence 1')) {
      await Future<void>.delayed(const Duration(milliseconds: 260));
      if (isCancelled?.call() == true) return;
    }
    return super.speak(
      text,
      rate: rate,
      pitch: pitch,
      wordSpans: wordSpans,
      isCancelled: isCancelled,
      onWordBoundary: onWordBoundary,
      onDone: onDone,
      onAudioBuffer: onAudioBuffer,
      onAudioBytes: onAudioBytes,
    );
  }
}

void _slowWorkerEntryPoint(SendPort mainSendPort) {
  TtsIsolateWorker.entryPointWithBridge(_SlowSecondSentenceBridge.new)(
    mainSendPort,
  );
}

class FakeAudioPlayer extends Fake implements AudioPlayer {
  BytesSource? playedSource;
  DeviceFileSource? playedDeviceFileSource;
  Source? lastSource;
  bool isPlaying = false;
  bool isPaused = false;
  final StreamController<void> _completeController =
      StreamController<void>.broadcast();
  final StreamController<Duration> _positionController =
      StreamController<Duration>.broadcast();

  @override
  Stream<void> get onPlayerComplete => _completeController.stream;

  @override
  Stream<Duration> get onPositionChanged => _positionController.stream;

  @override
  Future<void> play(
    Source source, {
    double? volume,
    double? balance,
    AudioContext? ctx,
    Duration? position,
    PlayerMode? mode,
  }) async {
    lastSource = source;
    if (source is BytesSource) {
      playedSource = source;
    }
    if (source is DeviceFileSource) {
      playedDeviceFileSource = source;
    }
    isPlaying = true;
    isPaused = false;
  }

  @override
  Future<void> pause() async {
    isPlaying = false;
    isPaused = true;
  }

  @override
  Future<void> resume() async {
    isPlaying = true;
    isPaused = false;
  }

  @override
  Future<void> stop() async {
    isPlaying = false;
    isPaused = false;
  }

  @override
  Future<void> dispose() async {
    isPlaying = false;
    await _completeController.close();
    await _positionController.close();
  }

  void triggerComplete() {
    _completeController.add(null);
  }

  void emitPosition(Duration position) {
    _positionController.add(position);
  }
}

void main() {
  setUpAll(TestWidgetsFlutterBinding.ensureInitialized);

  group('AudioPlaybackService Tests', () {
    late AudioPlaybackService service;
    late FakeAudioPlayer fakePlayer;

    setUp(() async {
      fakePlayer = FakeAudioPlayer();
      service = AudioPlaybackService(audioPlayer: fakePlayer);
      await service.initialize();
    });

    tearDown(() {
      service.dispose();
    });

    test('initializes and loads text into isolate', () async {
      const text = 'First sentence. Second sentence! Third sentence.';
      service.loadText(text);

      // Wait for isolate to process and emit updated state
      await Future<void>.delayed(const Duration(milliseconds: 120));

      final state = service.currentState;
      expect(state.totalSentences, equals(3));
      expect(state.currentSentenceIndex, equals(0));
      expect(state.currentSentenceText, equals('First sentence.'));
      expect(state.playbackState, equals(TtsPlaybackState.stopped));
    });

    test('zero-model state handles play safely without crashing', () async {
      // No active voice set
      service.loadText('This should not crash.');
      await Future<void>.delayed(const Duration(milliseconds: 100));

      service.play();
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(
        service.currentState.playbackState,
        equals(TtsPlaybackState.stopped),
      );
      expect(
        service.currentState.errorMessage,
        contains('No TTS engine downloaded.'),
      );
    });

    test('play, pause, stop lifecycle with configured voice', () async {
      const mockVoice = TtsVoiceModel(
        id: 'test-mock-voice',
        name: 'Mock Test Voice',
        engineType: TtsEngineType.mock,
        isInstalled: true,
      );
      service.setActiveVoice(mockVoice);
      await Future<void>.delayed(const Duration(milliseconds: 100));

      const text =
          'Alpha sentence with multiple words to ensure playback duration. Beta sentence.';
      service.loadText(text);
      await Future<void>.delayed(const Duration(milliseconds: 100));

      // Play
      service.play();
      for (var i = 0; i < 20; i++) {
        if (service.currentState.playbackState == TtsPlaybackState.playing)
          break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(
        service.currentState.playbackState,
        equals(TtsPlaybackState.playing),
      );

      // Pause
      service.pause();
      for (var i = 0; i < 20; i++) {
        if (service.currentState.playbackState == TtsPlaybackState.paused)
          break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(
        service.currentState.playbackState,
        equals(TtsPlaybackState.paused),
      );

      // Stop
      service.stop();
      for (var i = 0; i < 20; i++) {
        if (service.currentState.playbackState == TtsPlaybackState.stopped)
          break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(
        service.currentState.playbackState,
        equals(TtsPlaybackState.stopped),
      );
    });

    test('next and previous sentence navigation', () async {
      const mockVoice = TtsVoiceModel(
        id: 'test-mock-voice',
        name: 'Mock Test Voice',
        engineType: TtsEngineType.mock,
        isInstalled: true,
      );
      service.setActiveVoice(mockVoice);

      const text = 'Part 1. Part 2. Part 3.';
      service.loadText(text);
      for (var i = 0; i < 20; i++) {
        if (service.currentState.totalSentences == 3) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      // Next
      service.nextSentence();
      for (var i = 0; i < 20; i++) {
        if (service.currentState.currentSentenceIndex == 1) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(service.currentState.currentSentenceIndex, equals(1));
      expect(service.currentState.currentSentenceText, equals('Part 2.'));

      // Previous
      service.previousSentence();
      for (var i = 0; i < 20; i++) {
        if (service.currentState.currentSentenceIndex == 0) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(service.currentState.currentSentenceIndex, equals(0));
      expect(service.currentState.currentSentenceText, equals('Part 1.'));
    });

    test('audio bytes playback via AudioPlayer on main UI thread', () async {
      final sampleWav = encodeWav(samples: [0.0, 0.1, -0.1], sampleRate: 24000);
      expect(sampleWav, isNotEmpty);
      expect(service.audioPlayer, isNotNull);

      // Verify playing WAV file delegates to AudioPlayer on the main thread via DeviceFileSource
      await service.audioPlayer.play(DeviceFileSource('/tmp/test.wav'));
      expect(fakePlayer.playedDeviceFileSource?.path, equals('/tmp/test.wav'));
      expect(fakePlayer.isPlaying, isTrue);

      // Verify pause and stop on main thread
      service.pause();
      expect(fakePlayer.isPaused, isTrue);

      service.stop();
      expect(fakePlayer.isPlaying, isFalse);
    });

    test('sentence advancement strictly relies on onPlayerComplete and never advances on idle timer', () async {
      const mockVoice = TtsVoiceModel(
        id: 'test-mock-voice',
        name: 'Mock Test Voice',
        engineType: TtsEngineType.mock,
        isInstalled: true,
      );
      service.setActiveVoice(mockVoice);
      service.loadText('Sentence one. Sentence two.');
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(service.currentState.currentSentenceIndex, equals(0));

      // Even after waiting longer than any previous fallback duration, index remains 0
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(service.currentState.currentSentenceIndex, equals(0));
    });

    test(
      'speak loads text and triggers playback via isolate and AudioPlayer',
      () async {
        const mockVoice = TtsVoiceModel(
          id: 'test-mock-voice',
          name: 'Mock Test Voice',
          engineType: TtsEngineType.mock,
          isInstalled: true,
        );
        service.setActiveVoice(mockVoice);
        await Future<void>.delayed(const Duration(milliseconds: 60));

        service.speak('Hello world speaking now.');
        await Future<void>.delayed(const Duration(milliseconds: 250));

        expect(
          service.currentState.playbackState,
          equals(TtsPlaybackState.playing),
        );
        expect(
          service.currentState.currentSentenceText,
          equals('Hello world speaking now.'),
        );
        expect(fakePlayer.isPlaying, isTrue);
      },
    );

    test('playWavBytes tracks sentence playback without per-word state fragmentation', () async {
      final sampleWav = encodeWav(samples: [0.0, 0.1, -0.1], sampleRate: 24000);
      const words = [
        SentenceWord(word: 'Hello', start: 0, end: 5, endMs: 200),
        SentenceWord(
          word: 'world',
          start: 6,
          end: 11,
          startMs: 200,
          endMs: 400,
        ),
      ];

      await service.playWavBytes(
        sampleWav,
        sentenceIndex: 1,
        durationMs: 400,
        words: words,
      );

      // Active sentence is tracked cleanly
      expect(service.currentState.currentSentenceIndex, equals(1));
      // Word fragmentation is removed to prevent UI micro-jitter
      expect(service.currentState.currentWord, isEmpty);
      expect(service.currentState.activeWordStart, equals(0));
      expect(service.currentState.activeWordEnd, equals(0));
    });

    test('1-sentence lookahead pre-buffers next sentence and triggers zero-gap transition', () async {
      const mockVoice = TtsVoiceModel(
        id: 'test-mock-voice',
        name: 'Mock Test Voice',
        engineType: TtsEngineType.mock,
        isInstalled: true,
      );
      service.setActiveVoice(mockVoice);
      service.loadText('Sentence one is here. Sentence two is next.');
      await Future<void>.delayed(const Duration(milliseconds: 60));

      service.play();
      // Wait for sentence 0 synthesis & playback to start, and sentence 1 pre-buffering to complete
      for (var i = 0; i < 30; i++) {
        if (service.hasPrebufferedAudio && fakePlayer.isPlaying) break;
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }

      expect(fakePlayer.isPlaying, isTrue);
      expect(service.currentState.currentSentenceIndex, equals(0));
      expect(
        fakePlayer.playedDeviceFileSource?.path,
        contains('kawi_tts_temp_0.wav'),
      );
      expect(service.hasPrebufferedAudio, isTrue);
      expect(service.prebufferedSentenceIndex, equals(1));

      // Trigger audio player completion on sentence 0
      fakePlayer.triggerComplete();
      for (var i = 0; i < 30; i++) {
        if (service.currentState.currentSentenceIndex == 1) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      // Immediate zero-gap transition to sentence 1
      expect(fakePlayer.isPlaying, isTrue);
      expect(service.currentState.currentSentenceIndex, equals(1));
      expect(
        fakePlayer.playedDeviceFileSource?.path,
        contains('kawi_tts_temp_1.wav'),
      );
    });

    test('slow synthesis underrun plays Sentence 0 -> 1 -> 2 strictly in order with synced TtsState', () async {
      final slowPlayer = FakeAudioPlayer();
      final slowService = AudioPlaybackService(
        audioPlayer: slowPlayer,
        workerEntryPoint: _slowWorkerEntryPoint,
      );
      await slowService.initialize();
      addTearDown(slowService.dispose);

      const mockVoice = TtsVoiceModel(
        id: 'test-slow-mock',
        name: 'Slow Mock Voice',
        engineType: TtsEngineType.mock,
        isInstalled: true,
      );
      slowService.setActiveVoice(mockVoice);

      final chunks = [
        const SentenceChunk(
          index: 0,
          text: 'Sentence 0.',
          charStart: 0,
          charEnd: 11,
          words: ['Sentence', '0.'],
          startAnchor: ReadingAnchor(
            chapterIndex: 0,
            paragraphIndex: 0,
            charOffset: 0,
          ),
          endAnchor: ReadingAnchor(
            chapterIndex: 0,
            paragraphIndex: 0,
            charOffset: 11,
          ),
          wordSpans: [
            WordOffsetSpan(origStart: 0, origEnd: 8, normStart: 0, normEnd: 8),
            WordOffsetSpan(
              origStart: 9,
              origEnd: 11,
              normStart: 9,
              normEnd: 11,
            ),
          ],
        ),
        const SentenceChunk(
          index: 1,
          text: 'Sentence 1.',
          charStart: 12,
          charEnd: 23,
          words: ['Sentence', '1.'],
          startAnchor: ReadingAnchor(
            chapterIndex: 0,
            paragraphIndex: 0,
            charOffset: 12,
          ),
          endAnchor: ReadingAnchor(
            chapterIndex: 0,
            paragraphIndex: 0,
            charOffset: 23,
          ),
          wordSpans: [
            WordOffsetSpan(
              origStart: 12,
              origEnd: 20,
              normStart: 0,
              normEnd: 8,
            ),
            WordOffsetSpan(
              origStart: 21,
              origEnd: 23,
              normStart: 9,
              normEnd: 11,
            ),
          ],
        ),
        const SentenceChunk(
          index: 2,
          text: 'Sentence 2.',
          charStart: 24,
          charEnd: 35,
          words: ['Sentence', '2.'],
          startAnchor: ReadingAnchor(
            chapterIndex: 0,
            paragraphIndex: 0,
            charOffset: 24,
          ),
          endAnchor: ReadingAnchor(
            chapterIndex: 0,
            paragraphIndex: 0,
            charOffset: 35,
          ),
          wordSpans: [
            WordOffsetSpan(
              origStart: 24,
              origEnd: 32,
              normStart: 0,
              normEnd: 8,
            ),
            WordOffsetSpan(
              origStart: 33,
              origEnd: 35,
              normStart: 9,
              normEnd: 11,
            ),
          ],
        ),
      ];

      final seenIndices = <int>[];
      void trackIndex() {
        final idx = slowService.currentState.currentSentenceIndex;
        if (seenIndices.isEmpty || seenIndices.last != idx) {
          seenIndices.add(idx);
        }
      }

      slowService.stateNotifier.addListener(trackIndex);

      slowService.speakChunks(chunks);

      // Wait for Sentence 0 to begin playing while Sentence 1 is still synthesizing (260ms)
      for (var i = 0; i < 30; i++) {
        if (slowPlayer.isPlaying &&
            slowService.currentState.currentSentenceIndex == 0) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }
      expect(slowPlayer.isPlaying, isTrue);
      expect(slowService.currentState.currentSentenceIndex, equals(0));
      expect(
        slowService.currentState.currentSentenceText,
        equals('Sentence 0.'),
      );

      // Complete Sentence 0 immediately to force an underrun while Sentence 1 is synthesizing
      slowPlayer.triggerComplete();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // Playback must wait cleanly without skipping to Sentence 2
      expect(slowService.currentState.currentSentenceIndex, equals(0));

      // Wait for Sentence 1 to finish synthesizing and begin playing
      for (var i = 0; i < 40; i++) {
        if (slowService.currentState.currentSentenceIndex == 1 &&
            slowPlayer.isPlaying) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(slowService.currentState.currentSentenceIndex, equals(1));
      expect(
        slowService.currentState.currentSentenceText,
        equals('Sentence 1.'),
      );
      expect(
        slowService.currentState.currentSentenceStartAnchor,
        const ReadingAnchor(chapterIndex: 0, paragraphIndex: 0, charOffset: 12),
      );
      expect(slowService.activeWordNotifier.value?.sentenceIndex, equals(1));

      // Wait briefly for Sentence 2 prebuffer or complete Sentence 1 -> Sentence 2
      await Future<void>.delayed(const Duration(milliseconds: 60));
      slowPlayer.triggerComplete();

      for (var i = 0; i < 30; i++) {
        if (slowService.currentState.currentSentenceIndex == 2 &&
            slowPlayer.isPlaying) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(slowService.currentState.currentSentenceIndex, equals(2));
      expect(
        slowService.currentState.currentSentenceText,
        equals('Sentence 2.'),
      );
      expect(
        slowService.currentState.currentSentenceStartAnchor,
        const ReadingAnchor(chapterIndex: 0, paragraphIndex: 0, charOffset: 24),
      );
      expect(slowService.activeWordNotifier.value?.sentenceIndex, equals(2));

      // Strict sequential progression: 0 -> 1 -> 2 with zero skipped sentences
      expect(seenIndices, equals([0, 1, 2]));
      slowService.stateNotifier.removeListener(trackIndex);
    });
  });
}
