import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/theme/reader_theme.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';
import 'package:kawi/core/utils/bmp_encoder.dart';
import 'package:kawi/features/library/providers/library_provider.dart';
import 'package:kawi/features/library/widgets/book_card.dart';
import 'package:kawi/features/reader/models/document_models.dart';
import 'package:kawi/features/reader/models/reader_settings.dart';
import 'package:kawi/features/reader/providers/document_content_provider.dart';
import 'package:kawi/features/reader/services/document_extractor.dart';
import 'package:kawi/features/reader/services/pdf_page_raster_cache.dart';
import 'package:kawi/features/reader/widgets/original_layout_pdf_page.dart';
import 'package:kawi/features/reader/widgets/pdf_page_overlay_painter.dart';
import 'package:kawi/features/reader/widgets/reader_canvas.dart';
import 'package:kawi/features/tts/models/tts_models.dart';
import 'package:kawi/features/tts/providers/tts_provider.dart';

class _ControlledTtsNotifier extends TtsStateNotifier {
  @override
  TtsState build() => const TtsState();

  void emit(TtsState next) {
    state = next;
  }
}

final Uint8List _k1x1Png = Uint8List.fromList(const [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

void main() {
  group('Part A: PdfPageRasterCache & ImageCache Eviction', () {
    testWidgets(
      'evicts corresponding MemoryImage from PaintingBinding.instance.imageCache on LRU eviction and evictForDocument',
      (tester) async {
        final bmpA = BmpEncoder.encodeRgba(
          Uint8List.fromList([255, 0, 0, 255]),
          1,
          1,
        );
        final bmpB = BmpEncoder.encodeRgba(
          Uint8List.fromList([0, 255, 0, 255]),
          1,
          1,
        );

        final cache = PdfPageRasterCache(
          maxBytes: bmpA.lengthInBytes,
          maxEntries: 1,
        );

        Future<void> cacheIntoFlutter(Uint8List bytes) async {
          final provider = MemoryImage(bytes);
          final completer = Completer<void>();
          final stream = provider.resolve(ImageConfiguration.empty);
          late ImageStreamListener listener;
          listener = ImageStreamListener(
            (info, _) {
              if (!completer.isCompleted) completer.complete();
              stream.removeListener(listener);
            },
            onError: (err, st) {
              if (!completer.isCompleted) completer.completeError(err, st);
              stream.removeListener(listener);
            },
          );
          stream.addListener(listener);
          await completer.future;
        }

        await tester.runAsync(() async {
          cache.put('/tmp/doc.pdf', 0, 800, bmpA);
          await cacheIntoFlutter(bmpA);
          expect(
            PaintingBinding.instance.imageCache.containsKey(MemoryImage(bmpA)),
            isTrue,
          );

          // Putting bmpB evicts bmpA from both PdfPageRasterCache and ImageCache
          cache.put('/tmp/doc.pdf', 1, 800, bmpB);
          expect(
            PaintingBinding.instance.imageCache.containsKey(MemoryImage(bmpA)),
            isFalse,
          );

          await cacheIntoFlutter(bmpB);
          expect(
            PaintingBinding.instance.imageCache.containsKey(MemoryImage(bmpB)),
            isTrue,
          );

          // Closing document evicts bmpB from Flutter's ImageCache too
          cache.evictForDocument('/tmp/doc.pdf');
          expect(
            PaintingBinding.instance.imageCache.containsKey(MemoryImage(bmpB)),
            isFalse,
          );
        });
      },
    );
  });

  group('Part A: Selective TTS Rebuilds & Paint Isolation', () {
    testWidgets(
      'non-matching continuous EPUB paragraphs do not rebuild when TTS advances sentences',
      (tester) async {
        final ttsNotifier = _ControlledTtsNotifier();
        final pageController = PageController();
        addTearDown(pageController.dispose);

        const nodes = <DocumentNode>[
          ParagraphNode([TextSegment('First paragraph sentence one. Sentence two.')]),
          ParagraphNode([TextSegment('Second paragraph speaking next.')]),
          ParagraphNode([TextSegment('Third untouched paragraph stays static.')]),
        ];

        final container = ProviderContainer(
          overrides: [
            ttsStateProvider.overrideWith(() => ttsNotifier),
            documentChapterNodesProvider.overrideWith((ref, arg) async => nodes),
          ],
        );
        addTearDown(container.dispose);

        final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: ReaderTheme(
              data: theme,
              child: MaterialApp(
                home: Scaffold(
                  body: ReaderCanvas(
                    documentId: 'doc-selective',
                    filePath: '/tmp/selective.epub',
                    pageCount: 1,
                    settings: const ReaderSettings(),
                    initialPageIndex: 0,
                    initialChapterIndex: 0,
                    initialScrollOffset: 0.0,
                    pageController: pageController,
                    onPageChanged: (_, _) {},
                    onToggleChrome: () {},
                    epubNodes: nodes,
                    isEpub: true,
                    chapterIndex: 0,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        RichText findParagraphRichText(String snippet) {
          return tester
              .widgetList<RichText>(find.byType(RichText))
              .firstWhere((rt) => rt.text.toPlainText().contains(snippet));
        }

        final p2Before = findParagraphRichText('Third untouched paragraph');

        // Speak sentence 0 in paragraph 0
        ttsNotifier.emit(
          const TtsState(
            playbackState: TtsPlaybackState.playing,
            totalSentences: 3,
            currentSentenceText: 'First paragraph sentence one.',
            currentSentenceStartAnchor: ReadingAnchor(
              chapterIndex: 0,
              paragraphIndex: 0,
              charOffset: 0,
            ),
            currentSentenceEndAnchor: ReadingAnchor(
              chapterIndex: 0,
              paragraphIndex: 0,
              charOffset: 29,
            ),
          ),
        );
        await tester.pump();

        final p2AfterTick1 = findParagraphRichText('Third untouched paragraph');
        expect(identical(p2Before, p2AfterTick1), isTrue);

        // Advance to paragraph 1
        ttsNotifier.emit(
          const TtsState(
            playbackState: TtsPlaybackState.playing,
            currentSentenceIndex: 1,
            totalSentences: 3,
            currentSentenceText: 'Second paragraph speaking next.',
            currentSentenceStartAnchor: ReadingAnchor(
              chapterIndex: 0,
              paragraphIndex: 1,
              charOffset: 0,
            ),
            currentSentenceEndAnchor: ReadingAnchor(
              chapterIndex: 0,
              paragraphIndex: 1,
              charOffset: 31,
            ),
          ),
        );
        await tester.pump();

        final p2AfterTick2 = findParagraphRichText('Third untouched paragraph');
        expect(identical(p2Before, p2AfterTick2), isTrue);
      },
    );

    testWidgets(
      'OriginalLayoutPdfPage isolates Image.memory from TTS overlay repaints and keeps default MemoryImage key',
      (tester) async {
        final ttsNotifier = _ControlledTtsNotifier();
        final container = ProviderContainer(
          overrides: [ttsStateProvider.overrideWith(() => ttsNotifier)],
        );
        addTearDown(container.dispose);

        final bmp = BmpEncoder.encodeRgba(
          Uint8List.fromList([255, 255, 255, 255]),
          1,
          1,
        );
        final content = PageContent(
          pageIndex: 0,
          plainText: 'Hello world.',
          words: const [
            WordBounds(word: 'Hello', x0: 10, y0: 10, x1: 50, y1: 24),
            WordBounds(word: 'world.', x0: 55, y0: 10, x1: 100, y1: 24),
          ],
          imageBytes: bmp,
          pageWidth: 612,
          pageHeight: 792,
        );
        final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: ReaderTheme(
              data: theme,
              child: MaterialApp(
                home: Scaffold(
                  body: SizedBox(
                    width: 400,
                    height: 600,
                    child: OriginalLayoutPdfPage(
                      filePath: '/tmp/nonexistent.pdf',
                      pageIndex: 0,
                      content: content,
                      theme: theme,
                      isCbz: false,
                      isPaginated: true,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final imageBefore = tester.widget<Image>(find.byType(Image));
        // Confirm default MemoryImage (no ResizeImage wrapper) so cache eviction key matches
        expect(imageBefore.image, isA<MemoryImage>());
        expect((imageBefore.image as MemoryImage).scale, 1.0);

        // Advance TTS onto this page -> overlay repaints, Image.memory widget stays identical
        ttsNotifier.emit(
          const TtsState(
            playbackState: TtsPlaybackState.playing,
            totalSentences: 1,
            currentSentenceText: 'Hello world.',
          ),
        );
        await tester.pump();

        final imageAfter = tester.widget<Image>(find.byType(Image));
        expect(identical(imageBefore, imageAfter), isTrue);
        expect(
          find.byWidgetPredicate(
            (w) => w is CustomPaint && w.painter is PdfPageOverlayPainter,
          ),
          findsOneWidget,
        );
      },
    );
  });

  group('Part A: BookCard Cover Downsampling & Cache Hygiene', () {
    testWidgets(
      'BookCard decodes file covers with ResizeImage cacheWidth and clears static cache cleanly',
      (tester) async {
        addTearDown(BookCard.clearCoverValidationCache);
        BookCard.clearCoverValidationCache();

        final tempDir = Directory.systemTemp.createTempSync('kawi_card_');
        addTearDown(() {
          if (tempDir.existsSync()) {
            tempDir.deleteSync(recursive: true);
          }
        });
        final coverFile = File('${tempDir.path}/cover.png')
          ..writeAsBytesSync(_k1x1Png);

        final doc = DocumentEntry(
          id: 'doc-card-1',
          title: 'Downsampled Cover Book',
          author: 'Author',
          filePath: '${tempDir.path}/book.pdf',
          coverPath: coverFile.path,
          format: 'pdf',
          pageCount: 10,
          addedAt: DateTime(2026),
          isCompleted: false,
          fileSizeBytes: 1024,
        );

        final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              documentProgressProvider.overrideWith(
                (ref, docId) => Stream.value(null),
              ),
            ],
            child: ReaderTheme(
              data: theme,
              child: MaterialApp(
                home: Scaffold(
                  body: SizedBox(
                    width: 180,
                    height: 360,
                    child: BookCard(document: doc),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump();

        final image = tester.widget<Image>(find.byType(Image));
        expect(image.image, isA<ResizeImage>());
        final resized = image.image as ResizeImage;
        expect(resized.width, isNotNull);
        expect(resized.width!, inInclusiveRange(240, 540));
      },
    );
  });
}
