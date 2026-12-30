import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:phosphoricons_flutter/phosphoricons_flutter.dart';

import '../../core/theme/reader_theme.dart';
import '../../core/theme/reader_theme_preset.dart';
import '../../core/theme/reader_theme_tokens.dart';
import '../../core/theme/spacing.dart';
import '../../core/theme/theme_provider.dart';
import '../../core/theme/typography.dart';
import '../../features/reader/models/reader_settings.dart';
import '../../features/reader/providers/reader_settings_provider.dart';
import '../../features/tts/models/tts_models.dart';
import '../../features/tts/providers/tts_provider.dart';
import '../../features/tts/providers/voice_manager_provider.dart';
import '../../features/tts/providers/voice_preview_provider.dart';
import '../../features/tts/screens/voice_manager_screen.dart';
import 'about_tab.dart';
import 'data_backup_tab.dart';
import 'frosted_surface.dart';
import 'inset_grouped_card.dart';

/// Tabs in [SettingsModal].
enum SettingsTab { display, audio, data, about }

/// Unified modal dialog for Kawi settings with segmented tabs for "Display",
/// "Audio", "Data", and "About".
class SettingsModal extends ConsumerStatefulWidget {
  const SettingsModal({
    super.key,
    this.initialTab = SettingsTab.display,
    this.onToggleTts,
    this.showTextAlignment = true,
    this.activeFilePath,
    this.showAndroidAccelerationControlsOverride,
  });

  final SettingsTab initialTab;
  final VoidCallback? onToggleTts;
  final bool showTextAlignment;
  final String? activeFilePath;

  /// Optional test override controlling visibility of Android-only TTS
  /// acceleration controls in headless widget tests.
  final bool? showAndroidAccelerationControlsOverride;

  /// Shows the unified settings modal dialog.
  static Future<void> show(
    BuildContext context, {
    SettingsTab initialTab = SettingsTab.display,
    VoidCallback? onToggleTts,
    bool showTextAlignment = true,
    String? activeFilePath,
  }) {
    return showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.35),
      builder: (context) => SettingsModal(
        initialTab: initialTab,
        onToggleTts: onToggleTts,
        showTextAlignment: showTextAlignment,
        activeFilePath: activeFilePath,
      ),
    );
  }

  @override
  ConsumerState<SettingsModal> createState() => _SettingsModalState();
}

class _SettingsModalState extends ConsumerState<SettingsModal> {
  static const String _kokoroEngineDropdownValue = '__kokoro_engine__';

  static String _formatKokoroSpeakerLabel(TtsVoiceModel voice) {
    const prefix = 'Kokoro - ';
    if (voice.name.startsWith(prefix)) {
      return voice.name.substring(prefix.length);
    }
    return voice.name;
  }

  late SettingsTab _selectedTab;
  late final ScrollController _scrollController;
  late final VoicePreviewNotifier _previewNotifier;

  @override
  void initState() {
    super.initState();
    _selectedTab = widget.initialTab;
    _scrollController = ScrollController();
    _previewNotifier = ref.read(voicePreviewProvider.notifier);
  }

  @override
  void dispose() {
    _previewNotifier.stopPreview(unloadNonActivePreviewEngine: true);
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = ReaderTheme.of(context);
    final settings = ref.watch(readerSettingsProvider);
    final settingsNotifier = ref.read(readerSettingsProvider.notifier);
    final activePreset = ref.watch(themePresetProvider);
    final presetNotifier = ref.read(themePresetProvider.notifier);

    return Shortcuts(
      shortcuts: const <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.escape): DismissIntent(),
      },
      child: Actions(
        actions: <Type, Action<Intent>>{
          DismissIntent: CallbackAction<DismissIntent>(
            onInvoke: (intent) => Navigator.of(context).pop(),
          ),
        },
        child: Focus(
          autofocus: true,
          onKeyEvent: (node, event) {
            if (event is KeyDownEvent &&
                event.logicalKey == LogicalKeyboardKey.escape) {
              Navigator.of(context).pop();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: Dialog(
            backgroundColor: Colors.transparent,
            elevation: 0,
            surfaceTintColor: Colors.transparent,
            insetPadding: const EdgeInsets.symmetric(
              horizontal: Spacing.md,
              vertical: Spacing.xl,
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560, maxHeight: 680),
              child: FrostedSurface(
                tintOpacity: FrostedSurface.defaultSheetTintOpacity,
                borderRadius: BorderRadius.circular(Radii.lg),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.16),
                    blurRadius: 24,
                    offset: const Offset(0, 8),
                  ),
                ],
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _buildHeader(theme),

                    // Segmented Tab Bar (Display / Audio / Data / About)
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: Spacing.lg,
                        vertical: Spacing.xs,
                      ),
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          final textScale = MediaQuery.textScalerOf(context)
                              .scale(1.0);
                          final showIcons =
                              constraints.maxWidth >= 420 && textScale <= 1.3;
                          return SegmentedButton<SettingsTab>(
                            showSelectedIcon: false,
                            segments: [
                              ButtonSegment<SettingsTab>(
                                value: SettingsTab.display,
                                label: _buildSegmentLabel('Display'),
                                icon: showIcons
                                    ? const PhosphorIcon(
                                        PhosphorIconsLight.textAa,
                                        size: 16,
                                      )
                                    : null,
                              ),
                              ButtonSegment<SettingsTab>(
                                value: SettingsTab.audio,
                                label: _buildSegmentLabel('Audio'),
                                icon: showIcons
                                    ? const PhosphorIcon(
                                        PhosphorIconsLight.speakerHigh,
                                        size: 16,
                                      )
                                    : null,
                              ),
                              ButtonSegment<SettingsTab>(
                                value: SettingsTab.data,
                                label: _buildSegmentLabel('Data'),
                                icon: showIcons
                                    ? const PhosphorIcon(
                                        PhosphorIconsLight.database,
                                        size: 16,
                                      )
                                    : null,
                              ),
                              ButtonSegment<SettingsTab>(
                                value: SettingsTab.about,
                                label: _buildSegmentLabel('About'),
                                icon: showIcons
                                    ? const PhosphorIcon(
                                        PhosphorIconsLight.info,
                                        size: 16,
                                      )
                                    : null,
                              ),
                            ],
                            selected: {_selectedTab},
                            onSelectionChanged: (selection) {
                              final nextTab = selection.first;
                              if (_selectedTab == SettingsTab.audio &&
                                  nextTab != SettingsTab.audio) {
                                _previewNotifier.stopPreview(
                                  unloadNonActivePreviewEngine: true,
                                );
                              }
                              setState(() {
                                _selectedTab = nextTab;
                              });
                              if (_scrollController.hasClients) {
                                _scrollController.jumpTo(0.0);
                              }
                            },
                            style: _segmentedButtonStyle(theme),
                          );
                        },
                      ),
                    ),

                    const Divider(height: Spacing.sm),

                    Flexible(
                      child: RepaintBoundary(
                        child: ClipRect(
                          child: ScrollConfiguration(
                            behavior: ScrollConfiguration.of(
                              context,
                            ).copyWith(scrollbars: false),
                            child: SingleChildScrollView(
                              controller: _scrollController,
                              child: Material(
                                type: MaterialType.transparency,
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: Spacing.lg,
                                    vertical: Spacing.sm,
                                  ),
                                  child: switch (_selectedTab) {
                                    SettingsTab.display => _buildDisplayTab(
                                      theme: theme,
                                      settings: settings,
                                      settingsNotifier: settingsNotifier,
                                      activePreset: activePreset,
                                      presetNotifier: presetNotifier,
                                    ),
                                    SettingsTab.audio => _buildAudioTab(
                                      theme: theme,
                                      settings: settings,
                                      settingsNotifier: settingsNotifier,
                                    ),
                                    SettingsTab.data => const DataBackupTab(),
                                    SettingsTab.about => const AboutTab(),
                                  },
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(ReaderThemeData theme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Spacing.lg,
        Spacing.md,
        Spacing.sm,
        Spacing.xs,
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Flexible(
            child: Semantics(
              header: true,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  PhosphorIcon(
                    PhosphorIconsLight.faders,
                    size: 20,
                    color: theme.accent,
                  ),
                  const SizedBox(width: Spacing.sm),
                  Flexible(
                    child: Text(
                      'Settings',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.headline.copyWith(
                        color: theme.textPrimary,
                        fontSize: 18,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          Semantics(
            button: true,
            label: 'Close settings',
            excludeSemantics: true,
            child: IconButton(
              tooltip: 'Close (Esc)',
              icon: PhosphorIcon(
                PhosphorIconsLight.x,
                size: 20,
                color: theme.textMuted,
              ),
              onPressed: () => Navigator.of(context).pop(),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDisplayTab({
    required ReaderThemeData theme,
    required ReaderSettings settings,
    required ReaderSettingsNotifier settingsNotifier,
    required ReaderThemePreset activePreset,
    required ThemePresetNotifier presetNotifier,
  }) {
    final curatedPresets = ReaderThemePreset.values
        .where((p) => !p.isHighContrast)
        .toList();
    final highContrastPresets = ReaderThemePreset.values
        .where((p) => p.isHighContrast)
        .toList();

    Widget buildThemeChip(ReaderThemePreset preset) {
      final presetTokens = ReaderThemeTokens.fromPreset(preset);
      final isSelected = preset == activePreset;
      return Semantics(
        button: true,
        selected: isSelected,
        label: '${preset.displayName} theme',
        excludeSemantics: true,
        child: Material(
          color: presetTokens.bgCanvas,
          surfaceTintColor: Colors.transparent,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(Radii.sm),
            side: BorderSide(
              color: isSelected ? theme.accent : presetTokens.borderSubtle,
              width: isSelected ? 2 : 1,
            ),
          ),
          child: InkWell(
            onTap: () => presetNotifier.setPreset(preset),
            borderRadius: BorderRadius.circular(Radii.sm),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: Spacing.sm,
                vertical: Spacing.xs,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 12,
                    height: 12,
                    decoration: BoxDecoration(
                      color: presetTokens.accent,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: Spacing.xs),
                  Flexible(
                    child: Text(
                      preset.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.micro.copyWith(
                        color: presetTokens.textPrimary,
                        fontWeight: isSelected
                            ? FontWeight.w700
                            : FontWeight.w500,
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
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. APPEARANCE
        _buildGroupHeading(theme, 'APPEARANCE'),
        const SizedBox(height: Spacing.xs),
        InsetGroupedCard(
          padding: const EdgeInsets.all(Spacing.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildSectionHeader(theme, 'THEME'),
              const SizedBox(height: Spacing.xs),
              Wrap(
                spacing: Spacing.xs,
                runSpacing: Spacing.xs,
                children: curatedPresets.map(buildThemeChip).toList(),
              ),
              const SizedBox(height: Spacing.sm),
              _buildSectionHeader(theme, 'HIGH CONTRAST'),
              const SizedBox(height: Spacing.xs),
              Wrap(
                spacing: Spacing.xs,
                runSpacing: Spacing.xs,
                children: highContrastPresets.map(buildThemeChip).toList(),
              ),
              const SizedBox(height: Spacing.md),

              _buildSectionHeader(theme, 'LAYOUT MODE'),
              const SizedBox(height: Spacing.xs),
              SizedBox(
                width: double.infinity,
                child: SegmentedButton<ReadingMode>(
                  showSelectedIcon: false,
                  segments: [
                    ButtonSegment<ReadingMode>(
                      value: ReadingMode.continuous,
                      label: _buildSegmentLabel('Continuous'),
                      icon: const PhosphorIcon(
                        PhosphorIconsLight.arrowsDownUp,
                        size: 16,
                      ),
                    ),
                    ButtonSegment<ReadingMode>(
                      value: ReadingMode.paginated,
                      label: _buildSegmentLabel('Paginated'),
                      icon: const PhosphorIcon(
                        PhosphorIconsLight.bookOpen,
                        size: 16,
                      ),
                    ),
                  ],
                  selected: {settings.mode},
                  onSelectionChanged: (newSelection) {
                    settingsNotifier.setReadingMode(newSelection.first);
                  },
                  style: _segmentedButtonStyle(theme),
                ),
              ),

              if (widget.showTextAlignment) ...[
                const SizedBox(height: Spacing.md),
                _buildSectionHeader(theme, 'TEXT ALIGNMENT'),
                const SizedBox(height: Spacing.xs),
                SizedBox(
                  width: double.infinity,
                  child: SegmentedButton<ReaderTextAlignment>(
                    showSelectedIcon: false,
                    segments: [
                      ButtonSegment<ReaderTextAlignment>(
                        value: ReaderTextAlignment.left,
                        label: _buildSegmentLabel('Left'),
                        icon: const PhosphorIcon(
                          PhosphorIconsLight.textAlignLeft,
                          size: 16,
                        ),
                      ),
                      ButtonSegment<ReaderTextAlignment>(
                        value: ReaderTextAlignment.justify,
                        label: _buildSegmentLabel('Justify'),
                        icon: const PhosphorIcon(
                          PhosphorIconsLight.textAlignJustify,
                          size: 16,
                        ),
                      ),
                    ],
                    selected: {settings.textAlignment},
                    onSelectionChanged: (newSelection) {
                      settingsNotifier.setTextAlignment(newSelection.first);
                    },
                    style: _segmentedButtonStyle(theme),
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: Spacing.md),

        // 2. TYPOGRAPHY
        _buildGroupHeading(theme, 'TYPOGRAPHY'),
        const SizedBox(height: Spacing.xs),
        InsetGroupedCard(
          padding: const EdgeInsets.all(Spacing.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildSectionHeader(theme, 'TYPEFACE'),
              const SizedBox(height: Spacing.xs),
              Wrap(
                spacing: Spacing.xs,
                runSpacing: Spacing.xs,
                children: AppTypography.readerFontOptions.map((option) {
                  final isSelected = option.family == settings.fontFamily;
                  return Semantics(
                    button: true,
                    selected: isSelected,
                    label: '${option.displayName} font, ${option.subtitle}',
                    excludeSemantics: true,
                    child: Material(
                      color: isSelected
                          ? theme.accent.withValues(alpha: 0.14)
                          : theme.bgCanvas,
                      surfaceTintColor: Colors.transparent,
                      clipBehavior: Clip.antiAlias,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(Radii.sm),
                        side: BorderSide(
                          color: isSelected ? theme.accent : theme.borderSubtle,
                          width: isSelected ? 1.8 : 1.0,
                        ),
                      ),
                      child: InkWell(
                        onTap: () =>
                            settingsNotifier.setFontFamily(option.family),
                        borderRadius: BorderRadius.circular(Radii.sm),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: Spacing.sm,
                            vertical: Spacing.xs,
                          ),
                          child: Text(
                            option.displayName,
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: option.family,
                              fontSize: 13,
                              fontWeight: isSelected
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                              color: isSelected
                                  ? theme.accent
                                  : theme.textPrimary,
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                }).toList(),
              ),
              const SizedBox(height: Spacing.md),

              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(Spacing.md),
                decoration: BoxDecoration(
                  color: theme.bgCanvas,
                  borderRadius: BorderRadius.circular(Radii.md),
                  border: Border.all(color: theme.borderSubtle),
                ),
                child: Text(
                  widget.showTextAlignment
                      ? 'The quick brown fox jumps over the lazy dog while moonlight drifts across quiet pages.'
                      : 'The quick brown fox jumps over the lazy dog.',
                  textAlign: widget.showTextAlignment
                      ? settings.textAlignment.toFlutterTextAlign()
                      : TextAlign.center,
                  style: settings.toReaderTextStyle(theme.textPrimary),
                ),
              ),
              const SizedBox(height: Spacing.md),

              _buildSliderRow(
                theme: theme,
                title: 'Font Size',
                valueDisplay: '${settings.fontSize.round()} pt',
                min: ReaderSettings.minFontSize,
                max: ReaderSettings.maxFontSize,
                divisions: 36,
                value: settings.fontSize,
                onChanged: settingsNotifier.setFontSize,
              ),
              const SizedBox(height: Spacing.xs),

              _buildSwitchRow(
                theme: theme,
                title: 'Bold Body Text',
                subtitle: 'Use heavier stroke weight for reflowable text',
                value: settings.boldBodyText,
                onChanged: settingsNotifier.setBoldBodyText,
              ),
              const SizedBox(height: Spacing.sm),

              _buildSliderRow(
                theme: theme,
                title: 'Line Spacing',
                valueDisplay: '${settings.lineHeight.toStringAsFixed(1)}x',
                min: 1.2,
                max: 2.4,
                divisions: 12,
                value: settings.lineHeight,
                onChanged: settingsNotifier.setLineHeight,
              ),
              const SizedBox(height: Spacing.xs),

              _buildSliderRow(
                theme: theme,
                title: 'Letter Spacing',
                valueDisplay: '${settings.letterSpacing.toStringAsFixed(1)} px',
                min: ReaderSettings.minLetterSpacing,
                max: ReaderSettings.maxLetterSpacing,
                divisions: 20,
                value: settings.letterSpacing,
                onChanged: settingsNotifier.setLetterSpacing,
              ),
              const SizedBox(height: Spacing.xs),

              _buildSliderRow(
                theme: theme,
                title: 'Word Spacing',
                valueDisplay: '${settings.wordSpacing.toStringAsFixed(1)} px',
                min: ReaderSettings.minWordSpacing,
                max: ReaderSettings.maxWordSpacing,
                divisions: 24,
                value: settings.wordSpacing,
                onChanged: settingsNotifier.setWordSpacing,
              ),
              const SizedBox(height: Spacing.xs),

              _buildSliderRow(
                theme: theme,
                title: 'Paragraph Spacing',
                valueDisplay: '${settings.paragraphSpacing.round()} px',
                min: 8.0,
                max: 36.0,
                divisions: 14,
                value: settings.paragraphSpacing,
                onChanged: settingsNotifier.setParagraphSpacing,
              ),
              const SizedBox(height: Spacing.xs),

              _buildSliderRow(
                theme: theme,
                title: 'Column Width',
                valueDisplay: '${settings.contentMaxWidth.round()} px',
                min: 480.0,
                max: 900.0,
                divisions: 21,
                value: settings.contentMaxWidth,
                onChanged: settingsNotifier.setContentMaxWidth,
              ),
              const SizedBox(height: Spacing.xs),

              _buildSliderRow(
                theme: theme,
                title: 'Horizontal Margin',
                valueDisplay: '${settings.horizontalPadding.round()} px',
                min: 12.0,
                max: 64.0,
                divisions: 13,
                value: settings.horizontalPadding,
                onChanged: settingsNotifier.setHorizontalPadding,
              ),
            ],
          ),
        ),
        const SizedBox(height: Spacing.md),

        // 3. ACCESSIBILITY
        _buildGroupHeading(theme, 'ACCESSIBILITY'),
        const SizedBox(height: Spacing.xs),
        InsetGroupedCard(
          padding: const EdgeInsets.all(Spacing.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildSwitchRow(
                theme: theme,
                title: 'Reading Focus Mode',
                subtitle: 'Dim surrounding text while audio plays',
                value: settings.readingFocusMode,
                onChanged: settingsNotifier.setReadingFocusMode,
              ),
              const Divider(height: Spacing.md),
              _buildSwitchRow(
                theme: theme,
                title: 'Colorblind-Safe Palette',
                subtitle:
                    'Use Okabe-Ito colors for highlights and audio tracking',
                value: settings.colorblindSafePalette,
                onChanged: settingsNotifier.setColorblindSafePalette,
              ),
              const Divider(height: Spacing.md),
              _buildSwitchRow(
                theme: theme,
                title: 'Reduce Transparency',
                subtitle:
                    'Use solid opaque bars and panels instead of frosted glass',
                value: settings.reduceTransparency,
                onChanged: settingsNotifier.setReduceTransparency,
              ),
            ],
          ),
        ),
        const SizedBox(height: Spacing.md),
      ],
    );
  }

  Widget _buildAudioTab({
    required ReaderThemeData theme,
    required ReaderSettings settings,
    required ReaderSettingsNotifier settingsNotifier,
  }) {
    final voiceState = ref.watch(voiceManagerProvider);
    final voiceNotifier = ref.read(voiceManagerProvider.notifier);
    final previewState = ref.watch(voicePreviewProvider);
    final ttsState = ref.watch(ttsStateProvider);
    final ttsNotifier = ref.read(ttsStateProvider.notifier);
    final showAndroidAcceleration =
        widget.showAndroidAccelerationControlsOverride ??
        (!kIsWeb && Platform.isAndroid);
    final telemetry = showAndroidAcceleration
        ? ref.watch(ttsTelemetryProvider)
        : null;
    final installedKokoroVoices = voiceState.installedKokoroVoices;
    final installedNonKokoroVoices = voiceState.installedNonKokoroVoices;
    final activeVoice = voiceState.activeVoice;
    final isKokoroSelected =
        activeVoice?.engineType == TtsEngineType.kokoro &&
        installedKokoroVoices.isNotEmpty;
    final topDropdownValue = isKokoroSelected
        ? _kokoroEngineDropdownValue
        : (activeVoice != null &&
                  installedNonKokoroVoices.any((v) => v.id == activeVoice.id)
              ? activeVoice.id
              : null);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildSectionHeader(theme, 'VOICE ENGINE & MODEL'),
        const SizedBox(height: Spacing.xs),

        if (!voiceState.hasInstalledModels)
          Container(
            padding: const EdgeInsets.all(Spacing.md),
            decoration: BoxDecoration(
              color: Colors.amber.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(Radii.md),
              border: Border.all(color: Colors.amber.withValues(alpha: 0.4)),
            ),
            child: Row(
              children: [
                PhosphorIcon(
                  PhosphorIconsFill.warningCircle,
                  color: Colors.amber.shade700,
                  size: 22,
                ),
                const SizedBox(width: Spacing.sm),
                Expanded(
                  child: Text(
                    'No TTS models installed. Download a voice model to enable speech playback.',
                    style: AppTypography.body.copyWith(
                      color: theme.textPrimary,
                      fontSize: 12,
                    ),
                  ),
                ),
                const SizedBox(width: Spacing.xs),
                TextButton.icon(
                  onPressed: () => VoiceManagerScreen.show(context),
                  icon: const PhosphorIcon(
                    PhosphorIconsLight.downloadSimple,
                    size: 16,
                  ),
                  label: const Text('Download'),
                ),
              ],
            ),
          )
        else ...[
          Row(
            children: [
              Expanded(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
                  decoration: BoxDecoration(
                    color: theme.bgCanvas,
                    borderRadius: BorderRadius.circular(Radii.sm),
                    border: Border.all(color: theme.borderSubtle),
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      value: topDropdownValue,
                      isExpanded: true,
                      dropdownColor: theme.bgCard,
                      icon: PhosphorIcon(
                        PhosphorIconsLight.caretDown,
                        size: 16,
                        color: theme.textMuted,
                      ),
                      hint: Text(
                        'Select a voice model',
                        style: AppTypography.body.copyWith(
                          color: theme.textMuted,
                        ),
                      ),
                      items: [
                        if (installedKokoroVoices.isNotEmpty)
                          DropdownMenuItem<String>(
                            value: _kokoroEngineDropdownValue,
                            child: Text(
                              'Kokoro Neural',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppTypography.body.copyWith(
                                color: theme.textPrimary,
                                fontSize: 13,
                              ),
                            ),
                          ),
                        ...installedNonKokoroVoices.map((voice) {
                          return DropdownMenuItem<String>(
                            value: voice.id,
                            child: Text(
                              '${voice.name} (${voice.locale})',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppTypography.body.copyWith(
                                color: theme.textPrimary,
                                fontSize: 13,
                              ),
                            ),
                          );
                        }),
                      ],
                      onChanged: (newValue) {
                        if (newValue == null || newValue == topDropdownValue) {
                          return;
                        }
                        if (newValue == _kokoroEngineDropdownValue) {
                          voiceNotifier.selectKokoroEngine();
                          return;
                        }
                        final picked = installedNonKokoroVoices
                            .where((v) => v.id == newValue)
                            .firstOrNull;
                        if (picked != null && picked.id != activeVoice?.id) {
                          voiceNotifier.selectVoice(picked);
                        }
                      },
                    ),
                  ),
                ),
              ),
              if (!isKokoroSelected &&
                  activeVoice != null &&
                  activeVoice.isInstalled) ...[
                const SizedBox(width: Spacing.xs),
                _buildPreviewIconButton(
                  voice: activeVoice,
                  previewState: previewState,
                  theme: theme,
                ),
              ],
              const SizedBox(width: Spacing.xs),
              IconButton(
                tooltip: 'Open Voice Manager',
                icon: PhosphorIcon(
                  PhosphorIconsLight.arrowSquareOut,
                  size: 20,
                  color: theme.textMuted,
                ),
                onPressed: () {
                  _previewNotifier.stopPreview();
                  VoiceManagerScreen.show(context);
                },
              ),
            ],
          ),

          if (activeVoice?.engineType.resourceHint case final hint?) ...[
            const SizedBox(height: Spacing.xs),
            Text(
              hint,
              style: AppTypography.micro.copyWith(color: theme.textMuted),
            ),
          ],

          if (isKokoroSelected) ...[
            const SizedBox(height: Spacing.sm),
            LayoutBuilder(
              builder: (context, constraints) {
                final textScale = MediaQuery.textScalerOf(context).scale(1.0);
                final activeKokoroVoice = installedKokoroVoices.any(
                  (v) => v.id == activeVoice?.id,
                )
                    ? activeVoice!
                    : installedKokoroVoices.first;
                final label = Text(
                  'Speaker Style:',
                  style: AppTypography.micro.copyWith(
                    color: theme.textMuted,
                    fontWeight: FontWeight.w600,
                  ),
                );
                final dropdownBox = Container(
                  padding: const EdgeInsets.symmetric(horizontal: Spacing.sm),
                  decoration: BoxDecoration(
                    color: theme.bgCanvas,
                    borderRadius: BorderRadius.circular(Radii.sm),
                    border: Border.all(color: theme.borderSubtle),
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      value: activeKokoroVoice.id,
                      isExpanded: true,
                      dropdownColor: theme.bgCard,
                      icon: PhosphorIcon(
                        PhosphorIconsLight.caretDown,
                        size: 16,
                        color: theme.textMuted,
                      ),
                      items: installedKokoroVoices.map((voice) {
                        return DropdownMenuItem<String>(
                          value: voice.id,
                          child: Text(
                            _formatKokoroSpeakerLabel(voice),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTypography.body.copyWith(
                              color: theme.textPrimary,
                              fontSize: 13,
                            ),
                          ),
                        );
                      }).toList(),
                      onChanged: (newId) {
                        if (newId == null || newId == activeVoice?.id) {
                          return;
                        }
                        final picked = installedKokoroVoices
                            .where((v) => v.id == newId)
                            .firstOrNull;
                        if (picked != null) {
                          voiceNotifier.selectVoice(picked);
                        }
                      },
                    ),
                  ),
                );
                final previewButton = _buildPreviewIconButton(
                  voice: activeKokoroVoice,
                  previewState: previewState,
                  theme: theme,
                );

                if (constraints.maxWidth < 260 || textScale > 1.3) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      label,
                      const SizedBox(height: Spacing.xxs),
                      Row(
                        children: [
                          Expanded(child: dropdownBox),
                          const SizedBox(width: Spacing.xs),
                          previewButton,
                        ],
                      ),
                    ],
                  );
                }

                return Row(
                  children: [
                    label,
                    const SizedBox(width: Spacing.sm),
                    Expanded(child: dropdownBox),
                    const SizedBox(width: Spacing.xs),
                    previewButton,
                  ],
                );
              },
            ),
          ],
          if (previewState.status == VoicePreviewStatus.error &&
              previewState.errorMessage != null) ...[
            const SizedBox(height: Spacing.xs),
            Row(
              children: [
                const PhosphorIcon(
                  PhosphorIconsFill.warningCircle,
                  size: 14,
                  color: Colors.redAccent,
                ),
                const SizedBox(width: Spacing.xs),
                Expanded(
                  child: Text(
                    previewState.errorMessage!,
                    style: AppTypography.micro.copyWith(
                      color: Colors.redAccent,
                      fontSize: 11,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Dismiss preview error',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
                  icon: PhosphorIcon(
                    PhosphorIconsLight.x,
                    size: 14,
                    color: theme.textMuted,
                  ),
                  onPressed: _previewNotifier.clearError,
                ),
              ],
            ),
          ],
        ],
        if (showAndroidAcceleration && telemetry != null) ...[
          const SizedBox(height: Spacing.lg),
          _buildAndroidAccelerationSection(
            theme: theme,
            settings: settings,
            settingsNotifier: settingsNotifier,
            telemetry: telemetry,
          ),
        ],
        const SizedBox(height: Spacing.lg),

        _buildSectionHeader(theme, 'AUDIO PLAYBACK CONTROLS'),
        const SizedBox(height: Spacing.xs),

        _buildSliderRow(
          theme: theme,
          title: 'Speech Rate',
          valueDisplay: '${ttsState.speechRate.toStringAsFixed(2)}x',
          min: 0.5,
          max: 2.5,
          divisions: 20,
          value: ttsState.speechRate,
          onChanged: ttsNotifier.setRate,
        ),
        const SizedBox(height: Spacing.sm),

        _buildSliderRow(
          theme: theme,
          title: 'Voice Pitch',
          valueDisplay: '${ttsState.pitch.toStringAsFixed(2)}x',
          min: 0.5,
          max: 1.5,
          divisions: 20,
          value: ttsState.pitch,
          onChanged: ttsNotifier.setPitch,
        ),
        const SizedBox(height: Spacing.lg),

        _buildSectionHeader(theme, 'SPEECH HIGHLIGHT & NAVIGATION'),
        const SizedBox(height: Spacing.xs),

        Text(
          'Highlight Style',
          style: AppTypography.body.copyWith(
            color: theme.textPrimary,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(height: Spacing.xs),
        SizedBox(
          width: double.infinity,
          child: SegmentedButton<TtsHighlightStyle>(
            showSelectedIcon: false,
            segments: [
              ButtonSegment<TtsHighlightStyle>(
                value: TtsHighlightStyle.background,
                label: _buildSegmentLabel('Fill'),
                icon: const PhosphorIcon(
                  PhosphorIconsLight.paintBucket,
                  size: 16,
                ),
              ),
              ButtonSegment<TtsHighlightStyle>(
                value: TtsHighlightStyle.underline,
                label: _buildSegmentLabel('Underline'),
                icon: const PhosphorIcon(
                  PhosphorIconsLight.textUnderline,
                  size: 16,
                ),
              ),
              ButtonSegment<TtsHighlightStyle>(
                value: TtsHighlightStyle.fillAndUnderline,
                label: _buildSegmentLabel('Fill + Underline'),
              ),
            ],
            selected: {settings.ttsHighlightStyle},
            onSelectionChanged: (newSelection) {
              settingsNotifier.setTtsHighlightStyle(newSelection.first);
            },
            style: _segmentedButtonStyle(theme),
          ),
        ),
        const SizedBox(height: Spacing.md),

        Container(
          padding: const EdgeInsets.symmetric(
            horizontal: Spacing.md,
            vertical: Spacing.sm,
          ),
          decoration: BoxDecoration(
            color: theme.bgCanvas,
            borderRadius: BorderRadius.circular(Radii.md),
            border: Border.all(color: theme.borderSubtle),
          ),
          child: _buildSwitchRow(
            theme: theme,
            title: 'Auto-Advance Pages',
            subtitle: 'Turn pages and scroll smoothly as audio advances',
            value: settings.ttsAutoAdvance,
            onChanged: settingsNotifier.setTtsAutoAdvance,
          ),
        ),
        const SizedBox(height: Spacing.md),
      ],
    );
  }

  Widget _buildGroupHeading(ReaderThemeData theme, String title) {
    return Semantics(
      header: true,
      child: Text(
        title,
        style: AppTypography.sectionHeader.copyWith(
          color: theme.textPrimary,
          letterSpacing: 0.8,
          fontWeight: FontWeight.w700,
        ),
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

  Widget _buildSwitchRow({
    required ReaderThemeData theme,
    required String title,
    required String subtitle,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    return MergeSemantics(
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: AppTypography.body.copyWith(
                    color: theme.textPrimary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: AppTypography.micro.copyWith(
                    color: theme.textMuted,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: Spacing.sm),
          Switch(
            value: value,
            activeThumbColor: theme.accent,
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }

  Widget _buildSliderRow({
    required ReaderThemeData theme,
    required String title,
    required String valueDisplay,
    required double min,
    required double max,
    required int divisions,
    required double value,
    required ValueChanged<double> onChanged,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Expanded(
              child: Text(
                title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: AppTypography.body.copyWith(
                  color: theme.textPrimary,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            const SizedBox(width: Spacing.xs),
            Text(
              valueDisplay,
              style: AppTypography.micro.copyWith(
                color: theme.textMuted,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
        SliderTheme(
          data: SliderThemeData(
            activeTrackColor: theme.accent,
            inactiveTrackColor: theme.borderSubtle,
            thumbColor: theme.accent,
            overlayColor: theme.accent.withValues(alpha: 0.12),
            trackHeight: 3,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
          ),
          child: Semantics(
            label: title,
            value: valueDisplay,
            child: Slider(
              value: value.clamp(min, max),
              min: min,
              max: max,
              divisions: divisions,
              onChanged: onChanged,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildAndroidAccelerationSection({
    required ReaderThemeData theme,
    required ReaderSettings settings,
    required ReaderSettingsNotifier settingsNotifier,
    required TtsTelemetrySnapshot telemetry,
  }) {
    final modeDescription = switch (settings.ttsAccelerationMode) {
      TtsAccelerationMode.auto =>
        'Auto (Recommended): Uses verified CPU defaults for both Kokoro and Piper.',
      TtsAccelerationMode.cpuOnly =>
        'CPU Only: Forces standard CPU execution and skips hardware accelerators.',
      TtsAccelerationMode.experimental =>
        'Experimental Acceleration: Tries XNNPACK SIMD for Piper (keeps Kokoro on CPU) with automatic fallback.',
    };

    final effectiveRtf = telemetry.medianRtf > 0
        ? telemetry.medianRtf
        : telemetry.rtf;
    final statusParts = <String>[
      'Active: ${telemetry.activeProvider}',
      if (telemetry.sessionInitMs > 0) 'Init ${telemetry.sessionInitMs}ms',
      if (effectiveRtf > 0) 'Median RTF ${effectiveRtf.toStringAsFixed(2)}x',
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildSectionHeader(theme, 'HARDWARE ACCELERATION (ANDROID)'),
        const SizedBox(height: Spacing.xs),
        SizedBox(
          width: double.infinity,
          child: SegmentedButton<TtsAccelerationMode>(
            showSelectedIcon: false,
            segments: [
              ButtonSegment<TtsAccelerationMode>(
                value: TtsAccelerationMode.auto,
                label: _buildSegmentLabel(TtsAccelerationMode.auto.shortLabel),
              ),
              ButtonSegment<TtsAccelerationMode>(
                value: TtsAccelerationMode.cpuOnly,
                label: _buildSegmentLabel(
                  TtsAccelerationMode.cpuOnly.shortLabel,
                ),
              ),
              ButtonSegment<TtsAccelerationMode>(
                value: TtsAccelerationMode.experimental,
                label: _buildSegmentLabel(
                  TtsAccelerationMode.experimental.shortLabel,
                ),
              ),
            ],
            selected: {settings.ttsAccelerationMode},
            onSelectionChanged: (sel) {
              if (sel.isNotEmpty) {
                settingsNotifier.setTtsAccelerationMode(sel.first);
              }
            },
            style: _segmentedButtonStyle(theme),
          ),
        ),
        const SizedBox(height: Spacing.xs),
        Text(
          modeDescription,
          style: AppTypography.micro.copyWith(
            color: theme.textMuted,
            fontSize: 11,
          ),
        ),
        const SizedBox(height: Spacing.xxs),
        Row(
          children: [
            Expanded(
              child: Text(
                statusParts.join(' · '),
                style: AppTypography.micro.copyWith(
                  color: theme.textMuted,
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            if (telemetry.hasBlacklistedEp)
              TextButton.icon(
                onPressed: () =>
                    ref.read(ttsTelemetryProvider.notifier).resetBlacklist(),
                icon: const PhosphorIcon(
                  PhosphorIconsLight.arrowCounterClockwise,
                  size: 14,
                ),
                label: const Text('Reset fallback'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: Spacing.xs),
                  textStyle: AppTypography.micro.copyWith(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
          ],
        ),
        if (telemetry.fallbackReason != null) ...[
          const SizedBox(height: 2),
          Text(
            'Fallback: ${telemetry.fallbackReason}',
            style: AppTypography.micro.copyWith(
              color: theme.textMuted,
              fontSize: 11,
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildPreviewIconButton({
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
        onPressed: _previewNotifier.stopPreview,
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
        onPressed: _previewNotifier.stopPreview,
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
      onPressed: () => _previewNotifier.togglePreview(voice),
    );
  }

  Widget _buildSegmentLabel(String text) => FittedBox(
    fit: BoxFit.scaleDown,
    child: Text(text, maxLines: 1, softWrap: false),
  );

  ButtonStyle _segmentedButtonStyle(ReaderThemeData theme) {
    return SegmentedButton.styleFrom(
      backgroundColor: theme.bgCanvas,
      selectedBackgroundColor: theme.accent.withValues(alpha: 0.15),
      foregroundColor: theme.textPrimary,
      selectedForegroundColor: theme.accent,
      side: BorderSide(color: theme.borderSubtle),
      padding: const EdgeInsets.symmetric(horizontal: Spacing.xs),
      visualDensity: VisualDensity.compact,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Radii.sm),
      ),
    );
  }
}
