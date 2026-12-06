import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/features/reader/services/epub_parser.dart';
import 'package:kawi/features/reader/services/epub_service.dart';
import 'package:kawi/features/reader/services/epub_xml_sanitizer.dart';
import 'package:xml/xml.dart' as xml;

void main() {
  group('EpubXmlSanitizer & resilient EPUB parsing', () {
    test('sanitizeXml strips BOM, leading whitespace, and DOCTYPE', () {
      const raw = '''
\uFEFF   <?xml version="1.0" encoding="utf-8"?>
<!DOCTYPE ncx PUBLIC "-//NISO//DTD ncx 2005-1//EN" "http://www.daisy.org/z3986/2005/ncx-2005-1.dtd">
<ncx><docTitle><text>Hello</text></docTitle></ncx>
''';
      final sanitized = EpubXmlSanitizer.sanitizeXml(raw);
      expect(sanitized.startsWith('<?xml'), isTrue);
      expect(sanitized.contains('DOCTYPE'), isFalse);

      final doc = EpubXmlSanitizer.parseXmlResilient(raw);
      expect(doc.findAllElements('text').single.innerText, 'Hello');
      expect(doc.rootElement.name.local, 'ncx');
    });

    test('sanitizeXml converts HTML named entities and escapes bare &', () {
      const raw =
          '<package><metadata><title>Pride & Prejudice &mdash; Vol.&nbsp;1 &rsquo;Edition&rdquo;</title></metadata></package>';
      final doc = EpubXmlSanitizer.parseXmlResilient(raw);
      final title = doc.findAllElements('title').single.innerText;
      expect(title, contains('Pride & Prejudice'));
      expect(title, contains('\u2014'));
      expect(title, contains('\u00A0'));
      expect(title, contains('\u2019Edition\u201D'));
    });

    test('parseXmlResilient falls back to HTML DOM for malformed XHTML', () {
      const brokenXhtml =
          '<html><body><nav epub:type="toc"><ol><li><a href="ch1.xhtml">Chapter 1</a><br><li><a href="ch2.xhtml">Chapter 2</a></ol></nav></body></html>';
      final doc = EpubXmlSanitizer.parseXmlResilient(brokenXhtml);
      final links = doc.findAllElements('a').toList();
      expect(links.length, 2);
      expect(links[0].innerText, 'Chapter 1');
      expect(links[1].innerText, 'Chapter 2');
    });

    test('EpubParser.openBook opens Project Gutenberg-style EPUB with quirks', () async {
      final archive = Archive();

      const mimetype = 'application/epub+zip';
      archive.addFile(
        ArchiveFile('mimetype', mimetype.length, utf8.encode(mimetype)),
      );

      const containerXml =
          '\uFEFF  <?xml version="1.0"?>'
          '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">'
          '<rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>'
          '</container>';
      archive.addFile(
        ArchiveFile(
          'META-INF/container.xml',
          containerXml.length,
          utf8.encode(containerXml),
        ),
      );

      const opfXml =
          '\uFEFF<?xml version="1.0" encoding="utf-8"?>'
          '<!DOCTYPE package SYSTEM "http://example.com/opf.dtd">'
          '<package xmlns="http://www.idpf.org/2007/opf" unique-identifier="uid" version="2.0">'
          '<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">'
          '<dc:title>Sense & Sensibility &mdash; PG</dc:title>'
          '<dc:creator>Jane Austen</dc:creator>'
          '<dc:identifier id="uid">pg-161</dc:identifier>'
          '</metadata>'
          '<manifest>'
          '<item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>'
          '<item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>'
          '</manifest>'
          '<spine toc="ncx"><itemref idref="ch1"/></spine>'
          '</package>';
      final opfBytes = utf8.encode(opfXml);
      archive.addFile(
        ArchiveFile('OEBPS/content.opf', opfBytes.length, opfBytes),
      );

      const ncxXml =
          '<?xml version="1.0" encoding="utf-8"?>'
          '<!DOCTYPE ncx PUBLIC "-//NISO//DTD ncx 2005-1//EN" "ncx.dtd">'
          '<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">'
          '<head><meta name="dtb:uid" content="pg-161"/></head>'
          '<docTitle><text>Sense &amp; Sensibility</text></docTitle>'
          '<navMap><navPoint id="np-1" playOrder="1"><navLabel><text>Chapter&nbsp;1</text></navLabel><content src="ch1.xhtml"/></navPoint></navMap>'
          '</ncx>';
      final ncxBytes = utf8.encode(ncxXml);
      archive.addFile(
        ArchiveFile('OEBPS/toc.ncx', ncxBytes.length, ncxBytes),
      );

      const ch1Html =
          '<html xmlns="http://www.w3.org/1999/xhtml"><body><p>Hello&nbsp;&mdash;&nbsp;world!</p></body></html>';
      final ch1Bytes = utf8.encode(ch1Html);
      archive.addFile(
        ArchiveFile('OEBPS/ch1.xhtml', ch1Bytes.length, ch1Bytes),
      );

      final epubBytes = Uint8List.fromList(ZipEncoder().encode(archive));
      final bookRef = await EpubParser.openBook(epubBytes);

      expect(bookRef.Title, contains('Sense & Sensibility'));
      expect(bookRef.Author, 'Jane Austen');
    });

    test(
      'EpubParser and EpubService open Project Gutenberg EPUB3 without spine toc and preserve uncompressed mimetype',
      () async {
        EpubService.clearCache();
        final tempDir = await Directory.systemTemp.createTemp('kawi_pg_epub3_');
        addTearDown(() async {
          EpubService.clearCache();
          if (tempDir.existsSync()) {
            await tempDir.delete(recursive: true);
          }
        });

        final archive = Archive();
        const mimetype = 'application/epub+zip';
        archive.addFile(
          ArchiveFile.noCompress('mimetype', mimetype.length, utf8.encode(mimetype)),
        );

        const containerXml =
            '<?xml version="1.0"?>'
            '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">'
            '<rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>'
            '</container>';
        archive.addFile(
          ArchiveFile(
            'META-INF/container.xml',
            containerXml.length,
            utf8.encode(containerXml),
          ),
        );

        // EPUB 3 OPF with NO spine toc attribute and NO toc.ncx file
        const opfXml =
            '<?xml version="1.0" encoding="utf-8"?>'
            '<package xmlns="http://www.idpf.org/2007/opf" unique-identifier="uid" version="3.0">'
            '<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">'
            '<dc:title>PG EPUB3 &mdash; Demo</dc:title>'
            '<dc:creator>Project Gutenberg</dc:creator>'
            '<dc:identifier id="uid">pg-48320</dc:identifier>'
            '</metadata>'
            '<manifest>'
            '<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>'
            '<item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>'
            '<item id="img1" href="cover.jpg" media-type="image/jpeg"/>'
            '</manifest>'
            '<spine><itemref idref="ch1"/></spine>'
            '</package>';
        final opfBytes = utf8.encode(opfXml);
        archive.addFile(
          ArchiveFile('OEBPS/content.opf', opfBytes.length, opfBytes),
        );

        const navXhtml =
            '\uFEFF<?xml version="1.0" encoding="utf-8"?>'
            '<!DOCTYPE html>'
            '<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">'
            '<body><nav epub:type="toc"><ol>'
            '<li><a href="ch1.xhtml">Chapter&nbsp;I &mdash; Adventure</a></li>'
            '</ol></nav></body></html>';
        final navBytes = utf8.encode(navXhtml);
        archive.addFile(
          ArchiveFile('OEBPS/nav.xhtml', navBytes.length, navBytes),
        );

        const ch1Xhtml =
            '<?xml version="1.0" encoding="utf-8"?>'
            '<!DOCTYPE html>'
            '<html xmlns="http://www.w3.org/1999/xhtml">'
            '<body><h1>Chapter I</h1><p>Mr. Holmes &amp; Dr. Watson&rsquo;s case.</p><img src="cover.jpg"/></body></html>';
        final ch1Bytes = utf8.encode(ch1Xhtml);
        archive.addFile(
          ArchiveFile('OEBPS/ch1.xhtml', ch1Bytes.length, ch1Bytes),
        );
        archive.addFile(
          ArchiveFile('OEBPS/cover.jpg', 4, [0xFF, 0xD8, 0xFF, 0xE0]),
        );

        final epubBytes = Uint8List.fromList(ZipEncoder().encode(archive));

        final sanitized = EpubXmlSanitizer.sanitizeEpubArchiveBytes(epubBytes);
        final decoded = ZipDecoder().decodeBytes(sanitized);
        expect(decoded.files.first.name, 'mimetype');
        expect(decoded.files.first.compression, CompressionType.none);
        expect(
          decoded.files.any((f) => f.name == 'OEBPS/kawi_toc.ncx'),
          isTrue,
        );

        final epubFile = File('${tempDir.path}/pg_epub3.epub')
          ..writeAsBytesSync(epubBytes);

        final cached = await EpubService.instance.openEpub(epubFile.path);
        expect(cached.metadata?.title, contains('PG EPUB3'));
        expect(cached.toc, isNotEmpty);
        expect(cached.toc!.first.title, contains('Chapter'));
        expect(cached.chapterNodes[0], isNotEmpty);
      },
    );

    test('EpubParser.openBook throws clear FormatException on truncated ZIP', () async {
      final truncated = Uint8List.fromList([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00]);
      await expectLater(
        () => EpubParser.openBook(truncated),
        throwsA(isA<FormatException>()),
      );

      final fixtureFile = File('tmp/pg48320-images-3.epub');
      if (fixtureFile.existsSync()) {
        final bytes = fixtureFile.readAsBytesSync();
        await expectLater(
          () => EpubParser.openBook(bytes),
          throwsA(isA<FormatException>()),
        );
      }
    });
  });
}
