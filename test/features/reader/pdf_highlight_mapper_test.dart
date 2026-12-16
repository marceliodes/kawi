import 'dart:typed_data';

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/features/reader/models/highlight.dart';
import 'package:kawi/features/reader/models/search_models.dart';
import 'package:kawi/features/reader/providers/document_content_provider.dart';
import 'package:kawi/features/reader/services/document_extractor.dart';
import 'package:kawi/features/reader/services/pdf_highlight_mapper.dart';
import 'package:kawi/features/reader/services/pdf_page_raster_cache.dart';
import 'package:kawi/features/reader/services/pdf_page_word_cache.dart';

void main() {
  group('PdfHighlightMapper', () {
    test('scalePdfRectToWidget scales and clamps coordinates accurately', () {
      const pdfRect = Rect.fromLTRB(100, 200, 300, 220);
      final scaled = PdfHighlightMapper.scalePdfRectToWidget(
        pdfRect,
        pageWidth: 600,
        pageHeight: 800,
        widgetSize: const Size(300, 400),
      );

      expect(scaled, const Rect.fromLTRB(50, 100, 150, 110));

      final zero = PdfHighlightMapper.scalePdfRectToWidget(
        pdfRect,
        pageWidth: 0,
        pageHeight: 800,
        widgetSize: const Size(300, 400),
      );
      expect(zero, Rect.zero);
    });

    test('scaleLinkToWidget scales PdfLink bounds accurately', () {
      const link = PdfLink(
        x0: 60,
        y0: 120,
        x1: 180,
        y1: 140,
        isExternal: true,
        uri: 'https://example.com',
      );
      final rect = PdfHighlightMapper.scaleLinkToWidget(
        link,
        pageWidth: 600,
        pageHeight: 800,
        widgetSize: const Size(300, 400),
      );
      expect(rect, const Rect.fromLTRB(30, 60, 90, 70));
    });

    test('mergeLineRects merges words on the same line and splits new lines', () {
      const rects = [
        Rect.fromLTRB(10, 20, 50, 34),
        Rect.fromLTRB(55, 21, 95, 34),
        Rect.fromLTRB(10, 42, 60, 56),
      ];
      final merged = PdfHighlightMapper.mergeLineRects(rects);
      expect(merged.length, 2);
      expect(merged[0], const Rect.fromLTRB(10, 20, 95, 34));
      expect(merged[1], const Rect.fromLTRB(10, 42, 60, 56));
    });

    test('mapTtsSentenceToPdfRects maps sentence across punctuation and lines', () {
      const words = [
        WordBounds(word: 'Intro.', x0: 10, y0: 10, x1: 40, y1: 22),
        WordBounds(word: 'Hello,', x0: 45, y0: 10, x1: 80, y1: 22),
        WordBounds(word: 'bright', x0: 85, y0: 10, x1: 120, y1: 22),
        WordBounds(word: 'world!', x0: 10, y0: 30, x1: 50, y1: 42),
      ];

      final rects = PdfHighlightMapper.mapTtsSentenceToPdfRects(
        sentenceText: 'hello bright world',
        words: words,
      );

      expect(rects.length, 2);
      expect(rects[0], const Rect.fromLTRB(45, 10, 120, 22));
      expect(rects[1], const Rect.fromLTRB(10, 30, 50, 42));
    });

    test('mapSearchMatchesToPdfRects distinguishes passive and active matches', () {
      const words = [
        WordBounds(word: 'The', x0: 10, y0: 10, x1: 30, y1: 22),
        WordBounds(word: 'whale', x0: 35, y0: 10, x1: 70, y1: 22),
        WordBounds(word: 'and', x0: 75, y0: 10, x1: 95, y1: 22),
        WordBounds(word: 'white', x0: 10, y0: 30, x1: 45, y1: 42),
        WordBounds(word: 'whale.', x0: 50, y0: 30, x1: 85, y1: 42),
      ];

      const m1 = SearchMatch(
        id: 'c0_p0_o4',
        chapterIndex: 0,
        paragraphIndex: 0,
        startAnchor: ReadingAnchor(chapterIndex: 0, paragraphIndex: 0, charOffset: 4),
        endAnchor: ReadingAnchor(chapterIndex: 0, paragraphIndex: 0, charOffset: 9),
        matchedText: 'whale',
        snippet: 'The whale and',
        snippetMatchStart: 4,
        snippetMatchEnd: 9,
        matchIndexInBook: 0,
      );
      const m2 = SearchMatch(
        id: 'c0_p0_o20',
        chapterIndex: 0,
        paragraphIndex: 0,
        startAnchor: ReadingAnchor(chapterIndex: 0, paragraphIndex: 0, charOffset: 20),
        endAnchor: ReadingAnchor(chapterIndex: 0, paragraphIndex: 0, charOffset: 25),
        matchedText: 'whale',
        snippet: 'white whale.',
        snippetMatchStart: 6,
        snippetMatchEnd: 11,
        matchIndexInBook: 1,
      );

      final result = PdfHighlightMapper.mapSearchMatchesToPdfRects(
        matches: [m1, m2],
        activeMatch: m2,
        words: words,
      );

      expect(result.passiveRects, [const Rect.fromLTRB(35, 10, 70, 22)]);
      expect(result.activeRects, [const Rect.fromLTRB(50, 30, 85, 42)]);
    });
  });

  group('PdfPageRasterCache', () {
    test('enforces byte budget LRU eviction and document eviction', () {
      final cache = PdfPageRasterCache(maxBytes: 100, maxEntries: 4);
      final b40a = Uint8List(40);
      final b40b = Uint8List(40);
      final b40c = Uint8List(40);

      cache.put('/doc1.pdf', 0, 800, b40a);
      cache.put('/doc1.pdf', 1, 800, b40b);
      expect(cache.currentBytes, 80);

      // Promote page 0 so page 1 is evicted next
      expect(cache.get('/doc1.pdf', 0, 800), isNotNull);

      cache.put('/doc2.pdf', 0, 800, b40c);
      expect(cache.get('/doc1.pdf', 1, 800), isNull);
      expect(cache.get('/doc1.pdf', 0, 800), isNotNull);
      expect(cache.get('/doc2.pdf', 0, 800), isNotNull);

      cache.evictForDocument('/doc1.pdf');
      expect(cache.get('/doc1.pdf', 0, 800), isNull);
      expect(cache.get('/doc2.pdf', 0, 800), isNotNull);
      expect(cache.currentBytes, 40);
    });

    test('quantizeWidth rounds up to 100px buckets clamped to 400..2400', () {
      expect(PdfPageRasterCache.quantizeWidth(250), 400);
      expect(PdfPageRasterCache.quantizeWidth(720), 800);
      expect(PdfPageRasterCache.quantizeWidth(3000), 2400);
    });
  });

  group('PdfWordMapper', () {
    final sampleWords = PdfHighlightMapper.normalizeWords(
      const [
        WordBounds(word: 'The', x0: 40, y0: 40, x1: 100, y1: 70),
        WordBounds(word: 'quick', x0: 110, y0: 40, x1: 200, y1: 70),
        WordBounds(word: 'brown', x0: 210, y0: 40, x1: 320, y1: 70),
        WordBounds(word: 'fox', x0: 40, y0: 90, x1: 100, y1: 120),
        WordBounds(word: 'jumps.', x0: 110, y0: 90, x1: 220, y1: 120),
      ],
      pageWidth: 400,
      pageHeight: 500,
    );

    test('screenToNormalizedPagePoint applies inverse zoom/pan transform', () {
      // Viewer translated by (50, 100) and scaled 2x
      final transform = Matrix4.identity()
        ..translateByDouble(50.0, 100.0, 0.0, 1.0)
        ..scaleByDouble(2.0, 2.0, 1.0, 1.0);

      // Local page point (200, 250) -> screen point (450, 600) -> normalized (0.5, 0.5)
      final norm = PdfHighlightMapper.screenToNormalizedPagePoint(
        const Offset(450, 600),
        widgetSize: const Size(400, 500),
        viewerTransform: transform,
      );
      expect(norm, isNotNull);
      expect(norm!.dx, closeTo(0.5, 1e-6));
      expect(norm.dy, closeTo(0.5, 1e-6));
    });

    test('hitTestWordAtNormalizedPoint hits word and ignores empty margin', () {
      // Center of 'quick' (155/400 = 0.3875, 55/500 = 0.11)
      final hit = PdfHighlightMapper.hitTestWordAtNormalizedPoint(
        const Offset(0.3875, 0.11),
        words: sampleWords,
        widgetSize: const Size(400, 500),
      );
      expect(hit, 1);

      // Far bottom-right empty margin
      final miss = PdfHighlightMapper.hitTestWordAtNormalizedPoint(
        const Offset(0.95, 0.95),
        words: sampleWords,
        widgetSize: const Size(400, 500),
      );
      expect(miss, isNull);
    });

    test('resolveNearestWordIndexForDrag and buildWordRangeSelection span lines', () {
      // Dragging into blank space on line 2 after 'jumps.' resolves to 'jumps.' (index 4)
      final endIdx = PdfHighlightMapper.resolveNearestWordIndexForDrag(
        const Offset(0.85, 0.21),
        words: sampleWords,
      );
      expect(endIdx, 4);

      final selection = PdfHighlightMapper.buildWordRangeSelection(
        anchorWordIndex: 1,
        extentWordIndex: endIdx!,
        words: sampleWords,
      );
      expect(selection.startWordIndex, 1);
      expect(selection.endWordIndex, 4);
      expect(selection.selectedText, 'quick brown fox jumps.');
      expect(selection.normalizedRects.length, 2);
      expect(selection.normalizedRects[0].left, closeTo(110 / 400, 1e-6));
      expect(selection.normalizedRects[0].right, closeTo(320 / 400, 1e-6));
      expect(selection.normalizedRects[1].left, closeTo(40 / 400, 1e-6));
      expect(selection.normalizedRects[1].right, closeTo(220 / 400, 1e-6));
    });

    test('hitTestSavedHighlight matches persisted normalized rects', () {
      final hl = Highlight(
        id: 'h1',
        documentId: 'd1',
        startAnchor: const ReadingAnchor(
          chapterIndex: 0,
          paragraphIndex: 0,
          charOffset: 0,
        ),
        endAnchor: const ReadingAnchor(
          chapterIndex: 0,
          paragraphIndex: 0,
          charOffset: 1,
        ),
        highlightedText: 'The quick',
        colorHex: '#FFD54F',
        normalizedRects: const [Rect.fromLTRB(0.1, 0.08, 0.5, 0.14)],
        createdAt: DateTime(2026),
      );

      expect(
        PdfHighlightMapper.hitTestSavedHighlight(
          const Offset(0.25, 0.11),
          highlights: [hl],
        ),
        equals(hl),
      );
      expect(
        PdfHighlightMapper.hitTestSavedHighlight(
          const Offset(0.8, 0.8),
          highlights: [hl],
        ),
        isNull,
      );
    });
  });

  group('PdfPageWordCache', () {
    test('enforces LRU capacity and evicts per document', () {
      final cache = PdfPageWordCache(maxEntries: 2);
      cache.put('/a.pdf', 0, PdfPageWordLayout.empty);
      cache.put('/a.pdf', 1, PdfPageWordLayout.empty);
      expect(cache.length, 2);

      // Touch page 0 so page 1 is LRU
      expect(cache.get('/a.pdf', 0), isNotNull);

      cache.put('/b.pdf', 0, PdfPageWordLayout.empty);
      expect(cache.get('/a.pdf', 1), isNull);
      expect(cache.get('/a.pdf', 0), isNotNull);
      expect(cache.get('/b.pdf', 0), isNotNull);

      cache.evictForDocument('/a.pdf');
      expect(cache.get('/a.pdf', 0), isNull);
      expect(cache.get('/b.pdf', 0), isNotNull);
    });
  });
}
