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
import 'package:kawi/features/reader/models/document_models.dart';
import 'package:kawi/features/reader/models/reader_settings.dart';
import 'package:kawi/features/reader/providers/document_content_provider.dart';
import 'package:kawi/features/reader/providers/reader_settings_provider.dart';
import 'package:kawi/features/reader/screens/reader_screen.dart';
import 'package:kawi/features/reader/services/document_extractor.dart';
import 'package:kawi/features/reader/widgets/pdf_page_sheet.dart';
import 'package:kawi/features/tts/providers/voice_manager_provider.dart';

class _TestReaderSettingsNotifier extends ReaderSettingsNotifier {
  _TestReaderSettingsNotifier(this._initial);
  final ReaderSettings _initial;

  @override
  ReaderSettings build() => _initial;
}

PageContent _mockPdfPage(int pageIndex) {
  return PageContent(
    pageIndex: pageIndex,
    plainText: 'PDF Content on Page ${pageIndex + 1}.',
    words: const [],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late DocumentEntry testPdfDoc;
  late DocumentEntry testEpubDoc;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    testPdfDoc = DocumentEntry(
      id: 'doc-pdf-separation-1',
      title: 'Page Separation Test PDF',
      author: 'Author',
      filePath: '/sandbox/separation_test.pdf',
      format: 'pdf',
      pageCount: 3,
      addedAt: DateTime(2026, 1, 1),
      isCompleted: false,
      fileSizeBytes: 10240,
    );
    testEpubDoc = DocumentEntry(
      id: 'doc-epub-separation-1',
      title: 'Reflowable Test EPUB',
      author: 'Author',
      filePath: '/sandbox/reflowable_test.epub',
      format: 'epub',
      pageCount: 2,
      addedAt: DateTime(2026, 1, 1),
      isCompleted: false,
      fileSizeBytes: 8192,
    );
  });

  tearDown(() async {
    await db.close();
  });

  ProviderContainer createContainer({
    required ReaderSettings settings,
    List<TocEntry> toc = const [],
  }) {
    return ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        hasInstalledTtsModelsProvider.overrideWithValue(true),
        documentTocProvider.overrideWith((ref, _) => Future.value(toc)),
        documentPageContentProvider.overrideWith(
          (ref, arg) => Future.value(_mockPdfPage(arg.pageIndex)),
        ),
        documentChapterNodesProvider.overrideWith(
          (ref, arg) => Future.value([
            HeadingNode(1, [TextSegment('Chapter ${arg.chapterIndex + 1}')]),
            const ParagraphNode([
              TextSegment('Reflowable EPUB paragraph content.'),
            ]),
          ]),
        ),
        readerSettingsProvider.overrideWith(
          () => _TestReaderSettingsNotifier(settings),
        ),
      ],
    );
  }

  Widget createTestApp({
    required ProviderContainer container,
    required DocumentEntry document,
    ReaderThemePreset preset = ReaderThemePreset.paper,
  }) {
    final themeData = ReaderThemeTokens.fromPreset(preset);
    return UncontrolledProviderScope(
      container: container,
      child: ReaderTheme(
        data: themeData,
        child: MaterialApp(
          theme: ThemeData(scaffoldBackgroundColor: themeData.bgCanvas),
          home: ReaderScreen(document: document),
        ),
      ),
    );
  }

  group('PDF Page Separation in Continuous Mode', () {
    for (final preset in [
      ReaderThemePreset.paper,
      ReaderThemePreset.gruvboxLight,
      ReaderThemePreset.gruvboxDark,
      ReaderThemePreset.oledBlack,
    ]) {
      testWidgets(
        'renders contrasted backdrop, framed sheets, 16px+ gap, and Page X of Y dividers in ${preset.displayName}',
        (tester) async {
          tester.view.physicalSize = const Size(1024, 900);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.resetPhysicalSize);

          final theme = ReaderThemeTokens.fromPreset(preset);
          final container = createContainer(
            settings: const ReaderSettings(mode: ReadingMode.continuous),
          );
          addTearDown(container.dispose);

          await tester.pumpWidget(
            createTestApp(
              container: container,
              document: testPdfDoc,
              preset: preset,
            ),
          );
          await tester.pumpAndSettle();

          final backdropFinder = find.byKey(
            const ValueKey('pdf_continuous_backdrop'),
          );
          expect(backdropFinder, findsOneWidget);
          final backdrop = tester.widget<ColoredBox>(backdropFinder);
          expect(backdrop.color, equals(theme.pdfViewportBackdrop));

          final scaffold = tester.widget<Scaffold>(find.byType(Scaffold));
          expect(scaffold.backgroundColor, equals(theme.pdfViewportBackdrop));

          final sheet0Finder = find.byKey(const ValueKey('pdf_page_sheet_0'));
          final sheet1Finder = find.byKey(const ValueKey('pdf_page_sheet_1'));
          expect(sheet0Finder, findsOneWidget);
          expect(sheet1Finder, findsOneWidget);

          final sheet0Container = tester.widget<Container>(
            find.descendant(
              of: sheet0Finder,
              matching: find.byType(Container),
            ).first,
          );
          final decoration = sheet0Container.decoration! as BoxDecoration;
          expect(decoration.color, equals(theme.pdfPageSurface));
          expect(decoration.boxShadow, isNotEmpty);
          final border = decoration.border! as Border;
          expect(border.top.width, equals(1.0));
          expect(border.top.color, equals(theme.pdfPageBorder));

          final divider0Finder = find.byKey(
            const ValueKey('pdf_page_divider_0'),
          );
          final divider1Finder = find.byKey(
            const ValueKey('pdf_page_divider_1'),
          );
          expect(divider0Finder, findsOneWidget);
          expect(divider1Finder, findsOneWidget);
          expect(find.text('Page 1 of 3'), findsOneWidget);
          expect(find.text('Page 2 of 3'), findsOneWidget);

          final sheet0Rect = tester.getRect(sheet0Finder);
          final sheet1Rect = tester.getRect(sheet1Finder);
          final divider0Rect = tester.getRect(divider0Finder);
          expect(
            sheet1Rect.top - sheet0Rect.bottom,
            greaterThanOrEqualTo(PdfPageLayoutMetrics.pageGap),
          );
          expect(divider0Rect.top, greaterThanOrEqualTo(sheet0Rect.bottom));
          expect(divider0Rect.bottom, lessThanOrEqualTo(sheet1Rect.top));

          // Scroll down to verify final page label renders cleanly
          await tester.drag(find.byType(ReaderScreen), const Offset(0, -400));
          await tester.pumpAndSettle();
          expect(find.text('Page 3 of 3'), findsOneWidget);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
        },
      );
    }

    testWidgets(
      'preserves horizontal centering on desktop and fit-to-width on narrow mobile (< 600px)',
      (tester) async {
        // Desktop: 1024x800 with default contentMaxWidth: 680.0
        tester.view.physicalSize = const Size(1024, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        final desktopContainer = createContainer(
          settings: const ReaderSettings(mode: ReadingMode.continuous),
        );
        addTearDown(desktopContainer.dispose);

        await tester.pumpWidget(
          createTestApp(container: desktopContainer, document: testPdfDoc),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final desktopSheetRect = tester.getRect(
          find.byKey(const ValueKey('pdf_page_sheet_0')),
        );
        expect(desktopSheetRect.width, equals(680.0));
        expect(desktopSheetRect.center.dx, closeTo(512.0, 0.5));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));

        // Mobile: 360x800 (< 600px) -> 12px outer horizontal gutters => 336.0 width
        tester.view.physicalSize = const Size(360, 800);
        final mobileContainer = createContainer(
          settings: const ReaderSettings(mode: ReadingMode.continuous),
        );
        addTearDown(mobileContainer.dispose);

        await tester.pumpWidget(
          createTestApp(container: mobileContainer, document: testPdfDoc),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final mobileSheetRect = tester.getRect(
          find.byKey(const ValueKey('pdf_page_sheet_0')),
        );
        expect(mobileSheetRect.left, closeTo(12.0, 0.5));
        expect(mobileSheetRect.right, closeTo(348.0, 0.5));
        expect(mobileSheetRect.width, closeTo(336.0, 0.5));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      },
    );
  });

  group('PDF Paginated Mode Consistency', () {
    for (final viewport in [
      (label: 'desktop', size: const Size(1024, 800)),
      (label: 'mobile', size: const Size(360, 800)),
    ]) {
      testWidgets(
        'renders single framed page sheet with progress footer and snaps cleanly across pages on ${viewport.label}',
        (tester) async {
          tester.view.physicalSize = viewport.size;
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.resetPhysicalSize);

          final container = createContainer(
            settings: const ReaderSettings(mode: ReadingMode.paginated),
          );
          addTearDown(container.dispose);

          await tester.pumpWidget(
            createTestApp(container: container, document: testPdfDoc),
          );
          await tester.pumpAndSettle();

          expect(tester.takeException(), isNull);
          expect(
            find.byKey(const ValueKey('pdf_paginated_backdrop')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('pdf_paginated_page_sheet_0')),
            findsOneWidget,
          );
          expect(find.byType(PdfPageFooterDivider), findsNothing);
          expect(
            find.byKey(const ValueKey('pdf_paginated_page_progress_footer')),
            findsOneWidget,
          );
          expect(find.text('1 / 3'), findsOneWidget);
          expect(find.text('PDF Content on Page 1.'), findsOneWidget);

          final sheet0Rect = tester.getRect(
            find.byKey(const ValueKey('pdf_paginated_page_sheet_0')),
          );
          expect(sheet0Rect.left, greaterThanOrEqualTo(0.0));
          expect(sheet0Rect.right, lessThanOrEqualTo(viewport.size.width));

          await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
          await tester.pumpAndSettle();

          expect(tester.takeException(), isNull);
          expect(
            find.byKey(const ValueKey('pdf_paginated_page_sheet_1')),
            findsOneWidget,
          );
          expect(find.text('PDF Content on Page 2.'), findsOneWidget);
          expect(find.text('2 / 3'), findsOneWidget);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
        },
      );
    }
  });

  group('EPUB Reflowable Layout Preservation', () {
    testWidgets(
      'EPUB continuous mode does not render PDF sheets, dividers, or PDF backdrop',
      (tester) async {
        tester.view.physicalSize = const Size(1024, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
        final container = createContainer(
          settings: const ReaderSettings(mode: ReadingMode.continuous),
          toc: const [TocEntry(title: 'Chapter 1', pageIndex: 0)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          createTestApp(container: container, document: testEpubDoc),
        );
        await tester.pumpAndSettle();

        expect(find.byType(PdfPageSheet), findsNothing);
        expect(find.byType(PdfPageFooterDivider), findsNothing);
        expect(
          find.byKey(const ValueKey('pdf_continuous_backdrop')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('pdf_paginated_backdrop')),
          findsNothing,
        );
        final scaffold = tester.widget<Scaffold>(find.byType(Scaffold));
        expect(scaffold.backgroundColor, equals(theme.bgCanvas));
        expect(
          find.textContaining('Reflowable EPUB paragraph content.'),
          findsWidgets,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      },
    );
  });
}
