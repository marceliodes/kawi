import 'dart:collection';
import 'dart:io';
import 'dart:ui';

import 'document_extractor.dart';

/// A single PDF word with its reading-order index and normalized (`0.0..1.0`)
/// bounding box relative to the PDF page dimensions.
class NormalizedPdfWord {
  const NormalizedPdfWord({
    required this.word,
    required this.index,
    required this.nx0,
    required this.ny0,
    required this.nx1,
    required this.ny1,
  });

  final String word;
  final int index;
  final double nx0;
  final double ny0;
  final double nx1;
  final double ny1;

  Rect get normalizedRect => Rect.fromLTRB(nx0, ny0, nx1, ny1);

  Offset get center => Offset((nx0 + nx1) * 0.5, (ny0 + ny1) * 0.5);
}

/// Cached per-page word layout extracted lazily off the main UI isolate.
class PdfPageWordLayout {
  const PdfPageWordLayout({
    required this.pageWidth,
    required this.pageHeight,
    required this.words,
    required this.normalizedWords,
  });

  final double pageWidth;
  final double pageHeight;
  final List<WordBounds> words;
  final List<NormalizedPdfWord> normalizedWords;

  static const PdfPageWordLayout empty = PdfPageWordLayout(
    pageWidth: 612.0,
    pageHeight: 792.0,
    words: const [],
    normalizedWords: const [],
  );
}

typedef PdfWordCacheKey = ({String filePath, int pageIndex});

/// Bounded LRU cache for lazily-extracted per-page PDF word bounding boxes.
class PdfPageWordCache {
  PdfPageWordCache({int? maxEntries})
    : maxEntries = maxEntries ?? _defaultMaxEntries;

  static final PdfPageWordCache instance = PdfPageWordCache();

  static bool get _isLowMemoryTarget {
    try {
      return Platform.isAndroid ||
          Platform.isIOS ||
          Platform.numberOfProcessors <= 2;
    } catch (_) {
      return false;
    }
  }

  static int get _defaultMaxEntries => _isLowMemoryTarget ? 16 : 48;

  final int maxEntries;
  final LinkedHashMap<PdfWordCacheKey, PdfPageWordLayout> _entries =
      LinkedHashMap<PdfWordCacheKey, PdfPageWordLayout>();

  int get length => _entries.length;

  PdfPageWordLayout? get(String filePath, int pageIndex) {
    final key = (filePath: filePath, pageIndex: pageIndex);
    final existing = _entries.remove(key);
    if (existing != null) {
      _entries[key] = existing;
    }
    return existing;
  }

  void put(String filePath, int pageIndex, PdfPageWordLayout layout) {
    if (maxEntries <= 0) return;
    final key = (filePath: filePath, pageIndex: pageIndex);
    _entries.remove(key);
    while (_entries.length >= maxEntries) {
      _entries.remove(_entries.keys.first);
    }
    _entries[key] = layout;
  }

  void evictForDocument(String filePath) {
    final toRemove = _entries.keys
        .where((k) => k.filePath == filePath)
        .toList(growable: false);
    for (final key in toRemove) {
      _entries.remove(key);
    }
  }

  void clear() {
    _entries.clear();
  }
}
