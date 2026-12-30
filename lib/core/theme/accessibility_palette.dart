import 'package:material_ui/material_ui.dart';

import 'reader_theme_data.dart';

/// Okabe-Ito-inspired colorblind-safe palette resolver for user highlights
/// and TTS active-sentence tracking.
///
/// Canonical hex keys stored in SQLite are never mutated; colors are remapped
/// purely at render time when `colorblindSafe` is enabled.
abstract final class AccessibilityPalette {
  static const List<({String label, String hex, Color color})>
  defaultHighlights = [
    (label: 'Amber', hex: '#FFD54F', color: Color(0xFFFFD54F)),
    (label: 'Mint', hex: '#81C784', color: Color(0xFF81C784)),
    (label: 'Sky', hex: '#64B5F6', color: Color(0xFF64B5F6)),
    (label: 'Coral', hex: '#FF8A80', color: Color(0xFFFF8A80)),
  ];

  // Okabe-Ito light-theme variants (avoiding red/green ambiguity)
  static const Color _oiAmberLight = Color(0xFFE69F00); // Orange
  static const Color _oiMintLight = Color(0xFF009E73); // Bluish green / teal
  static const Color _oiSkyLight = Color(0xFF0072B2); // Blue
  static const Color _oiCoralLight = Color(0xFFCC79A7); // Reddish purple

  // Okabe-Ito dark-theme variants (higher luminance for dark surfaces)
  static const Color _oiAmberDark = Color(0xFFF0B429);
  static const Color _oiMintDark = Color(0xFF2EC4B6);
  static const Color _oiSkyDark = Color(0xFF56B4E9);
  static const Color _oiCoralDark = Color(0xFFE08EBF);

  /// Returns swatch entries reflecting the active palette mode while keeping
  /// canonical hex keys intact for persistence.
  static List<({String label, String hex, Color color})>
  highlightPaletteEntries({
    required bool isDark,
    required bool colorblindSafe,
  }) {
    if (!colorblindSafe) return defaultHighlights;
    return [
      for (final entry in defaultHighlights)
        (
          label: entry.label,
          hex: entry.hex,
          color: resolveHighlightColor(
            colorHex: entry.hex,
            isDark: isDark,
            colorblindSafe: true,
          ),
        ),
    ];
  }

  /// Resolves a highlight color hex (or `'underline'`) into a display [Color].
  static Color resolveHighlightColor({
    required String colorHex,
    required bool isDark,
    required bool colorblindSafe,
  }) {
    final normalized = colorHex.trim().toLowerCase();
    if (colorblindSafe) {
      switch (normalized) {
        case 'underline':
          return isDark ? _oiSkyDark : _oiSkyLight;
        case '#ffd54f':
        case 'ffd54f':
          return isDark ? _oiAmberDark : _oiAmberLight;
        case '#81c784':
        case '81c784':
          return isDark ? _oiMintDark : _oiMintLight;
        case '#64b5f6':
        case '64b5f6':
          return isDark ? _oiSkyDark : _oiSkyLight;
        case '#ff8a80':
        case 'ff8a80':
          return isDark ? _oiCoralDark : _oiCoralLight;
      }
    }

    if (normalized == 'underline') {
      return isDark ? const Color(0xFF64B5F6) : const Color(0xFF1E88E5);
    }

    final cleanHex = normalized.replaceFirst('#', '');
    final intVal = int.tryParse(cleanHex, radix: 16);
    if (intVal != null) {
      return cleanHex.length == 6 ? Color(intVal | 0xFF000000) : Color(intVal);
    }
    return colorblindSafe
        ? (isDark ? _oiAmberDark : _oiAmberLight)
        : const Color(0xFFFFD54F);
  }

  /// Resolves the translucent background fill tint for a user highlight.
  static Color resolveHighlightBackgroundTint({
    required String colorHex,
    required bool isDark,
    required bool colorblindSafe,
  }) {
    final base = resolveHighlightColor(
      colorHex: colorHex,
      isDark: isDark,
      colorblindSafe: colorblindSafe,
    );
    final alpha = colorblindSafe ? (isDark ? 0.40 : 0.32) : (isDark ? 0.42 : 0.35);
    return base.withValues(alpha: alpha);
  }

  /// Resolves the active TTS sentence background fill color.
  static Color resolveTtsFillColor({
    required ReaderThemeData theme,
    required bool colorblindSafe,
  }) {
    if (!colorblindSafe) return theme.ttsHighlight;
    if (theme.isHighContrast) {
      return theme.isDark ? const Color(0xFF004B6E) : const Color(0xFFB3E5FC);
    }
    return theme.isDark
        ? _oiSkyDark.withValues(alpha: 0.34)
        : _oiSkyDark.withValues(alpha: 0.30);
  }

  /// Resolves the active TTS sentence underline stroke color.
  static Color resolveTtsUnderlineColor({
    required ReaderThemeData theme,
    required bool colorblindSafe,
  }) {
    if (!colorblindSafe) return theme.accent;
    return theme.isDark ? _oiSkyDark : _oiSkyLight;
  }

  /// Resolves the passive search-match fill color.
  static Color resolvePassiveSearchFill({
    required ReaderThemeData theme,
    required bool colorblindSafe,
  }) {
    if (colorblindSafe) {
      return (theme.isDark ? _oiAmberDark : _oiAmberLight).withValues(
        alpha: theme.isDark ? 0.35 : 0.30,
      );
    }
    return theme.isDark
        ? const Color(0xFFFFEB3B).withValues(alpha: 0.35)
        : const Color(0xFFFFD54F).withValues(alpha: 0.45);
  }

  /// Resolves the active focused search-match fill color.
  static Color resolveActiveSearchFill({
    required ReaderThemeData theme,
    required bool colorblindSafe,
  }) {
    if (colorblindSafe) {
      return (theme.isDark ? _oiAmberDark : _oiAmberLight).withValues(
        alpha: theme.isDark ? 0.65 : 0.55,
      );
    }
    return theme.isDark
        ? const Color(0xFFFF9800).withValues(alpha: 0.75)
        : const Color(0xFFFF9800).withValues(alpha: 0.60);
  }
}
