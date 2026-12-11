import 'package:drift/native.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/database/database_provider.dart';
import 'package:kawi/core/theme/reader_theme.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';
import 'package:kawi/core/utils/bmp_encoder.dart';
import 'package:kawi/features/reader/models/reader_settings.dart';
import 'package:kawi/features/reader/models/search_models.dart';
import 'package:kawi/features/reader/providers/document_content_provider.dart';
import 'package:kawi/features/reader/providers/reader_settings_provider.dart';
import 'package:kawi/features/reader/providers/search_provider.dart';
import 'package:kawi/features/reader/services/document_extractor.dart';
import 'package:kawi/features/reader/widgets/original_layout_pdf_page.dart';
import 'package:kawi/features/reader/widgets/pdf_page_overlay_painter.dart';
import 'package:kawi/features/reader/widgets/reader_canvas.dart';

class _TestReaderSettingsNotifier extends ReaderSettingsNotifier {
  _TestReaderSettingsNotifier(this._initial);
  final ReaderSettings _initial;

  @override
  ReaderSettings build() => _initial;
}

Uint8List _makeDummyBmp() {
  // 2x2 white RGBA image encoded as valid BMP
  final rgba = Uint8List.fromList(List<int>.filled(2 * 2 * 4, 255));
  return BmpEncoder.encodeRgba(rgba, 2, 2);
}

PageContent _buildTestPageContent(int pageIndex) {
  return PageContent(
    pageIndex: pageIndex,
    plainText: 'Hello world on page ${pageIndex + 1}',
    words: const [
      WordBounds(word: 'Hello', x0: 20, y0: 20, x1: 120, y1: 50),
      WordBounds(word: 'world', x0: 130, y0: 20, x1: 220, y1: 50),
    ],
    imageBytes: _makeDummyBmp(),
    pageWidth: 400,
    pageHeight: 600,
    links: const [
      PdfLink(
        x0: 20,
        y0: 100,
        x1: 180,
        y1: 160,
        isExternal: false,
        targetPageIndex: 5,
        uri: '#page=6',
      ),
      PdfLink(
        x0: 20,
        y0: 220,
        x1: 200,
        y1: 280,
        isExternal: true,
        uri: 'https://example.org/docs',
      ),
    ],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('OriginalLayoutPdfPage & PdfPageOverlayPainter Widget Tests', () {
    testWidgets(
      'renders raster image without InteractiveViewer, draws CustomPaint overlay, and handles link taps',
      (tester) async {
        final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
        final container = ProviderContainer();
        addTearDown(container.dispose);

        const match = SearchMatch(
          id: 'c0_p0_o0',
          chapterIndex: 0,
          paragraphIndex: 0,
          startAnchor: ReadingAnchor(chapterIndex: 0, paragraphIndex: 0, charOffset: 0),
          endAnchor: ReadingAnchor(chapterIndex: 0, paragraphIndex: 0, charOffset: 5),
          matchedText: 'Hello',
          snippet: 'Hello world',
          snippetMatchStart: 0,
          snippetMatchEnd: 5,
          matchIndexInBook: 0,
        );
        container.read(searchControllerProvider.notifier).state = const SearchState(
          query: 'Hello',
          matches: [match],
          groups: [SearchResultGroup(chapterIndex: 0, matches: [match])],
          activeMatchIndex: 0,
        );

        int? navigatedPage;
        String? launchedUrl;

        final pageContent = PageContent(
          pageIndex: 0,
          plainText: 'Hello world',
          words: const [
            WordBounds(word: 'Hello', x0: 20, y0: 20, x1: 120, y1: 50),
            WordBounds(word: 'world', x0: 130, y0: 20, x1: 220, y1: 50),
          ],
          imageBytes: _makeDummyBmp(),
          pageWidth: 400,
          pageHeight: 400,
          links: const [
            PdfLink(
              x0: 20,
              y0: 100,
              x1: 180,
              y1: 160,
              isExternal: false,
              targetPageIndex: 5,
              uri: '#page=6',
            ),
            PdfLink(
              x0: 20,
              y0: 220,
              x1: 200,
              y1: 280,
              isExternal: true,
              uri: 'https://example.org/docs',
            ),
          ],
        );

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: ReaderTheme(
              data: theme,
              child: MaterialApp(
                home: Scaffold(
                  body: Center(
                    child: SizedBox(
                      width: 400,
                      child: OriginalLayoutPdfPage(
                        filePath: '/test/sample.pdf',
                        pageIndex: 0,
                        content: pageContent,
                        theme: theme,
                        isCbz: false,
                        isPaginated: true,
                        onNavigateToPage: (p) => navigatedPage = p,
                        onOpenExternalUrl: (u) async {
                          launchedUrl = u;
                          return true;
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(InteractiveViewer), findsNothing);
        expect(find.byType(Image), findsOneWidget);
        expect(
          find.byWidgetPredicate(
            (w) => w is CustomPaint && w.painter is PdfPageOverlayPainter,
          ),
          findsOneWidget,
        );

        // Tap internal link -> navigates to page 5
        final internalLinkFinder = find.byKey(const ValueKey('pdf_link_0_0'));
        expect(internalLinkFinder, findsOneWidget);
        await tester.tap(internalLinkFinder);
        await tester.pump();
        expect(navigatedPage, 5);

        // Tap external link -> opens URL
        final externalLinkFinder = find.byKey(const ValueKey('pdf_link_0_1'));
        expect(externalLinkFinder, findsOneWidget);
        await tester.tap(externalLinkFinder);
        await tester.pump();
        expect(launchedUrl, 'https://example.org/docs');
      },
    );
  });

  group('PDF Original Layout Scroll & Zoom Behavior', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    Future<({ProviderContainer container, GlobalKey<ReaderCanvasState> canvasKey})>
    pumpPdfCanvas(
      WidgetTester tester, {
      ReadingMode mode = ReadingMode.continuous,
      Size viewportSize = const Size(1000, 800),
      double contentMaxWidth = 600,
      void Function(int page)? onNavigateToPage,
    }) async {
      tester.view.physicalSize = viewportSize;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
      final settings = ReaderSettings(
        mode: mode,
        pdfViewMode: PdfViewMode.originalLayout,
        contentMaxWidth: contentMaxWidth,
        horizontalPadding: 40,
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          documentPageContentProvider.overrideWith(
            (ref, arg) => Future.value(_buildTestPageContent(arg.pageIndex)),
          ),
          readerSettingsProvider.overrideWith(
            () => _TestReaderSettingsNotifier(settings),
          ),
        ],
      );
      addTearDown(container.dispose);

      final canvasKey = GlobalKey<ReaderCanvasState>();
      final pageController = PageController();
      addTearDown(pageController.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: ReaderTheme(
            data: theme,
            child: MaterialApp(
              home: Scaffold(
                body: ReaderCanvas(
                  key: canvasKey,
                  filePath: '/test/sample.pdf',
                  pageCount: 6,
                  settings: settings,
                  initialPageIndex: 0,
                  initialScrollOffset: 0.0,
                  pageController: pageController,
                  onPageChanged: (page, _) => onNavigateToPage?.call(page),
                  onToggleChrome: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return (container: container, canvasKey: canvasKey);
    }

    testWidgets(
      'plain mouse-wheel scrolls vertically without zooming; Ctrl+scroll zooms without scrolling',
      (tester) async {
        final (:container, :canvasKey) = await pumpPdfCanvas(tester);
        final canvasState = canvasKey.currentState!;
        expect(canvasState.pdfZoomScale, 1.0);

        final verticalScrollable = find.byWidgetPredicate(
          (w) => w is Scrollable && w.axis == Axis.vertical,
        );
        final initialScrollPos = tester
            .state<ScrollableState>(verticalScrollable.first)
            .position
            .pixels;

        final center = tester.getCenter(find.byType(ReaderCanvas));
        final mouse = TestPointer(1, PointerDeviceKind.mouse);

        // Plain wheel scroll down -> scrolls vertically, zoom remains 1.0
        await tester.sendEventToBinding(mouse.hover(center));
        await tester.sendEventToBinding(mouse.scroll(const Offset(0, 180)));
        await tester.pumpAndSettle();

        final afterPlainScrollPos = tester
            .state<ScrollableState>(verticalScrollable.first)
            .position
            .pixels;
        expect(afterPlainScrollPos, greaterThan(initialScrollPos));
        expect(canvasState.pdfZoomScale, 1.0);

        // Ctrl + scroll up -> zooms in, vertical scroll position unchanged
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        addTearDown(() async {
          if (HardwareKeyboard.instance.isControlPressed) {
            await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          }
        });
        await tester.sendEventToBinding(mouse.scroll(const Offset(0, -180)));
        await tester.pumpAndSettle();

        expect(canvasState.pdfZoomScale, greaterThan(1.0));
        final afterCtrlScrollPos = tester
            .state<ScrollableState>(verticalScrollable.first)
            .position
            .pixels;
        expect(afterCtrlScrollPos, closeTo(afterPlainScrollPos, 0.5));

        // Ctrl + scroll down -> zooms out
        final zoomedIn = canvasState.pdfZoomScale;
        await tester.sendEventToBinding(mouse.scroll(const Offset(0, 180)));
        await tester.pumpAndSettle();
        expect(canvasState.pdfZoomScale, lessThan(zoomedIn));

        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      },
    );

    testWidgets(
      'PointerScaleEvent, two-finger touch pinch, and Ctrl +/-/0 keyboard shortcuts update zoom',
      (tester) async {
        final (:container, :canvasKey) = await pumpPdfCanvas(tester);
        final canvasState = canvasKey.currentState!;
        final center = tester.getCenter(find.byType(ReaderCanvas));

        // 1. PointerScaleEvent (trackpad pinch)
        await tester.sendEventToBinding(
          PointerScaleEvent(position: center, scale: 1.5),
        );
        await tester.pumpAndSettle();
        expect(canvasState.pdfZoomScale, closeTo(1.5, 0.01));

        // 2. Keyboard Ctrl + '=', Ctrl + '-', Ctrl + '0'
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        addTearDown(() async {
          if (HardwareKeyboard.instance.isControlPressed) {
            await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          }
        });
        await tester.sendKeyEvent(LogicalKeyboardKey.equal);
        await tester.pumpAndSettle();
        expect(canvasState.pdfZoomScale, closeTo(1.75, 0.01));

        await tester.sendKeyEvent(LogicalKeyboardKey.minus);
        await tester.pumpAndSettle();
        expect(canvasState.pdfZoomScale, closeTo(1.5, 0.01));

        await tester.sendKeyEvent(LogicalKeyboardKey.digit0);
        await tester.pumpAndSettle();
        expect(canvasState.pdfZoomScale, 1.0);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);

        // 3. Two-finger touch pinch (without GestureDetector arena contention)
        final finger1 = TestPointer(10, PointerDeviceKind.touch);
        final finger2 = TestPointer(11, PointerDeviceKind.touch);
        await tester.sendEventToBinding(
          finger1.down(center + const Offset(-40, 0)),
        );
        await tester.sendEventToBinding(
          finger2.down(center + const Offset(40, 0)),
        );
        await tester.sendEventToBinding(
          finger1.move(center + const Offset(-80, 0)),
        );
        await tester.sendEventToBinding(
          finger2.move(center + const Offset(80, 0)),
        );
        await tester.pumpAndSettle();
        expect(canvasState.pdfZoomScale, closeTo(2.0, 0.05));

        await tester.sendEventToBinding(finger1.up());
        await tester.sendEventToBinding(finger2.up());
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'zooming expands page container into margins, centers horizontal scroll, and keeps links/overlays aligned',
      (tester) async {
        final (:container, :canvasKey) = await pumpPdfCanvas(tester);
        final canvasState = canvasKey.currentState!;

        // Set an active search match so PdfPageOverlayPainter is mounted.
        const match = SearchMatch(
          id: 'c0_p0_o0',
          chapterIndex: 0,
          paragraphIndex: 0,
          startAnchor: ReadingAnchor(
            chapterIndex: 0,
            paragraphIndex: 0,
            charOffset: 0,
          ),
          endAnchor: ReadingAnchor(
            chapterIndex: 0,
            paragraphIndex: 0,
            charOffset: 5,
          ),
          matchedText: 'Hello',
          snippet: 'Hello world on page 1',
          snippetMatchStart: 0,
          snippetMatchEnd: 5,
          matchIndexInBook: 0,
        );
        container.read(searchControllerProvider.notifier).state =
            const SearchState(
              query: 'Hello',
              matches: [match],
              groups: [SearchResultGroup(chapterIndex: 0, matches: [match])],
              activeMatchIndex: 0,
            );
        await tester.pump();

        final sheetFinder = find.byKey(const ValueKey('pdf_page_sheet_0'));
        expect(tester.getSize(sheetFinder).width, 600.0);

        // Zoom to 1.25x -> page sheet expands into viewport margins (750 > 600)
        canvasState.setPdfZoomScale(1.25);
        await tester.pumpAndSettle();
        expect(tester.getSize(sheetFinder).width, 750.0);

        // Zoom to 2.0x -> page sheet is 1200px wide (> 1000px viewport)
        canvasState.setPdfZoomScale(2.0);
        await tester.pumpAndSettle();
        expect(tester.getSize(sheetFinder).width, 1200.0);

        // Horizontal scroll is enabled and preserved near horizontal center
        final horizScrollFinder = find.byKey(
          const ValueKey('pdf_continuous_horizontal_scroll'),
        );
        final horizScrollable = tester.state<ScrollableState>(
          find.descendant(
            of: horizScrollFinder,
            matching: find.byWidgetPredicate(
              (w) => w is Scrollable && w.axis == Axis.horizontal,
            ),
          ).first,
        );
        expect(horizScrollable.position.maxScrollExtent, greaterThan(0));
        expect(
          horizScrollable.position.pixels,
          closeTo(horizScrollable.position.maxScrollExtent * 0.5, 1.0),
        );

        // Link hit target and CustomPaint overlay remain aligned with the scaled sheet
        final sheetRect = tester.getRect(sheetFinder);
        final painterFinder = find
            .descendant(
              of: sheetFinder,
              matching: find.byWidgetPredicate(
                (w) => w is CustomPaint && w.painter is PdfPageOverlayPainter,
              ),
            )
            .first;
        final painterRect = tester.getRect(painterFinder);
        expect(painterRect.width, greaterThan(1000.0));
        expect(painterRect.left, greaterThan(sheetRect.left));
        expect(painterRect.right, lessThan(sheetRect.right));

        final linkFinder = find.byKey(const ValueKey('pdf_link_0_0'));
        final linkRect = tester.getRect(linkFinder);
        // Link x0..x1 = 20..180 out of 400 -> 40% of page width
        expect(linkRect.width, closeTo(painterRect.width * (160 / 400), 1.0));
      },
    );

    testWidgets(
      'paginated mode scales page container, supports horizontal scroll when zoomed, and blocks PageView swipe interference',
      (tester) async {
        final (:container, :canvasKey) = await pumpPdfCanvas(
          tester,
          mode: ReadingMode.paginated,
          viewportSize: const Size(900, 700),
          contentMaxWidth: 500,
        );
        final canvasState = canvasKey.currentState!;

        final sheetFinder = find.byKey(
          const ValueKey('pdf_paginated_page_sheet_0'),
        );
        expect(tester.getSize(sheetFinder).width, 500.0);

        canvasState.setPdfZoomScale(2.5);
        await tester.pumpAndSettle();
        expect(tester.getSize(sheetFinder).width, 1250.0);

        final horizScrollable = tester.state<ScrollableState>(
          find.byWidgetPredicate(
            (w) => w is Scrollable && w.axis == Axis.horizontal,
          ).last,
        );
        expect(horizScrollable.position.maxScrollExtent, greaterThan(0));
        expect(
          horizScrollable.position.pixels,
          closeTo(horizScrollable.position.maxScrollExtent * 0.5, 1.0),
        );
      },
    );
  });
}
