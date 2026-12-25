import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/accessibility_palette.dart';
import '../../../core/theme/reader_theme_data.dart';
import '../../../core/theme/spacing.dart';
import '../../../core/theme/typography.dart';
import '../../../core/utils/logger.dart';
import '../../../core/utils/url_launcher_helper.dart';
import '../models/highlight.dart';
import '../providers/document_content_provider.dart';
import '../providers/highlights_provider.dart';
import '../providers/reader_settings_provider.dart';
import '../providers/search_provider.dart';
import '../services/document_extractor.dart';
import '../services/mupdf_document_service.dart';
import '../services/pdf_highlight_mapper.dart';
import '../services/pdf_page_raster_cache.dart';
import '../services/pdf_page_word_cache.dart';
import '../../tts/providers/tts_provider.dart';
import 'highlight_note_dialog.dart';
import 'pdf_page_overlay_painter.dart';
import 'reader_selection_toolbar.dart';

/// Handle registered with [ReaderCanvasState] so cross-page selection clearing,
/// zoom/scroll toolbar dismissal, and gesture locks stay coordinated.
class PdfSelectionControllerHandle {
  PdfSelectionControllerHandle({
    required this.clearSelection,
    required this.dismissToolbar,
    required this.hasActiveSelection,
  });

  final VoidCallback clearSelection;
  final VoidCallback dismissToolbar;
  final bool Function() hasActiveSelection;
}

/// Renders a fixed-layout PDF/XPS/MOBI/CBZ page in authentic Original Layout:
/// fit-to-width rasterized bitmap scaled cleanly to its parent container's
/// current zoom width, geometric saved-highlight + TTS + search + active
/// selection overlays via [PdfPageOverlayPainter], draggable selection handles,
/// and clickable internal/external PDF hyperlinks.
class OriginalLayoutPdfPage extends ConsumerStatefulWidget {
  const OriginalLayoutPdfPage({
    super.key,
    this.documentId,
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
    this.onPlayFromHere,
    this.onSelectionGestureChanged,
    this.onRegisterSelectionHandle,
    this.onUnregisterSelectionHandle,
    this.onSelectionOwnerActivated,
    this.hasAnyActiveSelection,
    this.onClearAllSelections,
    this.isMultiTouchActive,
    this.fallbackChild,
    this.fallbackBuilder,
  });

  final String? documentId;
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
  final PlayFromHereCallback? onPlayFromHere;
  final ValueChanged<bool>? onSelectionGestureChanged;
  final ValueChanged<PdfSelectionControllerHandle>? onRegisterSelectionHandle;
  final ValueChanged<PdfSelectionControllerHandle>? onUnregisterSelectionHandle;
  final ValueChanged<PdfSelectionControllerHandle>? onSelectionOwnerActivated;
  final bool Function()? hasAnyActiveSelection;
  final VoidCallback? onClearAllSelections;
  final bool Function()? isMultiTouchActive;
  final Widget? fallbackChild;
  final WidgetBuilder? fallbackBuilder;

  @override
  ConsumerState<OriginalLayoutPdfPage> createState() =>
      _OriginalLayoutPdfPageState();
}

class _OriginalLayoutPdfPageState extends ConsumerState<OriginalLayoutPdfPage> {
  bool _fileExists = true;
  final ValueNotifier<bool> _hasActiveSelectionNotifier = ValueNotifier<bool>(
    false,
  );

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

  @override
  void dispose() {
    _hasActiveSelectionNotifier.dispose();
    super.dispose();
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

              final Widget rasterImage = ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: Image.memory(
                  rasterBytes,
                  fit: BoxFit.fill,
                  gaplessPlayback: true,
                ),
              );

              return Stack(
                fit: StackFit.expand,
                children: [
                  // Layer 1: Paint-isolated PDF raster bitmap (never rebuilds
                  // or repaints on selection, highlight, TTS, or search updates).
                  RepaintBoundary(
                    child: widget.isCbz
                        ? GestureDetector(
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
                            child: rasterImage,
                          )
                        : rasterImage,
                  ),
                  // Layer 2: Paint-isolated interactive highlight, selection,
                  // TTS, and search overlay.
                  if (!widget.isCbz)
                    RepaintBoundary(
                      child: _PdfHighlightOverlay(
                        documentId: widget.documentId,
                        filePath: widget.filePath,
                        pageIndex: widget.pageIndex,
                        pageWidth: pageWidth,
                        pageHeight: pageHeight,
                        renderSize: renderSize,
                        initialWords: content.words,
                        theme: widget.theme,
                        isPaginated: widget.isPaginated,
                        onProgrammaticScroll: widget.onProgrammaticScroll,
                        onToggleChrome: widget.onToggleChrome,
                        onRequestFocus: widget.onRequestFocus,
                        onDoubleTapZoom: widget.onDoubleTapZoom,
                        onPlayFromHere: widget.onPlayFromHere,
                        onSelectionGestureChanged:
                            widget.onSelectionGestureChanged,
                        onRegisterSelectionHandle:
                            widget.onRegisterSelectionHandle,
                        onUnregisterSelectionHandle:
                            widget.onUnregisterSelectionHandle,
                        onSelectionOwnerActivated:
                            widget.onSelectionOwnerActivated,
                        hasAnyActiveSelection: widget.hasAnyActiveSelection,
                        onClearAllSelections: widget.onClearAllSelections,
                        isMultiTouchActive: widget.isMultiTouchActive,
                        hasActiveSelectionNotifier: _hasActiveSelectionNotifier,
                      ),
                    ),
                  // Layer 3: Clickable PDF hyperlinks (yield to active selection).
                  if (!widget.isCbz && content.links.isNotEmpty)
                    ValueListenableBuilder<bool>(
                      valueListenable: _hasActiveSelectionNotifier,
                      builder: (context, hasSelection, child) {
                        return IgnorePointer(
                          ignoring: hasSelection,
                          child: child,
                        );
                      },
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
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
    this.documentId,
    required this.filePath,
    required this.pageIndex,
    required this.pageWidth,
    required this.pageHeight,
    required this.renderSize,
    required this.initialWords,
    required this.theme,
    required this.isPaginated,
    this.onProgrammaticScroll,
    this.onToggleChrome,
    this.onRequestFocus,
    this.onDoubleTapZoom,
    this.onPlayFromHere,
    this.onSelectionGestureChanged,
    this.onRegisterSelectionHandle,
    this.onUnregisterSelectionHandle,
    this.onSelectionOwnerActivated,
    this.hasAnyActiveSelection,
    this.onClearAllSelections,
    this.isMultiTouchActive,
    this.hasActiveSelectionNotifier,
  });

  final String? documentId;
  final String filePath;
  final int pageIndex;
  final double pageWidth;
  final double pageHeight;
  final Size renderSize;
  final List<WordBounds> initialWords;
  final ReaderThemeData theme;
  final bool isPaginated;
  final void Function(bool isProgrammatic)? onProgrammaticScroll;
  final VoidCallback? onToggleChrome;
  final VoidCallback? onRequestFocus;
  final VoidCallback? onDoubleTapZoom;
  final PlayFromHereCallback? onPlayFromHere;
  final ValueChanged<bool>? onSelectionGestureChanged;
  final ValueChanged<PdfSelectionControllerHandle>? onRegisterSelectionHandle;
  final ValueChanged<PdfSelectionControllerHandle>? onUnregisterSelectionHandle;
  final ValueChanged<PdfSelectionControllerHandle>? onSelectionOwnerActivated;
  final bool Function()? hasAnyActiveSelection;
  final VoidCallback? onClearAllSelections;
  final bool Function()? isMultiTouchActive;
  final ValueNotifier<bool>? hasActiveSelectionNotifier;

  @override
  ConsumerState<_PdfHighlightOverlay> createState() =>
      _PdfHighlightOverlayState();
}

class _PdfHighlightOverlayState extends ConsumerState<_PdfHighlightOverlay> {
  static const double _kHandleHitSize = 44.0;
  static const double _kHandleKnobSize = 14.0;
  static const double _kHandleDragVerticalOffset = 14.0;

  String? _lastScrolledMatchId;

  List<WordBounds> _words = const [];
  List<NormalizedPdfWord> _normalizedWords = const [];
  bool _isLoadingWords = false;
  bool _hasAttemptedWordLoad = false;

  int? _anchorWordIndex;
  int? _extentWordIndex;
  int? _dragFixedWordIndex;
  Offset? _latestLongPressLocal;
  bool _isLongPressActive = false;
  bool _holdsSelectionGestureLock = false;
  int _longPressGeneration = 0;

  MouseCursor _mouseCursor = SystemMouseCursors.basic;
  int? _desktopPointerId;
  Offset? _desktopMouseDownLocal;
  bool _isDesktopDragSelecting = false;
  bool _suppressNextTapUp = false;
  DateTime? _lastDesktopDownTime;
  Offset? _lastDesktopDownLocal;
  DateTime? _suppressDoubleTapZoomUntil;

  OverlayEntry? _toolbarOverlayEntry;
  ScrollPosition? _observedScrollPosition;
  late final PdfSelectionControllerHandle _selectionHandle;

  bool get _hasActiveSelection =>
      _anchorWordIndex != null &&
      _extentWordIndex != null &&
      _normalizedWords.isNotEmpty;

  @override
  void initState() {
    super.initState();
    _selectionHandle = PdfSelectionControllerHandle(
      clearSelection: clearSelection,
      dismissToolbar: _removeToolbarOverlay,
      hasActiveSelection: () => _hasActiveSelection,
    );
    _seedWordsFromInitialOrCache();
    widget.onRegisterSelectionHandle?.call(_selectionHandle);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextPos = Scrollable.maybeOf(context)?.position;
    if (nextPos != _observedScrollPosition) {
      _observedScrollPosition?.isScrollingNotifier.removeListener(
        _onAncestorScrollStateChanged,
      );
      _observedScrollPosition = nextPos;
      _observedScrollPosition?.isScrollingNotifier.addListener(
        _onAncestorScrollStateChanged,
      );
    }
  }

  @override
  void didUpdateWidget(covariant _PdfHighlightOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.filePath != widget.filePath ||
        oldWidget.pageIndex != widget.pageIndex) {
      clearSelection();
      _hasAttemptedWordLoad = false;
      _isLoadingWords = false;
      _words = const [];
      _normalizedWords = const [];
      _seedWordsFromInitialOrCache();
    } else if (oldWidget.initialWords != widget.initialWords &&
        widget.initialWords.isNotEmpty) {
      _seedWordsFromInitialOrCache();
    } else if ((oldWidget.renderSize.width - widget.renderSize.width).abs() >
            0.5 ||
        (oldWidget.renderSize.height - widget.renderSize.height).abs() > 0.5) {
      // Zoom or viewport resize changed geometry -> remove stale toolbar
      // overlay immediately so it is never left orphaned at old coordinates.
      _removeToolbarOverlay();
    }
  }

  @override
  void deactivate() {
    _removeToolbarOverlay();
    _releaseSelectionGestureLock();
    super.deactivate();
  }

  @override
  void dispose() {
    _longPressGeneration++;
    _removeToolbarOverlay();
    _releaseSelectionGestureLock();
    _observedScrollPosition?.isScrollingNotifier.removeListener(
      _onAncestorScrollStateChanged,
    );
    _observedScrollPosition = null;
    widget.onUnregisterSelectionHandle?.call(_selectionHandle);
    super.dispose();
  }

  void _onAncestorScrollStateChanged() {
    if (_observedScrollPosition?.isScrollingNotifier.value == true) {
      _removeToolbarOverlay();
    }
  }

  void _seedWordsFromInitialOrCache() {
    if (widget.initialWords.isNotEmpty) {
      _words = widget.initialWords;
      _normalizedWords = PdfHighlightMapper.normalizeWords(
        widget.initialWords,
        pageWidth: widget.pageWidth,
        pageHeight: widget.pageHeight,
      );
      _hasAttemptedWordLoad = true;
      return;
    }

    final cached = PdfPageWordCache.instance.get(
      widget.filePath,
      widget.pageIndex,
    );
    if (cached != null) {
      _words = cached.words;
      _normalizedWords = cached.normalizedWords;
      _hasAttemptedWordLoad = true;
    }
  }

  Future<List<NormalizedPdfWord>> _ensureWordsLoaded() async {
    if (_normalizedWords.isNotEmpty) {
      return _normalizedWords;
    }
    _seedWordsFromInitialOrCache();
    if (_normalizedWords.isNotEmpty) {
      return _normalizedWords;
    }
    if (_isLoadingWords) {
      final layout = await MuPdfDocumentService.instance.extractPageWords(
        widget.filePath,
        widget.pageIndex,
      );
      if (mounted && _normalizedWords.isEmpty && layout.words.isNotEmpty) {
        setState(() {
          _words = layout.words;
          _normalizedWords = layout.normalizedWords;
          _hasAttemptedWordLoad = true;
        });
      }
      return layout.normalizedWords;
    }

    _isLoadingWords = true;
    try {
      final layout = await MuPdfDocumentService.instance.extractPageWords(
        widget.filePath,
        widget.pageIndex,
      );
      if (!mounted) return const [];
      setState(() {
        _words = layout.words;
        _normalizedWords = layout.normalizedWords;
        _hasAttemptedWordLoad = true;
      });
      return layout.normalizedWords;
    } catch (e, st) {
      AppLogger.w(
        'Failed to extract PDF words for page ${widget.pageIndex}: $e',
        e,
        st,
      );
      return const [];
    } finally {
      _isLoadingWords = false;
    }
  }

  void _acquireSelectionGestureLock() {
    if (_holdsSelectionGestureLock) return;
    _holdsSelectionGestureLock = true;
    widget.onSelectionGestureChanged?.call(true);
  }

  void _releaseSelectionGestureLock() {
    if (!_holdsSelectionGestureLock) return;
    _holdsSelectionGestureLock = false;
    widget.onSelectionGestureChanged?.call(false);
  }

  void _removeToolbarOverlay() {
    final entry = _toolbarOverlayEntry;
    if (entry != null) {
      _toolbarOverlayEntry = null;
      try {
        entry.remove();
      } catch (_) {}
    }
  }

  void clearSelection() {
    _longPressGeneration++;
    _isLongPressActive = false;
    _latestLongPressLocal = null;
    _dragFixedWordIndex = null;
    _desktopPointerId = null;
    _desktopMouseDownLocal = null;
    _isDesktopDragSelecting = false;
    _suppressNextTapUp = false;
    _removeToolbarOverlay();
    _releaseSelectionGestureLock();
    if (_anchorWordIndex != null || _extentWordIndex != null) {
      widget.hasActiveSelectionNotifier?.value = false;
      if (mounted) {
        setState(() {
          _anchorWordIndex = null;
          _extentWordIndex = null;
        });
      } else {
        _anchorWordIndex = null;
        _extentWordIndex = null;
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

  ({
    int startWordIndex,
    int endWordIndex,
    List<Rect> normalizedRects,
    String selectedText,
  })?
  _currentSelectionData() {
    if (!_hasActiveSelection) return null;
    final data = PdfHighlightMapper.buildWordRangeSelection(
      anchorWordIndex: _anchorWordIndex!,
      extentWordIndex: _extentWordIndex!,
      words: _normalizedWords,
    );
    if (data.normalizedRects.isEmpty || data.selectedText.trim().isEmpty) {
      return null;
    }
    return data;
  }

  void _showToolbarOverlay() {
    _removeToolbarOverlay();
    if (!mounted) return;
    final selection = _currentSelectionData();
    if (selection == null) return;

    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return;

    final firstWidgetRect = PdfHighlightMapper.scaleNormalizedRectToWidget(
      selection.normalizedRects.first,
      widgetSize: box.size,
    );
    final lastWidgetRect = PdfHighlightMapper.scaleNormalizedRectToWidget(
      selection.normalizedRects.last,
      widgetSize: box.size,
    );
    if (firstWidgetRect == Rect.zero || lastWidgetRect == Rect.zero) return;

    final globalTopCenter = box.localToGlobal(
      Offset(
        (firstWidgetRect.left + firstWidgetRect.right) * 0.5,
        firstWidgetRect.top,
      ),
    );
    final globalBottomCenter = box.localToGlobal(
      Offset(
        (lastWidgetRect.left + lastWidgetRect.right) * 0.5,
        lastWidgetRect.bottom + 28.0,
      ),
    );

    final startAnchor = ReadingAnchor(
      chapterIndex: widget.pageIndex,
      paragraphIndex: 0,
      charOffset: selection.startWordIndex,
    );
    final endAnchor = ReadingAnchor(
      chapterIndex: widget.pageIndex,
      paragraphIndex: 0,
      charOffset: selection.endWordIndex,
    );

    final docId = widget.documentId;
    final pageHighlights = (docId != null && docId.isNotEmpty)
        ? ref.read(
            chapterHighlightsProvider((
              documentId: docId,
              chapterIndex: widget.pageIndex,
            )),
          )
        : const <Highlight>[];

    final existingHighlight = pageHighlights
        .where(
          (h) =>
              h.startAnchor.chapterIndex == widget.pageIndex &&
              h.startAnchor.charOffset == selection.startWordIndex &&
              h.endAnchor.charOffset == selection.endWordIndex,
        )
        .firstOrNull;

    final colorblindSafe = ref.read(
      readerSettingsProvider.select((s) => s.colorblindSafePalette),
    );
    final entry = OverlayEntry(
      builder: (overlayContext) {
        return ReaderSelectionToolbar(
          anchors: TextSelectionToolbarAnchors(
            primaryAnchor: globalTopCenter,
            secondaryAnchor: globalBottomCenter,
          ),
          selectedText: selection.selectedText,
          startAnchor: startAnchor,
          endAnchor: endAnchor,
          existingHighlight: existingHighlight,
          colorblindSafe: colorblindSafe,
          onColorSelected: (colorHex) async {
            if (docId != null && docId.isNotEmpty) {
              if (existingHighlight != null) {
                await ref
                    .read(highlightsControllerProvider)
                    .updateColor(existingHighlight.id, colorHex);
              } else {
                await ref
                    .read(highlightsControllerProvider)
                    .createHighlight(
                      documentId: docId,
                      startAnchor: startAnchor,
                      endAnchor: endAnchor,
                      highlightedText: selection.selectedText,
                      colorHex: colorHex,
                      normalizedRects: selection.normalizedRects,
                    );
              }
            }
            clearSelection();
          },
          onAddOrEditNote: () {
            final capturedText = selection.selectedText;
            final capturedRects = selection.normalizedRects;
            clearSelection();
            if (!mounted) return;
            HighlightNoteDialog.show(
              context,
              selectedText: capturedText,
              initialColorHex: existingHighlight?.colorHex ?? '#FFD54F',
              initialNote: existingHighlight?.note,
              colorblindSafe: colorblindSafe,
              onSave: (colorHex, note) async {
                if (docId == null || docId.isEmpty) return;
                if (existingHighlight != null) {
                  await ref
                      .read(highlightsControllerProvider)
                      .updateNote(
                        existingHighlight.id,
                        note.isNotEmpty ? note : null,
                      );
                  await ref
                      .read(highlightsControllerProvider)
                      .updateColor(existingHighlight.id, colorHex);
                } else {
                  await ref
                      .read(highlightsControllerProvider)
                      .createHighlight(
                        documentId: docId,
                        startAnchor: startAnchor,
                        endAnchor: endAnchor,
                        highlightedText: capturedText,
                        colorHex: colorHex,
                        note: note.isNotEmpty ? note : null,
                        normalizedRects: capturedRects,
                      );
                }
              },
              onDelete: existingHighlight != null
                  ? () async {
                      if (docId != null && docId.isNotEmpty) {
                        await ref
                            .read(highlightsControllerProvider)
                            .deleteHighlight(existingHighlight.id);
                      }
                    }
                  : null,
            );
          },
          onClose: clearSelection,
          onPlayFromHere: widget.onPlayFromHere != null
              ? (text, {startAnchor}) {
                  clearSelection();
                  widget.onPlayFromHere!(text, startAnchor: startAnchor);
                }
              : null,
          onDeleteHighlight: existingHighlight != null
              ? () async {
                  if (docId != null && docId.isNotEmpty) {
                    await ref
                        .read(highlightsControllerProvider)
                        .deleteHighlight(existingHighlight.id);
                  }
                  clearSelection();
                }
              : null,
        );
      },
    );

    _toolbarOverlayEntry = entry;
    overlay.insert(entry);
  }

  Future<void> _handleLongPressStart(LongPressStartDetails details) async {
    if (widget.isMultiTouchActive?.call() == true) {
      return;
    }
    final generation = ++_longPressGeneration;
    _isLongPressActive = true;
    _latestLongPressLocal = details.localPosition;
    _removeToolbarOverlay();

    final box = context.findRenderObject() as RenderBox?;
    final size = (box != null && box.hasSize) ? box.size : widget.renderSize;

    final words = await _ensureWordsLoaded();
    if (!mounted || generation != _longPressGeneration) return;
    if (widget.isMultiTouchActive?.call() == true) {
      _isLongPressActive = false;
      return;
    }

    final normPoint = PdfHighlightMapper.screenToNormalizedPagePoint(
      details.localPosition,
      widgetSize: size,
      clampToBounds: false,
    );
    if (normPoint == null) {
      _isLongPressActive = false;
      return;
    }

    final hitIdx = PdfHighlightMapper.hitTestWordAtNormalizedPoint(
      normPoint,
      words: words,
      widgetSize: size,
    );
    if (hitIdx == null) {
      _isLongPressActive = false;
      return;
    }

    widget.onRequestFocus?.call();
    widget.onSelectionOwnerActivated?.call(_selectionHandle);
    _acquireSelectionGestureLock();
    unawaited(HapticFeedback.selectionClick());

    var extentIdx = hitIdx;
    final latestLocal = _latestLongPressLocal;
    if (latestLocal != null && latestLocal != details.localPosition) {
      final dragNorm = PdfHighlightMapper.screenToNormalizedPagePoint(
        latestLocal,
        widgetSize: size,
      );
      if (dragNorm != null) {
        extentIdx =
            PdfHighlightMapper.resolveNearestWordIndexForDrag(
              dragNorm,
              words: words,
            ) ??
            hitIdx;
      }
    }

    widget.hasActiveSelectionNotifier?.value = true;
    setState(() {
      _anchorWordIndex = hitIdx;
      _extentWordIndex = extentIdx;
    });

    // If the finger already lifted while words were extracting off-isolate,
    // immediately release the gesture lock and present the toolbar.
    if (!_isLongPressActive) {
      _releaseSelectionGestureLock();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _hasActiveSelection && !_isLongPressActive) {
          _showToolbarOverlay();
        }
      });
    }
  }

  void _handleLongPressMoveUpdate(LongPressMoveUpdateDetails details) {
    _latestLongPressLocal = details.localPosition;
    if (_anchorWordIndex == null || _normalizedWords.isEmpty) return;

    final box = context.findRenderObject() as RenderBox?;
    final size = (box != null && box.hasSize) ? box.size : widget.renderSize;
    final normPoint = PdfHighlightMapper.screenToNormalizedPagePoint(
      details.localPosition,
      widgetSize: size,
    );
    if (normPoint == null) return;

    final nextExtent = PdfHighlightMapper.resolveNearestWordIndexForDrag(
      normPoint,
      words: _normalizedWords,
    );
    if (nextExtent != null && nextExtent != _extentWordIndex) {
      setState(() {
        _extentWordIndex = nextExtent;
      });
    }
  }

  void _handleLongPressEnd(LongPressEndDetails details) {
    _isLongPressActive = false;
    _releaseSelectionGestureLock();
    if (_hasActiveSelection) {
      _showToolbarOverlay();
    }
  }

  void _handleLongPressCancel() {
    _isLongPressActive = false;
    _releaseSelectionGestureLock();
  }

  static bool _isDesktopPointer(PointerDeviceKind kind) =>
      kind == PointerDeviceKind.mouse || kind == PointerDeviceKind.trackpad;

  void _handleMouseHover(
    PointerHoverEvent event,
    List<Highlight> pageHighlights,
  ) {
    if (_words.isEmpty && !_isLoadingWords && !_hasAttemptedWordLoad) {
      unawaited(_ensureWordsLoaded());
    }

    final box = context.findRenderObject() as RenderBox?;
    final size = (box != null && box.hasSize) ? box.size : widget.renderSize;
    final normPoint = PdfHighlightMapper.screenToNormalizedPagePoint(
      event.localPosition,
      widgetSize: size,
      clampToBounds: false,
    );

    MouseCursor nextCursor = SystemMouseCursors.basic;
    if (normPoint != null) {
      if (_normalizedWords.isNotEmpty &&
          PdfHighlightMapper.hitTestWordAtNormalizedPoint(
                normPoint,
                words: _normalizedWords,
                widgetSize: size,
                touchSlopPx: 4.0,
              ) !=
              null) {
        nextCursor = SystemMouseCursors.text;
      } else if (pageHighlights.isNotEmpty &&
          PdfHighlightMapper.hitTestSavedHighlight(
                normPoint,
                highlights: pageHighlights,
              ) !=
              null) {
        nextCursor = SystemMouseCursors.click;
      }
    }

    if (nextCursor != _mouseCursor && mounted) {
      setState(() {
        _mouseCursor = nextCursor;
      });
    }
  }

  void _handleMouseExit(PointerExitEvent event) {
    if (_mouseCursor != SystemMouseCursors.basic && mounted) {
      setState(() {
        _mouseCursor = SystemMouseCursors.basic;
      });
    }
  }

  void _handleDesktopPointerDown(PointerDownEvent event) {
    if (!_isDesktopPointer(event.kind) ||
        (event.buttons & kPrimaryMouseButton) == 0) {
      return;
    }

    _suppressNextTapUp = false;
    if (_words.isEmpty && !_isLoadingWords && !_hasAttemptedWordLoad) {
      unawaited(_ensureWordsLoaded());
    }

    final now = clock.now();
    final isDoubleClick =
        _lastDesktopDownTime != null &&
        _lastDesktopDownLocal != null &&
        now.difference(_lastDesktopDownTime!) <= kDoubleTapTimeout &&
        (event.localPosition - _lastDesktopDownLocal!).distance <= 12.0;
    _lastDesktopDownTime = now;
    _lastDesktopDownLocal = event.localPosition;

    _desktopPointerId = event.pointer;
    _desktopMouseDownLocal = event.localPosition;
    _isDesktopDragSelecting = false;

    if (isDoubleClick && _normalizedWords.isNotEmpty) {
      final box = context.findRenderObject() as RenderBox?;
      final size = (box != null && box.hasSize) ? box.size : widget.renderSize;
      final normPoint = PdfHighlightMapper.screenToNormalizedPagePoint(
        event.localPosition,
        widgetSize: size,
        clampToBounds: false,
      );
      if (normPoint != null) {
        final hitIdx = PdfHighlightMapper.hitTestWordAtNormalizedPoint(
          normPoint,
          words: _normalizedWords,
          widgetSize: size,
          touchSlopPx: 8.0,
        );
        if (hitIdx != null) {
          _suppressNextTapUp = true;
          _suppressDoubleTapZoomUntil = now.add(
            const Duration(milliseconds: 500),
          );
          _removeToolbarOverlay();
          widget.onRequestFocus?.call();
          widget.onSelectionOwnerActivated?.call(_selectionHandle);
          widget.hasActiveSelectionNotifier?.value = true;
          setState(() {
            _anchorWordIndex = hitIdx;
            _extentWordIndex = hitIdx;
          });
        }
      }
    }
  }

  void _handleDesktopPointerMove(PointerMoveEvent event) {
    if (!_isDesktopPointer(event.kind) ||
        event.pointer != _desktopPointerId ||
        (event.buttons & kPrimaryMouseButton) == 0) {
      return;
    }
    final downLocal = _desktopMouseDownLocal;
    if (downLocal == null || _normalizedWords.isEmpty) return;

    final box = context.findRenderObject() as RenderBox?;
    final size = (box != null && box.hasSize) ? box.size : widget.renderSize;

    if (!_isDesktopDragSelecting) {
      if ((event.localPosition - downLocal).distance < 4.0) return;

      final downNorm = PdfHighlightMapper.screenToNormalizedPagePoint(
        downLocal,
        widgetSize: size,
        clampToBounds: false,
      );
      int? anchorIdx = downNorm != null
          ? PdfHighlightMapper.hitTestWordAtNormalizedPoint(
              downNorm,
              words: _normalizedWords,
              widgetSize: size,
              touchSlopPx: 14.0,
            )
          : null;

      if (anchorIdx == null) {
        final moveNorm = PdfHighlightMapper.screenToNormalizedPagePoint(
          event.localPosition,
          widgetSize: size,
          clampToBounds: false,
        );
        if (moveNorm != null) {
          anchorIdx = PdfHighlightMapper.hitTestWordAtNormalizedPoint(
            moveNorm,
            words: _normalizedWords,
            widgetSize: size,
            touchSlopPx: 14.0,
          );
        }
      }
      if (anchorIdx == null) return;

      _isDesktopDragSelecting = true;
      _suppressNextTapUp = true;
      _removeToolbarOverlay();
      _acquireSelectionGestureLock();
      widget.onRequestFocus?.call();
      widget.onSelectionOwnerActivated?.call(_selectionHandle);
      widget.hasActiveSelectionNotifier?.value = true;
      _anchorWordIndex = anchorIdx;
      _extentWordIndex = anchorIdx;
    }

    final normPoint = PdfHighlightMapper.screenToNormalizedPagePoint(
      event.localPosition,
      widgetSize: size,
    );
    if (normPoint == null) return;

    final nextExtent = PdfHighlightMapper.resolveNearestWordIndexForDrag(
      normPoint,
      words: _normalizedWords,
    );
    if (nextExtent != null && nextExtent != _extentWordIndex) {
      setState(() {
        _extentWordIndex = nextExtent;
      });
    }
  }

  void _handleDesktopPointerEnd(PointerEvent event) {
    if (event.pointer != _desktopPointerId) return;
    _desktopPointerId = null;
    _desktopMouseDownLocal = null;
    final wasDragging = _isDesktopDragSelecting;
    _isDesktopDragSelecting = false;
    _releaseSelectionGestureLock();
    if ((wasDragging || _suppressNextTapUp) && _hasActiveSelection) {
      _showToolbarOverlay();
    }
  }

  void _handleTapUp(
    TapUpDetails details,
    List<Highlight> pageHighlights,
  ) {
    if (_suppressNextTapUp) {
      _suppressNextTapUp = false;
      return;
    }
    final hadAnySelection =
        _hasActiveSelection || (widget.hasAnyActiveSelection?.call() == true);
    if (hadAnySelection) {
      if (widget.onClearAllSelections != null) {
        widget.onClearAllSelections!();
      } else {
        clearSelection();
      }
      widget.onRequestFocus?.call();
      return;
    }

    final box = context.findRenderObject() as RenderBox?;
    final size = (box != null && box.hasSize) ? box.size : widget.renderSize;
    final normPoint = PdfHighlightMapper.screenToNormalizedPagePoint(
      details.localPosition,
      widgetSize: size,
      clampToBounds: false,
    );

    if (normPoint != null && pageHighlights.isNotEmpty) {
      final hitHighlight = PdfHighlightMapper.hitTestSavedHighlight(
        normPoint,
        highlights: pageHighlights,
      );
      if (hitHighlight != null) {
        widget.onRequestFocus?.call();
        final docId = widget.documentId;
        final colorblindSafe = ref.read(
          readerSettingsProvider.select((s) => s.colorblindSafePalette),
        );
        HighlightNoteDialog.show(
          context,
          selectedText: hitHighlight.highlightedText,
          initialColorHex: hitHighlight.colorHex,
          initialNote: hitHighlight.note,
          colorblindSafe: colorblindSafe,
          onSave: (colorHex, note) async {
            if (docId != null && docId.isNotEmpty) {
              await ref
                  .read(highlightsControllerProvider)
                  .updateNote(hitHighlight.id, note.isNotEmpty ? note : null);
              await ref
                  .read(highlightsControllerProvider)
                  .updateColor(hitHighlight.id, colorHex);
            }
          },
          onDelete: () async {
            if (docId != null && docId.isNotEmpty) {
              await ref
                  .read(highlightsControllerProvider)
                  .deleteHighlight(hitHighlight.id);
            }
          },
        );
        return;
      }
    }

    widget.onRequestFocus?.call();
    widget.onToggleChrome?.call();
  }

  void _handleDragHandleStart({required bool isStartHandle}) {
    if (!_hasActiveSelection) return;
    _removeToolbarOverlay();
    _acquireSelectionGestureLock();
    final currentStart = math.min(_anchorWordIndex!, _extentWordIndex!);
    final currentEnd = math.max(_anchorWordIndex!, _extentWordIndex!);
    _dragFixedWordIndex = isStartHandle ? currentEnd : currentStart;
  }

  void _handleDragHandleMove(Offset globalPosition) {
    if (_dragFixedWordIndex == null || _normalizedWords.isEmpty) return;
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;

    final localInPage = box
        .globalToLocal(globalPosition)
        .translate(0.0, -_kHandleDragVerticalOffset);
    final normPoint = PdfHighlightMapper.screenToNormalizedPagePoint(
      localInPage,
      widgetSize: box.size,
    );
    if (normPoint == null) return;

    final nextIdx = PdfHighlightMapper.resolveNearestWordIndexForDrag(
      normPoint,
      words: _normalizedWords,
    );
    if (nextIdx != null &&
        (_anchorWordIndex != _dragFixedWordIndex ||
            _extentWordIndex != nextIdx)) {
      setState(() {
        _anchorWordIndex = _dragFixedWordIndex;
        _extentWordIndex = nextIdx;
      });
    }
  }

  void _handleDragHandleEnd() {
    _dragFixedWordIndex = null;
    _releaseSelectionGestureLock();
    if (_hasActiveSelection) {
      _showToolbarOverlay();
    }
  }

  Widget _buildDragHandle({
    required Key key,
    required Offset anchorPoint,
    required bool isStart,
    required Size pageSize,
  }) {
    final double left = (anchorPoint.dx - (_kHandleHitSize * 0.5))
        .clamp(
          -_kHandleHitSize * 0.25,
          math.max(0.0, pageSize.width - _kHandleHitSize * 0.75),
        )
        .toDouble();
    final double top = (anchorPoint.dy - 4.0)
        .clamp(
          0.0,
          math.max(0.0, pageSize.height - _kHandleHitSize * 0.5),
        )
        .toDouble();

    return Positioned(
      left: left,
      top: top,
      width: _kHandleHitSize,
      height: _kHandleHitSize,
      child: Listener(
        key: key,
        behavior: HitTestBehavior.opaque,
        onPointerDown: (_) => _handleDragHandleStart(isStartHandle: isStart),
        onPointerMove: (event) => _handleDragHandleMove(event.position),
        onPointerUp: (_) => _handleDragHandleEnd(),
        onPointerCancel: (_) => _handleDragHandleEnd(),
        child: Align(
          alignment: Alignment.topCenter,
          child: Padding(
            padding: const EdgeInsets.only(top: 4.0),
            child: Container(
              width: _kHandleKnobSize,
              height: _kHandleKnobSize,
              decoration: BoxDecoration(
                color: widget.theme.accent,
                borderRadius: BorderRadius.only(
                  topLeft: Radius.circular(isStart ? 2.0 : _kHandleKnobSize),
                  topRight: Radius.circular(isStart ? _kHandleKnobSize : 2.0),
                  bottomLeft: const Radius.circular(_kHandleKnobSize),
                  bottomRight: const Radius.circular(_kHandleKnobSize),
                ),
                border: Border.all(color: Colors.white, width: 1.5),
                boxShadow: const [
                  BoxShadow(
                    color: Colors.black26,
                    blurRadius: 3,
                    offset: Offset(0, 1),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final docId = widget.documentId;
    final pageHighlights = (docId != null && docId.isNotEmpty)
        ? ref.watch(
            chapterHighlightsProvider((
              documentId: docId,
              chapterIndex: widget.pageIndex,
            )),
          )
        : const <Highlight>[];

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
    final colorblindSafe = ref.watch(
      readerSettingsProvider.select((s) => s.colorblindSafePalette),
    );

    final needsWordsForOverlays =
        searchMatches.isNotEmpty || ttsSentenceText.isNotEmpty;
    if (needsWordsForOverlays &&
        _words.isEmpty &&
        !_isLoadingWords &&
        !_hasAttemptedWordLoad) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(_ensureWordsLoaded());
        }
      });
    }

    final savedHighlightPaints = <PdfSavedHighlightPaint>[
      for (final hl in pageHighlights)
        if (hl.normalizedRects != null && hl.normalizedRects!.isNotEmpty)
          PdfSavedHighlightPaint(
            normalizedRects: hl.normalizedRects!,
            color: AccessibilityPalette.resolveHighlightColor(
              colorHex: hl.colorHex,
              isDark: widget.theme.isDark,
              colorblindSafe: colorblindSafe,
            ),
            isUnderline: hl.isUnderline,
          ),
    ];

    final searchRects = _words.isNotEmpty
        ? PdfHighlightMapper.mapSearchMatchesToPdfRects(
            matches: searchMatches,
            activeMatch: activeSearchMatch,
            words: _words,
          )
        : (passiveRects: const <Rect>[], activeRects: const <Rect>[]);

    final ttsRects = (ttsSentenceText.isNotEmpty && _words.isNotEmpty)
        ? PdfHighlightMapper.mapTtsSentenceToPdfRects(
            sentenceText: ttsSentenceText,
            words: _words,
          )
        : const <Rect>[];

    if (activeSearchMatch != null && searchRects.activeRects.isNotEmpty) {
      final topFrac = (searchRects.activeRects.first.top / widget.pageHeight)
          .clamp(0.0, 1.0);
      _scrollToMatchIfNeeded(activeSearchMatch.id, 0.35 - (topFrac * 0.1));
    }

    final selectionData = _currentSelectionData();
    final activeSelectionRects =
        selectionData?.normalizedRects ?? const <Rect>[];

    final hasAnythingToPaint =
        savedHighlightPaints.isNotEmpty ||
        searchRects.passiveRects.isNotEmpty ||
        searchRects.activeRects.isNotEmpty ||
        ttsRects.isNotEmpty ||
        activeSelectionRects.isNotEmpty;

    Rect? startHandleRect;
    Rect? endHandleRect;
    if (activeSelectionRects.isNotEmpty) {
      startHandleRect = PdfHighlightMapper.scaleNormalizedRectToWidget(
        activeSelectionRects.first,
        widgetSize: widget.renderSize,
      );
      endHandleRect = PdfHighlightMapper.scaleNormalizedRectToWidget(
        activeSelectionRects.last,
        widgetSize: widget.renderSize,
      );
    }

    return Stack(
      fit: StackFit.expand,
      clipBehavior: Clip.none,
      children: [
        MouseRegion(
          cursor: _mouseCursor,
          onHover: (event) => _handleMouseHover(event, pageHighlights),
          onExit: _handleMouseExit,
          child: Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: _handleDesktopPointerDown,
            onPointerMove: _handleDesktopPointerMove,
            onPointerUp: _handleDesktopPointerEnd,
            onPointerCancel: _handleDesktopPointerEnd,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: (details) => _handleTapUp(details, pageHighlights),
              onDoubleTap: widget.onDoubleTapZoom != null
                  ? () {
                      final suppressUntil = _suppressDoubleTapZoomUntil;
                      if (suppressUntil != null &&
                          clock.now().isBefore(suppressUntil)) {
                        _suppressDoubleTapZoomUntil = null;
                        return;
                      }
                      _suppressDoubleTapZoomUntil = null;
                      if (_hasActiveSelection ||
                          (widget.hasAnyActiveSelection?.call() == true)) {
                        return;
                      }
                      widget.onRequestFocus?.call();
                      widget.onDoubleTapZoom!();
                    }
                  : null,
              onLongPressStart: _handleLongPressStart,
              onLongPressMoveUpdate: _handleLongPressMoveUpdate,
              onLongPressEnd: _handleLongPressEnd,
              onLongPressCancel: _handleLongPressCancel,
              child: hasAnythingToPaint
                  ? CustomPaint(
                      painter: PdfPageOverlayPainter(
                        pageWidth: widget.pageWidth,
                        pageHeight: widget.pageHeight,
                        theme: widget.theme,
                        savedHighlights: savedHighlightPaints,
                        passiveSearchRects: searchRects.passiveRects,
                        activeSearchRects: searchRects.activeRects,
                        ttsRects: ttsRects,
                        ttsHighlightStyle: ttsHighlightStyle,
                        colorblindSafe: colorblindSafe,
                        activeSelectionNormalizedRects: activeSelectionRects,
                      ),
                    )
                  : const SizedBox.expand(),
            ),
          ),
        ),
        if (startHandleRect != null &&
            startHandleRect != Rect.zero &&
            endHandleRect != null &&
            endHandleRect != Rect.zero) ...[
          _buildDragHandle(
            key: ValueKey('pdf_selection_handle_start_${widget.pageIndex}'),
            anchorPoint: Offset(startHandleRect.left, startHandleRect.bottom),
            isStart: true,
            pageSize: widget.renderSize,
          ),
          _buildDragHandle(
            key: ValueKey('pdf_selection_handle_end_${widget.pageIndex}'),
            anchorPoint: Offset(endHandleRect.right, endHandleRect.bottom),
            isStart: false,
            pageSize: widget.renderSize,
          ),
        ],
      ],
    );
  }
}
