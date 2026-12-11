import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:phosphoricons_flutter/phosphoricons_flutter.dart';

import '../../../core/theme/reader_theme.dart';
import '../../../core/theme/spacing.dart';
import '../../../core/theme/typography.dart';
import '../providers/library_provider.dart';

/// Responsive library header toolbar with section title, item count, search
/// input (collapsible on `< 600px` viewports), sort selector, and contextual
/// library actions.
const double _kToolbarControlHeight = 36;

class LibraryToolbar extends ConsumerStatefulWidget {
  const LibraryToolbar({
    super.key,
    required this.title,
    required this.totalCount,
    required this.filteredCount,
    required this.filter,
    required this.onImportDocuments,
    required this.onOpenAddFromLibrary,
    required this.onOpenMarkCompleted,
    this.isSelectionMode = false,
    this.selectedCount = 0,
    this.allSelected = false,
    this.allSelectedCompleted = false,
    this.onToggleSelectAll,
    this.onAddToCollection,
    this.onToggleMarkCompleted,
    this.onDeleteSelected,
    this.onCancelSelection,
  });

  final String title;
  final int totalCount;
  final int filteredCount;
  final LibraryFilterState filter;
  final VoidCallback onImportDocuments;
  final VoidCallback onOpenAddFromLibrary;
  final VoidCallback onOpenMarkCompleted;
  final bool isSelectionMode;
  final int selectedCount;
  final bool allSelected;
  final bool allSelectedCompleted;
  final VoidCallback? onToggleSelectAll;
  final VoidCallback? onAddToCollection;
  final VoidCallback? onToggleMarkCompleted;
  final VoidCallback? onDeleteSelected;
  final VoidCallback? onCancelSelection;

  @override
  ConsumerState<LibraryToolbar> createState() => _LibraryToolbarState();
}

class _LibraryToolbarState extends ConsumerState<LibraryToolbar> {
  late final TextEditingController _searchController;
  late final FocusNode _searchFocusNode;
  bool _isSearchExpanded = false;

  @override
  void initState() {
    super.initState();
    final initialQuery = ref.read(librarySearchQueryProvider);
    _searchController = TextEditingController(text: initialQuery);
    _searchFocusNode = FocusNode();
    _isSearchExpanded = initialQuery.isNotEmpty;
  }

  @override
  void dispose() {
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  void _clearSearch() {
    _searchController.clear();
    ref.read(librarySearchQueryProvider.notifier).clear();
  }

  void _toggleMobileSearch() {
    setState(() {
      _isSearchExpanded = !_isSearchExpanded;
    });
    if (_isSearchExpanded) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _searchFocusNode.requestFocus();
        }
      });
    } else {
      _clearSearch();
      _searchFocusNode.unfocus();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = ReaderTheme.of(context);
    final query = ref.watch(librarySearchQueryProvider);
    final sortOption = ref.watch(librarySortProvider);

    ref.listen<String>(librarySearchQueryProvider, (previous, next) {
      if (_searchController.text != next) {
        _searchController.value = TextEditingValue(
          text: next,
          selection: TextSelection.collapsed(offset: next.length),
        );
      }
      if (next.isNotEmpty && !_isSearchExpanded) {
        setState(() => _isSearchExpanded = true);
      }
    });

    final hasQuery = query.trim().isNotEmpty;
    final countText = hasQuery
        ? '(${widget.filteredCount} of ${widget.totalCount})'
        : '(${widget.totalCount})';

    return LayoutBuilder(
      builder: (context, constraints) {
        final isNarrow = constraints.maxWidth < 600;

        if (widget.isSelectionMode) {
          return _SelectionActionBar(
            selectedCount: widget.selectedCount,
            allSelected: widget.allSelected,
            allSelectedCompleted: widget.allSelectedCompleted,
            compact: isNarrow,
            theme: theme,
            onToggleSelectAll: widget.onToggleSelectAll,
            onAddToCollection: widget.onAddToCollection,
            onToggleMarkCompleted: widget.onToggleMarkCompleted,
            onDeleteSelected: widget.onDeleteSelected,
            onCancelSelection: widget.onCancelSelection,
          );
        }

        if (isNarrow) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: _TitleAndCount(
                      title: widget.title,
                      countText: countText,
                      theme: theme,
                    ),
                  ),
                  _SearchToggleButton(
                    isActive: hasQuery || _isSearchExpanded,
                    theme: theme,
                    onPressed: _toggleMobileSearch,
                  ),
                  const SizedBox(width: Spacing.xxs),
                  _SortMenuButton(
                    sortOption: sortOption,
                    compact: true,
                    theme: theme,
                    onSelected: (option) => ref
                        .read(librarySortProvider.notifier)
                        .setSortOption(option),
                  ),
                  const SizedBox(width: Spacing.xxs),
                  _buildPrimaryActions(theme, compact: true),
                ],
              ),
              if (_isSearchExpanded || hasQuery) ...[
                const SizedBox(height: Spacing.xs),
                _SearchField(
                  controller: _searchController,
                  focusNode: _searchFocusNode,
                  hasQuery: hasQuery,
                  theme: theme,
                  onChanged: (value) => ref
                      .read(librarySearchQueryProvider.notifier)
                      .setQuery(value),
                  onClear: _clearSearch,
                ),
              ],
            ],
          );
        }

        return SizedBox(
          width: double.infinity,
          child: Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: Spacing.sm,
            runSpacing: Spacing.xs,
            children: [
              _TitleAndCount(
                title: widget.title,
                countText: countText,
                theme: theme,
              ),
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: Spacing.xs,
                runSpacing: Spacing.xs,
                children: [
                  SizedBox(
                    width: constraints.maxWidth >= 820 ? 240 : 190,
                    child: _SearchField(
                      controller: _searchController,
                      focusNode: _searchFocusNode,
                      hasQuery: hasQuery,
                      theme: theme,
                      onChanged: (value) => ref
                          .read(librarySearchQueryProvider.notifier)
                          .setQuery(value),
                      onClear: _clearSearch,
                    ),
                  ),
                  _SortMenuButton(
                    sortOption: sortOption,
                    compact: false,
                    theme: theme,
                    onSelected: (option) => ref
                        .read(librarySortProvider.notifier)
                        .setSortOption(option),
                  ),
                  _buildPrimaryActions(theme, compact: false),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildPrimaryActions(ReaderThemeData theme, {required bool compact}) {
    final isShelf =
        widget.filter.category == LibraryFilterCategory.shelf &&
        widget.filter.shelfId != null;
    final isCompleted =
        widget.filter.category == LibraryFilterCategory.completed;

    final buttonStyle = FilledButton.styleFrom(
      backgroundColor: theme.accent.withValues(alpha: 0.15),
      foregroundColor: theme.accent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Radii.sm),
      ),
      padding: EdgeInsets.symmetric(
        horizontal: compact ? Spacing.sm : Spacing.md,
      ),
      minimumSize: const Size(0, _kToolbarControlHeight),
      fixedSize: const Size.fromHeight(_kToolbarControlHeight),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.standard,
    );

    if (isShelf) {
      if (compact) {
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              tooltip: 'Add from Library',
              onPressed: widget.onOpenAddFromLibrary,
              icon: PhosphorIcon(
                PhosphorIconsLight.books,
                size: 18,
                color: theme.accent,
              ),
            ),
            IconButton(
              tooltip: 'Import from Disk',
              onPressed: widget.onImportDocuments,
              icon: PhosphorIcon(
                PhosphorIconsLight.folderSimplePlus,
                size: 18,
                color: theme.accent,
              ),
            ),
          ],
        );
      }
      return Wrap(
        spacing: Spacing.xs,
        runSpacing: Spacing.xs,
        children: [
          FilledButton.tonalIcon(
            onPressed: widget.onOpenAddFromLibrary,
            icon: const PhosphorIcon(PhosphorIconsLight.books, size: 16),
            label: const Text('Add from Library'),
            style: buttonStyle,
          ),
          FilledButton.tonalIcon(
            onPressed: widget.onImportDocuments,
            icon: const PhosphorIcon(
              PhosphorIconsLight.folderSimplePlus,
              size: 16,
            ),
            label: const Text('Import from Disk'),
            style: buttonStyle,
          ),
        ],
      );
    }

    if (isCompleted) {
      if (compact) {
        return IconButton(
          tooltip: 'Mark Completed',
          onPressed: widget.onOpenMarkCompleted,
          icon: PhosphorIcon(
            PhosphorIconsLight.checkCircle,
            size: 18,
            color: theme.accent,
          ),
        );
      }
      return FilledButton.tonalIcon(
        onPressed: widget.onOpenMarkCompleted,
        icon: const PhosphorIcon(PhosphorIconsLight.checkCircle, size: 16),
        label: const Text('Mark Completed'),
        style: buttonStyle,
      );
    }

    if (compact) {
      return IconButton(
        tooltip: 'Import',
        onPressed: widget.onImportDocuments,
        icon: PhosphorIcon(
          PhosphorIconsLight.folderSimplePlus,
          size: 18,
          color: theme.accent,
        ),
      );
    }

    return FilledButton.tonalIcon(
      onPressed: widget.onImportDocuments,
      icon: const PhosphorIcon(PhosphorIconsLight.folderSimplePlus, size: 16),
      label: const Text('Import'),
      style: buttonStyle,
    );
  }
}

class _TitleAndCount extends StatelessWidget {
  const _TitleAndCount({
    required this.title,
    required this.countText,
    required this.theme,
  });

  final String title;
  final String countText;
  final ReaderThemeData theme;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppTypography.headline.copyWith(color: theme.textPrimary),
          ),
        ),
        const SizedBox(width: Spacing.xs),
        Text(
          countText,
          style: AppTypography.headline.copyWith(color: theme.textMuted),
        ),
      ],
    );
  }
}

class _SearchToggleButton extends StatelessWidget {
  const _SearchToggleButton({
    required this.isActive,
    required this.theme,
    required this.onPressed,
  });

  final bool isActive;
  final ReaderThemeData theme;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      key: const Key('library_search_toggle_button'),
      tooltip: isActive ? 'Hide search' : 'Search library',
      onPressed: onPressed,
      icon: PhosphorIcon(
        PhosphorIconsLight.magnifyingGlass,
        size: 18,
        color: isActive ? theme.accent : theme.textMuted,
      ),
    );
  }
}

class _SearchField extends StatelessWidget {
  const _SearchField({
    required this.controller,
    required this.focusNode,
    required this.hasQuery,
    required this.theme,
    required this.onChanged,
    required this.onClear,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final bool hasQuery;
  final ReaderThemeData theme;
  final ValueChanged<String> onChanged;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 36,
      child: TextField(
        key: const Key('library_search_field'),
        controller: controller,
        focusNode: focusNode,
        onChanged: onChanged,
        textInputAction: TextInputAction.search,
        style: AppTypography.body.copyWith(
          color: theme.textPrimary,
          fontSize: 13,
        ),
        decoration: InputDecoration(
          hintText: 'Search title, author, format...',
          hintStyle: AppTypography.micro.copyWith(
            color: theme.textMuted,
            fontSize: 12,
          ),
          isDense: true,
          filled: true,
          fillColor: theme.bgCard,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: Spacing.sm,
            vertical: 8,
          ),
          prefixIcon: Padding(
            padding: const EdgeInsets.only(left: 10, right: 6),
            child: PhosphorIcon(
              PhosphorIconsLight.magnifyingGlass,
              size: 15,
              color: theme.textMuted,
            ),
          ),
          prefixIconConstraints: const BoxConstraints(
            minWidth: 32,
            minHeight: 32,
          ),
          suffixIcon: hasQuery
              ? IconButton(
                  key: const Key('library_search_clear_button'),
                  tooltip: 'Clear search',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  icon: PhosphorIcon(
                    PhosphorIconsLight.x,
                    size: 14,
                    color: theme.textMuted,
                  ),
                  onPressed: onClear,
                )
              : null,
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
    );
  }
}

class _SortMenuButton extends StatelessWidget {
  const _SortMenuButton({
    required this.sortOption,
    required this.compact,
    required this.theme,
    required this.onSelected,
  });

  final LibrarySortOption sortOption;
  final bool compact;
  final ReaderThemeData theme;
  final ValueChanged<LibrarySortOption> onSelected;

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<LibrarySortOption>(
      key: const Key('library_sort_button'),
      tooltip: 'Sort: ${sortOption.label}',
      color: theme.bgCard,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Radii.sm),
        side: BorderSide(color: theme.borderSubtle),
      ),
      initialValue: sortOption,
      onSelected: onSelected,
      itemBuilder: (context) => LibrarySortOption.values.map((option) {
        final isSelected = option == sortOption;
        return PopupMenuItem<LibrarySortOption>(
          value: option,
          child: Row(
            children: [
              SizedBox(
                width: 18,
                child: isSelected
                    ? PhosphorIcon(
                        PhosphorIconsBold.check,
                        size: 14,
                        color: theme.accent,
                      )
                    : null,
              ),
              const SizedBox(width: Spacing.xs),
              Text(
                option.label,
                style: AppTypography.body.copyWith(
                  color: isSelected ? theme.accent : theme.textPrimary,
                  fontSize: 13,
                  fontWeight: isSelected ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ],
          ),
        );
      }).toList(),
      child: Container(
        height: 36,
        padding: EdgeInsets.symmetric(
          horizontal: compact ? Spacing.xs : Spacing.sm,
        ),
        decoration: BoxDecoration(
          color: theme.bgCard,
          borderRadius: BorderRadius.circular(Radii.sm),
          border: Border.all(color: theme.borderSubtle),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            PhosphorIcon(
              PhosphorIconsLight.arrowsDownUp,
              size: 15,
              color: theme.textMuted,
            ),
            if (!compact) ...[
              const SizedBox(width: Spacing.xxs),
              Text(
                sortOption.label,
                style: AppTypography.micro.copyWith(
                  color: theme.textPrimary,
                  fontWeight: FontWeight.w500,
                  fontSize: 12,
                ),
              ),
              const SizedBox(width: Spacing.xxs),
              PhosphorIcon(
                PhosphorIconsLight.caretDown,
                size: 12,
                color: theme.textMuted,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _SelectionActionBar extends StatelessWidget {
  const _SelectionActionBar({
    required this.selectedCount,
    required this.allSelected,
    required this.allSelectedCompleted,
    required this.compact,
    required this.theme,
    required this.onToggleSelectAll,
    required this.onAddToCollection,
    required this.onToggleMarkCompleted,
    required this.onDeleteSelected,
    required this.onCancelSelection,
  });

  final int selectedCount;
  final bool allSelected;
  final bool allSelectedCompleted;
  final bool compact;
  final ReaderThemeData theme;
  final VoidCallback? onToggleSelectAll;
  final VoidCallback? onAddToCollection;
  final VoidCallback? onToggleMarkCompleted;
  final VoidCallback? onDeleteSelected;
  final VoidCallback? onCancelSelection;

  @override
  Widget build(BuildContext context) {
    final hasSelection = selectedCount > 0;
    final canAddToCollection = hasSelection && onAddToCollection != null;
    final canToggleComplete = hasSelection && onToggleMarkCompleted != null;
    final canDelete = hasSelection && onDeleteSelected != null;

    final pillShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(Radii.sm),
    );
    final pillPadding = EdgeInsets.symmetric(
      horizontal: compact ? Spacing.sm : Spacing.md,
    );
    const buttonMinSize = Size(0, _kToolbarControlHeight);
    const buttonFixedSize = Size.fromHeight(_kToolbarControlHeight);

    final secondaryBg = theme.isDark
        ? const Color(0xFF2D2F34)
        : theme.textPrimary.withValues(alpha: 0.08);
    final secondaryDisabledBg = theme.isDark
        ? const Color(0xFF23252A)
        : theme.textPrimary.withValues(alpha: 0.04);
    final secondaryFg = theme.isDark ? Colors.white : theme.textPrimary;
    final secondaryBorderColor = theme.isDark
        ? const Color(0xFF3F4249)
        : theme.borderSubtle;
    final secondaryDisabledBorderColor = theme.isDark
        ? const Color(0xFF2F3238)
        : theme.borderSubtle.withValues(alpha: 0.6);

    final secondaryActionStyle =
        FilledButton.styleFrom(
          backgroundColor: secondaryBg,
          foregroundColor: secondaryFg,
          disabledBackgroundColor: secondaryDisabledBg,
          disabledForegroundColor: theme.textMuted.withValues(alpha: 0.65),
          elevation: 0,
          shadowColor: Colors.transparent,
          shape: pillShape,
          padding: pillPadding,
          minimumSize: buttonMinSize,
          fixedSize: buttonFixedSize,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: VisualDensity.standard,
        ).copyWith(
          side: WidgetStateProperty.resolveWith((states) {
            final color = states.contains(WidgetState.disabled)
                ? secondaryDisabledBorderColor
                : secondaryBorderColor;
            return BorderSide(color: color);
          }),
          overlayColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.pressed)) {
              return secondaryFg.withValues(alpha: 0.12);
            }
            if (states.contains(WidgetState.hovered) ||
                states.contains(WidgetState.focused)) {
              return secondaryFg.withValues(alpha: 0.07);
            }
            return null;
          }),
        );

    return Container(
      key: const Key('library_selection_bar'),
      width: double.infinity,
      constraints: const BoxConstraints(minHeight: _kToolbarControlHeight),
      child: SizedBox(
        width: double.infinity,
        child: Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: Spacing.xs,
          runSpacing: Spacing.xs,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  key: const Key('library_selection_cancel_button'),
                  tooltip: 'Cancel selection',
                  onPressed: onCancelSelection,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(
                    width: _kToolbarControlHeight,
                    height: _kToolbarControlHeight,
                  ),
                  style: IconButton.styleFrom(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    visualDensity: VisualDensity.standard,
                  ),
                  icon: PhosphorIcon(
                    PhosphorIconsLight.x,
                    size: 18,
                    color: theme.textPrimary,
                  ),
                ),
                const SizedBox(width: Spacing.xxs),
                Text(
                  '$selectedCount selected',
                  key: const Key('library_selection_count'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.headline.copyWith(
                    color: theme.textPrimary,
                    fontSize: compact ? 15 : 17,
                  ),
                ),
              ],
            ),
            Wrap(
              spacing: Spacing.xs,
              runSpacing: Spacing.xs,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                TextButton(
                  key: const Key('library_select_all_button'),
                  onPressed: onToggleSelectAll,
                  style: TextButton.styleFrom(
                    foregroundColor: const Color(0xFF3B82F6),
                    shape: pillShape,
                    padding: EdgeInsets.symmetric(
                      horizontal: compact ? Spacing.xs : Spacing.sm,
                    ),
                    minimumSize: buttonMinSize,
                    fixedSize: buttonFixedSize,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    visualDensity: VisualDensity.standard,
                  ),
                  child: Text(allSelected ? 'Deselect All' : 'Select All'),
                ),
                FilledButton.icon(
                  key: const Key('library_batch_add_collection_button'),
                  onPressed: canAddToCollection ? onAddToCollection : null,
                  style: secondaryActionStyle,
                  icon: const PhosphorIcon(
                    PhosphorIconsLight.folderPlus,
                    size: 16,
                  ),
                  label: const Text('Add to Collection'),
                ),
                FilledButton.icon(
                  key: const Key('library_batch_mark_complete_button'),
                  onPressed: canToggleComplete ? onToggleMarkCompleted : null,
                  style: secondaryActionStyle,
                  icon: const PhosphorIcon(
                    PhosphorIconsLight.checkCircle,
                    size: 16,
                  ),
                  label: Text(
                    allSelectedCompleted ? 'Mark Incomplete' : 'Mark Complete',
                  ),
                ),
                FilledButton.icon(
                  key: const Key('library_batch_delete_button'),
                  onPressed: canDelete ? onDeleteSelected : null,
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFFEF4444),
                    foregroundColor: Colors.white,
                    disabledBackgroundColor: theme.borderSubtle,
                    disabledForegroundColor: theme.textMuted,
                    elevation: 0,
                    shadowColor: Colors.transparent,
                    shape: pillShape,
                    padding: pillPadding,
                    minimumSize: buttonMinSize,
                    fixedSize: buttonFixedSize,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    visualDensity: VisualDensity.standard,
                  ),
                  icon: const PhosphorIcon(PhosphorIconsLight.trash, size: 16),
                  label: const Text(
                    'Delete',
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
