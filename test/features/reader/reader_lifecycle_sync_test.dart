import 'dart:async';
import 'dart:isolate';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/database/database_provider.dart';
import 'package:kawi/core/theme/reader_theme.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';
import 'package:kawi/features/reader/models/document_models.dart';
import 'package:kawi/features/reader/providers/document_content_provider.dart';
import 'package:kawi/features/reader/screens/reader_screen.dart';
import 'package:kawi/features/reader/widgets/tts_control_bar.dart';
import 'package:kawi/features/tts/models/tts_models.dart';
import 'package:kawi/features/tts/providers/tts_provider.dart';
import 'package:kawi/features/tts/providers/tts_session_provider.dart';
import 'package:kawi/features/tts/services/audio_playback_service.dart';
import 'package:kawi/features/tts/services/media_session_bridge.dart';
import 'package:kawi/features/tts/services/tts_engine_bridge.dart';
import 'package:kawi/features/tts/services/tts_isolate_worker.dart';
import 'package:kawi/main.dart';

import '../tts/audio_playback_service_test.dart';

void _mockWorkerEntryPoint(SendPort mainSendPort) {
  TtsIsolateWorker.entryPointWithBridge(MockTtsEngineBridge.new)(mainSendPort);
}

class _ClickSpyBridge extends NoopMediaSessionBridge {
  final StreamController<void> _clicks = StreamController<void>.broadcast();

  @override
  Stream<void> get onNotificationClicked => _clicks.stream;

  void emitNotificationClick() => _clicks.add(null);

  @override
  Future<void> dispose() async {
    await _clicks.close();
    await super.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ReaderScreen lifecycle sync & notification deep-linking', () {
    late AppDatabase db;
    late FakeAudioPlayer player;
    late _ClickSpyBridge bridge;
    late AudioPlaybackService service;
    late DocumentEntry doc;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory());
      player = FakeAudioPlayer();
      bridge = _ClickSpyBridge();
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

      doc = DocumentEntry(
        id: 'lifecycle-doc',
        title: 'Test Book',
        author: 'Author',
        filePath: '/tmp/nonexistent_lifecycle_book.epub',
        format: 'epub',
        pageCount: 2,
        addedAt: DateTime(2026),
        isCompleted: false,
        fileSizeBytes: 512,
      );
      await db.insertOrUpdateDocument(doc.toCompanion(true));
    });

    tearDown(() async {
      service.dispose();
      await db.close().timeout(const Duration(seconds: 2), onTimeout: () {});
    });

    testWidgets(
      'flushes DB progress on paused lifecycle and syncs chapter/TtsControlBar on resumed',
      (tester) async {
        late WidgetRef capturedRef;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              ttsServiceProvider.overrideWithValue(service),
              documentTocProvider.overrideWith((ref, _) async => const []),
              documentChapterTitleProvider.overrideWith(
                (ref, arg) async => 'Chapter ${arg.chapterIndex + 1}',
              ),
              documentChapterNodesProvider.overrideWith((ref, arg) async {
                return [
                  ParagraphNode([
                    TextSegment('Chapter ${arg.chapterIndex} sample text.'),
                  ]),
                ];
              }),
            ],
            child: ReaderTheme(
              data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
              child: MaterialApp(
                home: Consumer(
                  builder: (context, ref, child) {
                    capturedRef = ref;
                    return ReaderScreen(document: doc);
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Start TTS on chapter 0
        await tester.runAsync(() async {
          await capturedRef
              .read(ttsSessionProvider.notifier)
              .startSession(document: doc, chapterIndex: 0, totalChapters: 2);
          for (var i = 0; i < 40; i++) {
            if (service.currentState.isPlaying && player.isPlaying) break;
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        });
        await tester.pump();

        // Simulate backgrounding (paused) -> progress flushed to DB
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump(const Duration(milliseconds: 50));

        final flushed = await tester.runAsync(
          () => db.getProgressForDocument(doc.id),
        );
        expect(flushed, isNotNull);

        // Simulate chapter completion while screen is off
        player.triggerComplete();
        await tester.pump();
        await tester.runAsync(() async {
          for (var i = 0; i < 40; i++) {
            if (capturedRef.read(ttsSessionProvider).activeChapterIndex == 1 &&
                service.currentState.isPlaying) {
              break;
            }
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        });
        await tester.pump();

        expect(
          capturedRef.read(ttsSessionProvider).activeChapterIndex,
          equals(1),
        );

        // Return to foreground -> TtsControlBar visible and chapter synced
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.byType(TtsControlBar), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 4));
      },
    );

    testWidgets(
      'notification tap pushes ReaderScreen when active session exists and reader is closed',
      (tester) async {
        late WidgetRef capturedRef;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              ttsServiceProvider.overrideWithValue(service),
              documentTocProvider.overrideWith((ref, _) async => const []),
              documentChapterTitleProvider.overrideWith(
                (ref, arg) async => 'Chapter ${arg.chapterIndex + 1}',
              ),
              documentChapterNodesProvider.overrideWith((ref, arg) async {
                return const [
                  ParagraphNode([TextSegment('Background reading sentence.')]),
                ];
              }),
            ],
            child: Consumer(
              builder: (context, ref, _) {
                capturedRef = ref;
                return const KawiApp();
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(ReaderScreen), findsNothing);

        // Start session without ReaderScreen mounted
        await tester.runAsync(() async {
          await capturedRef
              .read(ttsSessionProvider.notifier)
              .startSession(document: doc, chapterIndex: 0, totalChapters: 2);
          for (var i = 0; i < 40; i++) {
            if (service.currentState.isPlaying && player.isPlaying) break;
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        });
        await tester.pump();

        // Simulate tapping the Android media notification
        bridge.emitNotificationClick();
        await tester.pump(Duration.zero);
        await tester.pump(const Duration(milliseconds: 400));

        expect(find.byType(ReaderScreen), findsOneWidget);
        expect(find.byType(TtsControlBar), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 4));
      },
    );
  });
}
