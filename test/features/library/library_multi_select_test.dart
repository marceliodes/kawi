import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/database/database_provider.dart';
import 'package:kawi/core/theme/reader_theme.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';
import 'package:kawi/core/theme/spacing.dart';
import 'package:kawi/features/library/screens/library_screen.dart';
import 'package:kawi/features/library/widgets/book_card.dart';
import 'package:kawi/features/library/widgets/library_toolbar.dart';
import 'package:kawi/features/tts/providers/tts_session_provider.dart';

class _NoopTtsSessionNotifier extends TtsSessionNotifier {
  @override
  TtsSessionState build() => const TtsSessionState();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Library Multi-Select & Batch Delete', () {
    late AppDatabase db;
    late Directory tempDir;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory());
      tempDir = await Directory.systemTemp.createTemp('kawi_multi_sel_test_');
    });

    tearDown(() async {
      await db.close();
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    Future<List<DocumentEntry>> seedBooks({int count = 3}) async {
      final docs = <DocumentEntry>[];
      for (var i = 1; i <= count; i++) {
        final bookFile = File('${tempDir.path}/book_$i.txt')
          ..writeAsStringSync('Sample text content $i');
        final coverFile = File('${tempDir.path}/cover_$i.jpg')
          ..writeAsStringSync('cover-$i');
        final id = 'doc-$i';

        await db.insertOrUpdateDocument(
          DocumentsCompanion.insert(
            id: id,
            title: 'Book Title $i',
            author: Value('Author $i'),
            filePath: bookFile.path,
            coverPath: Value(coverFile.path),
            format: 'txt',
            pageCount: const Value(20),
            addedAt: DateTime(2026, 1, i),
          ),
        );
        await db.updateProgress(
          ReadingProgressesCompanion.insert(
            documentId: id,
            lastReadPageIndex: Value(i),
            updatedAt: DateTime(2026, 1, i),
          ),
        );
        await db.insertBookmark(
          BookmarksCompanion.insert(
            id: 'bm-$i',
            documentId: id,
            chapterIndex: 0,
            paragraphIndex: 0,
            charOffset: 0,
            snippet: 'Snippet $i',
            createdAt: DateTime(2026, 1, i),
          ),
        );
        await db.insertHighlight(
          HighlightsCompanion.insert(
            id: 'hl-$i',
            documentId: id,
            startChapterIndex: 0,
            startParagraphIndex: 0,
            startCharOffset: 0,
            endChapterIndex: 0,
            endParagraphIndex: 0,
            endCharOffset: 4,
            highlightedText: 'Text',
            colorHex: '#FFE082',
            createdAt: DateTime(2026, 1, i),
          ),
        );

        docs.add((await db.getDocumentById(id))!);
      }
      return docs;
    }

    Future<void> pumpLibrary(
      WidgetTester tester, {
      Size viewportSize = const Size(1100, 800),
      ReaderThemePreset preset = ReaderThemePreset.paper,
    }) async {
      tester.view.physicalSize = viewportSize;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final themeData = ReaderThemeTokens.fromPreset(preset);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            ttsSessionProvider.overrideWith(_NoopTtsSessionNotifier.new),
          ],
          child: ReaderTheme(
            data: themeData,
            child: MaterialApp(
              theme: ThemeData(scaffoldBackgroundColor: themeData.bgCanvas),
              home: const LibraryScreen(),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    Future<void> disposeLibrary(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump();
    }

    testWidgets(
      'long-press enters selection mode, tapping toggles items without opening reader, and Select All / Deselect All work',
      (tester) async {
        await seedBooks(count: 3);
        await pumpLibrary(tester);

        expect(find.byKey(const Key('library_selection_bar')), findsNothing);
        expect(find.byType(BookCard), findsNWidgets(3));

        // Long-press first card -> enters selection mode and selects doc-1
        await tester.longPress(find.byType(BookCard).first);
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('library_selection_bar')), findsOneWidget);
        expect(find.text('1 selected'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('book_card_checkbox_doc-1')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('book_card_checkbox_doc-2')),
          findsOneWidget,
        );

        // Tapping second card in selection mode selects it instead of navigating
        await tester.tap(find.byType(BookCard).at(1));
        await tester.pumpAndSettle();
        expect(find.text('2 selected'), findsOneWidget);
        expect(find.byType(LibraryScreen), findsOneWidget);

        // Tapping second card again deselects it
        await tester.tap(find.byType(BookCard).at(1));
        await tester.pumpAndSettle();
        expect(find.text('1 selected'), findsOneWidget);

        // Select All -> selects all 3 books
        await tester.tap(find.byKey(const Key('library_select_all_button')));
        await tester.pumpAndSettle();
        expect(find.text('3 selected'), findsOneWidget);
        expect(find.text('Deselect All'), findsOneWidget);

        // Deselect All -> 0 selected, stays in selection mode with Delete disabled
        await tester.tap(find.byKey(const Key('library_select_all_button')));
        await tester.pumpAndSettle();
        expect(find.text('0 selected'), findsOneWidget);
        final deleteBtn = tester.widget<FilledButton>(
          find.byKey(const Key('library_batch_delete_button')),
        );
        expect(deleteBtn.onPressed, isNull);
        await disposeLibrary(tester);
      },
    );

    testWidgets(
      'no Select button in toolbar; long-press, Ctrl+Click, Cancel button, and Escape key enter and exit selection mode',
      (tester) async {
        await seedBooks(count: 2);
        await pumpLibrary(tester, viewportSize: const Size(1100, 800));

        // Toolbar Select button has been removed on desktop too
        expect(
          find.byKey(const Key('library_select_mode_button')),
          findsNothing,
        );

        // Long-press enters selection mode
        await tester.longPress(find.byType(BookCard).first);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('library_selection_bar')), findsOneWidget);
        expect(find.text('1 selected'), findsOneWidget);

        // Cancel button exits selection mode
        await tester.tap(
          find.byKey(const Key('library_selection_cancel_button')),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('library_selection_bar')), findsNothing);

        // Ctrl+Click on a card enters selection mode and selects that card
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        addTearDown(() async {
          if (HardwareKeyboard.instance.isControlPressed) {
            await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          }
        });
        await tester.tap(find.byType(BookCard).first);
        await tester.pumpAndSettle();
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);

        expect(find.byKey(const Key('library_selection_bar')), findsOneWidget);
        expect(find.text('1 selected'), findsOneWidget);

        // Pressing Escape exits selection mode
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('library_selection_bar')), findsNothing);
        await disposeLibrary(tester);
      },
    );

    testWidgets(
      'batch Mark Complete and Mark Incomplete update database completion state and exit selection mode',
      (tester) async {
        final docs = await seedBooks(count: 3);
        await pumpLibrary(tester);

        // Select first two cards (docs[2] and docs[1] under default newest-first sort)
        await tester.longPress(find.byType(BookCard).at(0));
        await tester.pumpAndSettle();
        await tester.tap(find.byType(BookCard).at(1));
        await tester.pumpAndSettle();
        expect(find.text('2 selected'), findsOneWidget);
        expect(find.text('Mark Complete'), findsOneWidget);

        await tester.tap(
          find.byKey(const Key('library_batch_mark_complete_button')),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('library_selection_bar')), findsNothing);
        expect((await db.getDocumentById(docs[2].id))!.isCompleted, isTrue);
        expect((await db.getDocumentById(docs[1].id))!.isCompleted, isTrue);
        expect((await db.getDocumentById(docs[0].id))!.isCompleted, isFalse);

        // Re-select the two completed cards -> button offers Mark Incomplete
        await tester.longPress(find.byType(BookCard).at(0));
        await tester.pumpAndSettle();
        await tester.tap(find.byType(BookCard).at(1));
        await tester.pumpAndSettle();
        expect(find.text('Mark Incomplete'), findsOneWidget);

        await tester.tap(
          find.byKey(const Key('library_batch_mark_complete_button')),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('library_selection_bar')), findsNothing);
        expect((await db.getDocumentById(docs[2].id))!.isCompleted, isFalse);
        expect((await db.getDocumentById(docs[1].id))!.isCompleted, isFalse);
        await disposeLibrary(tester);
      },
    );

    testWidgets(
      'batch Add to Collection adds selected books to existing or newly created collections idempotently',
      (tester) async {
        final docs = await seedBooks(count: 3);
        await db.insertShelf(
          ShelvesCompanion.insert(
            id: 'shelf-scifi',
            name: 'Sci-Fi',
            createdAt: DateTime(2026, 1, 1),
          ),
        );
        // Pre-add docs[2] to verify duplicate insertion is handled gracefully
        await db.addDocumentToShelf(docs[2].id, 'shelf-scifi');

        await pumpLibrary(tester);

        // Select docs[2] and docs[1], add to existing 'Sci-Fi' collection
        await tester.longPress(find.byType(BookCard).at(0));
        await tester.pumpAndSettle();
        await tester.tap(find.byType(BookCard).at(1));
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(const Key('library_batch_add_collection_button')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Add 2 Books to Collection'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('batch_collection_option_shelf-scifi')),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('library_selection_bar')), findsNothing);
        final sciFiLinks = await (db.select(
          db.documentShelves,
        )..where((t) => t.shelfId.equals('shelf-scifi'))).get();
        expect(
          sciFiLinks.map((e) => e.documentId).toSet(),
          {docs[2].id, docs[1].id},
        );

        // Select docs[0] and create a new collection inline
        await tester.longPress(find.byType(BookCard).at(2));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const Key('library_batch_add_collection_button')),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const Key('batch_new_collection_field')),
          'Favorites',
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const Key('batch_create_collection_button')),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('library_selection_bar')), findsNothing);
        final shelves = await db.getAllShelves();
        final favShelf = shelves.firstWhere((s) => s.name == 'Favorites');
        final favLinks = await (db.select(
          db.documentShelves,
        )..where((t) => t.shelfId.equals(favShelf.id))).get();
        expect(favLinks.map((e) => e.documentId).toList(), [docs[0].id]);
        await disposeLibrary(tester);
      },
    );

    testWidgets(
      'selection bar renders cleanly without overflow on narrow mobile viewport',
      (tester) async {
        await seedBooks(count: 2);
        await pumpLibrary(tester, viewportSize: const Size(360, 780));

        // Select button is hidden on narrow mobile viewport
        expect(
          find.byKey(const Key('library_select_mode_button')),
          findsNothing,
        );

        await tester.longPress(find.byType(BookCard).first);
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('library_selection_bar')), findsOneWidget);
        expect(find.text('1 selected'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await disposeLibrary(tester);
      },
    );

    testWidgets(
      'batch delete confirmation removes selected books, annotations, and cover files and exits selection mode',
      (tester) async {
        final docs = await seedBooks(count: 3);
        await pumpLibrary(tester);

        // Enter selection mode and select doc-1 and doc-2
        await tester.longPress(find.byType(BookCard).at(0));
        await tester.pumpAndSettle();
        await tester.tap(find.byType(BookCard).at(1));
        await tester.pumpAndSettle();
        expect(find.text('2 selected'), findsOneWidget);

        // Tap Delete -> opens confirmation dialog
        await tester.tap(find.byKey(const Key('library_batch_delete_button')));
        await tester.pumpAndSettle();
        expect(find.text('Remove 2 Books from Library?'), findsOneWidget);

        // Cancel keeps all 3 books
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(await db.getDocumentById(docs[0].id), isNotNull);
        expect(await db.getDocumentById(docs[1].id), isNotNull);

        // Tap Delete again and confirm
        await tester.tap(find.byKey(const Key('library_batch_delete_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Delete (2)'));
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 50));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
        }
        await tester.pumpAndSettle();

        // Selection mode exited and only the unselected book (doc-1) remains
        expect(find.byKey(const Key('library_selection_bar')), findsNothing);
        expect(find.byType(BookCard), findsOneWidget);

        // Default sort is newest first (doc-3, doc-2, doc-1), so indices 0 and 1
        // were docs[2] and docs[1].
        for (final deletedDoc in [docs[2], docs[1]]) {
          expect(await db.getDocumentById(deletedDoc.id), isNull);
          expect(await db.getProgressForDocument(deletedDoc.id), isNull);
          expect(await db.getBookmarksForDocument(deletedDoc.id), isEmpty);
          expect(await db.getHighlightsForDocument(deletedDoc.id), isEmpty);
          expect(File(deletedDoc.filePath).existsSync(), isFalse);
          expect(File(deletedDoc.coverPath!).existsSync(), isFalse);
        }

        // Unselected doc-1 and its files remain untouched
        expect(await db.getDocumentById(docs[0].id), isNotNull);
        expect(File(docs[0].filePath).existsSync(), isTrue);
        expect(File(docs[0].coverPath!).existsSync(), isTrue);
        await disposeLibrary(tester);
      },
    );

    testWidgets(
      'entering and exiting selection mode keeps LibraryToolbar height and BookCard vertical position identical on desktop with unified button height and styling',
      (tester) async {
        await seedBooks(count: 2);
        await pumpLibrary(
          tester,
          viewportSize: const Size(1280, 800),
          preset: ReaderThemePreset.oledBlack,
        );
        final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.oledBlack);

        final toolbarFinder = find.byType(LibraryToolbar);
        final firstCardFinder = find.byType(BookCard).first;
        final importButtonFinder = find.widgetWithText(FilledButton, 'Import');

        final normalToolbarHeight = tester.getSize(toolbarFinder).height;
        final normalFirstCardTop = tester.getTopLeft(firstCardFinder).dy;
        final importButtonHeight = tester.getSize(importButtonFinder).height;

        expect(importButtonHeight, 36.0);
        expect(normalToolbarHeight, 36.0);

        await tester.longPress(firstCardFinder);
        await tester.pumpAndSettle();

        final barFinder = find.byKey(const Key('library_selection_bar'));
        final selectAllFinder = find.byKey(
          const Key('library_select_all_button'),
        );
        final addFinder = find.byKey(
          const Key('library_batch_add_collection_button'),
        );
        final markFinder = find.byKey(
          const Key('library_batch_mark_complete_button'),
        );
        final deleteFinder = find.byKey(
          const Key('library_batch_delete_button'),
        );

        // Zero vertical shift: LibraryToolbar height and BookCard top dy stay identical
        final selectionToolbarHeight = tester.getSize(toolbarFinder).height;
        final selectionFirstCardTop = tester.getTopLeft(firstCardFinder).dy;
        expect(selectionToolbarHeight, normalToolbarHeight);
        expect(selectionFirstCardTop, normalFirstCardTop);
        expect(tester.getSize(barFinder).height, normalToolbarHeight);

        // Action buttons match the exact height of the normal Import / Sort controls
        expect(tester.getSize(selectAllFinder).height, importButtonHeight);
        expect(tester.getSize(addFinder).height, importButtonHeight);
        expect(tester.getSize(markFinder).height, importButtonHeight);
        expect(tester.getSize(deleteFinder).height, importButtonHeight);

        // Select All sits to the left of the action buttons with #3B82F6 color
        final selectAllBtn = tester.widget<TextButton>(selectAllFinder);
        expect(
          selectAllBtn.style?.foregroundColor?.resolve({}),
          const Color(0xFF3B82F6),
        );
        expect(
          tester.getTopLeft(selectAllFinder).dx,
          lessThan(tester.getTopLeft(addFinder).dx),
        );

        final addBtn = tester.widget<FilledButton>(addFinder);
        final markBtn = tester.widget<FilledButton>(markFinder);
        final deleteBtn = tester.widget<FilledButton>(deleteFinder);

        expect(
          addBtn.style?.backgroundColor?.resolve({}),
          const Color(0xFF2D2F34),
        );
        expect(
          markBtn.style?.backgroundColor?.resolve({}),
          const Color(0xFF2D2F34),
        );
        expect(
          addBtn.style?.side?.resolve({}),
          const BorderSide(color: Color(0xFF3F4249)),
        );
        expect(
          markBtn.style?.side?.resolve({}),
          const BorderSide(color: Color(0xFF3F4249)),
        );
        expect(addBtn.style?.foregroundColor?.resolve({}), Colors.white);
        expect(markBtn.style?.foregroundColor?.resolve({}), Colors.white);

        expect(
          deleteBtn.style?.backgroundColor?.resolve({}),
          const Color(0xFFEF4444),
        );
        expect(deleteBtn.style?.foregroundColor?.resolve({}), Colors.white);

        final expectedShape = RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Radii.sm),
        );
        expect(addBtn.style?.shape?.resolve({}), expectedShape);
        expect(markBtn.style?.shape?.resolve({}), expectedShape);
        expect(deleteBtn.style?.shape?.resolve({}), expectedShape);

        // Disabled state when 0 selected is cleanly dimmed
        await tester.tap(selectAllFinder);
        await tester.pumpAndSettle();
        await tester.tap(selectAllFinder);
        await tester.pumpAndSettle();
        expect(find.text('0 selected'), findsOneWidget);

        final disabledAdd = tester.widget<FilledButton>(addFinder);
        expect(disabledAdd.onPressed, isNull);
        expect(
          disabledAdd.style?.backgroundColor?.resolve({WidgetState.disabled}),
          const Color(0xFF23252A),
        );
        expect(
          disabledAdd.style?.foregroundColor?.resolve({WidgetState.disabled}),
          theme.textMuted.withValues(alpha: 0.65),
        );

        // Exiting selection mode also keeps LibraryToolbar height & BookCard top dy identical
        await tester.tap(
          find.byKey(const Key('library_selection_cancel_button')),
        );
        await tester.pumpAndSettle();
        expect(tester.getSize(toolbarFinder).height, normalToolbarHeight);
        expect(tester.getTopLeft(firstCardFinder).dy, normalFirstCardTop);

        await disposeLibrary(tester);
      },
    );
  });
}
