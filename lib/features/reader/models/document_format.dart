import 'package:path/path.dart' as p;

/// User-facing exception thrown when importing a corrupt, DRM-protected,
/// or unsupported document file.
class DocumentImportException implements Exception {
  const DocumentImportException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Canonical format classification, file extension filtering, and
/// word-based page estimation helpers shared across Kawi.
abstract final class DocumentFormat {
  static const List<String> reflowableExtensions = ['epub', 'fb2', 'md', 'txt'];
  static const List<String> fixedLayoutExtensions = [
    'pdf',
    'mobi',
    'cbz',
    'xps',
  ];
  static const List<String> textSearchableExtensions = [
    ...reflowableExtensions,
    'pdf',
    'mobi',
    'xps',
  ];
  static const List<String> supportedExtensions = [
    ...reflowableExtensions,
    ...fixedLayoutExtensions,
  ];
  static const Set<String> supportedExtensionDots = {
    '.epub',
    '.fb2',
    '.md',
    '.txt',
    '.pdf',
    '.mobi',
    '.cbz',
    '.xps',
  };
  static const String supportedFormatsDisplay =
      'EPUB, FB2, MD, TXT, PDF, MOBI, CBZ, XPS';

  /// Normalizes a raw format string (`'epub'`, `'.MD'`) or file path into a
  /// lowercase extension without a leading dot.
  static String normalize(String formatOrPath) {
    final trimmed = formatOrPath.trim().toLowerCase();
    if (trimmed.isEmpty) return '';

    if (trimmed.startsWith('.') &&
        !trimmed.contains('/') &&
        !trimmed.contains('\\')) {
      final dotIdx = trimmed.lastIndexOf('.');
      return dotIdx >= 0 ? trimmed.substring(dotIdx + 1) : '';
    }

    if (trimmed.contains('/') ||
        trimmed.contains('\\') ||
        trimmed.contains('.')) {
      final ext = p.extension(trimmed);
      if (ext.isNotEmpty) {
        return ext.startsWith('.') ? ext.substring(1) : ext;
      }
    }

    return trimmed.startsWith('.') ? trimmed.substring(1) : trimmed;
  }

  static bool isReflowable(String formatOrPath) =>
      reflowableExtensions.contains(normalize(formatOrPath));

  static bool isFixedLayout(String formatOrPath) =>
      fixedLayoutExtensions.contains(normalize(formatOrPath));

  static bool isMuPdfBacked(String formatOrPath) =>
      isFixedLayout(formatOrPath);

  static bool isTextSearchable(String formatOrPath) =>
      textSearchableExtensions.contains(normalize(formatOrPath));

  static bool isSupported(String formatOrPath) =>
      supportedExtensions.contains(normalize(formatOrPath));

  static String badgeLabel(String formatOrPath) {
    final norm = normalize(formatOrPath);
    if (norm.isEmpty) return 'DOC';
    return norm.toUpperCase();
  }

  /// Estimates page count using ~275 words per page (or ~1500 non-whitespace
  /// characters when word boundaries are sparse), clamped to `1..100000`.
  static int estimatePageCountFromPlainText(String text) {
    if (text.isEmpty) return 1;
    return estimatePageCountFromParagraphs([text]);
  }

  /// Estimates page count across a collection of plain-text blocks/chapters.
  static int estimatePageCountFromParagraphs(Iterable<String> texts) {
    var totalWords = 0;
    var totalChars = 0;

    for (final text in texts) {
      var inWord = false;
      for (final unit in text.codeUnits) {
        final isWs =
            unit == 0x20 ||
            unit == 0x0A ||
            unit == 0x0D ||
            unit == 0x09 ||
            unit == 0x0C ||
            unit == 0xA0;
        if (isWs) {
          inWord = false;
        } else {
          totalChars++;
          if (!inWord) {
            totalWords++;
            inWord = true;
          }
        }
      }
    }

    if (totalWords > 0) {
      return (totalWords / 275).ceil().clamp(1, 100000);
    }
    if (totalChars > 0) {
      return (totalChars / 1500).ceil().clamp(1, 100000);
    }
    return 1;
  }
}
