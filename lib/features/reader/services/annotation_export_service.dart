import '../models/highlight.dart';

/// Metadata describing the book being exported.
class AnnotationExportMetadata {
  const AnnotationExportMetadata({
    required this.title,
    this.author,
    this.isFixedLayout = false,
  });

  final String title;
  final String? author;
  final bool isFixedLayout;
}

/// Pure business-logic formatter for exporting highlights and notes into
/// Obsidian-, Logseq-, and Notion-compatible Markdown.
abstract final class AnnotationExportService {
  static const Map<String, String> _knownColorLabels = {
    '#FFD54F': 'Amber',
    '#81C784': 'Mint',
    '#64B5F6': 'Sky',
    '#FF8A80': 'Coral',
  };

  /// Formats a full book's highlights and notes into structured Markdown
  /// with YAML frontmatter, sorted by chapter and anchor position.
  static String formatDocumentMarkdown({
    required AnnotationExportMetadata metadata,
    required List<Highlight> highlights,
    Map<int, String> chapterTitles = const {},
    DateTime? exportedAt,
  }) {
    final timestamp = exportedAt ?? DateTime.now();
    final rawTitle = metadata.title.trim();
    final safeTitle = rawTitle.isEmpty ? 'Untitled' : rawTitle;
    final rawAuthor = metadata.author?.trim() ?? '';

    final buffer = StringBuffer();
    buffer.writeln('---');
    buffer.writeln('title: ${_escapeYamlScalar(safeTitle)}');
    buffer.writeln('author: ${_escapeYamlScalar(rawAuthor)}');
    buffer.writeln(
      'exported_at: ${_escapeYamlScalar(timestamp.toIso8601String())}',
    );
    buffer.writeln('highlights_count: ${highlights.length}');
    buffer.writeln('---');
    buffer.writeln();
    buffer.writeln('# ${_escapeInlineHeading(safeTitle)}');
    if (rawAuthor.isNotEmpty) {
      buffer.writeln('*by ${_escapeInlineHeading(rawAuthor)}*');
    }

    if (highlights.isEmpty) {
      buffer.writeln();
      buffer.writeln('_No highlights or notes recorded._');
      return buffer.toString();
    }

    final sorted = List<Highlight>.from(highlights)..sort(_compareHighlights);

    int? currentChapter;
    for (final highlight in sorted) {
      final chapterIndex = highlight.startAnchor.chapterIndex;
      if (currentChapter != chapterIndex) {
        currentChapter = chapterIndex;
        final heading = _resolveChapterHeading(
          chapterIndex: chapterIndex,
          chapterTitles: chapterTitles,
          isFixedLayout: metadata.isFixedLayout,
        );
        buffer.writeln();
        buffer.writeln('## $heading');
      }

      buffer.writeln();
      _writeHighlightBlock(buffer, highlight);
    }

    return buffer.toString();
  }

  /// Formats a single highlight (with optional chapter heading and note)
  /// for clipboard sharing without full-book YAML frontmatter.
  static String formatSingleHighlightMarkdown({
    required Highlight highlight,
    String? chapterTitle,
    bool isFixedLayout = false,
  }) {
    final buffer = StringBuffer();
    final resolvedHeading =
        chapterTitle != null && chapterTitle.trim().isNotEmpty
        ? _escapeInlineHeading(chapterTitle.trim())
        : '${isFixedLayout ? 'Page' : 'Chapter'} ${highlight.startAnchor.chapterIndex + 1}';

    buffer.writeln('### $resolvedHeading');
    buffer.writeln();
    _writeHighlightBlock(buffer, highlight);
    return buffer.toString().trimRight();
  }

  /// Produces a cross-platform safe filename such as `Dune_Notes.md`.
  static String buildSuggestedFileName(String bookTitle) {
    var sanitized = bookTitle
        .trim()
        .replaceAll(RegExp(r'\s+'), '_')
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_')
        .replaceAll(RegExp(r'_{2,}'), '_');

    // Strip leading/trailing dots and underscores to avoid hidden dotfiles.
    sanitized = sanitized.replaceAll(RegExp(r'^[._]+|[._]+$'), '');

    if (sanitized.isEmpty) {
      sanitized = 'Book';
    } else if (sanitized.length > 100) {
      sanitized = sanitized.substring(0, 100).replaceAll(RegExp(r'[._]+$'), '');
      if (sanitized.isEmpty) {
        sanitized = 'Book';
      }
    }

    return '${sanitized}_Notes.md';
  }

  /// Maps stored `colorHex` values to human-readable style labels.
  static String resolveStyleLabel(String colorHex) {
    final normalized = colorHex.trim();
    if (normalized.toLowerCase() == 'underline') {
      return 'Underline';
    }
    final upper = normalized.toUpperCase();
    final known = _knownColorLabels[upper];
    if (known != null) {
      return known;
    }
    return upper.isEmpty ? 'Highlight' : 'Highlight ($upper)';
  }

  static void _writeHighlightBlock(StringBuffer buffer, Highlight highlight) {
    final escapedText = _escapeProseMarkdown(
      _normalizeLineEndings(highlight.highlightedText).trim(),
    );
    final quoteLines = escapedText.split('\n');
    for (var i = 0; i < quoteLines.length; i++) {
      final line = quoteLines[i];
      if (quoteLines.length == 1) {
        buffer.writeln('> "$line"');
      } else if (i == 0) {
        buffer.writeln('> "$line');
      } else if (i == quoteLines.length - 1) {
        buffer.writeln('> $line"');
      } else if (line.isEmpty) {
        buffer.writeln('>');
      } else {
        buffer.writeln('> $line');
      }
    }

    final styleLabel = resolveStyleLabel(highlight.colorHex);
    buffer.writeln('> — *$styleLabel*');

    final rawNote = highlight.note;
    if (rawNote != null && rawNote.trim().isNotEmpty) {
      final normalizedNote = _sanitizeNoteMarkdown(
        _normalizeLineEndings(rawNote).trim(),
      );
      final noteLines = normalizedNote.split('\n');
      buffer.writeln('>');
      buffer.writeln('> **Note:** ${noteLines.first}');
      for (var i = 1; i < noteLines.length; i++) {
        final line = noteLines[i];
        if (line.isEmpty) {
          buffer.writeln('>');
        } else {
          buffer.writeln('> $line');
        }
      }
    }
  }

  static int _compareHighlights(Highlight a, Highlight b) {
    final anchorCmp = a.startAnchor.compareTo(b.startAnchor);
    if (anchorCmp != 0) return anchorCmp;
    final endCmp = a.endAnchor.compareTo(b.endAnchor);
    if (endCmp != 0) return endCmp;
    final timeCmp = a.createdAt.compareTo(b.createdAt);
    if (timeCmp != 0) return timeCmp;
    return a.id.compareTo(b.id);
  }

  static String _resolveChapterHeading({
    required int chapterIndex,
    required Map<int, String> chapterTitles,
    required bool isFixedLayout,
  }) {
    final raw = chapterTitles[chapterIndex]?.trim();
    if (raw != null && raw.isNotEmpty) {
      return _escapeInlineHeading(raw);
    }
    final prefix = isFixedLayout ? 'Page' : 'Chapter';
    return '$prefix ${chapterIndex + 1}';
  }

  static String _escapeYamlScalar(String value) {
    final singleLine = value.replaceAll(RegExp(r'\r\n|\r|\n'), ' ');
    final escaped = singleLine.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
    return '"$escaped"';
  }

  static String _escapeInlineHeading(String value) {
    return value
        .replaceAll(RegExp(r'\r\n|\r|\n'), ' ')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .trim();
  }

  static String _normalizeLineEndings(String value) {
    return value.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  }

  static String _escapeProseMarkdown(String text) {
    return text
        .replaceAll(r'\', r'\\')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .replaceAll('*', r'\*')
        .replaceAll('_', r'\_')
        .replaceAll('`', r'\`')
        .replaceAll('[', r'\[')
        .replaceAll(']', r'\]');
  }

  static String _sanitizeNoteMarkdown(String note) {
    // Preserve user-authored Markdown and [[wikilinks]], only neutralizing raw HTML tags.
    return note.replaceAll('<', '&lt;').replaceAll('>', '&gt;');
  }
}
