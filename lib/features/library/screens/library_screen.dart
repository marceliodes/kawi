import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:phosphoricons_flutter/phosphoricons_flutter.dart';

import '../../../core/database/app_database.dart';
import '../../../core/database/database_provider.dart';
import '../../../core/theme/reader_theme.dart';
import '../../../core/theme/spacing.dart';
import '../../../core/theme/typography.dart';
import '../../reader/models/document_format.dart';
import '../../reader/screens/reader_screen.dart';
import '../../tts/providers/tts_session_provider.dart';
import '../providers/library_provider.dart';
import '../widgets/add_from_library_dialog.dart';
import '../widgets/book_card.dart';

class LibraryScreen extends ConsumerWidget {
  const LibraryScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = ReaderTheme.of(context);
    final filter = ref.watch(libraryFilterProvider);
    final documentsAsync = ref.watch(documentsStreamProvider);

    return documentsAsync.when(
      data: (documents) {
        if (documents.isEmpty) {
          return _buildEmptyState(context, ref, theme, filter);
        }
        return _buildDocumentGrid(context, ref, theme, filter, documents);
      },
      loading: () =>
          Center(child: CircularProgressIndicator(color: theme.accent)),
      error: (error, _) => Center(
        child: Text(
          'Error loading documents: $error',
          style: AppTypography.body.copyWith(color: theme.textMuted),
        ),
      ),
    );
  }

  Widget _buildEmptyState(
    BuildContext context,
    WidgetRef ref,
    ReaderThemeData theme,
    LibraryFilterState filter,
  ) {
    final isFiltered = filter.category != LibraryFilterCategory.all;
    final isShelf =
        filter.category == LibraryFilterCategory.shelf &&
        filter.shelfId != null;
    final isCompleted = filter.category == LibraryFilterCategory.completed;

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            PhosphorIcon(
              PhosphorIconsLight.books,
              size: 64,
              color: theme.textMuted,
            ),
            const SizedBox(height: Spacing.lg),
            Text(
              isFiltered
                  ? 'No documents in this view'
                  : 'Your library is empty',
              style: AppTypography.largeTitle.copyWith(
                color: theme.textPrimary,
              ),
            ),
            const SizedBox(height: Spacing.xs),
            Text(
              isCompleted
                  ? 'Books you finish or mark as completed will appear here.'
                  : isFiltered
                  ? 'Documents added to this view will appear here.'
                  : 'Drag and drop documents here, or click import.',
              style: AppTypography.body.copyWith(color: theme.textMuted),
            ),
            const SizedBox(height: Spacing.xl),
            if (isCompleted)
              FilledButton.icon(
                onPressed: () => _openMarkCompletedDialog(context, ref),
                icon: const PhosphorIcon(
                  PhosphorIconsLight.checkCircle,
                  size: 18,
                ),
                label: const Text('Mark as Completed'),
                style: FilledButton.styleFrom(
                  backgroundColor: theme.accent,
                  foregroundColor: theme.isDark ? Colors.black : Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(Radii.sm),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: Spacing.lg,
                    vertical: Spacing.sm,
                  ),
                ),
              )
            else if (isShelf)
              Wrap(
                alignment: WrapAlignment.center,
                spacing: Spacing.sm,
                runSpacing: Spacing.sm,
                children: [
                  FilledButton.icon(
                    onPressed: () => _openAddFromLibraryDialog(
                      context,
                      ref,
                      filter.shelfId!,
                      filter.shelfName ?? 'Shelf',
                    ),
                    icon: const PhosphorIcon(
                      PhosphorIconsLight.books,
                      size: 18,
                    ),
                    label: const Text('Add from Library'),
                    style: FilledButton.styleFrom(
                      backgroundColor: theme.accent,
                      foregroundColor: theme.isDark
                          ? Colors.black
                          : Colors.white,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(Radii.sm),
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: Spacing.md,
                        vertical: Spacing.sm,
                      ),
                    ),
                  ),
                  FilledButton.tonalIcon(
                    onPressed: () =>
                        _importDocuments(context, ref, shelfId: filter.shelfId),
                    icon: const PhosphorIcon(
                      PhosphorIconsLight.folderSimplePlus,
                      size: 18,
                    ),
                    label: const Text('Import from Disk'),
                    style: FilledButton.styleFrom(
                      backgroundColor: theme.accent.withValues(alpha: 0.15),
                      foregroundColor: theme.accent,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(Radii.sm),
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: Spacing.md,
                        vertical: Spacing.sm,
                      ),
                    ),
                  ),
                ],
              )
            else
              FilledButton.icon(
                onPressed: () => _importDocuments(context, ref),
                icon: const PhosphorIcon(PhosphorIconsLight.plus, size: 18),
                label: const Text('Import Document'),
                style: FilledButton.styleFrom(
                  backgroundColor: theme.accent,
                  foregroundColor: theme.isDark ? Colors.black : Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(Radii.sm),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: Spacing.lg,
                    vertical: Spacing.sm,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildDocumentGrid(
    BuildContext context,
    WidgetRef ref,
    ReaderThemeData theme,
    LibraryFilterState filter,
    List<DocumentEntry> documents,
  ) {
    final title = switch (filter.category) {
      LibraryFilterCategory.all => 'All Documents',
      LibraryFilterCategory.reading => 'Currently Reading',
      LibraryFilterCategory.completed => 'Completed',
      LibraryFilterCategory.shelf => filter.shelfName ?? 'Shelf',
    };
    final isShelf =
        filter.category == LibraryFilterCategory.shelf &&
        filter.shelfId != null;
    final isCompleted = filter.category == LibraryFilterCategory.completed;

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Spacing.lg,
          vertical: Spacing.md,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Top Bar with Section Title and Import Action
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: Spacing.sm,
              runSpacing: Spacing.xs,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      style: AppTypography.headline.copyWith(
                        color: theme.textPrimary,
                      ),
                    ),
                    const SizedBox(width: Spacing.xs),
                    Text(
                      '(${documents.length})',
                      style: AppTypography.headline.copyWith(
                        color: theme.textMuted,
                      ),
                    ),
                  ],
                ),
                if (isShelf)
                  Wrap(
                    spacing: Spacing.xs,
                    runSpacing: Spacing.xs,
                    children: [
                      FilledButton.tonalIcon(
                        onPressed: () => _openAddFromLibraryDialog(
                          context,
                          ref,
                          filter.shelfId!,
                          filter.shelfName ?? 'Shelf',
                        ),
                        icon: const PhosphorIcon(
                          PhosphorIconsLight.books,
                          size: 16,
                        ),
                        label: const Text('Add from Library'),
                        style: FilledButton.styleFrom(
                          backgroundColor: theme.accent.withValues(alpha: 0.15),
                          foregroundColor: theme.accent,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(Radii.sm),
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: Spacing.md,
                            vertical: Spacing.xs,
                          ),
                        ),
                      ),
                      FilledButton.tonalIcon(
                        onPressed: () => _importDocuments(
                          context,
                          ref,
                          shelfId: filter.shelfId,
                        ),
                        icon: const PhosphorIcon(
                          PhosphorIconsLight.folderSimplePlus,
                          size: 16,
                        ),
                        label: const Text('Import from Disk'),
                        style: FilledButton.styleFrom(
                          backgroundColor: theme.accent.withValues(alpha: 0.15),
                          foregroundColor: theme.accent,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(Radii.sm),
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: Spacing.md,
                            vertical: Spacing.xs,
                          ),
                        ),
                      ),
                    ],
                  )
                else if (isCompleted)
                  FilledButton.tonalIcon(
                    onPressed: () => _openMarkCompletedDialog(context, ref),
                    icon: const PhosphorIcon(
                      PhosphorIconsLight.checkCircle,
                      size: 16,
                    ),
                    label: const Text('Mark Completed'),
                    style: FilledButton.styleFrom(
                      backgroundColor: theme.accent.withValues(alpha: 0.15),
                      foregroundColor: theme.accent,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(Radii.sm),
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: Spacing.md,
                        vertical: Spacing.xs,
                      ),
                    ),
                  )
                else
                  FilledButton.tonalIcon(
                    onPressed: () => _importDocuments(context, ref),
                    icon: const PhosphorIcon(
                      PhosphorIconsLight.folderSimplePlus,
                      size: 16,
                    ),
                    label: const Text('Import'),
                    style: FilledButton.styleFrom(
                      backgroundColor: theme.accent.withValues(alpha: 0.15),
                      foregroundColor: theme.accent,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(Radii.sm),
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: Spacing.md,
                        vertical: Spacing.xs,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: Spacing.md),
            // Responsive Card Grid
            Expanded(
              child: GridView.builder(
                padding: const EdgeInsets.only(bottom: Spacing.xl),
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: 180,
                  childAspectRatio: 0.46,
                  crossAxisSpacing: Spacing.md,
                  mainAxisSpacing: Spacing.md,
                ),
                itemCount: documents.length,
                itemBuilder: (context, index) {
                  final doc = documents[index];
                  return BookCard(
                    document: doc,
                    shelfName: isShelf ? filter.shelfName : null,
                    onRemoveFromShelf: isShelf && filter.shelfId != null
                        ? () => _removeDocumentFromShelf(
                            context,
                            ref,
                            doc,
                            filter.shelfId!,
                            filter.shelfName ?? 'Shelf',
                          )
                        : null,
                    onDeleteFromLibrary: () =>
                        _confirmAndDeleteDocument(context, ref, doc),
                    onTap: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (context) => ReaderScreen(document: doc),
                        ),
                      );
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openAddFromLibraryDialog(
    BuildContext context,
    WidgetRef ref,
    String shelfId,
    String shelfName,
  ) async {
    final count = await showDialog<int>(
      context: context,
      builder: (context) => AddFromLibraryDialog(
        shelfId: shelfId,
        shelfName: shelfName,
        onImportFromDisk: () =>
            _importDocuments(context, ref, shelfId: shelfId),
      ),
    );
    if (count != null && count > 0 && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Added $count document${count == 1 ? '' : 's'} to $shelfName',
          ),
        ),
      );
    }
  }

  Future<void> _openMarkCompletedDialog(
    BuildContext context,
    WidgetRef ref,
  ) async {
    final count = await showDialog<int>(
      context: context,
      builder: (context) => const AddFromLibraryDialog.markCompleted(),
    );
    if (count != null && count > 0 && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Marked $count document${count == 1 ? '' : 's'} as completed',
          ),
        ),
      );
    }
  }

  Future<void> _removeDocumentFromShelf(
    BuildContext context,
    WidgetRef ref,
    DocumentEntry doc,
    String shelfId,
    String shelfName,
  ) async {
    try {
      final db = ref.read(databaseProvider);
      await db.removeDocumentFromShelf(doc.id, shelfId);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Removed "${doc.title}" from $shelfName')),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to remove document from shelf: $e')),
        );
      }
    }
  }

  Future<void> _confirmAndDeleteDocument(
    BuildContext context,
    WidgetRef ref,
    DocumentEntry doc,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Remove from Library?'),
        content: Text(
          'Remove "${doc.title}" from Kawi? This will permanently delete the '
          'imported book copy and all of its reading progress, bookmarks, and '
          'highlights.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );

    if (confirmed != true) return;

    try {
      final activeTtsDocId = ref.read(ttsSessionProvider).activeDocument?.id;
      if (activeTtsDocId == doc.id) {
        await ref.read(ttsSessionProvider.notifier).stopSession();
      }
      await ref.read(ingestionServiceProvider).deleteDocument(doc);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Removed "${doc.title}" from Library')),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to remove document: $e')),
        );
      }
    }
  }

  Future<void> _importDocuments(
    BuildContext context,
    WidgetRef ref, {
    String? shelfId,
  }) async {
    try {
      final service = ref.read(ingestionServiceProvider);
      final imported = await service.pickAndIngestDocuments(shelfId: shelfId);
      if (imported.isNotEmpty && context.mounted) {
        final shelfName = ref.read(libraryFilterProvider).shelfName;
        final target = shelfId != null && shelfName != null
            ? ' and added to $shelfName'
            : '';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Imported ${imported.length} document${imported.length == 1 ? '' : 's'}$target',
            ),
          ),
        );
      }
    } catch (e) {
      if (context.mounted) {
        final msg = e is DocumentImportException
            ? e.message
            : 'Failed to import document: $e';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(msg)),
        );
      }
    }
  }
}
