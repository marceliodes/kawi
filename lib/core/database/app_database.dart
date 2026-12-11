import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;

import '../../features/reader/models/document_format.dart';
import '../utils/app_data_directory.dart';

import 'tables/app_settings.dart';
import 'tables/bookmarks.dart';
import 'tables/document_shelves.dart';
import 'tables/documents.dart';
import 'tables/highlights.dart';
import 'tables/reading_progress.dart';
import 'tables/shelves.dart';

part 'app_database.g.dart';

@DriftDatabase(
  tables: [
    Documents,
    ReadingProgresses,
    Shelves,
    DocumentShelves,
    AppSettings,
    Bookmarks,
    Highlights,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase([QueryExecutor? e]) : super(e ?? _openConnection());

  @override
  int get schemaVersion => 4;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
    },
    onUpgrade: (m, from, to) async {
      if (from < 2) {
        await m.createTable(appSettings);
        await m.addColumn(readingProgresses, readingProgresses.currentChapter);
      }
      if (from < 3) {
        await m.createTable(bookmarks);
      }
      if (from < 4) {
        await m.createTable(highlights);
      }
    },
  );

  Stream<List<DocumentEntry>> watchAllDocuments() {
    return (select(documents)..orderBy([
          (t) => OrderingTerm(expression: t.addedAt, mode: OrderingMode.desc),
        ]))
        .watch();
  }

  Stream<List<DocumentEntry>> watchCompleted() {
    return (select(documents)
          ..where((t) => t.isCompleted.equals(true))
          ..orderBy([
            (t) =>
                OrderingTerm(expression: t.lastReadAt, mode: OrderingMode.desc),
          ]))
        .watch();
  }

  Stream<List<DocumentEntry>> watchDocumentsInShelf(String shelfId) {
    final query =
        select(documents).join([
            innerJoin(
              documentShelves,
              documentShelves.documentId.equalsExp(documents.id),
            ),
          ])
          ..where(documentShelves.shelfId.equals(shelfId))
          ..orderBy([
            OrderingTerm(
              expression: documents.addedAt,
              mode: OrderingMode.desc,
            ),
          ]);

    return query.watch().map(
      (rows) => rows.map((r) => r.readTable(documents)).toList(),
    );
  }

  Stream<List<Shelf>> watchAllShelves() {
    return (select(
      shelves,
    )..orderBy([(t) => OrderingTerm(expression: t.name)])).watch();
  }

  Future<DocumentEntry?> getDocumentById(String id) {
    return (select(documents)..where((t) => t.id.equals(id))).getSingleOrNull();
  }

  Future<void> insertOrUpdateDocument(DocumentsCompanion doc) {
    return into(documents).insertOnConflictUpdate(doc);
  }

  Future<void> updateDocumentCover(String id, String coverPath) {
    return (update(documents)..where((t) => t.id.equals(id))).write(
      DocumentsCompanion(coverPath: Value(coverPath)),
    );
  }

  Future<void> updateDocumentPageCount(String id, int pageCount) {
    return (update(documents)..where((t) => t.id.equals(id))).write(
      DocumentsCompanion(pageCount: Value(pageCount)),
    );
  }

  Future<List<DocumentEntry>> getUncompletedDocuments() {
    return (select(documents)
          ..where((t) => t.isCompleted.equals(false))
          ..orderBy([
            (t) => OrderingTerm(expression: t.addedAt, mode: OrderingMode.desc),
          ]))
        .get();
  }

  Future<void> markDocumentsAsCompleted(Iterable<String> documentIds) async {
    final ids = documentIds.toSet().toList(growable: false);
    if (ids.isEmpty) return;

    final now = DateTime.now();
    await transaction(() async {
      for (final id in ids) {
        final doc = await getDocumentById(id);
        if (doc == null) continue;

        await (update(documents)..where((t) => t.id.equals(id))).write(
          DocumentsCompanion(
            isCompleted: const Value(true),
            lastReadAt: Value(now),
          ),
        );

        final existingProgress = await getProgressForDocument(id);
        final isReflowable =
            DocumentFormat.isReflowable(doc.format) ||
            DocumentFormat.isReflowable(doc.filePath);
        final targetPage = isReflowable
            ? (existingProgress?.lastReadPageIndex ?? 0)
            : (doc.pageCount > 0 ? doc.pageCount - 1 : 0);

        await updateProgress(
          ReadingProgressesCompanion(
            documentId: Value(id),
            lastReadPageIndex: Value(targetPage),
            lastReadSentenceIndex: Value(
              existingProgress?.lastReadSentenceIndex ?? 0,
            ),
            lastReadScrollOffset: Value(
              existingProgress?.lastReadScrollOffset ?? 0.0,
            ),
            currentChapter: Value(existingProgress?.currentChapter),
            updatedAt: Value(now),
          ),
        );
      }
    });
  }

  Future<void> markDocumentsAsIncomplete(Iterable<String> documentIds) async {
    final ids = documentIds.toSet().toList(growable: false);
    if (ids.isEmpty) return;

    await (update(documents)..where((t) => t.id.isIn(ids))).write(
      const DocumentsCompanion(isCompleted: Value(false)),
    );
  }

  Future<void> deleteDocumentById(String id) {
    return transaction(() async {
      await (delete(documentShelves)..where((t) => t.documentId.equals(id)))
          .go();
      await (delete(
        readingProgresses,
      )..where((t) => t.documentId.equals(id))).go();
      await (delete(bookmarks)..where((t) => t.documentId.equals(id))).go();
      await (delete(highlights)..where((t) => t.documentId.equals(id))).go();
      await (delete(documents)..where((t) => t.id.equals(id))).go();
    });
  }

  Future<void> insertShelf(ShelvesCompanion shelf) {
    return into(shelves).insert(shelf);
  }

  Future<void> renameShelf(String id, String newName) {
    return (update(shelves)..where((t) => t.id.equals(id))).write(
      ShelvesCompanion(name: Value(newName)),
    );
  }

  Future<void> deleteShelf(String id) {
    return transaction(() async {
      await (delete(documentShelves)..where((t) => t.shelfId.equals(id))).go();
      await (delete(shelves)..where((t) => t.id.equals(id))).go();
    });
  }

  Future<void> addDocumentToShelf(String documentId, String shelfId) {
    return into(documentShelves).insertOnConflictUpdate(
      DocumentShelvesCompanion(
        documentId: Value(documentId),
        shelfId: Value(shelfId),
      ),
    );
  }

  Future<void> addDocumentsToShelf(
    Iterable<String> documentIds,
    String shelfId,
  ) async {
    final ids = documentIds.toSet().toList(growable: false);
    if (ids.isEmpty) return;
    await transaction(() async {
      for (final id in ids) {
        await addDocumentToShelf(id, shelfId);
      }
    });
  }

  Future<void> removeDocumentFromShelf(String documentId, String shelfId) {
    return (delete(documentShelves)..where(
          (t) => t.documentId.equals(documentId) & t.shelfId.equals(shelfId),
        ))
        .go();
  }

  Future<List<DocumentEntry>> getDocumentsNotInShelf(String shelfId) async {
    final assignedDocs = await (select(
      documentShelves,
    )..where((t) => t.shelfId.equals(shelfId))).get();
    final assignedIds = assignedDocs.map((d) => d.documentId).toSet();
    final all =
        await (select(documents)..orderBy([
              (t) =>
                  OrderingTerm(expression: t.addedAt, mode: OrderingMode.desc),
            ]))
            .get();
    return all.where((d) => !assignedIds.contains(d.id)).toList();
  }

  Stream<ReadingProgress?> watchProgressForDocument(String documentId) {
    return (select(
      readingProgresses,
    )..where((t) => t.documentId.equals(documentId))).watchSingleOrNull();
  }

  Future<ReadingProgress?> getProgressForDocument(String documentId) {
    return (select(
      readingProgresses,
    )..where((t) => t.documentId.equals(documentId))).getSingleOrNull();
  }

  Future<void> updateProgress(ReadingProgressesCompanion progress) {
    return into(readingProgresses).insertOnConflictUpdate(progress);
  }

  Future<String?> getSetting(String key) async {
    final query = select(appSettings)..where((t) => t.key.equals(key));
    final row = await query.getSingleOrNull();
    return row?.value;
  }

  Stream<String?> watchSetting(String key) {
    final query = select(appSettings)..where((t) => t.key.equals(key));
    return query.watchSingleOrNull().map((row) => row?.value);
  }

  Future<void> setSetting(String key, String value) {
    return into(appSettings).insertOnConflictUpdate(
      AppSettingsCompanion(key: Value(key), value: Value(value)),
    );
  }

  Future<Map<String, String>> getAllSettings() async {
    final rows = await select(appSettings).get();
    return {for (final row in rows) row.key: row.value};
  }

  Stream<List<BookmarkEntry>> watchBookmarksForDocument(String documentId) {
    return (select(bookmarks)
          ..where((t) => t.documentId.equals(documentId))
          ..orderBy([
            (t) =>
                OrderingTerm(expression: t.createdAt, mode: OrderingMode.desc),
          ]))
        .watch();
  }

  Future<List<BookmarkEntry>> getBookmarksForDocument(String documentId) {
    return (select(bookmarks)
          ..where((t) => t.documentId.equals(documentId))
          ..orderBy([
            (t) =>
                OrderingTerm(expression: t.createdAt, mode: OrderingMode.desc),
          ]))
        .get();
  }

  Future<void> insertBookmark(BookmarksCompanion bookmark) {
    return into(bookmarks).insertOnConflictUpdate(bookmark);
  }

  Future<void> deleteBookmark(String id) {
    return (delete(bookmarks)..where((t) => t.id.equals(id))).go();
  }

  Future<void> deleteBookmarkByAnchor({
    required String documentId,
    required int chapterIndex,
    required int paragraphIndex,
    required int charOffset,
  }) {
    return (delete(bookmarks)..where(
          (t) =>
              t.documentId.equals(documentId) &
              t.chapterIndex.equals(chapterIndex) &
              t.paragraphIndex.equals(paragraphIndex) &
              t.charOffset.equals(charOffset),
        ))
        .go();
  }

  Stream<List<HighlightEntry>> watchHighlightsForDocument(String documentId) {
    return (select(highlights)
          ..where((t) => t.documentId.equals(documentId))
          ..orderBy([
            (t) => OrderingTerm(expression: t.startChapterIndex),
            (t) => OrderingTerm(expression: t.startParagraphIndex),
            (t) => OrderingTerm(expression: t.startCharOffset),
          ]))
        .watch();
  }

  Future<List<HighlightEntry>> getHighlightsForDocument(String documentId) {
    return (select(highlights)
          ..where((t) => t.documentId.equals(documentId))
          ..orderBy([
            (t) => OrderingTerm(expression: t.startChapterIndex),
            (t) => OrderingTerm(expression: t.startParagraphIndex),
            (t) => OrderingTerm(expression: t.startCharOffset),
          ]))
        .get();
  }

  Future<List<HighlightEntry>> getHighlightsForChapter({
    required String documentId,
    required int chapterIndex,
  }) {
    return (select(highlights)
          ..where(
            (t) =>
                t.documentId.equals(documentId) &
                t.startChapterIndex.isSmallerOrEqualValue(chapterIndex) &
                t.endChapterIndex.isBiggerOrEqualValue(chapterIndex),
          )
          ..orderBy([
            (t) => OrderingTerm(expression: t.startParagraphIndex),
            (t) => OrderingTerm(expression: t.startCharOffset),
          ]))
        .get();
  }

  Stream<List<HighlightEntry>> watchHighlightsForChapter({
    required String documentId,
    required int chapterIndex,
  }) {
    return (select(highlights)
          ..where(
            (t) =>
                t.documentId.equals(documentId) &
                t.startChapterIndex.isSmallerOrEqualValue(chapterIndex) &
                t.endChapterIndex.isBiggerOrEqualValue(chapterIndex),
          )
          ..orderBy([
            (t) => OrderingTerm(expression: t.startParagraphIndex),
            (t) => OrderingTerm(expression: t.startCharOffset),
          ]))
        .watch();
  }

  Future<void> insertHighlight(HighlightsCompanion highlight) {
    return into(highlights).insertOnConflictUpdate(highlight);
  }

  Future<void> updateHighlightNote(String id, String? note) {
    return (update(highlights)..where((t) => t.id.equals(id))).write(
      HighlightsCompanion(note: Value(note)),
    );
  }

  Future<void> updateHighlightColor(String id, String colorHex) {
    return (update(highlights)..where((t) => t.id.equals(id))).write(
      HighlightsCompanion(colorHex: Value(colorHex)),
    );
  }

  Future<void> deleteHighlight(String id) {
    return (delete(highlights)..where((t) => t.id.equals(id))).go();
  }

  Future<void> deleteHighlightsBatch(List<String> ids) async {
    if (ids.isEmpty) return;
    final uniqueIds = ids.toSet().toList(growable: false);
    await transaction(() async {
      const chunkSize = 500;
      for (var i = 0; i < uniqueIds.length; i += chunkSize) {
        final end = (i + chunkSize).clamp(0, uniqueIds.length);
        final chunk = uniqueIds.sublist(i, end);
        await (delete(highlights)..where((t) => t.id.isIn(chunk))).go();
      }
    });
  }

  Future<void> updateHighlightsColorBatch(
    List<String> ids,
    String colorHex,
  ) async {
    if (ids.isEmpty) return;
    final uniqueIds = ids.toSet().toList(growable: false);
    await transaction(() async {
      const chunkSize = 500;
      for (var i = 0; i < uniqueIds.length; i += chunkSize) {
        final end = (i + chunkSize).clamp(0, uniqueIds.length);
        final chunk = uniqueIds.sublist(i, end);
        await (update(highlights)..where((t) => t.id.isIn(chunk))).write(
          HighlightsCompanion(colorHex: Value(colorHex)),
        );
      }
    });
  }

  Future<void> deleteHighlightsForDocument(String documentId) {
    return (delete(
      highlights,
    )..where((t) => t.documentId.equals(documentId))).go();
  }

  Future<List<DocumentEntry>> getAllDocuments() {
    return (select(documents)..orderBy([
          (t) => OrderingTerm(expression: t.addedAt, mode: OrderingMode.desc),
        ]))
        .get();
  }

  Future<List<Shelf>> getAllShelves() {
    return (select(
      shelves,
    )..orderBy([(t) => OrderingTerm(expression: t.createdAt)])).get();
  }

  Future<List<DocumentShelf>> getAllDocumentShelves() {
    return select(documentShelves).get();
  }

  Future<List<ReadingProgress>> getAllReadingProgresses() {
    return select(readingProgresses).get();
  }

  Future<List<BookmarkEntry>> getAllBookmarks() {
    return (select(bookmarks)..orderBy([
          (t) => OrderingTerm(expression: t.createdAt),
        ]))
        .get();
  }

  Future<List<HighlightEntry>> getAllHighlights() {
    return (select(highlights)..orderBy([
          (t) => OrderingTerm(expression: t.createdAt),
        ]))
        .get();
  }

  Future<void> updateDocumentReadingState(
    String id, {
    DateTime? lastReadAt,
    bool? isCompleted,
  }) {
    return (update(documents)..where((t) => t.id.equals(id))).write(
      DocumentsCompanion(
        lastReadAt: lastReadAt != null ? Value(lastReadAt) : const Value.absent(),
        isCompleted:
            isCompleted != null ? Value(isCompleted) : const Value.absent(),
      ),
    );
  }

  Future<LibraryDataSummary> getLibraryDataSummary() async {
    final docsCount = await documents.count().getSingle();
    final shelvesCount = await shelves.count().getSingle();
    final bookmarksCount = await bookmarks.count().getSingle();
    final highlightsCount = await highlights.count().getSingle();
    return LibraryDataSummary(
      documentCount: docsCount,
      shelfCount: shelvesCount,
      bookmarkCount: bookmarksCount,
      highlightCount: highlightsCount,
    );
  }
}

class LibraryDataSummary {
  const LibraryDataSummary({
    required this.documentCount,
    required this.shelfCount,
    required this.bookmarkCount,
    required this.highlightCount,
  });

  final int documentCount;
  final int shelfCount;
  final int bookmarkCount;
  final int highlightCount;
}

LazyDatabase _openConnection() {
  return LazyDatabase(() async {
    if (Platform.environment.containsKey('FLUTTER_TEST')) {
      return NativeDatabase.memory();
    }
    try {
      final dbFolder = await getKawiDataDirectory();
      final file = File(p.join(dbFolder.path, 'kawi', 'kawi.db'));
      if (!await file.parent.exists()) {
        await file.parent.create(recursive: true);
      }
      return NativeDatabase.createInBackground(file);
    } catch (_) {
      // In test/headless environments where path_provider is not mocked,
      // fallback cleanly to an in-memory database.
      return NativeDatabase.memory();
    }
  });
}
