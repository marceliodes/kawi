import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/database/app_database.dart';
import '../../../core/database/database_provider.dart';
import '../../reader/models/document_models.dart';
import '../services/document_ingestion_service.dart';

const String librarySortSettingKey = 'library_sort_option';

enum LibraryFilterCategory { all, reading, completed, shelf }

enum LibrarySortOption {
  recentlyRead('Recently Read'),
  dateAdded('Date Added'),
  title('Title (A–Z)'),
  author('Author (A–Z)');

  const LibrarySortOption(this.label);

  final String label;
}

class LibraryFilterState {
  const LibraryFilterState({
    required this.category,
    this.shelfId,
    this.shelfName,
  });

  final LibraryFilterCategory category;
  final String? shelfId;
  final String? shelfName;

  static const all = LibraryFilterState(category: LibraryFilterCategory.all);
  static const reading = LibraryFilterState(
    category: LibraryFilterCategory.reading,
  );
  static const completed = LibraryFilterState(
    category: LibraryFilterCategory.completed,
  );

  factory LibraryFilterState.shelf(String id, String name) =>
      LibraryFilterState(
        category: LibraryFilterCategory.shelf,
        shelfId: id,
        shelfName: name,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LibraryFilterState &&
          runtimeType == other.runtimeType &&
          category == other.category &&
          shelfId == other.shelfId &&
          shelfName == other.shelfName;

  @override
  int get hashCode => Object.hash(category, shelfId, shelfName);
}

class LibraryFilterNotifier extends Notifier<LibraryFilterState> {
  @override
  LibraryFilterState build() => LibraryFilterState.all;

  void setFilter(LibraryFilterState filter) => state = filter;
}

final libraryFilterProvider =
    NotifierProvider<LibraryFilterNotifier, LibraryFilterState>(
      LibraryFilterNotifier.new,
    );

final ingestionServiceProvider = Provider<DocumentIngestionService>((ref) {
  final db = ref.watch(databaseProvider);
  return DocumentIngestionService(db);
});

final documentsStreamProvider = StreamProvider.autoDispose<List<DocumentEntry>>(
  (ref) {
    final db = ref.watch(databaseProvider);
    final filter = ref.watch(libraryFilterProvider);

    // Trigger cover & EPUB spine metadata self-healing in background on library load
    final ingestion = ref.read(ingestionServiceProvider);
    ingestion.selfHealLibraryCovers();
    ingestion.selfHealLibraryMetadata();

    return switch (filter.category) {
      LibraryFilterCategory.all => db.watchAllDocuments(),
      LibraryFilterCategory.reading => db.watchCurrentlyReading(),
      LibraryFilterCategory.completed => db.watchCompleted(),
      LibraryFilterCategory.shelf => db.watchDocumentsInShelf(
        filter.shelfId ?? '',
      ),
    };
  },
);

final shelvesStreamProvider = StreamProvider.autoDispose<List<Shelf>>((ref) {
  final db = ref.watch(databaseProvider);
  return db.watchAllShelves();
});

final documentProgressProvider = StreamProvider.autoDispose
    .family<ReadingProgress?, String>((ref, docId) {
      final db = ref.watch(databaseProvider);
      return db.watchProgressForDocument(docId);
    });

class LibrarySortNotifier extends Notifier<LibrarySortOption> {
  bool _userModified = false;

  @override
  LibrarySortOption build() {
    _userModified = false;
    loadFromDatabase();
    return LibrarySortOption.recentlyRead;
  }

  /// Hydrates the persisted [LibrarySortOption] from `app_settings`.
  Future<void> loadFromDatabase({bool force = false}) async {
    try {
      final db = ref.read(databaseProvider);
      final saved = await db.getSetting(librarySortSettingKey);
      if (!ref.mounted || (!force && _userModified) || saved == null) return;
      final parsed = LibrarySortOption.values
          .where((option) => option.name == saved)
          .firstOrNull;
      if (parsed != null) {
        if (force) _userModified = false;
        state = parsed;
      }
    } catch (_) {
      // Fallback to default if loading fails or during in-memory tests.
    }
  }

  void setSortOption(LibrarySortOption option) {
    _userModified = true;
    state = option;
    _persist(option);
  }

  Future<void> _persist(LibrarySortOption option) async {
    try {
      final db = ref.read(databaseProvider);
      await db.setSetting(librarySortSettingKey, option.name);
    } catch (_) {
      // Ignore persistence failures in headless/in-memory test environments.
    }
  }
}

final librarySortProvider =
    NotifierProvider<LibrarySortNotifier, LibrarySortOption>(
      LibrarySortNotifier.new,
    );

class LibrarySearchQueryNotifier extends Notifier<String> {
  @override
  String build() => '';

  void setQuery(String query) => state = query;

  void clear() => state = '';
}

final librarySearchQueryProvider =
    NotifierProvider<LibrarySearchQueryNotifier, String>(
      LibrarySearchQueryNotifier.new,
    );

/// Filters [documents] by [query] (matching title, author, or format) and
/// sorts them according to [sortOption] with deterministic tie-breakers.
List<DocumentEntry> filterAndSortDocuments(
  List<DocumentEntry> documents, {
  required String query,
  required LibrarySortOption sortOption,
}) {
  final normalizedQuery = query.trim().toLowerCase();
  final filtered = normalizedQuery.isEmpty
      ? List<DocumentEntry>.of(documents)
      : documents.where((doc) {
          final title = doc.title.toLowerCase();
          final author = (doc.author ?? '').toLowerCase();
          final format = doc.normalizedFormat;
          return title.contains(normalizedQuery) ||
              author.contains(normalizedQuery) ||
              format.contains(normalizedQuery) ||
              '.$format'.contains(normalizedQuery);
        }).toList();

  int compareTitle(DocumentEntry a, DocumentEntry b) {
    final cmp = a.title.trim().toLowerCase().compareTo(
      b.title.trim().toLowerCase(),
    );
    if (cmp != 0) return cmp;
    final addedCmp = b.addedAt.compareTo(a.addedAt);
    if (addedCmp != 0) return addedCmp;
    return a.id.compareTo(b.id);
  }

  filtered.sort((a, b) {
    switch (sortOption) {
      case LibrarySortOption.recentlyRead:
        final aRecency = a.lastReadAt ?? a.addedAt;
        final bRecency = b.lastReadAt ?? b.addedAt;
        final recencyCmp = bRecency.compareTo(aRecency);
        if (recencyCmp != 0) return recencyCmp;
        final addedCmp = b.addedAt.compareTo(a.addedAt);
        if (addedCmp != 0) return addedCmp;
        return compareTitle(a, b);
      case LibrarySortOption.dateAdded:
        final addedCmp = b.addedAt.compareTo(a.addedAt);
        if (addedCmp != 0) return addedCmp;
        return compareTitle(a, b);
      case LibrarySortOption.title:
        return compareTitle(a, b);
      case LibrarySortOption.author:
        final aAuthor = (a.author ?? '').trim().toLowerCase();
        final bAuthor = (b.author ?? '').trim().toLowerCase();
        if (aAuthor.isEmpty && bAuthor.isNotEmpty) return 1;
        if (aAuthor.isNotEmpty && bAuthor.isEmpty) return -1;
        final authorCmp = aAuthor.compareTo(bAuthor);
        if (authorCmp != 0) return authorCmp;
        return compareTitle(a, b);
    }
  });

  return filtered;
}

final filteredLibraryDocumentsProvider =
    Provider.autoDispose<AsyncValue<List<DocumentEntry>>>((ref) {
      final documentsAsync = ref.watch(documentsStreamProvider);
      final query = ref.watch(librarySearchQueryProvider);
      final sortOption = ref.watch(librarySortProvider);

      return documentsAsync.whenData(
        (docs) =>
            filterAndSortDocuments(docs, query: query, sortOption: sortOption),
      );
    });
