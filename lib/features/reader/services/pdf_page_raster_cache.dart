import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

typedef PdfRasterCacheKey = ({
  String filePath,
  int pageIndex,
  int widthBucketPx,
});

/// Bounded LRU memory cache for rasterized fixed-layout page bitmaps.
class PdfPageRasterCache {
  PdfPageRasterCache({int? maxBytes, this.maxEntries = 16})
    : maxBytes = maxBytes ?? _defaultMaxBytes;

  static final PdfPageRasterCache instance = PdfPageRasterCache();

  static int get _defaultMaxBytes {
    try {
      if (Platform.isAndroid || Platform.isIOS) {
        return 48 * 1024 * 1024; // 48 MB on mobile
      }
    } catch (_) {}
    return 96 * 1024 * 1024; // 96 MB on desktop
  }

  final int maxBytes;
  final int maxEntries;

  final LinkedHashMap<PdfRasterCacheKey, Uint8List> _entries =
      LinkedHashMap<PdfRasterCacheKey, Uint8List>();
  int _currentBytes = 0;

  int get currentBytes => _currentBytes;
  int get length => _entries.length;

  /// Quantizes a target pixel width into 100px buckets clamped to `400..2400`
  /// to avoid cache thrashing during minor window resizes.
  static int quantizeWidth(int targetWidthPx) {
    final clamped = targetWidthPx.clamp(400, 2400);
    return ((clamped + 99) ~/ 100) * 100;
  }

  Uint8List? get(String filePath, int pageIndex, int widthBucketPx) {
    final key = (
      filePath: filePath,
      pageIndex: pageIndex,
      widthBucketPx: widthBucketPx,
    );
    final existing = _entries.remove(key);
    if (existing != null) {
      _entries[key] = existing;
    }
    return existing;
  }

  void put(
    String filePath,
    int pageIndex,
    int widthBucketPx,
    Uint8List bytes,
  ) {
    if (bytes.isEmpty || bytes.lengthInBytes > maxBytes) {
      return;
    }

    final key = (
      filePath: filePath,
      pageIndex: pageIndex,
      widthBucketPx: widthBucketPx,
    );

    final previous = _entries.remove(key);
    if (previous != null) {
      _currentBytes -= previous.lengthInBytes;
    }

    while (_entries.isNotEmpty &&
        (_currentBytes + bytes.lengthInBytes > maxBytes ||
            _entries.length >= maxEntries)) {
      final oldestKey = _entries.keys.first;
      final removed = _entries.remove(oldestKey);
      if (removed != null) {
        _currentBytes -= removed.lengthInBytes;
      }
    }

    _entries[key] = bytes;
    _currentBytes += bytes.lengthInBytes;
  }

  void evictForDocument(String filePath) {
    final toRemove = _entries.keys
        .where((k) => k.filePath == filePath)
        .toList(growable: false);
    for (final key in toRemove) {
      final removed = _entries.remove(key);
      if (removed != null) {
        _currentBytes -= removed.lengthInBytes;
      }
    }
  }

  void clear() {
    _entries.clear();
    _currentBytes = 0;
  }
}
