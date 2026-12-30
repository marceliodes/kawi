import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/database/database_provider.dart';
import 'package:kawi/core/theme/reader_theme.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';
import 'package:kawi/core/utils/wav_encoder.dart';
import 'package:kawi/features/tts/models/tts_models.dart';
import 'package:kawi/features/tts/providers/tts_provider.dart';
import 'package:kawi/features/tts/providers/tts_session_provider.dart';
import 'package:kawi/features/tts/providers/voice_manager_provider.dart';
import 'package:kawi/features/tts/providers/voice_preview_provider.dart';
import 'package:kawi/features/tts/screens/voice_manager_screen.dart';
import 'package:kawi/features/tts/services/audio_playback_service.dart';
import 'package:kawi/features/tts/services/tts_engine_bridge.dart';
import 'package:kawi/features/tts/services/tts_isolate_worker.dart';
import 'package:kawi/features/tts/services/voice_manager_service.dart';
import 'package:kawi/shared/widgets/settings_modal.dart';
import 'package:material_ui/material_ui.dart';

class _FakeAudioPlayer extends Fake implements AudioPlayer {
  final StreamController<void> _completeController =
      StreamController<void>.broadcast();
  final List<String> playedPaths = [];
  int playCount = 0;
  int pauseCount = 0;
  int stopCount = 0;
  int releaseCount = 0;
  Completer<void>? playGate;
  Object? playError;

  @override
  Stream<void> get onPlayerComplete => _completeController.stream;

  @override
  Future<void> play(
    Source source, {
    double? volume,
    double? balance,
    AudioContext? ctx,
    Duration? position,
    PlayerMode? mode,
  }) async {
    if (source is DeviceFileSource) {
      playedPaths.add(source.path);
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
    playCount++;
  }

  @override
  Future<void> pause() async {
    pauseCount++;
  }

  @override
  Future<void> resume() async {}

  @override
  Future<void> stop() async {
    stopCount++;
  }

  @override
  Future<void> release() async {
    releaseCount++;
  }

  @override
  Future<void> dispose() async {
    await _completeController.close();
  }

  void triggerComplete() {
    _completeController.add(null);
  }
}

class _NeverEmittingBridge extends MockTtsEngineBridge {
  @override
  Future<void> speak(
    String text, {
    double rate = 1.0,
    double pitch = 1.0,
    bool Function()? isCancelled,
    required UtteranceDoneCallback onDone,
    AudioBytesCallback? onAudioBytes,
  }) async {
    while (isCancelled?.call() != true) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }
}

class _ParitySpyBridge extends MockTtsEngineBridge {
  _ParitySpyBridge(this.events);

  final List<String> events;
  int activeCalls = 0;
  int maxConcurrentCalls = 0;
  String? currentVoiceId;

  @override
  Future<void> initialize({
    required TtsVoiceModel voice,
    RootIsolateToken? rootIsolateToken,
  }) async {
    currentVoiceId = voice.id;
    events.add('init:${voice.id}');
    await super.initialize(voice: voice, rootIsolateToken: rootIsolateToken);
  }

  @override
  Future<void> speak(
    String text, {
    double rate = 1.0,
    double pitch = 1.0,
    bool Function()? isCancelled,
    required UtteranceDoneCallback onDone,
    AudioBytesCallback? onAudioBytes,
  }) async {
    activeCalls++;
    if (activeCalls > maxConcurrentCalls) {
      maxConcurrentCalls = activeCalls;
    }
    events.add('speak:${currentVoiceId ?? 'none'}:$text');
    try {
      await super.speak(
        text,
        rate: rate,
        pitch: pitch,
        isCancelled: isCancelled,
        onDone: onDone,
        onAudioBytes: onAudioBytes,
      );
    } finally {
      activeCalls--;
    }
  }

  @override
  Future<void> dispose() async {
    events.add('dispose:${currentVoiceId ?? 'none'}');
    await super.dispose();
  }
}

class _FakeVoiceManagerService extends VoiceManagerService {
  _FakeVoiceManagerService(this._voices);
  final List<TtsVoiceModel> _voices;

  @override
  Future<List<TtsVoiceModel>> loadAllVoices() async => List.from(_voices);

  @override
  Future<int> calculateTotalDiskUsage() async =>
      _voices.where((v) => v.isInstalled).fold<int>(0, (s, v) => s + v.sizeBytes);

  @override
  Future<TtsStorageSummary> calculateStorageSummary({
    required bool isKokoroInstalled,
  }) async {
    final kokoroBytes = isKokoroInstalled
        ? (_voices
                  .where(
                    (v) => v.engineType == TtsEngineType.kokoro && v.isInstalled,
                  )
                  .firstOrNull
                  ?.sizeBytes ??
              0)
        : 0;
    final piperMap = <String, int>{};
    var piperTotal = 0;
    for (final v in _voices) {
      if (v.engineType == TtsEngineType.piper && v.isInstalled) {
        piperMap[v.id] = v.sizeBytes;
        piperTotal += v.sizeBytes;
      }
    }
    return TtsStorageSummary(
      kokoroBundleBytes: kokoroBytes,
      piperVoiceBytesById: piperMap,
      totalDiskUsageBytes: kokoroBytes + piperTotal,
    );
  }
}

class _RecordingVoicePreviewNotifier extends VoicePreviewNotifier {
  final List<TtsVoiceModel> toggledVoices = [];
  final List<bool> stopUnloadFlags = [];
  int clearErrorCalls = 0;

  @override
  VoicePreviewState build() => const VoicePreviewState.idle();

  void emit(VoicePreviewState next) {
    state = next;
  }

  @override
  Future<void> togglePreview(TtsVoiceModel voice) async {
    toggledVoices.add(voice);
  }

  @override
  void stopPreview({bool unloadNonActivePreviewEngine = false}) {
    stopUnloadFlags.add(unloadNonActivePreviewEngine);
  }

  @override
  void clearError() {
    clearErrorCalls++;
    state = const VoicePreviewState.idle();
  }
}

class _StaticVoiceManagerNotifier extends VoiceManagerNotifier {
  _StaticVoiceManagerNotifier(this._initialState);
  final VoiceManagerState _initialState;
  final List<TtsVoiceModel> selectedVoices = [];

  @override
  VoiceManagerState build() => _initialState;

  @override
  Future<void> refresh({bool showLoading = true}) async {}

  @override
  void selectVoice(TtsVoiceModel voice, {bool initializeImmediately = false}) {
    selectedVoices.add(voice);
    state = state.copyWith(activeVoice: voice);
  }
}

Uint8List _sampleWav({int samples = 2205, int sampleRate = 22050}) {
  return encodeWav(samples: Float32List(samples), sampleRate: sampleRate);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const kokoroDefault = TtsVoiceModel(
    id: 'kokoro-default',
    name: 'Kokoro - Default (af)',
    engineType: TtsEngineType.kokoro,
    voiceStyle: 'Default',
    isInstalled: true,
    sizeBytes: 86 * 1024 * 1024,
  );
  const kokoroBella = TtsVoiceModel(
    id: 'kokoro-bella',
    name: 'Kokoro - Bella (af_bella)',
    engineType: TtsEngineType.kokoro,
    voiceStyle: 'Bella',
    isInstalled: true,
    sizeBytes: 86 * 1024 * 1024,
  );
  const piperLessac = TtsVoiceModel(
    id: 'piper-en_US-lessac-medium',
    name: 'Piper - Lessac',
    engineType: TtsEngineType.piper,
    isInstalled: true,
    isDefault: true,
    sizeBytes: 36 * 1024 * 1024,
  );
  const piperAmy = TtsVoiceModel(
    id: 'piper-en_US-amy-medium',
    name: 'Piper - Amy',
    engineType: TtsEngineType.piper,
    isInstalled: true,
    sizeBytes: 35 * 1024 * 1024,
  );

  group('AudioPlaybackService preview lifecycle & race safety', () {
    late _FakeAudioPlayer fakePlayer;
    late AudioPlaybackService service;

    setUp(() {
      fakePlayer = _FakeAudioPlayer();
      service = AudioPlaybackService(
        audioPlayer: fakePlayer,
        workerEntryPoint: TtsIsolateWorker.entryPointWithBridge(
          MockTtsEngineBridge.new,
          lookaheadDepth: 0,
        ),
        completionWatchdogGrace: const Duration(milliseconds: 500),
      );
    });

    tearDown(() {
      service.dispose();
    });

    test('transitions idle -> loading -> playing -> idle and deletes temp WAV', () async {
      await service.initialize();
      expect(service.previewStateNotifier.value.status, VoicePreviewStatus.idle);

      final future = service.previewVoice(piperLessac);
      await future;

      // Wait for worker mock synthesis -> playing
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (service.previewStateNotifier.value.status !=
              VoicePreviewStatus.playing &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(
        service.previewStateNotifier.value.status,
        VoicePreviewStatus.playing,
      );
      expect(service.previewStateNotifier.value.voiceId, piperLessac.id);
      expect(fakePlayer.playedPaths, isNotEmpty);
      final previewPath = fakePlayer.playedPaths.last;
      expect(previewPath, contains('kawi_tts_preview'));
      expect(File(previewPath).existsSync(), isTrue);

      fakePlayer.triggerComplete();
      final idleDeadline = DateTime.now().add(const Duration(seconds: 2));
      while (service.previewStateNotifier.value.status !=
              VoicePreviewStatus.idle &&
          DateTime.now().isBefore(idleDeadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(service.previewStateNotifier.value.status, VoicePreviewStatus.idle);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(File(previewPath).existsSync(), isFalse);
    });

    test('stale PreviewAudioBytesEvent and PreviewFailedEvent are discarded after superseding preview', () async {
      // Use a fresh service with a silent/never-completing preview bridge so
      // injected worker events deterministically test stale-request discarding.
      final racePlayer = _FakeAudioPlayer();
      final raceService = AudioPlaybackService(
        audioPlayer: racePlayer,
        workerEntryPoint: TtsIsolateWorker.entryPointWithBridge(
          _NeverEmittingBridge.new,
          lookaheadDepth: 0,
        ),
        completionWatchdogGrace: const Duration(milliseconds: 500),
      );
      addTearDown(raceService.dispose);

      raceService.previewVoice(piperLessac);
      final reqA = raceService.previewStateNotifier.value.requestId;
      expect(raceService.previewStateNotifier.value.status, VoicePreviewStatus.loading);
      expect(raceService.previewStateNotifier.value.voiceId, piperLessac.id);

      raceService.previewVoice(piperAmy);
      final reqB = raceService.previewStateNotifier.value.requestId;
      expect(reqB, greaterThan(reqA));
      expect(raceService.previewStateNotifier.value.voiceId, piperAmy.id);

      // Inject stale audio and stale failure for Voice A
      raceService.debugHandleWorkerEvent(
        PreviewAudioBytesEvent(
          requestId: reqA,
          voiceId: piperLessac.id,
          wavBytes: _sampleWav(),
          durationMs: 100,
        ),
      );
      raceService.debugHandleWorkerEvent(
        PreviewFailedEvent(
          requestId: reqA,
          voiceId: piperLessac.id,
          errorMessage: 'stale error',
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(racePlayer.playCount, 0);
      expect(raceService.previewStateNotifier.value.status, VoicePreviewStatus.loading);
      expect(raceService.previewStateNotifier.value.voiceId, piperAmy.id);

      // Inject valid audio for Voice B
      raceService.debugHandleWorkerEvent(
        PreviewAudioBytesEvent(
          requestId: reqB,
          voiceId: piperAmy.id,
          wavBytes: _sampleWav(),
          durationMs: 100,
        ),
      );
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (raceService.previewStateNotifier.value.status !=
              VoicePreviewStatus.playing &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(racePlayer.playCount, 1);
      expect(raceService.previewStateNotifier.value.voiceId, piperAmy.id);
    });

    test('stopPreview cancels loading and playing states cleanly', () async {
      await service.initialize();
      await service.previewVoice(piperLessac);
      expect(service.previewStateNotifier.value.status, VoicePreviewStatus.loading);

      service.stopPreview();
      expect(service.previewStateNotifier.value.status, VoicePreviewStatus.idle);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(fakePlayer.playCount, 0);
    });

    test('previewVoice pauses active book playback, marks sentence boundary, and prevents false advance on stop', () async {
      await service.initialize();
      service.setActiveVoice(piperLessac);
      service.loadText(
        'Sentence zero. Sentence one. Sentence two. Sentence three. Sentence four.',
        startSentenceIndex: 2,
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await service.playWavBytes(
        _sampleWav(samples: 4410),
        sentenceIndex: 2,
        durationMs: 200,
        sentenceText: 'Sentence two.',
      );
      expect(service.currentState.isPlaying, isTrue);
      expect(service.currentState.currentSentenceIndex, 2);

      // Start preview while book audio is actively playing
      final previewFuture = service.previewVoice(piperAmy);
      expect(service.currentState.isPaused, isTrue);
      expect(service.debugPausedAtSentenceBoundary, isTrue);
      expect(service.currentState.currentSentenceIndex, 2);

      // Simulated onPlayerComplete from stopping book AudioPlayer must NOT advance book
      fakePlayer.triggerComplete();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await previewFuture;
      expect(service.currentState.currentSentenceIndex, 2);
      expect(service.currentState.isPaused, isTrue);
    });

    test('preview error does NOT pollute book TtsState errorMessage', () async {
      await service.previewVoice(kokoroDefault);
      final reqId = service.previewStateNotifier.value.requestId;

      service.debugHandleWorkerEvent(
        PreviewFailedEvent(
          requestId: reqId,
          voiceId: kokoroDefault.id,
          errorMessage: 'Kokoro init failed',
        ),
      );
      expect(service.previewStateNotifier.value.status, VoicePreviewStatus.error);
      expect(
        service.previewStateNotifier.value.errorMessage,
        'Kokoro init failed',
      );
      expect(service.currentState.errorMessage, isNull);
    });
  });

  group('TtsIsolateWorker preview serialization & book-resume voice parity', () {
    test('resuming a paused book after previewing a different voice re-initializes the configured book voice cleanly', () async {
      final events = <String>[];
      final receivePort = ReceivePort();
      final workerEvents = <TtsEvent>[];
      final sub = receivePort.listen((msg) {
        if (msg is TtsEvent) workerEvents.add(msg);
      });

      final bridge = _ParitySpyBridge(events);
      final worker = TtsIsolateWorker(
        receivePort.sendPort,
        bridge,
        0,
      );

      try {
        // Configure & play book with Voice A (Piper Lessac)
        worker.handleCommandForTesting(
          const ConfigureVoiceCommand(voice: piperLessac),
        );
        worker.handleCommandForTesting(
          const LoadTextCommand('First book sentence. Second book sentence.'),
        );
        worker.handleCommandForTesting(const PlayCommand());
        await Future<void>.delayed(const Duration(milliseconds: 40));

        expect(bridge.currentVoiceId, piperLessac.id);

        // Pause book
        worker.handleCommandForTesting(const PauseCommand());
        await Future<void>.delayed(const Duration(milliseconds: 20));

        // Preview Voice B (Piper Amy)
        worker.handleCommandForTesting(
          const PreviewVoiceCommand(
            voice: piperAmy,
            text: kVoicePreviewSampleText,
            requestId: 1,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 40));

        expect(bridge.currentVoiceId, piperAmy.id);
        expect(
          workerEvents.whereType<PreviewAudioBytesEvent>().length,
          1,
        );
        expect(
          workerEvents.whereType<PreviewAudioBytesEvent>().first.voiceId,
          piperAmy.id,
        );

        // Ensure zero overlapping synthesis calls occurred
        expect(bridge.maxConcurrentCalls, 1);

        // Resume book -> worker MUST detect mismatch (amy != lessac) and re-init Lessac!
        events.clear();
        worker.handleCommandForTesting(const PlayCommand());
        await Future<void>.delayed(const Duration(milliseconds: 40));

        expect(bridge.currentVoiceId, piperLessac.id);
        expect(events, contains('init:${piperLessac.id}'));
        expect(
          events.any(
            (e) =>
                e.startsWith('speak:${piperLessac.id}:') &&
                e.contains('First book sentence'),
          ),
          isTrue,
        );

        worker.handleCommandForTesting(const DisposeCommand());
      } finally {
        await sub.cancel();
        receivePort.close();
      }
    });

    test('CancelPreviewCommand(unloadIfNonActive: true) unloads non-active preview engine while keeping active engine warm', () async {
      final events = <String>[];
      final receivePort = ReceivePort();
      final sub = receivePort.listen((_) {});

      final bridge = _ParitySpyBridge(events);
      final worker = TtsIsolateWorker(receivePort.sendPort, bridge, 0);

      try {
        worker.handleCommandForTesting(
          const ConfigureVoiceCommand(voice: piperLessac),
        );
        worker.handleCommandForTesting(
          const PreviewVoiceCommand(
            voice: piperAmy,
            text: kVoicePreviewSampleText,
            requestId: 1,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(bridge.isInitialized, isTrue);
        expect(bridge.currentVoiceId, piperAmy.id);

        events.clear();
        worker.handleCommandForTesting(
          const CancelPreviewCommand(requestId: 2, unloadIfNonActive: true),
        );
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(events, contains('dispose:${piperAmy.id}'));
        expect(bridge.isInitialized, isFalse);

        // Now initialize configured active voice and preview it -> dismiss keeps it warm
        worker.handleCommandForTesting(
          const PreviewVoiceCommand(
            voice: piperLessac,
            text: kVoicePreviewSampleText,
            requestId: 3,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(bridge.isInitialized, isTrue);
        expect(bridge.currentVoiceId, piperLessac.id);

        events.clear();
        worker.handleCommandForTesting(
          const CancelPreviewCommand(requestId: 4, unloadIfNonActive: true),
        );
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(events, isNot(contains('dispose:${piperLessac.id}')));
        expect(bridge.isInitialized, isTrue);

        worker.handleCommandForTesting(const DisposeCommand());
      } finally {
        await sub.cancel();
        receivePort.close();
      }
    });
  });

  group('KokoroEngineBridge honest preview self-test', () {
    tearDown(KokoroEngineBridge.resetAvailability);

    test('initialize(allowPiperFallback: false) throws on failure and does not disable Kokoro globally', () async {
      final bridge = KokoroEngineBridge(
        sessionFactoryOverride: (_, _) async {
          throw StateError('Simulated ONNX init failure');
        },
      );

      await expectLater(
        bridge.initialize(
          voice: kokoroDefault,
          allowPiperFallback: false,
        ),
        throwsA(isA<StateError>()),
      );
      expect(bridge.isInitialized, isFalse);
      expect(bridge.isUsingPiperFallback, isFalse);
      expect(KokoroEngineBridge.isKokoroSupported, isTrue);
      await bridge.dispose();
    });
  });

  group('VoicePreviewNotifier lazy behavior & non-destructive persistence', () {
    test('build and stopPreview never instantiate ttsServiceProvider eagerly', () {
      var serviceCreated = false;
      final container = ProviderContainer(
        overrides: [
          ttsServiceProvider.overrideWith((ref) {
            serviceCreated = true;
            return AudioPlaybackService(audioPlayer: _FakeAudioPlayer());
          }),
        ],
      );
      addTearDown(container.dispose);

      expect(container.read(voicePreviewProvider), const VoicePreviewState.idle());
      container.read(voicePreviewProvider.notifier).stopPreview();
      expect(serviceCreated, isFalse);
    });

    test('previewing another voice never overwrites persisted activeVoice or last_kokoro_voice_id', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);

      final fakeAudioService = AudioPlaybackService(
        audioPlayer: _FakeAudioPlayer(),
        workerEntryPoint: TtsIsolateWorker.entryPointWithBridge(
          MockTtsEngineBridge.new,
          lookaheadDepth: 0,
        ),
      );
      addTearDown(fakeAudioService.dispose);

      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          voiceManagerServiceProvider.overrideWithValue(
            _FakeVoiceManagerService([
              piperLessac,
              piperAmy,
              kokoroDefault,
              kokoroBella,
            ]),
          ),
          ttsServiceProvider.overrideWithValue(fakeAudioService),
        ],
      );
      addTearDown(container.dispose);

      await container.read(voiceManagerProvider.notifier).refresh();
      container.read(voiceManagerProvider.notifier).selectVoice(kokoroDefault);
      container.read(voiceManagerProvider.notifier).selectVoice(piperLessac);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(await db.getSetting('active_voice_id'), piperLessac.id);
      expect(await db.getSetting('last_kokoro_voice_id'), kokoroDefault.id);

      // Preview Piper Amy and Kokoro Bella
      await container.read(voicePreviewProvider.notifier).startPreview(piperAmy);
      await container.read(voicePreviewProvider.notifier).startPreview(kokoroBella);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(container.read(voiceManagerProvider).activeVoice?.id, piperLessac.id);
      expect(container.read(voiceManagerProvider).lastKokoroVoiceId, kokoroDefault.id);
      expect(await db.getSetting('active_voice_id'), piperLessac.id);
      expect(await db.getSetting('active_voice_engine'), 'piper');
      expect(await db.getSetting('last_kokoro_voice_id'), kokoroDefault.id);
      // Session remains untouched
      expect(container.read(ttsSessionProvider).isActive, isFalse);
    });
  });

  group('VoiceManagerScreen & SettingsModal preview UI', () {
    testWidgets('VoiceManagerScreen supports non-destructive Kokoro audition when Piper is active, button states, inline error, and stop-on-dispose', (
      tester,
    ) async {
      late _RecordingVoicePreviewNotifier previewNotifier;
      late _StaticVoiceManagerNotifier vmNotifier;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            voiceManagerProvider.overrideWith(() {
              vmNotifier = _StaticVoiceManagerNotifier(
                const VoiceManagerState(
                  voices: [kokoroDefault, kokoroBella, piperLessac, piperAmy],
                  activeVoice: piperLessac,
                ),
              );
              return vmNotifier;
            }),
            voicePreviewProvider.overrideWith(() {
              previewNotifier = _RecordingVoicePreviewNotifier();
              return previewNotifier;
            }),
          ],
          child: ReaderTheme(
            data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
            child: const MaterialApp(
              home: Scaffold(body: VoiceManagerScreen()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Switch Kokoro style dropdown to Bella while Piper is active -> must NOT selectVoice!
      await tester.tap(find.byType(DropdownButton<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Kokoro - Bella (af_bella)').last);
      await tester.pumpAndSettle();

      expect(vmNotifier.selectedVoices, isEmpty);

      // Tap preview on Kokoro card -> previews Bella non-destructively
      await tester.tap(find.byTooltip('Preview Kokoro - Bella (af_bella)'));
      await tester.pump();
      expect(previewNotifier.toggledVoices.last.id, kokoroBella.id);

      // Tap preview on installed Piper Amy card
      final amyPreview = find.byTooltip('Preview Piper - Amy');
      await tester.ensureVisible(amyPreview);
      await tester.pumpAndSettle();
      await tester.tap(amyPreview);
      await tester.pump();
      expect(previewNotifier.toggledVoices.last.id, piperAmy.id);

      // Verify loading -> playing -> error UI states
      previewNotifier.emit(
        const VoicePreviewState(
          status: VoicePreviewStatus.loading,
          voiceId: 'piper-en_US-amy-medium',
          requestId: 1,
        ),
      );
      await tester.pump();
      expect(find.byTooltip('Cancel preview'), findsOneWidget);

      previewNotifier.emit(
        const VoicePreviewState(
          status: VoicePreviewStatus.playing,
          voiceId: 'piper-en_US-amy-medium',
          requestId: 1,
        ),
      );
      await tester.pump();
      expect(find.byTooltip('Stop preview'), findsOneWidget);

      previewNotifier.emit(
        const VoicePreviewState(
          status: VoicePreviewStatus.error,
          voiceId: 'kokoro-bella',
          requestId: 2,
          errorMessage: 'Failed to initialize Kokoro - Bella (af_bella)',
        ),
      );
      await tester.pump();
      expect(
        find.text('Failed to initialize Kokoro - Bella (af_bella)'),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('Dismiss preview error'));
      await tester.pump();
      expect(previewNotifier.clearErrorCalls, 1);

      // Disposing VoiceManagerScreen cancels preview and unloads non-active engine
      await tester.pumpWidget(const SizedBox.shrink());
      expect(previewNotifier.stopUnloadFlags, contains(true));
    });

    testWidgets('SettingsModal Audio tab places preview button cleanly without extra rows and stops preview on tab change', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);

      late _RecordingVoicePreviewNotifier previewNotifier;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            voiceManagerProvider.overrideWith(
              () => _StaticVoiceManagerNotifier(
                const VoiceManagerState(
                  voices: [kokoroDefault, kokoroBella, piperLessac],
                  activeVoice: kokoroDefault,
                ),
              ),
            ),
            voicePreviewProvider.overrideWith(() {
              previewNotifier = _RecordingVoicePreviewNotifier();
              return previewNotifier;
            }),
          ],
          child: ReaderTheme(
            data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
            child: const MaterialApp(
              home: Scaffold(
                body: SettingsModal(initialTab: SettingsTab.audio),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Deduplicated Kokoro Neural top dropdown intact + preview button on Speaker Style row
      expect(find.text('Kokoro Neural'), findsOneWidget);
      expect(find.text('Speaker Style:'), findsOneWidget);
      await tester.tap(find.byTooltip('Preview Kokoro - Default (af)'));
      await tester.pump();
      expect(previewNotifier.toggledVoices.single.id, kokoroDefault.id);

      // Switching away from Audio tab cancels preview and unloads non-active engine
      await tester.tap(find.text('Display'));
      await tester.pumpAndSettle();
      expect(previewNotifier.stopUnloadFlags, contains(true));
    });
  });
}
