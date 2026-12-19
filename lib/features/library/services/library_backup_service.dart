import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../../../core/database/app_database.dart';
import '../../reader/models/document_format.dart';
import '../models/library_backup_models.dart';

class LibraryBackupService {
  LibraryBackupService(this._database);

  static const int currentSchemaVersion = 1;
  static const String appIdentifier = 'kawi';

  final AppDatabase _database;

  static String buildSuggestedFileName([DateTime? now]) {
    final dt = (now ?? DateTime.now()).toLocal();
    final year = dt.year.toString().padLeft(4, '0');
    final month = dt.month.toString().padLeft(2, '0');
    final day = dt.day.toString().padLeft(2, '0');
    return 'kawi-backup-$year-$month-$day.json';
  }

  static const Set<String> deprecatedSettingKeys = {'reader_pdf_view_mode'};

  static bool isPortableSettingKey(String key) =>
      !deprecatedSettingKeys.contains(key) &&
      (key.startsWith('reader_') || key.startsWith('library_'));

  static String _metadataSignature({
    required String title,
    String? author,
    required String format,
  }) {
    final normTitle = title.trim().toLowerCase();
    final normAuthor = (author ?? '').trim().toLowerCase();
    final normFormat = DocumentFormat.normalize(format);
    return '$normTitle\u0000$normAuthor\u0000$normFormat';
  }

  static double _computeProgress(DocumentEntry doc, ReadingProgress? prog) {
    if (doc.isCompleted) return 1.0;
    if (prog == null) return 0.0;
    if (prog.progressFraction != null) {
      return prog.progressFraction!.clamp(0.0, 1.0);
    }
    if (doc.pageCount <= 0) return 0.0;
    return ((prog.lastReadPageIndex + 1) / doc.pageCount).clamp(0.0, 1.0);
  }

  Future<LibraryBackupPayload> createBackupPayload({String? appVersion}) async {
    final docs = await _database.getAllDocuments();
    final shelves = await _database.getAllShelves();
    final docShelves = await _database.getAllDocumentShelves();
    final progresses = await _database.getAllReadingProgresses();
    final bookmarks = await _database.getAllBookmarks();
    final highlights = await _database.getAllHighlights();
    final allSettings = await _database.getAllSettings();

    final progressByDoc = {for (final p in progresses) p.documentId: p};

    final backupDocs = docs
        .map(
          (d) => LibraryBackupDocument(
            contentHash: d.id,
            title: d.title,
            author: d.author,
            format: DocumentFormat.normalize(d.format),
            fileName: p.basename(d.filePath),
            pageCount: d.pageCount,
            addedAt: d.addedAt,
            lastOpenedAt: d.lastReadAt,
            isCompleted: d.isCompleted,
          ),
        )
        .toList(growable: false);

    final backupShelves = shelves
        .map(
          (s) => LibraryBackupShelf(
            id: s.id,
            name: s.name,
            createdAt: s.createdAt,
          ),
        )
        .toList(growable: false);

    final backupBookShelves = docShelves
        .map(
          (ds) => LibraryBackupBookShelf(
            bookHash: ds.documentId,
            shelfId: ds.shelfId,
          ),
        )
        .toList(growable: false);

    final backupProgress = <LibraryBackupReadingProgress>[];
    for (final doc in docs) {
      final prog = progressByDoc[doc.id];
      if (prog == null && doc.lastReadAt == null && !doc.isCompleted) {
        continue;
      }
      backupProgress.add(
        LibraryBackupReadingProgress(
          bookHash: doc.id,
          lastPage: prog?.lastReadPageIndex ?? 0,
          lastSentenceIndex: prog?.lastReadSentenceIndex ?? 0,
          lastScrollOffset: prog?.lastReadScrollOffset ?? 0.0,
          anchorParagraphIndex: prog?.anchorParagraphIndex,
          anchorCharOffset: prog?.anchorCharOffset,
          currentChapter: prog?.currentChapter,
          progress: _computeProgress(doc, prog),
          isCompleted: doc.isCompleted,
          lastOpenedAt: doc.lastReadAt,
          updatedAt: prog?.updatedAt ?? doc.lastReadAt ?? doc.addedAt,
        ),
      );
    }

    final backupBookmarks = bookmarks
        .map(
          (b) => LibraryBackupBookmark(
            id: b.id,
            bookHash: b.documentId,
            chapterIndex: b.chapterIndex,
            paragraphIndex: b.paragraphIndex,
            charOffset: b.charOffset,
            chapterTitle: b.chapterTitle,
            snippet: b.snippet,
            createdAt: b.createdAt,
            note: b.note,
          ),
        )
        .toList(growable: false);

    final backupHighlights = highlights
        .map(
          (h) => LibraryBackupHighlight(
            id: h.id,
            bookHash: h.documentId,
            startChapterIndex: h.startChapterIndex,
            startParagraphIndex: h.startParagraphIndex,
            startCharOffset: h.startCharOffset,
            endChapterIndex: h.endChapterIndex,
            endParagraphIndex: h.endParagraphIndex,
            endCharOffset: h.endCharOffset,
            highlightedText: h.highlightedText,
            colorHex: h.colorHex,
            note: h.note,
            rectsJson: h.rectsJson,
            createdAt: h.createdAt,
          ),
        )
        .toList(growable: false);

    final portablePreferences = <String, String>{};
    final sortedKeys = allSettings.keys.where(isPortableSettingKey).toList()
      ..sort();
    for (final key in sortedKeys) {
      portablePreferences[key] = allSettings[key]!;
    }

    return LibraryBackupPayload(
      schemaVersion: currentSchemaVersion,
      app: appIdentifier,
      appVersion: appVersion,
      exportedAt: DateTime.now().toUtc(),
      books: backupDocs,
      shelves: backupShelves,
      bookShelves: backupBookShelves,
      readingProgress: backupProgress,
      bookmarks: backupBookmarks,
      highlights: backupHighlights,
      preferences: portablePreferences,
    );
  }

  String encodeBackupJson(LibraryBackupPayload payload) {
    return const JsonEncoder.withIndent('  ').convert(payload.toJson());
  }

  LibraryBackupPayload parseAndValidateBackupJson(String rawJson) {
    final Object? decoded;
    try {
      decoded = jsonDecode(rawJson);
    } on FormatException catch (e) {
      throw BackupValidationException(
        'Invalid JSON format: ${e.message}',
      );
    }

    if (decoded is! Map<String, dynamic>) {
      throw const BackupValidationException(
        'Backup file must contain a JSON object at the root.',
      );
    }

    final schemaVersion = decoded['schemaVersion'];
    if (schemaVersion is! int) {
      throw const BackupValidationException(
        'Backup file is missing a valid integer "schemaVersion".',
      );
    }
    if (schemaVersion < 1 || schemaVersion > currentSchemaVersion) {
      throw BackupValidationException(
        'Unsupported backup schemaVersion $schemaVersion '
        '(supported: 1..$currentSchemaVersion).',
      );
    }

    final app = decoded['app'];
    if (app != null && app is! String) {
      throw const BackupValidationException(
        'Invalid "app" metadata in backup file.',
      );
    }
    if (app is String && app.isNotEmpty && app != appIdentifier) {
      throw BackupValidationException(
        'Unrecognized backup source "$app" (expected "$appIdentifier").',
      );
    }

    final exportedAt = _requireDateTime(decoded['exportedAt'], 'exportedAt');
    final appVersion = _optionalString(decoded['appVersion'], 'appVersion');

    final books = _parseList(
      decoded['books'],
      'books',
      _parseBook,
    );
    final shelves = _parseList(
      decoded['shelves'],
      'shelves',
      _parseShelf,
    );
    final bookShelves = _parseList(
      decoded['bookShelves'],
      'bookShelves',
      _parseBookShelf,
    );
    final readingProgress = _parseList(
      decoded['readingProgress'],
      'readingProgress',
      _parseReadingProgress,
    );
    final bookmarks = _parseList(
      decoded['bookmarks'],
      'bookmarks',
      _parseBookmark,
    );
    final highlights = _parseList(
      decoded['highlights'],
      'highlights',
      _parseHighlight,
    );
    final preferences = _parsePreferences(decoded['preferences']);

    return LibraryBackupPayload(
      schemaVersion: schemaVersion,
      app: (app as String?) ?? appIdentifier,
      appVersion: appVersion,
      exportedAt: exportedAt,
      books: books,
      shelves: shelves,
      bookShelves: bookShelves,
      readingProgress: readingProgress,
      bookmarks: bookmarks,
      highlights: highlights,
      preferences: preferences,
    );
  }

  Future<BackupRestoreSummary> restoreBackup(
    LibraryBackupPayload payload, {
    @visibleForTesting void Function()? beforeCommitHook,
  }) async {
    return _database.transaction(() async {
      final localDocs = await _database.getAllDocuments();
      final localDocsById = {for (final doc in localDocs) doc.id: doc};
      final docsByMetadata = <String, List<DocumentEntry>>{};
      for (final doc in localDocs) {
        final sig = _metadataSignature(
          title: doc.title,
          author: doc.author,
          format: doc.format,
        );
        docsByMetadata.putIfAbsent(sig, () => []).add(doc);
      }

      final resolvedBookIds = <String, String>{};
      var matchedByHash = 0;
      var matchedByMetadata = 0;
      var unmatchedBooks = 0;

      for (final backupBook in payload.books) {
        final directMatch = localDocsById[backupBook.contentHash];
        if (directMatch != null) {
          resolvedBookIds[backupBook.contentHash] = directMatch.id;
          matchedByHash++;
          continue;
        }

        final sig = _metadataSignature(
          title: backupBook.title,
          author: backupBook.author,
          format: backupBook.format,
        );
        final candidates = docsByMetadata[sig];
        if (candidates != null && candidates.length == 1) {
          resolvedBookIds[backupBook.contentHash] = candidates.first.id;
          matchedByMetadata++;
        } else {
          unmatchedBooks++;
        }
      }

      final localShelves = await _database.getAllShelves();
      final shelvesById = {for (final s in localShelves) s.id: s};
      final shelvesByName = <String, Shelf>{
        for (final s in localShelves) s.name.trim().toLowerCase(): s,
      };
      final resolvedShelfIds = <String, String>{};
      var shelvesCreated = 0;
      var shelvesMatched = 0;

      for (final backupShelf in payload.shelves) {
        final existingById = shelvesById[backupShelf.id];
        if (existingById != null) {
          resolvedShelfIds[backupShelf.id] = existingById.id;
          shelvesMatched++;
          continue;
        }

        final normName = backupShelf.name.trim().toLowerCase();
        final existingByName = shelvesByName[normName];
        if (existingByName != null) {
          resolvedShelfIds[backupShelf.id] = existingByName.id;
          shelvesMatched++;
          continue;
        }

        await _database.insertShelf(
          ShelvesCompanion.insert(
            id: backupShelf.id,
            name: backupShelf.name.trim(),
            createdAt: backupShelf.createdAt,
          ),
        );
        final createdShelf = Shelf(
          id: backupShelf.id,
          name: backupShelf.name.trim(),
          createdAt: backupShelf.createdAt,
        );
        shelvesById[createdShelf.id] = createdShelf;
        shelvesByName[normName] = createdShelf;
        resolvedShelfIds[backupShelf.id] = createdShelf.id;
        shelvesCreated++;
      }

      var skippedEntries = 0;
      var shelfAssignmentsMerged = 0;
      for (final link in payload.bookShelves) {
        final localDocId = resolvedBookIds[link.bookHash];
        final localShelfId = resolvedShelfIds[link.shelfId];
        if (localDocId == null || localShelfId == null) {
          skippedEntries++;
          continue;
        }
        await _database.addDocumentToShelf(localDocId, localShelfId);
        shelfAssignmentsMerged++;
      }

      var readingProgressUpdated = 0;
      for (final prog in payload.readingProgress) {
        final localDocId = resolvedBookIds[prog.bookHash];
        if (localDocId == null) {
          skippedEntries++;
          continue;
        }
        final localDoc = localDocsById[localDocId];
        if (localDoc == null) {
          skippedEntries++;
          continue;
        }

        final existingProg = await _database.getProgressForDocument(localDocId);
        final shouldApplyProgress =
            existingProg == null ||
            !prog.updatedAt.isBefore(existingProg.updatedAt);

        if (shouldApplyProgress) {
          await _database.updateProgress(
            ReadingProgressesCompanion(
              documentId: Value(localDocId),
              lastReadPageIndex: Value(prog.lastPage),
              lastReadSentenceIndex: Value(prog.lastSentenceIndex),
              lastReadScrollOffset: Value(prog.lastScrollOffset),
              anchorParagraphIndex: Value(prog.anchorParagraphIndex),
              anchorCharOffset: Value(prog.anchorCharOffset),
              progressFraction: Value(
                prog.progress > 0 ? prog.progress.clamp(0.0, 1.0) : null,
              ),
              currentChapter: Value(prog.currentChapter),
              updatedAt: Value(prog.updatedAt),
            ),
          );
        }

        final mergedLastReadAt = _pickLaterDate(
          localDoc.lastReadAt,
          prog.lastOpenedAt,
        );
        final mergedCompleted =
            localDoc.isCompleted ||
            (shouldApplyProgress && prog.isCompleted);

        if (mergedLastReadAt != localDoc.lastReadAt ||
            mergedCompleted != localDoc.isCompleted) {
          await _database.updateDocumentReadingState(
            localDocId,
            lastReadAt: mergedLastReadAt,
            isCompleted: mergedCompleted,
          );
          localDocsById[localDocId] = localDoc.copyWith(
            lastReadAt: Value(mergedLastReadAt),
            isCompleted: mergedCompleted,
          );
        }

        if (shouldApplyProgress) {
          readingProgressUpdated++;
        }
      }

      final existingBookmarks = await _database.getAllBookmarks();
      final existingBookmarkIds = existingBookmarks.map((b) => b.id).toSet();
      final existingBookmarkAnchors = existingBookmarks
          .map(
            (b) => _bookmarkAnchorKey(
              b.documentId,
              b.chapterIndex,
              b.paragraphIndex,
              b.charOffset,
            ),
          )
          .toSet();

      var bookmarksMerged = 0;
      for (final bm in payload.bookmarks) {
        final localDocId = resolvedBookIds[bm.bookHash];
        if (localDocId == null) {
          skippedEntries++;
          continue;
        }
        final anchorKey = _bookmarkAnchorKey(
          localDocId,
          bm.chapterIndex,
          bm.paragraphIndex,
          bm.charOffset,
        );
        if (existingBookmarkIds.contains(bm.id) ||
            existingBookmarkAnchors.contains(anchorKey)) {
          continue;
        }
        await _database.insertBookmark(
          BookmarksCompanion.insert(
            id: bm.id,
            documentId: localDocId,
            chapterIndex: bm.chapterIndex,
            paragraphIndex: bm.paragraphIndex,
            charOffset: bm.charOffset,
            chapterTitle: Value(bm.chapterTitle),
            snippet: bm.snippet,
            createdAt: bm.createdAt,
            note: Value(bm.note),
          ),
        );
        existingBookmarkIds.add(bm.id);
        existingBookmarkAnchors.add(anchorKey);
        bookmarksMerged++;
      }

      final existingHighlights = await _database.getAllHighlights();
      final existingHighlightsById = {
        for (final h in existingHighlights) h.id: h,
      };
      final existingHighlightsBySpan = {
        for (final h in existingHighlights)
          _highlightSpanKey(
            h.documentId,
            h.startChapterIndex,
            h.startParagraphIndex,
            h.startCharOffset,
            h.endChapterIndex,
            h.endParagraphIndex,
            h.endCharOffset,
          ): h,
      };

      var highlightsMerged = 0;
      for (final hl in payload.highlights) {
        final localDocId = resolvedBookIds[hl.bookHash];
        if (localDocId == null) {
          skippedEntries++;
          continue;
        }
        final spanKey = _highlightSpanKey(
          localDocId,
          hl.startChapterIndex,
          hl.startParagraphIndex,
          hl.startCharOffset,
          hl.endChapterIndex,
          hl.endParagraphIndex,
          hl.endCharOffset,
        );
        final existing =
            existingHighlightsById[hl.id] ?? existingHighlightsBySpan[spanKey];
        if (existing != null) {
          final hasNewNote =
              (existing.note == null || existing.note!.trim().isEmpty) &&
              hl.note != null &&
              hl.note!.trim().isNotEmpty;
          if (hasNewNote) {
            await _database.updateHighlightNote(existing.id, hl.note);
            highlightsMerged++;
          }
          continue;
        }

        await _database.insertHighlight(
          HighlightsCompanion.insert(
            id: hl.id,
            documentId: localDocId,
            startChapterIndex: hl.startChapterIndex,
            startParagraphIndex: hl.startParagraphIndex,
            startCharOffset: hl.startCharOffset,
            endChapterIndex: hl.endChapterIndex,
            endParagraphIndex: hl.endParagraphIndex,
            endCharOffset: hl.endCharOffset,
            highlightedText: hl.highlightedText,
            colorHex: hl.colorHex,
            note: Value(hl.note),
            rectsJson: Value(hl.rectsJson),
            createdAt: hl.createdAt,
          ),
        );
        final inserted = HighlightEntry(
          id: hl.id,
          documentId: localDocId,
          startChapterIndex: hl.startChapterIndex,
          startParagraphIndex: hl.startParagraphIndex,
          startCharOffset: hl.startCharOffset,
          endChapterIndex: hl.endChapterIndex,
          endParagraphIndex: hl.endParagraphIndex,
          endCharOffset: hl.endCharOffset,
          highlightedText: hl.highlightedText,
          colorHex: hl.colorHex,
          note: hl.note,
          createdAt: hl.createdAt,
        );
        existingHighlightsById[hl.id] = inserted;
        existingHighlightsBySpan[spanKey] = inserted;
        highlightsMerged++;
      }

      var preferencesRestored = 0;
      for (final entry in payload.preferences.entries) {
        if (!isPortableSettingKey(entry.key)) continue;
        await _database.setSetting(entry.key, entry.value);
        preferencesRestored++;
      }

      beforeCommitHook?.call();

      return BackupRestoreSummary(
        matchedByHash: matchedByHash,
        matchedByMetadata: matchedByMetadata,
        unmatchedBooks: unmatchedBooks,
        shelvesCreated: shelvesCreated,
        shelvesMatched: shelvesMatched,
        shelfAssignmentsMerged: shelfAssignmentsMerged,
        readingProgressUpdated: readingProgressUpdated,
        bookmarksMerged: bookmarksMerged,
        highlightsMerged: highlightsMerged,
        preferencesRestored: preferencesRestored,
        skippedEntries: skippedEntries,
      );
    });
  }

  static DateTime? _pickLaterDate(DateTime? a, DateTime? b) {
    if (a == null) return b;
    if (b == null) return a;
    return a.isAfter(b) ? a : b;
  }

  static String _bookmarkAnchorKey(
    String docId,
    int chapterIndex,
    int paragraphIndex,
    int charOffset,
  ) => '$docId:$chapterIndex:$paragraphIndex:$charOffset';

  static String _highlightSpanKey(
    String docId,
    int startChapter,
    int startParagraph,
    int startChar,
    int endChapter,
    int endParagraph,
    int endChar,
  ) =>
      '$docId:$startChapter:$startParagraph:$startChar:$endChapter:$endParagraph:$endChar';

  static List<T> _parseList<T>(
    Object? raw,
    String fieldName,
    T Function(Map<String, dynamic> map) parser,
  ) {
    if (raw == null) return const [];
    if (raw is! List) {
      throw BackupValidationException('"$fieldName" must be a JSON array.');
    }
    final result = <T>[];
    for (var i = 0; i < raw.length; i++) {
      final item = raw[i];
      if (item is! Map<String, dynamic>) {
        throw BackupValidationException(
          '"$fieldName[$i]" must be a JSON object.',
        );
      }
      result.add(parser(item));
    }
    return result;
  }

  static Map<String, String> _parsePreferences(Object? raw) {
    if (raw == null) return const {};
    if (raw is! Map) {
      throw const BackupValidationException(
        '"preferences" must be a JSON object.',
      );
    }
    final result = <String, String>{};
    for (final entry in raw.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key is! String || value is! String) {
        throw const BackupValidationException(
          '"preferences" entries must map string keys to string values.',
        );
      }
      if (isPortableSettingKey(key)) {
        result[key] = value;
      }
    }
    return result;
  }

  static LibraryBackupDocument _parseBook(Map<String, dynamic> map) {
    return LibraryBackupDocument(
      contentHash: _requireNonEmptyString(map['contentHash'], 'books.contentHash'),
      title: _requireString(map['title'], 'books.title'),
      author: _optionalString(map['author'], 'books.author'),
      format: _requireNonEmptyString(map['format'], 'books.format'),
      fileName: _optionalString(map['fileName'], 'books.fileName') ?? '',
      pageCount: _optionalInt(map['pageCount'], 'books.pageCount') ?? 0,
      addedAt: _requireDateTime(map['addedAt'], 'books.addedAt'),
      lastOpenedAt: _optionalDateTime(map['lastOpenedAt'], 'books.lastOpenedAt'),
      isCompleted: _optionalBool(map['isCompleted'], 'books.isCompleted') ?? false,
    );
  }

  static LibraryBackupShelf _parseShelf(Map<String, dynamic> map) {
    return LibraryBackupShelf(
      id: _requireNonEmptyString(map['id'], 'shelves.id'),
      name: _requireNonEmptyString(map['name'], 'shelves.name'),
      createdAt: _requireDateTime(map['createdAt'], 'shelves.createdAt'),
    );
  }

  static LibraryBackupBookShelf _parseBookShelf(Map<String, dynamic> map) {
    return LibraryBackupBookShelf(
      bookHash: _requireNonEmptyString(map['bookHash'], 'bookShelves.bookHash'),
      shelfId: _requireNonEmptyString(map['shelfId'], 'bookShelves.shelfId'),
    );
  }

  static LibraryBackupReadingProgress _parseReadingProgress(
    Map<String, dynamic> map,
  ) {
    return LibraryBackupReadingProgress(
      bookHash: _requireNonEmptyString(
        map['bookHash'],
        'readingProgress.bookHash',
      ),
      lastPage: _optionalInt(map['lastPage'], 'readingProgress.lastPage') ?? 0,
      lastSentenceIndex:
          _optionalInt(
            map['lastSentenceIndex'],
            'readingProgress.lastSentenceIndex',
          ) ??
          0,
      lastScrollOffset:
          _optionalDouble(
            map['lastScrollOffset'],
            'readingProgress.lastScrollOffset',
          ) ??
          0.0,
      anchorParagraphIndex: _optionalInt(
        map['anchorParagraphIndex'],
        'readingProgress.anchorParagraphIndex',
      ),
      anchorCharOffset: _optionalInt(
        map['anchorCharOffset'],
        'readingProgress.anchorCharOffset',
      ),
      currentChapter: _optionalString(
        map['currentChapter'],
        'readingProgress.currentChapter',
      ),
      progress:
          _optionalDouble(map['progress'], 'readingProgress.progress') ?? 0.0,
      isCompleted:
          _optionalBool(map['isCompleted'], 'readingProgress.isCompleted') ??
          false,
      lastOpenedAt: _optionalDateTime(
        map['lastOpenedAt'],
        'readingProgress.lastOpenedAt',
      ),
      updatedAt: _requireDateTime(
        map['updatedAt'],
        'readingProgress.updatedAt',
      ),
    );
  }

  static LibraryBackupBookmark _parseBookmark(Map<String, dynamic> map) {
    return LibraryBackupBookmark(
      id: _requireNonEmptyString(map['id'], 'bookmarks.id'),
      bookHash: _requireNonEmptyString(map['bookHash'], 'bookmarks.bookHash'),
      chapterIndex: _requireInt(map['chapterIndex'], 'bookmarks.chapterIndex'),
      paragraphIndex: _requireInt(
        map['paragraphIndex'],
        'bookmarks.paragraphIndex',
      ),
      charOffset: _requireInt(map['charOffset'], 'bookmarks.charOffset'),
      chapterTitle: _optionalString(
        map['chapterTitle'],
        'bookmarks.chapterTitle',
      ),
      snippet: _requireString(map['snippet'], 'bookmarks.snippet'),
      createdAt: _requireDateTime(map['createdAt'], 'bookmarks.createdAt'),
      note: _optionalString(map['note'], 'bookmarks.note'),
    );
  }

  static LibraryBackupHighlight _parseHighlight(Map<String, dynamic> map) {
    return LibraryBackupHighlight(
      id: _requireNonEmptyString(map['id'], 'highlights.id'),
      bookHash: _requireNonEmptyString(map['bookHash'], 'highlights.bookHash'),
      startChapterIndex: _requireInt(
        map['startChapterIndex'],
        'highlights.startChapterIndex',
      ),
      startParagraphIndex: _requireInt(
        map['startParagraphIndex'],
        'highlights.startParagraphIndex',
      ),
      startCharOffset: _requireInt(
        map['startCharOffset'],
        'highlights.startCharOffset',
      ),
      endChapterIndex: _requireInt(
        map['endChapterIndex'],
        'highlights.endChapterIndex',
      ),
      endParagraphIndex: _requireInt(
        map['endParagraphIndex'],
        'highlights.endParagraphIndex',
      ),
      endCharOffset: _requireInt(
        map['endCharOffset'],
        'highlights.endCharOffset',
      ),
      highlightedText: _requireString(
        map['highlightedText'],
        'highlights.highlightedText',
      ),
      colorHex: _requireNonEmptyString(map['colorHex'], 'highlights.colorHex'),
      note: _optionalString(map['note'], 'highlights.note'),
      rectsJson: _optionalString(map['rectsJson'], 'highlights.rectsJson'),
      createdAt: _requireDateTime(map['createdAt'], 'highlights.createdAt'),
    );
  }

  static String _requireString(Object? value, String field) {
    if (value is! String) {
      throw BackupValidationException('"$field" must be a string.');
    }
    return value;
  }

  static String _requireNonEmptyString(Object? value, String field) {
    if (value is! String || value.trim().isEmpty) {
      throw BackupValidationException('"$field" must be a non-empty string.');
    }
    return value;
  }

  static String? _optionalString(Object? value, String field) {
    if (value == null) return null;
    if (value is! String) {
      throw BackupValidationException('"$field" must be a string or null.');
    }
    return value;
  }

  static int _requireInt(Object? value, String field) {
    if (value is! int) {
      throw BackupValidationException('"$field" must be an integer.');
    }
    return value;
  }

  static int? _optionalInt(Object? value, String field) {
    if (value == null) return null;
    if (value is! int) {
      throw BackupValidationException('"$field" must be an integer or null.');
    }
    return value;
  }

  static double? _optionalDouble(Object? value, String field) {
    if (value == null) return null;
    if (value is num) return value.toDouble();
    throw BackupValidationException('"$field" must be a number or null.');
  }

  static bool? _optionalBool(Object? value, String field) {
    if (value == null) return null;
    if (value is! bool) {
      throw BackupValidationException('"$field" must be a boolean or null.');
    }
    return value;
  }

  static DateTime _requireDateTime(Object? value, String field) {
    final raw = _requireNonEmptyString(value, field);
    final parsed = DateTime.tryParse(raw);
    if (parsed == null) {
      throw BackupValidationException(
        '"$field" is not a valid ISO-8601 timestamp.',
      );
    }
    return parsed;
  }

  static DateTime? _optionalDateTime(Object? value, String field) {
    if (value == null) return null;
    return _requireDateTime(value, field);
  }
}
