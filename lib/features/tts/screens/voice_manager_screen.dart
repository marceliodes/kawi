import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:phosphoricons_flutter/phosphoricons_flutter.dart';

import '../../../core/theme/reader_theme.dart';
import '../../../core/theme/spacing.dart';
import '../../../core/theme/typography.dart';
import '../models/tts_models.dart';
import '../providers/voice_manager_provider.dart';
import '../providers/voice_preview_provider.dart';

/// Modal bottom sheet or dedicated view for managing TTS voice models.
///
/// Packaging & UI hierarchy:
/// - Kokoro: Single engine card with ONE download button (~85 MB INT8 model).
///   Once installed, provides a dropdown/selector to choose between the 6 voice styles
///   without requiring additional downloads.
/// - Piper: Individual downloadable models with individual download buttons.
/// - Percentage progress bar: Shows clear percentage and progress indicator for active downloads.
/// - Zero-Model state: Informative alert banner when no engines are installed.
class VoiceManagerScreen extends ConsumerStatefulWidget {
  const VoiceManagerScreen({super.key});

  static Future<void> show(BuildContext context) {
    FocusManager.instance.primaryFocus?.unfocus();
    return showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (context) => const VoiceManagerScreen(),
    );
  }

  @override
  ConsumerState<VoiceManagerScreen> createState() => _VoiceManagerScreenState();
}

class _VoiceManagerScreenState extends ConsumerState<VoiceManagerScreen> {
  late final VoicePreviewNotifier _previewNotifier;
  String? _auditionKokoroVoiceId;

  @override
  void initState() {
    super.initState();
    _previewNotifier = ref.read(voicePreviewProvider.notifier);
  }

  @override
  void dispose() {
    _previewNotifier.stopPreview(unloadNonActivePreviewEngine: true);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = ReaderTheme.of(context);
    final voiceState = ref.watch(voiceManagerProvider);
    final previewState = ref.watch(voicePreviewProvider);
    final mediaPadding = MediaQuery.paddingOf(context);

    return Container(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height * 0.85,
      ),
      decoration: BoxDecoration(
        color: theme.bgCard,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.15),
            blurRadius: 16,
            offset: const Offset(0, -4),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Drag handle
          Center(
            child: Container(
              margin: const EdgeInsets.only(
                top: Spacing.sm,
                bottom: Spacing.xs,
              ),
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: theme.textMuted.withValues(alpha: 0.3),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),

          // Header
          Padding(
            padding: EdgeInsets.fromLTRB(
              Spacing.lg + mediaPadding.left,
              Spacing.xs,
              Spacing.lg + mediaPadding.right,
              Spacing.xs,
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Voice Manager',
                        style: AppTypography.headline.copyWith(
                          color: theme.textPrimary,
                          fontSize: 18,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        voiceState.hasInstalledModels
                            ? 'Total TTS storage: ${_formatBytes(voiceState.totalDiskUsageBytes)} · ${voiceState.installedSummaryLabel}'
                            : 'Total TTS storage: ${_formatBytes(voiceState.totalDiskUsageBytes)}',
                        style: AppTypography.micro.copyWith(
                          color: theme.textMuted,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'Close',
                  icon: PhosphorIcon(
                    PhosphorIconsLight.x,
                    size: 20,
                    color: theme.textMuted,
                  ),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
          ),

          const Divider(height: 1),

          // Inline preview error banner (always visible regardless of scroll offset)
          if (previewState.status == VoicePreviewStatus.error &&
              previewState.errorMessage != null)
            Padding(
              padding: EdgeInsets.fromLTRB(
                Spacing.md + mediaPadding.left,
                Spacing.sm,
                Spacing.md + mediaPadding.right,
                0,
              ),
              child: _buildPreviewErrorBanner(
                previewState.errorMessage!,
                theme,
              ),
            ),

          // Content body
          Flexible(
            child: voiceState.isLoading
                ? const Center(
                    child: Padding(
                      padding: EdgeInsets.all(Spacing.xl),
                      child: CircularProgressIndicator(),
                    ),
                  )
                : ListView(
                    padding: EdgeInsets.fromLTRB(
                      Spacing.md + mediaPadding.left,
                      Spacing.md,
                      Spacing.md + mediaPadding.right,
                      Spacing.md + mediaPadding.bottom,
                    ),
                    children: [
                      // Zero-Model warning banner
                      if (!voiceState.hasInstalledModels)
                        Container(
                          margin: const EdgeInsets.only(bottom: Spacing.md),
                          padding: const EdgeInsets.all(Spacing.md),
                          decoration: BoxDecoration(
                            color: Colors.amber.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: Colors.amber.withValues(alpha: 0.4),
                            ),
                          ),
                          child: Row(
                            children: [
                              PhosphorIcon(
                                PhosphorIconsFill.warningCircle,
                                color: Colors.amber.shade700,
                                size: 24,
                              ),
                              const SizedBox(width: Spacing.sm),
                              Expanded(
                                child: Text(
                                  'No TTS engine downloaded. Download a voice model below to enable speech playback.',
                                  style: AppTypography.body.copyWith(
                                    color: theme.textPrimary,
                                    fontWeight: FontWeight.w500,
                                    fontSize: 12,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),

                      // Section: Kokoro Neural Engine
                      _buildSectionHeader(
                        'Neural Engine (Kokoro)',
                        theme,
                        subtitle: TtsEngineType.kokoro.resourceHint,
                      ),
                      const SizedBox(height: Spacing.xs),
                      _buildKokoroEngineCard(
                        context: context,
                        voiceState: voiceState,
                        previewState: previewState,
                        theme: theme,
                      ),

                      const SizedBox(height: Spacing.lg),

                      // Section: Piper Models
                      _buildSectionHeader(
                        'Piper Models (${voiceState.piperVoices.length})',
                        theme,
                        subtitle: TtsEngineType.piper.resourceHint,
                      ),
                      const SizedBox(height: Spacing.xs),
                      ...voiceState.piperVoices.map(
                        (voice) => _buildPiperVoiceCard(
                          context: context,
                          voice: voice,
                          isActive: voiceState.activeVoice?.id == voice.id,
                          isDownloading:
                              voiceState.downloadingModelId == voice.id,
                          downloadProgress: voiceState.downloadProgress,
                          downloadStatus: voiceState.downloadStatus,
                          previewState: previewState,
                          theme: theme,
                        ),
                      ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildSectionHeader(
    String title,
    ReaderThemeData theme, {
    String? subtitle,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Spacing.xs, vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title.toUpperCase(),
            style: AppTypography.micro.copyWith(
              color: theme.textMuted,
              letterSpacing: 0.8,
              fontWeight: FontWeight.w600,
            ),
          ),
          if (subtitle != null) ...[
            const SizedBox(height: 2),
            Text(
              subtitle,
              style: AppTypography.micro.copyWith(
                color: theme.textMuted,
                fontSize: 12,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildKokoroEngineCard({
    required BuildContext context,
    required VoiceManagerState voiceState,
    required VoicePreviewState previewState,
    required ReaderThemeData theme,
  }) {
    final isInstalled = voiceState.isKokoroInstalled;
    final isDownloading = voiceState.isKokoroDownloading;
    final isKokoroActive =
        voiceState.activeVoice?.engineType == TtsEngineType.kokoro;

    // When Kokoro is active, reflect the persisted active speaker.
    // When another engine (e.g., Piper) is active, use local audition state so
    // users can preview all 6 Kokoro speakers non-destructively.
    final activeKokoroVoice = isKokoroActive
        ? voiceState.activeVoice
        : (voiceState.kokoroVoices
                  .where((v) => v.id == _auditionKokoroVoiceId)
                  .firstOrNull ??
              voiceState.preferredKokoroVoice ??
              voiceState.kokoroVoices.firstOrNull);

    return Container(
      margin: const EdgeInsets.only(bottom: Spacing.xs),
      decoration: BoxDecoration(
        color: isKokoroActive
            ? theme.accent.withValues(alpha: 0.08)
            : theme.bgCanvas,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: isKokoroActive ? theme.accent : theme.borderSubtle,
          width: isKokoroActive ? 1.5 : 1.0,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(Spacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                // Radio icon if installed
                if (isInstalled && activeKokoroVoice != null)
                  GestureDetector(
                    onTap: () {
                      ref
                          .read(voiceManagerProvider.notifier)
                          .selectVoice(activeKokoroVoice);
                    },
                    child: Padding(
                      padding: const EdgeInsets.only(right: Spacing.sm),
                      child: PhosphorIcon(
                        isKokoroActive
                            ? PhosphorIconsFill.checkCircle
                            : PhosphorIconsLight.circle,
                        color: isKokoroActive ? theme.accent : theme.textMuted,
                        size: 22,
                      ),
                    ),
                  ),

                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              'Kokoro 82M Neural TTS',
                              style: AppTypography.body.copyWith(
                                color: theme.textPrimary,
                                fontWeight: isKokoroActive
                                    ? FontWeight.w600
                                    : FontWeight.normal,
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
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              'INT8 Quantized',
                              style: AppTypography.micro.copyWith(
                                color: theme.accent,
                                fontSize: 10,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        isInstalled
                            ? 'Installed • ${_formatBytes(voiceState.effectiveKokoroBundleBytes)} on disk • ${voiceState.installedKokoroVoices.length} Voice Styles'
                            : 'All-in-one download • ~86 MB • 6 Voice Styles',
                        style: AppTypography.micro.copyWith(
                          color: theme.textMuted,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),

                // Action button: Delete if installed, Download if available
                if (isInstalled && activeKokoroVoice != null)
                  IconButton(
                    tooltip:
                        'Delete Kokoro engine (${_formatBytes(voiceState.effectiveKokoroBundleBytes)})',
                    icon: PhosphorIcon(
                      PhosphorIconsLight.trash,
                      size: 20,
                      color: Colors.redAccent.withValues(alpha: 0.8),
                    ),
                    onPressed: () => _confirmDeleteKokoro(
                      context,
                      ref,
                      activeKokoroVoice,
                      voiceState.effectiveKokoroBundleBytes,
                      theme,
                    ),
                  )
                else if (isDownloading)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: Spacing.xs,
                        ),
                        child: Text(
                          voiceState.downloadPercentage,
                          style: AppTypography.micro.copyWith(
                            color: theme.accent,
                            fontWeight: FontWeight.w700,
                            fontSize: 13,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Cancel download',
                        visualDensity: VisualDensity.compact,
                        icon: PhosphorIcon(
                          PhosphorIconsLight.xCircle,
                          size: 20,
                          color: theme.textMuted,
                        ),
                        onPressed: () {
                          ref
                              .read(voiceManagerProvider.notifier)
                              .cancelDownload();
                        },
                      ),
                    ],
                  )
                else
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      foregroundColor: theme.accent,
                      backgroundColor: theme.accent.withValues(alpha: 0.1),
                      padding: const EdgeInsets.symmetric(
                        horizontal: Spacing.sm,
                        vertical: Spacing.xs,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                    icon: const PhosphorIcon(
                      PhosphorIconsLight.downloadSimple,
                      size: 16,
                    ),
                    label: const Text('Download Engine'),
                    onPressed: () {
                      ref
                          .read(voiceManagerProvider.notifier)
                          .downloadKokoroEngine();
                    },
                  ),
              ],
            ),

            // Progress bar if downloading
            if (isDownloading) ...[
              const SizedBox(height: Spacing.sm),
              _buildProgressBar(
                progress: voiceState.downloadProgress,
                status: voiceState.downloadStatus,
                theme: theme,
              ),
            ],

            // Voice Style dropdown if installed
            if (isInstalled) ...[
              const SizedBox(height: Spacing.sm),
              const Divider(height: 1),
              const SizedBox(height: Spacing.sm),
              Row(
                children: [
                  Text(
                    'Voice Style:',
                    style: AppTypography.micro.copyWith(
                      color: theme.textMuted,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: Spacing.sm),
                  Expanded(
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      decoration: BoxDecoration(
                        color: theme.bgCard,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: theme.borderSubtle),
                      ),
                      child: DropdownButtonHideUnderline(
                        child: DropdownButton<String>(
                          value: activeKokoroVoice?.id,
                          isExpanded: true,
                          dropdownColor: theme.bgCard,
                          icon: PhosphorIcon(
                            PhosphorIconsLight.caretDown,
                            size: 16,
                            color: theme.textMuted,
                          ),
                          items: voiceState.kokoroVoices.map((voice) {
                            return DropdownMenuItem<String>(
                              value: voice.id,
                              child: Text(
                                voice.name,
                                style: AppTypography.body.copyWith(
                                  color: theme.textPrimary,
                                  fontSize: 13,
                                ),
                              ),
                            );
                          }).toList(),
                          onChanged: (newId) {
                            if (newId != null) {
                              final picked = voiceState.kokoroVoices
                                  .where((v) => v.id == newId)
                                  .firstOrNull;
                              if (picked != null) {
                                if (isKokoroActive) {
                                  ref
                                      .read(voiceManagerProvider.notifier)
                                      .selectVoice(picked);
                                } else {
                                  setState(() {
                                    _auditionKokoroVoiceId = picked.id;
                                  });
                                }
                              }
                            }
                          },
                        ),
                      ),
                    ),
                  ),
                  if (activeKokoroVoice != null) ...[
                    const SizedBox(width: Spacing.xs),
                    _buildPreviewButton(
                      voice: activeKokoroVoice,
                      previewState: previewState,
                      theme: theme,
                    ),
                  ],
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildPiperVoiceCard({
    required BuildContext context,
    required TtsVoiceModel voice,
    required bool isActive,
    required bool isDownloading,
    required double downloadProgress,
    required String downloadStatus,
    required VoicePreviewState previewState,
    required ReaderThemeData theme,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: Spacing.xs),
      decoration: BoxDecoration(
        color: isActive ? theme.accent.withValues(alpha: 0.08) : theme.bgCanvas,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: isActive ? theme.accent : theme.borderSubtle,
          width: isActive ? 1.5 : 1.0,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(Spacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                // Radio checkmark if installed
                if (voice.isInstalled)
                  GestureDetector(
                    onTap: () {
                      ref
                          .read(voiceManagerProvider.notifier)
                          .selectVoice(voice);
                    },
                    child: Padding(
                      padding: const EdgeInsets.only(right: Spacing.sm),
                      child: PhosphorIcon(
                        isActive
                            ? PhosphorIconsFill.checkCircle
                            : PhosphorIconsLight.circle,
                        color: isActive ? theme.accent : theme.textMuted,
                        size: 22,
                      ),
                    ),
                  ),

                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              voice.name,
                              style: AppTypography.body.copyWith(
                                color: theme.textPrimary,
                                fontWeight: isActive
                                    ? FontWeight.w600
                                    : FontWeight.normal,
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
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              'Piper VITS',
                              style: AppTypography.micro.copyWith(
                                color: theme.accent,
                                fontSize: 10,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        voice.isInstalled
                            ? '${voice.locale} • ${_formatBytes(voice.sizeBytes)} on disk'
                            : '${voice.locale} • ~${_formatBytes(voice.sizeBytes)}',
                        style: AppTypography.micro.copyWith(
                          color: theme.textMuted,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),

                // Action buttons: Preview + Delete if installed, Download if available
                if (voice.isInstalled)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _buildPreviewButton(
                        voice: voice,
                        previewState: previewState,
                        theme: theme,
                      ),
                      IconButton(
                        tooltip: 'Delete voice model',
                        icon: PhosphorIcon(
                          PhosphorIconsLight.trash,
                          size: 20,
                          color: Colors.redAccent.withValues(alpha: 0.8),
                        ),
                        onPressed: () =>
                            _confirmDeletePiper(context, ref, voice, theme),
                      ),
                    ],
                  )
                else if (isDownloading)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: Spacing.xs,
                        ),
                        child: Text(
                          '${(downloadProgress * 100).clamp(0, 100).toInt()}%',
                          style: AppTypography.micro.copyWith(
                            color: theme.accent,
                            fontWeight: FontWeight.w700,
                            fontSize: 13,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Cancel download',
                        visualDensity: VisualDensity.compact,
                        icon: PhosphorIcon(
                          PhosphorIconsLight.xCircle,
                          size: 20,
                          color: theme.textMuted,
                        ),
                        onPressed: () {
                          ref
                              .read(voiceManagerProvider.notifier)
                              .cancelDownload();
                        },
                      ),
                    ],
                  )
                else
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      foregroundColor: theme.accent,
                      backgroundColor: theme.accent.withValues(alpha: 0.1),
                      padding: const EdgeInsets.symmetric(
                        horizontal: Spacing.sm,
                        vertical: Spacing.xs,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                    icon: const PhosphorIcon(
                      PhosphorIconsLight.downloadSimple,
                      size: 16,
                    ),
                    label: const Text('Download'),
                    onPressed: () {
                      ref
                          .read(voiceManagerProvider.notifier)
                          .downloadVoice(voice);
                    },
                  ),
              ],
            ),

            if (isDownloading) ...[
              const SizedBox(height: Spacing.sm),
              _buildProgressBar(
                progress: downloadProgress,
                status: downloadStatus,
                theme: theme,
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildPreviewButton({
    required TtsVoiceModel voice,
    required VoicePreviewState previewState,
    required ReaderThemeData theme,
  }) {
    final isLoading = previewState.isLoadingVoice(voice.id);
    final isPlaying = previewState.isPlayingVoice(voice.id);

    if (isLoading) {
      return IconButton(
        tooltip: 'Cancel preview',
        visualDensity: VisualDensity.compact,
        icon: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: theme.accent,
          ),
        ),
        onPressed: () => ref.read(voicePreviewProvider.notifier).stopPreview(),
      );
    }

    if (isPlaying) {
      return IconButton(
        tooltip: 'Stop preview',
        visualDensity: VisualDensity.compact,
        icon: PhosphorIcon(
          PhosphorIconsFill.stopCircle,
          size: 22,
          color: theme.accent,
        ),
        onPressed: () => ref.read(voicePreviewProvider.notifier).stopPreview(),
      );
    }

    return IconButton(
      tooltip: 'Preview ${voice.name}',
      visualDensity: VisualDensity.compact,
      icon: PhosphorIcon(
        PhosphorIconsLight.playCircle,
        size: 22,
        color: theme.accent,
      ),
      onPressed: () =>
          ref.read(voicePreviewProvider.notifier).togglePreview(voice),
    );
  }

  Widget _buildPreviewErrorBanner(String message, ReaderThemeData theme) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.md,
        vertical: Spacing.sm,
      ),
      decoration: BoxDecoration(
        color: Colors.redAccent.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.redAccent.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          const PhosphorIcon(
            PhosphorIconsFill.warningCircle,
            color: Colors.redAccent,
            size: 20,
          ),
          const SizedBox(width: Spacing.sm),
          Expanded(
            child: Text(
              message,
              style: AppTypography.micro.copyWith(
                color: theme.textPrimary,
                fontSize: 12,
              ),
            ),
          ),
          IconButton(
            tooltip: 'Dismiss preview error',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
            icon: PhosphorIcon(
              PhosphorIconsLight.x,
              size: 16,
              color: theme.textMuted,
            ),
            onPressed: () =>
                ref.read(voicePreviewProvider.notifier).clearError(),
          ),
        ],
      ),
    );
  }

  Widget _buildProgressBar({
    required double progress,
    required String status,
    required ReaderThemeData theme,
  }) {
    final pct = (progress * 100).clamp(0, 100).toInt();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Expanded(
              child: Text(
                status.isNotEmpty ? status : 'Downloading...',
                style: AppTypography.micro.copyWith(
                  color: theme.textMuted,
                  fontSize: 11,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: Spacing.xs),
            Text(
              '$pct%',
              style: AppTypography.micro.copyWith(
                color: theme.accent,
                fontWeight: FontWeight.w700,
                fontSize: 11,
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(
            value: progress > 0 ? progress : null,
            backgroundColor: theme.borderSubtle,
            valueColor: AlwaysStoppedAnimation<Color>(theme.accent),
            minHeight: 6,
          ),
        ),
      ],
    );
  }

  void _confirmDeleteKokoro(
    BuildContext context,
    WidgetRef ref,
    TtsVoiceModel voice,
    int kokoroBytes,
    ReaderThemeData theme,
  ) {
    showDialog(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: theme.bgCard,
        title: Text(
          'Delete Kokoro Engine?',
          style: AppTypography.headline.copyWith(
            color: theme.textPrimary,
            fontSize: 16,
          ),
        ),
        content: Text(
          'Are you sure you want to delete the Kokoro 82M engine and all 6 voice styles? This will free up ${_formatBytes(kokoroBytes)} of disk space.',
          style: AppTypography.body.copyWith(color: theme.textPrimary),
        ),
        actions: [
          TextButton(
            child: Text('Cancel', style: TextStyle(color: theme.textMuted)),
            onPressed: () => Navigator.of(dialogCtx).pop(),
          ),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: Colors.redAccent),
            child: const Text('Delete Engine'),
            onPressed: () {
              Navigator.of(dialogCtx).pop();
              ref.read(voiceManagerProvider.notifier).deleteVoice(voice);
            },
          ),
        ],
      ),
    );
  }

  void _confirmDeletePiper(
    BuildContext context,
    WidgetRef ref,
    TtsVoiceModel voice,
    ReaderThemeData theme,
  ) {
    showDialog(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: theme.bgCard,
        title: Text(
          'Delete Voice Model?',
          style: AppTypography.headline.copyWith(
            color: theme.textPrimary,
            fontSize: 16,
          ),
        ),
        content: Text(
          'Are you sure you want to delete "${voice.name}"? This will free up ${_formatBytes(voice.sizeBytes)} of disk space.',
          style: AppTypography.body.copyWith(color: theme.textPrimary),
        ),
        actions: [
          TextButton(
            child: Text('Cancel', style: TextStyle(color: theme.textMuted)),
            onPressed: () => Navigator.of(dialogCtx).pop(),
          ),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: Colors.redAccent),
            child: const Text('Delete'),
            onPressed: () {
              Navigator.of(dialogCtx).pop();
              ref.read(voiceManagerProvider.notifier).deleteVoice(voice);
            },
          ),
        ],
      ),
    );
  }

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}
