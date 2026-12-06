import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/features/library/services/document_ingestion_service.dart';
import 'package:kawi/features/reader/services/epub_service.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class MockPathProviderPlatform extends PathProviderPlatform {
  @override
  Future<String?> getApplicationDocumentsPath() async {
    final dir = Directory.systemTemp.createTempSync('kawi_test_');
    return dir.path;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late DocumentIngestionService service;

  setUp(() {
    PathProviderPlatform.instance = MockPathProviderPlatform();
    db = AppDatabase(NativeDatabase.memory());
    service = DocumentIngestionService(db);
  });

  tearDown(() async {
    await db.close();
  });

  test('ingests sample epub and pdf files into database', () async {
    final epubFile = File('test_assets/alice.epub');
    final pdfFile = File('test_assets/sample.pdf');

    if (!epubFile.existsSync() || !pdfFile.existsSync()) {
      return;
    }

    final docs = await service.ingestFiles([epubFile.path, pdfFile.path]);
    expect(docs.length, 2);

    final storedDocs = await db.watchAllDocuments().first;
    expect(storedDocs.length, 2);

    final epubDoc = storedDocs.firstWhere((d) => d.format == 'epub');
    expect(epubDoc.title, contains('Alice'));
    expect(epubDoc.pageCount, greaterThan(0));
    expect(File(epubDoc.filePath).existsSync(), isTrue);

    final pdfDoc = storedDocs.firstWhere((d) => d.format == 'pdf');
    expect(pdfDoc.pageCount, greaterThan(0));
    expect(File(pdfDoc.filePath).existsSync(), isTrue);
  });

  test('ingestion is idempotent for duplicate files', () async {
    final pdfFile = File('test_assets/sample.pdf');
    if (!pdfFile.existsSync()) return;

    final first = await service.ingestSingleFile(pdfFile);
    final second = await service.ingestSingleFile(pdfFile);

    expect(first?.id, second?.id);
    final stored = await db.watchAllDocuments().first;
    expect(stored.length, 1);
  });

  test(
    'ingests files and automatically assigns them to shelf if shelfId provided',
    () async {
      final pdfFile = File('test_assets/sample.pdf');
      if (!pdfFile.existsSync()) return;

      await db.insertShelf(
        ShelvesCompanion.insert(
          id: 'shelf-fantasy',
          name: 'Fantasy',
          createdAt: DateTime.now(),
        ),
      );

      final docs = await service.ingestFiles([
        pdfFile.path,
      ], shelfId: 'shelf-fantasy');
      expect(docs.length, 1);

      final shelfDocs = await db.watchDocumentsInShelf('shelf-fantasy').first;
      expect(shelfDocs.length, 1);
      expect(shelfDocs.first.id, docs.first.id);
    },
  );

  test(
    'selfHealLibraryMetadata and duplicate re-ingestion repair stale EPUB pageCount',
    () async {
      EpubService.clearCache();
      final tempDir = await Directory.systemTemp.createTemp('kawi_heal_meta_');
      addTearDown(() async {
        EpubService.clearCache();
        if (tempDir.existsSync()) {
          await tempDir.delete(recursive: true);
        }
      });

      final archive = Archive();
      void addText(String name, String text) {
        final bytes = utf8.encode(text);
        archive.addFile(ArchiveFile(name, bytes.length, bytes));
      }

      addText('META-INF/container.xml', '''<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="EPUB/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>''');
      addText('EPUB/content.opf', '''<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>Nested Heal Book</dc:title>
  </metadata>
  <manifest>
    <item id="nav" href="toc.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="p1" href="part1.xhtml" media-type="application/xhtml+xml"/>
    <item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
    <item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
    <item id="c3" href="ch3.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine>
    <itemref idref="p1"/>
    <itemref idref="c1"/>
    <itemref idref="c2"/>
    <itemref idref="c3"/>
  </spine>
</package>''');
      addText('EPUB/toc.xhtml', '''<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
  <head><title>Contents</title></head>
  <body>
    <nav epub:type="toc">
      <ol>
        <li>
          <a href="part1.xhtml">Part 1</a>
          <ol>
            <li><a href="ch1.xhtml">Ch 1</a></li>
            <li><a href="ch2.xhtml">Ch 2</a></li>
            <li><a href="ch3.xhtml">Ch 3</a></li>
          </ol>
        </li>
      </ol>
    </nav>
  </body>
</html>''');
      final chapterWords = List.filled(275, 'word').join(' ');
      addText('EPUB/part1.xhtml', '<html><body><h1>Part 1</h1><p>$chapterWords</p></body></html>');
      addText('EPUB/ch1.xhtml', '<html><body><p>One $chapterWords</p></body></html>');
      addText('EPUB/ch2.xhtml', '<html><body><p>Two $chapterWords</p></body></html>');
      addText('EPUB/ch3.xhtml', '<html><body><p>Three $chapterWords</p></body></html>');

      final epubFile = File('${tempDir.path}/nested_heal.epub');
      epubFile.writeAsBytesSync(ZipEncoder().encode(archive));

      final ingested = await service.ingestSingleFile(epubFile);
      expect(ingested, isNotNull);
      expect(ingested!.pageCount, 5);

      // Simulate a previously truncated DB row (pageCount = 1)
      await db.updateDocumentPageCount(ingested.id, 1);
      expect((await db.getDocumentById(ingested.id))!.pageCount, 1);

      await service.selfHealLibraryMetadata();
      expect((await db.getDocumentById(ingested.id))!.pageCount, 5);

      // Also verify re-import reconciles stale DB pageCount
      await db.updateDocumentPageCount(ingested.id, 1);
      final reingested = await service.ingestSingleFile(epubFile);
      expect(reingested!.pageCount, 5);
    },
  );
}
