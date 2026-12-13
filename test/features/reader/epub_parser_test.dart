import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/features/reader/models/document_models.dart';
import 'package:kawi/features/reader/models/search_models.dart';
import 'package:kawi/features/reader/services/book_search_engine.dart';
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
        expect(meta.chapterCount, 14);
        expect(meta.pageCount, greaterThan(50));
        expect(meta.hasCover, isTrue);

        final toc = await EpubService.instance.extractTableOfContents(
          epubFile.path,
        );
        expect(toc, isNotEmpty);
        expect(toc.first.title, isNotEmpty);
        final rabbitHole = toc.firstWhere(
          (t) => t.title.contains('Rabbit-Hole'),
        );
        expect(rabbitHole.pageIndex, 2);
        final pgLicense = toc.firstWhere(
          (t) => t.title.contains('GUTENBERG'),
        );
        expect(pgLicense.pageIndex, 13);
        expect(pgLicense.fragment, 'pg-footer-heading');
      },
    );

    test('EpubService extracts chapter AST nodes and plain text without synthetic wraps', () async {
      if (!epubFile.existsSync()) return;

      final nodes = await EpubService.instance.extractChapterNodes(
        epubFile.path,
        2,
      );
      expect(nodes, isNotEmpty);
      expect(nodes.any((n) => n is HeadingNode), isTrue);
      expect(nodes.any((n) => n is ParagraphNode), isTrue);

      final page = await EpubService.instance.extractPageText(epubFile.path, 2);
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

  group('Multi-level Nested TOC & OPF Spine Regression Tests', () {
    late Directory tempDir;

    setUp(() async {
      EpubService.clearCache();
      tempDir = await Directory.systemTemp.createTemp('kawi_nested_epub_test_');
    });

    tearDown(() async {
      EpubService.clearCache();
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    String writeZip(String fileName, Map<String, List<int>> files) {
      final archive = Archive();
      files.forEach((name, content) {
        archive.addFile(ArchiveFile(name, content.length, content));
      });
      final zipBytes = ZipEncoder().encode(archive);
      final file = File('${tempDir.path}/$fileName');
      file.writeAsBytesSync(zipBytes);
      return file.path;
    }

    test(
      'EPUB 3 nested TOC preserves hierarchy, resolves all spine items (including non-TOC and linear="no"), resolves #fragment anchors, and searches deep chapters',
      () async {
        final epubPath = writeZip('nested_epub3.epub', {
          'META-INF/container.xml': utf8.encode('''<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="epub/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>'''),
          'epub/content.opf': utf8.encode('''<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>Nested Chronicles</dc:title>
    <dc:creator>Test Author</dc:creator>
  </metadata>
  <manifest>
    <item id="toc" href="toc.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="cover" href="text/cover.xhtml" media-type="application/xhtml+xml"/>
    <item id="half" href="text/halftitle.xhtml" media-type="application/xhtml+xml"/>
    <item id="book1" href="text/book-1.xhtml" media-type="application/xhtml+xml"/>
    <item id="part1" href="text/part-1.xhtml" media-type="application/xhtml+xml"/>
    <item id="ch1" href="text/ch-1.xhtml" media-type="application/xhtml+xml"/>
    <item id="ch2" href="text/ch-2.xhtml" media-type="application/xhtml+xml"/>
    <item id="ch3" href="text/ch-3.xhtml" media-type="application/xhtml+xml"/>
    <item id="interlude" href="text/interlude.xhtml" media-type="application/xhtml+xml"/>
    <item id="appendix" href="text/appendix.xhtml" media-type="application/xhtml+xml"/>
    <item id="endnotes" href="text/endnotes.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine>
    <itemref idref="cover"/>
    <itemref idref="half"/>
    <itemref idref="book1"/>
    <itemref idref="part1"/>
    <itemref idref="ch1"/>
    <itemref idref="ch2"/>
    <itemref idref="ch3"/>
    <itemref idref="interlude"/>
    <itemref idref="appendix"/>
    <itemref idref="endnotes" linear="no"/>
  </spine>
</package>'''),
          'epub/toc.xhtml': utf8.encode('''<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
  <head><title>Contents</title></head>
  <body>
    <nav epub:type="toc">
      <ol>
        <li><a href="text/cover.xhtml">Cover</a></li>
        <li>
          <a href="text/halftitle.xhtml">Nested Chronicles</a>
          <ol>
            <li>
              <a href="text/book-1.xhtml">Book I</a>
              <ol>
                <li>
                  <a href="text/part-1.xhtml">Part I: 1805</a>
                  <ol>
                    <li><a href="text/ch-1.xhtml">I</a></li>
                    <li><a href="text/ch-2.xhtml">II</a></li>
                    <li><a href="text/ch-3.xhtml">III</a></li>
                  </ol>
                </li>
              </ol>
            </li>
          </ol>
        </li>
        <li>
          <a href="text/appendix.xhtml#sec-a">Appendix A</a>
          <ol>
            <li><a href="text/appendix.xhtml#sec-b">Appendix B</a></li>
          </ol>
        </li>
        <li><a href="text/endnotes.xhtml">Endnotes</a></li>
      </ol>
    </nav>
  </body>
</html>'''),
          'epub/text/cover.xhtml': utf8.encode('<html><body><h1>Cover</h1></body></html>'),
          'epub/text/halftitle.xhtml': utf8.encode('<html><body><h1>Nested Chronicles</h1></body></html>'),
          'epub/text/book-1.xhtml': utf8.encode('<html><body><h1>Book I</h1></body></html>'),
          'epub/text/part-1.xhtml': utf8.encode('<html><body><h2>Part I: 1805</h2></body></html>'),
          'epub/text/ch-1.xhtml': utf8.encode('<html><body><p>First nested chapter.</p></body></html>'),
          'epub/text/ch-2.xhtml': utf8.encode('<html><body><p>Second nested chapter with Pierreskeyword.</p></body></html>'),
          'epub/text/ch-3.xhtml': utf8.encode('<html><body><p>Third nested chapter.</p></body></html>'),
          'epub/text/interlude.xhtml': utf8.encode('<html><body><p>Unlisted spine interlude.</p></body></html>'),
          'epub/text/appendix.xhtml': utf8.encode('''<html><body>
<h2 id="sec-a">Section A</h2>
<p>First appendix paragraph.</p>
<h2 id="sec-b">Section B</h2>
<p>Second appendix paragraph.</p>
</body></html>'''),
          'epub/text/endnotes.xhtml': utf8.encode('<html><body><p>Endnote 1.</p></body></html>'),
        });

        // 1. Metadata reflects full 10-item OPF spine, not 4 top-level TOC items
        final meta = await EpubService.instance.extractMetadata(
          epubPath,
          includeCover: false,
        );
        expect(meta.chapterCount, 10);
        expect(meta.pageCount, 1);

        // 2. Full nested TOC hierarchy mapped to true spine indices + fragments
        final toc = await EpubService.instance.extractTableOfContents(epubPath);
        expect(toc.length, 4);
        expect(toc[0].title, 'Cover');
        expect(toc[0].pageIndex, 0);

        final halfTitle = toc[1];
        expect(halfTitle.title, 'Nested Chronicles');
        expect(halfTitle.pageIndex, 1);
        final book1 = halfTitle.children.single;
        expect(book1.title, 'Book I');
        expect(book1.pageIndex, 2);
        final part1 = book1.children.single;
        expect(part1.title, 'Part I: 1805');
        expect(part1.pageIndex, 3);
        expect(part1.children.map((c) => c.title).toList(), ['I', 'II', 'III']);
        expect(part1.children.map((c) => c.pageIndex).toList(), [4, 5, 6]);

        final appendixA = toc[2];
        expect(appendixA.pageIndex, 8);
        expect(appendixA.fragment, 'sec-a');
        final appendixB = appendixA.children.single;
        expect(appendixB.pageIndex, 8);
        expect(appendixB.fragment, 'sec-b');

        expect(toc[3].title, 'Endnotes');
        expect(toc[3].pageIndex, 9);

        // 3. Every spine item (including nested chapters, non-TOC interlude, linear="no" endnotes) is readable
        final ch2Page = await EpubService.instance.extractPageText(epubPath, 5);
        expect(ch2Page.plainText, contains('Pierreskeyword'));
        final interludePage = await EpubService.instance.extractPageText(epubPath, 7);
        expect(interludePage.plainText, contains('Unlisted spine interlude'));
        final endnotesPage = await EpubService.instance.extractPageText(epubPath, 9);
        expect(endnotesPage.plainText, contains('Endnote 1'));
        expect(EpubService.instance.getChapterByteSize(epubPath, 5), greaterThan(0));

        // 4. Fragment anchor resolution inside appendix.xhtml
        final secBNodeIndex = await EpubService.instance
            .resolveFragmentParagraphIndex(epubPath, 8, 'sec-b');
        expect(secBNodeIndex, 2);

        // 5. BookSearchEngine scans deep nested chapters & resolves nested chapter title
        final foundGroups = <SearchResultGroup>[];
        final searchDone = Completer<void>();
        await BookSearchEngine.startSearch(
          filePath: epubPath,
          query: const SearchQuery(query: 'Pierreskeyword'),
          onBatch: foundGroups.add,
          onProgress: (_, _) {},
          onComplete: (_, _) {
            if (!searchDone.isCompleted) searchDone.complete();
          },
          onError: (err) {
            if (!searchDone.isCompleted) searchDone.completeError(err);
          },
        );
        await searchDone.future.timeout(const Duration(seconds: 10));
        expect(foundGroups, isNotEmpty);
        expect(foundGroups.first.chapterIndex, 5);
        expect(foundGroups.first.chapterTitle, 'II');
      },
    );

    test('EPUB 2 nested NCX navMap maps all subchapters to OPF spine indices', () async {
      final epubPath = writeZip('nested_epub2.epub', {
        'META-INF/container.xml': utf8.encode('''<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>'''),
        'OEBPS/content.opf': utf8.encode('''<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="2.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>EPUB2 Nested</dc:title>
  </metadata>
  <manifest>
    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
    <item id="p1" href="part1.xhtml" media-type="application/xhtml+xml"/>
    <item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
    <item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine toc="ncx">
    <itemref idref="p1"/>
    <itemref idref="c1"/>
    <itemref idref="c2"/>
  </spine>
</package>'''),
        'OEBPS/toc.ncx': utf8.encode('''<?xml version="1.0" encoding="utf-8"?>
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
  <head><meta name="dtb:uid" content="id"/></head>
  <docTitle><text>EPUB2 Nested</text></docTitle>
  <navMap>
    <navPoint id="np1" playOrder="1">
      <navLabel><text>Part One</text></navLabel>
      <content src="part1.xhtml"/>
      <navPoint id="np2" playOrder="2">
        <navLabel><text>Chapter 1</text></navLabel>
        <content src="ch1.xhtml"/>
      </navPoint>
      <navPoint id="np3" playOrder="3">
        <navLabel><text>Chapter 2</text></navLabel>
        <content src="ch2.xhtml#start"/>
      </navPoint>
    </navPoint>
  </navMap>
</ncx>'''),
        'OEBPS/part1.xhtml': utf8.encode('<html><body><h1>Part One</h1></body></html>'),
        'OEBPS/ch1.xhtml': utf8.encode('<html><body><p>Body 1</p></body></html>'),
        'OEBPS/ch2.xhtml': utf8.encode('<html><body><h2 id="start">Body 2</h2></body></html>'),
      });

      final meta = await EpubService.instance.extractMetadata(
        epubPath,
        includeCover: false,
      );
      expect(meta.chapterCount, 3);
      expect(meta.pageCount, 1);

      final toc = await EpubService.instance.extractTableOfContents(epubPath);
      expect(toc.length, 1);
      expect(toc.first.pageIndex, 0);
      expect(toc.first.children.length, 2);
      expect(toc.first.children[0].pageIndex, 1);
      expect(toc.first.children[1].pageIndex, 2);
      expect(toc.first.children[1].fragment, 'start');
    });

    test('estimates realistic page count from word count rather than spine count', () async {
      final words1375 = List.filled(1375, 'word').join(' ');
      final epubPath = writeZip('word_count_estimate.epub', {
        'META-INF/container.xml': utf8.encode('''<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>'''),
        'OEBPS/content.opf': utf8.encode('''<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="uid">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>Long Novella</dc:title>
    <dc:identifier id="uid">novella-1</dc:identifier>
  </metadata>
  <manifest>
    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
    <item id="ch2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine toc="ncx">
    <itemref idref="ch1"/>
    <itemref idref="ch2"/>
  </spine>
</package>'''),
        'OEBPS/toc.ncx': utf8.encode('''<?xml version="1.0" encoding="utf-8"?>
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
  <head><meta name="dtb:uid" content="novella-1"/></head>
  <docTitle><text>Long Novella</text></docTitle>
  <navMap>
    <navPoint id="np1" playOrder="1"><navLabel><text>Ch 1</text></navLabel><content src="ch1.xhtml"/></navPoint>
    <navPoint id="np2" playOrder="2"><navLabel><text>Ch 2</text></navLabel><content src="ch2.xhtml"/></navPoint>
  </navMap>
</ncx>'''),
        'OEBPS/ch1.xhtml': utf8.encode('<html><body><p>$words1375</p></body></html>'),
        'OEBPS/ch2.xhtml': utf8.encode('<html><body><p>$words1375</p></body></html>'),
      });

      final meta = await EpubService.instance.extractMetadata(
        epubPath,
        includeCover: false,
      );
      expect(meta.chapterCount, 2);
      expect(meta.pageCount, 10);
    });
  });
}
