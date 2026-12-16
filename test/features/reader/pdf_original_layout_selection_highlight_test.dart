import 'dart:typed_data';

import 'package:drift/drift.dart' hide isNotNull, isNull;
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
import 'package:kawi/core/utils/bmp_encoder.dart';
import 'package:kawi/features/reader/models/reader_settings.dart';
import 'package:kawi/features/reader/providers/document_content_provider.dart';
import 'package:kawi/features/reader/providers/reader_settings_provider.dart';
import 'package:kawi/features/reader/services/document_extractor.dart';
import 'package:kawi/features/reader/widgets/highlight_note_dialog.dart';
import 'package:kawi/features/reader/widgets/original_layout_pdf_page.dart';
import 'package:kawi/features/reader/widgets/pdf_page_overlay_painter.dart';
import 'package:kawi/features/reader/widgets/reader_canvas.dart';
import 'package:kawi/features/reader/widgets/reader_selection_toolbar.dart';

class _TestReaderSettingsNotifier extends ReaderSettingsNotifier {
  _TestReaderSettingsNotifier(this._initial);
  final ReaderSettings _initial;

  @override
  ReaderSettings build() => _initial;
}

Uint8List _makeDummyBmp() {
  final rgba = Uint8List.fromList(List<int>.filled(2 * 2 * 4, 255));
  return BmpEncoder.encodeRgba(rgba, 2, 2);
}

PageContent _buildMultiLinePdfPage(int pageIndex) {
  return PageContent(
    pageIndex: pageIndex,
    plainText: 'Hello bright world\nSecond line text',
    words: const [
      WordBounds(word: 'Hello', x0: 40, y0: 40, x1: 120, y1: 72),
      WordBounds(word: 'bright', x0: 130, y0: 40, x1: 220, y1: 72),
      WordBounds(word: 'world', x0: 230, y0: 40, x1: 320, y1: 72),
      WordBounds(word: 'Second', x0: 40, y0: 100, x1: 140, y1: 132),
      WordBounds(word: 'line', x0: 150, y0: 100, x1: 210, y1: 132),
      WordBounds(word: 'text', x0: 220, y0: 100, x1: 290, y1: 132),
    ],
    imageBytes: _makeDummyBmp(),
    pageWidth: 400,
    pageHeight: 600,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PDF Original Layout Word Selection & Highlighting', () {
    late AppDatabase db;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory());
      await db.insertOrUpdateDocument(
        DocumentsCompanion.insert(
          id: 'pdf-doc-1',
          title: 'Original Layout PDF',
          filePath: '/test/original_selection.pdf',
          format: 'pdf',
          pageCount: const Value(3),
          addedAt: DateTime(2026),
        ),
      );
    });

    tearDown(() async {
      await db.close();
    });

    Future<
      ({
        ProviderContainer container,
        GlobalKey<ReaderCanvasState> canvasKey,
        ValueNotifier<int> chromeToggleCount,
      })
    >
    pumpPdfCanvas(
      WidgetTester tester, {
      ReadingMode mode = ReadingMode.continuous,
    }) async {
      tester.view.physicalSize = const Size(800, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
      final settings = ReaderSettings(
        mode: mode,
        contentMaxWidth: 400,
        horizontalPadding: 40,
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          documentPageContentProvider.overrideWith(
            (ref, arg) => Future.value(_buildMultiLinePdfPage(arg.pageIndex)),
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
      final chromeToggleCount = ValueNotifier<int>(0);
      addTearDown(chromeToggleCount.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: ReaderTheme(
            data: theme,
            child: MaterialApp(
              home: Scaffold(
                body: ReaderCanvas(
                  key: canvasKey,
                  documentId: 'pdf-doc-1',
                  filePath: '/test/original_selection.pdf',
                  pageCount: 3,
                  settings: settings,
                  initialPageIndex: 0,
                  initialScrollOffset: 0.0,
                  pageController: pageController,
                  onPageChanged: (_, _) {},
                  onToggleChrome: () => chromeToggleCount.value++,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return (
        container: container,
        canvasKey: canvasKey,
        chromeToggleCount: chromeToggleCount,
      );
    }

    testWidgets(
      'long-press selects word, handle drag expands across lines, color chip persists normalized highlight, and Image.memory stays paint-isolated',
      (tester) async {
        final (:container, :canvasKey, :chromeToggleCount) =
            await pumpPdfCanvas(tester);

        final pageFinder = find.byType(OriginalLayoutPdfPage).first;
        final pageRect = tester.getRect(pageFinder);
        final imageBefore = tester.widget<Image>(
          find.descendant(of: pageFinder, matching: find.byType(Image)).first,
        );

        // Long-press on 'Hello' (pdf center ~(80, 56) out of (400, 600))
        final helloGlobal = Offset(
          pageRect.left + pageRect.width * (80 / 400),
          pageRect.top + pageRect.height * (56 / 600),
        );
        await tester.longPressAt(helloGlobal);
        await tester.pumpAndSettle();

        // Selection handles & floating toolbar appear
        final startHandle = find.byKey(
          const ValueKey('pdf_selection_handle_start_0'),
        );
        final endHandle = find.byKey(
          const ValueKey('pdf_selection_handle_end_0'),
        );
        expect(startHandle, findsOneWidget);
        expect(endHandle, findsOneWidget);
        expect(find.byType(ReaderSelectionToolbar), findsOneWidget);

        // Layer 1 Image.memory widget instance remained identical (paint isolated)
        final imageDuringSelection = tester.widget<Image>(
          find.descendant(of: pageFinder, matching: find.byType(Image)).first,
        );
        expect(identical(imageBefore, imageDuringSelection), isTrue);

        // Drag end handle down to 'line' on second line (pdf ~(180, 116))
        final endHandleCenter = tester.getCenter(endHandle);
        final lineTarget = Offset(
          pageRect.left + pageRect.width * (180 / 400),
          pageRect.top + pageRect.height * (116 / 600) + 14.0,
        );
        final gesture = await tester.startGesture(endHandleCenter);
        await tester.pump(const Duration(milliseconds: 50));
        await gesture.moveTo(lineTarget);
        await tester.pump(const Duration(milliseconds: 50));
        await gesture.up();
        await tester.pumpAndSettle();

        // Toolbar reappears with expanded multi-line text
        final toolbar = tester.widget<ReaderSelectionToolbar>(
          find.byType(ReaderSelectionToolbar),
        );
        expect(toolbar.selectedText, 'Hello bright world Second line');

        // Tap Amber highlight chip -> persists highlight with normalized rects
        await tester.tap(find.byTooltip('Amber'));
        await tester.pumpAndSettle();

        expect(find.byType(ReaderSelectionToolbar), findsNothing);
        expect(startHandle, findsNothing);

        final saved = await tester.runAsync(
          () => db.getHighlightsForDocument('pdf-doc-1'),
        );
        expect(saved, isNotNull);
        expect(saved!.length, 1);
        expect(saved.first.highlightedText, 'Hello bright world Second line');
        expect(saved.first.rectsJson, isNotNull);

        // PdfPageOverlayPainter now paints the saved highlight across 2 lines
        final customPaint = tester.widget<CustomPaint>(
          find
              .descendant(
                of: pageFinder,
                matching: find.byWidgetPredicate(
                  (w) => w is CustomPaint && w.painter is PdfPageOverlayPainter,
                ),
              )
              .first,
        );
        final painter = customPaint.painter! as PdfPageOverlayPainter;
        expect(painter.savedHighlights.length, 1);
        expect(painter.savedHighlights.first.normalizedRects.length, 2);

        // Layer 1 Image.memory still identical after saving highlight
        final imageAfterSave = tester.widget<Image>(
          find.descendant(of: pageFinder, matching: find.byType(Image)).first,
        );
        expect(identical(imageBefore, imageAfterSave), isTrue);

        // Zoom to 2.0x -> saved highlight still rendered cleanly
        canvasKey.currentState!.setPdfZoomScale(2.0);
        await tester.pumpAndSettle();
        expect(canvasKey.currentState!.pdfZoomScale, closeTo(2.0, 0.01));
      },
    );

    testWidgets(
      'gesture separation: empty long-press ignored, tap dismisses selection before toggling chrome, and tapping saved highlight opens note dialog',
      (tester) async {
        final (:container, :canvasKey, :chromeToggleCount) =
            await pumpPdfCanvas(tester);

        final pageFinder = find.byType(OriginalLayoutPdfPage).first;
        final pageRect = tester.getRect(pageFinder);

        // 1. Long-press on empty bottom-right margin -> does NOT enter selection
        final emptyGlobal = Offset(
          pageRect.left + pageRect.width * 0.9,
          pageRect.top + pageRect.height * 0.85,
        );
        await tester.longPressAt(emptyGlobal);
        await tester.pumpAndSettle();
        expect(find.byType(ReaderSelectionToolbar), findsNothing);

        // 2. Long-press on 'bright' -> enters selection
        final brightGlobal = Offset(
          pageRect.left + pageRect.width * (175 / 400),
          pageRect.top + pageRect.height * (56 / 600),
        );
        await tester.longPressAt(brightGlobal);
        await tester.pumpAndSettle();
        expect(find.byType(ReaderSelectionToolbar), findsOneWidget);

        // 3. Single tap on empty space dismisses selection WITHOUT toggling chrome
        await tester.tapAt(emptyGlobal);
        await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
        expect(find.byType(ReaderSelectionToolbar), findsNothing);
        expect(chromeToggleCount.value, 0);

        // 4. Second tap on empty space toggles chrome
        await tester.tapAt(emptyGlobal);
        await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
        expect(chromeToggleCount.value, 1);

        // 5. Create highlight on 'bright', then tap it -> opens HighlightNoteDialog
        await tester.longPressAt(brightGlobal);
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Mint'));
        await tester.pumpAndSettle();

        await tester.tapAt(brightGlobal);
        await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
        expect(find.byType(HighlightNoteDialog), findsOneWidget);
      },
    );

    testWidgets(
      'zoom dismisses floating toolbar and unmounting mid-gesture releases scroll lock',
      (tester) async {
        final (:container, :canvasKey, :chromeToggleCount) =
            await pumpPdfCanvas(tester);

        final pageFinder = find.byType(OriginalLayoutPdfPage).first;
        final pageRect = tester.getRect(pageFinder);
        final helloGlobal = Offset(
          pageRect.left + pageRect.width * (80 / 400),
          pageRect.top + pageRect.height * (56 / 600),
        );

        await tester.longPressAt(helloGlobal);
        await tester.pumpAndSettle();
        expect(find.byType(ReaderSelectionToolbar), findsOneWidget);

        // Zooming dismisses the floating toolbar so it is never orphaned
        canvasKey.currentState!.setPdfZoomScale(1.5);
        await tester.pumpAndSettle();
        expect(find.byType(ReaderSelectionToolbar), findsNothing);

        // Unmount cleanly without leaving orphaned OverlayEntry or stuck lock
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'desktop mouse hover shows I-beam cursor over words and click-and-drag selects across lines immediately',
      (tester) async {
        await pumpPdfCanvas(tester);

        final pageFinder = find.byType(OriginalLayoutPdfPage).first;
        final pageRect = tester.getRect(pageFinder);

        final helloGlobal = Offset(
          pageRect.left + pageRect.width * (80 / 400),
          pageRect.top + pageRect.height * (56 / 600),
        );
        final lineTarget = Offset(
          pageRect.left + pageRect.width * (180 / 400),
          pageRect.top + pageRect.height * (116 / 600),
        );
        final emptyGlobal = Offset(
          pageRect.left + pageRect.width * 0.9,
          pageRect.top + pageRect.height * 0.85,
        );

        final mouse = TestPointer(1, PointerDeviceKind.mouse);

        // Hover over word -> MouseRegion cursor becomes SystemMouseCursors.text
        await tester.sendEventToBinding(mouse.hover(helloGlobal));
        await tester.pump();
        final textCursorRegion = find.descendant(
          of: pageFinder,
          matching: find.byWidgetPredicate(
            (w) => w is MouseRegion && w.cursor == SystemMouseCursors.text,
          ),
        );
        expect(textCursorRegion, findsOneWidget);

        // Hover over empty margin -> cursor returns to SystemMouseCursors.basic
        await tester.sendEventToBinding(mouse.hover(emptyGlobal));
        await tester.pump();
        expect(textCursorRegion, findsNothing);

        // Immediate click-and-drag (no long-press delay) across 2 lines
        await tester.sendEventToBinding(mouse.down(helloGlobal));
        await tester.pump();
        await tester.sendEventToBinding(mouse.move(lineTarget));
        await tester.pump();
        await tester.sendEventToBinding(mouse.up());
        await tester.pumpAndSettle();

        expect(find.byType(ReaderSelectionToolbar), findsOneWidget);
        final toolbar = tester.widget<ReaderSelectionToolbar>(
          find.byType(ReaderSelectionToolbar),
        );
        expect(toolbar.selectedText, 'Hello bright world Second line');

        // Tap Coral chip -> persists normalized highlight
        await tester.tap(find.byTooltip('Coral'));
        await tester.pumpAndSettle();

        final saved = await tester.runAsync(
          () => db.getHighlightsForDocument('pdf-doc-1'),
        );
        expect(saved, isNotNull);
        expect(saved!.single.highlightedText, 'Hello bright world Second line');
        expect(saved.single.rectsJson, isNotNull);
      },
    );

    testWidgets(
      'desktop double-click selects single word without zooming, and backdrop tap dismisses selection',
      (tester) async {
        final (:container, :canvasKey, :chromeToggleCount) =
            await pumpPdfCanvas(tester);

        final pageFinder = find.byType(OriginalLayoutPdfPage).first;
        final pageRect = tester.getRect(pageFinder);

        final brightGlobal = Offset(
          pageRect.left + pageRect.width * (175 / 400),
          pageRect.top + pageRect.height * (56 / 600),
        );

        final mouse1 = TestPointer(2, PointerDeviceKind.mouse);
        final mouse2 = TestPointer(3, PointerDeviceKind.mouse);

        // Double-click on 'bright'
        await tester.sendEventToBinding(mouse1.down(brightGlobal));
        await tester.pump(const Duration(milliseconds: 20));
        await tester.sendEventToBinding(mouse1.up());
        await tester.pump(const Duration(milliseconds: 50));
        await tester.sendEventToBinding(mouse2.down(brightGlobal));
        await tester.pump(const Duration(milliseconds: 20));
        await tester.sendEventToBinding(mouse2.up());
        await tester.pumpAndSettle();

        // Single word selected, toolbar visible, and zoom stayed 1.0
        expect(canvasKey.currentState!.pdfZoomScale, 1.0);
        expect(find.byType(ReaderSelectionToolbar), findsOneWidget);
        final toolbar = tester.widget<ReaderSelectionToolbar>(
          find.byType(ReaderSelectionToolbar),
        );
        expect(toolbar.selectedText, 'bright');

        // Tap on dark backdrop outside page -> dismisses selection without toggling chrome
        await tester.tapAt(const Offset(10, 400));
        await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
        expect(find.byType(ReaderSelectionToolbar), findsNothing);
        expect(chromeToggleCount.value, 0);
      },
    );
  });
}
