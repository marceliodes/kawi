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
/// fit-to-width rasterized bitmap, pinch/double-tap zoom via [InteractiveViewer],
/// geometric TTS + search highlight overlays via [PdfPageOverlayPainter], and
/// clickable internal/external PDF hyperlinks.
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
    this.onNavigateToPage,
    this.onOpenExternalUrl,
    this.onProgrammaticScroll,
    this.fallbackChild,
  });

  final String filePath;
  final int pageIndex;
  final PageContent content;
  final ReaderThemeData theme;
  final bool isCbz;
  final bool isPaginated;
  final VoidCallback? onToggleChrome;
  final VoidCallback? onRequestFocus;
  final ValueChanged<int>? onNavigateToPage;
  final Future<bool> Function(String url)? onOpenExternalUrl;
  final void Function(bool isProgrammatic)? onProgrammaticScroll;
  final Widget? fallbackChild;

  @override
  ConsumerState<OriginalLayoutPdfPage> createState() =>
      _OriginalLayoutPdfPageState();
}

class _OriginalLayoutPdfPageState extends ConsumerState<OriginalLayoutPdfPage> {
  final TransformationController _transformController =
      TransformationController();
  bool _isZoomed = false;
  Offset? _lastDoubleTapLocalPosition;
  String? _lastScrolledMatchId;

  @override
  void dispose() {
    _transformController.dispose();
    super.dispose();
  }

  void _handleDoubleTap(Size viewportSize) {
    if (_isZoomed) {
      _transformController.value = Matrix4.identity();
      setState(() => _isZoomed = false);
      return;
    }

    const zoomScale = 2.0;
    final focal =
        _lastDoubleTapLocalPosition ??
        Offset(viewportSize.width * 0.5, viewportSize.height * 0.5);
    final dx = -(focal.dx * (zoomScale - 1.0))
        .clamp(0.0, viewportSize.width * (zoomScale - 1.0));
    final dy = -(focal.dy * (zoomScale - 1.0))
        .clamp(0.0, viewportSize.height * (zoomScale - 1.0));

    _transformController.value = Matrix4.identity()
      ..translateByDouble(dx, dy, 0.0, 1.0)
      ..scaleByDouble(zoomScale, zoomScale, 1.0, 1.0);
    setState(() => _isZoomed = true);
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

    final searchMatches = widget.isCbz
        ? const <Never>[]
        : ref.watch(chapterSearchMatchesProvider(widget.pageIndex));
    final activeSearchMatch = widget.isCbz
        ? null
        : ref.watch(
            activeSearchMatchProvider.select(
              (m) => (m != null && m.chapterIndex == widget.pageIndex)
                  ? m
                  : null,
            ),
          );
    final ttsSentenceText = widget.isCbz
        ? ''
        : ref.watch(
            ttsStateProvider.select(
              (s) => (s.isPlaying || s.isPaused)
                  ? s.currentSentenceText.trim()
                  : '',
            ),
          );
    final ttsHighlightStyle = ref.watch(
      readerSettingsProvider.select((s) => s.ttsHighlightStyle),
    );

    final searchRects = (!widget.isCbz && content.words.isNotEmpty)
        ? PdfHighlightMapper.mapSearchMatchesToPdfRects(
            matches: searchMatches,
            activeMatch: activeSearchMatch,
            words: content.words,
          )
        : (passiveRects: const <Rect>[], activeRects: const <Rect>[]);

    final ttsRects =
        (!widget.isCbz &&
            ttsSentenceText.isNotEmpty &&
            content.words.isNotEmpty)
        ? PdfHighlightMapper.mapTtsSentenceToPdfRects(
            sentenceText: ttsSentenceText,
            words: content.words,
          )
        : const <Rect>[];

    if (activeSearchMatch != null && searchRects.activeRects.isNotEmpty) {
      final topFrac = (searchRects.activeRects.first.top / pageHeight)
          .clamp(0.0, 1.0);
      _scrollToMatchIfNeeded(activeSearchMatch.id, 0.35 - (topFrac * 0.1));
    }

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
        if (!hasPreloaded &&
            widget.fallbackChild != null &&
            !File(widget.filePath).existsSync()) {
          return widget.fallbackChild!;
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
          if (widget.fallbackChild != null) {
            return widget.fallbackChild!;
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

              return InteractiveViewer(
                transformationController: _transformController,
                minScale: 1.0,
                maxScale: 4.0,
                panEnabled: _isZoomed,
                onInteractionEnd: (_) {
                  final scale = _transformController.value.getMaxScaleOnAxis();
                  final zoomed = scale > 1.02;
                  if (zoomed != _isZoomed) {
                    setState(() => _isZoomed = zoomed);
                  }
                },
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () {
                        widget.onRequestFocus?.call();
                        widget.onToggleChrome?.call();
                      },
                      onDoubleTapDown: (details) {
                        _lastDoubleTapLocalPosition = details.localPosition;
                      },
                      onDoubleTap: () => _handleDoubleTap(renderSize),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(2),
                        child: Image.memory(
                          rasterBytes,
                          fit: BoxFit.fill,
                          gaplessPlayback: true,
                        ),
                      ),
                    ),
                    if (!widget.isCbz &&
                        (searchRects.passiveRects.isNotEmpty ||
                            searchRects.activeRects.isNotEmpty ||
                            ttsRects.isNotEmpty))
                      IgnorePointer(
                        child: CustomPaint(
                          painter: PdfPageOverlayPainter(
                            pageWidth: pageWidth,
                            pageHeight: pageHeight,
                            theme: widget.theme,
                            passiveSearchRects: searchRects.passiveRects,
                            activeSearchRects: searchRects.activeRects,
                            ttsRects: ttsRects,
                            ttsHighlightStyle: ttsHighlightStyle,
                          ),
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
                ),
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
