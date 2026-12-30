import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:phosphoricons_flutter/phosphoricons_flutter.dart';

import '../../../core/database/app_database.dart';
import '../../../core/database/database_provider.dart';
import '../../../core/theme/reader_theme.dart';
import '../../../core/theme/spacing.dart';
import '../../../core/theme/typography.dart';
import '../../../core/utils/app_data_directory.dart';
import '../../reader/models/document_models.dart';
import '../../reader/providers/document_content_provider.dart';
import '../../reader/services/document_extractor.dart';
import '../../reader/services/reading_progress_calculator.dart';
import '../providers/library_provider.dart';
import '../services/document_ingestion_service.dart';
import 'typeset_book_jacket.dart';

class BookCard extends ConsumerStatefulWidget {
  const BookCard({
    required this.document,
    this.onTap,
    this.onRemoveFromShelf,
    this.onDeleteFromLibrary,
    this.shelfName,
    this.isSelectionMode = false,
    this.isSelected = false,
    this.onLongPressSelect,
    this.onToggleSelect,
    super.key,
  });

  final DocumentEntry document;
  final VoidCallback? onTap;
  final VoidCallback? onRemoveFromShelf;
  final VoidCallback? onDeleteFromLibrary;
  final String? shelfName;
  final bool isSelectionMode;
  final bool isSelected;
  final VoidCallback? onLongPressSelect;
  final VoidCallback? onToggleSelect;

  static final Map<String, bool> _coverValidityCache = <String, bool>{};

  /// Invalidates cached cover validity for [coverPath] after cover healing or deletion.
  static void invalidateCoverCache(String? coverPath) {
    if (coverPath != null && coverPath.isNotEmpty) {
      _coverValidityCache.remove(coverPath);
    }
  }

  /// Clears all memoized cover validity entries (intended for unit/widget tests).
  @visibleForTesting
  static void clearCoverValidationCache() {
    _coverValidityCache.clear();
  }

  @override
  ConsumerState<BookCard> createState() => _BookCardState();
}

class _BookCardState extends ConsumerState<BookCard> {
  Uint8List? _inMemoryCoverBytes;
  bool? _isCoverValid;

  @override
  void initState() {
    super.initState();
    _initCoverState();
    unawaited(_inspectAndHealCover());
  }

  @override
  void didUpdateWidget(BookCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.document.id != widget.document.id ||
        oldWidget.document.coverPath != widget.document.coverPath) {
      if (oldWidget.document.id != widget.document.id ||
          (widget.document.coverPath != null &&
              widget.document.coverPath != oldWidget.document.coverPath)) {
        _inMemoryCoverBytes = null;
      }
      _initCoverState();
      unawaited(_inspectAndHealCover());
    }
  }

  void _initCoverState() {
    final coverPath = widget.document.coverPath;
    if (coverPath == null || coverPath.isEmpty) {
      _isCoverValid = false;
      return;
    }
    _isCoverValid = BookCard._coverValidityCache[coverPath];
  }

  Future<void> _inspectAndHealCover() async {
    final doc = widget.document;
    final fmt = doc.normalizedFormat;
    final hasEmbeddedCoverFormat = fmt == 'epub' || fmt == 'fb2';
    final coverPath = doc.coverPath;

    if (coverPath == null || coverPath.isEmpty) {
      if (mounted && _isCoverValid != false) {
        setState(() => _isCoverValid = false);
      }
      if (hasEmbeddedCoverFormat) {
        await _extractCover();
      }
      return;
    }

    final cachedValid = BookCard._coverValidityCache[coverPath];
    final isBmp = coverPath.toLowerCase().endsWith('.bmp');
    if (cachedValid != null) {
      if (mounted && _isCoverValid != cachedValid) {
        setState(() => _isCoverValid = cachedValid);
      }
      if (hasEmbeddedCoverFormat && (!cachedValid || isBmp)) {
        await _extractCover();
      }
      return;
    }

    final coverFile = File(coverPath);
    final exists = await coverFile.exists();
    var valid = exists;
    if (exists && isBmp) {
      if (hasEmbeddedCoverFormat) {
        valid = false;
      } else {
        try {
          final bytes = await coverFile.readAsBytes();
          final isInvalidBmp =
              DocumentIngestionService.isAllBlackBmp(bytes) ||
              DocumentIngestionService.hasTransparentBmpAlpha(bytes);
          valid = !isInvalidBmp;
        } catch (_) {
          valid = false;
        }
      }
    }

    BookCard._coverValidityCache[coverPath] = valid;
    if (mounted && widget.document.coverPath == coverPath) {
      setState(() => _isCoverValid = valid);
    }

    if (hasEmbeddedCoverFormat && (!exists || isBmp)) {
      await _extractCover();
    }
  }

  Future<void> _extractCover() async {
    final doc = widget.document;
    if (!await File(doc.filePath).exists()) return;

    try {
      final bytes = await DocumentExtractor.extractCoverBytes(doc.filePath);
      if (bytes != null && bytes.isNotEmpty && mounted) {
        setState(() {
          _inMemoryCoverBytes = bytes;
        });

        final appDocDir = await getKawiDataDirectory();
        final coversDir = Directory(p.join(appDocDir.path, 'kawi', 'covers'));
        if (!await coversDir.exists()) {
          await coversDir.create(recursive: true);
        }

        final ext = DocumentIngestionService.detectImageExtension(bytes);
        final newCoverFile = File(p.join(coversDir.path, 'cover_${doc.id}$ext'));
        await newCoverFile.writeAsBytes(bytes);

        if (doc.coverPath != null && doc.coverPath != newCoverFile.path) {
          try {
            BookCard.invalidateCoverCache(doc.coverPath);
            final old = File(doc.coverPath!);
            await FileImage(old).evict();
            if (await old.exists()) await old.delete();
          } catch (_) {}
        }
        BookCard.invalidateCoverCache(newCoverFile.path);
        BookCard._coverValidityCache[newCoverFile.path] = true;
        await FileImage(newCoverFile).evict();

        final db = ref.read(databaseProvider);
        await db.updateDocumentCover(doc.id, newCoverFile.path);
      }
    } catch (e) {
      debugPrint('[BookCard] Cover extraction failed: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final document = widget.document;
    final theme = ReaderTheme.of(context);
    final progressAsync = ref.watch(documentProgressProvider(document.id));

    final isReflowable = document.isReflowable;
    final coverPath = document.coverPath;
    final showCoverImage =
        coverPath != null &&
        coverPath.isNotEmpty &&
        (_isCoverValid ?? BookCard._coverValidityCache[coverPath] ?? false);
    final coverCacheWidth = (180 * MediaQuery.devicePixelRatioOf(context))
        .round()
        .clamp(240, 540);
    final hasMenuActions =
        widget.onRemoveFromShelf != null || widget.onDeleteFromLibrary != null;

    void handleTap() {
      if (widget.isSelectionMode) {
        widget.onToggleSelect?.call();
        return;
      }
      final isModifierPressed =
          HardwareKeyboard.instance.isControlPressed ||
          HardwareKeyboard.instance.isMetaPressed;
      if (isModifierPressed && widget.onToggleSelect != null) {
        widget.onToggleSelect!();
        return;
      }
      widget.onTap?.call();
    }

    final progressSnapshot = progressAsync.asData?.value;
    final authorLabel = document.author?.trim();
    String progressSemanticLabel;
    if (document.isCompleted) {
      progressSemanticLabel = 'Completed';
    } else if (progressSnapshot?.progressFraction != null) {
      final pct = ReadingProgressCalculator.formatProgressPercent(
        progressSnapshot!.progressFraction!.clamp(0.0, 1.0),
      );
      progressSemanticLabel = '$pct% complete';
    } else if (!isReflowable &&
        progressSnapshot != null &&
        document.pageCount > 0) {
      final pct =
          (((progressSnapshot.lastReadPageIndex + 1) / document.pageCount)
                      .clamp(0.0, 1.0) *
                  100)
              .toInt();
      progressSemanticLabel = '$pct% complete';
    } else if (document.pageCount > 0) {
      progressSemanticLabel =
          '${document.pageCount} pages, ${document.formatBadge}';
    } else {
      progressSemanticLabel = document.formatBadge;
    }
    final cardSemanticLabel = [
      document.title,
      if (authorLabel != null && authorLabel.isNotEmpty) 'by $authorLabel',
      progressSemanticLabel,
    ].join(', ');

    return Semantics(
      button: true,
      selected: widget.isSelectionMode ? widget.isSelected : null,
      label: cardSemanticLabel,
      excludeSemantics: true,
      child: AnimatedContainer(
      duration: const Duration(milliseconds: 150),
      decoration: BoxDecoration(
        color: widget.isSelected
            ? theme.accent.withValues(alpha: 0.08)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(Radii.md),
        border: Border.all(
          color: widget.isSelected ? theme.accent : Colors.transparent,
          width: 2,
        ),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(Radii.md),
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onLongPressStart: widget.onLongPressSelect != null
              ? (_) {
                  HapticFeedback.mediumImpact();
                  widget.onLongPressSelect!();
                }
              : (hasMenuActions
                    ? (details) {
                        HapticFeedback.mediumImpact();
                        _showContextMenu(context, details.globalPosition, theme);
                      }
                    : null),
          child: InkWell(
            borderRadius: BorderRadius.circular(Radii.md),
            hoverColor: theme.hoverOverlay,
            onTap: handleTap,
            onSecondaryTapUp: !widget.isSelectionMode && hasMenuActions
                ? (details) =>
                      _showContextMenu(context, details.globalPosition, theme)
                : null,
            child: Padding(
              padding: const EdgeInsets.all(Spacing.xs),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Cover area with 2:3 aspect ratio
                  AspectRatio(
                    aspectRatio: 2 / 3,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(Radii.sm),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.08),
                                blurRadius: 6,
                                offset: const Offset(0, 2),
                              ),
                            ],
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(Radii.sm),
                            child: _inMemoryCoverBytes != null
                                ? Image.memory(
                                    _inMemoryCoverBytes!,
                                    fit: BoxFit.cover,
                                    cacheWidth: coverCacheWidth,
                                    errorBuilder: (context, error, stackTrace) {
                                      return TypesetBookJacket(
                                        title: document.title,
                                        author: document.author,
                                      );
                                    },
                                  )
                                : (showCoverImage
                                      ? Image.file(
                                          File(coverPath),
                                          fit: BoxFit.cover,
                                          cacheWidth: coverCacheWidth,
                                          errorBuilder:
                                              (context, error, stackTrace) {
                                                return TypesetBookJacket(
                                                  title: document.title,
                                                  author: document.author,
                                                );
                                              },
                                        )
                                      : TypesetBookJacket(
                                          title: document.title,
                                          author: document.author,
                                        )),
                          ),
                        ),
                        if (widget.isSelectionMode)
                          Positioned(
                            top: Spacing.xs,
                            right: Spacing.xs,
                            child: Container(
                              key: ValueKey(
                                'book_card_checkbox_${document.id}',
                              ),
                              width: 24,
                              height: 24,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: widget.isSelected
                                    ? theme.accent
                                    : Colors.black.withValues(alpha: 0.45),
                                border: Border.all(
                                  color: widget.isSelected
                                      ? theme.accent
                                      : Colors.white.withValues(alpha: 0.9),
                                  width: 1.5,
                                ),
                              ),
                              child: widget.isSelected
                                  ? PhosphorIcon(
                                      PhosphorIconsBold.check,
                                      size: 14,
                                      color: theme.isDark
                                          ? Colors.black
                                          : Colors.white,
                                    )
                                  : null,
                            ),
                          ),
                      ],
                    ),
                  ),
              const SizedBox(height: Spacing.xs),
              // Document title
              Text(
                document.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: AppTypography.body.copyWith(
                  fontWeight: FontWeight.w600,
                  color: theme.textPrimary,
                  height: 1.2,
                ),
              ),
              if (document.author != null &&
                  document.author!.trim().isNotEmpty) ...[
                const SizedBox(height: Spacing.xxs),
                Text(
                  document.author!.trim(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.micro.copyWith(color: theme.textMuted),
                ),
              ],
              const SizedBox(height: Spacing.xxs),
              // Reading progress
              progressAsync.when(
                data: (progress) {
                  if (document.isCompleted) {
                    return Row(
                      children: [
                        PhosphorIcon(
                          PhosphorIconsLight.checkCircle,
                          size: 12,
                          color: theme.accent,
                        ),
                        const SizedBox(width: Spacing.xxs),
                        Flexible(
                          child: Text(
                            'Completed',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTypography.micro.copyWith(
                              color: theme.accent,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    );
                  }

                  if (progress != null) {
                    double? fraction;
                    int pct = 0;

                    if (isReflowable) {
                      if (progress.progressFraction != null) {
                        fraction = progress.progressFraction!.clamp(0.0, 1.0);
                        pct = ReadingProgressCalculator.formatProgressPercent(
                          fraction,
                        );
                      } else {
                        // Pre-v7 fallback: try weighted chapter lengths first,
                        // then fall back safely to chapter ratio if missing/unreadable.
                        final weights = ref
                            .watch(
                              epubChapterWeightsProvider(document.filePath),
                            )
                            .whenOrNull(data: (w) => w);
                        if (weights != null && weights.isNotEmpty) {
                          fraction =
                              ReadingProgressCalculator
                                  .computeWeightedBookProgress(
                                    chapterWeights: weights,
                                    chapterIndex: progress.lastReadPageIndex,
                                    intraChapterFraction: 0.0,
                                  );
                          pct = ReadingProgressCalculator.formatProgressPercent(
                            fraction,
                          );
                        } else {
                          final fallbackTotal = ref
                              .watch(
                                epubChapterCountProvider(document.filePath),
                              )
                              .whenOrNull(data: (c) => c) ??
                              (document.pageCount > 0
                                  ? document.pageCount
                                  : null);
                          if (fallbackTotal != null && fallbackTotal > 0) {
                            fraction =
                                ((progress.lastReadPageIndex + 1) /
                                        fallbackTotal)
                                    .clamp(0.0, 1.0);
                            pct = (fraction * 100).toInt();
                          }
                        }
                      }
                    } else if (document.pageCount > 0) {
                      fraction =
                          ((progress.lastReadPageIndex + 1) /
                                  document.pageCount)
                              .clamp(0.0, 1.0);
                      pct = (fraction * 100).toInt();
                    }

                    if (fraction != null) {
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(2),
                            child: LinearProgressIndicator(
                              value: fraction,
                              minHeight: 3,
                              backgroundColor: theme.borderSubtle,
                              valueColor: AlwaysStoppedAnimation<Color>(
                                theme.accent,
                              ),
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '$pct% complete',
                            style: AppTypography.micro.copyWith(
                              color: theme.textMuted,
                              fontSize: 10,
                            ),
                          ),
                        ],
                      );
                    }
                  }

                  // Default when not yet read
                  return Text(
                    document.pageCount > 0
                        ? '${document.pageCount} pages • ${document.formatBadge}'
                        : document.formatBadge,
                    style: AppTypography.micro.copyWith(
                      color: theme.textMuted,
                      fontSize: 10,
                    ),
                  );
                },
                loading: () => const SizedBox(height: 12),
                error: (_, _) => const SizedBox(height: 12),
              ),
            ],
          ),
        ),
      ),
      ),
      ),
      ),
    );
  }

  void _showContextMenu(
    BuildContext context,
    Offset position,
    ReaderThemeData theme,
  ) {
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;

    final clampedPosition = Offset(
      position.dx.clamp(0.0, overlay.size.width),
      position.dy.clamp(0.0, overlay.size.height),
    );

    showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        clampedPosition & Size.zero,
        Offset.zero & overlay.size,
      ),
      color: theme.bgCard,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Radii.sm),
        side: BorderSide(color: theme.borderSubtle),
      ),
      items: [
        if (widget.onRemoveFromShelf != null)
          PopupMenuItem<String>(
            value: 'remove_shelf',
            child: Row(
              children: [
                const PhosphorIcon(
                  PhosphorIconsLight.folderMinus,
                  size: 16,
                  color: Colors.redAccent,
                ),
                const SizedBox(width: Spacing.xs),
                Flexible(
                  child: Text(
                    widget.shelfName != null
                        ? 'Remove from ${widget.shelfName}'
                        : 'Remove from Shelf',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.body.copyWith(
                      color: Colors.redAccent,
                      fontSize: 13,
                    ),
                  ),
                ),
              ],
            ),
          ),
        if (widget.onDeleteFromLibrary != null)
          PopupMenuItem<String>(
            value: 'delete_library',
            child: Row(
              children: [
                const PhosphorIcon(
                  PhosphorIconsLight.trash,
                  size: 16,
                  color: Colors.redAccent,
                ),
                const SizedBox(width: Spacing.xs),
                Flexible(
                  child: Text(
                    'Remove from Library',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.body.copyWith(
                      color: Colors.redAccent,
                      fontSize: 13,
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    ).then((value) {
      if (value == 'remove_shelf') {
        widget.onRemoveFromShelf?.call();
      } else if (value == 'delete_library') {
        widget.onDeleteFromLibrary?.call();
      }
    });
  }
}
