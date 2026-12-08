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
  });
}
