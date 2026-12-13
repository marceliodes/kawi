import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/reader_theme_data.dart';
import '../../../core/theme/spacing.dart';
import '../../../core/theme/typography.dart';
import '../../../core/utils/url_launcher_helper.dart';
import '../providers/document_content_provider.dart';
import '../providers/reader_settings_provider.dart';
import '../providers/search_provider.dart';
import '../services/document_extractor.dart';
import '../services/pdf_highlight_mapper.dart';
import '../services/pdf_page_raster_cache.dart';
import '../../tts/providers/tts_provider.dart';
import 'pdf_page_overlay_painter.dart';

/// Renders a fixed-layout PDF/XPS/MOBI/CBZ page in authentic Original Layout:
/// fit-to-width rasterized bitmap scaled cleanly to its parent container's
/// current zoom width, geometric TTS + search highlight overlays via
/// [PdfPageOverlayPainter], and clickable internal/external PDF hyperlinks.
class OriginalLayoutPdfPage extends ConsumerStatefulWidget {
  const OriginalLayoutPdfPage({
    super.key,
    required this.filePath,
    required this.pageIndex,
    required this.content,
    required this.theme,
    required this.isCbz,
    required this.isPaginated,
    this.onToggleChrome,
    this.onRequestFocus,
    this.onDoubleTapZoom,
    this.onNavigateToPage,
    this.onOpenExternalUrl,
    this.onProgrammaticScroll,
    this.fallbackChild,
    this.fallbackBuilder,
  });

  final String filePath;
  final int pageIndex;
  final PageContent content;
  final ReaderThemeData theme;
  final bool isCbz;
  final bool isPaginated;
  final VoidCallback? onToggleChrome;
  final VoidCallback? onRequestFocus;
  final VoidCallback? onDoubleTapZoom;
  final ValueChanged<int>? onNavigateToPage;
  final Future<bool> Function(String url)? onOpenExternalUrl;
  final void Function(bool isProgrammatic)? onProgrammaticScroll;
  final Widget? fallbackChild;
  final WidgetBuilder? fallbackBuilder;

  @override
  ConsumerState<OriginalLayoutPdfPage> createState() =>
      _OriginalLayoutPdfPageState();
}

class _OriginalLayoutPdfPageState extends ConsumerState<OriginalLayoutPdfPage> {
  bool _fileExists = true;

  @override
  void initState() {
    super.initState();
    _fileExists = File(widget.filePath).existsSync();
  }

  @override
  void didUpdateWidget(covariant OriginalLayoutPdfPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.filePath != widget.filePath) {
      _fileExists = File(widget.filePath).existsSync();
    }
  }

  bool get _hasFallback =>
      widget.fallbackBuilder != null || widget.fallbackChild != null;

  Widget _buildFallback(BuildContext context) {
    if (widget.fallbackBuilder != null) {
      return widget.fallbackBuilder!(context);
    }
    return widget.fallbackChild!;
  }

  void _handleLinkTap(PdfLink link) {
    widget.onRequestFocus?.call();
    if (!link.isExternal && link.targetPageIndex != null) {
      widget.onNavigateToPage?.call(link.targetPageIndex!);
      return;
    }
    if (link.isExternal && link.uri != null && link.uri!.trim().isNotEmpty) {
      final url = link.uri!.trim();
      if (widget.onOpenExternalUrl != null) {
        widget.onOpenExternalUrl!(url);
      } else {
        UrlLauncherHelper.openExternalUrl(url, context: context);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final content = widget.content;
    final pageWidth =
        (content.pageWidth != null && content.pageWidth! > 0)
            ? content.pageWidth!
            : 612.0;
    final pageHeight =
        (content.pageHeight != null && content.pageHeight! > 0)
            ? content.pageHeight!
            : 792.0;
    final aspectRatio = pageWidth / pageHeight;

    return LayoutBuilder(
      builder: (context, constraints) {
        final availableWidth = constraints.maxWidth.isFinite &&
                constraints.maxWidth > 0
            ? constraints.maxWidth
            : 600.0;
        final dpr = MediaQuery.devicePixelRatioOf(context);
        final targetWidthPx = PdfPageRasterCache.quantizeWidth(
          (availableWidth * dpr).ceil(),
        );

        final preloadedBytes = content.imageBytes;
        final hasPreloaded =
            preloadedBytes != null && preloadedBytes.isNotEmpty;
        if (!hasPreloaded && _hasFallback && !_fileExists) {
          return _buildFallback(context);
        }

        final AsyncValue<Uint8List?> rasterAsync = hasPreloaded
            ? AsyncValue.data(preloadedBytes)
            : ref.watch(
                documentPageRasterProvider((
                  filePath: widget.filePath,
                  pageIndex: widget.pageIndex,
                  targetWidthPx: targetWidthPx,
                )),
              );

        final renderSize = Size(availableWidth, availableWidth / aspectRatio);

        final rasterBytes = rasterAsync.asData?.value;
        if (rasterAsync.hasError ||
            (!rasterAsync.isLoading &&
                (rasterBytes == null || rasterBytes.isEmpty))) {
          if (_hasFallback) {
            return _buildFallback(context);
          }
        }

        return AspectRatio(
          aspectRatio: aspectRatio,
          child: rasterAsync.when(
            loading: () => Center(
              child: Padding(
                padding: const EdgeInsets.all(Spacing.lg),
                child: Text(
                  'Rendering page ${widget.pageIndex + 1}…',
                  style: AppTypography.micro.copyWith(
                    color: widget.theme.textMuted,
                  ),
                ),
              ),
            ),
            error: (_, _) => Center(
              child: Text(
                'Unable to render page ${widget.pageIndex + 1}',
                style: AppTypography.micro.copyWith(
                  color: widget.theme.textMuted,
                ),
              ),
            ),
            data: (rasterBytes) {
              if (rasterBytes == null || rasterBytes.isEmpty) {
                return Center(
                  child: Text(
                    'Empty page ${widget.pageIndex + 1}',
                    style: AppTypography.micro.copyWith(
                      color: widget.theme.textMuted,
                    ),
                  ),
                );
              }

              return Stack(
                fit: StackFit.expand,
                children: [
                  RepaintBoundary(
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () {
                        widget.onRequestFocus?.call();
                        widget.onToggleChrome?.call();
                      },
                      onDoubleTap: widget.onDoubleTapZoom != null
                          ? () {
                              widget.onRequestFocus?.call();
                              widget.onDoubleTapZoom!();
                            }
                          : null,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(2),
                        child: Image.memory(
                          rasterBytes,
                          fit: BoxFit.fill,
                          gaplessPlayback: true,
                        ),
                      ),
                    ),
                  ),
                  if (!widget.isCbz && content.words.isNotEmpty)
                    RepaintBoundary(
                      child: _PdfHighlightOverlay(
                        pageIndex: widget.pageIndex,
                        pageWidth: pageWidth,
                        pageHeight: pageHeight,
                        words: content.words,
                        theme: widget.theme,
                        isPaginated: widget.isPaginated,
                        onProgrammaticScroll: widget.onProgrammaticScroll,
                      ),
                    ),
                  if (!widget.isCbz && content.links.isNotEmpty)
                    for (var i = 0; i < content.links.length; i++)
                      _buildLinkHitTarget(
                        index: i,
                        link: content.links[i],
                        pageWidth: pageWidth,
                        pageHeight: pageHeight,
                        widgetSize: renderSize,
                      ),
                ],
              );
            },
          ),
        );
      },
    );
  }

  Widget _buildLinkHitTarget({
    required int index,
    required PdfLink link,
    required double pageWidth,
    required double pageHeight,
    required Size widgetSize,
  }) {
    final rect = PdfHighlightMapper.scaleLinkToWidget(
      link,
      pageWidth: pageWidth,
      pageHeight: pageHeight,
      widgetSize: widgetSize,
    );
    if (rect == Rect.zero) {
      return const SizedBox.shrink();
    }

    return Positioned(
      left: rect.left,
      top: rect.top,
      width: rect.width,
      height: rect.height,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          key: ValueKey('pdf_link_${widget.pageIndex}_$index'),
          behavior: HitTestBehavior.opaque,
          onTap: () => _handleLinkTap(link),
          child: const SizedBox.expand(),
        ),
      ),
    );
  }
}

class _PdfHighlightOverlay extends ConsumerStatefulWidget {
  const _PdfHighlightOverlay({
    required this.pageIndex,
    required this.pageWidth,
    required this.pageHeight,
    required this.words,
    required this.theme,
    required this.isPaginated,
    this.onProgrammaticScroll,
  });

  final int pageIndex;
  final double pageWidth;
  final double pageHeight;
  final List<WordBounds> words;
  final ReaderThemeData theme;
  final bool isPaginated;
  final void Function(bool isProgrammatic)? onProgrammaticScroll;

  @override
  ConsumerState<_PdfHighlightOverlay> createState() =>
      _PdfHighlightOverlayState();
}

class _PdfHighlightOverlayState extends ConsumerState<_PdfHighlightOverlay> {
  String? _lastScrolledMatchId;

  void _scrollToMatchIfNeeded(String? activeMatchId, double alignFraction) {
    if (widget.isPaginated ||
        activeMatchId == null ||
        activeMatchId == _lastScrolledMatchId) {
      return;
    }
    _lastScrolledMatchId = activeMatchId;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      widget.onProgrammaticScroll?.call(true);
      Scrollable.ensureVisible(
        context,
        alignment: alignFraction.clamp(0.15, 0.5),
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeInOut,
      ).then((_) {
        widget.onProgrammaticScroll?.call(false);
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final searchMatches = ref.watch(
      chapterSearchMatchesProvider(widget.pageIndex),
    );
    final activeSearchMatch = ref.watch(
      activeSearchMatchProvider.select(
        (m) => (m != null && m.chapterIndex == widget.pageIndex) ? m : null,
      ),
    );
    final ttsSentenceText = ref.watch(
      ttsStateProvider.select(
        (s) => (s.isPlaying || s.isPaused) ? s.currentSentenceText.trim() : '',
      ),
    );
    final ttsHighlightStyle = ref.watch(
      readerSettingsProvider.select((s) => s.ttsHighlightStyle),
    );

    final searchRects = PdfHighlightMapper.mapSearchMatchesToPdfRects(
      matches: searchMatches,
      activeMatch: activeSearchMatch,
      words: widget.words,
    );

    final ttsRects = ttsSentenceText.isNotEmpty
        ? PdfHighlightMapper.mapTtsSentenceToPdfRects(
            sentenceText: ttsSentenceText,
            words: widget.words,
          )
        : const <Rect>[];

    if (activeSearchMatch != null && searchRects.activeRects.isNotEmpty) {
      final topFrac = (searchRects.activeRects.first.top / widget.pageHeight)
          .clamp(0.0, 1.0);
      _scrollToMatchIfNeeded(activeSearchMatch.id, 0.35 - (topFrac * 0.1));
    }

    if (searchRects.passiveRects.isEmpty &&
        searchRects.activeRects.isEmpty &&
        ttsRects.isEmpty) {
      return const SizedBox.shrink();
    }

    return IgnorePointer(
      child: CustomPaint(
        painter: PdfPageOverlayPainter(
          pageWidth: widget.pageWidth,
          pageHeight: widget.pageHeight,
          theme: widget.theme,
          passiveSearchRects: searchRects.passiveRects,
          activeSearchRects: searchRects.activeRects,
          ttsRects: ttsRects,
          ttsHighlightStyle: ttsHighlightStyle,
        ),
      ),
    );
  }
}
