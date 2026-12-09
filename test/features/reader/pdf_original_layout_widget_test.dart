import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/theme/reader_theme.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';
import 'package:kawi/core/utils/bmp_encoder.dart';
import 'package:kawi/features/reader/models/search_models.dart';
import 'package:kawi/features/reader/providers/document_content_provider.dart';
import 'package:kawi/features/reader/providers/search_provider.dart';
import 'package:kawi/features/reader/services/document_extractor.dart';
import 'package:kawi/features/reader/widgets/original_layout_pdf_page.dart';
import 'package:kawi/features/reader/widgets/pdf_page_overlay_painter.dart';

Uint8List _makeDummyBmp() {
  // 2x2 white RGBA image encoded as valid BMP
  final rgba = Uint8List.fromList(List<int>.filled(2 * 2 * 4, 255));
  return BmpEncoder.encodeRgba(rgba, 2, 2);
}

void main() {
  group('OriginalLayoutPdfPage & PdfPageOverlayPainter Widget Tests', () {
    testWidgets(
      'renders raster image, CustomPaint overlay, and handles internal and external link taps',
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

        expect(find.byType(InteractiveViewer), findsOneWidget);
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
}
