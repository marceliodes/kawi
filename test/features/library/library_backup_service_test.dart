import 'dart:convert';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/features/library/models/library_backup_models.dart';
import 'package:kawi/features/library/services/library_backup_service.dart';
import 'package:kawi/features/reader/models/reader_settings.dart';
import 'package:windows_file_picker/windows_file_picker.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group('LibraryBackupService', () {
    late AppDatabase sourceDb;
    late AppDatabase targetDb;
    late LibraryBackupService sourceService;
    late LibraryBackupService targetService;

    setUp(() {
      sourceDb = AppDatabase(NativeDatabase.memory());
      targetDb = AppDatabase(NativeDatabase.memory());
      sourceService = LibraryBackupService(sourceDb);
      targetService = LibraryBackupService(targetDb);
    });

    tearDown(() async {
      await sourceDb.close();
      await targetDb.close();
    });

    test('buildSuggestedFileName formats kawi-backup-YYYY-MM-DD.json', () {
      expect(
        LibraryBackupService.buildSuggestedFileName(DateTime(2026, 4, 9)),
        'kawi-backup-2026-04-09.json',
      );
    });

    test('exports versioned JSON and excludes device-local TTS voice keys', () async {
      final addedAt = DateTime.utc(2026, 1, 10, 8, 30);
      final readAt = DateTime.utc(2026, 2, 1, 14);

      await sourceDb.insertOrUpdateDocument(
        DocumentsCompanion.insert(
          id: 'hash-alice',
          title: 'Alice in Wonderland',
          author: const Value('Lewis Carroll'),
          filePath: '/deviceA/alice.epub',
          format: 'epub',
          pageCount: const Value(100),
          addedAt: addedAt,
          lastReadAt: Value(readAt),
          isCompleted: const Value(false),
        ),
      );
      await sourceDb.updateProgress(
        ReadingProgressesCompanion.insert(
          documentId: 'hash-alice',
          lastReadPageIndex: const Value(24),
          lastReadSentenceIndex: const Value(3),
          lastReadScrollOffset: const Value(42.5),
          currentChapter: const Value('Chapter 3'),
          updatedAt: readAt,
        ),
      );
      await sourceDb.insertShelf(
        ShelvesCompanion.insert(
          id: 'shelf-classics',
          name: 'Classics',
          createdAt: addedAt,
        ),
      );
      await sourceDb.addDocumentToShelf('hash-alice', 'shelf-classics');
      await sourceDb.insertBookmark(
        BookmarksCompanion.insert(
          id: 'bm-1',
          documentId: 'hash-alice',
          chapterIndex: 2,
          paragraphIndex: 4,
          charOffset: 10,
          chapterTitle: const Value('Chapter 3'),
          snippet: 'Down the rabbit hole',
          createdAt: readAt,
          note: const Value('Great opening'),
        ),
      );
      await sourceDb.insertHighlight(
        HighlightsCompanion.insert(
          id: 'hl-1',
          documentId: 'hash-alice',
          startChapterIndex: 2,
          startParagraphIndex: 4,
          startCharOffset: 0,
          endChapterIndex: 2,
          endParagraphIndex: 4,
          endCharOffset: 20,
          highlightedText: 'Down the rabbit hole',
          colorHex: '#FFE082',
          note: const Value('Favorite quote'),
          createdAt: readAt,
        ),
      );
      await sourceDb.setSetting('reader_font_size', '20.0');
      await sourceDb.setSetting('library_sort_option', 'title');
      await sourceDb.setSetting('active_voice_id', 'kokoro-af');
      await sourceDb.setSetting('active_voice_engine', 'kokoro');

      final payload = await sourceService.createBackupPayload(
        appVersion: '0.9.1+2',
      );
      final encoded = sourceService.encodeBackupJson(payload);
      final decoded = jsonDecode(encoded) as Map<String, dynamic>;

      expect(decoded['schemaVersion'], 1);
      expect(decoded['app'], 'kawi');
      expect(decoded['appVersion'], '0.9.1+2');
      expect(DateTime.tryParse(decoded['exportedAt'] as String), isNotNull);

      final roundTripped = sourceService.parseAndValidateBackupJson(encoded);
      expect(roundTripped.books.length, 1);
      expect(roundTripped.books.first.contentHash, 'hash-alice');
      expect(roundTripped.books.first.fileName, 'alice.epub');
      expect(roundTripped.shelves.length, 1);
      expect(roundTripped.bookShelves.length, 1);
      expect(roundTripped.readingProgress.length, 1);
      expect(roundTripped.readingProgress.first.lastPage, 24);
      expect(roundTripped.readingProgress.first.progress, closeTo(0.25, 0.001));
      expect(roundTripped.bookmarks.length, 1);
      expect(roundTripped.highlights.length, 1);
      expect(roundTripped.preferences['reader_font_size'], '20.0');
      expect(roundTripped.preferences['library_sort_option'], 'title');
      expect(roundTripped.preferences.containsKey('active_voice_id'), isFalse);
      expect(
        roundTripped.preferences.containsKey('active_voice_engine'),
        isFalse,
      );
    });

    test('rejects invalid or corrupted backup JSON without mutating database', () {
      expect(
        () => targetService.parseAndValidateBackupJson('{not valid json'),
        throwsA(isA<BackupValidationException>()),
      );
      expect(
        () => targetService.parseAndValidateBackupJson('[1, 2, 3]'),
        throwsA(isA<BackupValidationException>()),
      );
      expect(
        () => targetService.parseAndValidateBackupJson(
          jsonEncode({'schemaVersion': 99, 'exportedAt': '2026-01-01T00:00:00Z'}),
        ),
        throwsA(isA<BackupValidationException>()),
      );
      expect(
        () => targetService.parseAndValidateBackupJson(
          jsonEncode({'schemaVersion': 1, 'exportedAt': 'not-a-date'}),
        ),
        throwsA(isA<BackupValidationException>()),
      );
      expect(
        () => targetService.parseAndValidateBackupJson(
          jsonEncode({
            'schemaVersion': 1,
            'exportedAt': '2026-01-01T00:00:00Z',
            'shelves': 'invalid',
          }),
        ),
        throwsA(isA<BackupValidationException>()),
      );
    });

    test(
      'restores by content hash and metadata fallback, skips unmatched/ambiguous, and is idempotent',
      () async {
        final t0 = DateTime.utc(2026);
        final t1 = DateTime.utc(2026, 2);

        // Source has 3 books:
        // 1. hash-exact (matches target by hash)
        // 2. hash-old (matches target by title+author+format fallback)
        // 3. hash-missing (not in target -> skipped)
        await sourceDb.insertOrUpdateDocument(
          DocumentsCompanion.insert(
            id: 'hash-exact',
            title: 'Exact Match Book',
            author: const Value('Author One'),
            filePath: '/src/exact.epub',
            format: 'epub',
            pageCount: const Value(200),
            addedAt: t0,
            lastReadAt: Value(t1),
            isCompleted: const Value(true),
          ),
        );
        await sourceDb.updateProgress(
          ReadingProgressesCompanion.insert(
            documentId: 'hash-exact',
            lastReadPageIndex: const Value(199),
            updatedAt: t1,
          ),
        );
        await sourceDb.insertOrUpdateDocument(
          DocumentsCompanion.insert(
            id: 'hash-old',
            title: 'Fallback Book',
            author: const Value('Author Two'),
            filePath: '/src/fallback.pdf',
            format: 'pdf',
            pageCount: const Value(50),
            addedAt: t0,
            lastReadAt: Value(t1),
          ),
        );
        await sourceDb.updateProgress(
          ReadingProgressesCompanion.insert(
            documentId: 'hash-old',
            lastReadPageIndex: const Value(12),
            updatedAt: t1,
          ),
        );
        await sourceDb.insertOrUpdateDocument(
          DocumentsCompanion.insert(
            id: 'hash-missing',
            title: 'Missing Book',
            author: const Value('Author Three'),
            filePath: '/src/missing.md',
            format: 'md',
            pageCount: const Value(10),
            addedAt: t0,
          ),
        );

        await sourceDb.insertShelf(
          ShelvesCompanion.insert(
            id: 'shelf-src-1',
            name: 'Sci-Fi',
            createdAt: t0,
          ),
        );
        await sourceDb.addDocumentToShelf('hash-exact', 'shelf-src-1');
        await sourceDb.addDocumentToShelf('hash-old', 'shelf-src-1');
        await sourceDb.addDocumentToShelf('hash-missing', 'shelf-src-1');

        await sourceDb.insertBookmark(
          BookmarksCompanion.insert(
            id: 'bm-fallback',
            documentId: 'hash-old',
            chapterIndex: 0,
            paragraphIndex: 1,
            charOffset: 5,
            snippet: 'Important paragraph',
            createdAt: t1,
          ),
        );
        await sourceDb.insertHighlight(
          HighlightsCompanion.insert(
            id: 'hl-exact',
            documentId: 'hash-exact',
            startChapterIndex: 1,
            startParagraphIndex: 0,
            startCharOffset: 0,
            endChapterIndex: 1,
            endParagraphIndex: 0,
            endCharOffset: 10,
            highlightedText: 'Quote text',
            colorHex: '#80CBC4',
            note: const Value('Saved note'),
            createdAt: t1,
          ),
        );
        await sourceDb.setSetting('reader_font_size', '22.0');

        // Target already has:
        // - hash-exact (same hash)
        // - hash-new (different hash, same title/author/format as hash-old)
        // - two ambiguous copies of another book
        await targetDb.insertOrUpdateDocument(
          DocumentsCompanion.insert(
            id: 'hash-exact',
            title: 'Exact Match Book',
            author: const Value('Author One'),
            filePath: '/dst/exact.epub',
            format: 'epub',
            pageCount: const Value(200),
            addedAt: t0,
          ),
        );
        await targetDb.insertOrUpdateDocument(
          DocumentsCompanion.insert(
            id: 'hash-new',
            title: '  fallback book ',
            author: const Value('author two'),
            filePath: '/dst/fallback_repacked.pdf',
            format: 'PDF',
            pageCount: const Value(50),
            addedAt: t0,
          ),
        );
        // Existing shelf with same name but different ID -> should merge without duplicate
        await targetDb.insertShelf(
          ShelvesCompanion.insert(
            id: 'shelf-dst-1',
            name: 'sci-fi',
            createdAt: t0,
          ),
        );

        final payload = await sourceService.createBackupPayload();
        final summary = await targetService.restoreBackup(payload);

        expect(summary.matchedByHash, 1);
        expect(summary.matchedByMetadata, 1);
        expect(summary.unmatchedBooks, 1);
        expect(summary.shelvesCreated, 0);
        expect(summary.shelvesMatched, 1);
        expect(summary.shelfAssignmentsMerged, 2);
        expect(summary.readingProgressUpdated, 2);
        expect(summary.bookmarksMerged, 1);
        expect(summary.highlightsMerged, 1);
        expect(summary.preferencesRestored, 1);
        expect(summary.skippedEntries, 1);

        final shelves = await targetDb.getAllShelves();
        expect(shelves.length, 1);
        final shelfDocs = await targetDb.watchDocumentsInShelf('shelf-dst-1').first;
        expect(shelfDocs.map((d) => d.id).toSet(), {'hash-exact', 'hash-new'});

        final fallbackProg = await targetDb.getProgressForDocument('hash-new');
        expect(fallbackProg?.lastReadPageIndex, 12);
        final fallbackBms = await targetDb.getBookmarksForDocument('hash-new');
        expect(fallbackBms.length, 1);
        final exactHls = await targetDb.getHighlightsForDocument('hash-exact');
        expect(exactHls.length, 1);
        expect(exactHls.first.note, 'Saved note');
        expect(await targetDb.getSetting('reader_font_size'), '22.0');

        // Re-applying same backup is idempotent (no duplicate bookmarks/highlights/shelves)
        final secondSummary = await targetService.restoreBackup(payload);
        expect(secondSummary.shelvesCreated, 0);
        expect(secondSummary.bookmarksMerged, 0);
        expect(secondSummary.highlightsMerged, 0);
        expect((await targetDb.getBookmarksForDocument('hash-new')).length, 1);
        expect((await targetDb.getHighlightsForDocument('hash-exact')).length, 1);
      },
    );

    test('rolls back entire restore transaction on mid-restore error', () async {
      final t0 = DateTime.utc(2026);
      await targetDb.insertOrUpdateDocument(
        DocumentsCompanion.insert(
          id: 'doc-keep',
          title: 'Existing Book',
          filePath: '/dst/keep.epub',
          format: 'epub',
          addedAt: t0,
        ),
      );
      await targetDb.setSetting('reader_font_size', '16.0');

      final payload = LibraryBackupPayload(
        schemaVersion: 1,
        app: 'kawi',
        exportedAt: t0,
        books: [
          LibraryBackupDocument(
            contentHash: 'doc-keep',
            title: 'Existing Book',
            format: 'epub',
            fileName: 'keep.epub',
            pageCount: 100,
            addedAt: t0,
            isCompleted: false,
          ),
        ],
        shelves: [
          LibraryBackupShelf(
            id: 'new-shelf',
            name: 'Should Rollback',
            createdAt: t0,
          ),
        ],
        bookShelves: const [],
        readingProgress: const [],
        bookmarks: const [],
        highlights: const [],
        preferences: const {'reader_font_size': '26.0'},
      );

      await expectLater(
        () => targetService.restoreBackup(
          payload,
          beforeCommitHook: () => throw StateError('Simulated failure'),
        ),
        throwsStateError,
      );

      expect(await targetDb.getAllShelves(), isEmpty);
      expect(await targetDb.getSetting('reader_font_size'), '16.0');
    });

    test('round-trips reader_text_alignment preference in JSON backup', () async {
      await sourceDb.setSetting('reader_text_alignment', 'justify');

      final payload = await sourceService.createBackupPayload();
      expect(payload.preferences['reader_text_alignment'], 'justify');

      final jsonStr = jsonEncode(payload.toJson());
      expect(jsonStr, contains('reader_text_alignment'));
      expect(jsonStr, contains('justify'));

      await targetService.restoreBackup(payload);
      expect(
        await targetDb.getSetting('reader_text_alignment'),
        'justify',
      );
    });

    test(
      'round-trips readingProgress anchor fields and imports legacy backups without them',
      () async {
        final t0 = DateTime.utc(2026, 4, 1);
        await sourceDb.insertOrUpdateDocument(
          DocumentsCompanion.insert(
            id: 'hash-anchor',
            title: 'Anchor Book',
            filePath: '/source/anchor.epub',
            format: 'epub',
            pageCount: const Value(10),
            addedAt: t0,
          ),
        );
        await sourceDb.updateProgress(
          ReadingProgressesCompanion.insert(
            documentId: 'hash-anchor',
            lastReadPageIndex: const Value(2),
            lastReadSentenceIndex: const Value(4),
            lastReadScrollOffset: const Value(0.0),
            anchorParagraphIndex: const Value(15),
            anchorCharOffset: const Value(28),
            currentChapter: const Value('Chapter 3'),
            updatedAt: t0,
          ),
        );

        final payload = await sourceService.createBackupPayload();
        final encoded = jsonEncode(payload.toJson());
        final parsed = targetService.parseAndValidateBackupJson(encoded);
        expect(parsed.readingProgress.first.anchorParagraphIndex, 15);
        expect(parsed.readingProgress.first.anchorCharOffset, 28);

        await targetDb.insertOrUpdateDocument(
          DocumentsCompanion.insert(
            id: 'hash-anchor',
            title: 'Anchor Book',
            filePath: '/target/anchor.epub',
            format: 'epub',
            pageCount: const Value(10),
            addedAt: t0,
          ),
        );
        await targetService.restoreBackup(parsed);
        final restored = await targetDb.getProgressForDocument('hash-anchor');
        expect(restored?.anchorParagraphIndex, 15);
        expect(restored?.anchorCharOffset, 28);

        // Legacy backup JSON without anchorParagraphIndex / anchorCharOffset
        final legacyJson = jsonEncode({
          'schemaVersion': 1,
          'app': 'kawi',
          'exportedAt': t0.toIso8601String(),
          'books': [
            {
              'contentHash': 'hash-legacy',
              'title': 'Legacy Book',
              'format': 'epub',
              'fileName': 'legacy.epub',
              'pageCount': 10,
              'addedAt': t0.toIso8601String(),
              'isCompleted': false,
            },
          ],
          'shelves': const [],
          'bookShelves': const [],
          'readingProgress': [
            {
              'bookHash': 'hash-legacy',
              'lastPage': 1,
              'lastSentenceIndex': 3,
              'lastScrollOffset': 0.0,
              'progress': 0.2,
              'isCompleted': false,
              'updatedAt': t0.toIso8601String(),
            },
          ],
          'bookmarks': const [],
          'highlights': const [],
          'preferences': const <String, String>{},
        });
        final legacyParsed = targetService.parseAndValidateBackupJson(
          legacyJson,
        );
        expect(legacyParsed.readingProgress.first.anchorParagraphIndex, isNull);
        expect(legacyParsed.readingProgress.first.anchorCharOffset, isNull);
      },
    );

    test(
      'round-trips PDF highlight rectsJson in backup and imports legacy highlights without rectsJson',
      () async {
        final t0 = DateTime.utc(2026, 4, 2);
        const rectsJson = '[[0.12,0.2,0.48,0.24]]';
        await sourceDb.insertOrUpdateDocument(
          DocumentsCompanion.insert(
            id: 'hash-pdf-hl',
            title: 'PDF Highlight Book',
            filePath: '/source/hl.pdf',
            format: 'pdf',
            pageCount: const Value(5),
            addedAt: t0,
          ),
        );
        await sourceDb.insertHighlight(
          HighlightsCompanion.insert(
            id: 'hl-pdf-1',
            documentId: 'hash-pdf-hl',
            startChapterIndex: 0,
            startParagraphIndex: 0,
            startCharOffset: 0,
            endChapterIndex: 0,
            endParagraphIndex: 0,
            endCharOffset: 2,
            highlightedText: 'Hello world',
            colorHex: '#FFD54F',
            rectsJson: const Value(rectsJson),
            createdAt: t0,
          ),
        );

        final payload = await sourceService.createBackupPayload();
        final encoded = jsonEncode(payload.toJson());
        final parsed = targetService.parseAndValidateBackupJson(encoded);
        expect(parsed.highlights.first.rectsJson, rectsJson);

        await targetDb.insertOrUpdateDocument(
          DocumentsCompanion.insert(
            id: 'hash-pdf-hl',
            title: 'PDF Highlight Book',
            filePath: '/target/hl.pdf',
            format: 'pdf',
            pageCount: const Value(5),
            addedAt: t0,
          ),
        );
        await targetService.restoreBackup(parsed);
        final restored = await targetDb.getHighlightsForDocument('hash-pdf-hl');
        expect(restored.single.rectsJson, rectsJson);
      },
    );

    test(
      'imports a realistic v0.9.4 backup cleanly and strips removed settings',
      () async {
        final t0 = DateTime.utc(2026, 12, 11, 10, 30);
        await targetDb.insertOrUpdateDocument(
          DocumentsCompanion.insert(
            id: 'hash-v094-epub',
            title: 'The Dawn of Kawi',
            author: const Value('Marcelio D. Adivio'),
            filePath: '/target/dawn.epub',
            format: 'epub',
            pageCount: const Value(24),
            addedAt: t0,
          ),
        );
        await targetDb.insertOrUpdateDocument(
          DocumentsCompanion.insert(
            id: 'hash-v094-pdf',
            title: 'Field Guide',
            author: const Value('Ada Lovelace'),
            filePath: '/target/guide.pdf',
            format: 'pdf',
            pageCount: const Value(120),
            addedAt: t0,
          ),
        );

        final v094Json = jsonEncode({
          'schemaVersion': 1,
          'app': 'kawi',
          'appVersion': '0.9.4+5',
          'exportedAt': '2026-12-11T12:00:00.000Z',
          'books': [
            {
              'contentHash': 'hash-v094-epub',
              'title': 'The Dawn of Kawi',
              'author': 'Marcelio D. Adivio',
              'format': 'epub',
              'fileName': 'dawn.epub',
              'pageCount': 24,
              'addedAt': '2026-12-11T10:30:00.000Z',
              'lastOpenedAt': '2026-12-11T11:45:00.000Z',
              'isCompleted': false,
            },
            {
              'contentHash': 'hash-v094-pdf',
              'title': 'Field Guide',
              'author': 'Ada Lovelace',
              'format': 'pdf',
              'fileName': 'guide.pdf',
              'pageCount': 120,
              'addedAt': '2026-12-11T10:30:00.000Z',
              'lastOpenedAt': '2026-12-11T11:50:00.000Z',
              'isCompleted': true,
            },
          ],
          'shelves': [
            {
              'id': 'shelf-v094-1',
              'name': 'Favorites',
              'createdAt': '2026-12-11T10:35:00.000Z',
            },
          ],
          'bookShelves': [
            {'bookHash': 'hash-v094-epub', 'shelfId': 'shelf-v094-1'},
          ],
          'readingProgress': [
            {
              'bookHash': 'hash-v094-epub',
              'lastPage': 7,
              'lastSentenceIndex': 3,
              'lastScrollOffset': 210.5,
              // No anchorParagraphIndex / anchorCharOffset in v0.9.4
              'currentChapter': 'Chapter 8',
              'progress': 0.33,
              'isCompleted': false,
              'lastOpenedAt': '2026-12-11T11:45:00.000Z',
              'updatedAt': '2026-12-11T11:45:00.000Z',
            },
            {
              'bookHash': 'hash-v094-pdf',
              'lastPage': 119,
              'lastSentenceIndex': 0,
              'lastScrollOffset': 0.0,
              'progress': 1.0,
              'isCompleted': true,
              'lastOpenedAt': '2026-12-11T11:50:00.000Z',
              'updatedAt': '2026-12-11T11:50:00.000Z',
            },
          ],
          'bookmarks': [
            {
              'id': 'bm-v094-1',
              'bookHash': 'hash-v094-epub',
              'chapterIndex': 7,
              'paragraphIndex': 4,
              'charOffset': 12,
              'chapterTitle': 'Chapter 8',
              'snippet': 'A quiet passage',
              'createdAt': '2026-12-11T11:40:00.000Z',
              'note': 'Re-read later',
            },
          ],
          'highlights': [
            {
              'id': 'hl-v094-1',
              'bookHash': 'hash-v094-epub',
              'startChapterIndex': 2,
              'startParagraphIndex': 1,
              'startCharOffset': 0,
              'endChapterIndex': 2,
              'endParagraphIndex': 1,
              'endCharOffset': 25,
              'highlightedText': 'Local-first reading focus',
              'colorHex': '#FFD54F',
              'note': 'Key theme',
              // No rectsJson in v0.9.4
              'createdAt': '2026-12-11T11:20:00.000Z',
            },
          ],
          'preferences': {
            'reader_font_family': '',
            'reader_font_size': '20.0',
            'reader_mode': 'paginated',
            'reader_pdf_view_mode': 'reflow',
            'reader_text_alignment': 'unknown_legacy_value',
            'reader_theme_preset': 'gruvboxDark',
            'library_sort_option': 'titleAsc',
          },
        });

        final payload = targetService.parseAndValidateBackupJson(v094Json);
        expect(payload.appVersion, '0.9.4+5');
        expect(
          payload.preferences.containsKey('reader_pdf_view_mode'),
          isFalse,
        );

        final summary = await targetService.restoreBackup(payload);
        expect(summary.matchedBooks, 2);
        expect(summary.shelvesCreated, 1);
        expect(summary.shelfAssignmentsMerged, 1);
        expect(summary.readingProgressUpdated, 2);
        expect(summary.bookmarksMerged, 1);
        expect(summary.highlightsMerged, 1);
        expect(summary.skippedEntries, 0);

        final epubProg = await targetDb.getProgressForDocument('hash-v094-epub');
        expect(epubProg, isNotNull);
        expect(epubProg!.lastReadPageIndex, 7);
        expect(epubProg.lastReadScrollOffset, 210.5);
        expect(epubProg.anchorParagraphIndex, isNull);
        expect(epubProg.anchorCharOffset, isNull);
        expect(epubProg.currentChapter, 'Chapter 8');

        final pdfDoc = await targetDb.getDocumentById('hash-v094-pdf');
        expect(pdfDoc?.isCompleted, isTrue);

        final bookmarks = await targetDb.getBookmarksForDocument(
          'hash-v094-epub',
        );
        expect(bookmarks.single.note, 'Re-read later');

        final highlights = await targetDb.getHighlightsForDocument(
          'hash-v094-epub',
        );
        expect(highlights.single.highlightedText, 'Local-first reading focus');
        expect(highlights.single.note, 'Key theme');
        expect(highlights.single.rectsJson, isNull);

        expect(await targetDb.getSetting('reader_pdf_view_mode'), isNull);
        final allSettings = await targetDb.getAllSettings();
        final hydrated = ReaderSettings.fromSettingsMap(allSettings);
        expect(hydrated.fontFamily, isNotEmpty);
        expect(hydrated.fontSize, 20.0);
        expect(hydrated.mode, ReadingMode.paginated);
        expect(hydrated.textAlignment, ReaderTextAlignment.left);
      },
    );

    test('FilePickerWindows.buildWin32SaveFilterString formats filters', () {
      expect(
        FilePickerWindows.buildWin32SaveFilterString('kawi-backup-2026-04-09.json'),
        'JSON Files (*.json)\x00*.json\x00All Files (*.*)\x00*.*\x00\x00',
      );
      expect(
        FilePickerWindows.buildWin32SaveFilterString('notes.md'),
        'MD Files (*.md)\x00*.md\x00All Files (*.*)\x00*.*\x00\x00',
      );
      expect(
        FilePickerWindows.buildWin32SaveFilterString('plainname'),
        'All Files (*.*)\x00*.*\x00\x00',
      );
    });
  });
}
