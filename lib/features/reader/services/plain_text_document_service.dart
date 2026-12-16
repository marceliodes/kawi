import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../models/document_models.dart';
import 'document_extractor.dart';
import 'document_service.dart';

/// Shared parsed payload returned by native reflowable parsers (`.txt`, `.md`, `.fb2`).
class ParsedReflowableDocument {
  const ParsedReflowableDocument({
    required this.metadata,
    required this.toc,
    required this.chapters,
    required this.chapterAnchors,
    required this.chapterByteSizes,
    this.coverBytes,
  });

  final DocumentMetadata metadata;
  final List<TocEntry> toc;
  final List<List<DocumentNode>> chapters;
  final List<Map<String, int>> chapterAnchors;
  final List<int> chapterByteSizes;
  final Uint8List? coverBytes;
}

/// Shared LRU-cached [DocumentService] base for pure-Dart reflowable formats
/// whose entire parsed chapter/TOC structure is produced in a background isolate.
abstract class CachedReflowableDocumentService implements DocumentService {
  const CachedReflowableDocumentService();

  static const int _maxCachedBooks = 3;

  Map<String, ParsedReflowableDocument> get cache;
  Map<String, Future<ParsedReflowableDocument>> get inFlightLoads;

  ParsedReflowableDocument parseBytes(
    Uint8List bytes, {
    required String filePath,
  });

  String get formatLabel;

  ParsedReflowableDocument? _getCached(String filePath) {
    final hit = cache.remove(filePath);
    if (hit != null) {
      cache[filePath] = hit;
    }
    return hit;
  }

  void _putCached(String filePath, ParsedReflowableDocument doc) {
    cache.remove(filePath);
    if (cache.length >= _maxCachedBooks) {
      cache.remove(cache.keys.first);
    }
    cache[filePath] = doc;
  }

  /// Removes the parsed document payload for [filePath] from memory.
  void evictDocument(String filePath) {
    cache.remove(filePath);
  }

  List<DocumentNode>? getCachedChapterNodes(String filePath, int chapterIndex) {
    final doc = _getCached(filePath);
    if (doc == null || chapterIndex < 0 || chapterIndex >= doc.chapters.length) {
      return null;
    }
    return doc.chapters[chapterIndex];
  }

  int? getCachedChapterByteSize(String filePath, int chapterIndex) {
    final doc = _getCached(filePath);
    if (doc == null ||
        chapterIndex < 0 ||
        chapterIndex >= doc.chapterByteSizes.length) {
      return null;
    }
    return doc.chapterByteSizes[chapterIndex];
  }

  Future<int?> resolveFragmentParagraphIndex(
    String filePath,
    int chapterIndex,
    String fragmentId,
  ) async {
    final cleanFrag = fragmentId.trim();
    if (cleanFrag.isEmpty) return null;
    final doc = await loadDocument(filePath);
    if (chapterIndex < 0 || chapterIndex >= doc.chapterAnchors.length) {
      return null;
    }
    final anchors = doc.chapterAnchors[chapterIndex];
    if (anchors.containsKey(cleanFrag)) {
      return anchors[cleanFrag];
    }
    try {
      final decoded = Uri.decodeFull(cleanFrag);
      return anchors[decoded];
    } catch (_) {
      return null;
    }
  }

  Future<Uint8List?> extractCoverBytes(String filePath) async {
    final doc = await loadDocument(filePath);
    return doc.coverBytes;
  }

  Future<ParsedReflowableDocument> loadDocument(String filePath) async {
    final cached = _getCached(filePath);
    if (cached != null) return cached;

    final pending = inFlightLoads[filePath];
    if (pending != null) return pending;

    final parser = parseBytes;
    final label = formatLabel;
    final future = Isolate.run(() {
      final file = File(filePath);
      if (!file.existsSync()) {
        throw DocumentImportException('$label file not found: $filePath');
      }
      final bytes = file.readAsBytesSync();
      return parser(bytes, filePath: filePath);
    });

    inFlightLoads[filePath] = future;
    try {
      final parsed = await future;
      _putCached(filePath, parsed);
      return parsed;
    } finally {
      if (identical(inFlightLoads[filePath], future)) {
        inFlightLoads.remove(filePath);
      }
    }
  }

  @override
  Future<DocumentMetadata> extractMetadata(
    String filePath, {
    bool includeCover = true,
  }) async {
    final doc = await loadDocument(filePath);
    return doc.metadata;
  }

  @override
  Future<List<TocEntry>> extractTableOfContents(String filePath) async {
    final doc = await loadDocument(filePath);
    return doc.toc;
  }

  @override
  Future<List<DocumentNode>> extractChapterNodes(
    String filePath,
    int chapterIndex,
  ) async {
    final doc = await loadDocument(filePath);
    if (chapterIndex < 0 || chapterIndex >= doc.chapters.length) {
      return const [];
    }
    return doc.chapters[chapterIndex];
  }

  @override
  Future<PageContent> extractPageText(String filePath, int pageIndex) async {
    final nodes = await extractChapterNodes(filePath, pageIndex);
    final buffer = StringBuffer();
    for (final node in nodes) {
      final text = switch (node) {
        ParagraphNode() => node.plainText,
        HeadingNode() => node.plainText,
        ImageNode() => '',
      };
      if (text.trim().isEmpty) continue;
      if (buffer.isNotEmpty) buffer.write('\n\n');
      buffer.write(text);
    }
    return PageContent(
      pageIndex: pageIndex,
      plainText: buffer.toString(),
      words: const [],
    );
  }
}

/// Pure-Dart parser for `.txt` plain text books and documents.
class PlainTextParser {
  const PlainTextParser._();

  static const int _targetWordsPerSection = 3000;
  static const int _maxSingleParagraphChars = 4000;
  static const int _splitParagraphTargetChars = 1500;

  /// Decodes raw bytes as UTF-8 (stripping an optional BOM), falling back safely
  /// to Latin-1 for legacy single-byte encoded text files.
  static String decodeTextBytes(Uint8List bytes) {
    if (bytes.isEmpty) return '';

    var payload = bytes;
    if (payload.length >= 3 &&
        payload[0] == 0xEF &&
        payload[1] == 0xBB &&
        payload[2] == 0xBF) {
      payload = Uint8List.sublistView(payload, 3);
    }

    String decoded;
    try {
      decoded = utf8.decode(payload, allowMalformed: false);
    } on FormatException {
      try {
        decoded = latin1.decode(payload, allowInvalid: true);
      } catch (_) {
        decoded = utf8.decode(payload, allowMalformed: true);
      }
    }

    if (decoded.startsWith('\uFEFF')) {
      decoded = decoded.substring(1);
    }
    return decoded.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  }

  static ParsedReflowableDocument parseBytes(
    Uint8List bytes, {
    required String filePath,
  }) {
    final text = decodeTextBytes(bytes);
    final stem = p.basenameWithoutExtension(filePath).trim();
    final isSha256Stem = RegExp(r'^[0-9a-f]{64}$').hasMatch(stem);
    final title = (stem.isNotEmpty && !isSha256Stem) ? stem : null;
    final tocTitle = title ?? 'Section 1';

    final paragraphs = _extractParagraphs(text);
    final chapters = _chunkParagraphsIntoChapters(paragraphs);
    final toc = chapters.length <= 1
        ? [TocEntry(title: tocTitle, pageIndex: 0)]
        : [
            for (var i = 0; i < chapters.length; i++)
              TocEntry(title: 'Section ${i + 1}', pageIndex: i),
          ];

    final chapterByteSizes = [
      for (final ch in chapters)
        ch.fold<int>(
          0,
          (sum, node) =>
              sum + (node is ParagraphNode ? node.plainText.length : 0),
        ),
    ];
    final pageCount = DocumentFormat.estimatePageCountFromPlainText(text);

    return ParsedReflowableDocument(
      metadata: DocumentMetadata(
        title: title,
        author: null,
        pageCount: pageCount,
        chapterCount: chapters.length,
      ),
      toc: toc,
      chapters: chapters,
      chapterAnchors: List.generate(chapters.length, (_) => const {}),
      chapterByteSizes: chapterByteSizes,
    );
  }

  static List<ParagraphNode> _extractParagraphs(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return const [];

    final rawBlocks = trimmed.split(RegExp(r'\n\s*\n+'));
    final nodes = <ParagraphNode>[];

    for (final block in rawBlocks) {
      final normalized = block
          .replaceAll(RegExp(r'[ \t]*\n[ \t]*'), ' ')
          .replaceAll(RegExp(r'[ \t]{2,}'), ' ')
          .trim();
      if (normalized.isEmpty) continue;

      if (normalized.length <= _maxSingleParagraphChars) {
        nodes.add(ParagraphNode([TextSegment(normalized)]));
      } else {
        for (final piece in _splitLargeParagraph(normalized)) {
          nodes.add(ParagraphNode([TextSegment(piece)]));
        }
      }
    }

    return nodes;
  }

  static List<String> _splitLargeParagraph(String text) {
    final pieces = <String>[];
    var start = 0;

    while (start < text.length) {
      final remaining = text.length - start;
      if (remaining <= _splitParagraphTargetChars) {
        final tail = text.substring(start).trim();
        if (tail.isNotEmpty) pieces.add(tail);
        break;
      }

      var cut = start + _splitParagraphTargetChars;
      final sentenceSearchStart = (start + (_splitParagraphTargetChars ~/ 2))
          .clamp(start, text.length);
      var sentenceCut = -1;
      for (var i = cut; i >= sentenceSearchStart; i--) {
        if (i < text.length &&
            (text[i - 1] == '.' || text[i - 1] == '!' || text[i - 1] == '?') &&
            text[i] == ' ') {
          sentenceCut = i;
          break;
        }
      }

      if (sentenceCut > start) {
        cut = sentenceCut;
      } else {
        final spaceIdx = text.lastIndexOf(' ', cut);
        if (spaceIdx > start + 200) {
          cut = spaceIdx;
        }
      }

      final slice = text.substring(start, cut).trim();
      if (slice.isNotEmpty) pieces.add(slice);
      start = cut;
      while (start < text.length && text[start] == ' ') {
        start++;
      }
    }

    return pieces;
  }

  static List<List<DocumentNode>> _chunkParagraphsIntoChapters(
    List<ParagraphNode> paragraphs,
  ) {
    if (paragraphs.isEmpty) {
      return const [<DocumentNode>[]];
    }

    final chapters = <List<DocumentNode>>[];
    var current = <DocumentNode>[];
    var currentWords = 0;

    for (final node in paragraphs) {
      final words = _countWords(node.plainText);
      if (current.isNotEmpty &&
          currentWords + words > _targetWordsPerSection) {
        chapters.add(current);
        current = <DocumentNode>[];
        currentWords = 0;
      }
      current.add(node);
      currentWords += words;
    }

    if (current.isNotEmpty) {
      chapters.add(current);
    }
    return chapters;
  }

  static int _countWords(String text) {
    var count = 0;
    var inWord = false;
    for (final unit in text.codeUnits) {
      final isWs = unit <= 0x20 || unit == 0xA0;
      if (isWs) {
        inWord = false;
      } else if (!inWord) {
        count++;
        inWord = true;
      }
    }
    return count;
  }
}

/// Pure-Dart [DocumentService] for `.txt` plain text files.
class PlainTextDocumentService extends CachedReflowableDocumentService {
  const PlainTextDocumentService();

  static const PlainTextDocumentService instance = PlainTextDocumentService();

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
  String get formatLabel => 'TXT';

  @override
  ParsedReflowableDocument parseBytes(
    Uint8List bytes, {
    required String filePath,
  }) => PlainTextParser.parseBytes(bytes, filePath: filePath);
}
