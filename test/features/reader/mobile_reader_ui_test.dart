import 'package:drift/native.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/database/database_provider.dart';
import 'package:kawi/core/theme/reader_theme.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';
import 'package:kawi/features/reader/models/document_models.dart';
import 'package:kawi/features/reader/models/reader_settings.dart';
import 'package:kawi/features/reader/providers/document_content_provider.dart';
import 'package:kawi/features/reader/screens/reader_screen.dart';
import 'package:kawi/features/reader/services/document_extractor.dart';
import 'package:kawi/features/reader/widgets/reader_canvas.dart';
import 'package:kawi/features/reader/widgets/tts_control_bar.dart';
import 'package:kawi/features/tts/models/tts_models.dart';
import 'package:kawi/features/tts/providers/tts_provider.dart';
import 'package:kawi/features/tts/providers/voice_manager_provider.dart';
import 'package:kawi/shared/widgets/settings_modal.dart';
import 'package:phosphoricons_flutter/phosphoricons_flutter.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

class _TestTtsNotifier extends TtsStateNotifier {
  @override
  TtsState build() => const TtsState(
    playbackState: TtsPlaybackState.playing,
    currentSentenceIndex: 99,
    totalSentences: 250,
    currentSentenceText: 'Sample sentence.',
  );
}

void main() {
  group('Mobile UI Polish', () {
    testWidgets(
      'Typeface chip picker renders all 5 fonts on a single line each at 360px width',
      (tester) async {
        tester.view.physicalSize = const Size(360, 780);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        await tester.pumpWidget(
          ProviderScope(
            child: ReaderTheme(
              data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
              child: const MaterialApp(
                home: Scaffold(body: SettingsModal()),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        for (final label in [
          'Literata',
          'Inter',
          'Atkinson',
          'Lexend',
          'OpenDyslexic',
        ]) {
          final finder = find.text(label);
          expect(finder, findsOneWidget);
          final textWidget = tester.widget<Text>(finder);
          expect(textWidget.maxLines, 1);
          expect(textWidget.softWrap, isFalse);
        }
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'EPUB Paginated mode hides arrow icons on <600px mobile, supports swipe and edge tap, and shows arrows on >=600px',
      (tester) async {
        const chunks = [
          PageChunk(
            pageIndexInChapter: 0,
            chapterIndex: 0,
            startParagraphIndex: 0,
            startCharOffset: 0,
            endParagraphIndex: 0,
            endCharOffset: 10,
            nodes: [
              ParagraphNode([TextSegment('Page zero content.')]),
            ],
          ),
          PageChunk(
            pageIndexInChapter: 1,
            chapterIndex: 0,
            startParagraphIndex: 1,
            startCharOffset: 0,
            endParagraphIndex: 1,
            endCharOffset: 10,
            nodes: [
              ParagraphNode([TextSegment('Page one content.')]),
            ],
          ),
        ];

        Widget buildCanvas() {
          return ProviderScope(
            child: ReaderTheme(
              data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
              child: MaterialApp(
                home: Scaffold(
                  body: ReaderCanvas(
                    documentId: 'mobile-doc',
                    filePath: '/tmp/mobile.epub',
                    pageCount: 1,
                    settings: const ReaderSettings(mode: ReadingMode.paginated),
                    initialPageIndex: 0,
                    initialScrollOffset: 0,
                    scrollController: ScrollController(),
                    itemScrollController: ItemScrollController(),
                    itemPositionsListener: ItemPositionsListener.create(),
                    pageController: PageController(),
                    onPageChanged: (_, _) {},
                    onToggleChrome: () {},
                    isEpub: true,
                    chapterIndex: 0,
                    pageIndexInChapter: 0,
                    epubChunks: chunks,
                  ),
                ),
              ),
            ),
          );
        }

        // Mobile (<600px): caret arrows hidden, swipe left turns to page 1
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        await tester.pumpWidget(buildCanvas());
        await tester.pumpAndSettle();

        expect(find.byIcon(PhosphorIconsLight.caretLeft), findsNothing);
        expect(find.byIcon(PhosphorIconsLight.caretRight), findsNothing);
        expect(find.textContaining('Page zero content.'), findsOneWidget);

        await tester.fling(find.byType(PageView), const Offset(-300, 0), 800);
        await tester.pumpAndSettle();
        expect(find.textContaining('Page one content.'), findsOneWidget);

        // Edge tap on left 48px zone turns back to page 0
        await tester.tapAt(const Offset(16, 400));
        await tester.pumpAndSettle();
        expect(find.textContaining('Page zero content.'), findsOneWidget);

        // Desktop (>=600px): caret arrows visible
        tester.view.physicalSize = const Size(800, 600);
        await tester.pumpWidget(buildCanvas());
        await tester.pumpAndSettle();

        expect(find.byIcon(PhosphorIconsLight.caretLeft), findsOneWidget);
        expect(find.byIcon(PhosphorIconsLight.caretRight), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      },
    );

    testWidgets(
      'TtsControlBar fits cleanly without overflow at 360px mobile width',
      (tester) async {
        tester.view.physicalSize = const Size(360, 780);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              ttsStateProvider.overrideWith(_TestTtsNotifier.new),
              hasInstalledTtsModelsProvider.overrideWithValue(true),
            ],
            child: ReaderTheme(
              data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
              child: MaterialApp(
                home: Scaffold(
                  body: Center(
                    child: TtsControlBar(onClose: () {}, onPlay: () {}),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(tester.takeException(), isNull);
        expect(find.byTooltip('Voice Settings'), findsOneWidget);
        expect(find.byTooltip('Close TTS Bar'), findsOneWidget);
        final closeBox = tester.getRect(find.byTooltip('Close TTS Bar'));
        expect(closeBox.right, lessThanOrEqualTo(360.0));
      },
    );

    testWidgets(
      'EPUB Paginated single-page chapter swipes across chapter boundaries and center text tap toggles chrome',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        var nextChapterCalls = 0;
        var prevChapterCalls = 0;
        var toggleChromeCalls = 0;

        const singlePageChunks = [
          PageChunk(
            pageIndexInChapter: 0,
            chapterIndex: 1,
            startParagraphIndex: 0,
            startCharOffset: 0,
            endParagraphIndex: 0,
            endCharOffset: 24,
            nodes: [
              ParagraphNode([
                TextSegment('Center paragraph text for tap test.'),
              ]),
            ],
          ),
        ];

        await tester.pumpWidget(
          ProviderScope(
            child: ReaderTheme(
              data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
              child: MaterialApp(
                home: Scaffold(
                  body: ReaderCanvas(
                    documentId: 'chapter-boundary-doc',
                    filePath: '/tmp/boundary.epub',
                    pageCount: 3,
                    settings: const ReaderSettings(mode: ReadingMode.paginated),
                    initialPageIndex: 1,
                    initialScrollOffset: 0,
                    scrollController: ScrollController(),
                    itemScrollController: ItemScrollController(),
                    itemPositionsListener: ItemPositionsListener.create(),
                    pageController: PageController(),
                    onPageChanged: (_, _) {},
                    onToggleChrome: () => toggleChromeCalls++,
                    isEpub: true,
                    chapterIndex: 1,
                    pageIndexInChapter: 0,
                    epubChunks: singlePageChunks,
                    onNextChapter: () => nextChapterCalls++,
                    onPreviousChapter: () => prevChapterCalls++,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Tap directly on center paragraph text -> toggles chrome
        await tester.tap(find.byType(SelectableText).first);
        await tester.pump();
        expect(toggleChromeCalls, greaterThanOrEqualTo(1));

        // Swipe left on single-page chapter -> next chapter
        await tester.fling(find.byType(PageView), const Offset(-250, 0), 800);
        await tester.pumpAndSettle();
        expect(nextChapterCalls, 1);

        // Wait past 500ms overscroll cooldown, then swipe right -> previous chapter
        await tester.pump(const Duration(milliseconds: 600));
        await tester.fling(find.byType(PageView), const Offset(250, 0), 800);
        await tester.pumpAndSettle();
        expect(prevChapterCalls, 1);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      },
    );

    group('Split Top + Bottom Reader HUD', () {
      late AppDatabase db;
      late DocumentEntry testDoc;

      setUp(() {
        db = AppDatabase(NativeDatabase.memory());
        testDoc = DocumentEntry(
          id: 'doc-hud-1',
          title: 'A Very Long Book Title That Needs Room To Breathe',
          author: 'Author',
          filePath: '/sandbox/hud_book.epub',
          format: 'epub',
          pageCount: 5,
          addedAt: DateTime(2026),
          isCompleted: false,
          fileSizeBytes: 2048,
        );
      });

      tearDown(() async {
        await db.close();
      });

      Widget buildReaderApp(ProviderContainer container) {
        final themeData = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
        return UncontrolledProviderScope(
          container: container,
          child: ReaderTheme(
            data: themeData,
            child: MaterialApp(
              home: ReaderScreen(document: testDoc),
            ),
          ),
        );
      }

      ProviderContainer createContainer() {
        return ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            documentTocProvider(testDoc.filePath).overrideWith(
              (ref) => Future.value([
                const TocEntry(title: 'Chapter One', pageIndex: 0),
              ]),
            ),
            documentPageContentProvider.overrideWith(
              (ref, arg) => Future.value(
                PageContent(
                  pageIndex: arg.pageIndex,
                  plainText: 'Sample reading content on page 1.',
                  words: const [],
                ),
              ),
            ),
          ],
        );
      }

      testWidgets(
        'Narrow viewport (< 600px) renders Split Top + Bottom HUD without overflow',
        (tester) async {
          tester.view.physicalSize = const Size(360, 800);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.resetPhysicalSize);

          final container = createContainer();
          addTearDown(container.dispose);

          await tester.pumpWidget(buildReaderApp(container));
          await tester.pump(const Duration(milliseconds: 500));

          final backTop = tester.getTopLeft(find.byTooltip('Back to Library')).dy;
          final bookmarkTop =
              tester.getTopLeft(find.byTooltip('Add Bookmark (Ctrl+D)')).dy;
          final tocTop =
              tester.getTopLeft(find.byTooltip('Table of Contents')).dy;
          final searchTop =
              tester.getTopLeft(find.byTooltip('Find in book (Ctrl+F)')).dy;
          final ttsTop = tester.getTopLeft(find.byTooltip('Read aloud')).dy;
          final settingsTop = tester.getTopLeft(find.byTooltip('Settings')).dy;

          // Top bar holds Back, Title, Bookmark; bottom bar holds TOC, Search, TTS, Settings.
          expect(backTop, lessThan(100));
          expect(bookmarkTop, lessThan(100));
          expect(tocTop, greaterThan(700));
          expect(searchTop, greaterThan(700));
          expect(ttsTop, greaterThan(700));
          expect(settingsTop, greaterThan(700));
          expect(
            find.text('A Very Long Book Title That Needs Room To Breathe'),
            findsOneWidget,
          );

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
        },
      );

      testWidgets(
        'Wide viewport (>= 600px) preserves desktop single-row header',
        (tester) async {
          tester.view.physicalSize = const Size(1024, 768);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.resetPhysicalSize);

          final container = createContainer();
          addTearDown(container.dispose);

          await tester.pumpWidget(buildReaderApp(container));
          await tester.pump(const Duration(milliseconds: 500));

          for (final tooltip in [
            'Back to Library',
            'Table of Contents',
            'Find in book (Ctrl+F)',
            'Add Bookmark (Ctrl+D)',
            'Read aloud',
            'Settings',
          ]) {
            expect(tester.getTopLeft(find.byTooltip(tooltip)).dy, lessThan(100));
          }

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
        },
      );

      testWidgets(
        'HUD toggle hides and reveals both top and bottom bars on mobile',
        (tester) async {
          tester.view.physicalSize = const Size(360, 800);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.resetPhysicalSize);

          final container = createContainer();
          addTearDown(container.dispose);

          await tester.pumpWidget(buildReaderApp(container));
          await tester.pump(const Duration(milliseconds: 500));

          final topBarFinder = find.ancestor(
            of: find.byTooltip('Back to Library'),
            matching: find.byType(AnimatedOpacity),
          );
          final bottomBarFinder = find.ancestor(
            of: find.byTooltip('Table of Contents'),
            matching: find.byType(AnimatedOpacity),
          );

          expect(tester.widget<AnimatedOpacity>(topBarFinder).opacity, 1.0);
          expect(tester.widget<AnimatedOpacity>(bottomBarFinder).opacity, 1.0);

          // Tap center of reading canvas to hide HUD.
          await tester.tapAt(const Offset(180, 400));
          await tester.pump(const Duration(milliseconds: 300));

          expect(tester.widget<AnimatedOpacity>(topBarFinder).opacity, 0.0);
          expect(tester.widget<AnimatedOpacity>(bottomBarFinder).opacity, 0.0);

          // Tap center again to reveal both bars.
          await tester.tapAt(const Offset(180, 400));
          await tester.pump(const Duration(milliseconds: 300));

          expect(tester.widget<AnimatedOpacity>(topBarFinder).opacity, 1.0);
          expect(tester.widget<AnimatedOpacity>(bottomBarFinder).opacity, 1.0);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
        },
      );
    });
  });
}
