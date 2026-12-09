import 'dart:isolate';

import 'package:clock/clock.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/database/database_provider.dart';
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

class _NoopSpyBridge extends NoopMediaSessionBridge {
  int releaseCount = 0;

  @override
  Future<void> releaseAudioSession() async {
    releaseCount++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('formatSleepTimerDuration', () {
    test('formats durations with ceiling seconds and MM:SS padding', () {
      expect(
        formatSleepTimerDuration(const Duration(minutes: 15)),
        equals('15:00'),
      );
      expect(
        formatSleepTimerDuration(const Duration(minutes: 14, seconds: 20)),
        equals('14:20'),
      );
      expect(
        formatSleepTimerDuration(const Duration(milliseconds: 1)),
        equals('00:01'),
      );
      expect(formatSleepTimerDuration(Duration.zero), equals('00:00'));
      expect(
        formatSleepTimerDuration(const Duration(seconds: -5)),
        equals('00:00'),
      );
      expect(
        formatSleepTimerDuration(const Duration(minutes: 65)),
        equals('65:00'),
      );
    });
  });

  group('TtsSleepTimerNotifier unit & integration tests', () {
    late AppDatabase db;
    late FakeAudioPlayer player;
    late _NoopSpyBridge bridge;
    late AudioPlaybackService service;
    late DateTime currentNow;
    late ProviderContainer container;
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
      currentNow = DateTime(2026, 12, 8, 22, 0, 0);
      db = AppDatabase(NativeDatabase.memory());
      player = FakeAudioPlayer();
      bridge = _NoopSpyBridge();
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

      epubDoc = DocumentEntry(
        id: 'epub-sleep-1',
        title: 'Sleep Book',
        author: 'Author',
        filePath: '/tmp/sleep_book.epub',
        format: 'epub',
        pageCount: 2,
        addedAt: DateTime(2026),
        isCompleted: false,
        fileSizeBytes: 1024,
      );
      pdfDoc = DocumentEntry(
        id: 'pdf-sleep-1',
        title: 'Sleep PDF',
        author: 'Author',
        filePath: '/tmp/sleep_doc.pdf',
        format: 'pdf',
        pageCount: 2,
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
          documentChapterTitleProvider.overrideWith(
            (ref, arg) async => 'Chapter ${arg.chapterIndex + 1}',
          ),
          documentChapterNodesProvider.overrideWith((ref, arg) async {
            return switch (arg.chapterIndex) {
              0 => const [
                ParagraphNode([
                  TextSegment(
                    'First sentence in chapter zero. Second sentence in chapter zero.',
                  ),
                ]),
              ],
              1 => const [
                ParagraphNode([TextSegment('Chapter one sentence.')]),
              ],
              _ => const <DocumentNode>[],
            };
          }),
          documentPageContentProvider.overrideWith((ref, arg) async {
            return PageContent(
              pageIndex: arg.pageIndex,
              plainText:
                  'Page ${arg.pageIndex + 1} first sentence. Page ${arg.pageIndex + 1} second sentence.',
              words: const [],
            );
          }),
        ],
      );
    });

    tearDown(() async {
      container.dispose();
      await db.close();
    });

    test(
      'fixed-duration presets, +5 min extension, pause/resume countdown, and cancel on stop',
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

        // Set 15-minute timer
        timerNotifier.setFixedDuration(
          const Duration(minutes: 15),
          documentId: epubDoc.id,
        );
        var timerState = container.read(ttsSleepTimerProvider);
        expect(timerState.mode, equals(TtsSleepTimerMode.fixedDuration));
        expect(
          timerState.remainingAt(currentNow),
          equals(const Duration(minutes: 15)),
        );

        // Advance clock by 5 minutes
        currentNow = currentNow.add(const Duration(minutes: 5));
        timerNotifier.syncWithClock();
        expect(
          container.read(ttsSleepTimerProvider).remainingAt(currentNow),
          equals(const Duration(minutes: 10)),
        );

        // Extend by +5 min -> 15:00 remaining
        timerNotifier.extendBy(const Duration(minutes: 5));
        expect(
          container.read(ttsSleepTimerProvider).remainingAt(currentNow),
          equals(const Duration(minutes: 15)),
        );

        // Manual pause freezes countdown
        container.read(ttsStateProvider.notifier).pause();
        await waitUntil(() => service.currentState.isPaused);
        timerState = container.read(ttsSleepTimerProvider);
        expect(timerState.targetEndTime, isNull);
        expect(timerState.pausedRemaining, equals(const Duration(minutes: 15)));

        // Advance clock by 20 minutes while paused -> does not expire
        currentNow = currentNow.add(const Duration(minutes: 20));
        timerNotifier.syncWithClock();
        expect(
          container.read(ttsSleepTimerProvider).pausedRemaining,
          equals(const Duration(minutes: 15)),
        );

        // Extend while paused -> 20:00
        timerNotifier.extendBy(const Duration(minutes: 5));
        expect(
          container.read(ttsSleepTimerProvider).pausedRemaining,
          equals(const Duration(minutes: 20)),
        );

        // Resume playback -> countdown resumes from 20:00
        container.read(ttsStateProvider.notifier).play();
        await waitUntil(() => service.currentState.isPlaying);
        timerState = container.read(ttsSleepTimerProvider);
        expect(timerState.targetEndTime, isNotNull);
        expect(
          timerState.remainingAt(currentNow),
          equals(const Duration(minutes: 20)),
        );

        // Explicit stop cancels active timer
        await sessionNotifier.stopSession();
        expect(
          container.read(ttsSleepTimerProvider).mode,
          equals(TtsSleepTimerMode.off),
        );
      },
    );

    test(
      'cancelOnReaderExit preserves timer when background TTS continues, cancels when stopped',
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
          const Duration(minutes: 30),
          documentId: epubDoc.id,
        );

        // Navigating back while TTS keeps playing in background must keep timer alive
        timerNotifier.cancelOnReaderExit(epubDoc.id);
        expect(container.read(ttsSleepTimerProvider).isActive, isTrue);

        // Once stopped, reader exit cancels any remaining armed timer
        await sessionNotifier.stopSession();
        timerNotifier.setFixedDuration(
          const Duration(minutes: 30),
          documentId: epubDoc.id,
        );
        timerNotifier.cancelOnReaderExit(epubDoc.id);
        expect(container.read(ttsSleepTimerProvider).isActive, isFalse);
      },
    );

    test(
      'graceful stop finishes active sentence, pauses at next sentence, saves progress, and resumes cleanly',
      () async {
        final sessionNotifier = container.read(ttsSessionProvider.notifier);
        final timerNotifier = container.read(ttsSleepTimerProvider.notifier);

        await sessionNotifier.startSession(
          document: epubDoc,
          chapterIndex: 0,
          totalChapters: 2,
        );
        await waitUntil(
          () =>
              service.currentState.isPlaying &&
              player.isPlaying &&
              service.currentState.currentSentenceIndex == 0,
        );

        timerNotifier.setFixedDuration(
          const Duration(minutes: 15),
          documentId: epubDoc.id,
        );

        // Fast-forward past deadline while sentence 0 is still speaking
        currentNow = currentNow.add(const Duration(minutes: 15));
        timerNotifier.syncWithClock();

        expect(
          container.read(ttsSleepTimerProvider).isAwaitingSentenceEnd,
          isTrue,
        );
        // Must NOT cut off mid-sentence
        expect(player.isPlaying, isTrue);
        expect(service.currentState.isPlaying, isTrue);

        // Extending by +5 min while awaiting sentence end cancels pending pause
        timerNotifier.extendBy(const Duration(minutes: 5));
        expect(
          container.read(ttsSleepTimerProvider).isAwaitingSentenceEnd,
          isFalse,
        );
        expect(
          container.read(ttsSleepTimerProvider).remainingAt(currentNow),
          equals(const Duration(minutes: 5)),
        );

        // Expire again
        currentNow = currentNow.add(const Duration(minutes: 5));
        timerNotifier.syncWithClock();
        expect(
          container.read(ttsSleepTimerProvider).isAwaitingSentenceEnd,
          isTrue,
        );

        // Finish active sentence 0
        player.triggerComplete();
        await waitUntil(() => service.currentState.isPaused);

        // Paused cleanly at sentence 1, timer reset to Off, audio focus released
        expect(service.currentState.currentSentenceIndex, equals(1));
        expect(
          container.read(ttsSleepTimerProvider).mode,
          equals(TtsSleepTimerMode.off),
        );
        expect(bridge.releaseCount, greaterThan(0));

        // Verify persisted progress points to chapter 0, sentence 1
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final saved = await db.getProgressForDocument(epubDoc.id);
        expect(saved, isNotNull);
        expect(saved!.lastReadPageIndex, equals(0));
        expect(saved.lastReadSentenceIndex, equals(1));

        // Resuming playback plays sentence 1 cleanly (not stale player.resume())
        final playCountBeforeResume = player.playCount;
        container.read(ttsStateProvider.notifier).play();
        await waitUntil(
          () =>
              service.currentState.isPlaying &&
              player.playCount > playCountBeforeResume,
        );
        expect(service.currentState.currentSentenceIndex, equals(1));
      },
    );

    test(
      'transient stopped during chapter transition does not cancel active timer',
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
          const Duration(minutes: 30),
          documentId: epubDoc.id,
        );

        // Complete sentence 0 and sentence 1 in Chapter 0 -> advances to Chapter 1
        player.triggerComplete();
        await waitUntil(
          () => service.currentState.currentSentenceIndex == 1 && player.isPlaying,
        );
        player.triggerComplete();

        await waitUntil(
          () =>
              container.read(ttsSessionProvider).activeChapterIndex == 1 &&
              service.currentState.isPlaying,
        );

        // Timer remains active across chapter boundary
        expect(
          container.read(ttsSleepTimerProvider).mode,
          equals(TtsSleepTimerMode.fixedDuration),
        );
      },
    );

    test(
      'End of Chapter stops cleanly before next chapter and persists next chapter index',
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

        timerNotifier.setEndOfUnit(documentId: epubDoc.id);

        // Finish sentence 0 and sentence 1 (end of Chapter 0)
        player.triggerComplete();
        await waitUntil(
          () => service.currentState.currentSentenceIndex == 1 && player.isPlaying,
        );
        player.triggerComplete();

        await waitUntil(() => service.currentState.isStopped);

        expect(container.read(ttsSessionProvider).isActive, isFalse);
        expect(
          container.read(ttsSleepTimerProvider).mode,
          equals(TtsSleepTimerMode.off),
        );

        await Future<void>.delayed(const Duration(milliseconds: 30));
        final saved = await db.getProgressForDocument(epubDoc.id);
        expect(saved, isNotNull);
        expect(saved!.lastReadPageIndex, equals(1));
        expect(saved.lastReadSentenceIndex, equals(0));
      },
    );

    test(
      'End of Current Page on fixed-layout PDF stops cleanly before next page and saves progress',
      () async {
        final sessionNotifier = container.read(ttsSessionProvider.notifier);
        final timerNotifier = container.read(ttsSleepTimerProvider.notifier);

        await sessionNotifier.startSession(
          document: pdfDoc,
          chapterIndex: 0,
          totalChapters: 2,
        );
        await waitUntil(
          () => service.currentState.isPlaying && player.isPlaying,
        );

        timerNotifier.setEndOfUnit(documentId: pdfDoc.id);

        player.triggerComplete();
        await waitUntil(
          () => service.currentState.currentSentenceIndex == 1 && player.isPlaying,
        );
        player.triggerComplete();

        await waitUntil(() => service.currentState.isStopped);

        expect(container.read(ttsSessionProvider).isActive, isFalse);
        expect(
          container.read(ttsSleepTimerProvider).mode,
          equals(TtsSleepTimerMode.off),
        );

        await Future<void>.delayed(const Duration(milliseconds: 30));
        final saved = await db.getProgressForDocument(pdfDoc.id);
        expect(saved, isNotNull);
        expect(saved!.lastReadPageIndex, equals(1));
        expect(saved.lastReadSentenceIndex, equals(0));
      },
    );
  });
}
