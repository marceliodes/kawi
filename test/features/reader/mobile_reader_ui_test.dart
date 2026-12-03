import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/theme/reader_theme.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';
import 'package:kawi/features/reader/models/document_models.dart';
import 'package:kawi/features/reader/models/reader_settings.dart';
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
    speechRate: 1.0,
  );
}

void main() {
  group('Mobile UI Polish', () {
    testWidgets(
      'Typeface SegmentedButton renders Literata, Inter, and Atkinson on a single line at 360px width',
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

        for (final label in ['Literata', 'Inter', 'Atkinson']) {
          final finder = find.text(label);
          expect(finder, findsOneWidget);
          final textWidget = tester.widget<Text>(finder);
          expect(textWidget.maxLines, 1);
          expect(textWidget.softWrap, isFalse);
        }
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
  });
}
