import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' hide Column, isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart';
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
import 'package:kawi/features/reader/services/epub_service.dart';
import 'package:kawi/features/reader/widgets/chapter_skeleton_placeholder.dart';
import 'package:kawi/features/reader/widgets/reader_canvas.dart';

void main() {
  group('ChapterSkeletonPlaceholder', () {
    testWidgets('isolates shimmer in RepaintBoundary', (tester) async {
      final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);

      await tester.pumpWidget(
        MaterialApp(
          home: ReaderTheme(
            data: theme,
            child: const Scaffold(
              body: ChapterSkeletonPlaceholder(columnWidth: 600),
            ),
          ),
        ),
      );

      final shimmerBoundary = find.descendant(
        of: find.byType(ChapterSkeletonPlaceholder),
        matching: find.byType(RepaintBoundary),
      );
      expect(shimmerBoundary, findsOneWidget);
    });
  });

  group('Continuous Mode Boundary Transitions & Pre-Warming', () {
    testWidgets('wraps chapters in RepaintBoundary and pre-warms +1 chapter', (
      tester,
    ) async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);

      final requestedChapters = <int>{};
      final ch1Completer = Completer<List<DocumentNode>>();

      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          documentTocProvider.overrideWith(
            (ref, path) => Future.value(const [
              TocEntry(title: 'Chapter 1', pageIndex: 0),
              TocEntry(title: 'Chapter 2', pageIndex: 1),
              TocEntry(title: 'Chapter 3', pageIndex: 2),
            ]),
          ),
          documentChapterNodesProvider.overrideWith((ref, arg) {
            requestedChapters.add(arg.chapterIndex);
            if (arg.chapterIndex == 1) {
              return ch1Completer.future;
            }
            return Future.value([
              ParagraphNode([
                TextSegment('Content for chapter ${arg.chapterIndex + 1}'),
              ]),
            ]);
          }),
        ],
      );
      addTearDown(container.dispose);

      final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: ReaderTheme(
            data: theme,
            child: MaterialApp(
              home: Scaffold(
                body: ReaderCanvas(
                  documentId: 'doc-1',
                  filePath: '/test/book.epub',
                  pageCount: 4,
                  initialPageIndex: 1,
                  initialScrollOffset: 0.0,
                  chapterIndex: 1,
                  settings: const ReaderSettings(),
                  pageController: PageController(),
                  onPageChanged: (_, _) {},
                  onToggleChrome: () {},
                ),
              ),
            ),
          ),
        ),
      );

      await tester.pump();

      // Chapter 1 is loading -> ChapterSkeletonPlaceholder is shown.
      expect(find.byKey(const ValueKey('chapter_skeleton_1')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('epub_chapter_boundary_1')),
        findsOneWidget,
      );

      // Complete Chapter 1 loading.
      ch1Completer.complete(const [
        ParagraphNode([TextSegment('Loaded chapter 2 body')]),
      ]);
      await tester.pump();
      await tester.pump();

      expect(find.text('Loaded chapter 2 body'), findsOneWidget);
      expect(find.byType(ChapterSkeletonPlaceholder), findsNothing);

      // Pump 300ms for debounced prewarm timer -> +1 (ch 2), -1 (ch 0) requested.
      await tester.pump(const Duration(milliseconds: 350));
      expect(requestedChapters, containsAll([0, 1, 2]));
    });

    testWidgets(
      'scrolling backward from chapter 1 into chapter 0 does not jump to top of chapter 0',
      (tester) async {
        final db = AppDatabase(NativeDatabase.memory());
        addTearDown(db.close);

        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            documentTocProvider.overrideWith(
              (ref, path) => Future.value(const [
                TocEntry(title: 'Table of Contents', pageIndex: 0),
                TocEntry(title: 'Chapter 1', pageIndex: 1),
              ]),
            ),
            documentChapterNodesProvider.overrideWith((ref, arg) {
              return Future.value([
                for (var i = 0; i < 30; i++)
                  ParagraphNode([
                    TextSegment(
                      'Chapter ${arg.chapterIndex} paragraph $i with enough text to span multiple lines in the viewport.',
                    ),
                  ]),
              ]);
            }),
          ],
        );
        addTearDown(container.dispose);

        final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
        int currentChapter = 1;

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: ReaderTheme(
              data: theme,
              child: MaterialApp(
                home: StatefulBuilder(
                  builder: (context, setState) {
                    return Scaffold(
                      body: ReaderCanvas(
                        documentId: 'doc-back-scroll',
                        filePath: '/test/back_scroll.epub',
                        pageCount: 2,
                        initialPageIndex: 1,
                        initialChapterIndex: 1,
                        initialScrollOffset: 0.0,
                        chapterIndex: currentChapter,
                        settings: const ReaderSettings(),
                        pageController: PageController(),
                        onPageChanged: (_, _) {},
                        onChapterChanged: (ch) {
                          setState(() {
                            currentChapter = ch;
                          });
                        },
                        onToggleChrome: () {},
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        );

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        // Scroll upward from Chapter 1 into the bottom of Chapter 0.
        final scrollableFinder = find.byType(Scrollable).first;
        await tester.drag(scrollableFinder, const Offset(0, 450));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(currentChapter, 0);
        // The very first paragraph of Chapter 0 must remain scrolled offscreen above
        // (dy < 0), NOT reset to the top of Chapter 0 via jumpTo(index: 0).
        final p0Top = tester
            .getTopLeft(find.textContaining('Chapter 0 paragraph 0 '))
            .dy;
        final p29Top = tester
            .getTopLeft(find.textContaining('Chapter 0 paragraph 29 '))
            .dy;
        expect(p0Top, lessThan(0));
        expect(p29Top, greaterThanOrEqualTo(0));
        expect(p29Top, lessThan(600));
      },
    );

    testWidgets(
      'continuous mode uses minCacheExtent 2500 and lazily promotes Text.rich to SelectableText.rich on hover',
      (tester) async {
        final db = AppDatabase(NativeDatabase.memory());
        addTearDown(db.close);

        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            documentTocProvider.overrideWith(
              (ref, path) => Future.value(const [
                TocEntry(title: 'Chapter 1', pageIndex: 0),
              ]),
            ),
            documentChapterNodesProvider.overrideWith((ref, arg) {
              return Future.value(const [
                ParagraphNode([TextSegment('Lazy selectable paragraph.')]),
              ]);
            }),
          ],
        );
        addTearDown(container.dispose);

        final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: ReaderTheme(
              data: theme,
              child: MaterialApp(
                home: Scaffold(
                  body: ReaderCanvas(
                    documentId: 'doc-lazy-select',
                    filePath: '/test/lazy.epub',
                    pageCount: 1,
                    initialPageIndex: 0,
                    initialScrollOffset: 0.0,
                    settings: const ReaderSettings(),
                    pageController: PageController(),
                    onPageChanged: (_, _) {},
                    onToggleChrome: () {},
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        // Initially rendered as lightweight Text.rich (no SelectableText.rich).
        expect(find.byType(SelectableText), findsNothing);
        expect(
          find.textContaining('Lazy selectable paragraph.'),
          findsOneWidget,
        );

        // Hovering promotes the paragraph to SelectableText.rich.
        final hover = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await hover.addPointer(location: Offset.zero);
        addTearDown(hover.removePointer);
        await hover.moveTo(
          tester.getCenter(find.textContaining('Lazy selectable paragraph.')),
        );
        await tester.pump();

        expect(find.byType(SelectableText), findsOneWidget);
      },
    );

    testWidgets(
      'promoting Text.rich to SelectableText.rich preserves exact paragraph height without line-wrap shift',
      (tester) async {
        final db = AppDatabase(NativeDatabase.memory());
        addTearDown(db.close);

        const sampleText =
            'She stood at the edge of the quiet harbor wondering what to do '
            'before the evening ferry arrived from the outer islands.';

        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            documentTocProvider.overrideWith(
              (ref, path) => Future.value(const [
                TocEntry(title: 'Chapter 1', pageIndex: 0),
              ]),
            ),
            documentChapterNodesProvider.overrideWith((ref, arg) {
              return Future.value(const [
                ParagraphNode([TextSegment(sampleText)]),
              ]);
            }),
          ],
        );
        addTearDown(container.dispose);

        final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: ReaderTheme(
              data: theme,
              child: MaterialApp(
                home: Scaffold(
                  body: SizedBox(
                    width: 360,
                    height: 600,
                    child: ReaderCanvas(
                      documentId: 'doc-wrap-stable',
                      filePath: '/test/wrap.epub',
                      pageCount: 1,
                      initialPageIndex: 0,
                      initialScrollOffset: 0.0,
                      settings: const ReaderSettings(),
                      pageController: PageController(),
                      onPageChanged: (_, _) {},
                      onToggleChrome: () {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.byType(SelectableText), findsNothing);
        final textFinder = find.textContaining('what to do');
        final initialSize = tester.getSize(textFinder);

        final hover = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await hover.addPointer(location: Offset.zero);
        addTearDown(hover.removePointer);
        await hover.moveTo(tester.getCenter(textFinder));
        await tester.pump();

        expect(find.byType(SelectableText), findsOneWidget);
        final promotedSize = tester.getSize(find.byType(SelectableText));
        expect(promotedSize.height, equals(initialSize.height));
      },
    );

    testWidgets(
      'ReaderScreen updates top AppBar chapter subtitle via ValueListenableBuilder without rebuilding ReaderCanvas',
      (tester) async {
        final db = AppDatabase(NativeDatabase.memory());
        addTearDown(db.close);

        final doc = DocumentEntry(
          id: 'doc-appbar-isolation',
          title: 'Isolation Book',
          author: 'Author',
          filePath: '/test/isolation.epub',
          format: 'epub',
          pageCount: 2,
          addedAt: DateTime.now(),
          isCompleted: false,
          fileSizeBytes: 1024,
        );
        await db.insertOrUpdateDocument(
          DocumentsCompanion.insert(
            id: doc.id,
            title: doc.title,
            filePath: doc.filePath,
            format: doc.format,
            pageCount: const Value(2),
            addedAt: doc.addedAt,
          ),
        );

        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            documentTocProvider.overrideWith(
              (ref, path) => Future.value(const [
                TocEntry(title: 'Table of Contents Page', pageIndex: 0),
                TocEntry(title: 'Chapter 1: The Diary (Part 1)', pageIndex: 1),
              ]),
            ),
            documentChapterNodesProvider.overrideWith((ref, arg) {
              return Future.value([
                for (var i = 0; i < 30; i++)
                  ParagraphNode([
                    TextSegment(
                      'Isolation ch${arg.chapterIndex} p$i text spanning lines cleanly.',
                    ),
                  ]),
              ]);
            }),
          ],
        );
        addTearDown(container.dispose);

        final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: ReaderTheme(
              data: theme,
              child: MaterialApp(home: ReaderScreen(document: doc)),
            ),
          ),
        );

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        expect(find.text('Table of Contents Page'), findsWidgets);

        final canvasStateBefore = tester.state<ReaderCanvasState>(
          find.byType(ReaderCanvas),
        );

        // Scroll down into Chapter 1 so the top AppBar subtitle transitions.
        final scrollableFinder = find.byType(Scrollable).first;
        await tester.drag(scrollableFinder, const Offset(0, -1800));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.text('Chapter 1: The Diary (Part 1)'), findsWidgets);
        // ReaderCanvasState must stay mounted and ReaderCanvas's chapterIndex
        // prop must NOT be updated via ReaderScreen.setState on scroll!
        final canvasStateAfter = tester.state<ReaderCanvasState>(
          find.byType(ReaderCanvas),
        );
        expect(identical(canvasStateBefore, canvasStateAfter), isTrue);
        final canvasWidgetAfter = tester.widget<ReaderCanvas>(
          find.byType(ReaderCanvas),
        );
        expect(canvasWidgetAfter.chapterIndex, 0);
      },
    );

    testWidgets(
      'short consecutive chapters scroll incrementally without jumping to last chapter on chrome rebuild',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        final db = AppDatabase(NativeDatabase.memory());
        addTearDown(db.close);

        final doc = DocumentEntry(
          id: 'doc-short-chapters',
          title: 'Short Chapters EPUB',
          author: 'Author',
          filePath: '/test/short_chapters.epub',
          format: 'epub',
          pageCount: 12,
          addedAt: DateTime.now(),
          isCompleted: false,
          fileSizeBytes: 2048,
        );
        await db.insertOrUpdateDocument(
          DocumentsCompanion.insert(
            id: doc.id,
            title: doc.title,
            filePath: doc.filePath,
            format: doc.format,
            pageCount: const Value(12),
            addedAt: doc.addedAt,
          ),
        );

        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            documentTocProvider.overrideWith(
              (ref, path) => Future.value([
                for (var i = 0; i < 12; i++)
                  TocEntry(title: 'Chapter ${i + 1}', pageIndex: i),
              ]),
            ),
            documentChapterNodesProvider.overrideWith((ref, arg) {
              if (arg.chapterIndex < 6) {
                return Future.value([
                  ParagraphNode([
                    TextSegment('Short chapter ${arg.chapterIndex}.'),
                  ]),
                ]);
              }
              return Future.value([
                for (var p = 0; p < 18; p++)
                  ParagraphNode([
                    TextSegment(
                      'Longer chapter ${arg.chapterIndex} paragraph $p with enough prose to fill the viewport.',
                    ),
                  ]),
              ]);
            }),
          ],
        );
        addTearDown(container.dispose);

        final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: ReaderTheme(
              data: theme,
              child: MaterialApp(home: ReaderScreen(document: doc)),
            ),
          ),
        );

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.textContaining('Short chapter 0.'), findsOneWidget);
        expect(find.textContaining('Short chapter 1.'), findsOneWidget);

        final scrollableFinder = find.byType(Scrollable).first;
        // Scroll down incrementally through short chapters.
        await tester.drag(scrollableFinder, const Offset(0, -180));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.textContaining('Short chapter 1.'), findsOneWidget);

        // Trigger a ReaderScreen rebuild via chrome tap while scrolled down.
        await tester.tapAt(const Offset(640, 360));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        // Must NOT jump to the last chapter (Chapter 12) or snap back to top.
        expect(find.textContaining('Longer chapter 11'), findsNothing);
        final ch1Top = tester
            .getTopLeft(find.textContaining('Short chapter 1.'))
            .dy;
        expect(ch1Top, lessThan(400));
        expect(ch1Top, greaterThan(-200));
      },
    );

    testWidgets(
      'ChapterSkeletonPlaceholder respects compact and proportional estimatedByteSize hints',
      (tester) async {
        final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);

        await tester.pumpWidget(
          MaterialApp(
            home: ReaderTheme(
              data: theme,
              child: const Scaffold(
                body: SingleChildScrollView(
                  child: Column(
                    children: [
                      ChapterSkeletonPlaceholder(
                        key: ValueKey('compact_skel'),
                        columnWidth: 600,
                        estimatedByteSize: 512,
                      ),
                      ChapterSkeletonPlaceholder(
                        key: ValueKey('long_skel'),
                        columnWidth: 600,
                        estimatedByteSize: 24000,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );

        final compactHeight =
            tester.getSize(find.byKey(const ValueKey('compact_skel'))).height;
        final longHeight =
            tester.getSize(find.byKey(const ValueKey('long_skel'))).height;
        expect(compactHeight, lessThan(100));
        expect(longHeight, greaterThanOrEqualTo(2000));
      },
    );

    test(
      'EpubService batch-parses nearby chapters and populates byte-size hints',
      () async {
        EpubService.clearCache();
        final epubPath = File('test_assets/alice.epub').absolute.path;
        await EpubService.instance.openEpub(epubPath);

        expect(EpubService.instance.getChapterByteSize(epubPath, 0), greaterThan(0));
        await EpubService.instance.extractChapterNodes(epubPath, 2);
        expect(EpubService.instance.getCachedChapterNodes(epubPath, 3), isNotNull);
      },
      skip: !File('test_assets/alice.epub').existsSync()
          ? 'test_assets/alice.epub not present'
          : null,
    );
  });
}
