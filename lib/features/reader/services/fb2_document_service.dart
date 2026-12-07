import 'dart:convert';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:xml/xml.dart' as xml;

import '../models/document_models.dart';
import 'document_extractor.dart';
import 'epub_xml_sanitizer.dart';
import 'plain_text_document_service.dart';

/// Pure-Dart parser for FictionBook 2 (`.fb2`) XML documents.
class Fb2Parser {
  const Fb2Parser._();

  static ParsedReflowableDocument parseBytes(
    Uint8List bytes, {
    required String filePath,
  }) {
    final rawText = PlainTextParser.decodeTextBytes(bytes);
    if (rawText.trim().isEmpty) {
      throw const DocumentImportException(
        'This FB2 file is empty and cannot be imported.',
      );
    }

    final xml.XmlDocument doc;
    try {
      doc = EpubXmlSanitizer.parseXmlResilient(rawText);
    } catch (_) {
      throw const DocumentImportException(
        'This FB2 file is corrupted or unreadable.',
      );
    }

    final fictionBook = _findFirstByLocalName(doc, 'fictionbook');
    final bodies = _findAllByLocalName(fictionBook ?? doc, 'body');
    if (fictionBook == null && bodies.isEmpty) {
      throw const DocumentImportException(
        'This FB2 file is corrupted or unreadable.',
      );
    }

    final binaries = _extractBinaries(fictionBook ?? doc);
    final metadataInfo = _extractTitleInfo(
      fictionBook ?? doc,
      binaries: binaries,
      fallbackFilePath: filePath,
    );

    final chapters = <List<DocumentNode>>[];
    final chapterAnchors = <Map<String, int>>[];
    final toc = <TocEntry>[];

    for (final body in bodies) {
      _parseBody(
        body: body,
        binaries: binaries,
        chapters: chapters,
        chapterAnchors: chapterAnchors,
        toc: toc,
      );
    }

    if (chapters.isEmpty || chapters.every((ch) => ch.isEmpty)) {
      throw const DocumentImportException(
        'This FB2 file contains no readable content.',
      );
    }

    if (toc.isEmpty) {
      toc.add(TocEntry(title: metadataInfo.title, pageIndex: 0));
    }

    final plainTexts = <String>[];
    final chapterByteSizes = <int>[];
    for (final ch in chapters) {
      var size = 0;
      for (final node in ch) {
        final t = switch (node) {
          ParagraphNode() => node.plainText,
          HeadingNode() => node.plainText,
          ImageNode() => '',
        };
        if (t.isNotEmpty) {
          plainTexts.add(t);
          size += t.length;
        }
      }
      chapterByteSizes.add(size);
    }

    final pageCount = DocumentFormat.estimatePageCountFromParagraphs(
      plainTexts,
    );

    return ParsedReflowableDocument(
      metadata: DocumentMetadata(
        title: metadataInfo.title,
        author: metadataInfo.author,
        pageCount: pageCount,
        chapterCount: chapters.length,
      ),
      toc: toc,
      chapters: chapters,
      chapterAnchors: chapterAnchors,
      chapterByteSizes: chapterByteSizes,
      coverBytes: metadataInfo.coverBytes,
    );
  }

  static Map<String, ({Uint8List bytes, String contentType})>
  _extractBinaries(xml.XmlNode root) {
    final map = <String, ({Uint8List bytes, String contentType})>{};
    for (final bin in _findAllByLocalName(root, 'binary')) {
      final id = bin.getAttribute('id')?.trim();
      if (id == null || id.isEmpty) continue;
      final contentType =
          bin.getAttribute('content-type')?.trim().toLowerCase() ?? '';
      final rawB64 = bin.innerText.replaceAll(RegExp(r'\s+'), '');
      if (rawB64.isEmpty) continue;
      try {
        final decoded = base64.decode(rawB64);
        if (decoded.isNotEmpty) {
          map[id] = (bytes: decoded, contentType: contentType);
        }
      } catch (_) {}
    }
    return map;
  }

  static ({String title, String? author, Uint8List? coverBytes})
  _extractTitleInfo(
    xml.XmlNode root, {
    required Map<String, ({Uint8List bytes, String contentType})> binaries,
    required String fallbackFilePath,
  }) {
    final titleInfo = _findFirstByLocalName(root, 'title-info');
    final stem = p.basenameWithoutExtension(fallbackFilePath).trim();
    final fallbackTitle = stem.isNotEmpty ? stem : 'Untitled';

    String title = fallbackTitle;
    String? author;
    Uint8List? coverBytes;

    if (titleInfo != null) {
      final bookTitleEl = _findFirstByLocalName(titleInfo, 'book-title');
      final rawTitle = _normalizeText(bookTitleEl?.innerText ?? '');
      if (rawTitle.isNotEmpty) {
        title = rawTitle;
      }

      final authors = <String>[];
      for (final authorEl in _childElementsByLocalName(titleInfo, 'author')) {
        final first = _normalizeText(
          _findFirstByLocalName(authorEl, 'first-name')?.innerText ?? '',
        );
        final middle = _normalizeText(
          _findFirstByLocalName(authorEl, 'middle-name')?.innerText ?? '',
        );
        final last = _normalizeText(
          _findFirstByLocalName(authorEl, 'last-name')?.innerText ?? '',
        );
        final nickname = _normalizeText(
          _findFirstByLocalName(authorEl, 'nickname')?.innerText ?? '',
        );
        final full = [first, middle, last]
            .where((part) => part.isNotEmpty)
            .join(' ');
        if (full.isNotEmpty) {
          authors.add(full);
        } else if (nickname.isNotEmpty) {
          authors.add(nickname);
        }
      }
      if (authors.isNotEmpty) {
        author = authors.join(', ');
      }

      final coverPage = _findFirstByLocalName(titleInfo, 'coverpage');
      if (coverPage != null) {
        for (final img in _findAllByLocalName(coverPage, 'image')) {
          final href = _extractImageHref(img);
          final bytes = _resolveBinary(binaries, href);
          if (bytes != null) {
            coverBytes = bytes;
            break;
          }
        }
      }
    }

    if (coverBytes == null) {
      for (final entry in binaries.entries) {
        if (entry.key.toLowerCase().contains('cover') &&
            entry.value.contentType.startsWith('image/')) {
          coverBytes = entry.value.bytes;
          break;
        }
      }
    }

    return (title: title, author: author, coverBytes: coverBytes);
  }

  static void _parseBody({
    required xml.XmlElement body,
    required Map<String, ({Uint8List bytes, String contentType})> binaries,
    required List<List<DocumentNode>> chapters,
    required List<Map<String, int>> chapterAnchors,
    required List<TocEntry> toc,
  }) {
    final topSections = _childElementsByLocalName(body, 'section');
    final bodyName = body.getAttribute('name')?.trim().toLowerCase() ?? '';

    if (topSections.isEmpty) {
      final nodes = <DocumentNode>[];
      final anchors = <String, int>{};
      final tocBuilder = _extractBodyPreambleOrDirectNodes(
        body,
        nodes: nodes,
        binaries: binaries,
      );
      if (nodes.isNotEmpty) {
        final chIdx = chapters.length;
        chapters.add(nodes);
        chapterAnchors.add(anchors);
        if (tocBuilder != null) {
          toc.add(tocBuilder.buildWithChapter(chIdx));
        } else if (bodyName.isNotEmpty) {
          toc.add(TocEntry(title: _capitalize(bodyName), pageIndex: chIdx));
        }
      }
      return;
    }

    // Extract any body-level <title>/<epigraph>/<image> before the first section
    final preambleNodes = <DocumentNode>[];
    String? bodyTitle;
    for (final child in body.children.whereType<xml.XmlElement>()) {
      final name = child.name.local.toLowerCase();
      if (name == 'section') break;
      if (name == 'title') {
        final t = _extractTitleText(child);
        if (t.isNotEmpty) bodyTitle ??= t;
      }
      _emitElementNodes(
        child,
        nodes: preambleNodes,
        binaries: binaries,
        headingLevel: 1,
      );
    }

    // If a single wrapper <section> holds 2+ subsections and no direct prose,
    // promote subsections to top-level chapters for clean TOC & pagination.
    var effectiveSections = topSections;
    if (topSections.length == 1) {
      final wrapper = topSections.first;
      final subSections = _childElementsByLocalName(wrapper, 'section');
      final hasDirectProse = wrapper.children
          .whereType<xml.XmlElement>()
          .any((e) => e.name.local.toLowerCase() == 'p');
      if (subSections.length >= 2 && !hasDirectProse) {
        for (final child in wrapper.children.whereType<xml.XmlElement>()) {
          final name = child.name.local.toLowerCase();
          if (name == 'section') break;
          if (name == 'title') {
            final t = _extractTitleText(child);
            if (t.isNotEmpty) bodyTitle ??= t;
          }
          _emitElementNodes(
            child,
            nodes: preambleNodes,
            binaries: binaries,
            headingLevel: 1,
          );
        }
        effectiveSections = subSections;
      }
    }

    for (var i = 0; i < effectiveSections.length; i++) {
      final section = effectiveSections[i];
      final nodes = <DocumentNode>[];
      if (i == 0 && preambleNodes.isNotEmpty) {
        nodes.addAll(preambleNodes);
      }
      final anchors = <String, int>{};
      final chIdx = chapters.length;
      final tocEntry = _parseSection(
        section: section,
        depth: 1,
        chapterIndex: chIdx,
        nodes: nodes,
        anchors: anchors,
        binaries: binaries,
      );

      if (nodes.isNotEmpty) {
        chapters.add(nodes);
        chapterAnchors.add(anchors);
        if (tocEntry != null) {
          toc.add(tocEntry);
        } else if (i == 0 && bodyTitle != null && bodyTitle.isNotEmpty) {
          toc.add(TocEntry(title: bodyTitle, pageIndex: chIdx));
        }
      }
    }
  }

  static _Fb2TocStub? _extractBodyPreambleOrDirectNodes(
    xml.XmlElement body, {
    required List<DocumentNode> nodes,
    required Map<String, ({Uint8List bytes, String contentType})> binaries,
  }) {
    String? title;
    for (final child in body.children.whereType<xml.XmlElement>()) {
      if (child.name.local.toLowerCase() == 'title' && title == null) {
        final t = _extractTitleText(child);
        if (t.isNotEmpty) title = t;
      }
      _emitElementNodes(
        child,
        nodes: nodes,
        binaries: binaries,
        headingLevel: 1,
      );
    }
    return title != null ? _Fb2TocStub(title) : null;
  }

  static TocEntry? _parseSection({
    required xml.XmlElement section,
    required int depth,
    required int chapterIndex,
    required List<DocumentNode> nodes,
    required Map<String, int> anchors,
    required Map<String, ({Uint8List bytes, String contentType})> binaries,
  }) {
    String? sectionTitle;
    String? sectionUri;
    final childTocEntries = <TocEntry>[];

    for (final child in section.children.whereType<xml.XmlElement>()) {
      final name = child.name.local.toLowerCase();
      if (name == 'section') {
        final childToc = _parseSection(
          section: child,
          depth: (depth + 1).clamp(1, 6),
          chapterIndex: chapterIndex,
          nodes: nodes,
          anchors: anchors,
          binaries: binaries,
        );
        if (childToc != null) {
          childTocEntries.add(childToc);
        }
      } else if (name == 'title') {
        final titleStartIndex = nodes.length;
        final extractedTitle = _extractTitleText(child);
        _emitElementNodes(
          child,
          nodes: nodes,
          binaries: binaries,
          headingLevel: depth.clamp(1, 6),
        );
        if (sectionTitle == null && extractedTitle.isNotEmpty) {
          sectionTitle = extractedTitle;
          if (depth > 1 && titleStartIndex < nodes.length) {
            final frag = 'fb2_${chapterIndex}_$titleStartIndex';
            anchors[frag] = titleStartIndex;
            sectionUri = '#$frag';
          }
        }
      } else {
        _emitElementNodes(
          child,
          nodes: nodes,
          binaries: binaries,
          headingLevel: (depth + 1).clamp(1, 6),
        );
      }
    }

    if (sectionTitle == null || sectionTitle.isEmpty) {
      return childTocEntries.isNotEmpty
          ? TocEntry(
              title: 'Section ${chapterIndex + 1}',
              pageIndex: chapterIndex,
              children: childTocEntries,
            )
          : null;
    }

    return TocEntry(
      title: sectionTitle,
      pageIndex: chapterIndex,
      uri: sectionUri,
      children: childTocEntries,
    );
  }

  static void _emitElementNodes(
    xml.XmlElement element, {
    required List<DocumentNode> nodes,
    required Map<String, ({Uint8List bytes, String contentType})> binaries,
    required int headingLevel,
    bool isBlockquote = false,
  }) {
    final name = element.name.local.toLowerCase();
    switch (name) {
      case 'title':
        final titleText = _extractTitleText(element);
        if (titleText.isNotEmpty) {
          nodes.add(
            HeadingNode(headingLevel, [TextSegment(titleText, isBold: true)]),
          );
        }
        return;

      case 'subtitle':
        final segs = _extractInlineSegments(element);
        if (segs.isNotEmpty) {
          nodes.add(HeadingNode((headingLevel + 1).clamp(1, 6), segs));
        }
        return;

      case 'p':
        final segs = _extractInlineSegments(element);
        if (segs.isNotEmpty) {
          nodes.add(ParagraphNode(segs, isBlockquote: isBlockquote));
        }
        return;

      case 'empty-line':
        return;

      case 'image':
        final href = _extractImageHref(element);
        final bytes = _resolveBinary(binaries, href);
        if (bytes != null) {
          final alt = element.getAttribute('alt')?.trim() ?? '';
          nodes.add(ImageNode(bytes, alt));
        }
        return;

      case 'epigraph':
      case 'cite':
        for (final child in element.children.whereType<xml.XmlElement>()) {
          final childName = child.name.local.toLowerCase();
          if (childName == 'text-author') {
            final segs = _extractInlineSegments(child, italic: true);
            if (segs.isNotEmpty) {
              nodes.add(ParagraphNode(segs, isBlockquote: true));
            }
          } else {
            _emitElementNodes(
              child,
              nodes: nodes,
              binaries: binaries,
              headingLevel: headingLevel,
              isBlockquote: true,
            );
          }
        }
        return;

      case 'poem':
        for (final child in element.children.whereType<xml.XmlElement>()) {
          final childName = child.name.local.toLowerCase();
          if (childName == 'stanza') {
            final verseLines = <String>[];
            for (final v in _childElementsByLocalName(child, 'v')) {
              final line = _normalizeText(v.innerText);
              if (line.isNotEmpty) verseLines.add(line);
            }
            if (verseLines.isNotEmpty) {
              nodes.add(
                ParagraphNode(
                  [TextSegment(verseLines.join('\n'), isItalic: true)],
                  isBlockquote: true,
                ),
              );
            }
          } else if (childName == 'text-author' || childName == 'date') {
            final segs = _extractInlineSegments(child, italic: true);
            if (segs.isNotEmpty) {
              nodes.add(ParagraphNode(segs, isBlockquote: true));
            }
          } else {
            _emitElementNodes(
              child,
              nodes: nodes,
              binaries: binaries,
              headingLevel: headingLevel,
              isBlockquote: true,
            );
          }
        }
        return;

      case 'annotation':
        for (final child in element.children.whereType<xml.XmlElement>()) {
          _emitElementNodes(
            child,
            nodes: nodes,
            binaries: binaries,
            headingLevel: headingLevel,
            isBlockquote: isBlockquote,
          );
        }
        return;

      default:
        final segs = _extractInlineSegments(element);
        if (segs.isNotEmpty) {
          nodes.add(ParagraphNode(segs, isBlockquote: isBlockquote));
        }
    }
  }

  static String _extractTitleText(xml.XmlElement titleEl) {
    final parts = <String>[];
    for (final pEl in _childElementsByLocalName(titleEl, 'p')) {
      final t = _normalizeText(pEl.innerText);
      if (t.isNotEmpty) parts.add(t);
    }
    if (parts.isNotEmpty) {
      return parts.join(' — ');
    }
    return _normalizeText(titleEl.innerText);
  }

  static List<TextSegment> _extractInlineSegments(
    xml.XmlElement element, {
    bool bold = false,
    bool italic = false,
    bool code = false,
    String? href,
  }) {
    final raw = <TextSegment>[];

    void walk(
      xml.XmlNode node, {
      required bool curBold,
      required bool curItalic,
      required bool curCode,
      String? curHref,
    }) {
      if (node is xml.XmlText) {
        final normalized = node.value.replaceAll(RegExp(r'\s+'), ' ');
        if (normalized.isNotEmpty) {
          raw.add(
            TextSegment(
              normalized,
              isBold: curBold,
              isItalic: curItalic,
              isCode: curCode,
              href: curHref,
            ),
          );
        }
        return;
      }

      if (node is xml.XmlElement) {
        final name = node.name.local.toLowerCase();
        final nextBold = curBold || name == 'strong';
        final nextItalic = curItalic || name == 'emphasis';
        final nextCode = curCode || name == 'code';
        var nextHref = curHref;
        if (name == 'a') {
          nextHref = _extractImageHref(node) ?? curHref;
        }
        for (final child in node.children) {
          walk(
            child,
            curBold: nextBold,
            curItalic: nextItalic,
            curCode: nextCode,
            curHref: nextHref,
          );
        }
      }
    }

    for (final child in element.children) {
      walk(
        child,
        curBold: bold,
        curItalic: italic,
        curCode: code,
        curHref: href,
      );
    }

    if (raw.isEmpty) return const [];

    // Trim leading/trailing whitespace across the whole paragraph cleanly
    final merged = <TextSegment>[];
    for (final seg in raw) {
      if (merged.isNotEmpty) {
        final prev = merged.last;
        if (prev.isBold == seg.isBold &&
            prev.isItalic == seg.isItalic &&
            prev.isCode == seg.isCode &&
            prev.href == seg.href) {
          merged[merged.length - 1] = TextSegment(
            '${prev.text}${seg.text}',
            isBold: prev.isBold,
            isItalic: prev.isItalic,
            isCode: prev.isCode,
            href: prev.href,
          );
          continue;
        }
      }
      merged.add(seg);
    }

    while (merged.isNotEmpty && merged.first.text.trim().isEmpty) {
      merged.removeAt(0);
    }
    while (merged.isNotEmpty && merged.last.text.trim().isEmpty) {
      merged.removeLast();
    }
    if (merged.isEmpty) return const [];

    final first = merged.first;
    merged[0] = TextSegment(
      first.text.trimLeft(),
      isBold: first.isBold,
      isItalic: first.isItalic,
      isCode: first.isCode,
      href: first.href,
    );
    final last = merged.last;
    merged[merged.length - 1] = TextSegment(
      last.text.trimRight(),
      isBold: last.isBold,
      isItalic: last.isItalic,
      isCode: last.isCode,
      href: last.href,
    );

    return merged.where((s) => s.text.isNotEmpty).toList(growable: false);
  }

  static String? _extractImageHref(xml.XmlElement el) {
    for (final attr in el.attributes) {
      final local = attr.name.local.toLowerCase();
      if (local == 'href') {
        final val = attr.value.trim();
        if (val.isNotEmpty) return val;
      }
    }
    return null;
  }

  static Uint8List? _resolveBinary(
    Map<String, ({Uint8List bytes, String contentType})> binaries,
    String? href,
  ) {
    if (href == null || href.isEmpty) return null;
    final cleanId = href.startsWith('#') ? href.substring(1).trim() : href.trim();
    if (cleanId.isEmpty) return null;
    return binaries[cleanId]?.bytes;
  }

  static String _normalizeText(String text) =>
      text.replaceAll(RegExp(r'\s+'), ' ').trim();

  static String _capitalize(String s) =>
      s.isEmpty ? s : '${s[0].toUpperCase()}${s.substring(1)}';

  static xml.XmlElement? _findFirstByLocalName(
    xml.XmlNode root,
    String localName,
  ) {
    final target = localName.toLowerCase();
    for (final node in root.descendants.whereType<xml.XmlElement>()) {
      if (node.name.local.toLowerCase() == target) return node;
    }
    return null;
  }

  static List<xml.XmlElement> _findAllByLocalName(
    xml.XmlNode root,
    String localName,
  ) {
    final target = localName.toLowerCase();
    return [
      for (final node in root.descendants.whereType<xml.XmlElement>())
        if (node.name.local.toLowerCase() == target) node,
    ];
  }

  static List<xml.XmlElement> _childElementsByLocalName(
    xml.XmlElement parent,
    String localName,
  ) {
    final target = localName.toLowerCase();
    return [
      for (final node in parent.children.whereType<xml.XmlElement>())
        if (node.name.local.toLowerCase() == target) node,
    ];
  }
}

class _Fb2TocStub {
  const _Fb2TocStub(this.title);
  final String title;

  TocEntry buildWithChapter(int chapterIndex) =>
      TocEntry(title: title, pageIndex: chapterIndex);
}

/// Pure-Dart [DocumentService] for FictionBook 2 (`.fb2`) files.
class Fb2DocumentService extends CachedReflowableDocumentService {
  const Fb2DocumentService();

  static const Fb2DocumentService instance = Fb2DocumentService();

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
  String get formatLabel => 'FB2';

  @override
  ParsedReflowableDocument parseBytes(
    Uint8List bytes, {
    required String filePath,
  }) => Fb2Parser.parseBytes(bytes, filePath: filePath);
}
