import 'dart:typed_data';

import '../../../core/utils/logger.dart';
import '../../../core/utils/rolling_file_logger.dart';
import '../models/document_models.dart';
import 'document_service.dart';
import 'epub_service.dart';
import 'fb2_document_service.dart';
import 'markdown_document_service.dart';
import 'mupdf_document_service.dart';
import 'plain_text_document_service.dart';

class DocumentMetadata {
  const DocumentMetadata({
    required this.title,
    required this.author,
    required this.pageCount,
    this.chapterCount,
    this.coverRgba,
    this.coverWidth,
    this.coverHeight,
  });

  final String? title;
  final String? author;
  final int pageCount;
  final int? chapterCount;
  final Uint8List? coverRgba;
  final int? coverWidth;
  final int? coverHeight;

  bool get hasCover =>
      coverRgba != null && (coverWidth ?? 0) > 0 && (coverHeight ?? 0) > 0;
}

class TocEntry {
  const TocEntry({
    required this.title,
    required this.pageIndex,
    this.uri,
    this.children = const [],
  });

  final String title;
  final int pageIndex;
  final String? uri;
  final List<TocEntry> children;

  /// Returns the fragment identifier after `#` from [uri], if present.
  String? get fragment {
    final raw = uri;
    if (raw == null) return null;
    final hashIdx = raw.indexOf('#');
    if (hashIdx == -1 || hashIdx + 1 >= raw.length) return null;
    final frag = raw.substring(hashIdx + 1).trim();
    return frag.isEmpty ? null : frag;
  }
}

class WordBounds {
  const WordBounds({
    required this.word,
    required this.x0,
    required this.y0,
    required this.x1,
    required this.y1,
  });

  final String word;
  final double x0;
  final double y0;
  final double x1;
  final double y1;
}

class PdfLink {
  const PdfLink({
    required this.x0,
    required this.y0,
    required this.x1,
    required this.y1,
    required this.isExternal,
    this.targetPageIndex,
    this.uri,
  });

  final double x0;
  final double y0;
  final double x1;
  final double y1;
  final bool isExternal;
  final int? targetPageIndex;
  final String? uri;

  bool get hasAction =>
      (isExternal && uri != null && uri!.trim().isNotEmpty) ||
      (!isExternal && targetPageIndex != null && targetPageIndex! >= 0);
}

class PageContent {
  const PageContent({
    required this.pageIndex,
    required this.plainText,
    required this.words,
    this.imageBytes,
    this.pageWidth,
    this.pageHeight,
    this.links = const [],
  });

  final int pageIndex;
  final String plainText;
  final List<WordBounds> words;
  final Uint8List? imageBytes;
  final double? pageWidth;
  final double? pageHeight;
  final List<PdfLink> links;
}

/// Headless document extraction gateway that delegates to the appropriate
/// [DocumentService] based on file format (`.epub` -> [EpubService],
/// `.fb2` -> [Fb2DocumentService], `.md` -> [MarkdownDocumentService],
/// `.txt` -> [PlainTextDocumentService], fixed-layout -> [MuPdfDocumentService]).
abstract final class DocumentExtractor {
  static DocumentService _serviceFor(String filePath) {
    return switch (DocumentFormat.normalize(filePath)) {
      'epub' => EpubService.instance,
      'fb2' => Fb2DocumentService.instance,
      'md' => MarkdownDocumentService.instance,
      'txt' => PlainTextDocumentService.instance,
      _ => MuPdfDocumentService.instance,
    };
  }

  /// Synchronously returns pre-parsed chapter nodes for reflowable formats if
  /// already cached in memory.
  static List<DocumentNode>? getCachedChapterNodes(
    String filePath,
    int chapterIndex,
  ) {
    return switch (DocumentFormat.normalize(filePath)) {
      'epub' => EpubService.instance.getCachedChapterNodes(
        filePath,
        chapterIndex,
      ),
      'fb2' => Fb2DocumentService.instance.getCachedChapterNodes(
        filePath,
        chapterIndex,
      ),
      'md' => MarkdownDocumentService.instance.getCachedChapterNodes(
        filePath,
        chapterIndex,
      ),
      'txt' => PlainTextDocumentService.instance.getCachedChapterNodes(
        filePath,
        chapterIndex,
      ),
      _ => null,
    };
  }

  /// Synchronously returns the cached raw byte/text size for a reflowable chapter.
  static int? getCachedChapterByteSize(String filePath, int chapterIndex) {
    return switch (DocumentFormat.normalize(filePath)) {
      'epub' => EpubService.instance.getChapterByteSize(filePath, chapterIndex),
      'fb2' => Fb2DocumentService.instance.getCachedChapterByteSize(
        filePath,
        chapterIndex,
      ),
      'md' => MarkdownDocumentService.instance.getCachedChapterByteSize(
        filePath,
        chapterIndex,
      ),
      'txt' => PlainTextDocumentService.instance.getCachedChapterByteSize(
        filePath,
        chapterIndex,
      ),
      _ => null,
    };
  }

  static Future<T> _guard<T>(
    String operation,
    String filePath,
    Future<T> Function() action,
  ) async {
    try {
      return await action();
    } catch (e, st) {
      final format = DocumentFormat.normalize(filePath);
      AppLogger.logTagged(
        level: LogLevel.error,
        tag: 'DocumentExtractor',
        message: '[$operation] Failed ($format): $e',
        error: e,
        stackTrace: st,
      );
      rethrow;
    }
  }

  /// Extracts original embedded cover image bytes for formats that carry
  /// embedded covers (`.epub`, `.fb2`).
  static Future<Uint8List?> extractCoverBytes(String filePath) {
    return _guard('extractCoverBytes', filePath, () {
      return switch (DocumentFormat.normalize(filePath)) {
        'epub' => EpubService.instance.extractEpubCoverBytes(filePath),
        'fb2' => Fb2DocumentService.instance.extractCoverBytes(filePath),
        _ => Future.value(),
      };
    });
  }

  /// Resolves a TOC fragment identifier (`#id`) within [chapterIndex] to a
  /// paragraph node index for reflowable documents.
  static Future<int?> resolveFragmentParagraphIndex(
    String filePath,
    int chapterIndex,
    String fragmentId,
  ) {
    return _guard('resolveFragmentParagraphIndex', filePath, () {
      return switch (DocumentFormat.normalize(filePath)) {
        'epub' => EpubService.instance.resolveFragmentParagraphIndex(
          filePath,
          chapterIndex,
          fragmentId,
        ),
        'fb2' => Fb2DocumentService.instance.resolveFragmentParagraphIndex(
          filePath,
          chapterIndex,
          fragmentId,
        ),
        'md' => MarkdownDocumentService.instance.resolveFragmentParagraphIndex(
          filePath,
          chapterIndex,
          fragmentId,
        ),
        'txt' => PlainTextDocumentService.instance.resolveFragmentParagraphIndex(
          filePath,
          chapterIndex,
          fragmentId,
        ),
        _ => Future.value(),
      };
    });
  }

  /// Releases heavy in-memory chapter ASTs / parsed document payloads for
  /// [filePath] when a reader screen closes.
  static void evictDocumentContentCache(String filePath) {
    switch (DocumentFormat.normalize(filePath)) {
      case 'epub':
        EpubService.instance.evictChapterNodesForDocument(filePath);
      case 'fb2':
        Fb2DocumentService.instance.evictDocument(filePath);
      case 'md':
        MarkdownDocumentService.instance.evictDocument(filePath);
      case 'txt':
        PlainTextDocumentService.instance.evictDocument(filePath);
      default:
        break;
    }
  }

  /// Extracts ordered per-chapter weights (character lengths for EPUB, raw
  /// byte/text sizes for other reflowable formats) used for weighted book
  /// reading progress. Returns an empty list for fixed-layout documents.
  static Future<List<int>> extractChapterWeights(String filePath) {
    return _guard('extractChapterWeights', filePath, () async {
      final normalized = DocumentFormat.normalize(filePath);
      if (normalized == 'epub') {
        return EpubService.instance.extractChapterWeights(filePath);
      }
      if (normalized == 'fb2' || normalized == 'md' || normalized == 'txt') {
        // Call the underlying service directly to avoid double-logging via extractMetadata.
        final meta = await _serviceFor(filePath).extractMetadata(
          filePath,
          includeCover: false,
        );
        final count = meta.chapterCount ?? meta.pageCount;
        if (count <= 0) return const <int>[];
        return List<int>.generate(count, (i) {
          final size = getCachedChapterByteSize(filePath, i);
          return (size != null && size > 0) ? size : 1;
        }, growable: false);
      }
      return const <int>[];
    });
  }

  /// Extracts document metadata, page/chapter count, and cover raster (if present).
  static Future<DocumentMetadata> extractMetadata(
    String filePath, {
    bool includeCover = true,
  }) {
    return _guard('extractMetadata', filePath, () {
      return _serviceFor(filePath).extractMetadata(
        filePath,
        includeCover: includeCover,
      );
    });
  }

  /// Extracts the hierarchical Table of Contents (Outline).
  static Future<List<TocEntry>> extractTableOfContents(String filePath) {
    return _guard('extractTableOfContents', filePath, () {
      return _serviceFor(filePath).extractTableOfContents(filePath);
    });
  }

  /// Extracts the plain text and word-level bounding coordinates for [pageIndex].
  static Future<PageContent> extractPageText(String filePath, int pageIndex) {
    return _guard('extractPageText', filePath, () {
      return _serviceFor(filePath).extractPageText(filePath, pageIndex);
    });
  }

  /// Extracts semantic document nodes (paragraphs, headings, images) for reflowable chapters.
  static Future<List<DocumentNode>> extractChapterNodes(
    String filePath,
    int chapterIndex,
  ) {
    return _guard('extractChapterNodes', filePath, () {
      return _serviceFor(filePath).extractChapterNodes(filePath, chapterIndex);
    });
  }
}
