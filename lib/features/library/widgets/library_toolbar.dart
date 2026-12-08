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
  });

  final String title;
  final int totalCount;
  final int filteredCount;
  final LibraryFilterState filter;
  final VoidCallback onImportDocuments;
  final VoidCallback onOpenAddFromLibrary;
  final VoidCallback onOpenMarkCompleted;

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
        vertical: Spacing.xs,
      ),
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
