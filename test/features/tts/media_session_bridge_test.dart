import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:clock/clock.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/database/database_provider.dart';
import 'package:kawi/core/utils/wav_encoder.dart';
import 'package:kawi/features/reader/models/document_models.dart';
import 'package:kawi/features/reader/providers/document_content_provider.dart';
import 'package:kawi/features/reader/services/document_extractor.dart';
import 'package:kawi/features/tts/models/tts_models.dart';
import 'package:kawi/features/tts/models/tts_sleep_timer_state.dart';
import 'package:kawi/features/tts/providers/tts_provider.dart';
import 'package:kawi/features/tts/providers/tts_session_provider.dart';
import 'package:kawi/features/tts/providers/tts_sleep_timer_provider.dart';
import 'package:kawi/features/tts/services/audio_playback_service.dart';
import 'package:kawi/features/tts/services/media_session_bridge.dart';
import 'package:kawi/features/tts/services/tts_engine_bridge.dart';
import 'package:kawi/features/tts/services/tts_isolate_worker.dart';

import 'audio_playback_service_test.dart';

void _mockWorkerEntryPoint(SendPort mainSendPort) {
  TtsIsolateWorker.entryPointWithBridge(MockTtsEngineBridge.new)(mainSendPort);
}

class _FullSpyMediaSessionBridge implements MediaSessionBridge {
  MediaSessionCallbacks? callbacks;
  late final MediaButtonClickHandler buttonClickHandler =
      MediaButtonClickHandler(
        getCallbacks: () => callbacks,
        multiTapWindow: const Duration(milliseconds: 60),
      );
  late final AudioFocusPolicyHandler focusPolicyHandler =
      AudioFocusPolicyHandler(getCallbacks: () => callbacks);

  final StreamController<void> _clicks = StreamController<void>.broadcast();
  final List<
    ({String id, String title, String album, String? artist, Uri? artUri})
  >
  metadataUpdates = [];
  final List<
    ({
      TtsPlaybackState playbackState,
      int sentenceIndex,
      int total,
      bool isLoadingAudio,
    })
  >
  playbackStateUpdates = [];

  int prepareCount = 0;
  int releaseCount = 0;
  int clearTransientCount = 0;

  @override
  Future<void> initialize() async {}

  @override
  void bindCallbacks(MediaSessionCallbacks callbacks) {
    this.callbacks = callbacks;
  }

  @override
  Future<void> prepareForPlayback() async {
    prepareCount++;
    focusPolicyHandler.clearTransientInterruption();
  }

  @override
  Future<void> releaseAudioSession() async {
    releaseCount++;
    focusPolicyHandler.clearTransientInterruption();
  }

  @override
  void updateMetadata({
    required String id,
    required String title,
    required String album,
    String? artist,
    Uri? artUri,
  }) {
    metadataUpdates.add((
      id: id,
      title: title,
      album: album,
      artist: artist,
      artUri: artUri,
    ));
  }

  @override
  void updatePlaybackState({
    required TtsPlaybackState playbackState,
    required int sentenceIndex,
    required int totalSentences,
    bool isLoadingAudio = false,
  }) {
    playbackStateUpdates.add((
      playbackState: playbackState,
      sentenceIndex: sentenceIndex,
      total: totalSentences,
      isLoadingAudio: isLoadingAudio,
    ));
  }

  @override
  Stream<void> get onNotificationClicked => _clicks.stream;

  @override
  void clearTransientInterruption() {
    clearTransientCount++;
    focusPolicyHandler.clearTransientInterruption();
  }

  @override
  Future<void> dispose() async {
    buttonClickHandler.dispose();
    await _clicks.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('MediaButtonClickHandler unit tests', () {
    test(
      'routes single tap to Play/Pause, double tap to Next, triple tap to Previous',
      () async {
        var playing = false;
        var playCount = 0;
        var pauseCount = 0;
        var nextCount = 0;
        var prevCount = 0;

        final handler = MediaButtonClickHandler(
          multiTapWindow: const Duration(milliseconds: 50),
          getCallbacks: () => MediaSessionCallbacks(
            isPlaying: () => playing,
            onPlay: () {
              playing = true;
              playCount++;
            },
            onPause: () {
              playing = false;
              pauseCount++;
            },
            onStop: () {},
            onNext: () => nextCount++,
            onPrevious: () => prevCount++,
          ),
        );
        addTearDown(handler.dispose);

        // Single press -> Play
        handler.handleClick(MediaButton.media);
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(playCount, equals(1));
        expect(pauseCount, equals(0));
        expect(playing, isTrue);

        // Single press while playing -> Pause
        handler.handleClick(MediaButton.media);
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(pauseCount, equals(1));
        expect(playing, isFalse);

        // Double press -> Next (without toggling Play/Pause)
        handler.handleClick(MediaButton.media);
        await Future<void>.delayed(const Duration(milliseconds: 15));
        handler.handleClick(MediaButton.media);
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(nextCount, equals(1));
        expect(playCount, equals(1));

        // Triple press -> Previous immediately on 3rd tap
        handler.handleClick(MediaButton.media);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        handler.handleClick(MediaButton.media);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        handler.handleClick(MediaButton.media);
        expect(prevCount, equals(1));
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(prevCount, equals(1));
        expect(nextCount, equals(1));
      },
    );

    test('dedicated next and previous buttons fire immediately', () {
      var nextCount = 0;
      var prevCount = 0;
      final handler = MediaButtonClickHandler(
        getCallbacks: () => MediaSessionCallbacks(
          isPlaying: () => true,
          onPlay: () {},
          onPause: () {},
          onStop: () {},
          onNext: () => nextCount++,
          onPrevious: () => prevCount++,
        ),
      );
      addTearDown(handler.dispose);

      handler.handleClick(MediaButton.next);
      handler.handleClick(MediaButton.previous);
      expect(nextCount, equals(1));
      expect(prevCount, equals(1));
    });

    test(
      'KawiAudioHandler stops on notification delete and paused task removal, but keeps playing on active task removal',
      () async {
        var playing = false;
        var stopCount = 0;
        final handler = KawiAudioHandler(
          callbacks: MediaSessionCallbacks(
            isPlaying: () => playing,
            onPlay: () => playing = true,
            onPause: () => playing = false,
            onStop: () {
              playing = false;
              stopCount++;
            },
            onNext: () {},
            onPrevious: () {},
          ),
        );

        // Active playback + task removed -> keep playing
        playing = true;
        await handler.onTaskRemoved();
        expect(stopCount, equals(0));
        expect(playing, isTrue);

        // Paused + task removed -> stop & unload
        playing = false;
        await handler.onTaskRemoved();
        expect(stopCount, equals(1));

        // Notification swipe-dismiss -> always stop & unload
        playing = true;
        await handler.onNotificationDeleted();
        expect(stopCount, equals(2));
        expect(playing, isFalse);
      },
    );

    test(
      'AudioFocusPolicyHandler uses explicit onTransientPause without relying on post-callback ordering',
      () {
        var playing = true;
        var manualPauseCalls = 0;
        var transientPauseCalls = 0;
        var playCalls = 0;
        late final AudioFocusPolicyHandler policy;
        policy = AudioFocusPolicyHandler(
          getCallbacks: () => MediaSessionCallbacks(
            isPlaying: () => playing,
            onPlay: () {
              playing = true;
              playCalls++;
            },
            onPause: () {
              playing = false;
              manualPauseCalls++;
              policy.clearTransientInterruption();
            },
            onTransientPause: () {
              playing = false;
              transientPauseCalls++;
            },
            onStop: () => playing = false,
            onNext: () {},
            onPrevious: () {},
          ),
        );

        policy.handleInterruption(
          AudioInterruptionEvent(true, AudioInterruptionType.pause),
        );
        expect(transientPauseCalls, equals(1));
        expect(manualPauseCalls, equals(0));
        expect(policy.pausedByTransientInterruption, isTrue);
        expect(playing, isFalse);

        policy.handleInterruption(
          AudioInterruptionEvent(false, AudioInterruptionType.pause),
        );
        expect(playCalls, equals(1));
        expect(playing, isTrue);
        expect(policy.pausedByTransientInterruption, isFalse);
      },
    );
  });

  group('Android Lock-Screen & Bluetooth Media Controls integration', () {
    late AppDatabase db;
    late FakeAudioPlayer player;
    late _FullSpyMediaSessionBridge bridge;
    late AudioPlaybackService service;
    late DateTime currentNow;
    late ProviderContainer container;
    late Directory tempDir;
    late File coverFile;
    late DocumentEntry epubDoc;
    late DocumentEntry pdfDoc;

    Future<void> waitUntil(
      bool Function() predicate, {
      int maxIterations = 80,
    }) async {
      for (var i = 0; i < maxIterations; i++) {
        if (predicate()) return;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    setUp(() async {
      currentNow = DateTime(2026, 12, 8, 22, 30);
      db = AppDatabase(NativeDatabase.memory());
      player = FakeAudioPlayer();
      bridge = _FullSpyMediaSessionBridge();
      service = AudioPlaybackService(
        audioPlayer: player,
        mediaSessionBridge: bridge,
        workerEntryPoint: _mockWorkerEntryPoint,
      );
      await service.initialize();
      service.setActiveVoice(
        const TtsVoiceModel(
          id: 'mock_voice',
          name: 'Mock Voice',
          engineType: TtsEngineType.mock,
          isInstalled: true,
        ),
      );

      tempDir = await Directory.systemTemp.createTemp('kawi_media_test_');
      coverFile = File('${tempDir.path}/cover.bmp')
        ..writeAsBytesSync([0x42, 0x4D, 0x00, 0x00]);

      epubDoc = DocumentEntry(
        id: 'media-epub-1',
        title: 'Dune',
        author: 'Frank Herbert',
        filePath: '/tmp/dune.epub',
        coverPath: coverFile.path,
        format: 'epub',
        pageCount: 2,
        addedAt: DateTime(2026),
        isCompleted: false,
        fileSizeBytes: 1024,
      );
      pdfDoc = DocumentEntry(
        id: 'media-pdf-1',
        title: 'Linear Algebra Notes',
        filePath: '/tmp/notes.pdf',
        format: 'pdf',
        pageCount: 12,
        addedAt: DateTime(2026),
        isCompleted: false,
        fileSizeBytes: 2048,
      );
      await db.insertOrUpdateDocument(epubDoc.toCompanion(true));
      await db.insertOrUpdateDocument(pdfDoc.toCompanion(true));

      container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          ttsServiceProvider.overrideWithValue(service),
          sleepTimerClockProvider.overrideWithValue(Clock(() => currentNow)),
          documentChapterTitleProvider.overrideWith((ref, arg) async {
            if (arg.filePath == epubDoc.filePath) {
              return arg.chapterIndex == 0 ? 'Arrakis' : 'MuadDib';
            }
            return 'Page ${arg.chapterIndex + 1}';
          }),
          documentChapterNodesProvider.overrideWith((ref, arg) async {
            return switch (arg.chapterIndex) {
              0 => const [
                ParagraphNode([
                  TextSegment('First sentence. Second sentence. Third sentence.'),
                ]),
              ],
              1 => const [
                ParagraphNode([TextSegment('Chapter two sentence.')]),
              ],
              _ => const <DocumentNode>[],
            };
          }),
          documentPageContentProvider.overrideWith((ref, arg) async {
            return PageContent(
              pageIndex: arg.pageIndex,
              plainText: 'Page ${arg.pageIndex + 1} content sentence.',
              words: const [],
            );
          }),
        ],
      );
    });

    tearDown(() async {
      container.dispose();
      await db.close();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test(
      'publishes book title, chapter + author subtitle, and local cover artUri on start and chapter advance',
      () async {
        final sessionNotifier = container.read(ttsSessionProvider.notifier);

        await sessionNotifier.startSession(
          document: epubDoc,
          chapterIndex: 0,
          totalChapters: 2,
        );
        await waitUntil(
          () =>
              service.currentState.isPlaying &&
              bridge.metadataUpdates.any((m) => m.artist == 'Arrakis · Frank Herbert'),
        );

        final firstMeta = bridge.metadataUpdates.last;
        expect(firstMeta.title, equals('Dune'));
        expect(firstMeta.artist, equals('Arrakis · Frank Herbert'));
        expect(firstMeta.album, equals('Arrakis'));
        expect(firstMeta.artUri, equals(Uri.file(coverFile.path)));

        // Advance to chapter 1 -> metadata updates automatically
        await sessionNotifier.advanceToNextChapter();
        await waitUntil(
          () => bridge.metadataUpdates.any(
            (m) => m.artist == 'MuadDib · Frank Herbert',
          ),
        );
        expect(bridge.metadataUpdates.last.title, equals('Dune'));
      },
    );

    test(
      'fixed-layout PDF displays Page X of Y subtitle and refreshes on updateTotalChapters',
      () async {
        final sessionNotifier = container.read(ttsSessionProvider.notifier);

        await sessionNotifier.startSession(
          document: pdfDoc,
          chapterIndex: 0,
          totalChapters: 1,
        );
        await waitUntil(() => service.currentState.isPlaying);

        expect(bridge.metadataUpdates.last.title, equals('Linear Algebra Notes'));
        expect(bridge.metadataUpdates.last.artist, equals('Page 1 of 1'));
        expect(bridge.metadataUpdates.last.artUri, isNull);

        sessionNotifier.updateTotalChapters(pdfDoc.id, 12);
        expect(bridge.metadataUpdates.last.artist, equals('Page 1 of 12'));
      },
    );

    test(
      'Bluetooth media buttons route play/pause, next, previous, stop, and resume after sleep-timer pause',
      () async {
        final sessionNotifier = container.read(ttsSessionProvider.notifier);
        final timerNotifier = container.read(ttsSleepTimerProvider.notifier);

        await sessionNotifier.startSession(
          document: epubDoc,
          chapterIndex: 0,
          totalChapters: 2,
        );
        await waitUntil(
          () => service.currentState.isPlaying && player.isPlaying,
        );

        // Double tap -> skips to sentence 1
        bridge.buttonClickHandler.handleClick(MediaButton.media);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        bridge.buttonClickHandler.handleClick(MediaButton.media);
        await waitUntil(() => service.currentState.currentSentenceIndex == 1);

        // Triple tap -> skips back to sentence 0
        bridge.buttonClickHandler.handleClick(MediaButton.media);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        bridge.buttonClickHandler.handleClick(MediaButton.media);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        bridge.buttonClickHandler.handleClick(MediaButton.media);
        await waitUntil(() => service.currentState.currentSentenceIndex == 0);

        // Arm sleep timer and let it pause gracefully after sentence 0
        timerNotifier.setFixedDuration(
          const Duration(minutes: 15),
          documentId: epubDoc.id,
        );
        currentNow = currentNow.add(const Duration(minutes: 15));
        timerNotifier.syncWithClock();
        player.triggerComplete();
        await waitUntil(() => service.currentState.isPaused);
        expect(service.currentState.currentSentenceIndex, equals(1));
        expect(
          container.read(ttsSleepTimerProvider).mode,
          equals(TtsSleepTimerMode.off),
        );

        // Single tap on Bluetooth earbud resumes cleanly from sentence 1
        bridge.buttonClickHandler.handleClick(MediaButton.media);
        await waitUntil(() => service.currentState.isPlaying);
        expect(service.currentState.currentSentenceIndex, equals(1));

        // Notification Stop ends session and cancels any active sleep timer
        timerNotifier.setFixedDuration(
          const Duration(minutes: 15),
          documentId: epubDoc.id,
        );
        bridge.callbacks!.onStop();
        await waitUntil(() => service.currentState.isStopped);
        expect(container.read(ttsSessionProvider).isActive, isFalse);
        expect(
          container.read(ttsSleepTimerProvider).mode,
          equals(TtsSleepTimerMode.off),
        );
      },
    );

    test(
      'becoming noisy and audio focus interruptions pause TTS, freeze Sleep Timer, and respect manual user override',
      () async {
        final sessionNotifier = container.read(ttsSessionProvider.notifier);
        final timerNotifier = container.read(ttsSleepTimerProvider.notifier);

        await sessionNotifier.startSession(
          document: epubDoc,
          chapterIndex: 0,
          totalChapters: 2,
        );
        await waitUntil(
          () => service.currentState.isPlaying && player.isPlaying,
        );

        timerNotifier.setFixedDuration(
          const Duration(minutes: 20),
          documentId: epubDoc.id,
        );

        // 1. Becoming noisy (earbuds unplugged) -> pauses TTS, freezes timer, does NOT auto-resume
        bridge.focusPolicyHandler.handleBecomingNoisy();
        await waitUntil(() => service.currentState.isPaused);
        expect(
          container.read(ttsSleepTimerProvider).pausedRemaining,
          equals(const Duration(minutes: 20)),
        );
        expect(
          bridge.focusPolicyHandler.pausedByTransientInterruption,
          isFalse,
        );

        // Resume via play()
        container.read(ttsStateProvider.notifier).play();
        await waitUntil(() => service.currentState.isPlaying);

        // 2. Transient duck (navigation prompt) -> pauses & freezes timer, auto-resumes on end
        bridge.focusPolicyHandler.handleInterruption(
          AudioInterruptionEvent(true, AudioInterruptionType.duck),
        );
        await waitUntil(() => service.currentState.isPaused);
        expect(
          container.read(ttsSleepTimerProvider).targetEndTime,
          isNull,
        );
        expect(
          bridge.focusPolicyHandler.pausedByTransientInterruption,
          isTrue,
        );

        bridge.focusPolicyHandler.handleInterruption(
          AudioInterruptionEvent(false, AudioInterruptionType.duck),
        );
        await waitUntil(() => service.currentState.isPlaying);
        expect(
          container.read(ttsSleepTimerProvider).targetEndTime,
          isNotNull,
        );

        // 3. Transient pause (phone call) followed by manual user pause() overrides auto-resume
        bridge.focusPolicyHandler.handleInterruption(
          AudioInterruptionEvent(true, AudioInterruptionType.pause),
        );
        await waitUntil(() => service.currentState.isPaused);
        expect(
          bridge.focusPolicyHandler.pausedByTransientInterruption,
          isTrue,
        );

        final clearCountBeforeManual = bridge.clearTransientCount;
        container.read(ttsStateProvider.notifier).pause();
        expect(
          bridge.clearTransientCount,
          greaterThan(clearCountBeforeManual),
        );
        expect(
          bridge.focusPolicyHandler.pausedByTransientInterruption,
          isFalse,
        );

        // Phone call ends -> stays paused because user manually paused
        bridge.focusPolicyHandler.handleInterruption(
          AudioInterruptionEvent(false, AudioInterruptionType.pause),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(service.currentState.isPaused, isTrue);

        // 4. Manual play() also clears transient interruption flag
        container.read(ttsStateProvider.notifier).play();
        await waitUntil(() => service.currentState.isPlaying);
        expect(
          bridge.focusPolicyHandler.pausedByTransientInterruption,
          isFalse,
        );

        // 5. Permanent focus loss (unknown) -> pauses and never auto-resumes
        bridge.focusPolicyHandler.handleInterruption(
          AudioInterruptionEvent(true, AudioInterruptionType.unknown),
        );
        await waitUntil(() => service.currentState.isPaused);
        bridge.focusPolicyHandler.handleInterruption(
          AudioInterruptionEvent(false, AudioInterruptionType.unknown),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(service.currentState.isPaused, isTrue);
      },
    );

    test(
      'createPlatformMediaSessionBridge returns NoopMediaSessionBridge in non-Android/test environments',
      () async {
        final platformBridge = createPlatformMediaSessionBridge();
        expect(platformBridge, isA<NoopMediaSessionBridge>());
        await platformBridge.initialize();
        await platformBridge.prepareForPlayback();
        platformBridge.updateMetadata(
          id: 'id',
          title: 'Title',
          album: 'Album',
          artist: 'Artist',
        );
        platformBridge.updatePlaybackState(
          playbackState: TtsPlaybackState.playing,
          sentenceIndex: 0,
          totalSentences: 1,
        );
        platformBridge.clearTransientInterruption();
        await platformBridge.releaseAudioSession();
        await platformBridge.dispose();
      },
    );

    test(
      'becoming noisy during loading pauses synchronously, ignores stale in-flight playing/audio events, and resumes cleanly',
      () async {
        final sessionNotifier = container.read(ttsSessionProvider.notifier);

        await sessionNotifier.startSession(
          document: epubDoc,
          chapterIndex: 0,
          totalChapters: 2,
        );

        // Immediately treat as becoming noisy before audio starts outputting
        expect(bridge.callbacks!.isPlaying(), isTrue);
        bridge.focusPolicyHandler.handleBecomingNoisy();

        // Synchronous local pause immediately flips state & isPlaying()
        expect(service.currentState.isPaused, isTrue);
        expect(service.currentState.isLoadingAudio, isFalse);
        expect(bridge.callbacks!.isPlaying(), isFalse);
        expect(service.debugPausedAtSentenceBoundary, isTrue);

        // Simulate stale in-flight StateUpdatedEvent(playing) & PlayAudioBytesEvent
        final wavBytes = encodeWav(
          samples: const [0.1, -0.1, 0.2, -0.2],
          sampleRate: 24000,
        );
        service.debugHandleWorkerEvent(
          StateUpdatedEvent(
            service.currentState.copyWith(
              playbackState: TtsPlaybackState.playing,
              currentSentenceIndex: 0,
              totalSentences: 3,
            ),
          ),
        );
        service.debugHandleWorkerEvent(
          PlayAudioBytesEvent(
            sentenceIndex: 0,
            wavBytes: wavBytes,
            durationMs: 200,
            sentenceText: 'First sentence.',
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 80));

        expect(service.currentState.isPaused, isTrue);
        expect(player.playCount, equals(0));
        expect(player.isPlaying, isFalse);

        // Resuming afterward transparently re-synthesizes sentence 0
        bridge.callbacks!.onPlay();
        await waitUntil(
          () => service.currentState.isPlaying && player.isPlaying,
        );
        expect(service.currentState.currentSentenceIndex, equals(0));
        expect(player.playCount, equals(1));
      },
    );

    test(
      'lock-screen Play after paused unload and duplicate pause re-synthesizes exact sentence and reports buffering state',
      () async {
        final sessionNotifier = container.read(ttsSessionProvider.notifier);

        await sessionNotifier.startSession(
          document: epubDoc,
          chapterIndex: 0,
          totalChapters: 2,
        );
        await waitUntil(
          () => service.currentState.isPlaying && player.isPlaying,
        );

        // Advance to sentence 1 and pause
        bridge.callbacks!.onNext();
        await waitUntil(
          () =>
              service.currentState.isPlaying &&
              service.currentState.currentSentenceIndex == 1 &&
              player.isPlaying,
        );
        final playsBeforePause = player.playCount;

        bridge.callbacks!.onPause();
        expect(service.currentState.isPaused, isTrue);
        expect(service.currentState.currentSentenceIndex, equals(1));

        // Simulate idle ORT session unload + duplicate pause while unloaded
        service.debugHandleWorkerEvent(const EngineSessionUnloadedEvent());
        expect(service.debugPausedAtSentenceBoundary, isTrue);
        service.pause();
        expect(service.debugPausedAtSentenceBoundary, isTrue);

        // Mid-sentence stale PlayAudioBytesEvent must never play while paused
        final wavBytes = encodeWav(
          samples: const [0.1, -0.1, 0.2, -0.2],
          sampleRate: 24000,
        );
        service.debugHandleWorkerEvent(
          PlayAudioBytesEvent(
            sentenceIndex: 1,
            wavBytes: wavBytes,
            durationMs: 200,
            sentenceText: 'Second sentence.',
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(player.playCount, equals(playsBeforePause));

        // Lock-screen Play reports buffering state and re-synthesizes sentence 1
        bridge.playbackStateUpdates.clear();
        bridge.callbacks!.onPlay();
        expect(
          bridge.playbackStateUpdates.any(
            (u) =>
                u.playbackState == TtsPlaybackState.playing && u.isLoadingAudio,
          ),
          isTrue,
        );
        await waitUntil(
          () =>
              service.currentState.isPlaying &&
              player.isPlaying &&
              player.playCount > playsBeforePause,
        );
        expect(service.currentState.currentSentenceIndex, equals(1));
      },
    );

    test(
      'lock-screen Next and Previous while paused keep session alive and synthesize selected sentence on Play',
      () async {
        final sessionNotifier = container.read(ttsSessionProvider.notifier);

        await sessionNotifier.startSession(
          document: epubDoc,
          chapterIndex: 0,
          totalChapters: 2,
        );
        await waitUntil(
          () => service.currentState.isPlaying && player.isPlaying,
        );

        bridge.callbacks!.onPause();
        expect(service.currentState.isPaused, isTrue);

        // Tap Next on lock-screen while paused -> stays paused, moves to sentence 1
        bridge.callbacks!.onNext();
        await waitUntil(
          () =>
              service.currentState.isPaused &&
              service.currentState.currentSentenceIndex == 1,
        );
        expect(container.read(ttsSessionProvider).isActive, isTrue);
        expect(service.debugPausedAtSentenceBoundary, isTrue);

        // Tap Previous while paused -> stays paused, moves back to sentence 0
        bridge.callbacks!.onPrevious();
        await waitUntil(
          () =>
              service.currentState.isPaused &&
              service.currentState.currentSentenceIndex == 0,
        );
        expect(container.read(ttsSessionProvider).isActive, isTrue);

        // Move to sentence 1 and press Play -> synthesizes sentence 1 cleanly
        bridge.callbacks!.onNext();
        await waitUntil(
          () =>
              service.currentState.isPaused &&
              service.currentState.currentSentenceIndex == 1,
        );
        final playsBeforePlay = player.playCount;
        bridge.callbacks!.onPlay();
        await waitUntil(
          () =>
              service.currentState.isPlaying &&
              player.isPlaying &&
              player.playCount > playsBeforePlay,
        );
        expect(service.currentState.currentSentenceIndex, equals(1));
      },
    );

    test(
      'mid-sentence pause caches in-flight PrebufferedAudioBytesEvent without playing it',
      () async {
        final sessionNotifier = container.read(ttsSessionProvider.notifier);

        await sessionNotifier.startSession(
          document: epubDoc,
          chapterIndex: 0,
          totalChapters: 2,
        );
        await waitUntil(
          () => service.currentState.isPlaying && player.isPlaying,
        );
        final playsBeforePause = player.playCount;

        bridge.callbacks!.onPause();
        expect(service.currentState.isPaused, isTrue);
        expect(service.debugPausedAtSentenceBoundary, isFalse);

        final wavBytes = encodeWav(
          samples: const [0.1, -0.1, 0.2, -0.2],
          sampleRate: 24000,
        );
        service.debugHandleWorkerEvent(
          PrebufferedAudioBytesEvent(
            sentenceIndex: 1,
            wavBytes: wavBytes,
            durationMs: 200,
            sentenceText: 'Second sentence.',
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 60));

        expect(player.playCount, equals(playsBeforePause));
        expect(service.currentState.isPaused, isTrue);
        expect(service.prebufferedSentenceIndex, equals(1));
      },
    );
  });
}
