import 'dart:io';
import 'dart:isolate';

import 'package:epubx/epubx.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../../core/utils/logger.dart';
import '../models/document_models.dart';
import 'document_extractor.dart';
import 'document_service.dart';
import 'epub_parser.dart';

/// In-memory cache holding parsed metadata, table of contents, and chapter AST nodes.
class CachedEpub {
  DocumentMetadata? metadata;
  List<TocEntry>? toc;
  final Map<int, List<DocumentNode>> chapterNodes = {};
  final Map<int, Map<String, int>> chapterAnchors = {};
  final Map<int, int> chapterByteSizes = {};
  final Map<int, int> chapterCharLengths = {};
}

class _InitialEpubData {
  const _InitialEpubData({
    required this.metadata,
    required this.toc,
    required this.chapterNodes,
    required this.chapterAnchors,
    required this.chapterByteSizes,
    required this.chapterCharLengths,
  });

  final DocumentMetadata metadata;
  final List<TocEntry> toc;
  final Map<int, List<DocumentNode>> chapterNodes;
  final Map<int, Map<String, int>> chapterAnchors;
  final Map<int, int> chapterByteSizes;
  final Map<int, int> chapterCharLengths;
}

class _BatchEpubData {
  const _BatchEpubData({
    required this.chapterNodes,
    required this.chapterAnchors,
    required this.chapterByteSizes,
  });

  final Map<int, List<DocumentNode>> chapterNodes;
  final Map<int, Map<String, int>> chapterAnchors;
  final Map<int, int> chapterByteSizes;
}

/// Simple Least-Recently-Used (LRU) cache.
class _LruCache<K, V> {
  _LruCache(this.maximumSize);

  final int maximumSize;
  final Map<K, V> _map = {};

  V? get(K key) {
    final value = _map.remove(key);
    if (value != null) {
      _map[key] = value;
    }
    return value;
  }

  void put(K key, V value) {
    _map.remove(key);
    if (_map.length >= maximumSize) {
      _map.remove(_map.keys.first);
    }
    _map[key] = value;
  }

  bool containsKey(K key) => _map.containsKey(key);

  void clear() => _map.clear();
}

/// Pure-Dart implementation of [DocumentService] for reflowable EPUB documents.
///
/// Features an in-memory LRU cache keyed by file path and delegates heavy file
/// I/O and ZIP/XML parsing to background isolates via [Isolate.run].
class EpubService implements DocumentService {
  const EpubService();

  static const EpubService instance = EpubService();

  static final _LruCache<String, CachedEpub> _bookCache =
      _LruCache<String, CachedEpub>(_defaultBookCacheSize);

  static int get _defaultBookCacheSize {
    try {
      if (Platform.isAndroid ||
          Platform.isIOS ||
          Platform.numberOfProcessors <= 4) {
        return 2;
      }
    } catch (_) {}
    return 5;
  }
  static final Map<String, Future<CachedEpub>> _openingFutures = {};
  static final Map<String, int> _pendingChapterIndexes = {};
  static final Map<String, Future<_BatchEpubData>> _inFlightChapterLoads = {};

  /// Clears the in-memory book and chapter cache as well as in-flight opening locks.
  static void clearCache() {
    _bookCache.clear();
    _openingFutures.clear();
    _pendingChapterIndexes.clear();
    _inFlightChapterLoads.clear();
  }

  /// Releases heavy parsed chapter AST nodes and anchor maps for [filePath]
  /// while retaining lightweight metadata, TOC, and byte sizes.
  void evictChapterNodesForDocument(String filePath) {
    final cached = _bookCache.get(filePath);
    if (cached != null) {
      cached.chapterNodes.clear();
      cached.chapterAnchors.clear();
    }
  }

  /// Synchronously returns pre-parsed chapter nodes if already in memory.
  List<DocumentNode>? getCachedChapterNodes(String filePath, int chapterIndex) {
    return _bookCache.get(filePath)?.chapterNodes[chapterIndex];
  }

  /// Synchronously returns the cached raw HTML byte size for [chapterIndex], if known.
  int? getChapterByteSize(String filePath, int chapterIndex) {
    return _bookCache.get(filePath)?.chapterByteSizes[chapterIndex];
  }

  /// Lazily resolves an HTML fragment `id` / `name` inside [chapterIndex] to its AST node index.
  Future<int?> resolveFragmentParagraphIndex(
    String filePath,
    int chapterIndex,
    String fragmentId,
  ) async {
    final cleanFrag = fragmentId.trim();
    if (cleanFrag.isEmpty) return null;

    var cached = _bookCache.get(filePath);
    if (cached == null || !cached.chapterNodes.containsKey(chapterIndex)) {
      await extractChapterNodes(filePath, chapterIndex);
      cached = _bookCache.get(filePath);
    }

    final anchors = cached?.chapterAnchors[chapterIndex];
    if (anchors == null || anchors.isEmpty) return null;
    if (anchors.containsKey(cleanFrag)) return anchors[cleanFrag];

    try {
      final decoded = Uri.decodeFull(cleanFrag);
      if (anchors.containsKey(decoded)) return anchors[decoded];
    } catch (_) {}
    return null;
  }

  /// Extracts the original cover image bytes (.jpg/.png/.webp) directly from the
  /// EPUB ZIP archive without decoding the image into raw pixels.
  Future<Uint8List?> extractEpubCoverBytes(String filePath) {
    return EpubParser.extractEpubCoverBytes(filePath);
  }

  /// Opens an EPUB with single-flight locking, parsing the OPF spine/TOC and only the initial chapter.
  Future<CachedEpub> openEpub(
    String filePath, {
    int initialChapterIndex = 0,
    bool includeCover = false,
  }) {
    _pendingChapterIndexes[filePath] ??= initialChapterIndex;
    if (initialChapterIndex != 0) {
      _pendingChapterIndexes[filePath] = initialChapterIndex;
    }

    final cached = _bookCache.get(filePath);
    if (cached != null &&
        cached.metadata != null &&
        (!includeCover || cached.metadata!.coverRgba != null) &&
        cached.toc != null &&
        cached.chapterNodes.containsKey(initialChapterIndex)) {
      return Future.value(cached);
    }

    final inFlight = _openingFutures[filePath];
    if (inFlight != null) {
      return inFlight;
    }

    final future = _doOpenEpub(
      filePath,
      initialChapterIndex: initialChapterIndex,
      includeCover: includeCover,
    );
    _openingFutures[filePath] = future;
    return future;
  }

  Future<CachedEpub> _doOpenEpub(
    String filePath, {
    int initialChapterIndex = 0,
    bool includeCover = false,
  }) async {
    final sw = Stopwatch()..start();
    try {
      await Future.microtask(() {});
      final targetChapter =
          _pendingChapterIndexes[filePath] ?? initialChapterIndex;
      final initialData = await Isolate.run(
        () => _openInitialEpubIsolate(filePath, targetChapter, includeCover),
      );

      final book = _bookCache.get(filePath) ?? CachedEpub();
      book.metadata = initialData.metadata;
      book.toc = initialData.toc;
      book.chapterNodes.addAll(initialData.chapterNodes);
      book.chapterAnchors.addAll(initialData.chapterAnchors);
      book.chapterByteSizes.addAll(initialData.chapterByteSizes);
      book.chapterCharLengths.addAll(initialData.chapterCharLengths);
      _bookCache.put(filePath, book);

      sw.stop();
      AppLogger.i(
        '>>> [EPUB OPEN] Loaded initial chapter in ${sw.elapsedMilliseconds}ms',
      );
      return book;
    } finally {
      _openingFutures.remove(filePath);
      _pendingChapterIndexes.remove(filePath);
    }
  }

  static Future<_InitialEpubData> _openInitialEpubIsolate(
    String filePath,
    int initialChapterIndex,
    bool includeCover,
  ) async {
    final file = File(filePath);
    if (!file.existsSync()) {
      throw StateError('EPUB file not found: $filePath');
    }
    final bytes = await file.readAsBytes();
    final bookRef = await EpubParser.openBook(bytes);

    final metadata = await EpubParser.extractMetadataFromRef(
      bookRef,
      includeCover: includeCover,
    );
    final toc = await EpubParser.extractTableOfContentsFromRef(bookRef);

    final spineEntries = await EpubParser.resolveSpineEntries(bookRef);
    final byteSizes = _extractSpineByteSizes(spineEntries);
    final charLengths = await _extractSpineCharLengths(
      spineEntries,
      byteSizes,
    );
    final initialIndices = <int>[initialChapterIndex];
    if (initialChapterIndex > 0) {
      final prevSize = byteSizes[initialChapterIndex - 1] ?? 0;
      if (prevSize <= 16384) {
        initialIndices.add(initialChapterIndex - 1);
      }
    }
    var budget = 32768;
    for (var offset = 1; offset <= 4; offset++) {
      final nextIdx = initialChapterIndex + offset;
      if (!byteSizes.containsKey(nextIdx)) break;
      final nextSize = byteSizes[nextIdx] ?? 0;
      if (nextSize <= 16384 && budget - nextSize >= 0) {
        initialIndices.add(nextIdx);
        budget -= nextSize;
      } else {
        break;
      }
    }

    final parsedBatch = await _extractChaptersBatchFromRef(
      bookRef,
      spineEntries,
      initialIndices,
    );

    return _InitialEpubData(
      metadata: metadata,
      toc: toc,
      chapterNodes: parsedBatch.chapterNodes,
      chapterAnchors: parsedBatch.chapterAnchors,
      chapterByteSizes: byteSizes,
      chapterCharLengths: charLengths,
    );
  }

  @override
  Future<DocumentMetadata> extractMetadata(
    String filePath, {
    bool includeCover = true,
  }) async {
    final cached = _bookCache.get(filePath);
    if (cached?.metadata != null &&
        (!includeCover ||
            cached!.metadata!.hasCover ||
            cached.metadata!.coverRgba != null)) {
      return cached!.metadata!;
    }

    final book = await openEpub(filePath, includeCover: includeCover);
    return book.metadata ??
        const DocumentMetadata(title: null, author: null, pageCount: 1);
  }

  @override
  Future<List<TocEntry>> extractTableOfContents(String filePath) async {
    final cached = _bookCache.get(filePath);
    if (cached?.toc != null) {
      return cached!.toc!;
    }

    final book = await openEpub(filePath);
    return book.toc ?? const <TocEntry>[];
  }

  @override
  Future<List<DocumentNode>> extractChapterNodes(
    String filePath,
    int chapterIndex,
  ) async {
    final cached = _bookCache.get(filePath);
    if (cached != null && cached.chapterNodes.containsKey(chapterIndex)) {
      return cached.chapterNodes[chapterIndex]!;
    }

    _pendingChapterIndexes[filePath] = chapterIndex;
    if (!_bookCache.containsKey(filePath) &&
        !_openingFutures.containsKey(filePath)) {
      final book = await openEpub(filePath, initialChapterIndex: chapterIndex);
      return book.chapterNodes[chapterIndex] ?? const <DocumentNode>[];
    }

    if (_openingFutures.containsKey(filePath)) {
      final book = await _openingFutures[filePath]!;
      if (book.chapterNodes.containsKey(chapterIndex)) {
        return book.chapterNodes[chapterIndex]!;
      }
    }

    final key = '$filePath:$chapterIndex';
    Future<_BatchEpubData>? inFlight = _inFlightChapterLoads[key];
    final registeredKeys = <String>[];

    if (inFlight == null) {
      final batchIndices = <int>[chapterIndex];
      final currentBook = _bookCache.get(filePath);
      final totalKnown = currentBook?.metadata?.pageCount ?? 0;
      for (final candidate in [
        chapterIndex - 1,
        chapterIndex + 1,
        chapterIndex + 2,
        chapterIndex + 3,
        chapterIndex + 4,
      ]) {
        if (candidate < 0) continue;
        if (totalKnown > 0 && candidate >= totalKnown) continue;
        if (currentBook != null &&
            currentBook.chapterNodes.containsKey(candidate)) {
          continue;
        }
        if (_inFlightChapterLoads.containsKey('$filePath:$candidate')) {
          continue;
        }
        batchIndices.add(candidate);
      }

      inFlight = Isolate.run(
        () => _parseChaptersIsolate(filePath, batchIndices),
      );
      for (final idx in batchIndices) {
        final k = '$filePath:$idx';
        _inFlightChapterLoads[k] = inFlight;
        registeredKeys.add(k);
      }
    }

    try {
      final batchData = await inFlight;
      final book = _bookCache.get(filePath) ?? CachedEpub();
      book.chapterNodes.addAll(batchData.chapterNodes);
      book.chapterAnchors.addAll(batchData.chapterAnchors);
      book.chapterByteSizes.addAll(batchData.chapterByteSizes);
      _bookCache.put(filePath, book);
      return book.chapterNodes[chapterIndex] ?? const <DocumentNode>[];
    } finally {
      for (final k in registeredKeys) {
        if (_inFlightChapterLoads[k] == inFlight) {
          _inFlightChapterLoads.remove(k);
        }
      }
    }
  }

  static Future<_BatchEpubData> _parseChaptersIsolate(
    String filePath,
    List<int> requestedIndices,
  ) async {
    final file = File(filePath);
    if (!file.existsSync()) {
      throw StateError('EPUB file not found: $filePath');
    }
    final bytes = await file.readAsBytes();
    final bookRef = await EpubParser.openBook(bytes);
    final spineEntries = await EpubParser.resolveSpineEntries(bookRef);
    final byteSizes = _extractSpineByteSizes(spineEntries);
    final parsedBatch = await _extractChaptersBatchFromRef(
      bookRef,
      spineEntries,
      requestedIndices,
    );
    return _BatchEpubData(
      chapterNodes: parsedBatch.chapterNodes,
      chapterAnchors: parsedBatch.chapterAnchors,
      chapterByteSizes: byteSizes,
    );
  }

  /// Returns ordered character-length weights (each `>= 1`) for every spine
  /// chapter in [filePath], falling back to raw XHTML byte sizes when needed.
  Future<List<int>> extractChapterWeights(String filePath) async {
    final cached = _bookCache.get(filePath);
    if (cached != null &&
        cached.metadata != null &&
        cached.chapterCharLengths.isNotEmpty) {
      return _buildOrderedWeights(cached);
    }

    final book = await openEpub(filePath, includeCover: false);
    if (book.chapterCharLengths.isNotEmpty || book.chapterByteSizes.isNotEmpty) {
      return _buildOrderedWeights(book);
    }
    return const <int>[];
  }

  static List<int> _buildOrderedWeights(CachedEpub book) {
    final count = book.metadata?.chapterCount ??
        book.metadata?.pageCount ??
        book.chapterCharLengths.length;
    if (count <= 0) return const <int>[];
    return List<int>.generate(count, (i) {
      final charLen = book.chapterCharLengths[i];
      if (charLen != null && charLen > 0) return charLen;
      final byteLen = book.chapterByteSizes[i];
      if (byteLen != null && byteLen > 0) return byteLen;
      return 1;
    }, growable: false);
  }

  static const int _maxSpineTextBudgetBytes = 8 * 1024 * 1024;
  static final RegExp _styleScriptRegex = RegExp(
    r'<(style|script)\b[^>]*>[\s\S]*?</\1>',
    caseSensitive: false,
  );
  static final RegExp _htmlTagRegex = RegExp(r'<[^>]*>');
  static final RegExp _whitespaceRegex = RegExp(r'\s+');

  static Future<Map<int, int>> _extractSpineCharLengths(
    List<EpubSpineEntry> spineEntries,
    Map<int, int> byteSizes,
  ) async {
    var totalBytes = 0;
    for (final entry in spineEntries) {
      totalBytes += byteSizes[entry.chapterIndex] ?? 0;
    }

    final useByteFallback = totalBytes > _maxSpineTextBudgetBytes;
    final lengths = <int, int>{};

    for (final entry in spineEntries) {
      final idx = entry.chapterIndex;
      if (useByteFallback) {
        final bytes = byteSizes[idx] ?? 0;
        lengths[idx] = bytes > 0 ? bytes : 1;
        continue;
      }

      try {
        final html = await entry.fileRef.readContentAsText();
        final text = html
            .replaceAll(_styleScriptRegex, ' ')
            .replaceAll(_htmlTagRegex, ' ')
            .replaceAll(_whitespaceRegex, ' ')
            .trim();
        lengths[idx] = text.isNotEmpty ? text.length : 1;
      } catch (_) {
        final bytes = byteSizes[idx] ?? 0;
        lengths[idx] = bytes > 0 ? bytes : 1;
      }
    }

    return lengths;
  }

  static Map<int, int> _extractSpineByteSizes(
    List<EpubSpineEntry> spineEntries,
  ) {
    final sizes = <int, int>{};
    for (final entry in spineEntries) {
      try {
        final fileEntry = entry.fileRef.getContentFileEntry();
        sizes[entry.chapterIndex] = fileEntry.size;
      } catch (_) {}
    }
    return sizes;
  }

  static Future<
    ({
      Map<int, List<DocumentNode>> chapterNodes,
      Map<int, Map<String, int>> chapterAnchors,
    })
  >
  _extractChaptersBatchFromRef(
    EpubBookRef bookRef,
    List<EpubSpineEntry> spineEntries,
    List<int> requestedIndices,
  ) async {
    final maxCount = spineEntries.length;
    final imageRefs = bookRef.Content?.Images;
    final cssRefs = bookRef.Content?.Css;
    final chapterNodes = <int, List<DocumentNode>>{};
    final chapterAnchors = <int, Map<String, int>>{};

    for (final requestedIndex in requestedIndices) {
      if (requestedIndex < 0 || (maxCount > 0 && requestedIndex >= maxCount)) {
        if (requestedIndex == requestedIndices.first) {
          chapterNodes[requestedIndex] = const <DocumentNode>[];
          chapterAnchors[requestedIndex] = const <String, int>{};
        }
        continue;
      }

      String? html;
      try {
        html = await spineEntries[requestedIndex].fileRef.readContentAsText();
      } catch (_) {}

      if (html == null || html.trim().isEmpty) {
        chapterNodes[requestedIndex] = const <DocumentNode>[];
        chapterAnchors[requestedIndex] = const <String, int>{};
      } else {
        final parsed = await _parseChapterContent(
          html,
          imageRefs,
          cssRefs: cssRefs,
        );
        chapterNodes[requestedIndex] = parsed.nodes;
        chapterAnchors[requestedIndex] = parsed.anchorNodeIndices;
      }
    }

    return (chapterNodes: chapterNodes, chapterAnchors: chapterAnchors);
  }

  static dynamic _resolveContentRef(Map<String, dynamic> refs, String rawPath) {
    final clean = rawPath.split('?').first.split('#').first.trim();
    final decoded = Uri.decodeFull(clean);
    final base = p.basename(decoded);
    final lowerBase = base.toLowerCase();
    final lowerClean = clean.toLowerCase();
    final lowerDecoded = decoded.toLowerCase();

    final direct = refs[rawPath] ?? refs[clean] ?? refs[decoded];
    if (direct != null) return direct;

    for (final entry in refs.entries) {
      final key = entry.key;
      final lowerKey = key.toLowerCase();
      if (lowerKey == lowerClean ||
          lowerKey == lowerDecoded ||
          lowerKey.endsWith('/$lowerClean') ||
          lowerKey.endsWith('/$lowerDecoded') ||
          p.basename(key).toLowerCase() == lowerBase) {
        return entry.value;
      }
    }
    return null;
  }

  static Future<
    ({List<DocumentNode> nodes, Map<String, int> anchorNodeIndices})
  >
  _parseChapterContent(
    String html,
    Map<String, dynamic>? imageRefs, {
    Map<String, dynamic>? cssRefs,
  }) async {
    // Lazy-decompress ONLY images directly referenced inside this single chapter's HTML
    final imageBytesMap = <String, List<int>>{};
    if (imageRefs != null && imageRefs.isNotEmpty) {
      final imageRegex = RegExp(
        r'''(?:src|href|xlink:href)\s*=\s*["']([^"']+\.(?:png|jpe?g|gif|webp|svg|bmp)(?:\?[^"']*)?)["']''',
        caseSensitive: false,
      );

      final matches = imageRegex.allMatches(html);
      if (matches.isNotEmpty) {
        final referencedSrcs = <String>{};
        for (final m in matches) {
          final src = m.group(1);
          if (src != null && src.trim().isNotEmpty) {
            referencedSrcs.add(src.trim());
          }
        }

        for (final src in referencedSrcs) {
          final clean = src.split('?').first.split('#').first.trim();
          final decoded = Uri.decodeFull(clean);
          final base = p.basename(decoded);
          final lowerBase = base.toLowerCase();
          final matchedRef = _resolveContentRef(imageRefs, src);

          if (matchedRef != null) {
            try {
              final bytes = await matchedRef.readContentAsBytes();
              imageBytesMap[src] = bytes;
              imageBytesMap[clean] = bytes;
              imageBytesMap[decoded] = bytes;
              imageBytesMap[base] = bytes;
              imageBytesMap[lowerBase] = bytes;
            } catch (_) {}
          }
        }
      }
    }

    // Read stylesheets referenced by <link href="...css"> for drop-cap CSS detection
    final cssTexts = <String>[];
    if (cssRefs != null && cssRefs.isNotEmpty) {
      final cssRegex = RegExp(
        r'''<link\b[^>]*href\s*=\s*["']([^"']+\.css(?:\?[^"']*)?)["'][^>]*>''',
        caseSensitive: false,
      );
      final seenRefs = <dynamic>{};
      for (final m in cssRegex.allMatches(html)) {
        final href = m.group(1)?.trim();
        if (href == null || href.isEmpty) continue;
        final matchedRef = _resolveContentRef(cssRefs, href);
        if (matchedRef != null && seenRefs.add(matchedRef)) {
          try {
            final cssText = await matchedRef.readContentAsText();
            if (cssText is String && cssText.isNotEmpty) {
              cssTexts.add(cssText);
            }
          } catch (_) {}
        }
      }
    }

    return EpubParser.parseChapterHtmlWithAnchors(
      html,
      null,
      imageBytes: imageBytesMap,
      cssTexts: cssTexts,
    );
  }

  @override
  Future<PageContent> extractPageText(String filePath, int pageIndex) async {
    final nodes = await extractChapterNodes(filePath, pageIndex);
    final buffer = StringBuffer();
    for (final node in nodes) {
      if (node is ParagraphNode) {
        if (buffer.isNotEmpty) buffer.write('\n\n');
        buffer.write(node.plainText);
      } else if (node is HeadingNode) {
        if (buffer.isNotEmpty) buffer.write('\n\n');
        buffer.write(node.plainText);
      }
    }

    return PageContent(
      pageIndex: pageIndex,
      plainText: buffer.toString(),
      words: const [],
    );
  }
}
