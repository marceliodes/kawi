import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kawi/core/theme/accessibility_palette.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';

double _contrastRatio(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  final lighter = la >= lb ? la : lb;
  final darker = la >= lb ? lb : la;
  return (lighter + 0.05) / (darker + 0.05);
}

void main() {
  group('ReaderThemePreset', () {
    test('light presets report isDark false', () {
      expect(ReaderThemePreset.paper.isDark, isFalse);
      expect(ReaderThemePreset.cupertinoLight.isDark, isFalse);
      expect(ReaderThemePreset.gruvboxLight.isDark, isFalse);
      expect(ReaderThemePreset.highContrastLight.isDark, isFalse);
    });

    test('dark presets report isDark true', () {
      expect(ReaderThemePreset.gruvboxDark.isDark, isTrue);
      expect(ReaderThemePreset.cupertinoDark.isDark, isTrue);
      expect(ReaderThemePreset.oledBlack.isDark, isTrue);
      expect(ReaderThemePreset.highContrastDark.isDark, isTrue);
    });

    test('high contrast presets report isHighContrast true', () {
      expect(ReaderThemePreset.highContrastLight.isHighContrast, isTrue);
      expect(ReaderThemePreset.highContrastDark.isHighContrast, isTrue);
      expect(ReaderThemePreset.paper.isHighContrast, isFalse);
      expect(ReaderThemePreset.oledBlack.isHighContrast, isFalse);
    });

    test('preset displayNames match DESIGN.md', () {
      expect(ReaderThemePreset.paper.displayName, 'Paper');
      expect(ReaderThemePreset.cupertinoLight.displayName, 'Cupertino Light');
      expect(ReaderThemePreset.gruvboxLight.displayName, 'Gruvbox Light');
      expect(ReaderThemePreset.gruvboxDark.displayName, 'Gruvbox Dark');
      expect(ReaderThemePreset.cupertinoDark.displayName, 'Cupertino Dark');
      expect(ReaderThemePreset.oledBlack.displayName, 'OLED Black');
      expect(
        ReaderThemePreset.highContrastLight.displayName,
        'High Contrast Light',
      );
      expect(
        ReaderThemePreset.highContrastDark.displayName,
        'High Contrast Dark',
      );
    });
  });

  group('ReaderThemeTokens', () {
    test('all presets produce valid theme data', () {
      for (final preset in ReaderThemePreset.values) {
        final data = ReaderThemeTokens.fromPreset(preset);
        expect(data.bgCanvas, isA<Color>());
        expect(data.bgCard, isA<Color>());
        expect(data.bgDock, isA<Color>());
        expect(data.textPrimary, isA<Color>());
        expect(data.textMuted, isA<Color>());
        expect(data.accent, isA<Color>());
        expect(data.ttsHighlight, isA<Color>());
        expect(data.borderSubtle, isA<Color>());
      }
    });

    test('paper preset matches DESIGN.md hex values', () {
      final paper = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
      expect(paper.bgCanvas, const Color(0xFFF8F9FA));
      expect(paper.textPrimary, const Color(0xFF1A1A1A));
      expect(paper.accent, const Color(0xFF2563EB));
      expect(paper.borderSubtle, const Color(0xFFE4E4E7));
    });

    test('oledBlack preset matches DESIGN.md hex values', () {
      final oled = ReaderThemeTokens.fromPreset(ReaderThemePreset.oledBlack);
      expect(oled.bgCanvas, const Color(0xFF000000));
      expect(oled.bgCard, const Color(0xFF121212));
      expect(oled.accent, const Color(0xFF60A5FA));
      expect(oled.isDark, isTrue);
    });

    test('isDark matches preset isDark', () {
      for (final preset in ReaderThemePreset.values) {
        final data = ReaderThemeTokens.fromPreset(preset);
        expect(data.isDark, preset.isDark);
      }
    });

    test('all presets expose contrasted PDF backdrop and elevated page sheet tokens', () {
      for (final preset in ReaderThemePreset.values) {
        final data = ReaderThemeTokens.fromPreset(preset);
        expect(data.pdfViewportBackdrop, isNot(equals(data.pdfPageSurface)));
        expect(
          data.pdfViewportBackdrop.computeLuminance(),
          lessThan(data.pdfPageSurface.computeLuminance()),
          reason: '${preset.displayName} backdrop should be darker than page surface',
        );
        expect(data.pdfPageBorder, equals(data.borderSubtle));
        expect(data.pdfPageShadows, isNotEmpty);
      }
    });

    test('high contrast presets satisfy WCAG AAA (>= 7:1) contrast ratios', () {
      for (final preset in [
        ReaderThemePreset.highContrastLight,
        ReaderThemePreset.highContrastDark,
      ]) {
        final data = ReaderThemeTokens.fromPreset(preset);
        expect(data.isHighContrast, isTrue);
        expect(
          _contrastRatio(data.textPrimary, data.bgCanvas),
          greaterThanOrEqualTo(7.0),
        );
        expect(
          _contrastRatio(data.textPrimary, data.bgCard),
          greaterThanOrEqualTo(7.0),
        );
        expect(
          _contrastRatio(data.textMuted, data.bgCanvas),
          greaterThanOrEqualTo(7.0),
        );
        expect(
          _contrastRatio(data.accent, data.bgCanvas),
          greaterThanOrEqualTo(7.0),
        );
        expect(
          _contrastRatio(data.textPrimary, data.ttsHighlight),
          greaterThanOrEqualTo(7.0),
        );
      }
    });
  });

  group('AccessibilityPalette', () {
    test('remaps all 4 highlight slots and underline to Okabe-Ito colors', () {
      final defaultColors = AccessibilityPalette.highlightPaletteEntries(
        isDark: false,
        colorblindSafe: false,
      );
      final safeLight = AccessibilityPalette.highlightPaletteEntries(
        isDark: false,
        colorblindSafe: true,
      );
      final safeDark = AccessibilityPalette.highlightPaletteEntries(
        isDark: true,
        colorblindSafe: true,
      );

      expect(safeLight.length, 4);
      expect(safeDark.length, 4);
      for (var i = 0; i < 4; i++) {
        // Canonical hex keys are preserved for persistence
        expect(safeLight[i].hex, defaultColors[i].hex);
        expect(safeDark[i].hex, defaultColors[i].hex);
        // Rendered colors switch away from default red/green tones
        expect(safeLight[i].color, isNot(equals(defaultColors[i].color)));
        expect(safeDark[i].color, isNot(equals(defaultColors[i].color)));
      }
      // Underline resolves cleanly in both modes
      expect(
        AccessibilityPalette.resolveHighlightColor(
          colorHex: 'underline',
          isDark: false,
          colorblindSafe: true,
        ),
        const Color(0xFF0072B2),
      );
      expect(
        AccessibilityPalette.resolveHighlightColor(
          colorHex: 'underline',
          isDark: true,
          colorblindSafe: true,
        ),
        const Color(0xFF56B4E9),
      );
    });

    test('resolves distinct TTS fill and underline colors', () {
      final light = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
      final dark = ReaderThemeTokens.fromPreset(ReaderThemePreset.cupertinoDark);
      expect(
        AccessibilityPalette.resolveTtsFillColor(
          theme: light,
          colorblindSafe: false,
        ),
        light.ttsHighlight,
      );
      expect(
        AccessibilityPalette.resolveTtsFillColor(
          theme: light,
          colorblindSafe: true,
        ),
        isNot(equals(light.ttsHighlight)),
      );
      expect(
        AccessibilityPalette.resolveTtsUnderlineColor(
          theme: dark,
          colorblindSafe: true,
        ),
        const Color(0xFF56B4E9),
      );
    });
  });
}
