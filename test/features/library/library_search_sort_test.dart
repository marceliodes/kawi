import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/database/database_provider.dart';
import 'package:kawi/core/theme/reader_theme.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';
import 'package:kawi/features/library/providers/library_provider.dart';
import 'package:kawi/features/library/screens/library_screen.dart';
import 'package:kawi/features/library/widgets/book_card.dart';

DocumentEntry _makeDoc({
  required String id,
  required String title,
  String? author,
  required String format,
  required DateTime addedAt,
  DateTime? lastReadAt,
  bool isCompleted = false,
}) {
  return DocumentEntry(
    id: id,
    title: title,
    author: author,
    filePath: '/sandbox/$id.$format',
    format: format,
    pageCount: 120,
    addedAt: addedAt,
    lastReadAt: lastReadAt,
    isCompleted: isCompleted,
    fileSizeBytes: 1024,
  );
}

void main() {
  group('filterAndSortDocuments unit tests', () {
    final docs = [
      _makeDoc(
        id: 'doc-1',
        title: 'Zebra Tales',
        author: 'Bob Smith',
        format: 'epub',
        addedAt: DateTime(2026),
        lastReadAt: DateTime(2026, 2, 10),
      ),
      _makeDoc(
        id: 'doc-2',
        title: 'Alpha Notes',
        format: 'md',
        addedAt: DateTime(2026, 2, 15),
      ),
      _makeDoc(
        id: 'doc-3',
        title: 'Manga Volume 1',
        author: 'Alice Chen',
        format: 'cbz',
        addedAt: DateTime(2026, 1, 20),
        lastReadAt: DateTime(2026, 2, 5),
      ),
    ];

    test('filters by title, author, and format case-insensitively', () {
      expect(
        filterAndSortDocuments(
          docs,
          query: '  alpha ',
          sortOption: LibrarySortOption.title,
        ).map((d) => d.id),
        ['doc-2'],
      );
      expect(
        filterAndSortDocuments(
          docs,
          query: 'CHEN',
          sortOption: LibrarySortOption.title,
        ).map((d) => d.id),
        ['doc-3'],
      );
      expect(
        filterAndSortDocuments(
          docs,
          query: 'cbz',
          sortOption: LibrarySortOption.title,
        ).map((d) => d.id),
        ['doc-3'],
      );
      expect(
        filterAndSortDocuments(
          docs,
          query: '.md',
          sortOption: LibrarySortOption.title,
        ).map((d) => d.id),
        ['doc-2'],
      );
    });

    test('sorts by recentlyRead (falling back to addedAt)', () {
      final sorted = filterAndSortDocuments(
        docs,
        query: '',
        sortOption: LibrarySortOption.recentlyRead,
      );
      // doc-2 added Feb 15 (no lastReadAt), doc-1 read Feb 10, doc-3 read Feb 5
      expect(sorted.map((d) => d.id), ['doc-2', 'doc-1', 'doc-3']);
    });

    test('sorts by dateAdded newest first', () {
      final sorted = filterAndSortDocuments(
        docs,
        query: '',
        sortOption: LibrarySortOption.dateAdded,
      );
      expect(sorted.map((d) => d.id), ['doc-2', 'doc-3', 'doc-1']);
    });

    test('sorts by title A-Z', () {
      final sorted = filterAndSortDocuments(
        docs,
        query: '',
        sortOption: LibrarySortOption.title,
      );
      expect(sorted.map((d) => d.id), ['doc-2', 'doc-3', 'doc-1']);
    });

    test('sorts by author A-Z with missing authors last', () {
      final sorted = filterAndSortDocuments(
        docs,
        query: '',
        sortOption: LibrarySortOption.author,
      );
      expect(sorted.map((d) => d.id), ['doc-3', 'doc-1', 'doc-2']);
    });
  });

  group('LibrarySortNotifier persistence', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    test('persists sort order and restores across app restarts', () async {
      final container1 = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container1.dispose);

      expect(
        container1.read(librarySortProvider),
        LibrarySortOption.recentlyRead,
      );

      container1
          .read(librarySortProvider.notifier)
          .setSortOption(LibrarySortOption.author);
      final persisted = await db
          .watchSetting(librarySortSettingKey)
          .firstWhere((v) => v == LibrarySortOption.author.name)
          .timeout(const Duration(seconds: 5));

      expect(persisted, LibrarySortOption.author.name);

      final container2 = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container2.dispose);

      container2.read(librarySortProvider);
      await container2.read(librarySortProvider.notifier).loadFromDatabase();

      expect(container2.read(librarySortProvider), LibrarySortOption.author);
    });
  });

  group('LibraryScreen search & sort widget tests', () {
    late AppDatabase db;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory());
      await db.insertOrUpdateDocument(
        DocumentsCompanion.insert(
          id: 'b1',
          title: 'Dune',
          author: const Value('Frank Herbert'),
          filePath: '/sandbox/dune.epub',
          format: 'epub',
          addedAt: DateTime(2026),
          lastReadAt: Value(DateTime(2026, 2)),
        ),
      );
      await db.insertOrUpdateDocument(
        DocumentsCompanion.insert(
          id: 'b2',
          title: 'Akira',
          author: const Value('Katsuhiro Otomo'),
          filePath: '/sandbox/akira.cbz',
          format: 'cbz',
          addedAt: DateTime(2026, 1, 10),
          lastReadAt: Value(DateTime(2026, 2, 5)),
        ),
      );
      await db.insertShelf(
        ShelvesCompanion.insert(
          id: 'shelf-1',
          name: 'Favorites',
          createdAt: DateTime(2026),
        ),
      );
      await db.addDocumentToShelf('b1', 'shelf-1');
    });

    tearDown(() async {
      await db.close();
    });

    Widget buildLibrary(ProviderContainer container) {
      final themeData = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
      return UncontrolledProviderScope(
        container: container,
        child: ReaderTheme(
          data: themeData,
          child: const MaterialApp(home: LibraryScreen()),
        ),
      );
    }

    testWidgets(
      'search filters by title/format, composes with shelf filter, and clears via X button',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        final container = ProviderContainer(
          overrides: [databaseProvider.overrideWithValue(db)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(buildLibrary(container));
        await tester.pumpAndSettle();

        expect(find.byType(BookCard), findsNWidgets(2));
        expect(find.text('(2)'), findsOneWidget);

        // Search by format 'cbz'
        await tester.enterText(
          find.byKey(const Key('library_search_field')),
          'cbz',
        );
        await tester.pumpAndSettle();

        expect(find.byType(BookCard), findsOneWidget);
        expect(find.text('(1 of 2)'), findsOneWidget);
        expect(find.text('Akira'), findsWidgets);
        expect(find.text('Dune'), findsNothing);

        // Switch sidebar filter to Favorites shelf (which only contains Dune)
        container
            .read(libraryFilterProvider.notifier)
            .setFilter(LibraryFilterState.shelf('shelf-1', 'Favorites'));
        await tester.pumpAndSettle();

        expect(find.byType(BookCard), findsNothing);
        expect(find.text('No matching documents'), findsOneWidget);

        // Clear via empty-search CTA
        await tester.tap(find.text('Clear search'));
        await tester.pumpAndSettle();

        expect(find.byType(BookCard), findsOneWidget);
        expect(find.text('Dune'), findsWidgets);

        // Enter query then clear via X button
        await tester.enterText(
          find.byKey(const Key('library_search_field')),
          'missing-book',
        );
        await tester.pumpAndSettle();
        expect(find.byType(BookCard), findsNothing);

        await tester.tap(find.byKey(const Key('library_search_clear_button')));
        await tester.pumpAndSettle();
        expect(find.byType(BookCard), findsOneWidget);

        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      },
    );

    testWidgets('sort selector updates BookCard order and persists selection', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(buildLibrary(container));
      await tester.pumpAndSettle();

      // Default recentlyRead -> Akira (Feb 5) before Dune (Feb 1)
      var cards = tester.widgetList<BookCard>(find.byType(BookCard)).toList();
      expect(cards.map((c) => c.document.title), ['Akira', 'Dune']);

      // Switch to Author (A-Z) -> Frank Herbert (Dune) before Katsuhiro Otomo (Akira)
      await tester.tap(find.byKey(const Key('library_sort_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Author (A–Z)').last);
      await tester.pumpAndSettle();

      cards = tester.widgetList<BookCard>(find.byType(BookCard)).toList();
      expect(cards.map((c) => c.document.title), ['Dune', 'Akira']);
      expect(
        await db.getSetting(librarySortSettingKey),
        LibrarySortOption.author.name,
      );

      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    });

    testWidgets(
      'narrow viewport (< 600px) uses collapsible search toggle without overflow',
      (tester) async {
        tester.view.physicalSize = const Size(380, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        final container = ProviderContainer(
          overrides: [databaseProvider.overrideWithValue(db)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(buildLibrary(container));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('library_search_toggle_button')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('library_search_field')), findsNothing);

        await tester.tap(find.byKey(const Key('library_search_toggle_button')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('library_search_field')), findsOneWidget);
        await tester.enterText(
          find.byKey(const Key('library_search_field')),
          'herbert',
        );
        await tester.pumpAndSettle();

        expect(find.byType(BookCard), findsOneWidget);
        expect(find.text('Dune'), findsWidgets);
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      },
    );
  });
}
