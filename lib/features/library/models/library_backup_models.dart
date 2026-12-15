/// Exception thrown when a Kawi backup file fails structural or schema
/// validation before any database mutation occurs.
class BackupValidationException implements Exception {
  const BackupValidationException(this.message);

  final String message;

  @override
  String toString() => 'BackupValidationException: $message';
}

class LibraryBackupDocument {
  const LibraryBackupDocument({
    required this.contentHash,
    required this.title,
    this.author,
    required this.format,
    required this.fileName,
    required this.pageCount,
    required this.addedAt,
    this.lastOpenedAt,
    required this.isCompleted,
  });

  final String contentHash;
  final String title;
  final String? author;
  final String format;
  final String fileName;
  final int pageCount;
  final DateTime addedAt;
  final DateTime? lastOpenedAt;
  final bool isCompleted;

  Map<String, dynamic> toJson() => {
    'contentHash': contentHash,
    'title': title,
    'author': author,
    'format': format,
    'fileName': fileName,
    'pageCount': pageCount,
    'addedAt': addedAt.toUtc().toIso8601String(),
    'lastOpenedAt': lastOpenedAt?.toUtc().toIso8601String(),
    'isCompleted': isCompleted,
  };
}

class LibraryBackupShelf {
  const LibraryBackupShelf({
    required this.id,
    required this.name,
    required this.createdAt,
  });

  final String id;
  final String name;
  final DateTime createdAt;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'createdAt': createdAt.toUtc().toIso8601String(),
  };
}

class LibraryBackupBookShelf {
  const LibraryBackupBookShelf({
    required this.bookHash,
    required this.shelfId,
  });

  final String bookHash;
  final String shelfId;

  Map<String, dynamic> toJson() => {
    'bookHash': bookHash,
    'shelfId': shelfId,
  };
}

class LibraryBackupReadingProgress {
  const LibraryBackupReadingProgress({
    required this.bookHash,
    required this.lastPage,
    required this.lastSentenceIndex,
    required this.lastScrollOffset,
    this.anchorParagraphIndex,
    this.anchorCharOffset,
    this.currentChapter,
    required this.progress,
    required this.isCompleted,
    this.lastOpenedAt,
    required this.updatedAt,
  });

  final String bookHash;
  final int lastPage;
  final int lastSentenceIndex;
  final double lastScrollOffset;
  final int? anchorParagraphIndex;
  final int? anchorCharOffset;
  final String? currentChapter;
  final double progress;
  final bool isCompleted;
  final DateTime? lastOpenedAt;
  final DateTime updatedAt;

  Map<String, dynamic> toJson() => {
    'bookHash': bookHash,
    'lastPage': lastPage,
    'lastSentenceIndex': lastSentenceIndex,
    'lastScrollOffset': lastScrollOffset,
    if (anchorParagraphIndex != null)
      'anchorParagraphIndex': anchorParagraphIndex,
    if (anchorCharOffset != null) 'anchorCharOffset': anchorCharOffset,
    'currentChapter': currentChapter,
    'progress': progress,
    'isCompleted': isCompleted,
    'lastOpenedAt': lastOpenedAt?.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };
}

class LibraryBackupBookmark {
  const LibraryBackupBookmark({
    required this.id,
    required this.bookHash,
    required this.chapterIndex,
    required this.paragraphIndex,
    required this.charOffset,
    this.chapterTitle,
    required this.snippet,
    required this.createdAt,
    this.note,
  });

  final String id;
  final String bookHash;
  final int chapterIndex;
  final int paragraphIndex;
  final int charOffset;
  final String? chapterTitle;
  final String snippet;
  final DateTime createdAt;
  final String? note;

  Map<String, dynamic> toJson() => {
    'id': id,
    'bookHash': bookHash,
    'chapterIndex': chapterIndex,
    'paragraphIndex': paragraphIndex,
    'charOffset': charOffset,
    'chapterTitle': chapterTitle,
    'snippet': snippet,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'note': note,
  };
}

class LibraryBackupHighlight {
  const LibraryBackupHighlight({
    required this.id,
    required this.bookHash,
    required this.startChapterIndex,
    required this.startParagraphIndex,
    required this.startCharOffset,
    required this.endChapterIndex,
    required this.endParagraphIndex,
    required this.endCharOffset,
    required this.highlightedText,
    required this.colorHex,
    this.note,
    this.rectsJson,
    required this.createdAt,
  });

  final String id;
  final String bookHash;
  final int startChapterIndex;
  final int startParagraphIndex;
  final int startCharOffset;
  final int endChapterIndex;
  final int endParagraphIndex;
  final int endCharOffset;
  final String highlightedText;
  final String colorHex;
  final String? note;
  final String? rectsJson;
  final DateTime createdAt;

  Map<String, dynamic> toJson() => {
    'id': id,
    'bookHash': bookHash,
    'startChapterIndex': startChapterIndex,
    'startParagraphIndex': startParagraphIndex,
    'startCharOffset': startCharOffset,
    'endChapterIndex': endChapterIndex,
    'endParagraphIndex': endParagraphIndex,
    'endCharOffset': endCharOffset,
    'highlightedText': highlightedText,
    'colorHex': colorHex,
    'note': note,
    if (rectsJson != null) 'rectsJson': rectsJson,
    'createdAt': createdAt.toUtc().toIso8601String(),
  };
}

class LibraryBackupPayload {
  const LibraryBackupPayload({
    required this.schemaVersion,
    required this.app,
    this.appVersion,
    required this.exportedAt,
    required this.books,
    required this.shelves,
    required this.bookShelves,
    required this.readingProgress,
    required this.bookmarks,
    required this.highlights,
    required this.preferences,
  });

  final int schemaVersion;
  final String app;
  final String? appVersion;
  final DateTime exportedAt;
  final List<LibraryBackupDocument> books;
  final List<LibraryBackupShelf> shelves;
  final List<LibraryBackupBookShelf> bookShelves;
  final List<LibraryBackupReadingProgress> readingProgress;
  final List<LibraryBackupBookmark> bookmarks;
  final List<LibraryBackupHighlight> highlights;
  final Map<String, String> preferences;

  BackupPreview toPreview() => BackupPreview(
    schemaVersion: schemaVersion,
    exportedAt: exportedAt,
    bookCount: books.length,
    shelfCount: shelves.length,
    bookShelfCount: bookShelves.length,
    readingProgressCount: readingProgress.length,
    bookmarkCount: bookmarks.length,
    highlightCount: highlights.length,
    preferenceCount: preferences.length,
  );

  Map<String, dynamic> toJson() => {
    'schemaVersion': schemaVersion,
    'app': app,
    if (appVersion != null) 'appVersion': appVersion,
    'exportedAt': exportedAt.toUtc().toIso8601String(),
    'books': books.map((b) => b.toJson()).toList(growable: false),
    'shelves': shelves.map((s) => s.toJson()).toList(growable: false),
    'bookShelves': bookShelves.map((bs) => bs.toJson()).toList(growable: false),
    'readingProgress': readingProgress
        .map((p) => p.toJson())
        .toList(growable: false),
    'bookmarks': bookmarks.map((b) => b.toJson()).toList(growable: false),
    'highlights': highlights.map((h) => h.toJson()).toList(growable: false),
    'preferences': preferences,
  };
}

class BackupPreview {
  const BackupPreview({
    required this.schemaVersion,
    required this.exportedAt,
    required this.bookCount,
    required this.shelfCount,
    required this.bookShelfCount,
    required this.readingProgressCount,
    required this.bookmarkCount,
    required this.highlightCount,
    required this.preferenceCount,
  });

  final int schemaVersion;
  final DateTime exportedAt;
  final int bookCount;
  final int shelfCount;
  final int bookShelfCount;
  final int readingProgressCount;
  final int bookmarkCount;
  final int highlightCount;
  final int preferenceCount;
}

class BackupRestoreSummary {
  const BackupRestoreSummary({
    required this.matchedByHash,
    required this.matchedByMetadata,
    required this.unmatchedBooks,
    required this.shelvesCreated,
    required this.shelvesMatched,
    required this.shelfAssignmentsMerged,
    required this.readingProgressUpdated,
    required this.bookmarksMerged,
    required this.highlightsMerged,
    required this.preferencesRestored,
    required this.skippedEntries,
  });

  final int matchedByHash;
  final int matchedByMetadata;
  final int unmatchedBooks;
  final int shelvesCreated;
  final int shelvesMatched;
  final int shelfAssignmentsMerged;
  final int readingProgressUpdated;
  final int bookmarksMerged;
  final int highlightsMerged;
  final int preferencesRestored;
  final int skippedEntries;

  int get matchedBooks => matchedByHash + matchedByMetadata;
}
