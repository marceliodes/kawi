import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/features/reader/models/document_models.dart';
import 'package:kawi/features/reader/services/document_extractor.dart';
import 'package:kawi/features/reader/services/epub_parser.dart';
import 'package:kawi/features/reader/services/epub_service.dart';

void main() {
  group('Document AST Models', () {
    test('TextSegment equality and toString', () {
      const seg1 = TextSegment('Hello', isBold: true);
      const seg2 = TextSegment('Hello', isBold: true);
      const seg3 = TextSegment('Hello', isItalic: true);

      expect(seg1, equals(seg2));
      expect(seg1, isNot(equals(seg3)));
      expect(seg1.toString(), contains('isBold: true'));
    });

    test('ParagraphNode plainText joins segments', () {
      const p = ParagraphNode([
        TextSegment('The '),
        TextSegment('quick ', isBold: true),
        TextSegment('brown fox', isItalic: true),
      ]);

      expect(p.plainText, 'The quick brown fox');
      expect(p.segments.length, 3);
    });

    test('HeadingNode properties and plainText', () {
      const h = HeadingNode(1, [
        TextSegment('Chapter One: '),
        TextSegment('The Beginning', isItalic: true),
      ]);

      expect(h.level, 1);
      expect(h.plainText, 'Chapter One: The Beginning');
    });

    test('ImageNode stores bytes and alt text', () {
      final bytes = Uint8List.fromList([1, 2, 3, 4]);
      final img = ImageNode(bytes, 'Illustration');

      expect(img.bytes, bytes);
      expect(img.altText, 'Illustration');
    });
  });

  group('EpubParser Unit Tests', () {
    test(
      'parseChapterHtml extracts headings, styled paragraphs, and list items',
      () {
        const html = '''
<html>
  <body>
    <h1>Main Title</h1>
    <p>This is a <b>bold</b> and <i>italic</i> sentence.</p>
    <ul>
      <li>First item</li>
      <li>Second item</li>
    </ul>
  </body>
</html>
''';

        final nodes = EpubParser.parseChapterHtml(html, null);

        expect(nodes.length, 4);

        // Node 0: Heading 1
        expect(nodes[0], isA<HeadingNode>());
        final h1 = nodes[0] as HeadingNode;
        expect(h1.level, 1);
        expect(h1.plainText, 'Main Title');

        // Node 1: Paragraph with bold and italic segments
        expect(nodes[1], isA<ParagraphNode>());
        final p = nodes[1] as ParagraphNode;
        expect(p.plainText, 'This is a bold and italic sentence.');
        expect(p.segments.any((s) => s.text == 'bold' && s.isBold), isTrue);
        expect(p.segments.any((s) => s.text == 'italic' && s.isItalic), isTrue);

        // Node 2 & 3: List items
        expect(nodes[2], isA<ParagraphNode>());
        expect((nodes[2] as ParagraphNode).plainText, contains('• First item'));
        expect(nodes[3], isA<ParagraphNode>());
        expect(
          (nodes[3] as ParagraphNode).plainText,
          contains('• Second item'),
        );
      },
    );

    test('parseChapterHtml trims outer whitespace and merges adjacent identical segments', () {
      const html = '<p>   Hello <b>world</b><b>!</b>   </p>';
      final nodes = EpubParser.parseChapterHtml(html, null);

      expect(nodes.length, 1);
      final p = nodes.first as ParagraphNode;
      expect(p.plainText, 'Hello world!');
      // world and ! should be merged into one bold segment
      final boldSegs = p.segments.where((s) => s.isBold).toList();
      expect(boldSegs.length, 1);
      expect(boldSegs.first.text, 'world!');
    });

    test('extracts standalone ImageNode when wrapped inside <p> or <div>', () {
      const html = '''
<html>
  <body>
    <p><img src="images/cover.jpg" alt="Cover Image" /></p>
    <div class="illustration"><img src="images/map.png" alt="Map" /></div>
  </body>
</html>
''';
      final imageBytes = {
        'images/cover.jpg': [1, 2, 3],
        'images/map.png': [4, 5, 6],
      };
      final nodes = EpubParser.parseChapterHtml(
        html,
        null,
        imageBytes: imageBytes,
      );

      expect(nodes.length, 2);
      expect(nodes[0], isA<ImageNode>());
      expect((nodes[0] as ImageNode).altText, 'Cover Image');
      expect((nodes[0] as ImageNode).bytes, [1, 2, 3]);

      expect(nodes[1], isA<ImageNode>());
      expect((nodes[1] as ImageNode).altText, 'Map');
      expect((nodes[1] as ImageNode).bytes, [4, 5, 6]);
    });

    test('splits <p> containing text followed by <img> into ParagraphNode and ImageNode', () {
      const html = '''
<html>
  <body>
    <p>Bracing myself, I began to read.<img src="images/diary.png" alt="The Diary" /></p>
  </body>
</html>
''';
      final imageBytes = {
        'images/diary.png': [10, 20, 30],
      };
      final nodes = EpubParser.parseChapterHtml(
        html,
        null,
        imageBytes: imageBytes,
      );

      expect(nodes.length, 2);
      expect(nodes[0], isA<ParagraphNode>());
      expect(
        (nodes[0] as ParagraphNode).plainText,
        'Bracing myself, I began to read.',
      );

      expect(nodes[1], isA<ImageNode>());
      expect((nodes[1] as ImageNode).altText, 'The Diary');
      expect((nodes[1] as ImageNode).bytes, [10, 20, 30]);
    });

    test(
      'splits mixed text, images, and captions inside <figure> and <div>',
      () {
        const html = '''
<div>
  Text before illustration
  <figure>
    <img src="images/diagram.png" alt="Diagram" />
    <figcaption>Figure 1: System Diagram</figcaption>
  </figure>
  Text after illustration
</div>
''';
        final imageBytes = {
          'images/diagram.png': [7, 8, 9],
        };
        final nodes = EpubParser.parseChapterHtml(
          html,
          null,
          imageBytes: imageBytes,
        );

        expect(nodes.length, 4);
        expect(nodes[0], isA<ParagraphNode>());
        expect(
          (nodes[0] as ParagraphNode).plainText,
          'Text before illustration',
        );

        expect(nodes[1], isA<ImageNode>());
        expect((nodes[1] as ImageNode).altText, 'Diagram');

        expect(nodes[2], isA<ParagraphNode>());
        expect(
          (nodes[2] as ParagraphNode).plainText,
          'Figure 1: System Diagram',
        );

        expect(nodes[3], isA<ParagraphNode>());
        expect(
          (nodes[3] as ParagraphNode).plainText,
          'Text after illustration',
        );
      },
    );

    test('detects drop caps from semantic class, inline style, and CSS rules without splitting words', () {
      const html = '''
<html>
  <head>
    <style>
      .calibre5 { float: left; font-size: 3em; }
      p.opener::first-letter { font-size: 250%; float: left; }
    </style>
  </head>
  <body>
    <p><span class="dropcap">T</span>he quick brown fox.</p>
    <p><span style="float: left; font-size: 2.5em;">I</span>n the beginning.</p>
    <p><span class="calibre5">W</span>hen daylight broke.</p>
    <p class="opener">“Alice opened the door.</p>
  </body>
</html>
''';
      final nodes = EpubParser.parseChapterHtml(html, null);
      expect(nodes.length, 4);

      final p0 = nodes[0] as ParagraphNode;
      expect(p0.hasDropCap, isTrue);
      expect(p0.plainText, 'The quick brown fox.');
      expect(p0.segments[0].text, 'T');
      expect(p0.segments[0].isDropCap, isTrue);
      expect(p0.segments[1].text, 'he quick brown fox.');
      expect(p0.segments[1].isDropCap, isFalse);

      final p1 = nodes[1] as ParagraphNode;
      expect(p1.hasDropCap, isTrue);
      expect(p1.plainText, 'In the beginning.');
      expect(p1.segments[0].isDropCap, isTrue);

      final p2 = nodes[2] as ParagraphNode;
      expect(p2.hasDropCap, isTrue);
      expect(p2.plainText, 'When daylight broke.');
      expect(p2.segments[0].isDropCap, isTrue);

      final p3 = nodes[3] as ParagraphNode;
      expect(p3.hasDropCap, isTrue);
      expect(p3.plainText, '“Alice opened the door.');
      expect(p3.segments[0].text, '“A');
      expect(p3.segments[0].isDropCap, isTrue);
      expect(p3.segments[1].text, 'lice opened the door.');
    });

    test('detects external cssTexts drop-cap rules and opening bold-letter heuristic safely', () {
      const htmlWithExternalCss = '''
<html>
  <body>
    <h2>Chapter One</h2>
    <p class="first-para">Once upon a time.</p>
  </body>
</html>
''';
      const externalCss =
          'h2 + p.first-para::first-letter { font-size: 3.2em; float: left; }';
      final cssNodes = EpubParser.parseChapterHtml(
        htmlWithExternalCss,
        null,
        cssTexts: const [externalCss],
      );
      expect(cssNodes.length, 2);
      final opener = cssNodes[1] as ParagraphNode;
      expect(opener.hasDropCap, isTrue);
      expect(opener.plainText, 'Once upon a time.');
      expect(opener.segments.first.text, 'O');
      expect(opener.segments.first.isDropCap, isTrue);

      // Opening <b>T</b>he fallback promotes single-letter bold prefix attached to a word,
      // but does NOT promote standalone bold words like <b>I</b> went or mid-chapter <b>T</b>he.
      const boldFallbackHtml = '''
<html>
  <body>
    <h1>Prologue</h1>
    <p><b>T</b>he wind howled across the moor.</p>
    <p><b>T</b>he second paragraph stays normal.</p>
  </body>
</html>
''';
      final boldNodes = EpubParser.parseChapterHtml(boldFallbackHtml, null);
      final firstP = boldNodes[1] as ParagraphNode;
      final secondP = boldNodes[2] as ParagraphNode;
      expect(firstP.hasDropCap, isTrue);
      expect(firstP.plainText, 'The wind howled across the moor.');
      expect(secondP.hasDropCap, isFalse);

      const nonDropCapHtml = '<p><b>I</b> went to the market.</p>';
      final nonDropNodes = EpubParser.parseChapterHtml(nonDropCapHtml, null);
      expect((nonDropNodes.first as ParagraphNode).hasDropCap, isFalse);
    });
  });

  group('EpubService & DocumentExtractor Integration Tests', () {
    final epubFile = File('test_assets/alice.epub');
    final pdfFile = File('test_assets/sample.pdf');

    test(
      'EpubService extracts metadata, cover, and TOC from alice.epub',
      () async {
        if (!epubFile.existsSync()) return;

        final meta = await EpubService.instance.extractMetadata(epubFile.path);
        expect(meta.title, contains('Alice'));
        expect(meta.author, contains('Lewis Carroll'));
        expect(meta.pageCount, greaterThan(0));
        expect(meta.hasCover, isTrue);

        final toc = await EpubService.instance.extractTableOfContents(
          epubFile.path,
        );
        expect(toc, isNotEmpty);
        expect(toc.first.title, isNotEmpty);
        expect(toc.any((t) => t.title.contains('Rabbit-Hole')), isTrue);
      },
    );

    test('EpubService extracts chapter AST nodes and plain text without synthetic wraps', () async {
      if (!epubFile.existsSync()) return;

      final nodes = await EpubService.instance.extractChapterNodes(
        epubFile.path,
        3,
      );
      expect(nodes, isNotEmpty);
      expect(nodes.any((n) => n is HeadingNode), isTrue);
      expect(nodes.any((n) => n is ParagraphNode), isTrue);

      final page = await EpubService.instance.extractPageText(epubFile.path, 3);
      expect(page.plainText, contains('Down the Rabbit-Hole'));
      expect(page.plainText, contains('Alice was beginning to get very tired'));
    });

    test('DocumentExtractor routes .epub to EpubService and .pdf to MuPdfDocumentService', () async {
      if (!epubFile.existsSync() || !pdfFile.existsSync()) return;

      final epubMeta = await DocumentExtractor.extractMetadata(epubFile.path);
      expect(epubMeta.title, contains('Alice'));

      final pdfMeta = await DocumentExtractor.extractMetadata(pdfFile.path);
      expect(pdfMeta.pageCount, greaterThan(0));
    });
  });
}
