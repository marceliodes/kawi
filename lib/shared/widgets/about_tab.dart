import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:phosphoricons_flutter/phosphoricons_flutter.dart';

import '../../core/services/diagnostic_log_coordinator.dart';
import '../../core/theme/reader_theme.dart';
import '../../core/theme/spacing.dart';
import '../../core/theme/theme_provider.dart';
import '../../core/theme/typography.dart';
import '../../core/utils/app_info_service.dart';
import '../../core/utils/app_update_service.dart';
import '../../core/utils/url_launcher_helper.dart';
import '../../features/reader/providers/reader_settings_provider.dart';
import '../../features/tts/models/tts_models.dart';
import '../../features/tts/providers/tts_provider.dart';
import '../../features/tts/providers/voice_manager_provider.dart';
import 'keyboard_shortcuts_dialog.dart';

/// Kawi-native About tab rendered inside [SettingsModal].
class AboutTab extends ConsumerStatefulWidget {
  const AboutTab({super.key, this.updateService});

  final AppUpdateService? updateService;

  @override
  ConsumerState<AboutTab> createState() => _AboutTabState();
}

class _AboutTabState extends ConsumerState<AboutTab> {
  bool _showDiagnostics = false;
  bool _copiedDiagnostics = false;
  bool _isCheckingUpdate = false;
  bool _isExportingLogs = false;
  bool _isClearingLogs = false;
  int _logSizeBytes = 0;
  int _logSizeRefreshVersion = 0;
  UpdateCheckResult? _updateResult;
  Timer? _copiedResetTimer;

  static const _links = <({String label, String url, IconData icon})>[
    (
      label: 'Website',
      url: 'https://kawi.marcelio.web.id',
      icon: PhosphorIconsLight.globe,
    ),
    (
      label: 'Source Code',
      url: 'https://github.com/marceliodes/kawi',
      icon: PhosphorIconsLight.code,
    ),
    (
      label: 'FAQ',
      url: 'https://kawi.marcelio.web.id/faq',
      icon: PhosphorIconsLight.question,
    ),
    (
      label: 'Report an Issue',
      url: 'https://github.com/marceliodes/kawi/issues/new',
      icon: PhosphorIconsLight.bug,
    ),
  ];

  @override
  void initState() {
    super.initState();
    unawaited(_refreshLogSize());
  }

  @override
  void dispose() {
    _copiedResetTimer?.cancel();
    super.dispose();
  }

  Future<void> _refreshLogSize() async {
    final version = ++_logSizeRefreshVersion;
    final size = await ref
        .read(diagnosticLogCoordinatorProvider)
        .getTotalLogSizeBytes();
    if (!mounted || version != _logSizeRefreshVersion) return;
    setState(() => _logSizeBytes = size);
  }

  String _formatVoiceLabel(TtsVoiceModel? voice) {
    if (voice == null) return 'None';
    if (voice.engineType == TtsEngineType.kokoro) {
      const prefix = 'Kokoro - ';
      return voice.name.startsWith(prefix)
          ? voice.name.substring(prefix.length)
          : voice.name;
    }
    return '${voice.name} (${voice.locale})';
  }

  Future<void> _copyDiagnostics(String debugInfo) async {
    await ref
        .read(diagnosticLogCoordinatorProvider)
        .copyDebugInfoAndLogs(debugInfo: debugInfo);
    if (!mounted) return;
    _copiedResetTimer?.cancel();
    setState(() => _copiedDiagnostics = true);
    _copiedResetTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) {
        setState(() => _copiedDiagnostics = false);
      }
    });
    unawaited(_refreshLogSize());
  }

  Future<void> _exportLogs(BuildContext context, String debugInfo) async {
    if (_isExportingLogs) return;
    setState(() => _isExportingLogs = true);
    try {
      final result = await ref
          .read(diagnosticLogCoordinatorProvider)
          .exportLogFile(debugInfo: debugInfo);
      if (!mounted) return;
      if (result is DiagnosticLogExportSuccess && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Exported ${result.fileName}')),
        );
      }
      unawaited(_refreshLogSize());
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Failed to export log file')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isExportingLogs = false);
      }
    }
  }

  Future<void> _clearLogs(BuildContext context) async {
    if (_isClearingLogs) return;
    ++_logSizeRefreshVersion;
    setState(() => _isClearingLogs = true);
    try {
      await ref.read(diagnosticLogCoordinatorProvider).clearLogs();
      ++_logSizeRefreshVersion;
      if (!mounted) return;
      setState(() => _logSizeBytes = 0);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Error logs cleared')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isClearingLogs = false);
      }
    }
  }

  Future<void> _checkForUpdates(KawiAppInfo appInfo) async {
    if (_isCheckingUpdate) return;
    setState(() {
      _isCheckingUpdate = true;
      _updateResult = null;
    });
    final service = widget.updateService ?? AppUpdateService();
    final result = await service.checkForUpdates(
      currentVersion: appInfo.versionWithBuild,
    );
    if (!mounted) return;
    setState(() {
      _isCheckingUpdate = false;
      _updateResult = result;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = ReaderTheme.of(context);
    final appInfo =
        ref.watch(kawiAppInfoProvider).asData?.value ?? KawiAppInfo.fallback();
    final settings = ref.watch(readerSettingsProvider);
    final activePreset = ref.watch(themePresetProvider);
    final voiceState = ref.watch(voiceManagerProvider);
    final telemetry = ref.watch(ttsTelemetryProvider);
    final persistedBlacklisted =
        ref.watch(ttsPersistedBlacklistedEpsProvider).asData?.value ??
        const <String>[];

    final activeVoice = voiceState.activeVoice;
    final effectiveRtf = telemetry.medianRtf > 0
        ? telemetry.medianRtf
        : telemetry.rtf;
    final mergedBlacklisted = <String>{
      ...persistedBlacklisted,
      ...telemetry.blacklistedEps,
    }.toList()
      ..sort();
    final hasSessionTelemetry =
        telemetry.sessionInitMs > 0 ||
        effectiveRtf > 0 ||
        telemetry.engineType != null;
    final executionProvider = hasSessionTelemetry
        ? telemetry.activeProvider
        : '${telemetry.activeProvider} (standby)';

    final ttsStatus = TtsDiagnosticStatus(
      engineLabel: activeVoice?.engineType.displayLabel ?? 'None',
      voiceLabel: _formatVoiceLabel(activeVoice),
      accelerationMode: settings.ttsAccelerationMode,
      executionProvider: executionProvider,
      fallbackReason: telemetry.fallbackReason,
      blacklistedEps: mergedBlacklisted,
      installedSummary: voiceState.installedSummaryLabel,
      totalDiskUsageBytes: voiceState.totalDiskUsageBytes,
      sessionInitMs: telemetry.sessionInitMs,
      effectiveRtf: effectiveRtf,
    );

    final debugInfo = DiagnosticLogCoordinator.buildDebugInfo(
      appInfo: appInfo,
      ttsStatus: ttsStatus,
      layoutMode: settings.mode.displayName,
      themeName: activePreset.displayName,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildHeroHeader(context, theme, appInfo),
        const SizedBox(height: Spacing.md),
        _buildLinksGrid(context, theme),
        const SizedBox(height: Spacing.md),
        _buildTtsStatusCard(context, theme, ttsStatus),
        const SizedBox(height: Spacing.md),
        _buildDiagnosticsCard(context, theme, debugInfo),
        if (isDesktopShortcutPlatform()) ...[
          const SizedBox(height: Spacing.md),
          _buildKeyboardShortcutsRow(context, theme),
        ],
        const SizedBox(height: Spacing.md),
        _buildLicenseFooter(context, theme, appInfo),
        const SizedBox(height: Spacing.sm),
      ],
    );
  }

  Widget _buildHeroHeader(
    BuildContext context,
    ReaderThemeData theme,
    KawiAppInfo appInfo,
  ) {
    return Container(
      padding: const EdgeInsets.all(Spacing.md),
      decoration: BoxDecoration(
        color: theme.bgCanvas,
        borderRadius: BorderRadius.circular(Radii.md),
        border: Border.all(color: theme.borderSubtle),
      ),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(Radii.md),
                child: Image.asset(
                  'assets/images/id.web.marcelio.kawi-512.png',
                  width: 48,
                  height: 48,
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) => Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: theme.accent.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(Radii.md),
                      border: Border.all(
                        color: theme.accent.withValues(alpha: 0.3),
                      ),
                    ),
                    child: PhosphorIcon(
                      PhosphorIconsLight.bookOpenText,
                      size: 26,
                      color: theme.accent,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: Spacing.sm),
              Flexible(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: Spacing.xs,
                      runSpacing: Spacing.xxs,
                      children: [
                        Text(
                          'Kawi',
                          style: AppTypography.largeTitle.copyWith(
                            color: theme.textPrimary,
                            fontSize: 20,
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: Spacing.xs,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: theme.bgCard,
                            borderRadius: BorderRadius.circular(Radii.sm),
                            border: Border.all(color: theme.borderSubtle),
                          ),
                          child: Text(
                            appInfo.displayVersion,
                            style: AppTypography.micro.copyWith(
                              color: theme.textMuted,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Created by Marcelio D. Adivio',
                      style: AppTypography.micro.copyWith(
                        color: theme.textMuted,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: Spacing.sm),
          _buildUpdateSection(context, theme, appInfo),
          const SizedBox(height: Spacing.sm),
          Text(
            'Modern e-book reader with offline, natural TTS.',
            textAlign: TextAlign.center,
            style: AppTypography.body.copyWith(
              color: theme.textPrimary,
              fontSize: 13,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildUpdateSection(
    BuildContext context,
    ReaderThemeData theme,
    KawiAppInfo appInfo,
  ) {
    if (_isCheckingUpdate) {
      return Row(
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: theme.accent,
            ),
          ),
          const SizedBox(width: Spacing.xs),
          Text(
            'Checking for updates...',
            style: AppTypography.micro.copyWith(color: theme.textMuted),
          ),
        ],
      );
    }

    switch (_updateResult) {
      case UpdateUpToDate():
        return Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: Spacing.xs,
          runSpacing: Spacing.xxs,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                PhosphorIcon(
                  PhosphorIconsFill.checkCircle,
                  size: 15,
                  color: theme.accent,
                ),
                const SizedBox(width: 6),
                Text(
                  "You're on the latest version",
                  style: AppTypography.micro.copyWith(
                    color: theme.textPrimary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
            TextButton(
              onPressed: () => _checkForUpdates(appInfo),
              style: TextButton.styleFrom(
                foregroundColor: theme.textMuted,
                padding: const EdgeInsets.symmetric(
                  horizontal: Spacing.xs,
                  vertical: 2,
                ),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(
                'Check again',
                style: AppTypography.micro.copyWith(color: theme.textMuted),
              ),
            ),
          ],
        );

      case UpdateAvailable(:final latestVersion, :final downloadUrl, :final releaseNotesUrl):
        return Container(
          padding: const EdgeInsets.symmetric(
            horizontal: Spacing.sm,
            vertical: Spacing.xs,
          ),
          decoration: BoxDecoration(
            color: theme.accent.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(Radii.sm),
            border: Border.all(color: theme.accent.withValues(alpha: 0.35)),
          ),
          child: Column(
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  PhosphorIcon(
                    PhosphorIconsFill.arrowCircleUp,
                    size: 16,
                    color: theme.accent,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    'Update available: v$latestVersion',
                    style: AppTypography.micro.copyWith(
                      color: theme.textPrimary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: Spacing.xs),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: Spacing.xs,
                runSpacing: Spacing.xxs,
                children: [
                  FilledButton.icon(
                    onPressed: () => UrlLauncherHelper.openExternalUrl(
                      downloadUrl,
                      context: context,
                    ),
                    style: FilledButton.styleFrom(
                      backgroundColor: theme.accent,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(
                        horizontal: Spacing.sm,
                        vertical: 6,
                      ),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    icon: const PhosphorIcon(
                      PhosphorIconsLight.downloadSimple,
                      size: 14,
                    ),
                    label: Text(
                      'Download',
                      style: AppTypography.micro.copyWith(
                        color: Colors.white,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: () => UrlLauncherHelper.openExternalUrl(
                      releaseNotesUrl,
                      context: context,
                    ),
                    style: TextButton.styleFrom(
                      foregroundColor: theme.textPrimary,
                      padding: const EdgeInsets.symmetric(
                        horizontal: Spacing.xs,
                        vertical: 6,
                      ),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    icon: PhosphorIcon(
                      PhosphorIconsLight.article,
                      size: 14,
                      color: theme.textMuted,
                    ),
                    label: Text(
                      'Release Notes',
                      style: AppTypography.micro.copyWith(
                        color: theme.textPrimary,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        );

      case UpdateCheckError(:final message):
        return Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: Spacing.xs,
          runSpacing: Spacing.xxs,
          children: [
            Text(
              message,
              textAlign: TextAlign.center,
              style: AppTypography.micro.copyWith(color: theme.textMuted),
            ),
            TextButton(
              onPressed: () => _checkForUpdates(appInfo),
              style: TextButton.styleFrom(
                foregroundColor: theme.accent,
                padding: const EdgeInsets.symmetric(
                  horizontal: Spacing.xs,
                  vertical: 2,
                ),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(
                'Try Again',
                style: AppTypography.micro.copyWith(
                  color: theme.accent,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        );

      case null:
        return OutlinedButton.icon(
          onPressed: () => _checkForUpdates(appInfo),
          style: OutlinedButton.styleFrom(
            foregroundColor: theme.textPrimary,
            side: BorderSide(color: theme.borderSubtle),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(Radii.sm),
            ),
            padding: const EdgeInsets.symmetric(
              horizontal: Spacing.sm,
              vertical: 6,
            ),
            minimumSize: Size.zero,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          icon: PhosphorIcon(
            PhosphorIconsLight.arrowsClockwise,
            size: 14,
            color: theme.textMuted,
          ),
          label: Text(
            'Check for Updates',
            style: AppTypography.micro.copyWith(
              color: theme.textPrimary,
              fontWeight: FontWeight.w500,
            ),
          ),
        );
    }
  }

  Widget _buildLinksGrid(BuildContext context, ReaderThemeData theme) {
    Widget buildTile(({String label, String url, IconData icon}) item) {
      return Expanded(
        child: Material(
          color: theme.bgCanvas,
          borderRadius: BorderRadius.circular(Radii.md),
          child: InkWell(
            onTap: () =>
                UrlLauncherHelper.openExternalUrl(item.url, context: context),
            borderRadius: BorderRadius.circular(Radii.md),
            child: Container(
              padding: const EdgeInsets.symmetric(
                horizontal: Spacing.sm,
                vertical: Spacing.sm,
              ),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(Radii.md),
                border: Border.all(color: theme.borderSubtle),
              ),
              child: Row(
                children: [
                  PhosphorIcon(item.icon, size: 17, color: theme.accent),
                  const SizedBox(width: Spacing.xs),
                  Expanded(
                    child: Text(
                      item.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.body.copyWith(
                        color: theme.textPrimary,
                        fontWeight: FontWeight.w500,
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

    return Column(
      children: [
        Row(
          children: [
            buildTile(_links[0]),
            const SizedBox(width: Spacing.xs),
            buildTile(_links[1]),
          ],
        ),
        const SizedBox(height: Spacing.xs),
        Row(
          children: [
            buildTile(_links[2]),
            const SizedBox(width: Spacing.xs),
            buildTile(_links[3]),
          ],
        ),
      ],
    );
  }

  Widget _buildTtsStatusCard(
    BuildContext context,
    ReaderThemeData theme,
    TtsDiagnosticStatus ttsStatus,
  ) {
    final engineDisplay = ttsStatus.engineLabel == 'None'
        ? 'None installed'
        : '${ttsStatus.engineLabel} · ${ttsStatus.voiceLabel}';

    return Container(
      padding: const EdgeInsets.all(Spacing.sm),
      decoration: BoxDecoration(
        color: theme.bgCanvas,
        borderRadius: BorderRadius.circular(Radii.md),
        border: Border.all(color: theme.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              PhosphorIcon(
                PhosphorIconsLight.speakerHigh,
                size: 16,
                color: theme.textMuted,
              ),
              const SizedBox(width: Spacing.xs),
              Expanded(
                child: Text(
                  'TTS Status',
                  style: AppTypography.body.copyWith(
                    color: theme.textPrimary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: Spacing.xs),
          _buildTtsStatusRow(theme, 'Engine', engineDisplay),
          const SizedBox(height: Spacing.xxs),
          _buildTtsStatusRow(
            theme,
            'Acceleration',
            ttsStatus.accelerationMode.shortLabel,
          ),
          const SizedBox(height: Spacing.xxs),
          _buildTtsStatusRow(
            theme,
            'Execution Provider',
            ttsStatus.executionProviderDetail,
          ),
          if (ttsStatus.fallbackReason != null &&
              ttsStatus.fallbackReason!.trim().isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              'Fallback: ${ttsStatus.fallbackReason}',
              style: AppTypography.micro.copyWith(
                color: theme.textMuted,
                fontSize: 11,
              ),
            ),
          ],
          const SizedBox(height: Spacing.xxs),
          _buildTtsStatusRow(
            theme,
            'Blacklisted EPs',
            ttsStatus.blacklistedEpsLabel,
          ),
          const SizedBox(height: Spacing.xxs),
          _buildTtsStatusRow(
            theme,
            'Installed Voices',
            '${ttsStatus.installedSummary} · ${ttsStatus.storageLabel}',
          ),
        ],
      ),
    );
  }

  Widget _buildTtsStatusRow(
    ReaderThemeData theme,
    String label,
    String value,
  ) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final textScale = MediaQuery.textScalerOf(context).scale(1.0);
        final labelText = Text(
          label,
          style: AppTypography.micro.copyWith(
            color: theme.textMuted,
            fontWeight: FontWeight.w500,
          ),
        );
        final valueText = Text(
          value,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          textAlign:
              (constraints.maxWidth < 260 || textScale > 1.3)
                  ? TextAlign.start
                  : TextAlign.end,
          style: AppTypography.micro.copyWith(
            color: theme.textPrimary,
            fontWeight: FontWeight.w600,
          ),
        );

        if (constraints.maxWidth < 260 || textScale > 1.3) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [labelText, valueText],
          );
        }

        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            labelText,
            const SizedBox(width: Spacing.sm),
            Expanded(child: valueText),
          ],
        );
      },
    );
  }

  Widget _buildDiagnosticsCard(
    BuildContext context,
    ReaderThemeData theme,
    String debugInfo,
  ) {
    final logSizeLabel = DiagnosticLogCoordinator.formatLogSize(_logSizeBytes);
    final hasLogs = _logSizeBytes > 0;

    return Container(
      padding: const EdgeInsets.all(Spacing.sm),
      decoration: BoxDecoration(
        color: theme.bgCanvas,
        borderRadius: BorderRadius.circular(Radii.md),
        border: Border.all(color: theme.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              PhosphorIcon(
                PhosphorIconsLight.terminalWindow,
                size: 16,
                color: theme.textMuted,
              ),
              const SizedBox(width: Spacing.xs),
              Expanded(
                child: Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: Spacing.xs,
                  runSpacing: Spacing.xxs,
                  children: [
                    Text(
                      'Diagnostics',
                      style: AppTypography.body.copyWith(
                        color: theme.textPrimary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: Spacing.xs,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: theme.bgCard,
                        borderRadius: BorderRadius.circular(Radii.sm),
                        border: Border.all(color: theme.borderSubtle),
                      ),
                      child: Text(
                        'Logs: $logSizeLabel',
                        style: AppTypography.micro.copyWith(
                          color: theme.textMuted,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: Spacing.xxs),
              IconButton(
                tooltip: _showDiagnostics ? 'Hide details' : 'Show details',
                onPressed: () {
                  setState(() => _showDiagnostics = !_showDiagnostics);
                },
                padding: const EdgeInsets.all(4),
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                icon: PhosphorIcon(
                  _showDiagnostics
                      ? PhosphorIconsLight.caretUp
                      : PhosphorIconsLight.caretDown,
                  size: 16,
                  color: theme.textMuted,
                ),
              ),
            ],
          ),
          const SizedBox(height: Spacing.xs),
          Wrap(
            spacing: Spacing.xs,
            runSpacing: Spacing.xs,
            children: [
              TextButton.icon(
                onPressed: () => _copyDiagnostics(debugInfo),
                style: TextButton.styleFrom(
                  foregroundColor: theme.accent,
                  backgroundColor: theme.accent.withValues(alpha: 0.08),
                  padding: const EdgeInsets.symmetric(
                    horizontal: Spacing.sm,
                    vertical: 6,
                  ),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                icon: PhosphorIcon(
                  _copiedDiagnostics
                      ? PhosphorIconsFill.checkCircle
                      : PhosphorIconsLight.copy,
                  size: 14,
                  color: theme.accent,
                ),
                label: Text(
                  _copiedDiagnostics ? 'Copied' : 'Copy Debug Info + Logs',
                  style: AppTypography.micro.copyWith(
                    color: theme.accent,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: _isExportingLogs
                    ? null
                    : () => _exportLogs(context, debugInfo),
                style: TextButton.styleFrom(
                  foregroundColor: theme.textPrimary,
                  backgroundColor: theme.bgCard,
                  padding: const EdgeInsets.symmetric(
                    horizontal: Spacing.sm,
                    vertical: 6,
                  ),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                icon: PhosphorIcon(
                  PhosphorIconsLight.export,
                  size: 14,
                  color: theme.textMuted,
                ),
                label: Text(
                  _isExportingLogs ? 'Exporting...' : 'Export Log File',
                  style: AppTypography.micro.copyWith(
                    color: theme.textPrimary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: (!hasLogs || _isClearingLogs)
                    ? null
                    : () => _clearLogs(context),
                style: TextButton.styleFrom(
                  foregroundColor: theme.textMuted,
                  backgroundColor: theme.bgCard,
                  padding: const EdgeInsets.symmetric(
                    horizontal: Spacing.sm,
                    vertical: 6,
                  ),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                icon: PhosphorIcon(
                  PhosphorIconsLight.trash,
                  size: 14,
                  color: hasLogs
                      ? theme.textMuted
                      : theme.textMuted.withValues(alpha: 0.4),
                ),
                label: Text(
                  'Clear Logs',
                  style: AppTypography.micro.copyWith(
                    color: hasLogs
                        ? theme.textMuted
                        : theme.textMuted.withValues(alpha: 0.4),
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
          if (_showDiagnostics) ...[
            const SizedBox(height: Spacing.xs),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(Spacing.sm),
              decoration: BoxDecoration(
                color: theme.bgCard,
                borderRadius: BorderRadius.circular(Radii.sm),
                border: Border.all(color: theme.borderSubtle),
              ),
              child: SelectableText(
                debugInfo,
                style: AppTypography.micro.copyWith(
                  fontFamily: 'monospace',
                  color: theme.textPrimary,
                  height: 1.45,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildKeyboardShortcutsRow(
    BuildContext context,
    ReaderThemeData theme,
  ) {
    return Material(
      color: theme.bgCanvas,
      borderRadius: BorderRadius.circular(Radii.md),
      child: InkWell(
        onTap: () => KeyboardShortcutsDialog.show(context),
        borderRadius: BorderRadius.circular(Radii.md),
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: Spacing.sm,
            vertical: Spacing.sm,
          ),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(Radii.md),
            border: Border.all(color: theme.borderSubtle),
          ),
          child: Row(
            children: [
              PhosphorIcon(
                PhosphorIconsLight.keyboard,
                size: 17,
                color: theme.textMuted,
              ),
              const SizedBox(width: Spacing.xs),
              Expanded(
                child: Text(
                  'Keyboard Shortcuts',
                  style: AppTypography.body.copyWith(
                    color: theme.textPrimary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: Spacing.xs,
                  vertical: 2,
                ),
                decoration: BoxDecoration(
                  color: theme.bgCard,
                  borderRadius: BorderRadius.circular(Radii.sm),
                  border: Border.all(color: theme.borderSubtle),
                ),
                child: Text(
                  '?',
                  style: AppTypography.micro.copyWith(
                    fontFamily: 'monospace',
                    color: theme.textMuted,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: Spacing.xxs),
              PhosphorIcon(
                PhosphorIconsLight.caretRight,
                size: 15,
                color: theme.textMuted,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildLicenseFooter(
    BuildContext context,
    ReaderThemeData theme,
    KawiAppInfo appInfo,
  ) {
    return Material(
      color: theme.bgCanvas,
      borderRadius: BorderRadius.circular(Radii.md),
      child: InkWell(
        onTap: () => _showLicenseAttributionsDialog(context, theme, appInfo),
        borderRadius: BorderRadius.circular(Radii.md),
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: Spacing.sm,
            vertical: Spacing.sm,
          ),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(Radii.md),
            border: Border.all(color: theme.borderSubtle),
          ),
          child: Row(
            children: [
              PhosphorIcon(
                PhosphorIconsLight.scales,
                size: 17,
                color: theme.textMuted,
              ),
              const SizedBox(width: Spacing.xs),
              Expanded(
                child: Text(
                  'License & Attributions',
                  style: AppTypography.body.copyWith(
                    color: theme.textPrimary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: Spacing.xs,
                  vertical: 2,
                ),
                decoration: BoxDecoration(
                  color: theme.bgCard,
                  borderRadius: BorderRadius.circular(Radii.sm),
                  border: Border.all(color: theme.borderSubtle),
                ),
                child: Text(
                  'GNU AGPLv3',
                  style: AppTypography.micro.copyWith(
                    color: theme.textMuted,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: Spacing.xxs),
              PhosphorIcon(
                PhosphorIconsLight.caretRight,
                size: 15,
                color: theme.textMuted,
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showLicenseAttributionsDialog(
    BuildContext context,
    ReaderThemeData theme,
    KawiAppInfo appInfo,
  ) {
    showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.35),
      builder: (dialogContext) =>
          _LicenseAttributionsDialog(theme: theme, appInfo: appInfo),
    );
  }
}

class _LicenseAttributionsDialog extends StatelessWidget {
  const _LicenseAttributionsDialog({
    required this.theme,
    required this.appInfo,
  });

  final ReaderThemeData theme;
  final KawiAppInfo appInfo;

  static const _components = <({String name, String license, String detail})>[
    (
      name: 'ONNX Runtime',
      license: 'MIT License',
      detail: 'On-device neural inference runtime',
    ),
    (
      name: 'Piper TTS',
      license: 'MIT License',
      detail: 'Fast, local VITS neural text-to-speech',
    ),
    (
      name: 'Kokoro',
      license: 'Apache-2.0',
      detail: '82M quantized neural speech synthesis model',
    ),
    (
      name: 'Literata, Inter, Atkinson Hyperlegible, Lexend, OpenDyslexic',
      license: 'SIL OFL 1.1',
      detail: 'Bundled open-source reading and accessibility typefaces',
    ),
  ];

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: theme.bgCard,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Radii.lg),
        side: BorderSide(color: theme.borderSubtle),
      ),
      insetPadding: const EdgeInsets.symmetric(
        horizontal: Spacing.md,
        vertical: Spacing.xl,
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480, maxHeight: 600),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                Spacing.lg,
                Spacing.md,
                Spacing.sm,
                Spacing.xs,
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    'License & Attributions',
                    style: AppTypography.headline.copyWith(
                      color: theme.textPrimary,
                      fontSize: 17,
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
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(Spacing.lg),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(Spacing.md),
                      decoration: BoxDecoration(
                        color: theme.bgCanvas,
                        borderRadius: BorderRadius.circular(Radii.md),
                        border: Border.all(color: theme.borderSubtle),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'GNU Affero General Public License v3.0',
                            style: AppTypography.body.copyWith(
                              color: theme.textPrimary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: Spacing.xxs),
                          Text(
                            'Copyright © 2026 Marcelio D. Adivio.\n'
                            'Kawi is free software: you may redistribute and/or modify it under the terms of the GNU AGPLv3 as published by the Free Software Foundation.',
                            style: AppTypography.micro.copyWith(
                              color: theme.textMuted,
                              height: 1.45,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: Spacing.md),
                    Text(
                      'CORE COMPONENTS & FONTS',
                      style: AppTypography.sectionHeader.copyWith(
                        color: theme.textMuted,
                        letterSpacing: 0.6,
                      ),
                    ),
                    const SizedBox(height: Spacing.xs),
                    for (final c in _components) ...[
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: Spacing.sm,
                          vertical: Spacing.xs,
                        ),
                        margin: const EdgeInsets.only(bottom: Spacing.xs),
                        decoration: BoxDecoration(
                          color: theme.bgCanvas,
                          borderRadius: BorderRadius.circular(Radii.sm),
                          border: Border.all(color: theme.borderSubtle),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    c.name,
                                    style: AppTypography.body.copyWith(
                                      color: theme.textPrimary,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  Text(
                                    c.detail,
                                    style: AppTypography.micro.copyWith(
                                      color: theme.textMuted,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: Spacing.xs),
                            Text(
                              c.license,
                              style: AppTypography.micro.copyWith(
                                color: theme.accent,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: Spacing.sm),
                    OutlinedButton.icon(
                      onPressed: () {
                        showLicensePage(
                          context: context,
                          applicationName: 'Kawi',
                          applicationVersion: appInfo.displayVersion,
                          applicationLegalese:
                              'GNU AGPLv3 — Marcelio D. Adivio',
                          applicationIcon: Padding(
                            padding: const EdgeInsets.only(bottom: Spacing.xs),
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(Radii.md),
                              child: Image.asset(
                                'assets/images/id.web.marcelio.kawi-512.png',
                                width: 48,
                                height: 48,
                                errorBuilder: (_, _, _) => PhosphorIcon(
                                  PhosphorIconsLight.bookOpenText,
                                  size: 40,
                                  color: theme.accent,
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                      style: OutlinedButton.styleFrom(
                        foregroundColor: theme.textPrimary,
                        side: BorderSide(color: theme.borderSubtle),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(Radii.sm),
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: Spacing.md,
                          vertical: Spacing.sm,
                        ),
                      ),
                      icon: const PhosphorIcon(
                        PhosphorIconsLight.fileText,
                        size: 16,
                      ),
                      label: const Text('View Package Licenses'),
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
}
