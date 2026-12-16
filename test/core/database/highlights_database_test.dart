import 'dart:async';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';

void main() {
  late AppDatabase db;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    // Insert a parent document
    await db.insertOrUpdateDocument(
      DocumentsCompanion.insert(
        id: 'doc-parent',
        title: 'Test Document',
        filePath: '/test/doc.epub',
        format: 'epub',
        addedAt: DateTime.now(),
      ),
    );
  });

  tearDown(() async {
    await db.close();
  });

  group('Highlights Drift Database Operations', () {
    test('database schemaVersion is 6', () {
      expect(db.schemaVersion, 6);
    });

    test('can insert and watch highlights for a document', () async {
      final now = DateTime.now();
      await db.insertHighlight(
        HighlightsCompanion.insert(
          id: 'hl-1',
          documentId: 'doc-parent',
          startChapterIndex: 0,
          startParagraphIndex: 2,
          startCharOffset: 5,
          endChapterIndex: 0,
          endParagraphIndex: 2,
          endCharOffset: 25,
          highlightedText: 'highlighted sample text',
          colorHex: '#FFD54F',
          note: const Value('Important study note'),
          createdAt: now,
        ),
      );

      final highlights = await db
          .watchHighlightsForDocument('doc-parent')
          .first;
      expect(highlights.length, 1);
      expect(highlights.first.id, 'hl-1');
      expect(highlights.first.documentId, 'doc-parent');
      expect(highlights.first.startChapterIndex, 0);
      expect(highlights.first.startParagraphIndex, 2);
      expect(highlights.first.startCharOffset, 5);
      expect(highlights.first.endChapterIndex, 0);
      expect(highlights.first.endParagraphIndex, 2);
      expect(highlights.first.endCharOffset, 25);
      expect(highlights.first.highlightedText, 'highlighted sample text');
      expect(highlights.first.colorHex, '#FFD54F');
      expect(highlights.first.note, 'Important study note');
    });

    test('watchHighlightsForDocument orders positionally', () async {
      final now = DateTime.now();

      await db.insertHighlight(
        HighlightsCompanion.insert(
          id: 'hl-later',
          documentId: 'doc-parent',
          startChapterIndex: 1,
          startParagraphIndex: 0,
          startCharOffset: 0,
          endChapterIndex: 1,
          endParagraphIndex: 0,
          endCharOffset: 10,
          highlightedText: 'later chapter',
          colorHex: '#81C784',
          createdAt: now,
        ),
      );

      await db.insertHighlight(
        HighlightsCompanion.insert(
          id: 'hl-earlier',
          documentId: 'doc-parent',
          startChapterIndex: 0,
          startParagraphIndex: 1,
          startCharOffset: 10,
          endChapterIndex: 0,
          endParagraphIndex: 1,
          endCharOffset: 20,
          highlightedText: 'earlier chapter',
          colorHex: '#64B5F6',
          createdAt: now,
        ),
      );

      final list = await db.watchHighlightsForDocument('doc-parent').first;
      expect(list.length, 2);
      expect(list[0].id, 'hl-earlier');
      expect(list[1].id, 'hl-later');
    });

    test('getHighlightsForChapter filters correctly', () async {
      final now = DateTime.now();

      await db.insertHighlight(
        HighlightsCompanion.insert(
          id: 'hl-ch0',
          documentId: 'doc-parent',
          startChapterIndex: 0,
          startParagraphIndex: 1,
          startCharOffset: 0,
          endChapterIndex: 0,
          endParagraphIndex: 1,
          endCharOffset: 10,
          highlightedText: 'ch 0 text',
          colorHex: '#FFD54F',
          createdAt: now,
        ),
      );

      await db.insertHighlight(
        HighlightsCompanion.insert(
          id: 'hl-ch1',
          documentId: 'doc-parent',
          startChapterIndex: 1,
          startParagraphIndex: 3,
          startCharOffset: 0,
          endChapterIndex: 1,
          endParagraphIndex: 3,
          endCharOffset: 15,
          highlightedText: 'ch 1 text',
          colorHex: '#81C784',
          createdAt: now,
        ),
      );

      final ch0 = await db.getHighlightsForChapter(
        documentId: 'doc-parent',
        chapterIndex: 0,
      );
      expect(ch0.length, 1);
      expect(ch0.first.id, 'hl-ch0');

      final ch1 = await db.getHighlightsForChapter(
        documentId: 'doc-parent',
        chapterIndex: 1,
      );
      expect(ch1.length, 1);
      expect(ch1.first.id, 'hl-ch1');
    });

    test('can update note and color', () async {
      await db.insertHighlight(
        HighlightsCompanion.insert(
          id: 'hl-edit',
          documentId: 'doc-parent',
          startChapterIndex: 0,
          startParagraphIndex: 0,
          startCharOffset: 0,
          endChapterIndex: 0,
          endParagraphIndex: 0,
          endCharOffset: 10,
          highlightedText: 'text to edit',
          colorHex: '#FFD54F',
          createdAt: DateTime.now(),
        ),
      );

      await db.updateHighlightNote('hl-edit', 'Added user note');
      await db.updateHighlightColor('hl-edit', '#FF8A80');

      final list = await db.getHighlightsForDocument('doc-parent');
      expect(list.first.note, 'Added user note');
      expect(list.first.colorHex, '#FF8A80');
    });

    test('deleteHighlight removes highlight by ID', () async {
      await db.insertHighlight(
        HighlightsCompanion.insert(
          id: 'hl-delete',
          documentId: 'doc-parent',
          startChapterIndex: 0,
          startParagraphIndex: 0,
          startCharOffset: 0,
          endChapterIndex: 0,
          endParagraphIndex: 0,
          endCharOffset: 10,
          highlightedText: 'text',
          colorHex: '#FFD54F',
          createdAt: DateTime.now(),
        ),
      );

      var list = await db.getHighlightsForDocument('doc-parent');
      expect(list.length, 1);

      await db.deleteHighlight('hl-delete');
      list = await db.getHighlightsForDocument('doc-parent');
      expect(list, isEmpty);
    });

    test(
      'deleting document cascades and removes associated highlights',
      () async {
        await db.insertHighlight(
          HighlightsCompanion.insert(
            id: 'hl-cascade',
            documentId: 'doc-parent',
            startChapterIndex: 0,
            startParagraphIndex: 0,
            startCharOffset: 0,
            endChapterIndex: 0,
            endParagraphIndex: 0,
            endCharOffset: 10,
            highlightedText: 'will be cascaded',
            colorHex: '#FFD54F',
            createdAt: DateTime.now(),
          ),
        );

        expect((await db.getHighlightsForDocument('doc-parent')).length, 1);

        await db.deleteDocumentById('doc-parent');

        expect(await db.getHighlightsForDocument('doc-parent'), isEmpty);
      },
    );

    test('updateHighlightsColorBatch updates selected highlights in one transaction', () async {
      final now = DateTime.now();
      for (final id in ['hl-1', 'hl-2', 'hl-3']) {
        await db.insertHighlight(
          HighlightsCompanion.insert(
            id: id,
            documentId: 'doc-parent',
            startChapterIndex: 0,
            startParagraphIndex: 0,
            startCharOffset: 0,
            endChapterIndex: 0,
            endParagraphIndex: 0,
            endCharOffset: 5,
            highlightedText: 'text $id',
            colorHex: '#FFD54F',
            createdAt: now,
          ),
        );
      }

      var emissions = 0;
      final firstEmission = Completer<void>();
      final sub = db
          .watchHighlightsForDocument('doc-parent')
          .skip(1)
          .listen((_) {
            emissions++;
            if (!firstEmission.isCompleted) {
              firstEmission.complete();
            }
          });
      addTearDown(sub.cancel);

      await db.updateHighlightsColorBatch([
        'hl-1',
        'hl-3',
        'hl-1',
      ], 'underline');
      await firstEmission.future.timeout(const Duration(seconds: 5));
      await pumpEventQueue();

      expect(emissions, 1);
      final all = await db.getHighlightsForDocument('doc-parent');
      final byId = {for (final h in all) h.id: h};
      expect(byId['hl-1']!.colorHex, 'underline');
      expect(byId['hl-2']!.colorHex, '#FFD54F');
      expect(byId['hl-3']!.colorHex, 'underline');
    });

    test(
      'deleteHighlightsBatch handles >500 IDs across chunks atomically',
      () async {
        final now = DateTime.now();
        final ids = <String>[];
        await db.transaction(() async {
          for (var i = 0; i < 550; i++) {
            final id = 'hl-bulk-$i';
            ids.add(id);
            await db.insertHighlight(
              HighlightsCompanion.insert(
                id: id,
                documentId: 'doc-parent',
                startChapterIndex: 0,
                startParagraphIndex: i,
                startCharOffset: 0,
                endChapterIndex: 0,
                endParagraphIndex: i,
                endCharOffset: 5,
                highlightedText: 'bulk $i',
                colorHex: '#FFD54F',
                createdAt: now,
              ),
            );
          }
        });

        await db.deleteHighlightsBatch(ids.sublist(0, 520));
        final remaining = await db.getHighlightsForDocument('doc-parent');
        expect(remaining.length, 30);
      },
    );

    test(
      'persists normalized rectsJson on highlights and upgrades v5 to v6 cleanly',
      () async {
        final now = DateTime.now();
        const rectsJson = '[[0.1,0.2,0.5,0.24],[0.1,0.26,0.35,0.3]]';
        await db.insertHighlight(
          HighlightsCompanion.insert(
            id: 'hl-pdf-rects',
            documentId: 'doc-parent',
            startChapterIndex: 0,
            startParagraphIndex: 0,
            startCharOffset: 1,
            endChapterIndex: 0,
            endParagraphIndex: 0,
            endCharOffset: 4,
            highlightedText: 'PDF highlight text',
            colorHex: '#FFD54F',
            rectsJson: const Value(rectsJson),
            createdAt: now,
          ),
        );

        final saved = await db.getHighlightsForDocument('doc-parent');
        expect(saved.single.rectsJson, rectsJson);

        final v5RawDb = NativeDatabase.memory(
          setup: (rawDb) {
            rawDb.execute('''
              CREATE TABLE documents (
                id TEXT NOT NULL PRIMARY KEY,
                title TEXT NOT NULL,
                author TEXT NULL,
                file_path TEXT NOT NULL,
                format TEXT NOT NULL,
                page_count INTEGER NOT NULL DEFAULT 0,
                added_at INTEGER NOT NULL,
                last_read_at INTEGER NULL,
                is_completed INTEGER NOT NULL DEFAULT 0,
                cover_path TEXT NULL,
                file_size_bytes INTEGER NOT NULL DEFAULT 0
              );
              CREATE TABLE reading_progresses (
                document_id TEXT NOT NULL PRIMARY KEY REFERENCES documents (id),
                last_read_page_index INTEGER NOT NULL DEFAULT 0,
                last_read_sentence_index INTEGER NOT NULL DEFAULT 0,
                last_read_scroll_offset REAL NOT NULL DEFAULT 0.0,
                anchor_paragraph_index INTEGER NULL,
                anchor_char_offset INTEGER NULL,
                current_chapter TEXT NULL,
                updated_at INTEGER NOT NULL
              );
              CREATE TABLE shelves (
                id TEXT NOT NULL PRIMARY KEY,
                name TEXT NOT NULL,
                created_at INTEGER NOT NULL
              );
              CREATE TABLE document_shelves (
                document_id TEXT NOT NULL REFERENCES documents (id),
                shelf_id TEXT NOT NULL REFERENCES shelves (id),
                PRIMARY KEY (document_id, shelf_id)
              );
              CREATE TABLE app_settings (
                key TEXT NOT NULL PRIMARY KEY,
                value TEXT NOT NULL
              );
              CREATE TABLE bookmarks (
                id TEXT NOT NULL PRIMARY KEY,
                document_id TEXT NOT NULL REFERENCES documents (id),
                chapter_index INTEGER NOT NULL,
                paragraph_index INTEGER NOT NULL,
                char_offset INTEGER NOT NULL DEFAULT 0,
                chapter_title TEXT NULL,
                snippet TEXT NOT NULL,
                created_at INTEGER NOT NULL,
                note TEXT NULL
              );
              CREATE TABLE highlights (
                id TEXT NOT NULL PRIMARY KEY,
                document_id TEXT NOT NULL REFERENCES documents (id),
                start_chapter_index INTEGER NOT NULL,
                start_paragraph_index INTEGER NOT NULL,
                start_char_offset INTEGER NOT NULL DEFAULT 0,
                end_chapter_index INTEGER NOT NULL,
                end_paragraph_index INTEGER NOT NULL,
                end_char_offset INTEGER NOT NULL DEFAULT 0,
                highlighted_text TEXT NOT NULL,
                color_hex TEXT NOT NULL DEFAULT '#FFD54F',
                note TEXT NULL,
                created_at INTEGER NOT NULL
              );
              INSERT INTO documents (id, title, file_path, format, page_count, added_at)
              VALUES ('v5-doc', 'V5 Book', '/v5.pdf', 'pdf', 3, 1700000000);
              INSERT INTO highlights (
                id, document_id, start_chapter_index, start_paragraph_index,
                start_char_offset, end_chapter_index, end_paragraph_index,
                end_char_offset, highlighted_text, color_hex, created_at
              ) VALUES (
                'hl-v5', 'v5-doc', 0, 0, 0, 0, 0, 5, 'Legacy', '#FFD54F', 1700000000
              );
              PRAGMA user_version = 5;
            ''');
          },
        );
        final migratedDb = AppDatabase(v5RawDb);
        addTearDown(() async => migratedDb.close());

        final migrated = await migratedDb.getHighlightsForDocument('v5-doc');
        expect(migrated.length, 1);
        expect(migrated.first.highlightedText, 'Legacy');
        expect(migrated.first.rectsJson, isNull);
      },
    );
  });
}
