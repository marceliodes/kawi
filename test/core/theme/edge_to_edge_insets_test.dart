import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/database/database_provider.dart';
import 'package:kawi/core/theme/reader_theme.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';
import 'package:kawi/core/theme/spacing.dart';
import 'package:kawi/features/library/providers/library_provider.dart';
import 'package:kawi/features/library/screens/kawi_shell.dart';
import 'package:kawi/features/library/screens/library_screen.dart';
import 'package:kawi/features/library/widgets/sidebar_widget.dart';
import 'package:kawi/features/reader/constants/reader_layout_constants.dart';
import 'package:kawi/features/reader/models/document_models.dart';
import 'package:kawi/features/reader/models/reader_settings.dart';
import 'package:kawi/features/reader/providers/document_content_provider.dart';
import 'package:kawi/features/reader/screens/reader_screen.dart';
import 'package:kawi/features/reader/services/document_extractor.dart';
import 'package:kawi/features/reader/widgets/highlight_note_dialog.dart';
import 'package:kawi/features/reader/widgets/reader_canvas.dart';
import 'package:kawi/features/reader/widgets/reader_navigation_drawer.dart';
import 'package:kawi/features/reader/widgets/reader_search_hud.dart';
import 'package:kawi/features/reader/widgets/reader_selection_toolbar.dart';
import 'package:kawi/features/tts/providers/voice_manager_provider.dart';
import 'package:kawi/features/tts/screens/voice_manager_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

class _StubVoiceManagerNotifier extends VoiceManagerNotifier {
  @override
  VoiceManagerState build() => const VoiceManagerState();
}

DocumentEntry _sampleDoc({String id = 'doc-e2e-1', String title = 'Test Book'}) {
  return DocumentEntry(
    id: id,
    title: title,
    author: 'Author',
    filePath: '/sandbox/$id.epub',
    format: 'epub',
    pageCount: 3,
    addedAt: DateTime(2026),
    isCompleted: false,
    fileSizeBytes: 1024,
  );
}

Widget _wrapWithMediaQuery({
  required Size size,
  EdgeInsets padding = EdgeInsets.zero,
  EdgeInsets? viewPadding,
  EdgeInsets viewInsets = EdgeInsets.zero,
  required Widget child,
  List<dynamic> overrides = const [],
  ReaderThemePreset preset = ReaderThemePreset.paper,
}) {
  final themeData = ReaderThemeTokens.fromPreset(preset);
  return ProviderScope(
    overrides: overrides.cast(),
    child: ReaderTheme(
      data: themeData,
      child: MediaQuery(
        data: MediaQueryData(
          size: size,
          padding: padding,
          viewPadding: viewPadding ?? padding,
          viewInsets: viewInsets,
        ),
        child: MaterialApp(
          theme: ReaderTheme(data: themeData, child: const SizedBox.shrink())
              .toMaterialTheme(),
          home: child,
        ),
      ),
    ),
  );
}

void main() {
  group('Android native Edge-to-Edge static guardrails', () {
    test('MainActivity calls setDecorFitsSystemWindows after super.onCreate', () {
      final file = File(
        'android/app/src/main/kotlin/id/web/marcelio/kawi/MainActivity.kt',
      );
      expect(file.existsSync(), isTrue);
      final content = file.readAsStringSync();

      expect(content, contains('AudioServiceActivity()'));
      expect(content, isNot(contains('onBackPressed')));
      expect(content, isNot(contains('statusBarColor')));
      expect(content, isNot(contains('navigationBarColor')));

      final superIdx = content.indexOf('super.onCreate(savedInstanceState)');
      final edgeIdx = content.indexOf(
        'WindowCompat.setDecorFitsSystemWindows(window, false)',
      );
      expect(superIdx, isNonNegative);
      expect(edgeIdx, greaterThan(superIdx));
    });

    test('AndroidManifest enables predictive back and avoids opt-out flags', () {
      final manifest = File('android/app/src/main/AndroidManifest.xml')
          .readAsStringSync();
      expect(manifest, contains('android:enableOnBackInvokedCallback="true"'));
      expect(manifest, isNot(contains('windowOptOutEdgeToEdgeEnforcement')));
      expect(manifest, contains('android:windowSoftInputMode="adjustResize"'));

      for (final path in [
        'android/app/src/main/res/values/styles.xml',
        'android/app/src/main/res/values-night/styles.xml',
      ]) {
        final styles = File(path).readAsStringSync();
        expect(styles, isNot(contains('windowOptOutEdgeToEdgeEnforcement')));
        expect(styles, isNot(contains('statusBarColor')));
        expect(styles, isNot(contains('navigationBarColor')));
        expect(styles, isNot(contains('navigationBarDividerColor')));
      }
    });
  });

  group('ReaderTheme system bar overlay style', () {
    test('matches icon brightness and disables HyperOS forced scrims across all 8 presets', () {
      for (final preset in ReaderThemePreset.values) {
        final data = ReaderThemeTokens.fromPreset(preset);
        final style = ReaderTheme.systemUiOverlayStyleFor(data);
        final expectedIcon = preset.isDark ? Brightness.light : Brightness.dark;

        expect(style.statusBarColor, equals(Colors.transparent));
        expect(style.systemNavigationBarColor, equals(Colors.transparent));
        expect(
          style.systemNavigationBarDividerColor,
          equals(Colors.transparent),
        );
        expect(style.systemStatusBarContrastEnforced, isFalse);
        expect(style.systemNavigationBarContrastEnforced, isFalse);
        expect(style.statusBarIconBrightness, equals(expectedIcon));
        expect(style.systemNavigationBarIconBrightness, equals(expectedIcon));
        expect(
          style.statusBarBrightness,
          equals(preset.isDark ? Brightness.dark : Brightness.light),
        );
      }
    });
  });

  group('LibraryScreen & SidebarWidget edge-to-edge insets', () {
    testWidgets('GridView bottom padding adapts for gesture nav, 3-button nav, and desktop', (
      tester,
    ) async {
      final docs = [_sampleDoc(id: 'doc-1'), _sampleDoc(id: 'doc-2')];
      final overrides = [
        documentsStreamProvider.overrideWith((ref) => Stream.value(docs)),
        shelvesStreamProvider.overrideWith((ref) => Stream.value(<Shelf>[])),
        documentProgressProvider.overrideWith(
          (ref, docId) => Stream.value(null),
        ),
      ];

      for (final scenario in [
        (name: 'desktop', padding: EdgeInsets.zero, expectedBottom: Spacing.xl),
        (
          name: 'gesture',
          padding: const EdgeInsets.only(top: 44, bottom: 24),
          expectedBottom: Spacing.xl + 24,
        ),
        (
          name: '3-button',
          padding: const EdgeInsets.only(top: 44, bottom: 48),
          expectedBottom: Spacing.xl + 48,
        ),
      ]) {
        await tester.pumpWidget(
          _wrapWithMediaQuery(
            size: const Size(412, 915),
            padding: scenario.padding,
            overrides: overrides,
            child: const LibraryScreen(),
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));

        final grid = tester.widget<GridView>(find.byType(GridView));
        final resolved = grid.padding!.resolve(TextDirection.ltr);
        expect(
          resolved.bottom,
          equals(scenario.expectedBottom),
          reason: '${scenario.name} GridView bottom padding mismatch',
        );
      }
    });

    testWidgets('SidebarWidget clears drawer top/bottom insets and avoids top double-padding in desktop shell', (
      tester,
    ) async {
      final overrides = [
        documentsStreamProvider.overrideWith(
          (ref) => Stream.value(<DocumentEntry>[]),
        ),
        shelvesStreamProvider.overrideWith((ref) => Stream.value(<Shelf>[])),
      ];

      // Mobile drawer with tall cutout + 3-button nav
      await tester.pumpWidget(
        _wrapWithMediaQuery(
          size: const Size(412, 915),
          padding: const EdgeInsets.only(top: 44, bottom: 48),
          overrides: overrides,
          child: const Scaffold(body: SidebarWidget()),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      final mobileTop = tester.getTopLeft(find.text('LIBRARY')).dy;
      expect(mobileTop, greaterThanOrEqualTo(44.0));

      // Desktop/tablet shell (>= 720px) where AppBar already consumed top inset
      await tester.pumpWidget(
        _wrapWithMediaQuery(
          size: const Size(900, 600),
          padding: const EdgeInsets.only(top: 44, bottom: 24),
          overrides: overrides,
          child: const KawiShell(),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));
      final appBarBottom = tester.getBottomLeft(find.byType(AppBar)).dy;
      final sidebarHeaderTop = tester.getTopLeft(find.text('LIBRARY')).dy;
      // Should sit just below AppBar (Spacing.md + Spacing.lg = 40px), not 40 + 44px
      expect(sidebarHeaderTop - appBarBottom, lessThan(50.0));
    });
  });

  group('Reader metrics, canvas, HUD & selection toolbar', () {
    test('EpubPaginationMetrics preserves desktop math and adds non-zero insets', () {
      expect(EpubPaginationMetrics.effectiveTopPadding(0), equals(64.0));
      expect(EpubPaginationMetrics.effectiveTopPadding(44), equals(64.0));
      expect(EpubPaginationMetrics.effectiveTopPadding(56), equals(72.0));
      expect(EpubPaginationMetrics.effectiveBottomPadding(0), equals(24.0));
      expect(EpubPaginationMetrics.effectiveBottomPadding(48), equals(72.0));

      expect(
        EpubPaginationMetrics.computeColumnHeight(800),
        equals(800 - EpubPaginationMetrics.verticalChromeHeight),
      );
      expect(
        EpubPaginationMetrics.computeColumnHeight(800, bottomInset: 48),
        equals(800 - EpubPaginationMetrics.verticalChromeHeight - 48),
      );
      expect(
        EpubPaginationMetrics.computeColumnWidth(
          viewportWidth: 600,
          horizontalPadding: 24,
          maxContentWidth: 700,
          horizontalInset: 68,
        ),
        equals(600 - 68 - 48),
      );
    });

    testWidgets('ReaderCanvas lifts paginated footer and adds continuous bottom padding for 3-button nav', (
      tester,
    ) async {
      const chunk = PageChunk(
        pageIndexInChapter: 0,
        chapterIndex: 0,
        startParagraphIndex: 0,
        startCharOffset: 0,
        endParagraphIndex: 0,
        endCharOffset: 20,
        nodes: [ParagraphNode([TextSegment('Paginated content.')])],
      );

      await tester.pumpWidget(
        _wrapWithMediaQuery(
          size: const Size(412, 915),
          padding: const EdgeInsets.only(top: 44, bottom: 48),
          child: Scaffold(
            body: ReaderCanvas(
              filePath: '/tmp/book.epub',
              pageCount: 1,
              settings: const ReaderSettings(mode: ReadingMode.paginated),
              initialPageIndex: 0,
              initialScrollOffset: 0,
              pageController: PageController(),
              onPageChanged: (_, _) {},
              onToggleChrome: () {},
              epubChunks: const [chunk],
              isEpub: true,
              chapterIndex: 0,
              pageIndexInChapter: 0,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final footerBottom = tester
          .getBottomLeft(find.byKey(const ValueKey('paginated_page_progress_footer')))
          .dy;
      expect(footerBottom, lessThanOrEqualTo(915 - 48));

      // Continuous mode adds mediaPadding.bottom onto 96px baseline
      await tester.pumpWidget(
        _wrapWithMediaQuery(
          size: const Size(412, 915),
          padding: const EdgeInsets.only(top: 44, bottom: 48),
          child: Scaffold(
            body: ReaderCanvas(
              filePath: '/tmp/book.epub',
              pageCount: 1,
              settings: const ReaderSettings(),
              initialPageIndex: 0,
              initialScrollOffset: 0,
              pageController: PageController(),
              onPageChanged: (_, _) {},
              onToggleChrome: () {},
              epubNodes: const [ParagraphNode([TextSegment('Continuous.')])],
              isEpub: true,
              chapterIndex: 0,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final listWidget = tester.widget<ScrollablePositionedList>(
        find.byType(ScrollablePositionedList),
      );
      expect(listWidget.padding!.bottom, equals(96.0 + 48.0));
    });

    testWidgets('ReaderSelectionToolbar clamps inside cutouts, 3-button nav, and keyboard', (
      tester,
    ) async {
      // Top cutout clamp
      await tester.pumpWidget(
        _wrapWithMediaQuery(
          size: const Size(390, 844),
          padding: const EdgeInsets.only(top: 44, left: 24, right: 24, bottom: 48),
          child: Scaffold(
            body: ReaderSelectionToolbar(
              anchors: const TextSelectionToolbarAnchors(
                primaryAnchor: Offset(10, 10),
                secondaryAnchor: Offset(10, 20),
              ),
              selectedText: 'Top edge',
              startAnchor: const ReadingAnchor(
                chapterIndex: 0,
                paragraphIndex: 0,
                charOffset: 0,
              ),
              endAnchor: const ReadingAnchor(
                chapterIndex: 0,
                paragraphIndex: 0,
                charOffset: 8,
              ),
              onColorSelected: (_) {},
              onAddOrEditNote: () {},
              onClose: () {},
            ),
          ),
        ),
      );
      final positionedTop = tester.widget<Positioned>(find.byType(Positioned));
      expect(positionedTop.top, greaterThanOrEqualTo(44.0 + 12.0));
      expect(positionedTop.left, greaterThanOrEqualTo(24.0 + 16.0));

      // Bottom keyboard clamp (mounted outside Scaffold.body, matching Overlay)
      await tester.pumpWidget(
        _wrapWithMediaQuery(
          size: const Size(390, 844),
          padding: const EdgeInsets.only(top: 44),
          viewPadding: const EdgeInsets.only(top: 44, bottom: 48),
          viewInsets: const EdgeInsets.only(bottom: 320),
          child: Material(
            child: ReaderSelectionToolbar(
              anchors: const TextSelectionToolbarAnchors(
                primaryAnchor: Offset(200, 820),
              ),
              selectedText: 'Bottom edge',
              startAnchor: const ReadingAnchor(
                chapterIndex: 0,
                paragraphIndex: 0,
                charOffset: 0,
              ),
              endAnchor: const ReadingAnchor(
                chapterIndex: 0,
                paragraphIndex: 0,
                charOffset: 11,
              ),
              onColorSelected: (_) {},
              onAddOrEditNote: () {},
              onClose: () {},
            ),
          ),
        ),
      );
      final positionedBottom = tester.widget<Positioned>(find.byType(Positioned));
      expect(positionedBottom.top! + 44.0, lessThanOrEqualTo(844 - 320 - 12));
    });

    testWidgets('ReaderScreen search HUD clears top cutout on landscape/tablet (>= 600px)', (
      tester,
    ) async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final doc = _sampleDoc();

      await tester.pumpWidget(
        _wrapWithMediaQuery(
          size: const Size(844, 390),
          padding: const EdgeInsets.only(top: 44, left: 44, right: 24, bottom: 24),
          overrides: [
            databaseProvider.overrideWithValue(db),
            documentTocProvider(doc.filePath).overrideWith(
              (ref) => Future.value([const TocEntry(title: 'Ch 1', pageIndex: 0)]),
            ),
            documentPageContentProvider.overrideWith(
              (ref, arg) => Future.value(
                PageContent(
                  pageIndex: arg.pageIndex,
                  plainText: 'Sample text',
                  words: const [],
                ),
              ),
            ),
          ],
          child: ReaderScreen(document: doc),
        ),
      );
      await tester.pump(const Duration(milliseconds: 400));

      // Back button inside _buildTopAppBar should clear left cutout (44 + Spacing.md)
      final backLeft = tester.getTopLeft(find.byTooltip('Back to Library')).dx;
      expect(backLeft, greaterThanOrEqualTo(44.0));

      // Open search HUD
      await tester.tap(find.byTooltip('Find in book (Ctrl+F)'));
      await tester.pump(const Duration(milliseconds: 200));

      final hudTop = tester.getTopLeft(find.byType(ReaderSearchHud)).dy;
      expect(hudTop, greaterThanOrEqualTo(44.0));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    });
  });

  group('Sheets, drawer & keyboard-safe dialogs', () {
    testWidgets('VoiceManagerScreen pads ListView bottom for 3-button nav and keeps 0 extra on desktop', (
      tester,
    ) async {
      final overrides = [
        voiceManagerProvider.overrideWith(_StubVoiceManagerNotifier.new),
      ];

      await tester.pumpWidget(
        _wrapWithMediaQuery(
          size: const Size(412, 915),
          padding: const EdgeInsets.only(top: 44, bottom: 48),
          overrides: overrides,
          child: const Scaffold(body: VoiceManagerScreen()),
        ),
      );
      await tester.pump();
      final androidList = tester.widget<ListView>(find.byType(ListView));
      expect(
        androidList.padding!.resolve(TextDirection.ltr).bottom,
        equals(Spacing.md + 48.0),
      );

      await tester.pumpWidget(
        _wrapWithMediaQuery(
          size: const Size(1024, 768),
          overrides: overrides,
          child: const Scaffold(body: VoiceManagerScreen()),
        ),
      );
      await tester.pump();
      final desktopList = tester.widget<ListView>(find.byType(ListView));
      expect(
        desktopList.padding!.resolve(TextDirection.ltr).bottom,
        equals(Spacing.md),
      );
    });

    testWidgets('ReaderNavigationDrawer lifts content by viewInsets.bottom when keyboard opens', (
      tester,
    ) async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final doc = _sampleDoc();
      final scaffoldKey = GlobalKey<ScaffoldState>();

      await tester.pumpWidget(
        _wrapWithMediaQuery(
          size: const Size(412, 915),
          padding: const EdgeInsets.only(top: 44),
          viewPadding: const EdgeInsets.only(top: 44, bottom: 48),
          viewInsets: const EdgeInsets.only(bottom: 320),
          overrides: [
            databaseProvider.overrideWithValue(db),
            documentTocProvider(doc.filePath).overrideWith(
              (ref) => Future.value([const TocEntry(title: 'Ch 1', pageIndex: 0)]),
            ),
          ],
          child: Scaffold(
            key: scaffoldKey,
            drawer: ReaderNavigationDrawer(
              documentId: doc.id,
              filePath: doc.filePath,
              currentPageIndex: 0,
              onSelectPage: (_) {},
            ),
            body: const SizedBox.shrink(),
          ),
        ),
      );
      scaffoldKey.currentState!.openDrawer();
      await tester.pumpAndSettle();

      final animatedPadding = tester.widget<AnimatedPadding>(
        find.descendant(
          of: find.byType(Drawer),
          matching: find.byType(AnimatedPadding),
        ),
      );
      expect(
        animatedPadding.padding.resolve(TextDirection.ltr).bottom,
        equals(320.0),
      );
    });

    testWidgets('HighlightNoteDialog scrolls without overflow when keyboard is open in landscape', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(640, 360);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        _wrapWithMediaQuery(
          size: const Size(640, 360),
          padding: const EdgeInsets.only(top: 24),
          viewInsets: const EdgeInsets.only(bottom: 180),
          child: Scaffold(
            body: HighlightNoteDialog(
              selectedText: 'A passage worth annotating carefully.',
              initialColorHex: '#FFD54F',
              onSave: (_, _) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      expect(find.text('Save Note'), findsOneWidget);
    });
  });
}
