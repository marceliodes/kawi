import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/utils/bmp_encoder.dart';
import 'package:kawi/features/reader/models/document_models.dart';
import 'package:kawi/features/reader/services/fb2_document_service.dart';
import 'package:kawi/features/reader/services/markdown_document_service.dart';
import 'package:kawi/features/reader/services/plain_text_document_service.dart';

void main() {
  group('PlainTextParser (.txt)', () {
    test('decodes UTF-8 with BOM, derives filename title, normalizes paragraphs, and estimates pages', () {
      final words = List.filled(540, 'story').join(' ');
      final raw = '\uFEFFFirst line wrapped\r\nacross two lines.\r\n\r\n$words';
      final bytes = Uint8List.fromList(utf8.encode(raw));

      final parsed = PlainTextParser.parseBytes(
        bytes,
        filePath: '/library/My Great Novel.txt',
      );

      expect(parsed.metadata.title, 'My Great Novel');
      expect(parsed.metadata.pageCount, 2);
      expect(parsed.metadata.chapterCount, 1);
      expect(parsed.toc.length, 1);
      expect(parsed.toc.first.title, 'My Great Novel');

      final firstPara = parsed.chapters.first.first as ParagraphNode;
      expect(firstPara.plainText, 'First line wrapped across two lines.');
    });

    test('falls back safely to Latin-1 for non-UTF-8 text files', () {
      final latin1Bytes = Uint8List.fromList(latin1.encode('Caf\u00E9 na\u00EFve r\u00E9sum\u00E9.'));
      final parsed = PlainTextParser.parseBytes(
        latin1Bytes,
        filePath: '/library/latin.txt',
      );

      final para = parsed.chapters.first.first as ParagraphNode;
      expect(para.plainText, 'Café naïve résumé.');
    });

    test('splits oversized single-block files and chunks large texts into sections', () {
      final hugeSingleBlock = List.generate(
        80,
        (i) => 'Sentence number $i has enough words to fill a long line cleanly.',
      ).join(' ');
      final largeParagraphs = List.generate(
        40,
        (i) => List.filled(100, 'word$i').join(' '),
      ).join('\n\n');

      final blockParsed = PlainTextParser.parseBytes(
        Uint8List.fromList(utf8.encode(hugeSingleBlock)),
        filePath: '/library/wall.txt',
      );
      expect(blockParsed.chapters.first.length, greaterThan(1));

      final multiSection = PlainTextParser.parseBytes(
        Uint8List.fromList(utf8.encode(largeParagraphs)),
        filePath: '/library/long.txt',
      );
      expect(multiSection.chapters.length, greaterThan(1));
      expect(multiSection.toc.length, multiSection.chapters.length);
      expect(multiSection.toc.first.title, 'Section 1');
    });
  });

  group('MarkdownParser (.md)', () {
    test('derives title from H1, builds nested #/##/### TOC, and parses semantic blocks', () async {
      const md = '''---
title: Ignored Frontmatter
---
# The Pragmatic Reader

Introductory **bold**, *italic*, `inlineCode`, and [a link](https://example.com).

## Chapter One

> A memorable quote across
> two lines.

- First bullet item
- Second bullet item

### Subsection 1.1

```dart
void main() {
  print('hello');
}
```

## Chapter Two

Final paragraph with snake_case_identifier intact and ~~old~~ text.
''';
      final tempDir = await Directory.systemTemp.createTemp('kawi_md_test_');
      addTearDown(() async {
        MarkdownDocumentService.clearCache();
        if (tempDir.existsSync()) await tempDir.delete(recursive: true);
      });

      final mdFile = File('${tempDir.path}/fallback_name.md');
      mdFile.writeAsStringSync(md);

      final meta = await MarkdownDocumentService.instance.extractMetadata(
        mdFile.path,
      );
      expect(meta.title, 'The Pragmatic Reader');
      expect(meta.pageCount, greaterThanOrEqualTo(1));
      expect(meta.chapterCount, 3);

      final toc = await MarkdownDocumentService.instance.extractTableOfContents(
        mdFile.path,
      );
      expect(toc.length, 1);
      expect(toc.first.title, 'The Pragmatic Reader');
      expect(toc.first.children.length, 2);
      expect(toc.first.children[0].title, 'Chapter One');
      expect(toc.first.children[0].pageIndex, 1);
      expect(toc.first.children[0].children.single.title, 'Subsection 1.1');
      expect(toc.first.children[1].title, 'Chapter Two');
      expect(toc.first.children[1].pageIndex, 2);

      // Verify fragment resolution jumps to exact Subsection 1.1 node index
      final subFrag = toc.first.children[0].children.single.fragment!;
      final subIdx = await MarkdownDocumentService.instance
          .resolveFragmentParagraphIndex(mdFile.path, 1, subFrag);
      expect(subIdx, isNotNull);

      final ch0 = await MarkdownDocumentService.instance.extractChapterNodes(
        mdFile.path,
        0,
      );
      final ch1 = await MarkdownDocumentService.instance.extractChapterNodes(
        mdFile.path,
        1,
      );
      expect(ch1[subIdx!], isA<HeadingNode>());
      expect((ch1[subIdx] as HeadingNode).plainText, 'Subsection 1.1');

      final introPara = ch0[1] as ParagraphNode;
      expect(introPara.segments.any((s) => s.isBold && s.text == 'bold'), isTrue);
      expect(
        introPara.segments.any((s) => s.isItalic && s.text == 'italic'),
        isTrue,
      );
      expect(
        introPara.segments.any((s) => s.isCode && s.text == 'inlineCode'),
        isTrue,
      );
      expect(
        introPara.segments.any(
          (s) => s.href == 'https://example.com' && s.text == 'a link',
        ),
        isTrue,
      );

      final quoteNode = ch1.whereType<ParagraphNode>().firstWhere(
        (n) => n.isBlockquote,
      );
      expect(quoteNode.plainText, 'A memorable quote across two lines.');

      final codeNode = ch1.whereType<ParagraphNode>().firstWhere(
        (n) => n.isCodeBlock,
      );
      expect(codeNode.plainText, contains("print('hello');"));

      final ch2 = await MarkdownDocumentService.instance.extractChapterNodes(
        mdFile.path,
        2,
      );
      final finalPara = ch2.whereType<ParagraphNode>().last;
      expect(finalPara.plainText, contains('snake_case_identifier'));
    });

    test('falls back to filename when no H1 heading exists', () {
      const md = 'Just a paragraph without headings.';
      final parsed = MarkdownParser.parseBytes(
        Uint8List.fromList(utf8.encode(md)),
        filePath: '/docs/Meeting Notes.md',
      );
      expect(parsed.metadata.title, 'Meeting Notes');
      expect(parsed.toc.single.title, 'Meeting Notes');
    });
  });

  group('Fb2Parser (.fb2)', () {
    test('extracts metadata, embedded base64 cover, nested TOC, epigraph, cite, poem, and handles quirky entities', () async {
      final coverBmp = BmpEncoder.encodeRgba(
        Uint8List.fromList([200, 100, 50, 255, 200, 100, 50, 255, 200, 100, 50, 255, 200, 100, 50, 255]),
        2,
        2,
      );
      final coverB64 = base64.encode(coverBmp);

      final fb2Xml = '''<?xml version="1.0" encoding="utf-8"?>
<FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0" xmlns:l="http://www.w3.org/1999/xlink">
  <description>
    <title-info>
      <book-title>The FB2 Chronicle &amp; Tales</book-title>
      <author>
        <first-name>Ada</first-name>
        <last-name>Lovelace</last-name>
      </author>
      <coverpage>
        <image l:href="#cover.bmp"/>
      </coverpage>
    </title-info>
  </description>
  <body>
    <section>
      <title><p>Chapter One</p></title>
      <epigraph>
        <p>Knowledge &mdash; power &nbsp; and curiosity & bare ampersand.</p>
        <text-author>F. Bacon</text-author>
      </epigraph>
      <p>First <emphasis>italic</emphasis> and <strong>bold</strong> paragraph.</p>
      <cite><p>Quoted thought here.</p></cite>
      <poem>
        <title><p>Verse</p></title>
        <stanza>
          <v>Line one of verse</v>
          <v>Line two of verse</v>
        </stanza>
      </poem>
      <section>
        <title><p>Nested Section</p></title>
        <p>Inside nested section.</p>
      </section>
    </section>
    <section>
      <title><p>Chapter Two</p></title>
      <p>Second chapter content.</p>
    </section>
  </body>
  <binary id="cover.bmp" content-type="image/bmp">$coverB64</binary>
</FictionBook>''';

      final tempDir = await Directory.systemTemp.createTemp('kawi_fb2_test_');
      addTearDown(() async {
        Fb2DocumentService.clearCache();
        if (tempDir.existsSync()) await tempDir.delete(recursive: true);
      });

      final fb2File = File('${tempDir.path}/chronicle.fb2');
      fb2File.writeAsStringSync(fb2Xml);

      final meta = await Fb2DocumentService.instance.extractMetadata(
        fb2File.path,
      );
      expect(meta.title, 'The FB2 Chronicle & Tales');
      expect(meta.author, 'Ada Lovelace');
      expect(meta.chapterCount, 2);
      expect(meta.pageCount, greaterThanOrEqualTo(1));

      final extractedCover = await Fb2DocumentService.instance.extractCoverBytes(
        fb2File.path,
      );
      expect(extractedCover, equals(coverBmp));

      final toc = await Fb2DocumentService.instance.extractTableOfContents(
        fb2File.path,
      );
      expect(toc.length, 2);
      expect(toc[0].title, 'Chapter One');
      expect(toc[0].children.single.title, 'Nested Section');
      expect(toc[1].title, 'Chapter Two');

      final nestedFrag = toc[0].children.single.fragment!;
      final nestedIdx = await Fb2DocumentService.instance
          .resolveFragmentParagraphIndex(fb2File.path, 0, nestedFrag);
      expect(nestedIdx, isNotNull);

      final ch0 = await Fb2DocumentService.instance.extractChapterNodes(
        fb2File.path,
        0,
      );
      expect(
        ch0.whereType<ParagraphNode>().any(
          (p) => p.isBlockquote && p.plainText.contains('Knowledge — power'),
        ),
        isTrue,
      );
      expect(
        ch0.whereType<ParagraphNode>().any(
          (p) => p.isBlockquote && p.plainText.contains('Line one of verse'),
        ),
        isTrue,
      );
      expect(
        ch0.whereType<ParagraphNode>().any(
          (p) => p.isBlockquote && p.plainText == 'Quoted thought here.',
        ),
        isTrue,
      );
    });

    test('throws DocumentImportException for corrupt or non-FB2 XML', () {
      expect(
        () => Fb2Parser.parseBytes(
          Uint8List.fromList(utf8.encode('not an fb2 file at all')),
          filePath: '/tmp/broken.fb2',
        ),
        throwsA(isA<DocumentImportException>()),
      );
    });
  });
}
