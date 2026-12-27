import 'dart:ui' show FontVariation, TextAlign;

import 'package:flutter/painting.dart' show Color, FontWeight, TextStyle;

import '../../../core/theme/typography.dart';
import '../../tts/models/tts_models.dart';

enum ReaderTextAlignment {
  left,
  justify;

  String get displayName => switch (this) {
    left => 'Left',
    justify => 'Justify',
  };

  TextAlign toFlutterTextAlign() => switch (this) {
    left => TextAlign.start,
    justify => TextAlign.justify,
  };
}

enum ReadingMode {
  continuous,
  paginated;

  String get displayName => switch (this) {
    continuous => 'Continuous',
    paginated => 'Paginated',
  };
}

enum TtsHighlightStyle {
  background,
  underline,
  fillAndUnderline;

  String get displayName => switch (this) {
    background => 'Fill',
    underline => 'Underline',
    fillAndUnderline => 'Fill + Underline',
  };

  bool get hasFill => this == background || this == fillAndUnderline;
  bool get hasUnderline => this == underline || this == fillAndUnderline;
}

class ReaderSettings {
  const ReaderSettings({
    this.fontFamily = AppTypography.readerSerif,
    this.fontSize = 18.0,
    this.lineHeight = 1.6,
    this.paragraphSpacing = 16.0,
    this.contentMaxWidth = 680.0,
    this.horizontalPadding = 24.0,
    this.letterSpacing = 0.0,
    this.wordSpacing = 0.0,
    this.boldBodyText = false,
    this.readingFocusMode = false,
    this.colorblindSafePalette = false,
    this.reduceTransparency = false,
    this.mode = ReadingMode.continuous,
    this.textAlignment = ReaderTextAlignment.left,
    this.ttsAutoAdvance = true,
    this.ttsHighlightStyle = TtsHighlightStyle.background,
    this.ttsAccelerationMode = TtsAccelerationMode.auto,
  });

  static const double minFontSize = 12.0;
  static const double maxFontSize = 48.0;
  static const double minLetterSpacing = 0.0;
  static const double maxLetterSpacing = 2.0;
  static const double minWordSpacing = 0.0;
  static const double maxWordSpacing = 6.0;

  final String fontFamily;
  final double fontSize;
  final double lineHeight;
  final double paragraphSpacing;
  final double contentMaxWidth;
  final double horizontalPadding;
  final double letterSpacing;
  final double wordSpacing;
  final bool boldBodyText;
  final bool readingFocusMode;
  final bool colorblindSafePalette;
  final bool reduceTransparency;
  final ReadingMode mode;
  final ReaderTextAlignment textAlignment;
  final bool ttsAutoAdvance;
  final TtsHighlightStyle ttsHighlightStyle;
  final TtsAccelerationMode ttsAccelerationMode;

  bool get isPaginated => mode == ReadingMode.paginated;

  /// Alias for contentMaxWidth to support columnWidth property access.
  double get columnWidth => contentMaxWidth;

  /// Builds the canonical body [TextStyle] used identically across
  /// `ChapterPaginator`, `ReaderCanvas`, and the live preview card.
  ///
  /// When [boldBodyText] is enabled, both `FontWeight.w600` (for static font
  /// families) and `FontVariation.weight(600)` (for variable font families such
  /// as Literata and Inter) are applied so every bundled typeface visibly bolds.
  TextStyle toReaderTextStyle(Color textColor) => TextStyle(
    fontFamily: fontFamily,
    fontSize: fontSize,
    height: lineHeight,
    fontWeight: boldBodyText ? FontWeight.w600 : FontWeight.w400,
    fontVariations: boldBodyText ? const [FontVariation.weight(600)] : null,
    letterSpacing: letterSpacing > 0 ? letterSpacing : null,
    wordSpacing: wordSpacing > 0 ? wordSpacing : null,
    color: textColor,
  );

  ReaderSettings copyWith({
    String? fontFamily,
    double? fontSize,
    double? lineHeight,
    double? paragraphSpacing,
    double? contentMaxWidth,
    double? horizontalPadding,
    double? letterSpacing,
    double? wordSpacing,
    bool? boldBodyText,
    bool? readingFocusMode,
    bool? colorblindSafePalette,
    bool? reduceTransparency,
    ReadingMode? mode,
    ReaderTextAlignment? textAlignment,
    bool? ttsAutoAdvance,
    TtsHighlightStyle? ttsHighlightStyle,
    TtsAccelerationMode? ttsAccelerationMode,
  }) {
    return ReaderSettings(
      fontFamily: fontFamily ?? this.fontFamily,
      fontSize: fontSize ?? this.fontSize,
      lineHeight: lineHeight ?? this.lineHeight,
      paragraphSpacing: paragraphSpacing ?? this.paragraphSpacing,
      contentMaxWidth: contentMaxWidth ?? this.contentMaxWidth,
      horizontalPadding: horizontalPadding ?? this.horizontalPadding,
      letterSpacing: letterSpacing ?? this.letterSpacing,
      wordSpacing: wordSpacing ?? this.wordSpacing,
      boldBodyText: boldBodyText ?? this.boldBodyText,
      readingFocusMode: readingFocusMode ?? this.readingFocusMode,
      colorblindSafePalette:
          colorblindSafePalette ?? this.colorblindSafePalette,
      reduceTransparency: reduceTransparency ?? this.reduceTransparency,
      mode: mode ?? this.mode,
      textAlignment: textAlignment ?? this.textAlignment,
      ttsAutoAdvance: ttsAutoAdvance ?? this.ttsAutoAdvance,
      ttsHighlightStyle: ttsHighlightStyle ?? this.ttsHighlightStyle,
      ttsAccelerationMode: ttsAccelerationMode ?? this.ttsAccelerationMode,
    );
  }

  Map<String, String> toSettingsMap() {
    return {
      'reader_font_family': fontFamily,
      'reader_font_size': fontSize.toString(),
      'reader_line_height': lineHeight.toString(),
      'reader_paragraph_spacing': paragraphSpacing.toString(),
      'reader_content_max_width': contentMaxWidth.toString(),
      'reader_horizontal_padding': horizontalPadding.toString(),
      'reader_letter_spacing': letterSpacing.toString(),
      'reader_word_spacing': wordSpacing.toString(),
      'reader_bold_body_text': boldBodyText.toString(),
      'reader_focus_mode': readingFocusMode.toString(),
      'reader_colorblind_safe_palette': colorblindSafePalette.toString(),
      'reader_reduce_transparency': reduceTransparency.toString(),
      'reader_mode': mode.name,
      'reader_text_alignment': textAlignment.name,
      'reader_tts_auto_advance': ttsAutoAdvance.toString(),
      'reader_tts_highlight_style': ttsHighlightStyle.name,
      'reader_tts_accel_mode': ttsAccelerationMode.name,
    };
  }

  factory ReaderSettings.fromSettingsMap(Map<String, String> map) {
    final rawFontFamily = map['reader_font_family']?.trim();
    final parsedFontSize = double.tryParse(map['reader_font_size'] ?? '');
    final parsedLetterSpacing = double.tryParse(
      map['reader_letter_spacing'] ?? '',
    );
    final parsedWordSpacing = double.tryParse(map['reader_word_spacing'] ?? '');

    return ReaderSettings(
      fontFamily: (rawFontFamily != null && rawFontFamily.isNotEmpty)
          ? rawFontFamily
          : AppTypography.readerSerif,
      fontSize: (parsedFontSize ?? 18.0).clamp(minFontSize, maxFontSize),
      lineHeight: double.tryParse(map['reader_line_height'] ?? '') ?? 1.6,
      paragraphSpacing:
          double.tryParse(map['reader_paragraph_spacing'] ?? '') ?? 16.0,
      contentMaxWidth:
          double.tryParse(map['reader_content_max_width'] ?? '') ?? 680.0,
      horizontalPadding:
          double.tryParse(map['reader_horizontal_padding'] ?? '') ?? 24.0,
      letterSpacing: (parsedLetterSpacing ?? 0.0).clamp(
        minLetterSpacing,
        maxLetterSpacing,
      ),
      wordSpacing: (parsedWordSpacing ?? 0.0).clamp(
        minWordSpacing,
        maxWordSpacing,
      ),
      boldBodyText: map['reader_bold_body_text'] == 'true',
      readingFocusMode: map['reader_focus_mode'] == 'true',
      colorblindSafePalette: map['reader_colorblind_safe_palette'] == 'true',
      reduceTransparency: map['reader_reduce_transparency'] == 'true',
      mode: map['reader_mode'] == ReadingMode.paginated.name
          ? ReadingMode.paginated
          : ReadingMode.continuous,
      textAlignment: ReaderTextAlignment.values.firstWhere(
        (e) => e.name == map['reader_text_alignment'],
        orElse: () => ReaderTextAlignment.left,
      ),
      ttsAutoAdvance: map['reader_tts_auto_advance'] == null
          ? true
          : (map['reader_tts_auto_advance'] == 'true'),
      ttsHighlightStyle: TtsHighlightStyle.values.firstWhere(
        (e) => e.name == map['reader_tts_highlight_style'],
        orElse: () => TtsHighlightStyle.background,
      ),
      ttsAccelerationMode: TtsAccelerationMode.values.firstWhere(
        (e) => e.name == map['reader_tts_accel_mode'],
        orElse: () => TtsAccelerationMode.auto,
      ),
    );
  }
}
