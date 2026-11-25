import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/features/reader/models/highlight.dart';
import 'package:kawi/features/reader/providers/document_content_provider.dart';
import 'package:kawi/features/reader/services/annotation_export_service.dart';

Highlight _makeHighlight({
  required String id,
  int chapter = 0,
  int paragraph = 0,
  int offset = 0,
  String text = 'Sample passage',
  String colorHex = '#FFD54F',
  String? note,
}) {
  return Highlight(
    id: id,
    documentId: 'doc-1',
    startAnchor: ReadingAnchor(
      chapterIndex: chapter,
      paragraphIndex: paragraph,
      charOffset: offset,
    ),
    endAnchor: ReadingAnchor(
      chapterIndex: chapter,
      paragraphIndex: paragraph,
      charOffset: offset + text.length,
    ),
    highlightedText: text,
    colorHex: colorHex,
    note: note,
    createdAt: DateTime.utc(2026, 11, 25, 10),
  );
}

void main() {
  group('AnnotationExportService', () {
    test('emits valid YAML frontmatter with escaped special characters', () {
      final exportedAt = DateTime.utc(2026, 11, 25, 11, 30);
      final md = AnnotationExportService.formatDocumentMarkdown(
        metadata: const AnnotationExportMetadata(
          title: 'Dune: "The \\ Messiah"\nVol 1',
          author: 'Frank: "Herbert"',
        ),
        highlights: [_makeHighlight(id: 'h1')],
        exportedAt: exportedAt,
      );

      expect(md, startsWith('---\n'));
      expect(md, contains('title: "Dune: \\"The \\\\ Messiah\\" Vol 1"'));
      expect(md, contains('author: "Frank: \\"Herbert\\""'));
      expect(md, contains('exported_at: "2026-11-25T11:30:00.000Z"'));
      expect(md, contains('highlights_count: 1'));
      expect(md, contains('# Dune: "The \\ Messiah" Vol 1'));
      expect(md, contains('*by Frank: "Herbert"*'));
    });

    test('handles empty highlights list and blank author cleanly', () {
      final md = AnnotationExportService.formatDocumentMarkdown(
        metadata: const AnnotationExportMetadata(title: '1984'),
        highlights: const [],
        exportedAt: DateTime.utc(2026, 11, 25),
      );

      expect(md, contains('title: "1984"'));
      expect(md, contains('author: ""'));
      expect(md, contains('highlights_count: 0'));
      expect(md, contains('_No highlights or notes recorded._'));
    });

    test(
      'groups by chapterIndex and sorts by paragraphIndex then charOffset',
      () {
        final input = [
          _makeHighlight(id: 'h-ch2', chapter: 1, offset: 5, text: 'Ch2'),
          _makeHighlight(
            id: 'h-p2-o20',
            paragraph: 2,
            offset: 20,
            text: 'P2O20',
          ),
          _makeHighlight(id: 'h-p2-o5', paragraph: 2, offset: 5, text: 'P2O5'),
          _makeHighlight(id: 'h-p1', paragraph: 1, text: 'P1'),
        ];

        final md = AnnotationExportService.formatDocumentMarkdown(
          metadata: const AnnotationExportMetadata(title: 'Test Book'),
          highlights: input,
          chapterTitles: {0: 'Chapter One: Arrival'},
          exportedAt: DateTime.utc(2026, 11, 25),
        );

        // Caller list must not be mutated.
        expect(input.first.id, 'h-ch2');

        final ch1Idx = md.indexOf('## Chapter One: Arrival');
        final p1Idx = md.indexOf('> "P1"');
        final p2o5Idx = md.indexOf('> "P2O5"');
        final p2o20Idx = md.indexOf('> "P2O20"');
        final ch2HeadingIdx = md.indexOf('## Chapter 2');
        final ch2Idx = md.indexOf('> "Ch2"');

        expect(ch1Idx, greaterThan(-1));
        expect(p1Idx, greaterThan(ch1Idx));
        expect(p2o5Idx, greaterThan(p1Idx));
        expect(p2o20Idx, greaterThan(p2o5Idx));
        expect(ch2HeadingIdx, greaterThan(p2o20Idx));
        expect(ch2Idx, greaterThan(ch2HeadingIdx));
      },
    );

    test('uses Page N fallback for fixed-layout documents without TOC', () {
      final md = AnnotationExportService.formatDocumentMarkdown(
        metadata: const AnnotationExportMetadata(
          title: 'Paper.pdf',
          isFixedLayout: true,
        ),
        highlights: [_makeHighlight(id: 'h1', chapter: 4)],
        exportedAt: DateTime.utc(2026, 11, 25),
      );

      expect(md, contains('## Page 5'));
    });

    test(
      'formats multiline highlights, style indicators, and nested notes',
      () {
        final highlight = _makeHighlight(
          id: 'h1',
          text: 'First line with [1] & *stars*\n\nSecond line <tag>',
          colorHex: 'underline',
          note: 'See [[Obsidian Link]]\n\nSecond note paragraph',
        );

        final md = AnnotationExportService.formatDocumentMarkdown(
          metadata: const AnnotationExportMetadata(title: 'Notes Test'),
          highlights: [highlight],
          exportedAt: DateTime.utc(2026, 11, 25),
        );

        expect(md, contains('> "First line with \\[1\\] & \\*stars\\*'));
        expect(md, contains('>\n> Second line &lt;tag&gt;"'));
        expect(md, contains('> — *Underline*'));
        expect(md, contains('>\n> **Note:** See [[Obsidian Link]]'));
        expect(md, contains('>\n> Second note paragraph'));
      },
    );

    test('formatSingleHighlightMarkdown omits YAML frontmatter', () {
      final md = AnnotationExportService.formatSingleHighlightMarkdown(
        highlight: _makeHighlight(
          id: 'h1',
          chapter: 2,
          text: 'Single quote',
          colorHex: '#81c784',
        ),
        chapterTitle: 'The Crossing',
      );

      expect(md, isNot(startsWith('---')));
      expect(md, startsWith('### The Crossing'));
      expect(md, contains('> "Single quote"'));
      expect(md, contains('> — *Mint*'));
    });

    test(
      'buildSuggestedFileName sanitizes illegal characters and edge cases',
      () {
        expect(
          AnnotationExportService.buildSuggestedFileName('Dune: Part 1 / 2?'),
          'Dune_Part_1_2_Notes.md',
        );
        expect(
          AnnotationExportService.buildSuggestedFileName('...///...'),
          'Book_Notes.md',
        );
        expect(
          AnnotationExportService.buildSuggestedFileName('   '),
          'Book_Notes.md',
        );
        final longTitle = 'A' * 150;
        final longName = AnnotationExportService.buildSuggestedFileName(
          longTitle,
        );
        expect(longName.length, lessThanOrEqualTo(109));
        expect(longName, endsWith('_Notes.md'));
      },
    );
  });
}
