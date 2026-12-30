import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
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
import '../widgets/library_toolbar.dart';

class LibraryScreen extends ConsumerStatefulWidget {
  const LibraryScreen({super.key});

  @override
  ConsumerState<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends ConsumerState<LibraryScreen> {
  final FocusNode _gridFocusNode = FocusNode();
  bool _isSelectionMode = false;
  final Set<String> _selectedIds = <String>{};

  @override
  void dispose() {
    _gridFocusNode.dispose();
    super.dispose();
  }

  void _enterSelectionMode([String? initialDocId]) {
    setState(() {
      _isSelectionMode = true;
      if (initialDocId != null) {
        _selectedIds.add(initialDocId);
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _gridFocusNode.canRequestFocus) {
        _gridFocusNode.requestFocus();
      }
    });
  }

  void _exitSelectionMode() {
    if (!_isSelectionMode && _selectedIds.isEmpty) return;
    setState(() {
      _isSelectionMode = false;
      _selectedIds.clear();
    });
  }

  void _toggleDocumentSelection(String docId) {
    setState(() {
      _isSelectionMode = true;
      if (!_selectedIds.remove(docId)) {
        _selectedIds.add(docId);
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _gridFocusNode.canRequestFocus) {
        _gridFocusNode.requestFocus();
      }
    });
  }

  void _toggleSelectAll(List<DocumentEntry> visibleDocuments) {
    final visibleIds = visibleDocuments.map((d) => d.id).toSet();
    final allVisibleSelected =
        visibleIds.isNotEmpty && visibleIds.every(_selectedIds.contains);
    setState(() {
      if (allVisibleSelected) {
        _selectedIds.removeAll(visibleIds);
      } else {
        _selectedIds.addAll(visibleIds);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = ReaderTheme.of(context);
    final filter = ref.watch(libraryFilterProvider);
    final documentsAsync = ref.watch(documentsStreamProvider);
    final searchQuery = ref.watch(librarySearchQueryProvider);
    final sortOption = ref.watch(librarySortProvider);

    ref.listen<LibraryFilterState>(libraryFilterProvider, (previous, next) {
      if (previous != next && _isSelectionMode) {
        _exitSelectionMode();
      }
    });

    return documentsAsync.when(
      data: (documents) {
        if (documents.isEmpty) {
          if (_isSelectionMode || _selectedIds.isNotEmpty) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _exitSelectionMode();
            });
          }
          return _buildEmptyState(context, ref, theme, filter);
        }
        final visibleDocuments = filterAndSortDocuments(
          documents,
          query: searchQuery,
          sortOption: sortOption,
        );
        return _buildDocumentGrid(
          context,
          ref,
          theme,
          filter,
          totalCount: documents.length,
          documents: visibleDocuments,
          searchQuery: searchQuery,
        );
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
      body: SafeArea(
        top: false,
        child: Center(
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
      ),
    );
  }

  Widget _buildDocumentGrid(
    BuildContext context,
    WidgetRef ref,
    ReaderThemeData theme,
    LibraryFilterState filter, {
    required int totalCount,
    required List<DocumentEntry> documents,
    required String searchQuery,
  }) {
    final title = switch (filter.category) {
      LibraryFilterCategory.all => 'All Documents',
      LibraryFilterCategory.completed => 'Completed',
      LibraryFilterCategory.shelf => filter.shelfName ?? 'Shelf',
    };
    final isShelf =
        filter.category == LibraryFilterCategory.shelf &&
        filter.shelfId != null;
    final selectedDocs = documents
        .where((doc) => _selectedIds.contains(doc.id))
        .toList(growable: false);
    final allSelected =
        documents.isNotEmpty && selectedDocs.length == documents.length;
    final allSelectedCompleted =
        selectedDocs.isNotEmpty && selectedDocs.every((doc) => doc.isCompleted);

    final mediaPadding = MediaQuery.paddingOf(context);

    return PopScope(
      canPop: !_isSelectionMode,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _isSelectionMode) {
          _exitSelectionMode();
        }
      },
      child: Focus(
        focusNode: _gridFocusNode,
        onKeyEvent: (node, event) {
          if (_isSelectionMode &&
              event is KeyDownEvent &&
              event.logicalKey == LogicalKeyboardKey.escape) {
            _exitSelectionMode();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: Scaffold(
          backgroundColor: Colors.transparent,
          body: Padding(
            padding: EdgeInsets.fromLTRB(
              Spacing.lg + mediaPadding.left,
              Spacing.md + mediaPadding.top,
              Spacing.lg + mediaPadding.right,
              Spacing.md,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                LibraryToolbar(
                  title: title,
                  totalCount: totalCount,
                  filteredCount: documents.length,
                  filter: filter,
                  isSelectionMode: _isSelectionMode,
                  selectedCount: selectedDocs.length,
                  allSelected: allSelected,
                  allSelectedCompleted: allSelectedCompleted,
                  onToggleSelectAll: () => _toggleSelectAll(documents),
                  onAddToCollection: () =>
                      _openBatchAddToCollectionDialog(context, selectedDocs),
                  onToggleMarkCompleted: () => _toggleMarkSelectedCompleted(
                    context,
                    selectedDocs,
                    markCompleted: !allSelectedCompleted,
                  ),
                  onDeleteSelected: () =>
                      _confirmAndDeleteSelectedDocuments(context, selectedDocs),
                  onCancelSelection: _exitSelectionMode,
                  onImportDocuments: () =>
                      _importDocuments(context, ref, shelfId: filter.shelfId),
                  onOpenAddFromLibrary: () {
                    if (filter.shelfId != null) {
                      _openAddFromLibraryDialog(
                        context,
                        ref,
                        filter.shelfId!,
                        filter.shelfName ?? 'Shelf',
                      );
                    }
                  },
                  onOpenMarkCompleted: () =>
                      _openMarkCompletedDialog(context, ref),
                ),
                const SizedBox(height: Spacing.md),
                if (documents.isEmpty)
                  Expanded(
                    child: _buildEmptySearchState(
                      ref: ref,
                      theme: theme,
                      query: searchQuery,
                    ),
                  )
                else
                  // Responsive Card Grid (adapts aspect ratio for large system text scaling)
                  Expanded(
                    child: LayoutBuilder(
                      builder: (context, gridConstraints) {
                        final textScale = MediaQuery.textScalerOf(context)
                            .scale(1.0)
                            .clamp(1.0, 2.2);
                        const baseAspect = 0.46;
                        // Extra vertical room for scaled title/author/progress text
                        final scaledAspect =
                            (baseAspect / (1.0 + (textScale - 1.0) * 0.45))
                                .clamp(0.28, baseAspect);
                        return GridView.builder(
                          padding: EdgeInsets.only(
                            bottom: Spacing.xl + mediaPadding.bottom,
                          ),
                          gridDelegate:
                              SliverGridDelegateWithMaxCrossAxisExtent(
                                maxCrossAxisExtent: 180,
                                childAspectRatio: scaledAspect,
                                crossAxisSpacing: Spacing.md,
                                mainAxisSpacing: Spacing.md,
                              ),
                          itemCount: documents.length,
                          itemBuilder: (context, index) {
                        final doc = documents[index];
                        final isSelected =
                            _isSelectionMode && _selectedIds.contains(doc.id);
                        return BookCard(
                          key: ValueKey(doc.id),
                          document: doc,
                          shelfName: isShelf ? filter.shelfName : null,
                          isSelectionMode: _isSelectionMode,
                          isSelected: isSelected,
                          onLongPressSelect: () =>
                              _enterSelectionMode(doc.id),
                          onToggleSelect: () =>
                              _toggleDocumentSelection(doc.id),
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
                                builder: (context) =>
                                    ReaderScreen(document: doc),
                              ),
                            );
                          },
                        );
                      },
                    );
                  },
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildEmptySearchState({
    required WidgetRef ref,
    required ReaderThemeData theme,
    required String query,
  }) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          PhosphorIcon(
            PhosphorIconsLight.magnifyingGlass,
            size: 52,
            color: theme.textMuted,
          ),
          const SizedBox(height: Spacing.md),
          Text(
            'No matching documents',
            style: AppTypography.largeTitle.copyWith(color: theme.textPrimary),
          ),
          const SizedBox(height: Spacing.xs),
          Text(
            'No books matched "${query.trim()}".',
            style: AppTypography.body.copyWith(color: theme.textMuted),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: Spacing.lg),
          FilledButton.tonalIcon(
            onPressed: () =>
                ref.read(librarySearchQueryProvider.notifier).clear(),
            icon: const PhosphorIcon(PhosphorIconsLight.x, size: 16),
            label: const Text('Clear search'),
            style: FilledButton.styleFrom(
              backgroundColor: theme.accent.withValues(alpha: 0.15),
              foregroundColor: theme.accent,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(Radii.sm),
              ),
            ),
          ),
        ],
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
      try {
        final activeTtsDocId = ref.read(ttsSessionProvider).activeDocument?.id;
        if (activeTtsDocId == doc.id) {
          await ref.read(ttsSessionProvider.notifier).stopSession();
        }
      } catch (_) {}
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

  Future<void> _confirmAndDeleteSelectedDocuments(
    BuildContext context,
    List<DocumentEntry> selectedDocs,
  ) async {
    if (selectedDocs.isEmpty) return;
    final count = selectedDocs.length;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(
          count == 1
              ? 'Remove 1 Book from Library?'
              : 'Remove $count Books from Library?',
        ),
        content: Text(
          count == 1
              ? 'Remove "${selectedDocs.first.title}" from Kawi? This will '
                    'permanently delete the imported book copy and all of its '
                    'reading progress, bookmarks, and highlights.'
              : 'Remove $count books from Kawi? This will permanently delete '
                    'their imported book copies and all of their reading '
                    'progress, bookmarks, and highlights.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text('Delete ($count)'),
          ),
        ],
      ),
    );

    if (confirmed != true) return;

    try {
      final selectedIds = selectedDocs.map((d) => d.id).toSet();
      try {
        final activeTtsDocId = ref.read(ttsSessionProvider).activeDocument?.id;
        if (activeTtsDocId != null && selectedIds.contains(activeTtsDocId)) {
          await ref.read(ttsSessionProvider.notifier).stopSession();
        }
      } catch (_) {}
      await ref.read(ingestionServiceProvider).deleteDocuments(selectedDocs);
      if (mounted) {
        _exitSelectionMode();
      }
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Removed $count book${count == 1 ? '' : 's'} from Library',
            ),
          ),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to remove selected documents: $e')),
        );
      }
    }
  }

  Future<void> _toggleMarkSelectedCompleted(
    BuildContext context,
    List<DocumentEntry> selectedDocs, {
    required bool markCompleted,
  }) async {
    if (selectedDocs.isEmpty) return;
    final count = selectedDocs.length;
    final ids = selectedDocs.map((d) => d.id);
    try {
      final db = ref.read(databaseProvider);
      if (markCompleted) {
        await db.markDocumentsAsCompleted(ids);
      } else {
        await db.markDocumentsAsIncomplete(ids);
      }
      if (mounted) {
        _exitSelectionMode();
      }
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              markCompleted
                  ? 'Marked $count book${count == 1 ? '' : 's'} as completed'
                  : 'Marked $count book${count == 1 ? '' : 's'} as incomplete',
            ),
          ),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to update completion status: $e')),
        );
      }
    }
  }

  Future<void> _openBatchAddToCollectionDialog(
    BuildContext context,
    List<DocumentEntry> selectedDocs,
  ) async {
    if (selectedDocs.isEmpty) return;
    final targetShelf = await showDialog<Shelf>(
      context: context,
      builder: (_) => _BatchAddToCollectionDialog(
        selectedCount: selectedDocs.length,
      ),
    );
    if (targetShelf == null) return;

    try {
      final db = ref.read(databaseProvider);
      await db.addDocumentsToShelf(
        selectedDocs.map((d) => d.id),
        targetShelf.id,
      );
      final count = selectedDocs.length;
      if (mounted) {
        _exitSelectionMode();
      }
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Added $count book${count == 1 ? '' : 's'} to ${targetShelf.name}',
            ),
          ),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to add to collection: $e')),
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

class _BatchAddToCollectionDialog extends ConsumerStatefulWidget {
  const _BatchAddToCollectionDialog({required this.selectedCount});

  final int selectedCount;

  @override
  ConsumerState<_BatchAddToCollectionDialog> createState() =>
      _BatchAddToCollectionDialogState();
}

class _BatchAddToCollectionDialogState
    extends ConsumerState<_BatchAddToCollectionDialog> {
  final TextEditingController _newShelfController = TextEditingController();
  bool _isCreating = false;

  @override
  void dispose() {
    _newShelfController.dispose();
    super.dispose();
  }

  Future<void> _createAndSelectShelf() async {
    if (_isCreating) return;
    final name = _newShelfController.text.trim();
    if (name.isEmpty) return;

    setState(() => _isCreating = true);
    try {
      final db = ref.read(databaseProvider);
      final id = 'shelf_${DateTime.now().millisecondsSinceEpoch}';
      await db.insertShelf(
        ShelvesCompanion.insert(
          id: id,
          name: name,
          createdAt: DateTime.now(),
        ),
      );
      final created = Shelf(
        id: id,
        name: name,
        createdAt: DateTime.now(),
      );
      if (mounted) {
        Navigator.of(context).pop(created);
      }
    } catch (_) {
      if (mounted) {
        setState(() => _isCreating = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = ReaderTheme.of(context);
    final shelvesAsync = ref.watch(shelvesStreamProvider);

    return Dialog(
      backgroundColor: theme.bgCard,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Radii.md),
        side: BorderSide(color: theme.borderSubtle),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420, maxHeight: 500),
        child: Padding(
          padding: const EdgeInsets.all(Spacing.lg),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  PhosphorIcon(
                    PhosphorIconsLight.folderPlus,
                    size: 22,
                    color: theme.accent,
                  ),
                  const SizedBox(width: Spacing.xs),
                  Expanded(
                    child: Text(
                      'Add ${widget.selectedCount} Book${widget.selectedCount == 1 ? '' : 's'} to Collection',
                      style: AppTypography.headline.copyWith(
                        color: theme.textPrimary,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Close',
                    icon: PhosphorIcon(
                      PhosphorIconsLight.x,
                      size: 18,
                      color: theme.textMuted,
                    ),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: Spacing.sm),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const Key('batch_new_collection_field'),
                      controller: _newShelfController,
                      maxLength: 48,
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => _createAndSelectShelf(),
                      style: AppTypography.body.copyWith(
                        color: theme.textPrimary,
                      ),
                      decoration: InputDecoration(
                        hintText: 'New collection name...',
                        hintStyle: AppTypography.micro.copyWith(
                          color: theme.textMuted,
                        ),
                        counterText: '',
                        isDense: true,
                        filled: true,
                        fillColor: theme.bgCanvas,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: Spacing.sm,
                          vertical: Spacing.xs,
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(Radii.sm),
                          borderSide: BorderSide(color: theme.borderSubtle),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(Radii.sm),
                          borderSide: BorderSide(color: theme.accent),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: Spacing.xs),
                  ValueListenableBuilder<TextEditingValue>(
                    valueListenable: _newShelfController,
                    builder: (context, value, _) {
                      final canCreate =
                          value.text.trim().isNotEmpty && !_isCreating;
                      return FilledButton(
                        key: const Key('batch_create_collection_button'),
                        onPressed: canCreate ? _createAndSelectShelf : null,
                        style: FilledButton.styleFrom(
                          backgroundColor: theme.accent,
                          foregroundColor: theme.isDark
                              ? Colors.black
                              : Colors.white,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(Radii.sm),
                          ),
                        ),
                        child: const Text('Create'),
                      );
                    },
                  ),
                ],
              ),
              const SizedBox(height: Spacing.md),
              Flexible(
                child: shelvesAsync.when(
                  data: (shelves) {
                    if (shelves.isEmpty) {
                      return Padding(
                        padding: const EdgeInsets.symmetric(
                          vertical: Spacing.md,
                        ),
                        child: Text(
                          'No collections yet. Create one above to add your selected books.',
                          style: AppTypography.micro.copyWith(
                            color: theme.textMuted,
                          ),
                          textAlign: TextAlign.center,
                        ),
                      );
                    }
                    return ListView.separated(
                      shrinkWrap: true,
                      itemCount: shelves.length,
                      separatorBuilder: (_, _) =>
                          Divider(height: 1, color: theme.borderSubtle),
                      itemBuilder: (context, index) {
                        final shelf = shelves[index];
                        return ListTile(
                          key: ValueKey('batch_collection_option_${shelf.id}'),
                          dense: true,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(Radii.sm),
                          ),
                          leading: PhosphorIcon(
                            PhosphorIconsLight.folder,
                            size: 18,
                            color: theme.accent,
                          ),
                          title: Text(
                            shelf.name,
                            style: AppTypography.body.copyWith(
                              color: theme.textPrimary,
                            ),
                          ),
                          onTap: () => Navigator.of(context).pop(shelf),
                        );
                      },
                    );
                  },
                  loading: () => Center(
                    child: CircularProgressIndicator(color: theme.accent),
                  ),
                  error: (error, _) => Text(
                    'Failed to load collections: $error',
                    style: AppTypography.micro.copyWith(color: theme.textMuted),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
