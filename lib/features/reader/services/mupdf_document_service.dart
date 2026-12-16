import 'dart:collection';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:ffi/ffi.dart';

import '../../../core/ffi/mupdf_bindings.dart';
import '../../../core/utils/bmp_encoder.dart';
import '../models/document_models.dart';
import 'document_extractor.dart';
import 'document_service.dart';
import 'pdf_highlight_mapper.dart';
import 'pdf_page_raster_cache.dart';
import 'pdf_page_word_cache.dart';

/// MuPDF-backed implementation of [DocumentService] for fixed-layout PDF documents.
class MuPdfDocumentService implements DocumentService {
  const MuPdfDocumentService();

  static const MuPdfDocumentService instance = MuPdfDocumentService();

  static final LinkedHashMap<({String filePath, int pageIndex}), PageContent>
  _layoutCache =
      LinkedHashMap<({String filePath, int pageIndex}), PageContent>();
  static const int _maxLayoutCacheEntries = 64;

  static final Map<({String filePath, int pageIndex}), Future<PdfPageWordLayout>>
  _inFlightWordExtractions =
      <({String filePath, int pageIndex}), Future<PdfPageWordLayout>>{};

  /// Clears cached lightweight layout metadata for [filePath].
  static void evictLayoutCacheForDocument(String filePath) {
    final toRemove = _layoutCache.keys
        .where((k) => k.filePath == filePath)
        .toList(growable: false);
    for (final key in toRemove) {
      _layoutCache.remove(key);
    }
  }

  /// Extracts lightweight page dimensions and hyperlinks for Original Layout
  /// rendering without running `fz_stext_page` or word extraction.
  Future<PageContent> extractPageLayout(String filePath, int pageIndex) async {
    final key = (filePath: filePath, pageIndex: pageIndex);
    final cached = _layoutCache.remove(key);
    if (cached != null) {
      _layoutCache[key] = cached;
      return cached;
    }

    final result = await Isolate.run(
      () => _extractPageLayoutSync(filePath, pageIndex),
    );
    while (_layoutCache.length >= _maxLayoutCacheEntries) {
      _layoutCache.remove(_layoutCache.keys.first);
    }
    _layoutCache[key] = result;
    return result;
  }

  /// Lazily extracts per-page word bounding boxes off the main UI isolate,
  /// backed by [PdfPageWordCache] with in-flight request deduplication.
  Future<PdfPageWordLayout> extractPageWords(
    String filePath,
    int pageIndex,
  ) async {
    final cached = PdfPageWordCache.instance.get(filePath, pageIndex);
    if (cached != null) {
      return cached;
    }

    final key = (filePath: filePath, pageIndex: pageIndex);
    final existing = _inFlightWordExtractions[key];
    if (existing != null) {
      return existing;
    }

    final future = Isolate.run(() => _extractPageWordsSync(filePath, pageIndex))
        .then((layout) {
          PdfPageWordCache.instance.put(filePath, pageIndex, layout);
          return layout;
        })
        .whenComplete(() {
          _inFlightWordExtractions.remove(key);
        });
    _inFlightWordExtractions[key] = future;
    return future;
  }

  @override
  Future<DocumentMetadata> extractMetadata(
    String filePath, {
    bool includeCover = true,
  }) {
    return Isolate.run(() => _extractMetadataSync(filePath, includeCover));
  }

  @override
  Future<List<TocEntry>> extractTableOfContents(String filePath) {
    return Isolate.run(() => _extractTableOfContentsSync(filePath));
  }

  @override
  Future<PageContent> extractPageText(String filePath, int pageIndex) {
    return Isolate.run(() => _extractPageTextSync(filePath, pageIndex));
  }

  /// Rasterizes a fixed-layout page to a BMP image scaled to [targetWidthPx],
  /// backed by [PdfPageRasterCache].
  Future<Uint8List?> renderPageRaster(
    String filePath,
    int pageIndex, {
    required int targetWidthPx,
  }) async {
    final widthBucket = PdfPageRasterCache.quantizeWidth(targetWidthPx);
    final cached = PdfPageRasterCache.instance.get(
      filePath,
      pageIndex,
      widthBucket,
    );
    if (cached != null) {
      return cached;
    }

    if (!File(filePath).existsSync()) {
      return null;
    }

    final bytes = await Isolate.run(
      () => _renderPageRasterSync(filePath, pageIndex, widthBucket),
    );
    if (bytes != null && bytes.isNotEmpty) {
      PdfPageRasterCache.instance.put(filePath, pageIndex, widthBucket, bytes);
    }
    return bytes;
  }

  @override
  Future<List<DocumentNode>> extractChapterNodes(
    String filePath,
    int chapterIndex,
  ) async {
    final page = await extractPageText(filePath, chapterIndex);
    if (page.plainText.isEmpty) return const [];

    final paragraphs = page.plainText
        .split(RegExp(r'\n{2,}'))
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty)
        .map((p) => ParagraphNode([TextSegment(p)]))
        .toList();

    return paragraphs;
  }

  // --- Pre-flight validation for fixed-layout formats ---

  static const Set<String> _cbzImageExtensions = {
    '.png',
    '.jpg',
    '.jpeg',
    '.webp',
    '.gif',
    '.bmp',
  };

  /// Validates [bytes] for fixed-layout formats (`.pdf`, `.mobi`, `.cbz`, `.xps`)
  /// before handing off to MuPDF, catching empty, corrupted, or DRM-protected
  /// files with clear user-facing [DocumentImportException] errors.
  static void validateFixedLayoutBytes(Uint8List bytes, String filePath) {
    if (bytes.isEmpty) {
      throw const DocumentImportException(
        'This file is empty and cannot be imported.',
      );
    }

    final ext = DocumentFormat.normalize(filePath);
    switch (ext) {
      case 'pdf':
        final headerLen = bytes.length.clamp(0, 1024);
        final header = latin1.decode(
          Uint8List.sublistView(bytes, 0, headerLen),
          allowInvalid: true,
        );
        if (!header.contains('%PDF-')) {
          throw const DocumentImportException(
            'This PDF file is corrupted or unreadable.',
          );
        }
        return;

      case 'mobi':
        _validateMobiBytes(bytes);
        return;

      case 'cbz':
        final Archive archive;
        try {
          archive = ZipDecoder().decodeBytes(bytes);
        } catch (_) {
          throw const DocumentImportException(
            'This CBZ archive is corrupted or unreadable.',
          );
        }
        final hasImage = archive.files.any((f) {
          if (!f.isFile) return false;
          final lower = f.name.toLowerCase();
          return _cbzImageExtensions.any(lower.endsWith);
        });
        if (!hasImage) {
          throw const DocumentImportException(
            'This CBZ archive contains no supported page images.',
          );
        }
        return;

      case 'xps':
        if (bytes.length < 4 || bytes[0] != 0x50 || bytes[1] != 0x4B) {
          throw const DocumentImportException(
            'This XPS file is corrupted or unreadable.',
          );
        }
        try {
          final archive = ZipDecoder().decodeBytes(bytes);
          if (archive.files.isEmpty) {
            throw const DocumentImportException(
              'This XPS file is corrupted or unreadable.',
            );
          }
        } catch (e) {
          if (e is DocumentImportException) rethrow;
          throw const DocumentImportException(
            'This XPS file is corrupted or unreadable.',
          );
        }
        return;
    }
  }

  static void _validateMobiBytes(Uint8List bytes) {
    if (bytes.length < 86) {
      throw const DocumentImportException(
        'This MOBI file is corrupted or unreadable.',
      );
    }

    final bd = ByteData.sublistView(bytes);
    final numRecords = bd.getUint16(76);
    if (numRecords < 1 || 78 + numRecords * 8 > bytes.length) {
      throw const DocumentImportException(
        'This MOBI file is corrupted or unreadable.',
      );
    }

    final rec0Offset = bd.getUint32(78);
    if (rec0Offset < 78 + numRecords * 8 || rec0Offset + 16 > bytes.length) {
      throw const DocumentImportException(
        'This MOBI file is corrupted or unreadable.',
      );
    }

    final typeCreator = ascii.decode(
      Uint8List.sublistView(bytes, 60, 68),
      allowInvalid: true,
    );
    final compression = bd.getUint16(rec0Offset);
    final encryptionType = bd.getUint16(rec0Offset + 12);

    if (encryptionType != 0) {
      throw const DocumentImportException(
        'This MOBI file is DRM-protected and cannot be opened in Kawi.',
      );
    }

    final validSignature =
        typeCreator == 'BOOKMOBI' || typeCreator == 'TEXtREAd';
    final validCompression =
        compression == 1 || compression == 2 || compression == 17480;
    if (!validSignature && !validCompression) {
      throw const DocumentImportException(
        'This MOBI file is corrupted or unreadable.',
      );
    }
  }

  // --- Synchronous worker routines (executed strictly inside isolates) ---

  static DocumentMetadata _extractMetadataSync(
    String filePath,
    bool includeCover,
  ) {
    final file = File(filePath);
    if (!file.existsSync()) {
      throw DocumentImportException(
        '${DocumentFormat.badgeLabel(filePath)} file not found: $filePath',
      );
    }
    validateFixedLayoutBytes(file.readAsBytesSync(), filePath);

    final formatLabel = DocumentFormat.badgeLabel(filePath);
    final bindings = MuPdfBindings.instance;
    final ctx = bindings.createContext();
    try {
      final pathUtf8 = filePath.toNativeUtf8();
      Pointer<FzDocument> doc = nullptr;
      try {
        doc = bindings.fzOpenDocument(ctx, pathUtf8);
        if (doc == nullptr) {
          throw DocumentImportException(
            'Unable to open $formatLabel file. It may be corrupted, DRM-protected, or unsupported.',
          );
        }

        final pageCount = bindings.fzCountPages(ctx, doc);
        if (pageCount <= 0) {
          throw DocumentImportException(
            'This $formatLabel file has no readable pages or may be corrupted.',
          );
        }

        // Extract Title & Author
        String? title;
        String? author;

        final buf = calloc<Uint8>(1024).cast<Utf8>();
        final keyTitle = 'info:Title'.toNativeUtf8();
        final keyAuthor = 'info:Author'.toNativeUtf8();
        try {
          final titleLen = bindings.fzLookupMetadata(
            ctx,
            doc,
            keyTitle,
            buf,
            1024,
          );
          if (titleLen > 0) {
            title = buf.toDartString();
          }

          final authorLen = bindings.fzLookupMetadata(
            ctx,
            doc,
            keyAuthor,
            buf,
            1024,
          );
          if (authorLen > 0) {
            author = buf.toDartString();
          }
        } finally {
          calloc.free(buf);
          calloc.free(keyTitle);
          calloc.free(keyAuthor);
        }

        // Extract Cover raster from page 0
        Uint8List? coverRgba;
        int? coverWidth;
        int? coverHeight;

        if (includeCover && pageCount > 0) {
          final ctm = calloc<FzMatrix>();
          try {
            FzMatrix.setIdentity(ctm);
            // Default 72 DPI scale, alpha: 0 so MuPDF initializes to white paper.
            final cs = bindings.fzDeviceRgb(ctx);
            final pixmap = bindings.fzNewPixmapFromPageNumber(
              ctx,
              doc,
              0,
              ctm.ref,
              cs,
              0,
            );

            if (pixmap != nullptr) {
              try {
                coverWidth = bindings.fzPixmapWidth(ctx, pixmap);
                coverHeight = bindings.fzPixmapHeight(ctx, pixmap);
                final rgb = _extractRgbFromPixmap(
                  bindings,
                  ctx,
                  pixmap,
                  coverWidth,
                  coverHeight,
                );
                if (rgb != null) {
                  coverRgba = _rgbToOpaqueRgba(rgb);
                }
              } finally {
                bindings.fzDropPixmap(ctx, pixmap);
              }
            }
          } finally {
            calloc.free(ctm);
          }
        }

        return DocumentMetadata(
          title: title,
          author: author,
          pageCount: pageCount,
          coverRgba: coverRgba,
          coverWidth: coverWidth,
          coverHeight: coverHeight,
        );
      } finally {
        if (doc != nullptr) {
          bindings.fzDropDocument(ctx, doc);
        }
        calloc.free(pathUtf8);
      }
    } finally {
      bindings.dropContext(ctx);
    }
  }

  static List<TocEntry> _extractTableOfContentsSync(String filePath) {
    final bindings = MuPdfBindings.instance;
    final ctx = bindings.createContext();
    try {
      final pathUtf8 = filePath.toNativeUtf8();
      Pointer<FzDocument> doc = nullptr;
      try {
        doc = bindings.fzOpenDocument(ctx, pathUtf8);
        if (doc == nullptr) {
          throw StateError('Failed to open document: $filePath');
        }

        return extractOutlineFromDoc(bindings, ctx, doc);
      } finally {
        if (doc != nullptr) {
          bindings.fzDropDocument(ctx, doc);
        }
        calloc.free(pathUtf8);
      }
    } finally {
      bindings.dropContext(ctx);
    }
  }

  /// Extracts TOC entries from an already-opened MuPDF document.
  static List<TocEntry> extractOutlineFromDoc(
    MuPdfBindings bindings,
    Pointer<FzContext> ctx,
    Pointer<FzDocument> doc,
  ) {
    final outline = bindings.fzLoadOutline(ctx, doc);
    if (outline == nullptr) {
      return const [];
    }
    try {
      return _parseOutlineList(bindings, ctx, doc, outline);
    } finally {
      bindings.fzDropOutline(ctx, outline);
    }
  }

  static List<TocEntry> _parseOutlineList(
    MuPdfBindings bindings,
    Pointer<FzContext> ctx,
    Pointer<FzDocument> doc,
    Pointer<FzOutline> outline,
  ) {
    final entries = <TocEntry>[];
    var current = outline;

    while (current != nullptr) {
      final titlePtr = bindings.kawiOutlineTitle(current);
      final uriPtr = bindings.kawiOutlineUri(current);
      final title = titlePtr != nullptr ? titlePtr.toDartString() : '';
      final rawUri = uriPtr != nullptr ? uriPtr.toDartString() : null;
      final uri = rawUri != null && rawUri.isNotEmpty ? rawUri : null;

      var pageIndex = bindings.kawiOutlinePageNumber(ctx, doc, current);

      final down = bindings.kawiOutlineDown(current);
      final children = down != nullptr
          ? _parseOutlineList(bindings, ctx, doc, down)
          : const <TocEntry>[];

      // If a container item lacks a direct target, inherit its first child's page index
      if (pageIndex < 0 && children.isNotEmpty) {
        pageIndex = children.first.pageIndex;
      }

      entries.add(
        TocEntry(
          title: title,
          pageIndex: pageIndex,
          uri: uri,
          children: children,
        ),
      );

      current = bindings.kawiOutlineNext(current);
    }

    return entries;
  }

  static PageContent _extractPageLayoutSync(String filePath, int pageIndex) {
    final bindings = MuPdfBindings.instance;
    final ctx = bindings.createContext();
    try {
      final pathUtf8 = filePath.toNativeUtf8();
      Pointer<FzDocument> doc = nullptr;
      try {
        doc = bindings.fzOpenDocument(ctx, pathUtf8);
        if (doc == nullptr) {
          return PageContent(
            pageIndex: pageIndex,
            plainText: '',
            words: const [],
          );
        }

        final isImageOnlyFormat = DocumentFormat.normalize(filePath) == 'cbz';
        if (isImageOnlyFormat) {
          final page = bindings.fzLoadPage(ctx, doc, pageIndex);
          try {
            final pageBounds = page != nullptr
                ? _resolvePageBounds(bindings, ctx, doc, page, pageIndex)
                : null;
            return PageContent(
              pageIndex: pageIndex,
              plainText: '',
              words: const [],
              pageWidth: pageBounds?.width,
              pageHeight: pageBounds?.height,
            );
          } finally {
            if (page != nullptr) {
              bindings.fzDropPage(ctx, page);
            }
          }
        }

        final page = bindings.fzLoadPage(ctx, doc, pageIndex);
        if (page == nullptr) {
          return PageContent(
            pageIndex: pageIndex,
            plainText: '',
            words: const [],
          );
        }

        try {
          final pageBounds = _resolvePageBounds(
            bindings,
            ctx,
            doc,
            page,
            pageIndex,
          );
          final links = _extractPageLinks(
            bindings,
            ctx,
            doc,
            page,
            originX: pageBounds?.originX ?? 0.0,
            originY: pageBounds?.originY ?? 0.0,
          );
          return PageContent(
            pageIndex: pageIndex,
            plainText: '',
            words: const [],
            pageWidth: pageBounds?.width,
            pageHeight: pageBounds?.height,
            links: links,
          );
        } finally {
          bindings.fzDropPage(ctx, page);
        }
      } finally {
        if (doc != nullptr) {
          bindings.fzDropDocument(ctx, doc);
        }
        calloc.free(pathUtf8);
      }
    } finally {
      bindings.dropContext(ctx);
    }
  }

  static PdfPageWordLayout _extractPageWordsSync(
    String filePath,
    int pageIndex,
  ) {
    if (!File(filePath).existsSync()) {
      return PdfPageWordLayout.empty;
    }
    final bindings = MuPdfBindings.instance;
    final ctx = bindings.createContext();
    try {
      final pathUtf8 = filePath.toNativeUtf8();
      Pointer<FzDocument> doc = nullptr;
      try {
        doc = bindings.fzOpenDocument(ctx, pathUtf8);
        if (doc == nullptr) {
          return PdfPageWordLayout.empty;
        }
        final page = bindings.fzLoadPage(ctx, doc, pageIndex);
        if (page == nullptr) {
          return PdfPageWordLayout.empty;
        }
        try {
          final pageBounds = _resolvePageBounds(
            bindings,
            ctx,
            doc,
            page,
            pageIndex,
          );
          final originX = pageBounds?.originX ?? 0.0;
          final originY = pageBounds?.originY ?? 0.0;
          final pageWidth = (pageBounds != null && pageBounds.width > 0)
              ? pageBounds.width
              : 612.0;
          final pageHeight = (pageBounds != null && pageBounds.height > 0)
              ? pageBounds.height
              : 792.0;

          final stextPage = bindings.fzNewStextPageFromPage(ctx, page, nullptr);
          if (stextPage == nullptr) {
            return PdfPageWordLayout(
              pageWidth: pageWidth,
              pageHeight: pageHeight,
              words: const [],
              normalizedWords: const [],
            );
          }

          try {
            final words = <WordBounds>[];
            final wordsPtrPtr = calloc<Pointer<KawiWord>>();
            try {
              final count = bindings.kawiExtractWords(
                ctx,
                stextPage,
                wordsPtrPtr,
              );
              final wordsPtr = wordsPtrPtr.value;
              if (wordsPtr != nullptr && count > 0) {
                try {
                  for (var i = 0; i < count; i++) {
                    final kw = wordsPtr[i];
                    final wordText = kw.wordString.trim();
                    if (wordText.isNotEmpty) {
                      words.add(
                        WordBounds(
                          word: wordText,
                          x0: kw.x0 - originX,
                          y0: kw.y0 - originY,
                          x1: kw.x1 - originX,
                          y1: kw.y1 - originY,
                        ),
                      );
                    }
                  }
                } finally {
                  bindings.kawiFreeWords(wordsPtr);
                }
              }
            } finally {
              calloc.free(wordsPtrPtr);
            }

            final normalized = PdfHighlightMapper.normalizeWords(
              words,
              pageWidth: pageWidth,
              pageHeight: pageHeight,
            );
            return PdfPageWordLayout(
              pageWidth: pageWidth,
              pageHeight: pageHeight,
              words: List<WordBounds>.unmodifiable(words),
              normalizedWords: normalized,
            );
          } finally {
            bindings.fzDropStextPage(ctx, stextPage);
          }
        } finally {
          bindings.fzDropPage(ctx, page);
        }
      } finally {
        if (doc != nullptr) {
          bindings.fzDropDocument(ctx, doc);
        }
        calloc.free(pathUtf8);
      }
    } finally {
      bindings.dropContext(ctx);
    }
  }

  static PageContent _extractPageTextSync(String filePath, int pageIndex) {
    final bindings = MuPdfBindings.instance;
    final ctx = bindings.createContext();
    try {
      final pathUtf8 = filePath.toNativeUtf8();
      Pointer<FzDocument> doc = nullptr;
      try {
        doc = bindings.fzOpenDocument(ctx, pathUtf8);
        if (doc == nullptr) {
          throw StateError('Failed to open document: $filePath');
        }

        final isImageOnlyFormat = DocumentFormat.normalize(filePath) == 'cbz';
        if (isImageOnlyFormat) {
          final pageImageBytes = _rasterizePageAsBmp(
            bindings,
            ctx,
            doc,
            pageIndex,
          );
          return PageContent(
            pageIndex: pageIndex,
            plainText: '',
            words: const [],
            imageBytes: pageImageBytes,
          );
        }

        final page = bindings.fzLoadPage(ctx, doc, pageIndex);
        if (page == nullptr) {
          return PageContent(
            pageIndex: pageIndex,
            plainText: '',
            words: const [],
          );
        }

        try {
          final pageBounds = _resolvePageBounds(
            bindings,
            ctx,
            doc,
            page,
            pageIndex,
          );
          final originX = pageBounds?.originX ?? 0.0;
          final originY = pageBounds?.originY ?? 0.0;
          final links = _extractPageLinks(
            bindings,
            ctx,
            doc,
            page,
            originX: originX,
            originY: originY,
          );

          final stextPage = bindings.fzNewStextPageFromPage(ctx, page, nullptr);
          if (stextPage == nullptr) {
            final pageImageBytes = _rasterizePageAsBmp(
              bindings,
              ctx,
              doc,
              pageIndex,
            );
            return PageContent(
              pageIndex: pageIndex,
              plainText: '',
              words: const [],
              imageBytes: pageImageBytes,
              pageWidth: pageBounds?.width,
              pageHeight: pageBounds?.height,
              links: links,
            );
          }

          try {
            // 1. Plain text via buffer
            String plainText = '';
            final buffer = bindings.fzNewBufferFromStextPage(ctx, stextPage);
            if (buffer != nullptr) {
              try {
                final strPtr = bindings.fzStringFromBuffer(ctx, buffer);
                if (strPtr != nullptr) {
                  plainText = strPtr.toDartString();
                }
              } finally {
                bindings.fzDropBuffer(ctx, buffer);
              }
            }

            // 2. Structured word coordinates via safe native C extraction
            final words = <WordBounds>[];
            final wordsPtrPtr = calloc<Pointer<KawiWord>>();
            try {
              final count = bindings.kawiExtractWords(
                ctx,
                stextPage,
                wordsPtrPtr,
              );
              final wordsPtr = wordsPtrPtr.value;
              if (wordsPtr != nullptr && count > 0) {
                try {
                  for (var i = 0; i < count; i++) {
                    final kw = wordsPtr[i];
                    final wordText = kw.wordString.trim();
                    if (wordText.isNotEmpty) {
                      words.add(
                        WordBounds(
                          word: wordText,
                          x0: kw.x0 - originX,
                          y0: kw.y0 - originY,
                          x1: kw.x1 - originX,
                          y1: kw.y1 - originY,
                        ),
                      );
                    }
                  }
                } finally {
                  bindings.kawiFreeWords(wordsPtr);
                }
              }
            } finally {
              calloc.free(wordsPtrPtr);
            }

            Uint8List? pageImageBytes;
            if (plainText.trim().isEmpty) {
              pageImageBytes = _rasterizePageAsBmp(
                bindings,
                ctx,
                doc,
                pageIndex,
              );
            }

            return PageContent(
              pageIndex: pageIndex,
              plainText: plainText,
              words: words,
              imageBytes: pageImageBytes,
              pageWidth: pageBounds?.width,
              pageHeight: pageBounds?.height,
              links: links,
            );
          } finally {
            bindings.fzDropStextPage(ctx, stextPage);
          }
        } finally {
          bindings.fzDropPage(ctx, page);
        }
      } finally {
        if (doc != nullptr) {
          bindings.fzDropDocument(ctx, doc);
        }
        calloc.free(pathUtf8);
      }
    } finally {
      bindings.dropContext(ctx);
    }
  }

  static ({double originX, double originY, double width, double height})?
  _resolvePageBounds(
    MuPdfBindings bindings,
    Pointer<FzContext> ctx,
    Pointer<FzDocument> doc,
    Pointer<FzPage> page,
    int pageIndex,
  ) {
    final boundFn = bindings.kawiBoundPage;
    if (boundFn != null) {
      final rectPtr = calloc<FzRect>();
      try {
        final ok = boundFn(ctx, page, rectPtr);
        if (ok != 0) {
          final w = rectPtr.ref.x1 - rectPtr.ref.x0;
          final h = rectPtr.ref.y1 - rectPtr.ref.y0;
          if (w > 0 && h > 0) {
            return (
              originX: rectPtr.ref.x0,
              originY: rectPtr.ref.y0,
              width: w,
              height: h,
            );
          }
        }
      } finally {
        calloc.free(rectPtr);
      }
    }

    // Fallback when running against a prebuilt libmupdf.so without kawi_bound_page:
    // measure identity 1x (72 DPI) pixmap dimensions.
    final ctm = calloc<FzMatrix>();
    Pointer<FzPixmap> pixmap = nullptr;
    try {
      FzMatrix.setIdentity(ctm);
      final cs = bindings.fzDeviceRgb(ctx);
      if (cs == nullptr) return null;
      pixmap = bindings.fzNewPixmapFromPageNumber(
        ctx,
        doc,
        pageIndex,
        ctm.ref,
        cs,
        0,
      );
      if (pixmap == nullptr) return null;
      final w = bindings.fzPixmapWidth(ctx, pixmap).toDouble();
      final h = bindings.fzPixmapHeight(ctx, pixmap).toDouble();
      if (w > 0 && h > 0) {
        return (originX: 0.0, originY: 0.0, width: w, height: h);
      }
      return null;
    } finally {
      if (pixmap != nullptr) {
        bindings.fzDropPixmap(ctx, pixmap);
      }
      calloc.free(ctm);
    }
  }

  static List<PdfLink> _extractPageLinks(
    MuPdfBindings bindings,
    Pointer<FzContext> ctx,
    Pointer<FzDocument> doc,
    Pointer<FzPage> page, {
    double originX = 0.0,
    double originY = 0.0,
  }) {
    final extractFn = bindings.kawiExtractLinks;
    final freeFn = bindings.kawiFreeLinks;
    if (extractFn == null || freeFn == null) {
      return const [];
    }

    final links = <PdfLink>[];
    final linksPtrPtr = calloc<Pointer<KawiLink>>();
    try {
      final count = extractFn(ctx, doc, page, linksPtrPtr);
      final linksPtr = linksPtrPtr.value;
      if (linksPtr != nullptr && count > 0) {
        try {
          for (var i = 0; i < count; i++) {
            final kl = linksPtr[i];
            final rawUri = kl.uriString.trim();
            final isExternal = kl.isExternal != 0;
            final targetPage = kl.targetPage >= 0 ? kl.targetPage : null;
            final link = PdfLink(
              x0: kl.x0 - originX,
              y0: kl.y0 - originY,
              x1: kl.x1 - originX,
              y1: kl.y1 - originY,
              isExternal: isExternal,
              targetPageIndex: isExternal ? null : targetPage,
              uri: rawUri.isNotEmpty ? rawUri : null,
            );
            if (link.hasAction) {
              links.add(link);
            }
          }
        } finally {
          freeFn(linksPtr);
        }
      }
    } finally {
      calloc.free(linksPtrPtr);
    }
    return links;
  }

  static Uint8List? _renderPageRasterSync(
    String filePath,
    int pageIndex,
    int targetWidthPx,
  ) {
    final bindings = MuPdfBindings.instance;
    final ctx = bindings.createContext();
    try {
      final pathUtf8 = filePath.toNativeUtf8();
      Pointer<FzDocument> doc = nullptr;
      try {
        doc = bindings.fzOpenDocument(ctx, pathUtf8);
        if (doc == nullptr) {
          return null;
        }
        return _rasterizePageAsBmp(
          bindings,
          ctx,
          doc,
          pageIndex,
          targetWidthPx: targetWidthPx,
        );
      } finally {
        if (doc != nullptr) {
          bindings.fzDropDocument(ctx, doc);
        }
        calloc.free(pathUtf8);
      }
    } finally {
      bindings.dropContext(ctx);
    }
  }

  static const int _maxPageRasterDimPx = 2400;

  /// Rasterizes a PDF page to an uncompressed 32-bit opaque BMP using
  /// MuPDF's 3-channel RGB pixmap (`fzDeviceRgb` + `alpha: 0`, white paper).
  static Uint8List? _rasterizePageAsBmp(
    MuPdfBindings bindings,
    Pointer<FzContext> ctx,
    Pointer<FzDocument> doc,
    int pageIndex, {
    int? targetWidthPx,
  }) {
    final ctm = calloc<FzMatrix>();
    Pointer<FzPixmap> pixmap = nullptr;
    try {
      FzMatrix.setIdentity(ctm);
      final cs = bindings.fzDeviceRgb(ctx);
      if (cs == nullptr) return null;

      pixmap = bindings.fzNewPixmapFromPageNumber(
        ctx,
        doc,
        pageIndex,
        ctm.ref,
        cs,
        0, // 3-channel RGB on opaque white background
      );
      if (pixmap == nullptr) return null;

      final baseWidth = bindings.fzPixmapWidth(ctx, pixmap);
      final baseHeight = bindings.fzPixmapHeight(ctx, pixmap);
      final baseMaxDim = baseWidth > baseHeight ? baseWidth : baseHeight;
      if (baseWidth <= 0 || baseHeight <= 0 || baseMaxDim <= 0) {
        return null;
      }

      final double desiredScale = targetWidthPx != null && targetWidthPx > 0
          ? (targetWidthPx / baseWidth)
          : (1600.0 / baseMaxDim);
      final double maxAllowedScale = _maxPageRasterDimPx / baseMaxDim;
      final targetScale = desiredScale.clamp(0.5, maxAllowedScale.clamp(0.5, 3.0));
      if ((targetScale - 1.0).abs() > 0.05) {
        bindings.fzDropPixmap(ctx, pixmap);
        pixmap = nullptr;
        ctm.ref.a = targetScale;
        ctm.ref.d = targetScale;
        pixmap = bindings.fzNewPixmapFromPageNumber(
          ctx,
          doc,
          pageIndex,
          ctm.ref,
          cs,
          0,
        );
        if (pixmap == nullptr) return null;
      }

      final width = bindings.fzPixmapWidth(ctx, pixmap);
      final height = bindings.fzPixmapHeight(ctx, pixmap);
      final rgb = _extractRgbFromPixmap(bindings, ctx, pixmap, width, height);
      if (rgb == null) {
        return null;
      }
      return BmpEncoder.encodeRgb(rgb, width, height);
    } finally {
      if (pixmap != nullptr) {
        bindings.fzDropPixmap(ctx, pixmap);
      }
      calloc.free(ctm);
    }
  }

  /// Reads tightly packed RGB bytes from [pixmap], honoring `fz_pixmap_stride`
  /// and `fz_pixmap_components` (compositing onto white if alpha is present).
  static Uint8List? _extractRgbFromPixmap(
    MuPdfBindings bindings,
    Pointer<FzContext> ctx,
    Pointer<FzPixmap> pixmap,
    int width,
    int height,
  ) {
    final samplesPtr = bindings.fzPixmapSamples(ctx, pixmap);
    if (samplesPtr == nullptr || width <= 0 || height <= 0) {
      return null;
    }

    final components = bindings.pixmapComponents(ctx, pixmap, 3);
    final stride = bindings.pixmapStride(ctx, pixmap, width * components);
    if (components < 3 || stride < width * components) {
      return null;
    }

    final raw = samplesPtr.asTypedList(stride * height);
    if (components == 3 && stride == width * 3) {
      return Uint8List.fromList(raw);
    }

    final rgb = Uint8List(width * height * 3);
    var outOffset = 0;
    for (var y = 0; y < height; y++) {
      final rowStart = y * stride;
      for (var x = 0; x < width; x++) {
        final src = rowStart + x * components;
        if (components == 4) {
          final a = raw[src + 3];
          if (a == 255) {
            rgb[outOffset++] = raw[src];
            rgb[outOffset++] = raw[src + 1];
            rgb[outOffset++] = raw[src + 2];
          } else if (a == 0) {
            rgb[outOffset++] = 255;
            rgb[outOffset++] = 255;
            rgb[outOffset++] = 255;
          } else {
            // MuPDF render pixmaps store premultiplied color samples.
            final invA = 255 - a;
            rgb[outOffset++] = (raw[src] + invA).clamp(0, 255);
            rgb[outOffset++] = (raw[src + 1] + invA).clamp(0, 255);
            rgb[outOffset++] = (raw[src + 2] + invA).clamp(0, 255);
          }
        } else {
          rgb[outOffset++] = raw[src];
          rgb[outOffset++] = raw[src + 1];
          rgb[outOffset++] = raw[src + 2];
        }
      }
    }
    return rgb;
  }

  static Uint8List _rgbToOpaqueRgba(Uint8List rgb) {
    final pixelCount = rgb.length ~/ 3;
    final rgba = Uint8List(pixelCount * 4);
    var src = 0;
    var dst = 0;
    for (var i = 0; i < pixelCount; i++) {
      rgba[dst++] = rgb[src++];
      rgba[dst++] = rgb[src++];
      rgba[dst++] = rgb[src++];
      rgba[dst++] = 255;
    }
    return rgba;
  }
}
