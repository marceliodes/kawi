import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/database/database_provider.dart';
import 'package:kawi/core/theme/reader_theme.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';
import 'package:kawi/features/library/providers/library_provider.dart';
import 'package:kawi/features/library/widgets/book_card.dart';
import 'package:kawi/features/reader/models/document_models.dart';
import 'package:kawi/features/reader/providers/document_content_provider.dart';
import 'package:kawi/features/reader/services/reading_progress_calculator.dart';

void main() {
  group('ReadingProgressCalculator', () {
    // Metamorphosis-like spine: Title, Translator, I, II, III, License
    const metamorphosisWeights = [60, 90, 38000, 41000, 40000, 2500];

    test('start of Chapter I is ~0%, not 50%', () {
      final fraction = ReadingProgressCalculator.computeWeightedBookProgress(
        chapterWeights: metamorphosisWeights,
        chapterIndex: 2,
        intraChapterFraction: 0.0,
      );
      expect(fraction, closeTo(150 / 121650, 1e-6));
      expect(ReadingProgressCalculator.formatProgressPercent(fraction), equals(0));
    });

    test('turning 5 of 30 pages in Chapter I advances progress smoothly', () {
      final intra0 =
          ReadingProgressCalculator.computePaginatedIntraChapterFraction(
            pageIndexInChapter: 0,
            totalPagesInChapter: 30,
            chapterIndex: 2,
            totalChapters: 6,
          );
      final intra5 =
          ReadingProgressCalculator.computePaginatedIntraChapterFraction(
            pageIndexInChapter: 5,
            totalPagesInChapter: 30,
            chapterIndex: 2,
            totalChapters: 6,
          );
      final p0 = ReadingProgressCalculator.computeWeightedBookProgress(
        chapterWeights: metamorphosisWeights,
        chapterIndex: 2,
        intraChapterFraction: intra0,
      );
      final p5 = ReadingProgressCalculator.computeWeightedBookProgress(
        chapterWeights: metamorphosisWeights,
        chapterIndex: 2,
        intraChapterFraction: intra5,
      );
      expect(p5, greaterThan(p0));
      expect(ReadingProgressCalculator.formatProgressPercent(p5), equals(5));
    });

    test('paginated progress is strictly monotonic across chapter boundary and hits 100% only at final page', () {
      final lastPageChI = ReadingProgressCalculator.computeWeightedBookProgress(
        chapterWeights: metamorphosisWeights,
        chapterIndex: 2,
        intraChapterFraction:
            ReadingProgressCalculator.computePaginatedIntraChapterFraction(
              pageIndexInChapter: 29,
              totalPagesInChapter: 30,
              chapterIndex: 2,
              totalChapters: 6,
            ),
      );
      final firstPageChII =
          ReadingProgressCalculator.computeWeightedBookProgress(
            chapterWeights: metamorphosisWeights,
            chapterIndex: 3,
            intraChapterFraction:
                ReadingProgressCalculator.computePaginatedIntraChapterFraction(
                  pageIndexInChapter: 0,
                  totalPagesInChapter: 32,
                  chapterIndex: 3,
                  totalChapters: 6,
                ),
          );
      expect(firstPageChII, greaterThan(lastPageChI));

      final firstPageFinalCh =
          ReadingProgressCalculator.computeWeightedBookProgress(
            chapterWeights: metamorphosisWeights,
            chapterIndex: 5,
            intraChapterFraction:
                ReadingProgressCalculator.computePaginatedIntraChapterFraction(
                  pageIndexInChapter: 0,
                  totalPagesInChapter: 3,
                  chapterIndex: 5,
                  totalChapters: 6,
                ),
          );
      expect(
        ReadingProgressCalculator.formatProgressPercent(firstPageFinalCh),
        lessThan(100),
      );

      final finalPage = ReadingProgressCalculator.computeWeightedBookProgress(
        chapterWeights: metamorphosisWeights,
        chapterIndex: 5,
        intraChapterFraction:
            ReadingProgressCalculator.computePaginatedIntraChapterFraction(
              pageIndexInChapter: 2,
              totalPagesInChapter: 3,
              chapterIndex: 5,
              totalChapters: 6,
            ),
      );
      expect(finalPage, equals(1.0));
      expect(ReadingProgressCalculator.formatProgressPercent(finalPage), equals(100));
    });

    test('continuous scroll fraction tracks tall and short chapters accurately', () {
      // Tall chapter (span = 5 viewports -> scrollableSpan = 4)
      expect(
        ReadingProgressCalculator.computeContinuousIntraChapterFraction(
          itemLeadingEdge: 0.0,
          itemTrailingEdge: 5.0,
          isLastChapter: false,
        ),
        closeTo(0.0, 1e-6),
      );
      expect(
        ReadingProgressCalculator.computeContinuousIntraChapterFraction(
          itemLeadingEdge: -2.0,
          itemTrailingEdge: 3.0,
          isLastChapter: false,
        ),
        closeTo(0.5, 1e-6),
      );
      expect(
        ReadingProgressCalculator.computeContinuousIntraChapterFraction(
          itemLeadingEdge: -4.0,
          itemTrailingEdge: 1.0,
          isLastChapter: false,
        ),
        closeTo(1.0, 1e-6),
      );

      // Short final chapter fully visible on screen -> 1.0
      expect(
        ReadingProgressCalculator.computeContinuousIntraChapterFraction(
          itemLeadingEdge: 0.2,
          itemTrailingEdge: 0.9,
          isLastChapter: true,
        ),
        equals(1.0),
      );
      // Short non-final chapter -> 0.0
      expect(
        ReadingProgressCalculator.computeContinuousIntraChapterFraction(
          itemLeadingEdge: 0.2,
          itemTrailingEdge: 0.9,
          isLastChapter: false,
        ),
        equals(0.0),
      );
    });

    test('anchor intra-chapter fraction weights by paragraph and char offset', () {
      final nodes = <DocumentNode>[
        ParagraphNode([TextSegment('a' * 100)]),
        ParagraphNode([TextSegment('b' * 300)]),
      ];
      expect(
        ReadingProgressCalculator.computeAnchorIntraChapterFraction(
          chapterNodes: nodes,
          paragraphIndex: 0,
          charOffset: 0,
        ),
        closeTo(0.0, 1e-6),
      );
      expect(
        ReadingProgressCalculator.computeAnchorIntraChapterFraction(
          chapterNodes: nodes,
          paragraphIndex: 1,
          charOffset: 100,
        ),
        closeTo(200 / 400, 1e-6),
      );
    });
  });

  group('BookCard Progress Rendering', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    Widget wrapCard(
      DocumentEntry doc,
      ReadingProgress progress, {
      List<Override> extraOverrides = const [],
    }) {
      return ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          documentProgressProvider(doc.id).overrideWith(
            (ref) => Stream.value(progress),
          ),
          ...extraOverrides,
        ],
        child: ReaderTheme(
          data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
          child: MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 180,
                height: 380,
                child: BookCard(document: doc, onTap: () {}),
              ),
            ),
          ),
        ),
      );
    }

    testWidgets('EPUB card uses persisted progressFraction directly', (tester) async {
      final doc = DocumentEntry(
        id: 'epub-1',
        title: 'Metamorphosis',
        author: 'Franz Kafka',
        filePath: '/nonexistent/metamorphosis.epub',
        format: 'epub',
        pageCount: 6,
        addedAt: DateTime(2026),
        isCompleted: false,
        fileSizeBytes: 1024,
      );
      final progress = ReadingProgress(
        documentId: 'epub-1',
        lastReadPageIndex: 2,
        lastReadSentenceIndex: 5,
        lastReadScrollOffset: 0.0,
        progressFraction: 0.05,
        updatedAt: DateTime(2026),
      );

      await tester.pumpWidget(wrapCard(doc, progress));
      await tester.pumpAndSettle();

      expect(find.text('5% complete'), findsOneWidget);
      expect(find.text('50% complete'), findsNothing);
    });

    testWidgets('EPUB card pre-v7 fallback computes weighted progress when weights load and falls back cleanly on error', (tester) async {
      final doc = DocumentEntry(
        id: 'epub-legacy',
        title: 'Metamorphosis Legacy',
        author: 'Franz Kafka',
        filePath: '/nonexistent/legacy.epub',
        format: 'epub',
        pageCount: 6,
        addedAt: DateTime(2026),
        isCompleted: false,
        fileSizeBytes: 1024,
      );
      final legacyProgress = ReadingProgress(
        documentId: 'epub-legacy',
        lastReadPageIndex: 2,
        lastReadSentenceIndex: 0,
        lastReadScrollOffset: 0.0,
        progressFraction: null,
        updatedAt: DateTime(2026),
      );

      // 1) Weights loaded -> shows 0% instead of 50%.
      await tester.pumpWidget(
        wrapCard(
          doc,
          legacyProgress,
          extraOverrides: [
            epubChapterWeightsProvider(doc.filePath).overrideWith(
              (ref) async => const [60, 90, 38000, 41000, 40000, 2500],
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('0% complete'), findsOneWidget);
      expect(find.text('50% complete'), findsNothing);

      // 2) Unreadable / missing file error -> falls back safely to chapter ratio without throwing.
      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('fallback_error_scope'),
          overrides: [
            databaseProvider.overrideWithValue(db),
            documentProgressProvider(doc.id).overrideWith(
              (ref) => Stream.value(legacyProgress),
            ),
            epubChapterWeightsProvider(doc.filePath).overrideWith(
              (ref) async => throw StateError('File not found'),
            ),
            epubChapterCountProvider(doc.filePath).overrideWith(
              (ref) async => 6,
            ),
          ],
          child: ReaderTheme(
            data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
            child: MaterialApp(
              home: Scaffold(
                body: SizedBox(
                  width: 180,
                  height: 380,
                  child: BookCard(document: doc, onTap: () {}),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('50% complete'), findsOneWidget);
    });

    testWidgets('PDF card continues using page ratio unaffected by EPUB weighting', (tester) async {
      final pdf = DocumentEntry(
        id: 'pdf-1',
        title: 'Sample PDF',
        author: 'Author',
        filePath: '/nonexistent/sample.pdf',
        format: 'pdf',
        pageCount: 10,
        addedAt: DateTime(2026),
        isCompleted: false,
        fileSizeBytes: 1024,
      );
      final progress = ReadingProgress(
        documentId: 'pdf-1',
        lastReadPageIndex: 2,
        lastReadSentenceIndex: 0,
        lastReadScrollOffset: 0.0,
        progressFraction: 0.99, // Ignored for PDFs; page ratio drives PDFs.
        updatedAt: DateTime(2026),
      );

      await tester.pumpWidget(wrapCard(pdf, progress));
      await tester.pumpAndSettle();

      expect(find.text('30% complete'), findsOneWidget);
    });
  });
}
