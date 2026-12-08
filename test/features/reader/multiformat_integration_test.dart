import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/database/database_provider.dart';
import 'package:kawi/core/theme/reader_theme.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';
import 'package:kawi/core/utils/bmp_encoder.dart';
import 'package:kawi/features/library/providers/library_provider.dart';
import 'package:kawi/features/library/services/document_ingestion_service.dart';
import 'package:kawi/features/library/widgets/book_card.dart';
import 'package:kawi/features/reader/models/document_models.dart';
import 'package:kawi/features/reader/models/reader_settings.dart';
import 'package:kawi/features/reader/providers/document_content_provider.dart';
import 'package:kawi/features/reader/providers/reader_settings_provider.dart';
import 'package:kawi/features/reader/screens/reader_screen.dart';
import 'package:kawi/features/reader/services/document_extractor.dart';
import 'package:kawi/features/reader/services/fb2_document_service.dart';
import 'package:kawi/features/reader/services/markdown_document_service.dart';
import 'package:kawi/features/reader/services/plain_text_document_service.dart';
import 'package:kawi/features/reader/widgets/pdf_page_sheet.dart';
import 'package:kawi/features/tts/providers/voice_manager_provider.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _TempPathProvider extends PathProviderPlatform {
  _TempPathProvider(this.rootPath);
  final String rootPath;

  @override
  Future<String?> getApplicationDocumentsPath() async => rootPath;
}

class _TestSettingsNotifier extends ReaderSettingsNotifier {
  _TestSettingsNotifier(this._initial);
  final ReaderSettings _initial;

  @override
  ReaderSettings build() => _initial;
}

Uint8List _buildMinimalBmp(int r, int g, int b) {
  return BmpEncoder.encodeRgba(
    Uint8List.fromList([r, g, b, 255, r, g, b, 255, r, g, b, 255, r, g, b, 255]),
    2,
    2,
  );
}

Uint8List _buildTestCbzBytes({int pages = 2}) {
  final archive = Archive();
  for (var i = 0; i < pages; i++) {
    final bmp = _buildMinimalBmp(50 + i * 40, 120, 200);
    archive.addFile(ArchiveFile('page_${i + 1}.bmp', bmp.length, bmp));
  }
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

Uint8List _buildMobiHeaderBytes({required int encryptionType}) {
  final bytes = Uint8List(120);
  // PalmDB type/creator 'BOOKMOBI' at offset 60..68
  bytes.setRange(60, 68, ascii.encode('BOOKMOBI'));
  final bd = ByteData.sublistView(bytes);
  bd.setUint16(76, 1); // numRecords = 1
  bd.setUint32(78, 86); // record 0 offset = 86
  bd.setUint16(86, 2); // PalmDOC compression = 2
  bd.setUint16(86 + 12, encryptionType);
  return bytes;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late AppDatabase db;
  late DocumentIngestionService ingestion;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('kawi_multiformat_');
    PathProviderPlatform.instance = _TempPathProvider(tempDir.path);
    db = AppDatabase(NativeDatabase.memory());
    ingestion = DocumentIngestionService(db);
  });

  tearDown(() async {
    PlainTextDocumentService.clearCache();
    MarkdownDocumentService.clearCache();
    Fb2DocumentService.clearCache();
    await db.close();
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('Multi-format Ingestion & Validation', () {
    test('ingests .txt, .md, and .fb2 (with cover) cleanly into database', () async {
      final txtFile = File('${tempDir.path}/notes.txt')
        ..writeAsStringSync('Hello plain text world.\n\nSecond paragraph.');
      final mdFile = File('${tempDir.path}/guide.md')
        ..writeAsStringSync('# Markdown Guide\n\nBody paragraph here.');

      final coverBmp = _buildMinimalBmp(180, 90, 40);
      final fb2File = File('${tempDir.path}/story.fb2')
        ..writeAsStringSync('''<?xml version="1.0" encoding="utf-8"?>
<FictionBook xmlns:l="http://www.w3.org/1999/xlink">
  <description>
    <title-info>
      <book-title>FB2 Story</book-title>
      <author><first-name>Jane</first-name><last-name>Doe</last-name></author>
      <coverpage><image l:href="#c1"/></coverpage>
    </title-info>
  </description>
  <body><section><title><p>One</p></title><p>Story text.</p></section></body>
  <binary id="c1" content-type="image/bmp">${base64.encode(coverBmp)}</binary>
</FictionBook>''');

      final docs = await ingestion.ingestFiles([
        txtFile.path,
        mdFile.path,
        fb2File.path,
      ]);

      expect(docs.length, 3);
      final txtDoc = docs.firstWhere((d) => d.format == 'txt');
      expect(txtDoc.title, 'notes');
      expect(txtDoc.pageCount, 1);

      final mdDoc = docs.firstWhere((d) => d.format == 'md');
      expect(mdDoc.title, 'Markdown Guide');
      expect(mdDoc.pageCount, 1);

      final fb2Doc = docs.firstWhere((d) => d.format == 'fb2');
      expect(fb2Doc.title, 'FB2 Story');
      expect(fb2Doc.author, 'Jane Doe');
      expect(fb2Doc.coverPath, isNotNull);
      expect(File(fb2Doc.coverPath!).existsSync(), isTrue);
    });

    test('ingests valid .cbz via MuPDF and extracts page count, cover, and image-only page content', () async {
      final cbzFile = File('${tempDir.path}/comic.cbz')
        ..writeAsBytesSync(_buildTestCbzBytes(pages: 2));

      final doc = await ingestion.ingestSingleFile(cbzFile);
      expect(doc, isNotNull);
      expect(doc!.format, 'cbz');
      expect(doc.pageCount, 2);
      expect(doc.coverPath, isNotNull);
      expect(File(doc.coverPath!).existsSync(), isTrue);

      final page0 = await DocumentExtractor.extractPageText(doc.filePath, 0);
      expect(page0.plainText, isEmpty);
      expect(page0.imageBytes, isNotNull);
      expect(page0.imageBytes, isNotEmpty);
    });

    test('rejects DRM-protected .mobi and corrupt fixed-layout/FB2 files gracefully without DB leftovers', () async {
      final drmMobi = File('${tempDir.path}/drm.mobi')
        ..writeAsBytesSync(_buildMobiHeaderBytes(encryptionType: 2));
      final corruptMobi = File('${tempDir.path}/bad.mobi')
        ..writeAsStringSync('not a mobi');
      final emptyCbz = File('${tempDir.path}/empty.cbz')
        ..writeAsBytesSync(
          ZipEncoder().encode(
            Archive()..addFile(ArchiveFile('readme.txt', 2, [65, 66])),
          ),
        );
      final corruptXps = File('${tempDir.path}/bad.xps')
        ..writeAsStringSync('not a zip');
      final corruptPdf = File('${tempDir.path}/bad.pdf')
        ..writeAsStringSync('not a pdf');
      final corruptFb2 = File('${tempDir.path}/bad.fb2')
        ..writeAsStringSync('not xml');

      for (final file in [
        drmMobi,
        corruptMobi,
        emptyCbz,
        corruptXps,
        corruptPdf,
        corruptFb2,
      ]) {
        await expectLater(
          ingestion.ingestSingleFile(file),
          throwsA(isA<DocumentImportException>()),
          reason: '${file.path} should throw DocumentImportException',
        );
      }

      await expectLater(
        ingestion.ingestSingleFile(
          drmMobi,
        ),
        throwsA(
          isA<DocumentImportException>().having(
            (e) => e.message,
            'message',
            contains('DRM-protected'),
          ),
        ),
      );

      final stored = await db.watchAllDocuments().first;
      expect(stored, isEmpty);
      final sandboxDocsDir = Directory('${tempDir.path}/kawi/documents');
      if (sandboxDocsDir.existsSync()) {
        expect(sandboxDocsDir.listSync(), isEmpty);
      }
    });
  });

  group('Multi-format Reader & Library Widget Behavior', () {
    testWidgets('Markdown document opens in reflowable ReaderCanvas with formatted blocks and no PDF sheet', (tester) async {
      final doc = await tester.runAsync(() async {
        final mdFile = File('${tempDir.path}/sample.md')
          ..writeAsStringSync('''# Hello Markdown

> Quoted wisdom.

```dart
final x = 1;
```
''');
        final ingested = await ingestion.ingestSingleFile(mdFile);
        if (ingested != null) {
          await MarkdownDocumentService.instance.loadDocument(
            ingested.filePath,
          );
        }
        return ingested;
      });
      expect(doc, isNotNull);

      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          hasInstalledTtsModelsProvider.overrideWithValue(true),
          readerSettingsProvider.overrideWith(
            () => _TestSettingsNotifier(
              const ReaderSettings(mode: ReadingMode.continuous),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: ReaderTheme(
            data: theme,
            child: MaterialApp(home: ReaderScreen(document: doc!)),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.byType(PdfPageSheet), findsNothing);
      expect(find.textContaining('Hello Markdown'), findsWidgets);
      expect(find.textContaining('Quoted wisdom.'), findsWidgets);
      expect(find.textContaining('final x = 1;'), findsWidgets);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    });

    testWidgets('Fixed-layout .cbz / .mobi / .xps render in framed continuous PDF pipeline and handle empty TTS gracefully', (tester) async {
      final cbzDoc = DocumentEntry(
        id: 'doc-cbz-1',
        title: 'Sample Comic',
        filePath: '/sandbox/sample.cbz',
        format: 'cbz',
        pageCount: 2,
        addedAt: DateTime(2026, 1, 1),
        isCompleted: false,
        fileSizeBytes: 2048,
      );

      final pageBmp = _buildMinimalBmp(40, 160, 220);

      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          hasInstalledTtsModelsProvider.overrideWithValue(true),
          documentPageContentProvider.overrideWith(
            (ref, arg) => Future.value(
              PageContent(
                pageIndex: arg.pageIndex,
                plainText: '',
                words: const [],
                imageBytes: pageBmp,
              ),
            ),
          ),
          readerSettingsProvider.overrideWith(
            () => _TestSettingsNotifier(
              const ReaderSettings(mode: ReadingMode.continuous),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: ReaderTheme(
            data: theme,
            child: MaterialApp(home: ReaderScreen(document: cbzDoc)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('pdf_continuous_backdrop')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('pdf_page_sheet_0')), findsOneWidget);
      expect(find.text('Page 1 of 2'), findsOneWidget);
      expect(find.byType(Image), findsWidgets);

      // Tapping Read Aloud on image-only CBZ shows unobtrusive notice without crashing
      await tester.tap(find.byTooltip('Read aloud'));
      await tester.pumpAndSettle();
      expect(
        find.text('No extractable text available for Read Aloud on this page.'),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    });

    testWidgets('BookCard renders clean format badges for all supported formats', (tester) async {
      final now = DateTime(2026, 1, 1);
      final docs = [
        for (final fmt in DocumentFormat.supportedExtensions)
          DocumentEntry(
            id: 'card-$fmt',
            title: 'Title $fmt',
            filePath: '/sandbox/book.$fmt',
            format: fmt,
            pageCount: 12,
            addedAt: now,
            isCompleted: false,
            fileSizeBytes: 1024,
          ),
      ];

      final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            documentProgressProvider.overrideWith((_, _) => Stream.value(null)),
          ],
          child: ReaderTheme(
            data: theme,
            child: MaterialApp(
              home: Scaffold(
                body: GridView.builder(
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 4,
                    childAspectRatio: 0.45,
                  ),
                  itemCount: docs.length,
                  itemBuilder: (_, i) => BookCard(document: docs[i]),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      for (final fmt in DocumentFormat.supportedExtensions) {
        expect(find.text('12 pages • ${fmt.toUpperCase()}'), findsOneWidget);
      }
    });
  });
}
