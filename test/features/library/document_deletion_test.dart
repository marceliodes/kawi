import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/theme/reader_theme.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';
import 'package:kawi/features/library/providers/library_provider.dart';
import 'package:kawi/features/library/services/document_ingestion_service.dart';
import 'package:kawi/features/library/widgets/book_card.dart';

void main() {
  group('Document deletion', () {
    late AppDatabase db;
    late Directory tempDir;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory());
      tempDir = await Directory.systemTemp.createTemp('kawi_doc_del_test_');
    });

    tearDown(() async {
      await db.close();
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    test(
      'deleteDocument removes DB records and files and ignores missing files',
      () async {
        final bookFile = File('${tempDir.path}/sample.epub')
          ..writeAsStringSync('epub-bytes');
        final coverFile = File('${tempDir.path}/sample.jpg')
          ..writeAsStringSync('cover-bytes');

        const docId = 'doc-delete-1';
        await db.insertOrUpdateDocument(
          DocumentsCompanion.insert(
            id: docId,
            title: 'Sample Book',
            author: const Value('Author'),
            filePath: bookFile.path,
            coverPath: Value(coverFile.path),
            format: 'epub',
            pageCount: const Value(5),
            addedAt: DateTime(2026, 1, 1),
          ),
        );

        await db.insertShelf(
          ShelvesCompanion.insert(
            id: 'shelf-1',
            name: 'Favorites',
            createdAt: DateTime(2026, 1, 1),
          ),
        );
        await db.addDocumentToShelf(docId, 'shelf-1');

        await db.updateProgress(
          ReadingProgressesCompanion.insert(
            documentId: docId,
            lastReadPageIndex: const Value(2),
            updatedAt: DateTime(2026, 1, 1),
          ),
        );

        await db.insertBookmark(
          BookmarksCompanion.insert(
            id: 'bm-1',
            documentId: docId,
            chapterIndex: 1,
            paragraphIndex: 0,
            charOffset: 0,
            snippet: 'Bookmark snippet',
            createdAt: DateTime(2026, 1, 1),
          ),
        );

        await db.insertHighlight(
          HighlightsCompanion.insert(
            id: 'hl-1',
            documentId: docId,
            startChapterIndex: 0,
            startParagraphIndex: 0,
            startCharOffset: 0,
            endChapterIndex: 0,
            endParagraphIndex: 0,
            endCharOffset: 5,
            highlightedText: 'Hello',
            colorHex: '#FFE082',
            createdAt: DateTime(2026, 1, 1),
          ),
        );

        final service = DocumentIngestionService(db);
        final entry = (await db.getDocumentById(docId))!;
        await service.deleteDocument(entry);

        expect(await db.getDocumentById(docId), isNull);
        expect(await db.getProgressForDocument(docId), isNull);
        expect(await db.getBookmarksForDocument(docId), isEmpty);
        expect(await db.getHighlightsForDocument(docId), isEmpty);
        expect(
          await (db.select(db.documentShelves)
                ..where((t) => t.documentId.equals(docId)))
              .get(),
          isEmpty,
        );
        expect(bookFile.existsSync(), isFalse);
        expect(coverFile.existsSync(), isFalse);

        // Calling again with missing files should not throw.
        await service.deleteDocument(entry);
      },
    );

    testWidgets(
      'BookCard omits three-dot button and opens context menu on right-click and long-press',
      (tester) async {
        var tapped = false;
        var removedFromShelf = false;
        var deleted = false;
        final doc = DocumentEntry(
          id: 'doc-card-del',
          title: 'Test Delete Card',
          author: 'Author',
          filePath: '/nonexistent/book.epub',
          format: 'epub',
          pageCount: 10,
          addedAt: DateTime(2026, 1, 1),
          isCompleted: false,
          fileSizeBytes: 1234,
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              documentProgressProvider.overrideWith(
                (ref, docId) => Stream.value(null),
              ),
            ],
            child: ReaderTheme(
              data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
              child: MaterialApp(
                home: Scaffold(
                  body: SizedBox(
                    width: 180,
                    height: 360,
                    child: BookCard(
                      document: doc,
                      shelfName: 'Favorites',
                      onTap: () => tapped = true,
                      onRemoveFromShelf: () => removedFromShelf = true,
                      onDeleteFromLibrary: () => deleted = true,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        // Three-dot overlay button must not be rendered.
        expect(find.byTooltip('Document options'), findsNothing);
        expect(find.byType(PopupMenuButton<String>), findsNothing);

        // Normal tap still opens the book.
        await tester.tap(find.byType(BookCard));
        await tester.pump();
        expect(tapped, isTrue);

        // Secondary tap (right-click) opens context menu and invokes action.
        await tester.tap(
          find.byType(BookCard),
          buttons: kSecondaryMouseButton,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.text('Remove from Favorites'), findsOneWidget);
        expect(find.text('Remove from Library'), findsOneWidget);
        await tester.tap(find.text('Remove from Library'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(deleted, isTrue);

        // Long-press also opens context menu and invokes shelf removal.
        await tester.longPress(find.byType(BookCard));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.text('Remove from Favorites'), findsOneWidget);
        await tester.tap(find.text('Remove from Favorites'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(removedFromShelf, isTrue);
      },
    );
  });
}
