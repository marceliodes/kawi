import '../../tts/services/tts_text_normalizer.dart';

/// Shared text normalization and paragraph splitting for MuPDF-backed fixed-layout
/// pages so search offsets and UI rendering remain 1:1 aligned.
abstract final class FixedLayoutTextNormalizer {
  static final RegExp paragraphBreakRegex = RegExp(r'(?:\r?\n){2,}');

  /// Normalizes MuPDF extracted page text identically to `_PageContentWidget`
  /// and returns non-empty trimmed paragraphs.
  static List<String> extractParagraphs(String rawPlainText) {
    final flattened = TtsTextNormalizer.flattenSoftLineBreaks(rawPlainText);
    return flattened
        .split(paragraphBreakRegex)
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty)
        .toList(growable: false);
  }
}
