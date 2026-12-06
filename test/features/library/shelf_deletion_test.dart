import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/database/database_provider.dart';
import 'package:kawi/core/theme/reader_theme.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';
import 'package:kawi/features/library/providers/library_provider.dart';
import 'package:kawi/features/library/widgets/sidebar_widget.dart';

void main() {
  group('Shelf management & dialog constraints', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    test(
      'deleteShelf removes shelf and associations while keeping documents',
      () async {
        const docId = 'doc-keep-1';
        const shelfId = 'shelf-del-1';

        await db.insertOrUpdateDocument(
          DocumentsCompanion.insert(
            id: docId,
            title: 'Kept Book',
            author: const Value('Author'),
            filePath: '/tmp/kept.epub',
            format: 'epub',
            addedAt: DateTime(2026, 1, 1),
          ),
        );
        await db.insertShelf(
          ShelvesCompanion.insert(
            id: shelfId,
            name: 'Sci-Fi',
            createdAt: DateTime(2026, 1, 1),
          ),
        );
        await db.addDocumentToShelf(docId, shelfId);

        await db.deleteShelf(shelfId);

        final shelves = await db.watchAllShelves().first;
        expect(shelves, isEmpty);

        final shelfDocs = await db.watchDocumentsInShelf(shelfId).first;
        expect(shelfDocs, isEmpty);

        final doc = await db.getDocumentById(docId);
        expect(doc, isNotNull);
        expect(doc!.title, 'Kept Book');
      },
    );

    test('renameShelf updates shelf name in SQLite', () async {
      const shelfId = 'shelf-rename-db-1';
      await db.insertShelf(
        ShelvesCompanion.insert(
          id: shelfId,
          name: 'Old Name',
          createdAt: DateTime(2026, 1, 1),
        ),
      );

      await db.renameShelf(shelfId, 'New Name');

      final shelves = await db.watchAllShelves().first;
      expect(shelves.length, 1);
      expect(shelves.first.name, 'New Name');
    });

    testWidgets(
      'shelf row omits inline delete button, opens context menu on right-click and long-press, and supports rename & delete',
      (tester) async {
        const shelfId = 'shelf-active-1';
        await db.insertShelf(
          ShelvesCompanion.insert(
            id: shelfId,
            name: 'Philosophy',
            createdAt: DateTime(2026, 1, 1),
          ),
        );

        final container = ProviderContainer(
          overrides: [databaseProvider.overrideWithValue(db)],
        );
        addTearDown(container.dispose);

        container
            .read(libraryFilterProvider.notifier)
            .setFilter(LibraryFilterState.shelf(shelfId, 'Philosophy'));

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: ReaderTheme(
              data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
              child: const MaterialApp(
                home: Scaffold(body: SidebarWidget()),
              ),
            ),
          ),
        );

        await tester.pumpAndSettle();

        expect(find.text('Philosophy'), findsOneWidget);
        expect(find.byTooltip('Delete shelf'), findsNothing);

        // Right-click opens context menu with Rename and Delete.
        await tester.tap(
          find.text('Philosophy'),
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();

        expect(find.text('Rename'), findsOneWidget);
        expect(find.text('Delete'), findsOneWidget);

        // Tap Rename, enter new name, and save.
        await tester.tap(find.text('Rename'));
        await tester.pumpAndSettle();

        expect(find.text('Rename Shelf'), findsOneWidget);
        await tester.enterText(find.byType(TextField), 'Ethics');
        await tester.pump();
        await tester.tap(find.widgetWithText(FilledButton, 'Save'));
        await tester.pumpAndSettle();

        expect(find.text('Ethics'), findsOneWidget);
        expect(find.text('Philosophy'), findsNothing);
        expect(container.read(libraryFilterProvider).shelfName, 'Ethics');

        // Long-press opens context menu and Delete removes the shelf & resets filter.
        await tester.longPress(find.text('Ethics'));
        await tester.pumpAndSettle();

        expect(find.text('Rename'), findsOneWidget);
        expect(find.text('Delete'), findsOneWidget);

        await tester.tap(find.text('Delete'));
        await tester.pumpAndSettle();

        expect(find.text('Delete Shelf?'), findsOneWidget);

        await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
        await tester.pumpAndSettle();

        expect(find.text('Ethics'), findsNothing);
        expect(container.read(libraryFilterProvider), LibraryFilterState.all);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
    );

    testWidgets('New Shelf dialog constrains width, maxLength, and autofocus', (
      tester,
    ) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [databaseProvider.overrideWithValue(db)],
          child: ReaderTheme(
            data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
            child: const MaterialApp(
              home: Scaffold(body: SidebarWidget()),
            ),
          ),
        ),
      );

      await tester.pumpAndSettle();
      await tester.tap(find.text('New Shelf'));
      await tester.pumpAndSettle();

      final textField = tester.widget<TextField>(find.byType(TextField));
      expect(textField.maxLength, 48);
      expect(textField.maxLines, 1);
      expect(textField.autofocus, isTrue);

      final sizedBox = tester.widget<SizedBox>(
        find.ancestor(
          of: find.byType(TextField),
          matching: find.byType(SizedBox),
        ).first,
      );
      expect(sizedBox.width, 320);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  });
}
