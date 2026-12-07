import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../models/document_models.dart';
import 'document_extractor.dart';
import 'plain_text_document_service.dart';

/// Pure-Dart Markdown parser producing semantic [DocumentNode]s, nested TOC
/// entries from `#` / `##` / `###` headings, and word-based page estimates.
class MarkdownParser {
  const MarkdownParser._();

  static final RegExp _atxHeadingRegex = RegExp(
    r'^\s{0,3}(#{1,6})(?:\s+(.*?))?(?:\s+#+\s*)?$',
  );
  static final RegExp _setextHeadingRegex = RegExp(r'^\s{0,3}(=+|-+)\s*$');
  static final RegExp _hrRegex = RegExp(r'^\s{0,3}(?:([-*_])\s*){3,}$');
  static final RegExp _fenceStartRegex = RegExp(r'^\s{0,3}(`{3,}|~{3,})(.*)$');
  static final RegExp _blockquoteRegex = RegExp(r'^\s{0,3}>\s?(.*)$');
  static final RegExp _unorderedListRegex = RegExp(r'^(\s*)([-*+])\s+(.*)$');
  static final RegExp _orderedListRegex = RegExp(r'^(\s*)(\d+[.)])\s+(.*)$');

  static ParsedReflowableDocument parseBytes(
    Uint8List bytes, {
    required String filePath,
  }) {
    final decoded = PlainTextParser.decodeTextBytes(bytes);
    final body = _stripYamlFrontmatter(decoded);
    final nodes = _parseBlocks(body);

    final stem = p.basenameWithoutExtension(filePath).trim();
    final fallbackTitle = stem.isNotEmpty ? stem : 'Untitled';

    String? firstH1Title;
    var h1Count = 0;
    var h2Count = 0;
    for (final node in nodes) {
      if (node is HeadingNode) {
        if (node.level == 1) {
          h1Count++;
          firstH1Title ??= node.plainText.trim();
        } else if (node.level == 2) {
          h2Count++;
        }
      }
    }

    final title = (firstH1Title != null && firstH1Title.isNotEmpty)
        ? firstH1Title
        : fallbackTitle;

    final chapters = _splitIntoChapters(
      nodes,
      splitOnH1: h1Count > 1,
      splitOnH2: h1Count <= 1 && h2Count > 1,
    );

    final chapterAnchors = <Map<String, int>>[
      for (var i = 0; i < chapters.length; i++) <String, int>{},
    ];
    final toc = _buildTocAndAnchors(
      chapters: chapters,
      chapterAnchors: chapterAnchors,
      fallbackTitle: title,
    );

    final plainTexts = <String>[];
    final chapterByteSizes = <int>[];
    for (final ch in chapters) {
      var chSize = 0;
      for (final node in ch) {
        final t = switch (node) {
          ParagraphNode() => node.plainText,
          HeadingNode() => node.plainText,
          ImageNode() => '',
        };
        if (t.isNotEmpty) {
          plainTexts.add(t);
          chSize += t.length;
        }
      }
      chapterByteSizes.add(chSize);
    }

    final pageCount = DocumentFormat.estimatePageCountFromParagraphs(
      plainTexts,
    );

    return ParsedReflowableDocument(
      metadata: DocumentMetadata(
        title: title,
        author: null,
        pageCount: pageCount,
        chapterCount: chapters.length,
      ),
      toc: toc,
      chapters: chapters,
      chapterAnchors: chapterAnchors,
      chapterByteSizes: chapterByteSizes,
    );
  }

  static String _stripYamlFrontmatter(String input) {
    final lines = input.split('\n');
    if (lines.isEmpty || lines.first.trim() != '---') return input;
    for (var i = 1; i < lines.length && i < 64; i++) {
      final trimmed = lines[i].trim();
      if (trimmed == '---' || trimmed == '...') {
        return lines.sublist(i + 1).join('\n');
      }
    }
    return input;
  }

  static List<DocumentNode> _parseBlocks(String input) {
    final lines = input.split('\n');
    final nodes = <DocumentNode>[];
    var i = 0;

    while (i < lines.length) {
      final line = lines[i];
      if (line.trim().isEmpty) {
        i++;
        continue;
      }

      // 1. Fenced code block
      final fenceMatch = _fenceStartRegex.firstMatch(line);
      if (fenceMatch != null) {
        final fence = fenceMatch.group(1)!;
        final fenceChar = fence[0];
        final fenceLen = fence.length;
        final codeLines = <String>[];
        i++;
        while (i < lines.length) {
          final currentTrimmed = lines[i].trim();
          if (currentTrimmed.length >= fenceLen &&
              currentTrimmed.split('').every((ch) => ch == fenceChar)) {
            i++;
            break;
          }
          codeLines.add(lines[i]);
          i++;
        }
        final codeText = codeLines.join('\n').trimRight();
        if (codeText.isNotEmpty) {
          nodes.add(
            ParagraphNode(
              [TextSegment(codeText, isCode: true)],
              isCodeBlock: true,
            ),
          );
        }
        continue;
      }

      // 2. ATX Heading
      final atxMatch = _atxHeadingRegex.firstMatch(line);
      if (atxMatch != null) {
        final level = atxMatch.group(1)!.length;
        final rawText = (atxMatch.group(2) ?? '').trim();
        if (rawText.isNotEmpty) {
          nodes.add(HeadingNode(level, parseInline(rawText)));
        }
        i++;
        continue;
      }

      // 3. Horizontal rule
      if (_hrRegex.hasMatch(line)) {
        i++;
        continue;
      }

      // 4. Blockquote
      if (_blockquoteRegex.hasMatch(line)) {
        final quoteLines = <String>[];
        while (i < lines.length) {
          final qMatch = _blockquoteRegex.firstMatch(lines[i]);
          if (qMatch == null) break;
          final content = qMatch.group(1)!.trim();
          if (content.isNotEmpty) {
            quoteLines.add(content);
          } else if (quoteLines.isNotEmpty) {
            nodes.add(
              ParagraphNode(
                parseInline(quoteLines.join(' ')),
                isBlockquote: true,
              ),
            );
            quoteLines.clear();
          }
          i++;
        }
        if (quoteLines.isNotEmpty) {
          nodes.add(
            ParagraphNode(
              parseInline(quoteLines.join(' ')),
              isBlockquote: true,
            ),
          );
        }
        continue;
      }

      // 5. Unordered or Ordered List
      final ulMatch = _unorderedListRegex.firstMatch(line);
      final olMatch = ulMatch == null ? _orderedListRegex.firstMatch(line) : null;
      if (ulMatch != null || olMatch != null) {
        final indent = (ulMatch?.group(1) ?? olMatch!.group(1)!).length;
        final bullet = ulMatch != null
            ? (indent >= 2 ? '  ◦ ' : '• ')
            : '${indent >= 2 ? '  ' : ''}${olMatch!.group(2)!} ';
        final itemLines = <String>[
          (ulMatch?.group(3) ?? olMatch!.group(3)!).trim(),
        ];
        i++;
        while (i < lines.length) {
          final next = lines[i];
          if (next.trim().isEmpty ||
              _atxHeadingRegex.hasMatch(next) ||
              _fenceStartRegex.hasMatch(next) ||
              _blockquoteRegex.hasMatch(next) ||
              _unorderedListRegex.hasMatch(next) ||
              _orderedListRegex.hasMatch(next) ||
              _hrRegex.hasMatch(next)) {
            break;
          }
          itemLines.add(next.trim());
          i++;
        }
        final itemSegments = parseInline(itemLines.join(' '));
        if (itemSegments.isNotEmpty) {
          nodes.add(
            ParagraphNode(_mergeSegments([TextSegment(bullet), ...itemSegments])),
          );
        }
        continue;
      }

      // 6. Setext heading (next line is === or ---)
      if (i + 1 < lines.length && _setextHeadingRegex.hasMatch(lines[i + 1])) {
        final underline = _setextHeadingRegex.firstMatch(lines[i + 1])!.group(1)!;
        final level = underline.startsWith('=') ? 1 : 2;
        final headingText = line.trim();
        if (headingText.isNotEmpty) {
          nodes.add(HeadingNode(level, parseInline(headingText)));
        }
        i += 2;
        continue;
      }

      // 7. Standard paragraph
      final paraLines = <String>[line.trim()];
      i++;
      while (i < lines.length) {
        final next = lines[i];
        if (next.trim().isEmpty ||
            _atxHeadingRegex.hasMatch(next) ||
            _fenceStartRegex.hasMatch(next) ||
            _blockquoteRegex.hasMatch(next) ||
            _unorderedListRegex.hasMatch(next) ||
            _orderedListRegex.hasMatch(next) ||
            _hrRegex.hasMatch(next)) {
          break;
        }
        if (i + 1 < lines.length && _setextHeadingRegex.hasMatch(lines[i + 1])) {
          break;
        }
        paraLines.add(next.trim());
        i++;
      }

      final paraText = paraLines.join(' ').replaceAll(RegExp(r'\s{2,}'), ' ').trim();
      if (paraText.isNotEmpty) {
        final segs = parseInline(paraText);
        if (segs.isNotEmpty) {
          nodes.add(ParagraphNode(segs));
        }
      }
    }

    return nodes;
  }

  /// Parses inline Markdown spans (`**bold**`, `*italic*`, `` `code` ``,
  /// `[label](url)`, `![alt](url)`, `~~strike~~`, and escaped punctuation).
  static List<TextSegment> parseInline(
    String input, {
    bool bold = false,
    bool italic = false,
    String? href,
  }) {
    if (input.isEmpty) return const [];

    final segments = <TextSegment>[];
    final buffer = StringBuffer();
    var i = 0;

    void flushBuffer() {
      if (buffer.isNotEmpty) {
        segments.add(
          TextSegment(
            buffer.toString(),
            isBold: bold,
            isItalic: italic,
            href: href,
          ),
        );
        buffer.clear();
      }
    }

    while (i < input.length) {
      final ch = input[i];

      // Escaped ASCII punctuation
      if (ch == r'\' && i + 1 < input.length) {
        final next = input[i + 1];
        if (r'\`*_{}[]()#+-.!~'.contains(next)) {
          buffer.write(next);
          i += 2;
          continue;
        }
      }

      // Inline code span
      if (ch == '`') {
        final closeIdx = input.indexOf('`', i + 1);
        if (closeIdx > i + 1) {
          flushBuffer();
          final codeText = input.substring(i + 1, closeIdx);
          segments.add(
            TextSegment(
              codeText,
              isBold: bold,
              isItalic: italic,
              isCode: true,
              href: href,
            ),
          );
          i = closeIdx + 1;
          continue;
        }
      }

      // Image: ![alt](url)
      if (ch == '!' && i + 1 < input.length && input[i + 1] == '[') {
        final altEnd = input.indexOf(']', i + 2);
        if (altEnd != -1 &&
            altEnd + 1 < input.length &&
            input[altEnd + 1] == '(') {
          final urlEnd = input.indexOf(')', altEnd + 2);
          if (urlEnd != -1) {
            final alt = input.substring(i + 2, altEnd).trim();
            if (alt.isNotEmpty) {
              flushBuffer();
              segments.add(
                TextSegment(
                  alt,
                  isBold: bold,
                  isItalic: true,
                  href: href,
                ),
              );
            }
            i = urlEnd + 1;
            continue;
          }
        }
      }

      // Link: [label](url)
      if (ch == '[') {
        final labelEnd = input.indexOf(']', i + 1);
        if (labelEnd != -1 &&
            labelEnd + 1 < input.length &&
            input[labelEnd + 1] == '(') {
          final urlEnd = input.indexOf(')', labelEnd + 2);
          if (urlEnd != -1) {
            flushBuffer();
            final label = input.substring(i + 1, labelEnd);
            final linkUrl = input.substring(labelEnd + 2, urlEnd).trim();
            segments.addAll(
              parseInline(
                label,
                bold: bold,
                italic: italic,
                href: linkUrl.isNotEmpty ? linkUrl : href,
              ),
            );
            i = urlEnd + 1;
            continue;
          }
        }
      }

      // Bold+Italic: *** or ___
      if ((input.startsWith('***', i) || input.startsWith('___', i)) &&
          i + 3 < input.length) {
        final marker = input.substring(i, i + 3);
        final closeIdx = input.indexOf(marker, i + 3);
        if (closeIdx > i + 3) {
          flushBuffer();
          segments.addAll(
            parseInline(
              input.substring(i + 3, closeIdx),
              bold: true,
              italic: true,
              href: href,
            ),
          );
          i = closeIdx + 3;
          continue;
        }
      }

      // Bold: ** or __
      if ((input.startsWith('**', i) || input.startsWith('__', i)) &&
          i + 2 < input.length) {
        final marker = input.substring(i, i + 2);
        final closeIdx = input.indexOf(marker, i + 2);
        if (closeIdx > i + 2) {
          flushBuffer();
          segments.addAll(
            parseInline(
              input.substring(i + 2, closeIdx),
              bold: true,
              italic: italic,
              href: href,
            ),
          );
          i = closeIdx + 2;
          continue;
        }
      }

      // Strikethrough: ~~text~~
      if (input.startsWith('~~', i) && i + 2 < input.length) {
        final closeIdx = input.indexOf('~~', i + 2);
        if (closeIdx > i + 2) {
          flushBuffer();
          segments.addAll(
            parseInline(
              input.substring(i + 2, closeIdx),
              bold: bold,
              italic: italic,
              href: href,
            ),
          );
          i = closeIdx + 2;
          continue;
        }
      }

      // Italic: *text* or word-bounded _text_
      if (ch == '*' || ch == '_') {
        final canOpenUnderscore =
            ch == '*' || i == 0 || !_isWordChar(input.codeUnitAt(i - 1));
        if (canOpenUnderscore &&
            i + 1 < input.length &&
            input[i + 1] != ' ') {
          var searchFrom = i + 1;
          var closeIdx = -1;
          while (searchFrom < input.length) {
            final candidate = input.indexOf(ch, searchFrom);
            if (candidate == -1) break;
            final notEmpty = candidate > i + 1;
            final notTrailingSpace = input[candidate - 1] != ' ';
            final validUnderscoreClose =
                ch == '*' ||
                candidate + 1 >= input.length ||
                !_isWordChar(input.codeUnitAt(candidate + 1));
            if (notEmpty && notTrailingSpace && validUnderscoreClose) {
              closeIdx = candidate;
              break;
            }
            searchFrom = candidate + 1;
          }
          if (closeIdx != -1) {
            flushBuffer();
            segments.addAll(
              parseInline(
                input.substring(i + 1, closeIdx),
                bold: bold,
                italic: true,
                href: href,
              ),
            );
            i = closeIdx + 1;
            continue;
          }
        }
      }

      buffer.write(ch);
      i++;
    }

    flushBuffer();
    return _mergeSegments(segments);
  }

  static bool _isWordChar(int codeUnit) =>
      (codeUnit >= 0x30 && codeUnit <= 0x39) ||
      (codeUnit >= 0x41 && codeUnit <= 0x5A) ||
      (codeUnit >= 0x61 && codeUnit <= 0x7A);

  static List<TextSegment> _mergeSegments(List<TextSegment> raw) {
    if (raw.isEmpty) return const [];
    final merged = <TextSegment>[];
    for (final seg in raw) {
      if (seg.text.isEmpty) continue;
      if (merged.isNotEmpty) {
        final prev = merged.last;
        if (prev.isBold == seg.isBold &&
            prev.isItalic == seg.isItalic &&
            prev.isDropCap == seg.isDropCap &&
            prev.isCode == seg.isCode &&
            prev.href == seg.href) {
          merged[merged.length - 1] = TextSegment(
            '${prev.text}${seg.text}',
            isBold: prev.isBold,
            isItalic: prev.isItalic,
            isDropCap: prev.isDropCap,
            isCode: prev.isCode,
            href: prev.href,
          );
          continue;
        }
      }
      merged.add(seg);
    }
    return merged;
  }

  static List<List<DocumentNode>> _splitIntoChapters(
    List<DocumentNode> nodes, {
    required bool splitOnH1,
    required bool splitOnH2,
  }) {
    if (nodes.isEmpty) return const [<DocumentNode>[]];
    if (!splitOnH1 && !splitOnH2) return [nodes];

    final splitLevel = splitOnH1 ? 1 : 2;
    final chapters = <List<DocumentNode>>[];
    var current = <DocumentNode>[];

    for (final node in nodes) {
      if (node is HeadingNode &&
          node.level == splitLevel &&
          current.isNotEmpty) {
        final onlyIntroHeading =
            splitOnH2 &&
            current.length == 1 &&
            current.first is HeadingNode &&
            (current.first as HeadingNode).level == 1;
        if (!onlyIntroHeading) {
          chapters.add(current);
          current = <DocumentNode>[];
        }
      }
      current.add(node);
    }

    if (current.isNotEmpty) {
      chapters.add(current);
    }
    return chapters.isEmpty ? [nodes] : chapters;
  }

  static List<TocEntry> _buildTocAndAnchors({
    required List<List<DocumentNode>> chapters,
    required List<Map<String, int>> chapterAnchors,
    required String fallbackTitle,
  }) {
    final flatHeadings =
        <({int level, String title, int chapterIndex, String uri})>[];

    for (var chIdx = 0; chIdx < chapters.length; chIdx++) {
      final nodes = chapters[chIdx];
      for (var nodeIdx = 0; nodeIdx < nodes.length; nodeIdx++) {
        final node = nodes[nodeIdx];
        if (node is HeadingNode && node.level <= 3) {
          final title = node.plainText.trim();
          if (title.isEmpty) continue;
          final frag = 'h_${chIdx}_$nodeIdx';
          chapterAnchors[chIdx][frag] = nodeIdx;
          flatHeadings.add((
            level: node.level,
            title: title,
            chapterIndex: chIdx,
            uri: '#$frag',
          ));
        }
      }
    }

    if (flatHeadings.isEmpty) {
      return [TocEntry(title: fallbackTitle, pageIndex: 0)];
    }

    final root = <({int level, TocEntryBuilder builder})>[];
    final stack = <({int level, TocEntryBuilder builder})>[];

    for (final h in flatHeadings) {
      final node = (
        level: h.level,
        builder: TocEntryBuilder(
          title: h.title,
          pageIndex: h.chapterIndex,
          uri: h.uri,
        ),
      );

      while (stack.isNotEmpty && stack.last.level >= h.level) {
        stack.removeLast();
      }
      if (stack.isEmpty) {
        root.add(node);
      } else {
        stack.last.builder.children.add(node.builder);
      }
      stack.add(node);
    }

    return [for (final item in root) item.builder.build()];
  }
}

/// Mutable helper for assembling nested [TocEntry] trees.
class TocEntryBuilder {
  TocEntryBuilder({required this.title, required this.pageIndex, this.uri});

  final String title;
  final int pageIndex;
  final String? uri;
  final List<TocEntryBuilder> children = [];

  TocEntry build() => TocEntry(
    title: title,
    pageIndex: pageIndex,
    uri: uri,
    children: [for (final c in children) c.build()],
  );
}

/// Pure-Dart [DocumentService] for `.md` Markdown documents.
class MarkdownDocumentService extends CachedReflowableDocumentService {
  const MarkdownDocumentService();

  static const MarkdownDocumentService instance = MarkdownDocumentService();

  static final Map<String, ParsedReflowableDocument> _cache = {};
  static final Map<String, Future<ParsedReflowableDocument>> _inFlightLoads =
      {};

  static void clearCache() {
    _cache.clear();
    _inFlightLoads.clear();
  }

  @override
  Map<String, ParsedReflowableDocument> get cache => _cache;

  @override
  Map<String, Future<ParsedReflowableDocument>> get inFlightLoads =>
      _inFlightLoads;

  @override
  String get formatLabel => 'MD';

  @override
  ParsedReflowableDocument parseBytes(
    Uint8List bytes, {
    required String filePath,
  }) => MarkdownParser.parseBytes(bytes, filePath: filePath);
}
