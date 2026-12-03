import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:phosphoricons_flutter/phosphoricons_flutter.dart';

import '../../../core/database/app_database.dart';
import '../../../core/database/database_provider.dart';
import '../../../core/theme/reader_theme.dart';
import '../../../core/theme/spacing.dart';
import '../../../core/theme/typography.dart';
import '../../../core/utils/app_data_directory.dart';
import '../../reader/services/epub_service.dart';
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
    super.key,
  });

  final DocumentEntry document;
  final VoidCallback? onTap;
  final VoidCallback? onRemoveFromShelf;
  final VoidCallback? onDeleteFromLibrary;
  final String? shelfName;

  @override
  ConsumerState<BookCard> createState() => _BookCardState();
}

class _BookCardState extends ConsumerState<BookCard> {
  Uint8List? _inMemoryCoverBytes;

  @override
  void initState() {
    super.initState();
    _checkAndHealCover();
  }

  @override
  void didUpdateWidget(BookCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.document.id != widget.document.id ||
        oldWidget.document.coverPath != widget.document.coverPath) {
      _checkAndHealCover();
    }
  }

  void _checkAndHealCover() {
    final doc = widget.document;
    final isEpub = doc.format.toLowerCase() == 'epub';
    if (!isEpub) return;

    final hasCoverFile =
        doc.coverPath != null && File(doc.coverPath!).existsSync();
    final isBmp = doc.coverPath?.toLowerCase().endsWith('.bmp') == true;

    if (!hasCoverFile || isBmp) {
      _extractCover();
    }
  }

  Future<void> _extractCover() async {
    final doc = widget.document;
    if (!File(doc.filePath).existsSync()) return;

    try {
      final bytes =
          await EpubService.instance.extractEpubCoverBytes(doc.filePath);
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
            final old = File(doc.coverPath!);
            await FileImage(old).evict();
            if (old.existsSync()) await old.delete();
          } catch (_) {}
        }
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

    final isEpub = document.format.toLowerCase() == 'epub';
    final hasCoverFile =
        document.coverPath != null && File(document.coverPath!).existsSync();

    bool isCoverBlack = false;
    if (hasCoverFile) {
      final isBmp = document.coverPath!.toLowerCase().endsWith('.bmp');
      if (isBmp) {
        if (isEpub) {
          isCoverBlack = true;
        } else {
          try {
            final bytes = File(document.coverPath!).readAsBytesSync();
            isCoverBlack = DocumentIngestionService.isAllBlackBmp(bytes);
          } catch (_) {}
        }
      }
    }

    final showCoverImage = hasCoverFile && !isCoverBlack;
    final hasMenuActions =
        widget.onRemoveFromShelf != null || widget.onDeleteFromLibrary != null;

    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(Radii.md),
      child: InkWell(
        borderRadius: BorderRadius.circular(Radii.md),
        hoverColor: theme.hoverOverlay,
        onTap: widget.onTap,
        onSecondaryTapUp: hasMenuActions
            ? (details) =>
                  _showContextMenu(context, details.globalPosition, theme)
            : null,
        onLongPress: hasMenuActions
            ? () {
                final box = context.findRenderObject() as RenderBox?;
                if (box == null || !box.hasSize) return;
                final center = box.localToGlobal(box.size.center(Offset.zero));
                _showContextMenu(context, center, theme);
              }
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
                  children: [
                    Positioned.fill(
                      child: DecoratedBox(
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
                                  errorBuilder: (context, error, stackTrace) {
                                    return TypesetBookJacket(
                                      title: document.title,
                                      author: document.author,
                                    );
                                  },
                                )
                              : (showCoverImage
                                  ? Image.file(
                                      File(document.coverPath!),
                                      fit: BoxFit.cover,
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
                    ),
                    if (hasMenuActions)
                      Positioned(
                        top: Spacing.xxs,
                        right: Spacing.xxs,
                        child: _CardMenuButton(
                          onRemoveFromShelf: widget.onRemoveFromShelf,
                          onDeleteFromLibrary: widget.onDeleteFromLibrary,
                          shelfName: widget.shelfName,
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
                        Text(
                          'Completed',
                          style: AppTypography.micro.copyWith(
                            color: theme.accent,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    );
                  }

                  if (progress != null && document.pageCount > 0) {
                    final fraction =
                        ((progress.lastReadPageIndex + 1) / document.pageCount)
                            .clamp(0.0, 1.0);
                    final pct = (fraction * 100).toInt();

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

                  // Default when not yet read
                  return Text(
                    document.pageCount > 0
                        ? '${document.pageCount} pages • ${document.format.toUpperCase()}'
                        : document.format.toUpperCase(),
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

    showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        position & const Size(40, 40),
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
                Text(
                  widget.shelfName != null
                      ? 'Remove from ${widget.shelfName}'
                      : 'Remove from Shelf',
                  style: AppTypography.body.copyWith(
                    color: Colors.redAccent,
                    fontSize: 13,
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
                Text(
                  'Remove from Library',
                  style: AppTypography.body.copyWith(
                    color: Colors.redAccent,
                    fontSize: 13,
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

class _CardMenuButton extends StatelessWidget {
  const _CardMenuButton({
    this.onRemoveFromShelf,
    this.onDeleteFromLibrary,
    this.shelfName,
  });

  final VoidCallback? onRemoveFromShelf;
  final VoidCallback? onDeleteFromLibrary;
  final String? shelfName;

  @override
  Widget build(BuildContext context) {
    final theme = ReaderTheme.of(context);

    return Material(
      color: Colors.black.withValues(alpha: 0.55),
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: PopupMenuButton<String>(
        tooltip: 'Document options',
        padding: EdgeInsets.zero,
        iconSize: 16,
        constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
        icon: const PhosphorIcon(
          PhosphorIconsLight.dotsThreeVertical,
          size: 14,
          color: Colors.white,
        ),
        color: theme.bgCard,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Radii.sm),
          side: BorderSide(color: theme.borderSubtle),
        ),
        onSelected: (val) {
          if (val == 'remove_shelf') {
            onRemoveFromShelf?.call();
          } else if (val == 'delete_library') {
            onDeleteFromLibrary?.call();
          }
        },
        itemBuilder: (context) => [
          if (onRemoveFromShelf != null)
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
                  Text(
                    shelfName != null
                        ? 'Remove from $shelfName'
                        : 'Remove from Shelf',
                    style: AppTypography.body.copyWith(
                      color: Colors.redAccent,
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            ),
          if (onDeleteFromLibrary != null)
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
                  Text(
                    'Remove from Library',
                    style: AppTypography.body.copyWith(
                      color: Colors.redAccent,
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
