import 'dart:async';

import 'package:drift/drift.dart' hide isNotNull, isNull;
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
import 'package:kawi/features/reader/models/reader_settings.dart';
import 'package:kawi/features/reader/providers/document_content_provider.dart';
import 'package:kawi/features/reader/providers/reader_settings_provider.dart';
import 'package:kawi/features/reader/screens/reader_screen.dart';
import 'package:kawi/features/reader/widgets/reader_canvas.dart';

class _TestSettingsNotifier extends ReaderSettingsNotifier {
  _TestSettingsNotifier(this._initial);

  final ReaderSettings _initial;

  @override
  ReaderSettings build() => _initial;

  void setSettings(ReaderSettings next) {
    state = next;
  }
}

List<DocumentNode> _buildChapterNodes(int chapterIndex, {int count = 50}) {
  return [
    HeadingNode(1, [TextSegment('Chapter ${chapterIndex + 1}')]),
    for (var i = 1; i <= count; i++)
      ParagraphNode([
        TextSegment(
          'Chapter ${chapterIndex + 1} Paragraph $i contains substantial prose '
          'with multiple sentences so that pagination produces many pages and '
          'continuous scrolling spans multiple viewports cleanly without gaps.',
        ),
      ]),
  ];
}

Widget _buildReaderHost({
  required ProviderContainer container,
  required DocumentEntry document,
  bool mounted = true,
}) {
  final themeData = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
  return UncontrolledProviderScope(
    container: container,
    child: ReaderTheme(
      data: themeData,
      child: MaterialApp(
        theme: ThemeData(scaffoldBackgroundColor: themeData.bgCanvas),
        home: mounted
            ? ReaderScreen(document: document)
            : const Scaffold(body: SizedBox.shrink()),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late DocumentEntry epubDoc;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    epubDoc = DocumentEntry(
      id: 'epub-pos-doc',
      title: 'Position Persistence Book',
      author: 'Author',
      filePath: '/tmp/nonexistent_position_persistence.epub',
      format: 'epub',
      pageCount: 3,
      addedAt: DateTime(2026),
      isCompleted: false,
      fileSizeBytes: 4096,
    );
    await db.insertOrUpdateDocument(epubDoc.toCompanion(true));
  });

  tearDown(() async {
    await db.close();
  });

  ProviderContainer createContainer({
    required ReaderSettings settings,
    Future<List<DocumentNode>> Function(int chapterIndex)? nodesLoader,
  }) {
    return ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        documentTocProvider.overrideWith((ref, _) async => const []),
        documentChapterTitleProvider.overrideWith(
          (ref, arg) async => 'Chapter ${arg.chapterIndex + 1}',
        ),
        documentChapterNodesProvider.overrideWith((ref, arg) async {
          if (nodesLoader != null) {
            return nodesLoader(arg.chapterIndex);
          }
          return _buildChapterNodes(arg.chapterIndex);
        }),
        readerSettingsProvider.overrideWith(() => _TestSettingsNotifier(settings)),
      ],
    );
  }

  group('EPUB Sub-Chapter Reading Position Persistence', () {
    testWidgets(
      'Paginated mode: exit on Chapter 1 Page 5 and reopen restores Page 5 (warm & fresh container)',
      (tester) async {
        tester.view.physicalSize = const Size(800, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        const settings = ReaderSettings(
          mode: ReadingMode.paginated,
          fontSize: 18.0,
          lineHeight: 1.5,
          contentMaxWidth: 600.0,
        );

        // Session 1: open book, advance to Page 5 (index 4), then exit
        final container1 = createContainer(settings: settings);
        addTearDown(container1.dispose);

        await tester.pumpWidget(
          _buildReaderHost(container: container1, document: epubDoc),
        );
        await tester.pumpAndSettle();

        final canvas1 = tester.state<ReaderCanvasState>(
          find.byType(ReaderCanvas),
        );
        for (var i = 0; i < 4; i++) {
          canvas1.goToNextPage(animate: false);
          await tester.pumpAndSettle();
        }

        final footerFinder = find.byKey(
          const ValueKey('paginated_page_progress_footer'),
        );
        final page5Text = (tester.widget<Text>(footerFinder)).data!;
        expect(page5Text, startsWith('5 / '));

        // Exit ReaderScreen -> flushes immediately on dispose()
        await tester.pumpWidget(
          _buildReaderHost(
            container: container1,
            document: epubDoc,
            mounted: false,
          ),
        );
        await tester.pumpAndSettle();

        final saved = await tester.runAsync(
          () => db.getProgressForDocument(epubDoc.id),
        );
        expect(saved, isNotNull);
        expect(saved!.lastReadPageIndex, 0);
        expect(saved.lastReadSentenceIndex, 4);
        expect(saved.anchorParagraphIndex, isNotNull);
        expect(saved.anchorParagraphIndex!, greaterThan(0));

        // Session 2a: Reopen in the SAME container (warm cache)
        await tester.pumpWidget(
          _buildReaderHost(container: container1, document: epubDoc),
        );
        await tester.pumpAndSettle();

        final reopenedWarmText = (tester.widget<Text>(footerFinder)).data!;
        expect(reopenedWarmText, startsWith('5 / '));

        // Session 2b: Reopen in a FRESH container (cold cache)
        await tester.pumpWidget(
          _buildReaderHost(
            container: container1,
            document: epubDoc,
            mounted: false,
          ),
        );
        await tester.pumpAndSettle();

        final container2 = createContainer(settings: settings);
        addTearDown(container2.dispose);

        await tester.pumpWidget(
          _buildReaderHost(container: container2, document: epubDoc),
        );
        await tester.pumpAndSettle();

        final reopenedColdText = (tester.widget<Text>(footerFinder)).data!;
        expect(reopenedColdText, startsWith('5 / '));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'Paginated mode: exit on Chapter 2 Page 3 and reopen restores Chapter 2 Page 3',
      (tester) async {
        tester.view.physicalSize = const Size(800, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        await db.updateProgress(
          ReadingProgressesCompanion.insert(
            documentId: epubDoc.id,
            lastReadPageIndex: const Value(1),
            lastReadSentenceIndex: const Value(2),
            lastReadScrollOffset: const Value(0.0),
            anchorParagraphIndex: const Value(12),
            anchorCharOffset: const Value(0),
            currentChapter: const Value('Chapter 2'),
            updatedAt: DateTime(2026),
          ),
        );

        final container = createContainer(
          settings: const ReaderSettings(
            mode: ReadingMode.paginated,
            fontSize: 18.0,
            lineHeight: 1.5,
            contentMaxWidth: 600.0,
          ),
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _buildReaderHost(container: container, document: epubDoc),
        );
        await tester.pumpAndSettle();

        final anchor = container.read(activeReadingAnchorProvider);
        expect(anchor, isNotNull);
        expect(anchor!.chapterIndex, 1);
        expect(anchor.paragraphIndex, 12);

        final footerText = tester.widget<Text>(
          find.byKey(const ValueKey('paginated_page_progress_footer')),
        );
        expect(footerText.data, isNot('1 / 1'));
        expect(int.parse(footerText.data!.split(' / ').first), greaterThan(1));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'Paginated mode: font-size change between exit and reopen restores matching paragraph page',
      (tester) async {
        tester.view.physicalSize = const Size(800, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        final container1 = createContainer(
          settings: const ReaderSettings(
            mode: ReadingMode.paginated,
            fontSize: 16.0,
            lineHeight: 1.5,
            contentMaxWidth: 600.0,
          ),
        );
        addTearDown(container1.dispose);

        await tester.pumpWidget(
          _buildReaderHost(container: container1, document: epubDoc),
        );
        await tester.pumpAndSettle();

        final canvas1 = tester.state<ReaderCanvasState>(
          find.byType(ReaderCanvas),
        );
        for (var i = 0; i < 4; i++) {
          canvas1.goToNextPage(animate: false);
          await tester.pumpAndSettle();
        }
        final savedAnchorBeforeExit = container1.read(
          activeReadingAnchorProvider,
        );
        expect(savedAnchorBeforeExit, isNotNull);
        expect(savedAnchorBeforeExit!.paragraphIndex, greaterThan(0));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();

        // Reopen with larger fontSize
        final container2 = createContainer(
          settings: const ReaderSettings(
            mode: ReadingMode.paginated,
            fontSize: 24.0,
            lineHeight: 1.6,
            contentMaxWidth: 600.0,
          ),
        );
        addTearDown(container2.dispose);

        await tester.pumpWidget(
          _buildReaderHost(container: container2, document: epubDoc),
        );
        await tester.pumpAndSettle();

        final footerText = tester.widget<Text>(
          find.byKey(const ValueKey('paginated_page_progress_footer')),
        );
        final restoredPageNum = int.parse(footerText.data!.split(' / ').first);
        expect(restoredPageNum, greaterThan(5));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'Continuous mode: scroll partway down Chapter 1, exit, and reopen restores paragraph with delayed chapter load',
      (tester) async {
        tester.view.physicalSize = const Size(800, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        const continuousSettings = ReaderSettings(
          mode: ReadingMode.continuous,
          fontSize: 18.0,
          lineHeight: 1.5,
          contentMaxWidth: 600.0,
        );

        final container1 = createContainer(settings: continuousSettings);
        addTearDown(container1.dispose);

        await tester.pumpWidget(
          _buildReaderHost(container: container1, document: epubDoc),
        );
        await tester.pumpAndSettle();

        // Scroll partway down Chapter 1
        final canvas1 = tester.state<ReaderCanvasState>(
          find.byType(ReaderCanvas),
        );
        for (var i = 0; i < 3; i++) {
          canvas1.goToNextPage(animate: false);
          await tester.pump(const Duration(milliseconds: 250));
        }
        await tester.pumpAndSettle();

        final liveAnchor = canvas1.computeLeadingContinuousAnchor();
        expect(liveAnchor, isNotNull);
        expect(liveAnchor!.paragraphIndex, greaterThan(0));

        // Exit ReaderScreen -> flushes immediately
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();

        final saved = await tester.runAsync(
          () => db.getProgressForDocument(epubDoc.id),
        );
        expect(saved, isNotNull);
        expect(saved!.anchorParagraphIndex, isNotNull);
        expect(saved.anchorParagraphIndex!, greaterThan(0));

        // Reopen in fresh container with delayed async chapter loading
        final completer = Completer<List<DocumentNode>>();
        final container2 = createContainer(
          settings: continuousSettings,
          nodesLoader: (ch) async {
            if (ch == 0) return completer.future;
            return _buildChapterNodes(ch);
          },
        );
        addTearDown(container2.dispose);

        await tester.pumpWidget(
          _buildReaderHost(container: container2, document: epubDoc),
        );
        await tester.pump(const Duration(milliseconds: 100));

        // Now complete async chapter load after skeleton was shown
        completer.complete(_buildChapterNodes(0));
        await tester.pumpAndSettle();

        final canvas2 = tester.state<ReaderCanvasState>(
          find.byType(ReaderCanvas),
        );
        final restoredLiveAnchor = canvas2.computeLeadingContinuousAnchor();
        expect(restoredLiveAnchor, isNotNull);
        expect(
          restoredLiveAnchor!.paragraphIndex,
          closeTo(saved.anchorParagraphIndex!, 2),
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'Mode switch between exit and reopen (Paginated -> Continuous -> Paginated) preserves reading position',
      (tester) async {
        tester.view.physicalSize = const Size(800, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        // Exit in Paginated mode at Page 5
        final container1 = createContainer(
          settings: const ReaderSettings(
            mode: ReadingMode.paginated,
            fontSize: 18.0,
            lineHeight: 1.5,
            contentMaxWidth: 600.0,
          ),
        );
        addTearDown(container1.dispose);

        await tester.pumpWidget(
          _buildReaderHost(container: container1, document: epubDoc),
        );
        await tester.pumpAndSettle();

        final canvas1 = tester.state<ReaderCanvasState>(
          find.byType(ReaderCanvas),
        );
        for (var i = 0; i < 4; i++) {
          canvas1.goToNextPage(animate: false);
          await tester.pumpAndSettle();
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();

        final savedFromPaginated = await tester.runAsync(
          () => db.getProgressForDocument(epubDoc.id),
        );
        expect(savedFromPaginated?.anchorParagraphIndex, greaterThan(0));

        // Reopen in Continuous mode -> should restore to saved paragraph
        final container2 = createContainer(
          settings: const ReaderSettings(
            mode: ReadingMode.continuous,
            fontSize: 18.0,
            lineHeight: 1.5,
            contentMaxWidth: 600.0,
          ),
        );
        addTearDown(container2.dispose);

        await tester.pumpWidget(
          _buildReaderHost(container: container2, document: epubDoc),
        );
        await tester.pumpAndSettle();

        final canvas2 = tester.state<ReaderCanvasState>(
          find.byType(ReaderCanvas),
        );
        final continuousAnchor = canvas2.computeLeadingContinuousAnchor();
        expect(continuousAnchor, isNotNull);
        expect(
          continuousAnchor!.paragraphIndex,
          closeTo(savedFromPaginated!.anchorParagraphIndex!, 2),
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'AppLifecycleState.paused flushes progress immediately before debounce expires',
      (tester) async {
        tester.view.physicalSize = const Size(800, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        final container = createContainer(
          settings: const ReaderSettings(
            mode: ReadingMode.paginated,
            fontSize: 18.0,
            lineHeight: 1.5,
            contentMaxWidth: 600.0,
          ),
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _buildReaderHost(container: container, document: epubDoc),
        );
        await tester.pumpAndSettle();

        final canvas = tester.state<ReaderCanvasState>(
          find.byType(ReaderCanvas),
        );
        canvas.goToNextPage(animate: false);
        canvas.goToNextPage(animate: false);
        await tester.pump(const Duration(milliseconds: 50));

        // Pause before 500ms debounce timer fires
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump(const Duration(milliseconds: 50));

        final flushed = await tester.runAsync(
          () => db.getProgressForDocument(epubDoc.id),
        );
        expect(flushed, isNotNull);
        expect(flushed!.lastReadSentenceIndex, 2);
        expect(flushed.anchorParagraphIndex, greaterThan(0));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'Legacy v4 progress row restores page index and leaves manual bookmarks untouched',
      (tester) async {
        tester.view.physicalSize = const Size(800, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        await db.insertBookmark(
          BookmarksCompanion.insert(
            id: 'manual-bm-1',
            documentId: epubDoc.id,
            chapterIndex: 0,
            paragraphIndex: 2,
            charOffset: 0,
            chapterTitle: const Value('Chapter 1'),
            snippet: 'Manual bookmark snippet',
            createdAt: DateTime(2026),
          ),
        );

        await db.updateProgress(
          ReadingProgressesCompanion.insert(
            documentId: epubDoc.id,
            lastReadPageIndex: const Value(0),
            lastReadSentenceIndex: const Value(4),
            lastReadScrollOffset: const Value(0.0),
            currentChapter: const Value('Chapter 1'),
            updatedAt: DateTime(2026),
          ),
        );

        final container = createContainer(
          settings: const ReaderSettings(
            mode: ReadingMode.paginated,
            fontSize: 18.0,
            lineHeight: 1.5,
            contentMaxWidth: 600.0,
          ),
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _buildReaderHost(container: container, document: epubDoc),
        );
        await tester.pumpAndSettle();

        final footerText = tester.widget<Text>(
          find.byKey(const ValueKey('paginated_page_progress_footer')),
        );
        expect(footerText.data, startsWith('5 / '));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();

        final bookmarks = await tester.runAsync(
          () => db.getBookmarksForDocument(epubDoc.id),
        );
        expect(bookmarks!.length, 1);
        expect(bookmarks.first.id, 'manual-bm-1');
        expect(bookmarks.first.paragraphIndex, 2);
      },
    );
  });
}
