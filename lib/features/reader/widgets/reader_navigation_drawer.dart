import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:phosphoricons_flutter/phosphoricons_flutter.dart';

import '../../../core/theme/accessibility_palette.dart';
import '../../../core/theme/reader_theme.dart';
import '../../../core/theme/spacing.dart';
import '../../../core/theme/typography.dart';
import '../../../core/widgets/apple_marquee_text.dart';
import '../models/bookmark.dart';
import '../models/document_models.dart';
import '../models/highlight.dart';
import '../models/search_models.dart';
import '../providers/bookmarks_provider.dart';
import '../providers/document_content_provider.dart';
import '../providers/highlights_provider.dart';
import '../providers/reader_settings_provider.dart';
import '../providers/search_provider.dart';
import '../services/annotation_export_coordinator.dart';
import '../services/document_extractor.dart';
import 'highlight_note_dialog.dart';

enum _NotesExportAction { saveFiltered, saveAll, copyFiltered, copyAll }

enum NavigationDrawerTab {
  contents,
  bookmarks,
  annotations;

  String get label {
    switch (this) {
      case NavigationDrawerTab.contents:
        return 'Contents';
      case NavigationDrawerTab.bookmarks:
        return 'Bookmarks';
      case NavigationDrawerTab.annotations:
        return 'Notes';
    }
  }

  PhosphorIconData get icon {
    switch (this) {
      case NavigationDrawerTab.contents:
        return PhosphorIconsLight.listBullets;
      case NavigationDrawerTab.bookmarks:
        return PhosphorIconsLight.bookmarkSimple;
      case NavigationDrawerTab.annotations:
        return PhosphorIconsLight.highlighterCircle;
    }
  }
}

/// Resolves the active index in [flattened] TOC entries for [currentPageIndex].
///
/// When multiple TOC entries share the same spine [currentPageIndex] via
/// `#fragment` anchors, defaults to the first matching entry unless
/// [activeParagraphIndex] and [fragmentParagraphs] identify a deeper entry at
/// or before the current reading position.
int resolveActiveTocIndex(
  List<TocEntry> flattened,
  int currentPageIndex, {
  int? activeParagraphIndex,
  Map<String, int> fragmentParagraphs = const {},
}) {
  var firstExactIndex = -1;
  var bestExactIndex = -1;
  var bestExactParagraph = -1;
  var closestPrecedingIndex = -1;

  for (var i = 0; i < flattened.length; i++) {
    final entry = flattened[i];
    if (entry.pageIndex < 0) continue;

    if (entry.pageIndex == currentPageIndex) {
      if (firstExactIndex == -1) {
        firstExactIndex = i;
      }
      if (activeParagraphIndex != null && fragmentParagraphs.isNotEmpty) {
        final frag = entry.fragment;
        final entryParagraph = frag == null
            ? 0
            : (fragmentParagraphs[frag] ?? 0);
        if (entryParagraph <= activeParagraphIndex &&
            entryParagraph >= bestExactParagraph) {
          bestExactParagraph = entryParagraph;
          bestExactIndex = i;
        }
      }
    } else if (entry.pageIndex < currentPageIndex) {
      closestPrecedingIndex = i;
    }
  }

  if (bestExactIndex != -1) return bestExactIndex;
  if (firstExactIndex != -1) return firstExactIndex;
  return closestPrecedingIndex;
}

class ReaderNavigationDrawer extends ConsumerStatefulWidget {
  const ReaderNavigationDrawer({
    super.key,
    required this.documentId,
    required this.filePath,
    this.documentTitle,
    this.documentAuthor,
    required this.currentPageIndex,
    required this.onSelectPage,
    this.onSelectAnchor,
    this.onSelectTocEntry,
    this.onSelectSearchMatch,
    this.isPaginated,
    this.initialTab = NavigationDrawerTab.contents,
    this.autoFocusSearch = false,
  });

  final String documentId;
  final String filePath;
  final String? documentTitle;
  final String? documentAuthor;
  final int currentPageIndex;
  final ValueChanged<int> onSelectPage;
  final ValueChanged<ReadingAnchor>? onSelectAnchor;
  final ValueChanged<TocEntry>? onSelectTocEntry;
  final ValueChanged<SearchMatch>? onSelectSearchMatch;
  final bool? isPaginated;
  final NavigationDrawerTab initialTab;
  final bool autoFocusSearch;

  @override
  ConsumerState<ReaderNavigationDrawer> createState() =>
      _ReaderNavigationDrawerState();
}

class _ReaderNavigationDrawerState
    extends ConsumerState<ReaderNavigationDrawer> {
  late NavigationDrawerTab _activeTab;
  final TextEditingController _searchController = TextEditingController();
  late final FocusNode _searchFocusNode;
  bool _wasEscapeHandledOnKeyDown = false;
  final Set<String> _selectedColorFilters = <String>{};
  bool _filterHasNoteOnly = false;
  bool _isMultiSelectMode = false;
  final Set<String> _selectedHighlightIds = <String>{};
  int? _resolvedFragmentsChapter;
  Map<String, int> _fragmentParagraphs = const {};
  ({String message, bool isError})? _feedbackBanner;
  Timer? _feedbackTimer;

  @override
  void initState() {
    super.initState();
    _activeTab = widget.initialTab;
    ref
        .read(searchControllerProvider.notifier)
        .setDocumentFilePath(widget.filePath);

    if (widget.autoFocusSearch) {
      _searchController.text = ref.read(searchControllerProvider).query;
    }

    _searchFocusNode = FocusNode(
      debugLabel: 'ReaderNavigationDrawerSearchFocusNode',
      onKeyEvent: (node, event) {
        if (event.logicalKey == LogicalKeyboardKey.escape) {
          if (_searchController.text.isNotEmpty || _wasEscapeHandledOnKeyDown) {
            if (event is KeyDownEvent) {
              _wasEscapeHandledOnKeyDown = true;
              _searchController.clear();
              ref.read(searchControllerProvider.notifier).clearSearch();
              setState(() {});
            } else if (event is KeyUpEvent) {
              _wasEscapeHandledOnKeyDown = false;
            }
            return KeyEventResult.handled;
          }
        }
        return KeyEventResult.ignored;
      },
    );

    if (widget.autoFocusSearch) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _searchFocusNode.requestFocus();
          if (_searchController.text.isNotEmpty) {
            _searchController.selection = TextSelection(
              baseOffset: 0,
              extentOffset: _searchController.text.length,
            );
          }
        }
      });
    }
  }

  @override
  void didUpdateWidget(covariant ReaderNavigationDrawer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.filePath != widget.filePath) {
      ref
          .read(searchControllerProvider.notifier)
          .setDocumentFilePath(widget.filePath);
    }
    if (oldWidget.documentId != widget.documentId) {
      _selectedColorFilters.clear();
      _filterHasNoteOnly = false;
      _isMultiSelectMode = false;
      _selectedHighlightIds.clear();
      _feedbackTimer?.cancel();
      _feedbackBanner = null;
    }
    if (widget.autoFocusSearch && !oldWidget.autoFocusSearch) {
      _searchFocusNode.requestFocus();
    }
  }

  @override
  void dispose() {
    _feedbackTimer?.cancel();
    _searchFocusNode.dispose();
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = ReaderTheme.of(context);
    final settings = ref.watch(readerSettingsProvider);
    final showPageNumbers = widget.isPaginated ?? settings.isPaginated;
    final searchState = ref.watch(searchControllerProvider);
    final isTextSearchable = DocumentFormat.isTextSearchable(widget.filePath);
    final isQueryNotEmpty =
        isTextSearchable && _searchController.text.trim().isNotEmpty;

    final keyboardBottom = MediaQuery.viewInsetsOf(context).bottom;

    return Drawer(
      backgroundColor: theme.bgCard,
      surfaceTintColor: Colors.transparent,
      width: 360,
      child: AnimatedPadding(
        duration: const Duration(milliseconds: 120),
        curve: Curves.easeOut,
        padding: EdgeInsets.only(bottom: keyboardBottom),
        child: SafeArea(
          child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Drawer Top Bar: 3 Tabs & Close Button
            _buildDrawerHeader(theme),

            const Divider(height: 1),

            // In-Book Full-Text Search Input (or non-searchable notice for CBZ)
            if (isTextSearchable)
              _buildSearchInput(theme)
            else
              _buildNonSearchableNotice(theme),

            const Divider(height: 1),

            // Drawer Content: Search Results if query non-empty, else active tab body
            Expanded(
              child: isQueryNotEmpty
                  ? _buildSearchResultsBody(theme, searchState)
                  : switch (_activeTab) {
                      NavigationDrawerTab.contents => _buildContentsTab(
                        theme: theme,
                        showPageNumbers: showPageNumbers,
                      ),
                      NavigationDrawerTab.bookmarks => _buildBookmarksTab(
                        theme,
                      ),
                      NavigationDrawerTab.annotations => _buildAnnotationsTab(
                        theme,
                      ),
                    },
            ),
          ],
        ),
        ),
      ),
    );
  }

  Widget _buildDrawerHeader(ReaderThemeData theme) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.xs,
        vertical: Spacing.xs,
      ),
      child: Row(
        children: [
          // Segmented Tab Selector (3 tabs)
          Expanded(
            child: Row(
              children: [
                Expanded(
                  child: _buildTabButton(
                    tab: NavigationDrawerTab.contents,
                    theme: theme,
                  ),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: _buildTabButton(
                    tab: NavigationDrawerTab.bookmarks,
                    theme: theme,
                  ),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: _buildTabButton(
                    tab: NavigationDrawerTab.annotations,
                    theme: theme,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 4),

          // Close Drawer Button
          IconButton(
            tooltip: 'Close',
            icon: PhosphorIcon(
              PhosphorIconsLight.x,
              size: 20,
              color: theme.textMuted,
            ),
            padding: const EdgeInsets.all(Spacing.xs),
            constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
            splashRadius: 16,
            onPressed: () => Navigator.of(context).pop(),
          ),
        ],
      ),
    );
  }

  Widget _buildTabButton({
    required NavigationDrawerTab tab,
    required ReaderThemeData theme,
  }) {
    final isSelected =
        _activeTab == tab && _searchController.text.trim().isEmpty;

    return InkWell(
      onTap: () {
        setState(() {
          _activeTab = tab;
          if (tab != NavigationDrawerTab.annotations) {
            _isMultiSelectMode = false;
            _selectedHighlightIds.clear();
          }
          if (_searchController.text.isNotEmpty) {
            _searchController.clear();
            ref.read(searchControllerProvider.notifier).clearSearch();
          }
        });
      },
      borderRadius: BorderRadius.circular(Radii.sm),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
        decoration: BoxDecoration(
          color: isSelected
              ? theme.accent.withValues(alpha: 0.12)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(Radii.sm),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            PhosphorIcon(
              isSelected
                  ? (tab == NavigationDrawerTab.bookmarks
                        ? PhosphorIconsFill.bookmarkSimple
                        : tab == NavigationDrawerTab.annotations
                        ? PhosphorIconsFill.highlighterCircle
                        : PhosphorIconsFill.listBullets)
                  : tab.icon,
              size: 15.0,
              color: isSelected ? theme.accent : theme.textMuted,
            ),
            const SizedBox(width: 4),
            Flexible(
              child: AppleMarqueeText(
                text: tab.label,
                style: AppTypography.headline.copyWith(
                  fontSize: 12.0,
                  color: isSelected ? theme.accent : theme.textMuted,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildNonSearchableNotice(ReaderThemeData theme) {
    final badge = DocumentFormat.badgeLabel(widget.filePath);
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.md,
        vertical: Spacing.xs,
      ),
      child: Row(
        children: [
          PhosphorIcon(
            PhosphorIconsLight.magnifyingGlass,
            size: 15,
            color: theme.textMuted.withValues(alpha: 0.6),
          ),
          const SizedBox(width: Spacing.xs),
          Expanded(
            child: Text(
              'Text search is not available for $badge image archives.',
              style: AppTypography.micro.copyWith(
                color: theme.textMuted,
                fontSize: 12,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchInput(ReaderThemeData theme) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.md,
        vertical: Spacing.xs,
      ),
      child: TextField(
        controller: _searchController,
        focusNode: _searchFocusNode,
        autofocus: widget.autoFocusSearch,
        onChanged: (val) {
          setState(() {});
          ref.read(searchControllerProvider.notifier).onQueryChanged(val);
        },
        style: AppTypography.body.copyWith(
          color: theme.textPrimary,
          fontSize: 13,
        ),
        cursorColor: theme.accent,
        decoration: InputDecoration(
          hintText: 'Search in book...',
          hintStyle: AppTypography.body.copyWith(
            color: theme.textMuted,
            fontSize: 13,
          ),
          prefixIcon: PhosphorIcon(
            PhosphorIconsLight.magnifyingGlass,
            size: 16,
            color: theme.textMuted,
          ),
          suffixIcon: _searchController.text.isNotEmpty
              ? IconButton(
                  tooltip: 'Clear search',
                  icon: PhosphorIcon(
                    PhosphorIconsLight.x,
                    size: 16,
                    color: theme.textMuted,
                  ),
                  splashRadius: 14,
                  onPressed: () {
                    _searchController.clear();
                    ref.read(searchControllerProvider.notifier).clearSearch();
                    setState(() {});
                  },
                )
              : null,
          isDense: true,
          filled: true,
          fillColor: theme.bgCanvas,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(Radii.sm),
            borderSide: BorderSide(color: theme.borderSubtle),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(Radii.sm),
            borderSide: BorderSide(color: theme.borderSubtle),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(Radii.sm),
            borderSide: BorderSide(color: theme.accent, width: 1.5),
          ),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: Spacing.sm,
            vertical: Spacing.xs,
          ),
        ),
      ),
    );
  }

  void _ensureFragmentsResolved(List<_FlattenedTocItem> flattened) {
    if (_resolvedFragmentsChapter == widget.currentPageIndex) return;
    if (!DocumentFormat.isReflowable(widget.filePath)) return;

    final fragments = <String>{
      for (final item in flattened)
        if (item.entry.pageIndex == widget.currentPageIndex &&
            item.entry.fragment != null)
          item.entry.fragment!,
    };
    _resolvedFragmentsChapter = widget.currentPageIndex;
    if (fragments.isEmpty) {
      _fragmentParagraphs = const {};
      return;
    }

    final targetChapter = widget.currentPageIndex;
    Future<void>(() async {
      final resolved = <String, int>{};
      for (final frag in fragments) {
        try {
          final para = await DocumentExtractor.resolveFragmentParagraphIndex(
            widget.filePath,
            targetChapter,
            frag,
          );
          if (para != null) {
            resolved[frag] = para;
          }
        } catch (_) {}
      }
      if (!mounted || _resolvedFragmentsChapter != targetChapter) return;
      if (resolved.isNotEmpty) {
        setState(() {
          _fragmentParagraphs = resolved;
        });
      }
    });
  }

  Widget _buildContentsTab({
    required ReaderThemeData theme,
    required bool showPageNumbers,
  }) {
    final tocAsync = ref.watch(documentTocProvider(widget.filePath));

    return tocAsync.when(
      loading: () => Center(
        child: Text(
          'Loading Table of Contents...',
          style: AppTypography.micro.copyWith(color: theme.textMuted),
        ),
      ),
      error: (err, _) => Center(
        child: Padding(
          padding: const EdgeInsets.all(Spacing.md),
          child: Text(
            'Failed to load Table of Contents: $err',
            style: AppTypography.body.copyWith(color: theme.textMuted),
            textAlign: TextAlign.center,
          ),
        ),
      ),
      data: (entries) {
        if (entries.isEmpty) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                PhosphorIcon(
                  PhosphorIconsLight.bookBookmark,
                  size: 48,
                  color: theme.textMuted,
                ),
                const SizedBox(height: Spacing.sm),
                Text(
                  'No Table of Contents',
                  style: AppTypography.headline.copyWith(
                    color: theme.textPrimary,
                  ),
                ),
                const SizedBox(height: Spacing.xxs),
                Text(
                  'This document does not contain outline markers.',
                  style: AppTypography.micro.copyWith(color: theme.textMuted),
                ),
              ],
            ),
          );
        }

        final flattened = _flattenToc(entries);
        final activeAnchor = ref.watch(activeReadingAnchorProvider);
        final activeParagraph = activeAnchor != null &&
                activeAnchor.chapterIndex == widget.currentPageIndex
            ? activeAnchor.paragraphIndex
            : null;
        _ensureFragmentsResolved(flattened);

        final activeIndex = resolveActiveTocIndex(
          flattened.map((e) => e.entry).toList(growable: false),
          widget.currentPageIndex,
          activeParagraphIndex: activeParagraph,
          fragmentParagraphs: _resolvedFragmentsChapter == widget.currentPageIndex
              ? _fragmentParagraphs
              : const {},
        );
        final currentItem =
            activeIndex >= 0 && activeIndex < flattened.length
                ? flattened[activeIndex]
                : null;

        return ListView.builder(
          itemCount: flattened.length,
          itemBuilder: (context, index) {
            final item = flattened[index];
            final isCurrent = item == currentItem;

            return _buildTocRow(
              theme: theme,
              item: item,
              isCurrent: isCurrent,
              showPageNumbers: showPageNumbers,
            );
          },
        );
      },
    );
  }

  Widget _buildTocRow({
    required ReaderThemeData theme,
    required _FlattenedTocItem item,
    required bool isCurrent,
    required bool showPageNumbers,
  }) {
    return InkWell(
      onTap: () {
        if (item.entry.pageIndex >= 0) {
          if (widget.onSelectTocEntry != null) {
            widget.onSelectTocEntry!(item.entry);
          } else if (widget.onSelectAnchor != null) {
            widget.onSelectAnchor!(
              ReadingAnchor(
                chapterIndex: item.entry.pageIndex,
                paragraphIndex: 0,
                charOffset: 0,
              ),
            );
          } else {
            widget.onSelectPage(item.entry.pageIndex);
          }
        }
      },
      child: Container(
        padding: EdgeInsets.only(
          left: Spacing.md + (item.depth * 16.0),
          right: Spacing.md,
          top: Spacing.xs,
          bottom: Spacing.xs,
        ),
        decoration: BoxDecoration(
          color: isCurrent ? theme.accent.withValues(alpha: 0.12) : null,
          border: isCurrent
              ? Border(left: BorderSide(color: theme.accent, width: 3))
              : null,
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                item.entry.title.isNotEmpty
                    ? item.entry.title
                    : (item.entry.pageIndex >= 0
                          ? 'Chapter ${item.entry.pageIndex + 1}'
                          : 'Section'),
                style: AppTypography.body.copyWith(
                  color: isCurrent ? theme.accent : theme.textPrimary,
                  fontWeight: isCurrent ? FontWeight.w600 : FontWeight.w400,
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (showPageNumbers && item.entry.pageIndex >= 0) ...[
              const SizedBox(width: Spacing.xs),
              Text(
                '${item.entry.pageIndex + 1}',
                style: AppTypography.micro.copyWith(
                  color: isCurrent ? theme.accent : theme.textMuted,
                  fontWeight: isCurrent ? FontWeight.w700 : FontWeight.w500,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildBookmarksTab(ReaderThemeData theme) {
    final bookmarksAsync = ref.watch(
      bookmarksStreamProvider(widget.documentId),
    );

    return bookmarksAsync.when(
      loading: () => Center(
        child: Text(
          'Loading Bookmarks...',
          style: AppTypography.micro.copyWith(color: theme.textMuted),
        ),
      ),
      error: (err, _) => Center(
        child: Padding(
          padding: const EdgeInsets.all(Spacing.md),
          child: Text(
            'Failed to load Bookmarks: $err',
            style: AppTypography.body.copyWith(color: theme.textMuted),
            textAlign: TextAlign.center,
          ),
        ),
      ),
      data: (bookmarks) {
        if (bookmarks.isEmpty) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                PhosphorIcon(
                  PhosphorIconsLight.bookmarkSimple,
                  size: 48,
                  color: theme.textMuted,
                ),
                const SizedBox(height: Spacing.sm),
                Text(
                  'No Bookmarks Yet',
                  style: AppTypography.headline.copyWith(
                    color: theme.textPrimary,
                  ),
                ),
                const SizedBox(height: Spacing.xxs),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: Spacing.xl),
                  child: Text(
                    'Press Ctrl+D or tap the bookmark icon in the top bar to save your position.',
                    style: AppTypography.micro.copyWith(color: theme.textMuted),
                    textAlign: TextAlign.center,
                  ),
                ),
              ],
            ),
          );
        }

        return ListView.separated(
          padding: const EdgeInsets.symmetric(
            horizontal: Spacing.sm,
            vertical: Spacing.xs,
          ),
          itemCount: bookmarks.length,
          separatorBuilder: (_, _) => const SizedBox(height: Spacing.xs),
          itemBuilder: (context, index) {
            final bookmark = bookmarks[index];
            return _buildBookmarkCard(theme: theme, bookmark: bookmark);
          },
        );
      },
    );
  }

  Widget _buildBookmarkCard({
    required ReaderThemeData theme,
    required Bookmark bookmark,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: theme.bgCanvas,
        borderRadius: BorderRadius.circular(Radii.sm),
        border: Border.all(color: theme.borderSubtle),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(Radii.sm),
        child: InkWell(
          borderRadius: BorderRadius.circular(Radii.sm),
          onTap: () {
            if (widget.onSelectAnchor != null) {
              widget.onSelectAnchor!(bookmark.anchor);
            } else {
              widget.onSelectPage(bookmark.anchor.chapterIndex);
            }
          },
          child: Padding(
            padding: const EdgeInsets.all(Spacing.sm),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Header row: Chapter title & Delete button
                Row(
                  children: [
                    PhosphorIcon(
                      PhosphorIconsFill.bookmarkSimple,
                      size: 14,
                      color: theme.accent,
                    ),
                    const SizedBox(width: Spacing.xs),
                    Expanded(
                      child: Text(
                        bookmark.chapterTitle?.isNotEmpty == true
                            ? bookmark.chapterTitle!
                            : 'Chapter ${bookmark.anchor.chapterIndex + 1}',
                        style: AppTypography.headline.copyWith(
                          fontSize: 13,
                          color: theme.textPrimary,
                          fontWeight: FontWeight.w600,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    IconButton(
                      tooltip: 'Delete bookmark',
                      icon: PhosphorIcon(
                        PhosphorIconsLight.trash,
                        size: 16,
                        color: theme.textMuted,
                      ),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                      onPressed: () {
                        ref
                            .read(bookmarksControllerProvider)
                            .removeBookmark(bookmark.id);
                      },
                    ),
                  ],
                ),
                const SizedBox(height: Spacing.xxs),

                // Snippet text preview
                Text(
                  bookmark.snippet,
                  style: AppTypography.body.copyWith(
                    fontSize: 12,
                    color: theme.textMuted,
                    fontStyle: FontStyle.italic,
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: Spacing.xs),

                // Timestamp
                Text(
                  _formatDate(bookmark.createdAt),
                  style: AppTypography.micro.copyWith(
                    color: theme.textMuted.withValues(alpha: 0.7),
                    fontSize: 10,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildAnnotationsTab(ReaderThemeData theme) {
    final highlightsAsync = ref.watch(
      highlightsStreamProvider(widget.documentId),
    );

    return highlightsAsync.when(
      loading: () => Center(
        child: Text(
          'Loading Annotations...',
          style: AppTypography.micro.copyWith(color: theme.textMuted),
        ),
      ),
      error: (err, _) => Center(
        child: Padding(
          padding: const EdgeInsets.all(Spacing.md),
          child: Text(
            'Failed to load Annotations: $err',
            style: AppTypography.body.copyWith(color: theme.textMuted),
            textAlign: TextAlign.center,
          ),
        ),
      ),
      data: (highlights) {
        if (highlights.isEmpty) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                PhosphorIcon(
                  PhosphorIconsLight.highlighterCircle,
                  size: 48,
                  color: theme.textMuted,
                ),
                const SizedBox(height: Spacing.sm),
                Text(
                  'No Highlights or Notes Yet',
                  style: AppTypography.headline.copyWith(
                    color: theme.textPrimary,
                  ),
                ),
                const SizedBox(height: Spacing.xxs),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: Spacing.xl),
                  child: Text(
                    'Select any text in the reader to highlight or add notes.',
                    style: AppTypography.micro.copyWith(color: theme.textMuted),
                    textAlign: TextAlign.center,
                  ),
                ),
              ],
            ),
          );
        }

        final hasActiveFilters =
            _selectedColorFilters.isNotEmpty || _filterHasNoteOnly;
        final visibleHighlights = highlights
            .where((h) {
              if (_selectedColorFilters.isNotEmpty &&
                  !_selectedColorFilters.contains(h.colorHex.toLowerCase())) {
                return false;
              }
              if (_filterHasNoteOnly &&
                  (h.note == null || h.note!.trim().isEmpty)) {
                return false;
              }
              return true;
            })
            .toList(growable: false);

        final visibleIds = visibleHighlights.map((h) => h.id).toSet();
        final selectedVisibleIds = _selectedHighlightIds
            .where(visibleIds.contains)
            .toList(growable: false);

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildNotesUtilityBar(
              theme: theme,
              allHighlights: highlights,
              visibleHighlights: visibleHighlights,
              hasActiveFilters: hasActiveFilters,
              selectedVisibleIds: selectedVisibleIds,
            ),
            const Divider(height: 1),
            if (_feedbackBanner != null) _buildFeedbackBanner(theme),
            Expanded(
              child: visibleHighlights.isEmpty
                  ? _buildFilteredEmptyState(theme)
                  : ListView.separated(
                      padding: const EdgeInsets.symmetric(
                        horizontal: Spacing.sm,
                        vertical: Spacing.xs,
                      ),
                      itemCount: visibleHighlights.length,
                      separatorBuilder: (_, _) =>
                          const SizedBox(height: Spacing.xs),
                      itemBuilder: (context, index) {
                        final highlight = visibleHighlights[index];
                        return _buildHighlightCard(
                          theme: theme,
                          highlight: highlight,
                          isSelected: _selectedHighlightIds.contains(
                            highlight.id,
                          ),
                        );
                      },
                    ),
            ),
            if (_isMultiSelectMode) ...[
              const Divider(height: 1),
              _buildBatchActionBar(
                theme: theme,
                selectedVisibleIds: selectedVisibleIds,
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _buildHighlightCard({
    required ReaderThemeData theme,
    required Highlight highlight,
    bool isSelected = false,
  }) {
    final chapterTitleAsync = ref.watch(
      documentChapterTitleProvider((
        filePath: widget.filePath,
        chapterIndex: highlight.startAnchor.chapterIndex,
      )),
    );
    final chapterTitle = chapterTitleAsync.asData?.value;

    return Container(
      decoration: BoxDecoration(
        color: isSelected
            ? theme.accent.withValues(alpha: 0.08)
            : theme.bgCanvas,
        borderRadius: BorderRadius.circular(Radii.sm),
        border: Border.all(
          color: isSelected ? theme.accent : theme.borderSubtle,
          width: isSelected ? 1.5 : 1.0,
        ),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(Radii.sm),
        child: InkWell(
          borderRadius: BorderRadius.circular(Radii.sm),
          onLongPress: _isMultiSelectMode
              ? null
              : () {
                  setState(() {
                    _isMultiSelectMode = true;
                    _selectedHighlightIds.add(highlight.id);
                  });
                },
          onTap: () {
            if (_isMultiSelectMode) {
              setState(() {
                if (isSelected) {
                  _selectedHighlightIds.remove(highlight.id);
                } else {
                  _selectedHighlightIds.add(highlight.id);
                }
              });
              return;
            }
            if (widget.onSelectAnchor != null) {
              widget.onSelectAnchor!(highlight.startAnchor);
            } else {
              widget.onSelectPage(highlight.startAnchor.chapterIndex);
            }
          },
          child: Padding(
            padding: const EdgeInsets.all(Spacing.sm),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Header row: Selection checkbox (if active), Color indicator, Chapter title, and Action buttons
                Row(
                  children: [
                    if (_isMultiSelectMode) ...[
                      PhosphorIcon(
                        isSelected
                            ? PhosphorIconsFill.checkSquare
                            : PhosphorIconsLight.square,
                        size: 16,
                        color: isSelected ? theme.accent : theme.textMuted,
                      ),
                      const SizedBox(width: Spacing.xs),
                    ],
                    // Color indicator
                    Container(
                      width: 12,
                      height: 12,
                      decoration: BoxDecoration(
                        color: highlight.isUnderline
                            ? Colors.transparent
                            : highlight.displayColor,
                        shape: BoxShape.circle,
                        border: highlight.isUnderline
                            ? Border.all(color: theme.accent, width: 1.5)
                            : Border.all(color: Colors.black26, width: 0.8),
                      ),
                      child: highlight.isUnderline
                          ? Center(
                              child: Text(
                                'U',
                                style: TextStyle(
                                  fontSize: 8,
                                  fontWeight: FontWeight.bold,
                                  color: theme.accent,
                                  decoration: TextDecoration.underline,
                                ),
                              ),
                            )
                          : null,
                    ),
                    const SizedBox(width: Spacing.xs),
                    Expanded(
                      child: Text(
                        chapterTitle?.isNotEmpty == true
                            ? chapterTitle!
                            : 'Chapter ${highlight.startAnchor.chapterIndex + 1}',
                        style: AppTypography.headline.copyWith(
                          fontSize: 13,
                          color: theme.textPrimary,
                          fontWeight: FontWeight.w600,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (!_isMultiSelectMode) ...[
                      // Copy as Markdown Button
                      IconButton(
                        tooltip: 'Copy as Markdown',
                        icon: PhosphorIcon(
                          PhosphorIconsLight.copy,
                          size: 16,
                          color: theme.textMuted,
                        ),
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(),
                        onPressed: () async {
                          try {
                            await ref
                                .read(annotationExportCoordinatorProvider)
                                .copySingleHighlightAsMarkdown(
                                  filePath: widget.filePath,
                                  highlight: highlight,
                                  chapterTitle: chapterTitle,
                                );
                            if (!mounted) return;
                            _showFeedback('Copied highlight as Markdown');
                          } catch (e) {
                            if (!mounted) return;
                            _showFeedback(
                              'Failed to copy highlight: $e',
                              isError: true,
                            );
                          }
                        },
                      ),
                      const SizedBox(width: Spacing.xs),
                      // Edit Note Button
                      IconButton(
                        tooltip: highlight.note != null
                            ? 'Edit note'
                            : 'Add note',
                        icon: PhosphorIcon(
                          highlight.note != null
                              ? PhosphorIconsFill.chatTeardropText
                              : PhosphorIconsLight.chatTeardropText,
                          size: 16,
                          color: highlight.note != null
                              ? theme.accent
                              : theme.textMuted,
                        ),
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(),
                        onPressed: () {
                          final colorblindSafe = ref.read(
                            readerSettingsProvider.select(
                              (s) => s.colorblindSafePalette,
                            ),
                          );
                          HighlightNoteDialog.show(
                            context,
                            selectedText: highlight.highlightedText,
                            initialColorHex: highlight.colorHex,
                            initialNote: highlight.note,
                            colorblindSafe: colorblindSafe,
                            onSave: (colorHex, note) async {
                              await ref
                                  .read(highlightsControllerProvider)
                                  .updateNote(
                                    highlight.id,
                                    note.isNotEmpty ? note : null,
                                  );
                              await ref
                                  .read(highlightsControllerProvider)
                                  .updateColor(highlight.id, colorHex);
                            },
                            onDelete: () async {
                              await ref
                                  .read(highlightsControllerProvider)
                                  .deleteHighlight(highlight.id);
                            },
                          );
                        },
                      ),
                      const SizedBox(width: Spacing.xs),
                      // Delete Highlight Button
                      IconButton(
                        tooltip: 'Delete highlight',
                        icon: PhosphorIcon(
                          PhosphorIconsLight.trash,
                          size: 16,
                          color: theme.textMuted,
                        ),
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(),
                        onPressed: () {
                          ref
                              .read(highlightsControllerProvider)
                              .deleteHighlight(highlight.id);
                        },
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: Spacing.xxs),

                // Quoted excerpt
                Container(
                  padding: const EdgeInsets.only(left: Spacing.xs),
                  decoration: BoxDecoration(
                    border: Border(
                      left: BorderSide(
                        color: highlight.displayColor,
                        width: 2.5,
                      ),
                    ),
                  ),
                  child: Text(
                    '“${highlight.highlightedText}”',
                    style: AppTypography.body.copyWith(
                      fontSize: 12,
                      color: theme.textPrimary,
                      fontStyle: FontStyle.italic,
                    ),
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),

                // User note bubble if present
                if (highlight.note != null && highlight.note!.isNotEmpty) ...[
                  const SizedBox(height: Spacing.xs),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: Spacing.sm,
                      vertical: Spacing.xs,
                    ),
                    decoration: BoxDecoration(
                      color: theme.bgCard,
                      borderRadius: BorderRadius.circular(Radii.sm),
                      border: Border.all(color: theme.borderSubtle),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        PhosphorIcon(
                          PhosphorIconsFill.notePencil,
                          size: 13,
                          color: theme.accent,
                        ),
                        const SizedBox(width: Spacing.xs),
                        Expanded(
                          child: Text(
                            highlight.note!,
                            style: AppTypography.body.copyWith(
                              fontSize: 12,
                              color: theme.textPrimary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],

                const SizedBox(height: Spacing.xs),

                // Timestamp
                Text(
                  _formatDate(highlight.createdAt),
                  style: AppTypography.micro.copyWith(
                    color: theme.textMuted.withValues(alpha: 0.7),
                    fontSize: 10,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _showFeedback(String message, {bool isError = false}) {
    _feedbackTimer?.cancel();
    setState(() {
      _feedbackBanner = (message: message, isError: isError);
    });
    _feedbackTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) {
        setState(() {
          _feedbackBanner = null;
        });
      }
    });
  }

  Widget _buildNotesUtilityBar({
    required ReaderThemeData theme,
    required List<Highlight> allHighlights,
    required List<Highlight> visibleHighlights,
    required bool hasActiveFilters,
    required List<String> selectedVisibleIds,
  }) {
    final allVisibleSelected =
        visibleHighlights.isNotEmpty &&
        selectedVisibleIds.length == visibleHighlights.length;

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Spacing.sm,
        Spacing.xs,
        Spacing.sm,
        Spacing.xs,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Row 1: Count / Select All, Export menu, Select toggle
          Row(
            children: [
              if (_isMultiSelectMode) ...[
                TextButton.icon(
                  onPressed: visibleHighlights.isEmpty
                      ? null
                      : () {
                          setState(() {
                            if (allVisibleSelected) {
                              for (final h in visibleHighlights) {
                                _selectedHighlightIds.remove(h.id);
                              }
                            } else {
                              for (final h in visibleHighlights) {
                                _selectedHighlightIds.add(h.id);
                              }
                            }
                          });
                        },
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Spacing.xs,
                      vertical: 4,
                    ),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  icon: PhosphorIcon(
                    allVisibleSelected
                        ? PhosphorIconsFill.checkSquare
                        : PhosphorIconsLight.square,
                    size: 15,
                    color: theme.accent,
                  ),
                  label: Text(
                    allVisibleSelected ? 'Deselect All' : 'Select All',
                    style: AppTypography.micro.copyWith(
                      color: theme.accent,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: Spacing.xs),
                if (selectedVisibleIds.isNotEmpty && !allVisibleSelected) ...[
                  TextButton(
                    onPressed: () {
                      setState(() {
                        for (final h in visibleHighlights) {
                          _selectedHighlightIds.remove(h.id);
                        }
                      });
                    },
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: Spacing.xs,
                        vertical: 4,
                      ),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: Text(
                      'Clear',
                      style: AppTypography.micro.copyWith(
                        color: theme.textMuted,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: Spacing.xs),
                ],
                Expanded(
                  child: Text(
                    '${selectedVisibleIds.length} selected',
                    style: AppTypography.micro.copyWith(color: theme.textMuted),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ] else
                Expanded(
                  child: Text(
                    hasActiveFilters
                        ? '${visibleHighlights.length} of ${allHighlights.length} notes'
                        : '${allHighlights.length} ${allHighlights.length == 1 ? 'note' : 'notes'}',
                    style: AppTypography.micro.copyWith(color: theme.textMuted),
                  ),
                ),
              if (!_isMultiSelectMode)
                PopupMenuButton<_NotesExportAction>(
                  tooltip: 'Export notes',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  color: theme.bgCard,
                  surfaceTintColor: Colors.transparent,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(Radii.sm),
                    side: BorderSide(color: theme.borderSubtle),
                  ),
                  icon: PhosphorIcon(
                    PhosphorIconsLight.export,
                    size: 17,
                    color: theme.textPrimary,
                  ),
                  onSelected: (action) => _handleExportAction(
                    action: action,
                    allHighlights: allHighlights,
                    visibleHighlights: visibleHighlights,
                  ),
                  itemBuilder: (context) {
                    if (hasActiveFilters) {
                      return [
                        PopupMenuItem<_NotesExportAction>(
                          value: _NotesExportAction.saveFiltered,
                          child: _buildExportMenuRow(
                            theme: theme,
                            icon: PhosphorIconsLight.fileMd,
                            label:
                                'Save filtered (${visibleHighlights.length}) as Markdown (.md)',
                          ),
                        ),
                        PopupMenuItem<_NotesExportAction>(
                          value: _NotesExportAction.saveAll,
                          child: _buildExportMenuRow(
                            theme: theme,
                            icon: PhosphorIconsLight.fileMd,
                            label:
                                'Save all (${allHighlights.length}) as Markdown (.md)',
                          ),
                        ),
                        PopupMenuItem<_NotesExportAction>(
                          value: _NotesExportAction.copyFiltered,
                          child: _buildExportMenuRow(
                            theme: theme,
                            icon: PhosphorIconsLight.clipboardText,
                            label:
                                'Copy filtered (${visibleHighlights.length}) as Markdown',
                          ),
                        ),
                        PopupMenuItem<_NotesExportAction>(
                          value: _NotesExportAction.copyAll,
                          child: _buildExportMenuRow(
                            theme: theme,
                            icon: PhosphorIconsLight.clipboardText,
                            label:
                                'Copy all (${allHighlights.length}) as Markdown',
                          ),
                        ),
                      ];
                    }
                    return [
                      PopupMenuItem<_NotesExportAction>(
                        value: _NotesExportAction.saveAll,
                        child: _buildExportMenuRow(
                          theme: theme,
                          icon: PhosphorIconsLight.fileMd,
                          label: 'Save as Markdown (.md)',
                        ),
                      ),
                      PopupMenuItem<_NotesExportAction>(
                        value: _NotesExportAction.copyAll,
                        child: _buildExportMenuRow(
                          theme: theme,
                          icon: PhosphorIconsLight.clipboardText,
                          label: 'Copy all as Markdown',
                        ),
                      ),
                    ];
                  },
                ),
              const SizedBox(width: Spacing.xxs),
              TextButton.icon(
                onPressed: () {
                  setState(() {
                    _isMultiSelectMode = !_isMultiSelectMode;
                    if (!_isMultiSelectMode) {
                      _selectedHighlightIds.clear();
                    }
                  });
                },
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Spacing.xs,
                    vertical: 4,
                  ),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  backgroundColor: _isMultiSelectMode
                      ? theme.accent.withValues(alpha: 0.12)
                      : Colors.transparent,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(Radii.sm),
                  ),
                ),
                icon: PhosphorIcon(
                  _isMultiSelectMode
                      ? PhosphorIconsFill.checkSquare
                      : PhosphorIconsLight.checkSquare,
                  size: 15,
                  color: _isMultiSelectMode ? theme.accent : theme.textMuted,
                ),
                label: Text(
                  _isMultiSelectMode ? 'Done' : 'Select',
                  style: AppTypography.micro.copyWith(
                    color: _isMultiSelectMode
                        ? theme.accent
                        : theme.textPrimary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: Spacing.xs),

          // Row 2: Horizontal Filter Chips (All, Colors, Underline, Has Note)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                InkWell(
                  onTap: () {
                    setState(() {
                      _selectedColorFilters.clear();
                      _filterHasNoteOnly = false;
                    });
                  },
                  borderRadius: BorderRadius.circular(Radii.sm),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Spacing.xs,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: !hasActiveFilters
                          ? theme.accent.withValues(alpha: 0.12)
                          : theme.bgCanvas,
                      borderRadius: BorderRadius.circular(Radii.sm),
                      border: Border.all(
                        color: !hasActiveFilters
                            ? theme.accent
                            : theme.borderSubtle,
                      ),
                    ),
                    child: Text(
                      'All',
                      style: AppTypography.micro.copyWith(
                        color: !hasActiveFilters
                            ? theme.accent
                            : theme.textMuted,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: Spacing.xs),
                for (final c
                    in AccessibilityPalette.highlightPaletteEntries(
                      isDark: theme.isDark,
                      colorblindSafe: ref.watch(
                        readerSettingsProvider.select(
                          (s) => s.colorblindSafePalette,
                        ),
                      ),
                    )) ...[
                  _buildFilterColorChip(
                    theme: theme,
                    label: c.label,
                    hex: c.hex,
                    color: c.color,
                  ),
                  const SizedBox(width: 6),
                ],
                _buildFilterUnderlineChip(theme: theme),
                Container(
                  height: 16,
                  width: 1,
                  margin: const EdgeInsets.symmetric(horizontal: Spacing.xs),
                  color: theme.borderSubtle,
                ),
                InkWell(
                  onTap: () {
                    setState(() {
                      _filterHasNoteOnly = !_filterHasNoteOnly;
                    });
                  },
                  borderRadius: BorderRadius.circular(Radii.sm),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Spacing.xs,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: _filterHasNoteOnly
                          ? theme.accent.withValues(alpha: 0.12)
                          : theme.bgCanvas,
                      borderRadius: BorderRadius.circular(Radii.sm),
                      border: Border.all(
                        color: _filterHasNoteOnly
                            ? theme.accent
                            : theme.borderSubtle,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        PhosphorIcon(
                          _filterHasNoteOnly
                              ? PhosphorIconsFill.chatTeardropText
                              : PhosphorIconsLight.chatTeardropText,
                          size: 13,
                          color: _filterHasNoteOnly
                              ? theme.accent
                              : theme.textMuted,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          'Has Note',
                          style: AppTypography.micro.copyWith(
                            color: _filterHasNoteOnly
                                ? theme.accent
                                : theme.textMuted,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildExportMenuRow({
    required ReaderThemeData theme,
    required PhosphorIconData icon,
    required String label,
  }) {
    return Row(
      children: [
        PhosphorIcon(icon, size: 16, color: theme.textPrimary),
        const SizedBox(width: Spacing.xs),
        Flexible(
          child: Text(
            label,
            style: AppTypography.body.copyWith(
              color: theme.textPrimary,
              fontSize: 13,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildFilterColorChip({
    required ReaderThemeData theme,
    required String label,
    required String hex,
    required Color color,
  }) {
    final normalized = hex.toLowerCase();
    final isSelected = _selectedColorFilters.contains(normalized);
    return Semantics(
      button: true,
      selected: isSelected,
      label: 'Filter $label highlights',
      excludeSemantics: true,
      child: Tooltip(
        message: 'Filter $label',
        child: InkWell(
        onTap: () {
          setState(() {
            if (isSelected) {
              _selectedColorFilters.remove(normalized);
            } else {
              _selectedColorFilters.add(normalized);
            }
          });
        },
        borderRadius: BorderRadius.circular(12),
        child: Container(
          width: 22,
          height: 22,
          decoration: BoxDecoration(
            color: color,
            shape: BoxShape.circle,
            border: Border.all(
              color: isSelected ? theme.accent : Colors.black26,
              width: isSelected ? 2.5 : 1.0,
            ),
          ),
        ),
      ),
      ),
    );
  }

  Widget _buildFilterUnderlineChip({required ReaderThemeData theme}) {
    final isSelected = _selectedColorFilters.contains('underline');
    return Semantics(
      button: true,
      selected: isSelected,
      label: 'Filter underline highlights',
      excludeSemantics: true,
      child: Tooltip(
        message: 'Filter Underline',
        child: InkWell(
        onTap: () {
          setState(() {
            if (isSelected) {
              _selectedColorFilters.remove('underline');
            } else {
              _selectedColorFilters.add('underline');
            }
          });
        },
        borderRadius: BorderRadius.circular(12),
        child: Container(
          width: 22,
          height: 22,
          decoration: BoxDecoration(
            color: isSelected
                ? theme.accent.withValues(alpha: 0.16)
                : theme.bgCanvas,
            shape: BoxShape.circle,
            border: Border.all(
              color: isSelected ? theme.accent : theme.borderSubtle,
              width: isSelected ? 2.0 : 1.0,
            ),
          ),
          child: Center(
            child: Text(
              'U',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.bold,
                decoration: TextDecoration.underline,
                decorationThickness: 2.0,
                color: isSelected ? theme.accent : theme.textPrimary,
              ),
            ),
          ),
        ),
      ),
      ),
    );
  }

  Widget _buildFeedbackBanner(ReaderThemeData theme) {
    final banner = _feedbackBanner!;
    final borderColor = banner.isError
        ? Colors.redAccent
        : theme.accent.withValues(alpha: 0.45);
    final iconColor = banner.isError ? Colors.redAccent : theme.accent;

    return Container(
      margin: const EdgeInsets.fromLTRB(Spacing.sm, Spacing.xs, Spacing.sm, 0),
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.sm,
        vertical: Spacing.xs,
      ),
      decoration: BoxDecoration(
        color: theme.bgCanvas,
        borderRadius: BorderRadius.circular(Radii.sm),
        border: Border.all(color: borderColor),
      ),
      child: Row(
        children: [
          PhosphorIcon(
            banner.isError
                ? PhosphorIconsLight.warningCircle
                : PhosphorIconsFill.checkCircle,
            size: 15,
            color: iconColor,
          ),
          const SizedBox(width: Spacing.xs),
          Expanded(
            child: Text(
              banner.message,
              style: AppTypography.micro.copyWith(
                color: theme.textPrimary,
                fontSize: 11,
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          IconButton(
            tooltip: 'Dismiss',
            icon: PhosphorIcon(
              PhosphorIconsLight.x,
              size: 14,
              color: theme.textMuted,
            ),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
            onPressed: () {
              _feedbackTimer?.cancel();
              setState(() {
                _feedbackBanner = null;
              });
            },
          ),
        ],
      ),
    );
  }

  Widget _buildFilteredEmptyState(ReaderThemeData theme) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(Spacing.lg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            PhosphorIcon(
              PhosphorIconsLight.funnel,
              size: 40,
              color: theme.textMuted,
            ),
            const SizedBox(height: Spacing.sm),
            Text(
              'No Matching Highlights',
              style: AppTypography.headline.copyWith(color: theme.textPrimary),
            ),
            const SizedBox(height: Spacing.xxs),
            Text(
              'Adjust or clear your active filters to see annotations.',
              style: AppTypography.micro.copyWith(color: theme.textMuted),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: Spacing.sm),
            TextButton(
              onPressed: () {
                setState(() {
                  _selectedColorFilters.clear();
                  _filterHasNoteOnly = false;
                });
              },
              child: Text(
                'Clear Filters',
                style: TextStyle(color: theme.accent),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBatchActionBar({
    required ReaderThemeData theme,
    required List<String> selectedVisibleIds,
  }) {
    final hasSelection = selectedVisibleIds.isNotEmpty;
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.sm,
        vertical: Spacing.xs,
      ),
      color: theme.bgCard,
      child: Row(
        children: [
          Opacity(
            opacity: hasSelection ? 1.0 : 0.4,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final c
                    in AccessibilityPalette.highlightPaletteEntries(
                      isDark: theme.isDark,
                      colorblindSafe: ref.watch(
                        readerSettingsProvider.select(
                          (s) => s.colorblindSafePalette,
                        ),
                      ),
                    ))
                  Semantics(
                    button: true,
                    enabled: hasSelection,
                    label: 'Recolor ${c.label}',
                    excludeSemantics: true,
                    child: Tooltip(
                      message: 'Recolor ${c.label}',
                      child: InkWell(
                        onTap: hasSelection
                            ? () => _applyBatchRecolor(
                                selectedVisibleIds,
                                c.hex,
                                c.label,
                              )
                            : null,
                        borderRadius: BorderRadius.circular(12),
                        child: Container(
                          width: 22,
                          height: 22,
                          margin: const EdgeInsets.symmetric(horizontal: 3),
                          decoration: BoxDecoration(
                            color: c.color,
                            shape: BoxShape.circle,
                            border: Border.all(color: Colors.black26),
                          ),
                        ),
                      ),
                    ),
                  ),
                Tooltip(
                  message: 'Recolor Underline',
                  child: InkWell(
                    onTap: hasSelection
                        ? () => _applyBatchRecolor(
                            selectedVisibleIds,
                            'underline',
                            'Underline',
                          )
                        : null,
                    borderRadius: BorderRadius.circular(12),
                    child: Container(
                      width: 22,
                      height: 22,
                      margin: const EdgeInsets.symmetric(horizontal: 3),
                      decoration: BoxDecoration(
                        color: theme.bgCanvas,
                        shape: BoxShape.circle,
                        border: Border.all(color: theme.borderSubtle),
                      ),
                      child: Center(
                        child: Text(
                          'U',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                            decoration: TextDecoration.underline,
                            decorationThickness: 2.0,
                            color: theme.textPrimary,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const Spacer(),
          TextButton.icon(
            onPressed: hasSelection
                ? () => _confirmBatchDelete(theme, selectedVisibleIds)
                : null,
            style: TextButton.styleFrom(
              foregroundColor: Colors.redAccent,
              padding: const EdgeInsets.symmetric(
                horizontal: Spacing.xs,
                vertical: 6,
              ),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            icon: const PhosphorIcon(
              PhosphorIconsLight.trash,
              size: 16,
              color: Colors.redAccent,
            ),
            label: Text(
              'Delete (${selectedVisibleIds.length})',
              style: AppTypography.micro.copyWith(
                color: hasSelection ? Colors.redAccent : theme.textMuted,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _handleExportAction({
    required _NotesExportAction action,
    required List<Highlight> allHighlights,
    required List<Highlight> visibleHighlights,
  }) async {
    final targetHighlights = switch (action) {
      _NotesExportAction.saveFiltered ||
      _NotesExportAction.copyFiltered => visibleHighlights,
      _NotesExportAction.saveAll || _NotesExportAction.copyAll => allHighlights,
    };

    if (targetHighlights.isEmpty) {
      _showFeedback('No highlights to export');
      return;
    }

    final coordinator = ref.read(annotationExportCoordinatorProvider);
    try {
      switch (action) {
        case _NotesExportAction.saveFiltered:
        case _NotesExportAction.saveAll:
          final result = await coordinator.saveHighlightsAsMarkdown(
            documentId: widget.documentId,
            filePath: widget.filePath,
            highlights: targetHighlights,
            documentTitle: widget.documentTitle,
            documentAuthor: widget.documentAuthor,
          );
          if (!mounted) return;
          switch (result) {
            case AnnotationSaveSuccess(:final fileName, :final count):
              _showFeedback('Saved $count notes to $fileName');
            case AnnotationSaveCancelled():
              break;
          }
        case _NotesExportAction.copyFiltered:
        case _NotesExportAction.copyAll:
          final count = await coordinator.copyHighlightsAsMarkdown(
            documentId: widget.documentId,
            filePath: widget.filePath,
            highlights: targetHighlights,
            documentTitle: widget.documentTitle,
            documentAuthor: widget.documentAuthor,
          );
          if (!mounted) return;
          _showFeedback('Copied $count notes as Markdown');
      }
    } catch (e) {
      if (!mounted) return;
      _showFeedback('Failed to export notes: $e', isError: true);
    }
  }

  Future<void> _applyBatchRecolor(
    List<String> ids,
    String colorHex,
    String label,
  ) async {
    try {
      await ref
          .read(highlightsControllerProvider)
          .updateHighlightsColorBatch(ids, colorHex);
      if (!mounted) return;
      setState(() {
        _isMultiSelectMode = false;
        _selectedHighlightIds.clear();
      });
      _showFeedback('Updated ${ids.length} highlights to $label');
    } catch (e) {
      if (!mounted) return;
      _showFeedback('Failed to update highlights: $e', isError: true);
    }
  }

  Future<void> _confirmBatchDelete(
    ReaderThemeData theme,
    List<String> ids,
  ) async {
    final count = ids.length;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: theme.bgCard,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Radii.md),
          side: BorderSide(color: theme.borderSubtle),
        ),
        title: Text(
          'Delete $count Highlight${count == 1 ? '' : 's'}?',
          style: AppTypography.headline.copyWith(
            color: theme.textPrimary,
            fontSize: 16,
          ),
        ),
        content: Text(
          'This will permanently remove the selected highlight${count == 1 ? '' : 's'} and any attached notes.',
          style: AppTypography.body.copyWith(color: theme.textPrimary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(false),
            child: Text('Cancel', style: TextStyle(color: theme.textMuted)),
          ),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: Colors.redAccent),
            onPressed: () => Navigator.of(dialogCtx).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;
    try {
      await ref.read(highlightsControllerProvider).deleteHighlightsBatch(ids);
      if (!mounted) return;
      setState(() {
        _isMultiSelectMode = false;
        _selectedHighlightIds.clear();
      });
      _showFeedback('Deleted $count highlight${count == 1 ? '' : 's'}');
    } catch (e) {
      if (!mounted) return;
      _showFeedback('Failed to delete highlights: $e', isError: true);
    }
  }

  String _formatDate(DateTime dt) {
    final months = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    final hour = dt.hour == 0 ? 12 : (dt.hour > 12 ? dt.hour - 12 : dt.hour);
    final ampm = dt.hour >= 12 ? 'PM' : 'AM';
    final minute = dt.minute.toString().padLeft(2, '0');
    return '${months[dt.month - 1]} ${dt.day}, ${dt.year} • $hour:$minute $ampm';
  }

  Widget _buildSearchResultsBody(
    ReaderThemeData theme,
    SearchState searchState,
  ) {
    return Column(
      children: [
        // Result count or progress header
        Container(
          padding: const EdgeInsets.symmetric(
            horizontal: Spacing.md,
            vertical: Spacing.xxs,
          ),
          alignment: Alignment.centerLeft,
          color: theme.bgCard.withValues(alpha: 0.5),
          child: Row(
            children: [
              if (searchState.isSearching) ...[
                SizedBox(
                  width: 10,
                  height: 10,
                  child: CircularProgressIndicator(
                    strokeWidth: 1.5,
                    color: theme.accent,
                  ),
                ),
                const SizedBox(width: Spacing.xs),
              ],
              Text(
                searchState.isSearching
                    ? (searchState.totalUnits > 0
                          ? 'Searching (${searchState.totalMatches} found · ${searchState.scannedUnits}/${searchState.totalUnits})…'
                          : 'Searching (${searchState.totalMatches} found)…')
                    : '${searchState.totalMatches} ${searchState.totalMatches == 1 ? "match" : "matches"} found',
                style: AppTypography.micro.copyWith(
                  color: theme.textMuted,
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        ),

        // Results list or Empty State
        Expanded(child: _buildSearchResultsContent(theme, searchState)),
      ],
    );
  }

  Widget _buildSearchResultsContent(
    ReaderThemeData theme,
    SearchState searchState,
  ) {
    final errorMessage = searchState.errorMessage;
    if (!searchState.isSearching &&
        errorMessage != null &&
        errorMessage.isNotEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(Spacing.xl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              PhosphorIcon(
                PhosphorIconsLight.warningCircle,
                size: 40,
                color: theme.isDark
                    ? const Color(0xFFEF5350)
                    : const Color(0xFFE53935),
              ),
              const SizedBox(height: Spacing.sm),
              Text(
                'Search Failed',
                style: AppTypography.headline.copyWith(
                  color: theme.textPrimary,
                  fontSize: 15,
                ),
              ),
              const SizedBox(height: Spacing.xs),
              Text(
                errorMessage,
                textAlign: TextAlign.center,
                style: AppTypography.micro.copyWith(
                  color: theme.textMuted,
                  fontSize: 12,
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (!searchState.isSearching && searchState.matches.isEmpty) {
      final isNoExtractableText = !searchState.hasExtractableText;
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(Spacing.xl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              PhosphorIcon(
                PhosphorIconsLight.magnifyingGlass,
                size: 40,
                color: theme.textMuted.withValues(alpha: 0.4),
              ),
              const SizedBox(height: Spacing.sm),
              Text(
                isNoExtractableText
                    ? 'No Searchable Text'
                    : 'No Results Found',
                style: AppTypography.headline.copyWith(
                  color: theme.textPrimary,
                  fontSize: 15,
                ),
              ),
              const SizedBox(height: Spacing.xs),
              Text(
                isNoExtractableText
                    ? 'No searchable text found in this document (it may be scanned or image-only).'
                    : 'No matches found for "${_searchController.text.trim()}". Try a different search term.',
                textAlign: TextAlign.center,
                style: AppTypography.micro.copyWith(
                  color: theme.textMuted,
                  fontSize: 12,
                ),
              ),
            ],
          ),
        ),
      );
    }

    final isReflowable = DocumentFormat.isReflowable(widget.filePath);

    return ListView.builder(
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.sm,
        vertical: Spacing.xs,
      ),
      itemCount: searchState.groups.length,
      itemBuilder: (context, groupIdx) {
        final group = searchState.groups[groupIdx];
        return Padding(
          padding: const EdgeInsets.only(bottom: Spacing.sm),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Chapter / Page header
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: Spacing.xs,
                  vertical: Spacing.xs,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        group.chapterTitle?.isNotEmpty == true
                            ? group.chapterTitle!
                            : (isReflowable
                                  ? 'Chapter ${group.chapterIndex + 1}'
                                  : 'Page ${group.chapterIndex + 1}'),
                        style: AppTypography.headline.copyWith(
                          color: theme.accent,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: Spacing.xs),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: theme.accent.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        '${group.count}',
                        style: AppTypography.micro.copyWith(
                          color: theme.accent,
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),

              // Match cards in this chapter
              ...group.matches.map((match) {
                final isCurrentActive = searchState.activeMatch?.id == match.id;
                return Padding(
                  padding: const EdgeInsets.only(bottom: Spacing.xs),
                  child: InkWell(
                    onTap: () {
                      ref
                          .read(searchControllerProvider.notifier)
                          .selectMatch(match);
                      if (widget.onSelectSearchMatch != null) {
                        widget.onSelectSearchMatch!(match);
                      } else {
                        widget.onSelectAnchor?.call(match.startAnchor);
                        if (widget.onSelectAnchor == null) {
                          widget.onSelectPage(match.startAnchor.chapterIndex);
                        }
                        Navigator.of(context).pop();
                      }
                    },
                    borderRadius: BorderRadius.circular(Radii.sm),
                    child: Container(
                      padding: const EdgeInsets.all(Spacing.xs),
                      decoration: BoxDecoration(
                        color: isCurrentActive
                            ? theme.accent.withValues(alpha: 0.10)
                            : theme.bgCard,
                        borderRadius: BorderRadius.circular(Radii.sm),
                        border: Border.all(
                          color: isCurrentActive
                              ? theme.accent.withValues(alpha: 0.5)
                              : (theme.isDark
                                    ? Colors.white10
                                    : Colors.black12),
                        ),
                      ),
                      child: _buildSnippetRichText(theme, match),
                    ),
                  ),
                );
              }),
            ],
          ),
        );
      },
    );
  }

  Widget _buildSnippetRichText(ReaderThemeData theme, SearchMatch match) {
    final snippet = match.snippet;
    final start = match.snippetMatchStart.clamp(0, snippet.length);
    final end = match.snippetMatchEnd.clamp(0, snippet.length);

    if (start >= end) {
      return Text(
        snippet,
        style: AppTypography.body.copyWith(
          color: theme.textPrimary,
          fontSize: 12,
        ),
      );
    }

    final before = snippet.substring(0, start);
    final term = snippet.substring(start, end);
    final after = snippet.substring(end);

    return RichText(
      maxLines: 3,
      overflow: TextOverflow.ellipsis,
      text: TextSpan(
        style: AppTypography.body.copyWith(
          color: theme.textMuted,
          fontSize: 12,
          height: 1.4,
        ),
        children: [
          TextSpan(text: before),
          TextSpan(
            text: term,
            style: TextStyle(
              color: theme.isDark ? Colors.white : Colors.black,
              backgroundColor: theme.isDark
                  ? const Color(0xFFFF9800).withValues(alpha: 0.5)
                  : const Color(0xFFFFD54F).withValues(alpha: 0.6),
              fontWeight: FontWeight.bold,
            ),
          ),
          TextSpan(text: after),
        ],
      ),
    );
  }

  List<_FlattenedTocItem> _flattenToc(List<TocEntry> entries) {
    final result = <_FlattenedTocItem>[];

    void traverse(List<TocEntry> list, int depth) {
      for (final entry in list) {
        result.add(_FlattenedTocItem(entry: entry, depth: depth));
        if (entry.children.isNotEmpty) {
          traverse(entry.children, depth + 1);
        }
      }
    }

    traverse(entries, 0);
    return result;
  }
}

class _FlattenedTocItem {
  const _FlattenedTocItem({required this.entry, required this.depth});
  final TocEntry entry;
  final int depth;
}
