import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:phosphoricons_flutter/phosphoricons_flutter.dart';

import '../../../core/database/app_database.dart';
import '../../../core/database/database_provider.dart';
import '../../../core/theme/reader_theme.dart';
import '../../../core/theme/spacing.dart';
import '../../../core/theme/typography.dart';
import '../../../shared/widgets/inset_grouped_card.dart';
import '../providers/library_provider.dart';

class SidebarWidget extends ConsumerWidget {
  const SidebarWidget({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = ReaderTheme.of(context);
    final activeFilter = ref.watch(libraryFilterProvider);
    final shelvesAsync = ref.watch(shelvesStreamProvider);

    return Container(
      width: 240,
      decoration: BoxDecoration(
        color: theme.bgCanvas,
        border: Border(right: BorderSide(color: theme.borderSubtle)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(Spacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: Spacing.lg),
            Text(
              'LIBRARY',
              style: AppTypography.sectionHeader.copyWith(
                color: theme.textMuted,
              ),
            ),
            const SizedBox(height: Spacing.xs),
            InsetGroupedCard(
              padding: const EdgeInsets.symmetric(vertical: Spacing.xxs),
              child: Column(
                children: [
                  _SidebarRow(
                    icon: PhosphorIconsLight.books,
                    label: 'All Documents',
                    isSelected:
                        activeFilter.category == LibraryFilterCategory.all,
                    onTap: () {
                      ref
                          .read(libraryFilterProvider.notifier)
                          .setFilter(LibraryFilterState.all);
                    },
                  ),
                  _SidebarRow(
                    icon: PhosphorIconsLight.bookOpen,
                    label: 'Currently Reading',
                    isSelected:
                        activeFilter.category == LibraryFilterCategory.reading,
                    onTap: () {
                      ref
                          .read(libraryFilterProvider.notifier)
                          .setFilter(LibraryFilterState.reading);
                    },
                  ),
                  _SidebarRow(
                    icon: PhosphorIconsLight.checkCircle,
                    label: 'Completed',
                    isSelected:
                        activeFilter.category ==
                        LibraryFilterCategory.completed,
                    onTap: () {
                      ref
                          .read(libraryFilterProvider.notifier)
                          .setFilter(LibraryFilterState.completed);
                    },
                  ),
                ],
              ),
            ),
            const SizedBox(height: Spacing.lg),
            Text(
              'COLLECTIONS',
              style: AppTypography.sectionHeader.copyWith(
                color: theme.textMuted,
              ),
            ),
            const SizedBox(height: Spacing.xs),
            Expanded(
              child: InsetGroupedCard(
                padding: const EdgeInsets.symmetric(vertical: Spacing.xxs),
                child: ListView(
                  padding: EdgeInsets.zero,
                  children: [
                    shelvesAsync.when(
                      data: (shelves) {
                        return Column(
                          children: [
                            for (final shelf in shelves)
                              _SidebarRow(
                                icon: PhosphorIconsLight.folder,
                                label: shelf.name,
                                isSelected:
                                    activeFilter.category ==
                                        LibraryFilterCategory.shelf &&
                                    activeFilter.shelfId == shelf.id,
                                onTap: () {
                                  ref
                                      .read(libraryFilterProvider.notifier)
                                      .setFilter(
                                        LibraryFilterState.shelf(
                                          shelf.id,
                                          shelf.name,
                                        ),
                                      );
                                },
                                onSecondaryTapUp: (details) =>
                                    _showShelfContextMenu(
                                      context,
                                      ref,
                                      shelf,
                                      details.globalPosition,
                                      theme,
                                    ),
                                onLongPressStart: (details) {
                                  HapticFeedback.mediumImpact();
                                  _showShelfContextMenu(
                                    context,
                                    ref,
                                    shelf,
                                    details.globalPosition,
                                    theme,
                                  );
                                },
                              ),
                          ],
                        );
                      },
                      loading: () => const SizedBox.shrink(),
                      error: (_, _) => const SizedBox.shrink(),
                    ),
                    _SidebarRow(
                      icon: PhosphorIconsLight.plus,
                      label: 'New Shelf',
                      onTap: () => _showCreateShelfDialog(context, ref),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _showShelfContextMenu(
    BuildContext context,
    WidgetRef ref,
    Shelf shelf,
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
        PopupMenuItem<String>(
          value: 'rename',
          child: Row(
            children: [
              PhosphorIcon(
                PhosphorIconsLight.pencilSimple,
                size: 16,
                color: theme.textPrimary,
              ),
              const SizedBox(width: Spacing.xs),
              Flexible(
                child: Text(
                  'Rename',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.body.copyWith(
                    color: theme.textPrimary,
                    fontSize: 13,
                  ),
                ),
              ),
            ],
          ),
        ),
        PopupMenuItem<String>(
          value: 'delete',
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
                  'Delete',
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
      if (!context.mounted) return;
      if (value == 'rename') {
        _showRenameShelfDialog(context, ref, shelf);
      } else if (value == 'delete') {
        _confirmDeleteShelf(context, ref, shelf);
      }
    });
  }

  void _showCreateShelfDialog(BuildContext context, WidgetRef ref) {
    showDialog<void>(
      context: context,
      builder: (_) => _ShelfNameDialog(
        title: 'New Shelf',
        confirmLabel: 'Create',
        onSubmit: (name) async {
          final db = ref.read(databaseProvider);
          final id = 'shelf_${DateTime.now().millisecondsSinceEpoch}';
          await db.insertShelf(
            ShelvesCompanion.insert(
              id: id,
              name: name,
              createdAt: DateTime.now(),
            ),
          );
          ref
              .read(libraryFilterProvider.notifier)
              .setFilter(LibraryFilterState.shelf(id, name));
        },
      ),
    );
  }

  void _showRenameShelfDialog(
    BuildContext context,
    WidgetRef ref,
    Shelf shelf,
  ) {
    showDialog<void>(
      context: context,
      builder: (_) => _ShelfNameDialog(
        title: 'Rename Shelf',
        confirmLabel: 'Save',
        initialName: shelf.name,
        onSubmit: (newName) async {
          final db = ref.read(databaseProvider);
          await db.renameShelf(shelf.id, newName);
          final activeFilter = ref.read(libraryFilterProvider);
          if (activeFilter.category == LibraryFilterCategory.shelf &&
              activeFilter.shelfId == shelf.id) {
            ref
                .read(libraryFilterProvider.notifier)
                .setFilter(LibraryFilterState.shelf(shelf.id, newName));
          }
        },
      ),
    );
  }

  void _confirmDeleteShelf(
    BuildContext context,
    WidgetRef ref,
    Shelf shelf,
  ) {
    final theme = ReaderTheme.of(context);
    showDialog<void>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          backgroundColor: theme.bgCard,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(Radii.md),
            side: BorderSide(color: theme.borderSubtle),
          ),
          title: Text(
            'Delete Shelf?',
            style: AppTypography.headline.copyWith(color: theme.textPrimary),
          ),
          content: SizedBox(
            width: 320,
            child: Text(
              'Delete "${shelf.name}"? Books in this shelf will remain in your library.',
              style: AppTypography.body.copyWith(color: theme.textPrimary),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text('Cancel', style: TextStyle(color: theme.textMuted)),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Colors.redAccent,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(Radii.sm),
                ),
              ),
              onPressed: () async {
                final activeFilter = ref.read(libraryFilterProvider);
                final db = ref.read(databaseProvider);
                await db.deleteShelf(shelf.id);
                if (activeFilter.category == LibraryFilterCategory.shelf &&
                    activeFilter.shelfId == shelf.id) {
                  ref
                      .read(libraryFilterProvider.notifier)
                      .setFilter(LibraryFilterState.all);
                }
                if (dialogContext.mounted) {
                  Navigator.of(dialogContext).pop();
                }
              },
              child: const Text('Delete'),
            ),
          ],
        );
      },
    );
  }
}

class _ShelfNameDialog extends StatefulWidget {
  const _ShelfNameDialog({
    required this.title,
    required this.confirmLabel,
    required this.onSubmit,
    this.initialName,
  });

  final String title;
  final String confirmLabel;
  final String? initialName;
  final Future<void> Function(String name) onSubmit;

  @override
  State<_ShelfNameDialog> createState() => _ShelfNameDialogState();
}

class _ShelfNameDialogState extends State<_ShelfNameDialog> {
  late final TextEditingController _controller;
  bool _isSubmitting = false;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialName ?? '';
    _controller = TextEditingController(text: initial);
    if (initial.isNotEmpty) {
      _controller.selection = TextSelection(
        baseOffset: 0,
        extentOffset: initial.length,
      );
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_isSubmitting) return;
    final name = _controller.text.trim();
    if (name.isEmpty) return;

    setState(() => _isSubmitting = true);
    try {
      await widget.onSubmit(name);
      if (mounted) {
        Navigator.of(context).pop();
      }
    } catch (_) {
      if (mounted) {
        setState(() => _isSubmitting = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = ReaderTheme.of(context);

    return RepaintBoundary(
      child: AlertDialog(
        backgroundColor: theme.bgCard,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Radii.md),
          side: BorderSide(color: theme.borderSubtle),
        ),
        title: Text(
          widget.title,
          style: AppTypography.headline.copyWith(color: theme.textPrimary),
        ),
        content: SizedBox(
          width: 320,
          child: TextField(
            controller: _controller,
            autofocus: true,
            maxLength: 48,
            maxLines: 1,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _submit(),
            decoration: InputDecoration(
              hintText: 'Shelf name (e.g. Science Fiction)',
              hintStyle: TextStyle(color: theme.textMuted),
              enabledBorder: UnderlineInputBorder(
                borderSide: BorderSide(color: theme.borderSubtle),
              ),
              focusedBorder: UnderlineInputBorder(
                borderSide: BorderSide(color: theme.accent),
              ),
            ),
            style: TextStyle(color: theme.textPrimary),
          ),
        ),
        actions: [
          TextButton(
            onPressed: _isSubmitting ? null : () => Navigator.of(context).pop(),
            child: Text('Cancel', style: TextStyle(color: theme.textMuted)),
          ),
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: _controller,
            builder: (context, value, _) {
              final canSubmit = value.text.trim().isNotEmpty && !_isSubmitting;
              return FilledButton(
                onPressed: canSubmit ? _submit : null,
                style: FilledButton.styleFrom(
                  backgroundColor: theme.accent,
                  foregroundColor: theme.isDark ? Colors.black : Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(Radii.sm),
                  ),
                ),
                child: Text(widget.confirmLabel),
              );
            },
          ),
        ],
      ),
    );
  }
}

class _SidebarRow extends StatelessWidget {
  const _SidebarRow({
    required this.icon,
    required this.label,
    this.isSelected = false,
    this.onTap,
    this.onSecondaryTapUp,
    this.onLongPressStart,
  });

  final IconData icon;
  final String label;
  final bool isSelected;
  final VoidCallback? onTap;
  final GestureTapUpCallback? onSecondaryTapUp;
  final GestureLongPressStartCallback? onLongPressStart;

  @override
  Widget build(BuildContext context) {
    final theme = ReaderTheme.of(context);
    return Material(
      color: isSelected
          ? theme.accent.withValues(alpha: 0.1)
          : Colors.transparent,
      borderRadius: BorderRadius.circular(Radii.sm),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onLongPressStart: onLongPressStart,
        child: InkWell(
          borderRadius: BorderRadius.circular(Radii.sm),
          hoverColor: theme.hoverOverlay,
          onTap: onTap,
          onSecondaryTapUp: onSecondaryTapUp,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Spacing.sm,
              vertical: Spacing.xs,
            ),
            child: Row(
              children: [
                PhosphorIcon(
                  icon,
                  size: 18,
                  color: isSelected ? theme.accent : theme.textMuted,
                ),
                const SizedBox(width: Spacing.xs),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.body.copyWith(
                      color: isSelected ? theme.accent : theme.textPrimary,
                      fontWeight:
                          isSelected ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
