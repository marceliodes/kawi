import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/utils/wav_encoder.dart';
import 'package:kawi/features/reader/models/reading_anchor.dart';
import 'package:kawi/features/tts/models/tts_models.dart';
import 'package:kawi/features/tts/services/audio_playback_service.dart';
import 'package:kawi/features/tts/services/media_session_bridge.dart';
import 'package:kawi/features/tts/services/tts_engine_bridge.dart';
import 'package:kawi/features/tts/services/tts_isolate_worker.dart';

File _slowBridgeLockFile() =>
    File('${Directory.systemTemp.path}/kawi_tts_underrun_lock_$pid');

File _slowBridgeEnteredFile() =>
    File('${Directory.systemTemp.path}/kawi_tts_underrun_entered_$pid');

class _SlowSecondSentenceBridge extends MockTtsEngineBridge {
  @override
  Future<void> speak(
    String text, {
    double rate = 1.0,
    double pitch = 1.0,
    bool Function()? isCancelled,
    required UtteranceDoneCallback onDone,
    AudioBytesCallback? onAudioBytes,
  }) async {
    if (text.contains('Sentence 1')) {
      final lockFile = _slowBridgeLockFile();
      final enteredFile = _slowBridgeEnteredFile();
      if (lockFile.existsSync()) {
        enteredFile.writeAsStringSync('1');
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (lockFile.existsSync() && DateTime.now().isBefore(deadline)) {
          if (isCancelled?.call() == true) return;
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      } else {
        await Future<void>.delayed(const Duration(milliseconds: 260));
      }
      if (isCancelled?.call() == true) return;
    }
    return super.speak(
      text,
      rate: rate,
      pitch: pitch,
      isCancelled: isCancelled,
      onDone: onDone,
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
  int playCount = 0;
  int stopCount = 0;
  int releaseCount = 0;
  Completer<void>? playGate;
  Object? playError;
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
    final gate = playGate;
    if (gate != null) {
      await gate.future;
    }
    final err = playError;
    if (err != null) {
      playError = null;
      throw err;
    }
    isPlaying = true;
    isPaused = false;
    playCount++;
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
    stopCount++;
    isPlaying = false;
    isPaused = false;
  }

  @override
  Future<void> release() async {
    releaseCount++;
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
    isPlaying = false;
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

    Future<void> waitForState(
      AudioPlaybackService target,
      bool Function(TtsState) predicate, {
      Duration timeout = const Duration(seconds: 5),
    }) async {
      if (predicate(target.currentState)) return;
      final completer = Completer<void>();
      void listener() {
        if (predicate(target.currentState) && !completer.isCompleted) {
          completer.complete();
        }
      }

      target.stateNotifier.addListener(listener);
      try {
        await completer.future.timeout(timeout);
      } finally {
        target.stateNotifier.removeListener(listener);
      }
    }

    Future<void> waitUntil(
      bool Function() predicate, {
      Duration timeout = const Duration(seconds: 5),
    }) async {
      final deadline = DateTime.now().add(timeout);
      while (!predicate()) {
        if (DateTime.now().isAfter(deadline)) {
          fail(
            'Timed out after ${timeout.inMilliseconds}ms waiting for playback condition.',
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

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

      await waitForState(service, (s) => s.totalSentences == 3);

      final state = service.currentState;
      expect(state.totalSentences, equals(3));
      expect(state.currentSentenceIndex, equals(0));
      expect(state.currentSentenceText, equals('First sentence.'));
      expect(state.playbackState, equals(TtsPlaybackState.stopped));
    });

    test('zero-model state handles play safely without crashing', () async {
      // No active voice set
      service.loadText('This should not crash.');
      await waitForState(service, (s) => s.totalSentences == 1);

      service.play();
      await waitForState(
        service,
        (s) => s.errorMessage?.contains('No TTS engine downloaded.') == true,
      );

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
      await waitForState(service, (s) => s.activeVoice?.id == mockVoice.id);

      const text =
          'Alpha sentence with multiple words to ensure playback duration. Beta sentence.';
      service.loadText(text);
      await waitForState(service, (s) => s.totalSentences == 2);

      // Play
      service.play();
      await waitForState(
        service,
        (s) => s.playbackState == TtsPlaybackState.playing,
      );
      expect(
        service.currentState.playbackState,
        equals(TtsPlaybackState.playing),
      );

      // Pause
      service.pause();
      await waitForState(
        service,
        (s) => s.playbackState == TtsPlaybackState.paused,
      );
      expect(
        service.currentState.playbackState,
        equals(TtsPlaybackState.paused),
      );

      // Stop
      service.stop();
      await waitForState(
        service,
        (s) => s.playbackState == TtsPlaybackState.stopped,
      );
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
      await waitForState(service, (s) => s.totalSentences == 3);

      // Next
      service.nextSentence();
      await waitForState(service, (s) => s.currentSentenceIndex == 1);
      expect(service.currentState.currentSentenceIndex, equals(1));
      expect(service.currentState.currentSentenceText, equals('Part 2.'));

      // Previous
      service.previousSentence();
      await waitForState(service, (s) => s.currentSentenceIndex == 0);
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
      await waitForState(service, (s) => s.totalSentences == 2);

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
        await waitForState(service, (s) => s.activeVoice?.id == mockVoice.id);

        service.speak('Hello world speaking now.');
        await waitUntil(
          () =>
              service.currentState.playbackState == TtsPlaybackState.playing &&
              fakePlayer.isPlaying,
        );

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

    test('playWavBytes tracks sentence playback strictly at sentence level', () async {
      final sampleWav = encodeWav(samples: [0.0, 0.1, -0.1], sampleRate: 24000);

      await service.playWavBytes(
        sampleWav,
        sentenceIndex: 1,
        durationMs: 400,
        sentenceText: 'Hello world.',
      );

      // Active sentence is tracked cleanly
      expect(service.currentState.currentSentenceIndex, equals(1));
      expect(service.currentState.currentSentenceText, equals('Hello world.'));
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
      await waitForState(service, (s) => s.totalSentences == 2);

      service.play();
      // Wait for sentence 0 synthesis & playback to start, and sentence 1 pre-buffering to complete
      await waitUntil(
        () => service.hasPrebufferedAudio && fakePlayer.isPlaying,
      );

      expect(fakePlayer.isPlaying, isTrue);
      expect(service.currentState.currentSentenceIndex, equals(0));
      expect(
        fakePlayer.playedDeviceFileSource?.path,
        contains('kawi_tts_temp_0.wav'),
      );
      expect(service.hasPrebufferedAudio, isTrue);
      expect(service.prebufferedSentenceIndex, equals(1));
      // Prebuffered WAV bytes are released from Dart heap immediately after disk enqueue
      expect(service.debugPrebufferedRetainedWavBytes, equals(0));

      // Trigger audio player completion on sentence 0
      fakePlayer.triggerComplete();
      await waitUntil(
        () =>
            service.currentState.currentSentenceIndex == 1 &&
            fakePlayer.isPlaying &&
            fakePlayer.playCount >= 2,
      );

      // Immediate zero-gap transition to sentence 1
      expect(fakePlayer.isPlaying, isTrue);
      expect(service.currentState.currentSentenceIndex, equals(1));
      expect(
        fakePlayer.playedDeviceFileSource?.path,
        contains('kawi_tts_temp_1.wav'),
      );
    });

    test('slow synthesis underrun plays Sentence 0 -> 1 -> 2 strictly in order with synced TtsState', () async {
      final lockFile = _slowBridgeLockFile();
      final enteredFile = _slowBridgeEnteredFile();
      if (enteredFile.existsSync()) enteredFile.deleteSync();
      lockFile.writeAsStringSync('locked');
      addTearDown(() {
        if (lockFile.existsSync()) lockFile.deleteSync();
        if (enteredFile.existsSync()) enteredFile.deleteSync();
      });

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

      // Wait for Sentence 0 to begin playing AND Sentence 1 to enter slow synthesis
      for (var i = 0; i < 200; i++) {
        if (slowPlayer.isPlaying &&
            slowPlayer.playCount >= 1 &&
            slowService.currentState.currentSentenceIndex == 0 &&
            enteredFile.existsSync()) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }
      expect(slowPlayer.isPlaying, isTrue);
      expect(slowPlayer.playCount, equals(1));
      expect(enteredFile.existsSync(), isTrue);
      expect(slowService.currentState.currentSentenceIndex, equals(0));
      expect(
        slowService.currentState.currentSentenceText,
        equals('Sentence 0.'),
      );

      // Complete Sentence 0 while Sentence 1 is deterministically gated to force an underrun
      slowPlayer.triggerComplete();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // Playback must wait cleanly without skipping to Sentence 2
      expect(slowPlayer.isPlaying, isFalse);
      expect(slowService.currentState.currentSentenceIndex, equals(0));

      // Release Sentence 1 synthesis gate and wait for Sentence 1 audio playback to start
      if (lockFile.existsSync()) lockFile.deleteSync();

      for (var i = 0; i < 200; i++) {
        if (slowService.currentState.currentSentenceIndex == 1 &&
            slowPlayer.isPlaying &&
            slowPlayer.playCount >= 2) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(slowPlayer.isPlaying, isTrue);
      expect(slowPlayer.playCount, equals(2));
      expect(slowService.currentState.currentSentenceIndex, equals(1));
      expect(
        slowService.currentState.currentSentenceText,
        equals('Sentence 1.'),
      );
      expect(
        slowService.currentState.currentSentenceStartAnchor,
        const ReadingAnchor(chapterIndex: 0, paragraphIndex: 0, charOffset: 12),
      );

      // Complete Sentence 1 -> Sentence 2 (only after Sentence 1 play() has finished)
      slowPlayer.triggerComplete();

      for (var i = 0; i < 200; i++) {
        if (slowService.currentState.currentSentenceIndex == 2 &&
            slowPlayer.isPlaying &&
            slowPlayer.playCount >= 3) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(slowPlayer.isPlaying, isTrue);
      expect(slowPlayer.playCount, equals(3));
      expect(slowService.currentState.currentSentenceIndex, equals(2));
      expect(
        slowService.currentState.currentSentenceText,
        equals('Sentence 2.'),
      );
      expect(
        slowService.currentState.currentSentenceStartAnchor,
        const ReadingAnchor(chapterIndex: 0, paragraphIndex: 0, charOffset: 24),
      );

      // Strict sequential progression: 0 -> 1 -> 2 with zero skipped sentences
      expect(seenIndices, equals([0, 1, 2]));
      slowService.stateNotifier.removeListener(trackIndex);
    });

    test('MediaSessionBridge receives play/pause/stop states and handles interruptions', () async {
      final fakeBridge = _FakeMediaSessionBridge();
      final player = FakeAudioPlayer();
      final service = AudioPlaybackService(
        audioPlayer: player,
        mediaSessionBridge: fakeBridge,
      );
      addTearDown(service.dispose);

      await service.initialize();
      service.setActiveVoice(
        const TtsVoiceModel(
          id: 'mock_voice',
          name: 'Mock Voice',
          engineType: TtsEngineType.mock,
          isInstalled: true,
        ),
      );

      service.speak('First sentence. Second sentence.');
      await waitUntil(
        () => service.currentState.isPlaying && player.isPlaying,
      );

      expect(fakeBridge.prepareCalls, greaterThanOrEqualTo(1));
      expect(
        fakeBridge.recordedStates,
        contains(TtsPlaybackState.playing),
      );

      // Pause via OS media callback
      fakeBridge.callbacks!.onPause();
      await waitForState(service, (s) => s.isPaused);
      expect(service.currentState.isPaused, isTrue);

      // Resume via OS media callback
      fakeBridge.callbacks!.onPlay();
      await waitUntil(
        () => service.currentState.isPlaying && player.isPlaying,
      );
      expect(service.currentState.isPlaying, isTrue);

      // Stop releases audio session
      fakeBridge.callbacks!.onStop();
      await waitForState(service, (s) => s.isStopped);
      expect(service.currentState.isStopped, isTrue);
      expect(fakeBridge.releaseCalls, greaterThanOrEqualTo(1));
    });

    test('createPlatformMediaSessionBridge returns NoopMediaSessionBridge in tests', () {
      final bridge = createPlatformMediaSessionBridge();
      expect(bridge, isA<NoopMediaSessionBridge>());
    });

    test('encodeWav and appendSilenceToWav pad silence and scan subchunks dynamically', () {
      final base = encodeWav(samples: [0.5, -0.5, 0.25, -0.25], sampleRate: 24000);
      final encodedWithSilence = encodeWav(
        samples: [0.5, -0.5, 0.25, -0.25],
        sampleRate: 24000,
        trailingSilenceMs: 150,
      );
      final expectedSilenceBytes = 3600 * 2; // 24000 * 0.15s * 2 bytes/sample
      expect(encodedWithSilence.length, equals(base.length + expectedSilenceBytes));

      final encodedView = ByteData.sublistView(encodedWithSilence);
      expect(encodedView.getUint32(4, Endian.little), equals(encodedWithSilence.length - 8));
      expect(encodedView.getUint32(40, Endian.little), equals(8 + expectedSilenceBytes));
      for (var i = base.length; i < encodedWithSilence.length; i++) {
        expect(encodedWithSilence[i], equals(0));
      }

      // Construct a WAV with a JUNK chunk before 'data' and a trailing 'NOTE' chunk after 'data'.
      final junkChunk = Uint8List.fromList([
        0x4A, 0x55, 0x4E, 0x4B, // 'JUNK'
        0x04, 0x00, 0x00, 0x00, // size = 4
        0xAA, 0xBB, 0xCC, 0xDD,
      ]);
      final trailingChunk = Uint8List.fromList([
        0x4E, 0x4F, 0x54, 0x45, // 'NOTE'
        0x02, 0x00, 0x00, 0x00, // size = 2
        0x55, 0x66,
      ]);
      final customWav = BytesBuilder(copy: false)
        ..add(base.sublist(0, 36)) // RIFF + WAVE + fmt
        ..add(junkChunk)
        ..add(base.sublist(36)) // data chunk
        ..add(trailingChunk);
      final customBytes = customWav.toBytes();
      ByteData.sublistView(customBytes)
          .setUint32(4, customBytes.length - 8, Endian.little);

      final paddedCustom = appendSilenceToWav(
        customBytes,
        trailingSilenceMs: 150,
      );
      expect(paddedCustom.length, equals(customBytes.length + expectedSilenceBytes));
      final customView = ByteData.sublistView(paddedCustom);
      expect(customView.getUint32(4, Endian.little), equals(paddedCustom.length - 8));
      // 'data' chunk size sits at 36 + junkChunk.length + 4 = 52
      expect(customView.getUint32(52, Endian.little), equals(8 + expectedSilenceBytes));
      // Trailing 'NOTE' chunk preserved intact at the end
      expect(
        paddedCustom.sublist(paddedCustom.length - trailingChunk.length),
        equals(trailingChunk),
      );
      // Silence bytes immediately before trailing chunk are all zero
      final silenceStart = paddedCustom.length - trailingChunk.length - expectedSilenceBytes;
      for (var i = silenceStart; i < silenceStart + expectedSilenceBytes; i++) {
        expect(paddedCustom[i], equals(0));
      }

      expect(estimateWavDurationMs(paddedCustom), equals(150));
    });

    test('uses unique per-sentence temp filenames beyond 4 slots', () async {
      final wav = encodeWav(samples: [0.0, 0.1, -0.1], sampleRate: 24000);
      final seenPaths = <String>[];

      for (var i = 0; i <= 5; i++) {
        await service.playWavBytes(
          wav,
          sentenceIndex: i,
          durationMs: 200,
          sentenceText: 'Sentence $i.',
        );
        final path = fakePlayer.playedDeviceFileSource?.path;
        expect(path, isNotNull);
        expect(path, contains('kawi_tts_temp_$i.wav'));
        seenPaths.add(path!);
      }

      expect(seenPaths.toSet().length, equals(6));
    });

    test('duplicate or pre-ready onPlayerComplete cannot double-advance', () async {
      const mockVoice = TtsVoiceModel(
        id: 'test-mock-voice',
        name: 'Mock Test Voice',
        engineType: TtsEngineType.mock,
        isInstalled: true,
      );
      service.setActiveVoice(mockVoice);
      service.loadText('One. Two. Three.');
      await waitForState(service, (s) => s.totalSentences == 3);

      service.play();
      await waitUntil(
        () =>
            service.currentState.currentSentenceIndex == 0 &&
            fakePlayer.isPlaying &&
            service.hasPrebufferedAudio,
      );

      // Gate sentence 1's play() so it stays in-flight when a stale completion arrives.
      final gate = Completer<void>();
      fakePlayer.playGate = gate;

      // Double-fire completion for sentence 0.
      fakePlayer.triggerComplete();
      fakePlayer.triggerComplete();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // Release sentence 1's play() gate and verify we land on sentence 1, NOT sentence 2.
      gate.complete();
      fakePlayer.playGate = null;
      await waitUntil(
        () =>
            service.currentState.currentSentenceIndex == 1 &&
            fakePlayer.isPlaying,
      );
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(service.currentState.currentSentenceIndex, equals(1));
    });

    test('completion watchdog resets audio handle and advances when onPlayerComplete never fires', () async {
      final watchdogPlayer = FakeAudioPlayer();
      final watchdogService = AudioPlaybackService(
        audioPlayer: watchdogPlayer,
        completionWatchdogGrace: const Duration(milliseconds: 60),
      );
      await watchdogService.initialize();
      addTearDown(watchdogService.dispose);

      const mockVoice = TtsVoiceModel(
        id: 'test-mock-voice',
        name: 'Mock Test Voice',
        engineType: TtsEngineType.mock,
        isInstalled: true,
      );
      watchdogService.setActiveVoice(mockVoice);
      watchdogService.loadText('First sentence. Second sentence.');
      await waitForState(watchdogService, (s) => s.totalSentences == 2);

      watchdogService.play();
      await waitUntil(
        () =>
            watchdogService.currentState.currentSentenceIndex == 0 &&
            watchdogPlayer.isPlaying &&
            watchdogService.hasPrebufferedAudio,
      );

      // Do NOT call triggerComplete(); watchdog must fire, stop+release, and advance.
      await waitUntil(
        () =>
            watchdogService.currentState.currentSentenceIndex == 1 &&
            watchdogPlayer.releaseCount >= 1,
        timeout: const Duration(seconds: 3),
      );
      expect(watchdogPlayer.stopCount, greaterThanOrEqualTo(1));
      expect(watchdogPlayer.releaseCount, greaterThanOrEqualTo(1));
    });

    test('completion watchdog pauses while paused and does not advance', () async {
      final watchdogPlayer = FakeAudioPlayer();
      final watchdogService = AudioPlaybackService(
        audioPlayer: watchdogPlayer,
        completionWatchdogGrace: const Duration(milliseconds: 80),
      );
      await watchdogService.initialize();
      addTearDown(watchdogService.dispose);

      const mockVoice = TtsVoiceModel(
        id: 'test-mock-voice',
        name: 'Mock Test Voice',
        engineType: TtsEngineType.mock,
        isInstalled: true,
      );
      watchdogService.setActiveVoice(mockVoice);
      watchdogService.loadText('First sentence. Second sentence.');
      await waitForState(watchdogService, (s) => s.totalSentences == 2);

      watchdogService.play();
      await waitUntil(
        () =>
            watchdogService.currentState.currentSentenceIndex == 0 &&
            watchdogPlayer.isPlaying,
      );

      watchdogService.pause();
      await waitForState(watchdogService, (s) => s.isPaused);
      await Future<void>.delayed(const Duration(milliseconds: 350));

      expect(watchdogService.currentState.currentSentenceIndex, equals(0));
      expect(watchdogService.currentState.isPaused, isTrue);

      // Calling setActiveVoice with the identical voice must NOT bump generation or drop prebuffer.
      watchdogService.setActiveVoice(mockVoice);
      expect(watchdogService.hasPrebufferedAudio, isTrue);
    });

    test('isLoadingAudio toggles on unbuffered playback, clears on play/stop/pause/error, and skips prebuffered transitions', () async {
      final lockFile = _slowBridgeLockFile();
      final enteredFile = _slowBridgeEnteredFile();
      if (enteredFile.existsSync()) enteredFile.deleteSync();
      lockFile.writeAsStringSync('locked');
      addTearDown(() {
        if (lockFile.existsSync()) lockFile.deleteSync();
        if (enteredFile.existsSync()) enteredFile.deleteSync();
      });

      final loadingPlayer = FakeAudioPlayer();
      final loadingService = AudioPlaybackService(
        audioPlayer: loadingPlayer,
        workerEntryPoint: _slowWorkerEntryPoint,
      );
      await loadingService.initialize();
      addTearDown(loadingService.dispose);

      final loadingTransitions = <bool>[];
      void trackLoading() {
        final v = loadingService.currentState.isLoadingAudio;
        if (loadingTransitions.isEmpty || loadingTransitions.last != v) {
          loadingTransitions.add(v);
        }
      }

      loadingService.stateNotifier.addListener(trackLoading);
      addTearDown(() => loadingService.stateNotifier.removeListener(trackLoading));

      const mockVoice = TtsVoiceModel(
        id: 'test-loading-mock',
        name: 'Loading Mock Voice',
        engineType: TtsEngineType.mock,
        isInstalled: true,
      );
      loadingService.setActiveVoice(mockVoice);
      expect(loadingService.currentState.isLoadingAudio, isFalse);

      // Starting playback on unbuffered Sentence 0 sets isLoadingAudio = true immediately.
      loadingService.speak('Sentence 0. Sentence 1. Sentence 2.');
      expect(loadingService.currentState.isLoadingAudio, isTrue);

      // Once Sentence 0 begins playing, isLoadingAudio clears to false.
      await waitUntil(
        () =>
            loadingPlayer.isPlaying &&
            loadingPlayer.playCount >= 1 &&
            enteredFile.existsSync(),
      );
      expect(loadingService.currentState.isLoadingAudio, isFalse);

      // Completing Sentence 0 while Sentence 1 is gated (underrun) sets isLoadingAudio = true.
      loadingPlayer.triggerComplete();
      await waitUntil(() => loadingService.currentState.isLoadingAudio);
      expect(loadingPlayer.isPlaying, isFalse);

      // Release Sentence 1 gate; once playback starts, isLoadingAudio clears back to false.
      if (lockFile.existsSync()) lockFile.deleteSync();
      await waitUntil(
        () =>
            loadingService.currentState.currentSentenceIndex == 1 &&
            loadingPlayer.isPlaying &&
            loadingService.hasPrebufferedAudio,
      );
      expect(loadingService.currentState.isLoadingAudio, isFalse);

      // Advancing to prebuffered Sentence 2 must NOT set isLoadingAudio = true.
      loadingTransitions.clear();
      loadingPlayer.triggerComplete();
      await waitUntil(
        () =>
            loadingService.currentState.currentSentenceIndex == 2 &&
            loadingPlayer.isPlaying,
      );
      expect(loadingTransitions, isNot(contains(true)));
      expect(loadingService.currentState.isLoadingAudio, isFalse);

      // Pause clears loading state if set.
      loadingService.nextSentence();
      loadingService.pause();
      expect(loadingService.currentState.isLoadingAudio, isFalse);

      // Stop clears loading state immediately.
      loadingService.speak('Sentence 0.');
      expect(loadingService.currentState.isLoadingAudio, isTrue);
      loadingService.stop();
      expect(loadingService.currentState.isLoadingAudio, isFalse);

      // AudioPlayer.play error clears isLoadingAudio.
      loadingPlayer.playError = Exception('Simulated audio device failure');
      loadingService.speak('Sentence 0.');
      expect(loadingService.currentState.isLoadingAudio, isTrue);
      await waitForState(
        loadingService,
        (s) => s.errorMessage?.contains('Simulated audio device failure') == true,
      );
      expect(loadingService.currentState.isLoadingAudio, isFalse);
    });

    test('immediate temp WAV cleanup deletes consumed files on completion, stop, and chapter completion', () async {
      const mockVoice = TtsVoiceModel(
        id: 'test-cleanup-mock',
        name: 'Cleanup Mock Voice',
        engineType: TtsEngineType.mock,
        isInstalled: true,
      );
      service.setActiveVoice(mockVoice);
      service.loadText('Sentence zero. Sentence one. Sentence two.');
      await waitForState(service, (s) => s.totalSentences == 3);

      service.play();
      await waitUntil(
        () =>
            fakePlayer.isPlaying &&
            service.currentState.currentSentenceIndex == 0 &&
            service.hasPrebufferedAudio,
      );
      final file0 = File(fakePlayer.playedDeviceFileSource!.path);
      expect(file0.existsSync(), isTrue);

      // Complete sentence 0 -> temp file 0 is deleted immediately.
      fakePlayer.triggerComplete();
      await waitUntil(
        () =>
            service.currentState.currentSentenceIndex == 1 &&
            fakePlayer.isPlaying &&
            !file0.existsSync(),
      );
      final file1 = File(fakePlayer.playedDeviceFileSource!.path);
      expect(file1.existsSync(), isTrue);

      // Complete sentence 1 -> temp file 1 is deleted immediately.
      fakePlayer.triggerComplete();
      await waitUntil(
        () =>
            service.currentState.currentSentenceIndex == 2 &&
            fakePlayer.isPlaying &&
            !file1.existsSync(),
      );
      final file2 = File(fakePlayer.playedDeviceFileSource!.path);
      expect(file2.existsSync(), isTrue);

      // Complete final sentence 2 -> chapter completes and deletes temp file 2.
      fakePlayer.triggerComplete();
      await waitUntil(
        () =>
            service.currentState.isCompleted &&
            !file2.existsSync(),
      );
    });

    test('handleMemoryPressure while playing preserves active + awaiting WAVs and deletes strictly greater lookahead WAVs', () async {
      // Force lookahead depth 3 so sentences 1, 2, 3 are prebuffered on desktop.
      final mpPlayer = FakeAudioPlayer();
      final mpService = AudioPlaybackService(
        audioPlayer: mpPlayer,
        workerEntryPoint: TtsIsolateWorker.entryPointWithBridge(
          MockTtsEngineBridge.new,
          lookaheadDepth: 3,
          idleUnloadTimeout: const Duration(minutes: 5),
          memoryPressureCooldownUtterances: 2,
        ),
      );
      await mpService.initialize();
      addTearDown(mpService.dispose);

      const mockVoice = TtsVoiceModel(
        id: 'test-mp-mock',
        name: 'MP Mock Voice',
        engineType: TtsEngineType.mock,
        isInstalled: true,
      );
      mpService.setActiveVoice(mockVoice);
      mpService.loadText(
        'Sentence zero. Sentence one. Sentence two. Sentence three. Sentence four.',
      );
      await waitForState(mpService, (s) => s.totalSentences == 5);

      mpService.play();
      await waitUntil(
        () =>
            mpPlayer.isPlaying &&
            mpService.currentState.currentSentenceIndex == 0 &&
            mpService.debugPrebufferedCount >= 3,
      );

      final path0 = mpPlayer.playedDeviceFileSource!.path;
      final genDir = File(path0).parent;
      final wav0 = File('${genDir.path}/kawi_tts_temp_0.wav');
      final wav1 = File('${genDir.path}/kawi_tts_temp_1.wav');
      final wav2 = File('${genDir.path}/kawi_tts_temp_2.wav');
      final wav3 = File('${genDir.path}/kawi_tts_temp_3.wav');
      await waitUntil(
        () =>
            wav0.existsSync() &&
            wav1.existsSync() &&
            wav2.existsSync() &&
            wav3.existsSync(),
      );

      // Trigger memory pressure while sentence 0 is actively playing (awaiting = 1).
      mpService.handleMemoryPressure();

      expect(mpPlayer.isPlaying, isTrue); // Active playback never killed!
      expect(mpService.hasPrebufferedAudio, isFalse);
      await waitUntil(() => !wav2.existsSync() && !wav3.existsSync());
      // Both _activePlayingIndex (0) and _awaitingSentenceIndex (1) MUST remain intact.
      expect(wav0.existsSync(), isTrue);
      expect(wav1.existsSync(), isTrue);

      // Completing sentence 0 seamlessly synthesizes & plays sentence 1 (no deadlock).
      mpPlayer.triggerComplete();
      await waitUntil(
        () =>
            mpService.currentState.currentSentenceIndex == 1 &&
            mpPlayer.isPlaying,
      );
      expect(mpService.currentState.currentSentenceIndex, equals(1));
    });

    test('handleMemoryPressure and unloadIdleEngine while paused preserve sentence index and transparently resume on play()', () async {
      final pausePlayer = FakeAudioPlayer();
      final pauseService = AudioPlaybackService(
        audioPlayer: pausePlayer,
        workerEntryPoint: TtsIsolateWorker.entryPointWithBridge(
          MockTtsEngineBridge.new,
          lookaheadDepth: 1,
          idleUnloadTimeout: const Duration(minutes: 5),
        ),
      );
      await pauseService.initialize();
      addTearDown(pauseService.dispose);

      // Verify unloadIdleEngine() and handleMemoryPressure() while paused preserve
      // paused state & sentence index and re-synthesize cleanly on play().
      const mockVoice = TtsVoiceModel(
        id: 'test-idle-mock',
        name: 'Idle Mock Voice',
        engineType: TtsEngineType.mock,
        isInstalled: true,
      );
      pauseService.setActiveVoice(mockVoice);
      pauseService.loadText('Zero sentence. One sentence. Two sentence.');
      await waitForState(pauseService, (s) => s.totalSentences == 3);

      pauseService.play();
      await waitUntil(
        () =>
            pausePlayer.isPlaying &&
            pauseService.currentState.currentSentenceIndex == 0 &&
            pauseService.hasPrebufferedAudio,
      );
      // Advance to sentence 1 so we test resuming from a non-zero index.
      pausePlayer.triggerComplete();
      await waitUntil(
        () =>
            pausePlayer.isPlaying &&
            pauseService.currentState.currentSentenceIndex == 1,
      );
      final wav1 = File(pausePlayer.playedDeviceFileSource!.path);
      expect(wav1.existsSync(), isTrue);

      pauseService.pause();
      await waitForState(pauseService, (s) => s.isPaused);

      final playsBeforeUnload = pausePlayer.playCount;
      pauseService.unloadIdleEngine();
      await waitUntil(() => !wav1.existsSync());
      expect(pauseService.currentState.isPaused, isTrue);
      expect(pauseService.currentState.currentSentenceIndex, equals(1));
      expect(pauseService.hasPrebufferedAudio, isFalse);

      // Play transparently re-initializes and re-synthesizes sentence 1.
      pauseService.play();
      await waitUntil(
        () =>
            pausePlayer.isPlaying &&
            pausePlayer.playCount == playsBeforeUnload + 1 &&
            pauseService.currentState.currentSentenceIndex == 1,
      );
      expect(pauseService.currentState.currentSentenceIndex, equals(1));
      expect(pauseService.currentState.isPlaying, isTrue);

      // Pause again and verify handleMemoryPressure() while paused behaves cleanly too.
      pauseService.pause();
      await waitForState(pauseService, (s) => s.isPaused);
      final wav1Again = File(pausePlayer.playedDeviceFileSource!.path);
      final playsBeforeMp = pausePlayer.playCount;
      pauseService.handleMemoryPressure();
      await waitUntil(() => !wav1Again.existsSync());
      expect(pauseService.currentState.isPaused, isTrue);
      expect(pauseService.currentState.currentSentenceIndex, equals(1));

      pauseService.play();
      await waitUntil(
        () =>
            pausePlayer.isPlaying &&
            pausePlayer.playCount == playsBeforeMp + 1 &&
            pauseService.currentState.currentSentenceIndex == 1,
      );
    });

    test(
      'rapid generation bumps and overlapping cleanups never delete active generation directory or fail WAV writes',
      () async {
        final lockFile = _slowBridgeLockFile();
        final enteredFile = _slowBridgeEnteredFile();
        if (enteredFile.existsSync()) enteredFile.deleteSync();
        lockFile.writeAsStringSync('locked');
        addTearDown(() {
          if (lockFile.existsSync()) lockFile.deleteSync();
          if (enteredFile.existsSync()) enteredFile.deleteSync();
        });

        final racePlayer = FakeAudioPlayer();
        final raceService = AudioPlaybackService(
          audioPlayer: racePlayer,
          workerEntryPoint: _slowWorkerEntryPoint,
        );
        await raceService.initialize();
        addTearDown(raceService.dispose);

        const mockVoice = TtsVoiceModel(
          id: 'test-race-mock',
          name: 'Race Mock Voice',
          engineType: TtsEngineType.mock,
          isInstalled: true,
        );

        // Fire rapid back-to-back generation bumps & cleanups before any prior
        // async cleanup can settle: setActiveVoice -> setSpeechRate -> unloadIdleEngine -> speak.
        raceService.setActiveVoice(mockVoice);
        raceService.setSpeechRate(1.1);
        raceService.setSpeechRate(1.0);
        raceService.unloadIdleEngine();
        raceService.speak('Sentence 0. Sentence 1. Sentence 2.');

        // Sentence 0 plays cleanly while Sentence 1 is gated.
        await waitUntil(
          () =>
              racePlayer.isPlaying &&
              racePlayer.playCount >= 1 &&
              enteredFile.existsSync(),
        );
        final activeFile0 = File(racePlayer.playedDeviceFileSource!.path);
        final activeGenDir = activeFile0.parent;
        expect(activeGenDir.existsSync(), isTrue);
        expect(raceService.currentState.errorMessage, isNull);

        // Trigger Sentence 0 completion -> underrun on Sentence 1 -> release gate.
        racePlayer.triggerComplete();
        await waitUntil(() => raceService.currentState.isLoadingAudio);
        if (lockFile.existsSync()) lockFile.deleteSync();

        // Sentence 1 writes into activeGenDir without PathNotFoundException and plays.
        await waitUntil(
          () =>
              raceService.currentState.currentSentenceIndex == 1 &&
              racePlayer.isPlaying,
        );
        expect(raceService.currentState.errorMessage, isNull);
        expect(activeGenDir.existsSync(), isTrue);
        expect(File(racePlayer.playedDeviceFileSource!.path).existsSync(), isTrue);

        // Stop cleans up the active generation directory cleanly.
        raceService.stop();
        await waitUntil(() => !activeGenDir.existsSync());
      },
    );
  });
}

class _FakeMediaSessionBridge implements MediaSessionBridge {
  MediaSessionCallbacks? callbacks;
  int prepareCalls = 0;
  int releaseCalls = 0;
  final List<TtsPlaybackState> recordedStates = [];
  final StreamController<void> _clickController =
      StreamController<void>.broadcast();

  @override
  Future<void> initialize() async {}

  @override
  void bindCallbacks(MediaSessionCallbacks callbacks) {
    this.callbacks = callbacks;
  }

  @override
  Future<void> prepareForPlayback() async {
    prepareCalls++;
  }

  @override
  Future<void> releaseAudioSession() async {
    releaseCalls++;
  }

  @override
  void updateMetadata({
    required String id,
    required String title,
    required String album,
    String? artist,
    Uri? artUri,
  }) {}

  @override
  void updatePlaybackState({
    required TtsPlaybackState playbackState,
    required int sentenceIndex,
    required int totalSentences,
    bool isLoadingAudio = false,
  }) {
    recordedStates.add(playbackState);
  }

  @override
  Stream<void> get onNotificationClicked => _clickController.stream;

  @override
  void clearTransientInterruption() {}

  @override
  Future<void> dispose() async {
    await _clickController.close();
  }
}
