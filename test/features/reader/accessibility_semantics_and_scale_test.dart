import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/database/database_provider.dart';
import 'package:kawi/core/theme/reader_theme.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';
import 'package:kawi/features/library/providers/library_provider.dart';
import 'package:kawi/features/library/screens/library_screen.dart';
import 'package:kawi/features/library/widgets/book_card.dart';
import 'package:kawi/features/reader/models/document_models.dart';
import 'package:kawi/features/reader/models/reader_settings.dart';
import 'package:kawi/features/reader/providers/document_content_provider.dart';
import 'package:kawi/features/reader/providers/reader_settings_provider.dart';
import 'package:kawi/features/reader/screens/reader_screen.dart';
import 'package:kawi/features/reader/widgets/reader_canvas.dart';
import 'package:kawi/features/reader/widgets/tts_control_bar.dart';
import 'package:kawi/features/tts/models/tts_models.dart';
import 'package:kawi/features/tts/providers/tts_provider.dart';
import 'package:kawi/features/tts/providers/tts_session_provider.dart';
import 'package:kawi/features/tts/providers/voice_manager_provider.dart';
import 'package:kawi/shared/widgets/settings_modal.dart';

class _FixedSettingsNotifier extends ReaderSettingsNotifier {
  _FixedSettingsNotifier(this._initial);
  final ReaderSettings _initial;

  @override
  ReaderSettings build() => _initial;
}

class _FixedTtsStateNotifier extends TtsStateNotifier {
  _FixedTtsStateNotifier(this._initial);
  final TtsState _initial;

  @override
  TtsState build() => _initial;
}

class _FixedTtsSessionNotifier extends TtsSessionNotifier {
  _FixedTtsSessionNotifier(this._initial);
  final TtsSessionState _initial;

  @override
  TtsSessionState build() => _initial;
}

class _MockVoiceNotifier extends VoiceManagerNotifier {
  @override
  VoiceManagerState build() {
    const voice = TtsVoiceModel(
      id: 'mock-voice',
      name: 'Test Voice',
      engineType: TtsEngineType.kokoro,
      isInstalled: true,
    );
    return const VoiceManagerState(voices: [voice], activeVoice: voice);
  }
}

DocumentEntry _doc(String id, String title) => DocumentEntry(
  id: id,
  filePath: '/test/$id.epub',
  title: title,
  author: 'Test Author',
  format: 'epub',
  pageCount: 2,
  addedAt: DateTime(2026),
  isCompleted: false,
  fileSizeBytes: 2048,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
  });

  tearDown(() async {
    await db.close();
  });

  group('Reading Focus Mode Document & Chapter Scoping', () {
    testWidgets(
      'does NOT dim non-active chapter when Reading Focus Mode is enabled',
      (tester) async {
        final activeDoc = _doc('doc-active', 'Active Book');
        final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
        final pageController = PageController();
        addTearDown(pageController.dispose);

        const textCh1 = 'Reading chapter one while audio plays elsewhere.';
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              readerSettingsProvider.overrideWith(
                () => _FixedSettingsNotifier(
                  const ReaderSettings(
                    readingFocusMode: true,
                    mode: ReadingMode.paginated,
                  ),
                ),
              ),
              ttsStateProvider.overrideWith(
                () => _FixedTtsStateNotifier(
                  const TtsState(
                    playbackState: TtsPlaybackState.playing,
                    currentSentenceText: 'Sentence in chapter two.',
                    currentSentenceIndex: 0,
                    totalSentences: 3,
                  ),
                ),
              ),
              ttsSessionProvider.overrideWith(
                () => _FixedTtsSessionNotifier(
                  TtsSessionState(
                    activeDocument: activeDoc,
                    activeChapterIndex: 1, // TTS is on chapter index 1
                    totalChapters: 2,
                  ),
                ),
              ),
              documentChapterNodesProvider.overrideWith(
                (ref, params) async => const [
                  ParagraphNode([TextSegment(textCh1)]),
                ],
              ),
            ],
            child: ReaderTheme(
              data: theme,
              child: MaterialApp(
                home: Scaffold(
                  body: ReaderCanvas(
                    documentId: activeDoc.id,
                    filePath: activeDoc.filePath,
                    pageCount: 2,
                    settings: const ReaderSettings(
                      readingFocusMode: true,
                      mode: ReadingMode.paginated,
                    ),
                    initialPageIndex: 0,
                    initialChapterIndex: 0, // User is browsing chapter index 0
                    chapterIndex: 0,
                    pageIndexInChapter: 0,
                    initialScrollOffset: 0.0,
                    pageController: pageController,
                    epubChunks: const [
                      PageChunk(
                        pageIndexInChapter: 0,
                        chapterIndex: 0,
                        startParagraphIndex: 0,
                        startCharOffset: 0,
                        endParagraphIndex: 0,
                        endCharOffset: textCh1.length,
                        nodes: [ParagraphNode([TextSegment(textCh1)])],
                      ),
                    ],
                    isReflowable: true,
                    onPageChanged: (_, _) {},
                    onToggleChrome: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final selectable = tester.widget<SelectableText>(
          find.byType(SelectableText),
        );
        final rootColor = selectable.textSpan?.style?.color;
        expect(rootColor?.a, equals(1.0));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 10));
      },
    );

    testWidgets(
      'dims non-active paragraphs in the active TTS document and chapter',
      (tester) async {
        final activeDoc = _doc('doc-active-2', 'Active Book');
        final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
        final pageController = PageController();
        addTearDown(pageController.dispose);

        const textCh0 = 'Sibling paragraph in the same active chapter.';
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              readerSettingsProvider.overrideWith(
                () => _FixedSettingsNotifier(
                  const ReaderSettings(
                    readingFocusMode: true,
                    mode: ReadingMode.paginated,
                  ),
                ),
              ),
              ttsStateProvider.overrideWith(
                () => _FixedTtsStateNotifier(
                  const TtsState(
                    playbackState: TtsPlaybackState.playing,
                    currentSentenceText: 'Different spoken sentence.',
                    currentSentenceIndex: 0,
                    totalSentences: 3,
                  ),
                ),
              ),
              ttsSessionProvider.overrideWith(
                () => _FixedTtsSessionNotifier(
                  TtsSessionState(
                    activeDocument: activeDoc,
                    activeChapterIndex: 0, // Matches rendered chapter 0
                    totalChapters: 2,
                  ),
                ),
              ),
              documentChapterNodesProvider.overrideWith(
                (ref, params) async => const [
                  ParagraphNode([TextSegment(textCh0)]),
                ],
              ),
            ],
            child: ReaderTheme(
              data: theme,
              child: MaterialApp(
                home: Scaffold(
                  body: ReaderCanvas(
                    documentId: activeDoc.id,
                    filePath: activeDoc.filePath,
                    pageCount: 2,
                    settings: const ReaderSettings(
                      readingFocusMode: true,
                      mode: ReadingMode.paginated,
                    ),
                    initialPageIndex: 0,
                    initialChapterIndex: 0,
                    chapterIndex: 0,
                    pageIndexInChapter: 0,
                    initialScrollOffset: 0.0,
                    pageController: pageController,
                    epubChunks: const [
                      PageChunk(
                        pageIndexInChapter: 0,
                        chapterIndex: 0,
                        startParagraphIndex: 0,
                        startCharOffset: 0,
                        endParagraphIndex: 0,
                        endCharOffset: textCh0.length,
                        nodes: [ParagraphNode([TextSegment(textCh0)])],
                      ),
                    ],
                    isReflowable: true,
                    onPageChanged: (_, _) {},
                    onToggleChrome: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final selectable = tester.widget<SelectableText>(
          find.byType(SelectableText),
        );
        final rootColor = selectable.textSpan?.style?.color;
        expect(rootColor?.a, lessThan(0.5));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 10));
      },
    );
  });

  group('Semantics Audit', () {
    testWidgets('TtsControlBar exposes descriptive audio control semantics', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      try {
        final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              voiceManagerProvider.overrideWith(_MockVoiceNotifier.new),
              ttsStateProvider.overrideWith(
                () => _FixedTtsStateNotifier(
                  const TtsState(
                    playbackState: TtsPlaybackState.paused,
                    currentSentenceIndex: 1,
                    totalSentences: 5,
                    speechRate: 1.0,
                  ),
                ),
              ),
            ],
            child: ReaderTheme(
              data: theme,
              child: MaterialApp(
                home: Scaffold(
                  body: Center(child: TtsControlBar(onClose: () {})),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.bySemanticsLabel('Play audio'), findsOneWidget);
        expect(find.bySemanticsLabel('Previous sentence'), findsOneWidget);
        expect(find.bySemanticsLabel('Next sentence'), findsOneWidget);
        expect(find.bySemanticsLabel('Stop audio'), findsOneWidget);
        expect(find.bySemanticsLabel('Close audio controls'), findsOneWidget);
      } finally {
        handle.dispose();
      }
    });

    testWidgets('ReaderScreen top bar and mobile bottom bar expose semantics', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      try {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              documentTocProvider.overrideWith((ref, path) async => const []),
              documentChapterNodesProvider.overrideWith(
                (ref, params) async => const [
                  ParagraphNode([TextSegment('Sample text.')]),
                ],
              ),
              epubChapterCountProvider.overrideWith((ref, path) async => 1),
              epubChapterWeightsProvider.overrideWith(
                (ref, path) async => [100],
              ),
              documentChapterTitleProvider.overrideWith(
                (ref, params) async => 'Chapter 1',
              ),
            ],
            child: ReaderTheme(
              data: theme,
              child: MaterialApp(
                home: ReaderScreen(document: _doc('sem-doc', 'Semantics Book')),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.bySemanticsLabel('Back to library'), findsOneWidget);
        expect(find.bySemanticsLabel('Table of contents'), findsOneWidget);
        expect(find.bySemanticsLabel('Search in book'), findsOneWidget);
        expect(find.bySemanticsLabel('Bookmark'), findsOneWidget);
        expect(find.bySemanticsLabel('Read aloud'), findsOneWidget);
        expect(find.bySemanticsLabel('Reading settings'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 10));
      } finally {
        handle.dispose();
      }
    });

    testWidgets('BookCard exposes combined summary semantics label', (
      tester,
    ) async {
      final handle = tester.ensureSemantics();
      try {
        final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
        final doc = _doc('card-1', 'Dune');
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              documentProgressProvider(doc.id).overrideWith(
                (ref) => Stream.value(null),
              ),
            ],
            child: ReaderTheme(
              data: theme,
              child: MaterialApp(
                home: Scaffold(
                  body: SizedBox(
                    width: 180,
                    height: 360,
                    child: BookCard(document: doc),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.bySemanticsLabel('Dune, by Test Author, 2 pages, EPUB'),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 10));
      } finally {
        handle.dispose();
      }
    });
  });

  group('High System Text Scale (1.8x) Overflow Tests', () {
    testWidgets('TtsControlBar does not overflow at 1.8x text scale', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            voiceManagerProvider.overrideWith(_MockVoiceNotifier.new),
            ttsStateProvider.overrideWith(
              () => _FixedTtsStateNotifier(
                const TtsState(
                  playbackState: TtsPlaybackState.paused,
                  currentSentenceIndex: 12,
                  totalSentences: 120,
                  speechRate: 1.25,
                ),
              ),
            ),
          ],
          child: MediaQuery(
            data: const MediaQueryData(
              size: Size(360, 800),
              textScaler: TextScaler.linear(1.8),
            ),
            child: ReaderTheme(
              data: theme,
              child: MaterialApp(
                home: Scaffold(
                  body: Center(child: TtsControlBar(onClose: () {})),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'SettingsModal does not overflow across tabs at 1.8x text scale',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              voiceManagerProvider.overrideWith(_MockVoiceNotifier.new),
            ],
            child: MediaQuery(
              data: const MediaQueryData(
                size: Size(390, 844),
                textScaler: TextScaler.linear(1.8),
              ),
              child: ReaderTheme(
                data: theme,
                child: const MaterialApp(
                  home: Scaffold(body: SettingsModal()),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        for (final tabLabel in ['Audio', 'Data', 'About']) {
          await tester.tap(find.text(tabLabel));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 10));
      },
    );

    testWidgets('LibraryScreen grid does not overflow at 1.8x text scale', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final docs = [
        _doc('lib-1', 'A Very Long Accessible Book Title for Testing Scaling'),
        _doc('lib-2', 'Second Accessible Book'),
      ];
      final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            documentsStreamProvider.overrideWith((ref) => Stream.value(docs)),
            documentProgressProvider.overrideWith(
              (ref, id) => Stream.value(null),
            ),
          ],
          child: MediaQuery(
            data: const MediaQueryData(
              size: Size(390, 844),
              textScaler: TextScaler.linear(1.8),
            ),
            child: ReaderTheme(
              data: theme,
              child: const MaterialApp(home: Scaffold(body: LibraryScreen())),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 10));
    });
  });
}
