import 'dart:async';
import 'dart:isolate';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/database/database_provider.dart';
import 'package:kawi/features/reader/models/document_models.dart';
import 'package:kawi/features/reader/providers/document_content_provider.dart';
import 'package:kawi/features/tts/models/tts_models.dart';
import 'package:kawi/features/tts/providers/tts_provider.dart';
import 'package:kawi/features/tts/providers/tts_session_provider.dart';
import 'package:kawi/features/tts/services/audio_playback_service.dart';
import 'package:kawi/features/tts/services/media_session_bridge.dart';
import 'package:kawi/features/tts/services/tts_engine_bridge.dart';
import 'package:kawi/features/tts/services/tts_isolate_worker.dart';

import 'audio_playback_service_test.dart';

void _mockWorkerEntryPoint(SendPort mainSendPort) {
  TtsIsolateWorker.entryPointWithBridge(MockTtsEngineBridge.new)(mainSendPort);
}

class _MetadataSpyBridge implements MediaSessionBridge {
  MediaSessionCallbacks? callbacks;
  final List<
    ({String id, String title, String album, String? artist, Uri? artUri})
  >
  metadataUpdates = [];
  final StreamController<void> _clicks = StreamController<void>.broadcast();

  @override
  Future<void> initialize() async {}

  @override
  void bindCallbacks(MediaSessionCallbacks callbacks) {
    this.callbacks = callbacks;
  }

  @override
  Future<void> prepareForPlayback() async {}

  @override
  Future<void> releaseAudioSession() async {}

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
  }) {}

  @override
  Stream<void> get onNotificationClicked => _clicks.stream;

  @override
  void clearTransientInterruption() {}

  @override
  Future<void> dispose() async {
    await _clicks.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('TtsSessionNotifier headless coordination', () {
    late AppDatabase db;
    late FakeAudioPlayer player;
    late _MetadataSpyBridge bridge;
    late AudioPlaybackService service;
    late ProviderContainer container;
    late DocumentEntry testDoc;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory());
      player = FakeAudioPlayer();
      bridge = _MetadataSpyBridge();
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

      testDoc = DocumentEntry(
        id: 'doc-1',
        title: 'War and Peace',
        author: 'Leo Tolstoy',
        filePath: '/tmp/test_book.epub',
        format: 'epub',
        pageCount: 3,
        addedAt: DateTime(2026),
        isCompleted: false,
        fileSizeBytes: 1024,
      );
      await db.insertOrUpdateDocument(testDoc.toCompanion(true));

      container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          ttsServiceProvider.overrideWithValue(service),
          documentChapterTitleProvider.overrideWith((ref, arg) async {
            return 'Chapter ${arg.chapterIndex + 1}';
          }),
          documentChapterNodesProvider.overrideWith((ref, arg) async {
            return switch (arg.chapterIndex) {
              0 => const [
                ParagraphNode([TextSegment('Chapter zero sentence.')]),
              ],
              1 => const <DocumentNode>[], // Empty/image-only chapter to skip
              2 => const [
                ParagraphNode([TextSegment('Chapter two sentence.')]),
              ],
              _ => const <DocumentNode>[],
            };
          }),
        ],
      );
    });

    tearDown(() async {
      service.dispose();
      container.dispose();
      await db.close();
    });

    test(
      'advances headlessly across chapters on completion, skips empty chapter, and persists DB progress',
      () async {
        final sessionNotifier = container.read(ttsSessionProvider.notifier);

        final started = await sessionNotifier.startSession(
          document: testDoc,
          chapterIndex: 0,
          totalChapters: 3,
        );
        expect(started, isTrue);

        // Wait for Chapter 0 playback to start
        for (var i = 0; i < 40; i++) {
          if (service.currentState.isPlaying && player.isPlaying) break;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(service.currentState.isPlaying, isTrue);
        expect(
          container.read(ttsSessionProvider).activeChapterIndex,
          equals(0),
        );
        expect(bridge.metadataUpdates.last.title, equals('War and Peace'));
        expect(
          bridge.metadataUpdates.last.artist,
          equals('Chapter 1 · Leo Tolstoy'),
        );
        expect(bridge.metadataUpdates.last.album, equals('Chapter 1'));

        // Complete Chapter 0 without any UI frame tick
        player.triggerComplete();

        // Expect headless coordinator to skip empty Chapter 1 and start Chapter 2
        for (var i = 0; i < 50; i++) {
          if (container.read(ttsSessionProvider).activeChapterIndex == 2 &&
              service.currentState.isPlaying) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }

        expect(
          container.read(ttsSessionProvider).activeChapterIndex,
          equals(2),
        );
        expect(bridge.metadataUpdates.last.title, equals('War and Peace'));
        expect(
          bridge.metadataUpdates.last.artist,
          equals('Chapter 3 · Leo Tolstoy'),
        );
        expect(bridge.metadataUpdates.last.album, equals('Chapter 3'));

        // Verify Drift ReadingProgresses persisted chapter 2
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final saved = await db.getProgressForDocument(testDoc.id);
        expect(saved, isNotNull);
        expect(saved!.lastReadPageIndex, equals(2));
        expect(saved.currentChapter, equals('Chapter 3'));
      },
    );

    test(
      'notification Next at final sentence of chapter advances to next chapter',
      () async {
        final sessionNotifier = container.read(ttsSessionProvider.notifier);

        await sessionNotifier.startSession(
          document: testDoc,
          chapterIndex: 0,
          totalChapters: 3,
        );
        for (var i = 0; i < 30; i++) {
          if (service.currentState.isPlaying) break;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }

        // Chapter 0 only has 1 sentence (index 0 of 1), so Next crosses to Chapter 2
        bridge.callbacks!.onNext();

        for (var i = 0; i < 50; i++) {
          if (container.read(ttsSessionProvider).activeChapterIndex == 2 &&
              service.currentState.isPlaying) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(
          container.read(ttsSessionProvider).activeChapterIndex,
          equals(2),
        );
      },
    );

    test(
      'preserves starting sentence index and anchor across async chapter-title resolution',
      () async {
        final titleCompleter = Completer<String?>();
        final customContainer = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            ttsServiceProvider.overrideWithValue(service),
            documentChapterTitleProvider.overrideWith(
              (ref, arg) => titleCompleter.future,
            ),
            documentChapterNodesProvider.overrideWith((ref, arg) async {
              return const [
                ParagraphNode([TextSegment('Zero sentence.')]),
                ParagraphNode([
                  TextSegment('First sentence. Second sentence.'),
                ]),
              ];
            }),
          ],
        );
        addTearDown(customContainer.dispose);

        final sessionNotifier = customContainer.read(
          ttsSessionProvider.notifier,
        );
        await sessionNotifier.startSession(
          document: testDoc,
          chapterIndex: 0,
          totalChapters: 3,
          fromSentence: 'Second sentence.',
        );
        for (var i = 0; i < 40; i++) {
          if (service.currentState.isPlaying &&
              service.currentState.currentSentenceIndex == 2) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }

        // Complete async title resolution AFTER playback started at sentence 2
        titleCompleter.complete('Resolved Opening');
        await Future<void>.delayed(const Duration(milliseconds: 80));

        final saved = await db.getProgressForDocument(testDoc.id);
        expect(saved, isNotNull);
        expect(saved!.currentChapter, equals('Resolved Opening'));
        expect(saved.lastReadSentenceIndex, equals(2));
        expect(saved.anchorParagraphIndex, equals(1));
        expect(saved.anchorCharOffset, greaterThan(0));
      },
    );

    test(
      'throttled mid-chapter persistence updates DB by sentence step and flushes immediately on pause',
      () async {
        final manySentenceContainer = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            ttsServiceProvider.overrideWithValue(service),
            documentChapterTitleProvider.overrideWith(
              (ref, arg) async => 'Long Chapter',
            ),
            documentChapterNodesProvider.overrideWith((ref, arg) async {
              return const [
                ParagraphNode([
                  TextSegment(
                    'S0 sentence. S1 sentence. S2 sentence. S3 sentence. '
                    'S4 sentence. S5 sentence. S6 sentence. S7 sentence.',
                  ),
                ]),
              ];
            }),
          ],
        );
        addTearDown(manySentenceContainer.dispose);

        final sessionNotifier = manySentenceContainer.read(
          ttsSessionProvider.notifier,
        );
        await sessionNotifier.startSession(
          document: testDoc,
          chapterIndex: 0,
          totalChapters: 1,
        );
        for (var i = 0; i < 40; i++) {
          if (service.currentState.isPlaying &&
              player.isPlaying &&
              manySentenceContainer.read(ttsSessionProvider).activeChapterTitle ==
                  'Long Chapter') {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }

        // Wait briefly for initial async DB write from _resolveAndSyncMetadata to settle
        await Future<void>.delayed(const Duration(milliseconds: 30));

        // Advance through sentences 0 -> 5 so midChapterPersistSentenceStep triggers
        for (var step = 0; step < 5; step++) {
          player.triggerComplete();
          for (var i = 0; i < 40; i++) {
            if (service.currentState.currentSentenceIndex >= step + 1 &&
                player.isPlaying) {
              break;
            }
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));

        final midSaved = await db.getProgressForDocument(testDoc.id);
        expect(midSaved, isNotNull);
        expect(midSaved!.lastReadSentenceIndex, equals(5));

        // Advance 1 more sentence (6) and pause -> flushes immediately despite throttle
        player.triggerComplete();
        for (var i = 0; i < 40; i++) {
          if (service.currentState.currentSentenceIndex == 6 &&
              player.isPlaying) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        service.pause();
        await Future<void>.delayed(const Duration(milliseconds: 50));

        final pausedSaved = await db.getProgressForDocument(testDoc.id);
        expect(pausedSaved, isNotNull);
        expect(pausedSaved!.lastReadSentenceIndex, equals(6));
      },
    );
  });
}
