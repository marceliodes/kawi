import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:phosphoricons_flutter/phosphoricons_flutter.dart';

import '../../core/database/app_database.dart';
import '../../core/theme/reader_theme.dart';
import '../../core/theme/spacing.dart';
import '../../core/theme/typography.dart';
import '../../features/library/models/library_backup_models.dart';
import '../../features/library/services/backup_coordinator.dart';

/// Data Safety (Backup & Restore) tab rendered inside `SettingsModal`.
class DataBackupTab extends ConsumerStatefulWidget {
  const DataBackupTab({super.key});

  @override
  ConsumerState<DataBackupTab> createState() => _DataBackupTabState();
}

class _DataBackupTabState extends ConsumerState<DataBackupTab> {
  bool _isExporting = false;
  bool _isRestoring = false;
  _DataTabBanner? _banner;

  bool get _isBusy => _isExporting || _isRestoring;

  Future<void> _handleExport() async {
    if (_isBusy) return;
    setState(() {
      _isExporting = true;
      _banner = null;
    });

    try {
      final result = await ref.read(backupCoordinatorProvider).exportBackup();
      if (!mounted) return;
      switch (result) {
        case BackupExportSuccess(:final fileName, :final preview):
          setState(() {
            _banner = _DataTabBanner(
              isError: false,
              title: 'Backup exported to $fileName',
              detail:
                  '${preview.bookCount} books, ${preview.shelfCount} shelves, '
                  '${preview.bookmarkCount} bookmarks, '
                  '${preview.highlightCount} highlights.',
            );
          });
        case BackupExportCancelled():
          break;
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _banner = _DataTabBanner(
          isError: true,
          title: 'Backup export failed',
          detail: '$e',
        );
      });
    } finally {
      if (mounted) {
        setState(() => _isExporting = false);
      }
    }
  }

  Future<void> _handleRestore() async {
    if (_isBusy) return;
    setState(() {
      _isRestoring = true;
      _banner = null;
    });

    try {
      final coordinator = ref.read(backupCoordinatorProvider);
      final selection = await coordinator.pickAndValidateBackup();
      if (!mounted || selection == null) return;

      setState(() => _isRestoring = false);
      final confirmed = await _showRestoreConfirmationDialog(
        context,
        selection,
      );
      if (!mounted || confirmed != true) return;

      setState(() => _isRestoring = true);
      final summary = await coordinator.applyValidatedBackup(selection.payload);
      if (!mounted) return;

      final unmatchedNote = summary.unmatchedBooks > 0
          ? ' • ${summary.unmatchedBooks} unmatched '
                'book${summary.unmatchedBooks == 1 ? '' : 's'} skipped'
          : '';

      setState(() {
        _banner = _DataTabBanner(
          isError: false,
          title: 'Backup restored from ${selection.fileName}',
          detail:
              'Matched ${summary.matchedBooks} '
              'book${summary.matchedBooks == 1 ? '' : 's'} '
              '(${summary.matchedByHash} by hash, '
              '${summary.matchedByMetadata} by metadata)$unmatchedNote. '
              'Merged ${summary.shelvesCreated} new shelves, '
              '${summary.readingProgressUpdated} progress updates, '
              '${summary.bookmarksMerged} bookmarks, '
              '${summary.highlightsMerged} highlights, and '
              '${summary.preferencesRestored} preferences.',
        );
      });
    } on BackupValidationException catch (e) {
      if (!mounted) return;
      setState(() {
        _banner = _DataTabBanner(
          isError: true,
          title: 'Invalid backup file',
          detail: e.message,
        );
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _banner = _DataTabBanner(
          isError: true,
          title: 'Backup restore failed',
          detail: '$e',
        );
      });
    } finally {
      if (mounted) {
        setState(() => _isRestoring = false);
      }
    }
  }

  Future<bool?> _showRestoreConfirmationDialog(
    BuildContext context,
    ValidatedBackupSelection selection,
  ) {
    final theme = ReaderTheme.of(context);
    final preview = selection.preview;
    final exportedLocal = preview.exportedAt.toLocal();
    final dateLabel =
        '${exportedLocal.year.toString().padLeft(4, '0')}-'
        '${exportedLocal.month.toString().padLeft(2, '0')}-'
        '${exportedLocal.day.toString().padLeft(2, '0')} '
        '${exportedLocal.hour.toString().padLeft(2, '0')}:'
        '${exportedLocal.minute.toString().padLeft(2, '0')}';

    final annotationTotal = preview.bookmarkCount + preview.highlightCount;

    return showDialog<bool>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.35),
      builder: (dialogContext) => AlertDialog(
        backgroundColor: theme.bgCard,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Radii.md),
          side: BorderSide(color: theme.borderSubtle),
        ),
        title: Text(
          'Restore Backup?',
          style: AppTypography.headline.copyWith(color: theme.textPrimary),
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'File: ${selection.fileName} (exported $dateLabel)',
                style: AppTypography.micro.copyWith(color: theme.textMuted),
              ),
              const SizedBox(height: Spacing.sm),
              Text(
                'This will safely merge:\n'
                '• ${preview.shelfCount} shelves\n'
                '• $annotationTotal bookmarks & highlights '
                '(${preview.bookmarkCount} bookmarks, '
                '${preview.highlightCount} highlights)\n'
                '• ${preview.readingProgressCount} reading progress entries\n'
                '• ${preview.preferenceCount} reader preferences',
                style: AppTypography.body.copyWith(
                  color: theme.textPrimary,
                  height: 1.45,
                ),
              ),
              const SizedBox(height: Spacing.sm),
              Text(
                'Existing library books and notes will not be deleted. Books not '
                'present in your library are skipped.',
                style: AppTypography.micro.copyWith(
                  color: theme.textMuted,
                  height: 1.4,
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text('Cancel', style: TextStyle(color: theme.textMuted)),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: FilledButton.styleFrom(
              backgroundColor: theme.accent,
              foregroundColor: theme.isDark ? Colors.black : Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(Radii.sm),
              ),
            ),
            child: const Text('Restore Backup'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = ReaderTheme.of(context);
    final summaryAsync = ref.watch(libraryDataSummaryProvider);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildSectionHeader(theme, 'LIBRARY DATA'),
        const SizedBox(height: Spacing.xs),
        summaryAsync.when(
          data: (summary) => _buildSummaryCard(theme, summary),
          loading: () => _buildSummaryCard(
            theme,
            const LibraryDataSummary(
              documentCount: 0,
              shelfCount: 0,
              bookmarkCount: 0,
              highlightCount: 0,
            ),
            isLoading: true,
          ),
          error: (_, _) => _buildSummaryCard(
            theme,
            const LibraryDataSummary(
              documentCount: 0,
              shelfCount: 0,
              bookmarkCount: 0,
              highlightCount: 0,
            ),
          ),
        ),
        const SizedBox(height: Spacing.lg),
        _buildSectionHeader(theme, 'BACKUP & RESTORE'),
        const SizedBox(height: Spacing.xs),
        Container(
          padding: const EdgeInsets.all(Spacing.md),
          decoration: BoxDecoration(
            color: theme.bgCanvas,
            borderRadius: BorderRadius.circular(Radii.md),
            border: Border.all(color: theme.borderSubtle),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Export a portable JSON backup of your shelves, reading '
                'progress, bookmarks, highlights, notes, and reader preferences. '
                'Book files themselves are not included.',
                style: AppTypography.micro.copyWith(
                  color: theme.textMuted,
                  height: 1.45,
                  fontSize: 12,
                ),
              ),
              const SizedBox(height: Spacing.md),
              Wrap(
                spacing: Spacing.sm,
                runSpacing: Spacing.sm,
                children: [
                  FilledButton.icon(
                    key: const Key('export_backup_button'),
                    onPressed: _isBusy ? null : _handleExport,
                    icon: _isExporting
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const PhosphorIcon(
                            PhosphorIconsLight.export,
                            size: 16,
                          ),
                    label: Text(
                      _isExporting ? 'Exporting...' : 'Export Backup (.json)',
                    ),
                    style: FilledButton.styleFrom(
                      backgroundColor: theme.accent,
                      foregroundColor: theme.isDark
                          ? Colors.black
                          : Colors.white,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(Radii.sm),
                      ),
                    ),
                  ),
                  OutlinedButton.icon(
                    key: const Key('restore_backup_button'),
                    onPressed: _isBusy ? null : _handleRestore,
                    icon: _isRestoring
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const PhosphorIcon(
                            PhosphorIconsLight.downloadSimple,
                            size: 16,
                          ),
                    label: Text(
                      _isRestoring ? 'Restoring...' : 'Restore Backup (.json)',
                    ),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: theme.textPrimary,
                      side: BorderSide(color: theme.borderSubtle),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(Radii.sm),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        if (_banner != null) ...[
          const SizedBox(height: Spacing.md),
          _buildBanner(theme, _banner!),
        ],
        const SizedBox(height: Spacing.md),
      ],
    );
  }

  Widget _buildSummaryCard(
    ReaderThemeData theme,
    LibraryDataSummary summary, {
    bool isLoading = false,
  }) {
    Widget statItem(String label, int value) {
      return Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              isLoading ? '—' : '$value',
              style: AppTypography.headline.copyWith(
                color: theme.textPrimary,
                fontSize: 16,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              label,
              style: AppTypography.micro.copyWith(color: theme.textMuted),
            ),
          ],
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(Spacing.md),
      decoration: BoxDecoration(
        color: theme.bgCanvas,
        borderRadius: BorderRadius.circular(Radii.md),
        border: Border.all(color: theme.borderSubtle),
      ),
      child: Row(
        children: [
          statItem('Books', summary.documentCount),
          statItem('Shelves', summary.shelfCount),
          statItem('Bookmarks', summary.bookmarkCount),
          statItem('Highlights', summary.highlightCount),
        ],
      ),
    );
  }

  Widget _buildBanner(ReaderThemeData theme, _DataTabBanner banner) {
    final accent = banner.isError ? Colors.redAccent : theme.accent;
    return Container(
      key: const Key('backup_status_banner'),
      padding: const EdgeInsets.all(Spacing.md),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(Radii.md),
        border: Border.all(color: accent.withValues(alpha: 0.35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          PhosphorIcon(
            banner.isError
                ? PhosphorIconsFill.warningCircle
                : PhosphorIconsFill.checkCircle,
            size: 18,
            color: accent,
          ),
          const SizedBox(width: Spacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  banner.title,
                  style: AppTypography.body.copyWith(
                    color: theme.textPrimary,
                    fontWeight: FontWeight.w600,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  banner.detail,
                  style: AppTypography.micro.copyWith(
                    color: theme.textMuted,
                    height: 1.4,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSectionHeader(ReaderThemeData theme, String title) {
    return Text(
      title,
      style: AppTypography.sectionHeader.copyWith(
        color: theme.textMuted,
        letterSpacing: 0.6,
      ),
    );
  }
}

class _DataTabBanner {
  const _DataTabBanner({
    required this.isError,
    required this.title,
    required this.detail,
  });

  final bool isError;
  final String title;
  final String detail;
}
