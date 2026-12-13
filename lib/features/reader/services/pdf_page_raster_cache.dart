import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/painting.dart';

typedef PdfRasterCacheKey = ({
  String filePath,
  int pageIndex,
  int widthBucketPx,
});

/// Bounded LRU memory cache for rasterized fixed-layout page bitmaps.
class PdfPageRasterCache {
  PdfPageRasterCache({int? maxBytes, int? maxEntries})
    : maxBytes = maxBytes ?? _defaultMaxBytes,
      maxEntries = maxEntries ?? _defaultMaxEntries;

  static final PdfPageRasterCache instance = PdfPageRasterCache();

  static bool get _isLowMemoryTarget {
    try {
      return Platform.isAndroid ||
          Platform.isIOS ||
          Platform.numberOfProcessors <= 2;
    } catch (_) {
      return false;
    }
  }

  static int get _defaultMaxBytes =>
      _isLowMemoryTarget ? 24 * 1024 * 1024 : 96 * 1024 * 1024;

  static int get _defaultMaxEntries => _isLowMemoryTarget ? 8 : 16;

  final int maxBytes;
  final int maxEntries;

  final LinkedHashMap<PdfRasterCacheKey, Uint8List> _entries =
      LinkedHashMap<PdfRasterCacheKey, Uint8List>();
  int _currentBytes = 0;

  int get currentBytes => _currentBytes;
  int get length => _entries.length;

  static void _evictFromFlutterImageCache(Uint8List bytes) {
    try {
      PaintingBinding.instance.imageCache.evict(MemoryImage(bytes));
    } catch (_) {
      // Safe no-op in pure Dart unit tests without initialized Flutter bindings.
    }
  }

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
      if (!identical(previous, bytes)) {
        _evictFromFlutterImageCache(previous);
      }
    }

    while (_entries.isNotEmpty &&
        (_currentBytes + bytes.lengthInBytes > maxBytes ||
            _entries.length >= maxEntries)) {
      final oldestKey = _entries.keys.first;
      final removed = _entries.remove(oldestKey);
      if (removed != null) {
        _currentBytes -= removed.lengthInBytes;
        _evictFromFlutterImageCache(removed);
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
        _evictFromFlutterImageCache(removed);
      }
    }
  }

  void clear() {
    for (final bytes in _entries.values) {
      _evictFromFlutterImageCache(bytes);
    }
    _entries.clear();
    _currentBytes = 0;
  }
}
