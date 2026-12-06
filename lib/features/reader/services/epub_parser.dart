import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:collection/collection.dart';
import 'package:epubx/epubx.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart' as xml;

import '../../../core/utils/logger.dart';
import '../models/document_models.dart';
import 'document_extractor.dart';
import 'epub_xml_sanitizer.dart';

/// Represents a single resolved linear reading entry from an EPUB OPF spine.
class EpubSpineEntry {
  const EpubSpineEntry({
    required this.chapterIndex,
    required this.href,
    required this.fileRef,
  });

  final int chapterIndex;
  final String href;
  final dynamic fileRef;
}

/// Pure-Dart EPUB parsing engine.
///
/// Unpacks EPUBs via [epubx], parses chapter XHTML into semantic [DocumentNode]
/// AST trees using [html], extracts clean [TextSegment]s without synthetic line breaks,
/// and resolves image assets from the archive into [Uint8List].
class EpubParser {
  const EpubParser._();

  static const _blockTags = {
    'p',
    'h1',
    'h2',
    'h3',
    'h4',
    'h5',
    'h6',
    'div',
    'blockquote',
    'ul',
    'ol',
    'li',
    'section',
    'article',
    'main',
    'header',
    'footer',
    'hr',
    'img',
    'figure',
    'figcaption',
  };

  /// Extracts the original cover image bytes (.jpg/.png/.webp) directly from the
  /// EPUB ZIP archive without decoding the image into raw pixels.
  static Future<Uint8List?> extractEpubCoverBytes(String filePath) async {
    return Isolate.run(() => _extractEpubCoverBytesSync(filePath));
  }

  static Uint8List? _extractEpubCoverBytesSync(String filePath) {
    final file = File(filePath);
    if (!file.existsSync()) return null;
    final bytes = file.readAsBytesSync();
    final archive = ZipDecoder().decodeBytes(bytes);

    // 1. Locate container.xml to find root OPF file path
    final containerFile = archive.findFile('META-INF/container.xml');
    String opfPath = '';
    if (containerFile != null) {
      try {
        final containerContent = utf8.decode(
          containerFile.content as List<int>,
          allowMalformed: true,
        );
        final doc = EpubXmlSanitizer.parseXmlResilient(containerContent);
        final rootfile = doc.findAllElements('rootfile').firstOrNull;
        opfPath = rootfile?.getAttribute('full-path') ?? '';
      } catch (_) {}
    }

    ArchiveFile? opfArchiveFile;
    if (opfPath.isNotEmpty) {
      opfArchiveFile = archive.findFile(opfPath);
    }
    // Fallback: look for any .opf file in archive
    opfArchiveFile ??= archive.files.firstWhereOrNull(
      (f) => f.name.toLowerCase().endsWith('.opf'),
    );
    if (opfArchiveFile == null) return null;

    final opfDir = p.dirname(opfArchiveFile.name);
    final opfContent = utf8.decode(
      opfArchiveFile.content as List<int>,
      allowMalformed: true,
    );
    xml.XmlDocument opfDoc;
    try {
      opfDoc = EpubXmlSanitizer.parseXmlResilient(opfContent);
    } catch (_) {
      return null;
    }

    String? coverHref;

    // Strategy A: Check <item properties="cover-image" href="..."> (EPUB 3)
    for (final item in opfDoc.findAllElements('item')) {
      final properties = item.getAttribute('properties')?.toLowerCase() ?? '';
      if (properties.split(RegExp(r'\s+')).contains('cover-image')) {
        coverHref = item.getAttribute('href');
        if (coverHref != null && coverHref.isNotEmpty) break;
      }
    }

    // Strategy B: Check <meta name="cover" content="cover_id"/> (EPUB 2)
    if (coverHref == null || coverHref.isEmpty) {
      String? coverId;
      for (final meta in opfDoc.findAllElements('meta')) {
        if (meta.getAttribute('name')?.toLowerCase() == 'cover') {
          coverId = meta.getAttribute('content');
          break;
        }
      }
      if (coverId != null && coverId.isNotEmpty) {
        for (final item in opfDoc.findAllElements('item')) {
          if (item.getAttribute('id')?.toLowerCase() == coverId.toLowerCase()) {
            coverHref = item.getAttribute('href');
            break;
          }
        }
      }
    }

    // Strategy C: Check manifest items where id or href contains "cover" and media-type starts with "image/"
    if (coverHref == null || coverHref.isEmpty) {
      for (final item in opfDoc.findAllElements('item')) {
        final id = item.getAttribute('id')?.toLowerCase() ?? '';
        final href = item.getAttribute('href')?.toLowerCase() ?? '';
        final mediaType = item.getAttribute('media-type')?.toLowerCase() ?? '';
        if (mediaType.startsWith('image/') &&
            (id.contains('cover') || href.contains('cover'))) {
          coverHref = item.getAttribute('href');
          break;
        }
      }
    }

    // Strategy D: First image in first spine chapter item or first image in manifest
    if (coverHref == null || coverHref.isEmpty) {
      final firstSpineItemRef = opfDoc.findAllElements('itemref').firstOrNull;
      if (firstSpineItemRef != null) {
        final idref = firstSpineItemRef.getAttribute('idref');
        final spineItem = opfDoc
            .findAllElements('item')
            .firstWhereOrNull((it) => it.getAttribute('id') == idref);
        final spineHref = spineItem?.getAttribute('href');
        if (spineHref != null) {
          final resolvedSpinePath = opfDir.isEmpty || opfDir == '.'
              ? spineHref
              : p.normalize(p.join(opfDir, spineHref)).replaceAll(r'\', '/');
          final spineFile = _findFileInArchive(archive, resolvedSpinePath);
          if (spineFile != null) {
            final htmlContent = utf8.decode(
              spineFile.content as List<int>,
              allowMalformed: true,
            );
            final htmlDoc = html_parser.parse(htmlContent);
            String? src =
                htmlDoc.querySelector('img')?.attributes['src'] ??
                htmlDoc.querySelector('image')?.attributes['xlink:href'] ??
                htmlDoc.querySelector('image')?.attributes['href'];
            if (src == null || src.isEmpty) {
              for (final el in htmlDoc.querySelectorAll('image')) {
                src =
                    el.attributes['xlink:href'] ??
                    el.attributes['href'] ??
                    el.attributes['src'];
                if (src != null && src.isNotEmpty) break;
              }
            }
            if (src == null || src.isEmpty) {
              final match = RegExp(
                r'''<(?:img|image)[^>]*(?:src|href|xlink:href)\s*=\s*["']([^"']+)["']''',
                caseSensitive: false,
              ).firstMatch(htmlContent);
              if (match != null) {
                src = match.group(1);
              }
            }
            if (src != null && src.isNotEmpty) {
              final spineFileDir = p.dirname(resolvedSpinePath);
              final decodedSrc = Uri.decodeComponent(src);
              final resolvedSrc = spineFileDir.isEmpty || spineFileDir == '.'
                  ? decodedSrc
                  : p
                        .normalize(p.join(spineFileDir, decodedSrc))
                        .replaceAll(r'\', '/');
              final found = _findFileInArchive(archive, resolvedSrc);
              if (found != null) {
                return Uint8List.fromList(found.content as List<int>);
              }
            }
          }
        }
      }

      // Check any HTML item in manifest with 'cover' in id or href
      for (final item in opfDoc.findAllElements('item')) {
        final id = item.getAttribute('id')?.toLowerCase() ?? '';
        final href = item.getAttribute('href')?.toLowerCase() ?? '';
        final mediaType = item.getAttribute('media-type')?.toLowerCase() ?? '';
        if (mediaType.contains('html') &&
            (id.contains('cover') || href.contains('cover'))) {
          final htmlHref = item.getAttribute('href');
          if (htmlHref != null) {
            final resolvedHtmlPath = opfDir.isEmpty || opfDir == '.'
                ? htmlHref
                : p.normalize(p.join(opfDir, htmlHref)).replaceAll(r'\', '/');
            final htmlFile = _findFileInArchive(archive, resolvedHtmlPath);
            if (htmlFile != null) {
              final content = utf8.decode(
                htmlFile.content as List<int>,
                allowMalformed: true,
              );
              final doc = html_parser.parse(content);
              String? candidateSrc =
                  doc.querySelector('img')?.attributes['src'] ??
                  doc.querySelector('image')?.attributes['xlink:href'] ??
                  doc.querySelector('image')?.attributes['href'];
              if (candidateSrc == null || candidateSrc.isEmpty) {
                for (final el in doc.querySelectorAll('image')) {
                  candidateSrc =
                      el.attributes['xlink:href'] ??
                      el.attributes['href'] ??
                      el.attributes['src'];
                  if (candidateSrc != null && candidateSrc.isNotEmpty) break;
                }
              }
              if (candidateSrc == null || candidateSrc.isEmpty) {
                final m = RegExp(
                  r'''<(?:img|image)[^>]*(?:src|href|xlink:href)\s*=\s*["']([^"']+)["']''',
                  caseSensitive: false,
                ).firstMatch(content);
                candidateSrc = m?.group(1);
              }
              if (candidateSrc != null && candidateSrc.isNotEmpty) {
                final candidateDir = p.dirname(resolvedHtmlPath);
                final decoded = Uri.decodeComponent(candidateSrc);
                final resolvedSrc = candidateDir.isEmpty || candidateDir == '.'
                    ? decoded
                    : p
                          .normalize(p.join(candidateDir, decoded))
                          .replaceAll(r'\', '/');
                final found = _findFileInArchive(archive, resolvedSrc);
                if (found != null) {
                  return Uint8List.fromList(found.content as List<int>);
                }
              }
            }
          }
        }
      }

      // Fallback: first image in manifest
      for (final item in opfDoc.findAllElements('item')) {
        final mediaType = item.getAttribute('media-type')?.toLowerCase() ?? '';
        if (mediaType.startsWith('image/')) {
          coverHref = item.getAttribute('href');
          break;
        }
      }
    }

    if (coverHref != null && coverHref.isNotEmpty) {
      final decodedHref = Uri.decodeComponent(coverHref);
      final resolvedPath = opfDir.isEmpty || opfDir == '.'
          ? decodedHref
          : p.normalize(p.join(opfDir, decodedHref)).replaceAll(r'\', '/');

      final found = _findFileInArchive(archive, resolvedPath);
      if (found != null) {
        return Uint8List.fromList(found.content as List<int>);
      }
    }

    return null;
  }

  static ArchiveFile? _findFileInArchive(Archive archive, String targetPath) {
    var cleanTarget = targetPath
        .replaceAll(r'\', '/')
        .replaceFirst(RegExp(r'^\/+'), '');
    while (cleanTarget.startsWith('../') || cleanTarget.startsWith('./')) {
      cleanTarget = cleanTarget.replaceFirst(RegExp(r'^\.\.?\/'), '');
    }
    final lowerTarget = cleanTarget.toLowerCase();
    final baseTarget = p.basename(cleanTarget).toLowerCase();

    // 1. Exact match
    final exact = archive.findFile(cleanTarget);
    if (exact != null) return exact;

    // 2. Case-insensitive full path
    for (final file in archive.files) {
      final name = file.name
          .replaceAll(r'\', '/')
          .replaceFirst(RegExp(r'^\/+'), '');
      if (name.toLowerCase() == lowerTarget) return file;
    }

    // 3. Suffix match
    for (final file in archive.files) {
      final name = file.name
          .replaceAll(r'\', '/')
          .replaceFirst(RegExp(r'^\/+'), '');
      if (name.toLowerCase().endsWith('/$lowerTarget') ||
          name.toLowerCase().endsWith(lowerTarget)) {
        return file;
      }
    }

    // 4. Basename match
    for (final file in archive.files) {
      if (p.basename(file.name).toLowerCase() == baseTarget) {
        return file;
      }
    }

    return null;
  }

  /// Opens an EPUB book without unpacking chapter content or images (fast/lazy loading).
  static Future<EpubBookRef> openBook(Uint8List bytes) async {
    try {
      return await EpubReader.openBook(bytes);
    } catch (e, st) {
      AppLogger.w(
        '[EpubParser] EpubReader.openBook failed ($e); retrying with EpubXmlSanitizer.',
        e,
        st,
      );
      final sanitizedBytes = EpubXmlSanitizer.sanitizeEpubArchiveBytes(bytes);
      return EpubReader.openBook(sanitizedBytes);
    }
  }

  /// Parses raw EPUB binary [bytes] into a fully-unpacked [EpubBook].
  ///
  /// Deprecated: Do not use on initial chapter/book open to prevent eager
  /// decompression of all chapters and images. Use [openBook] and lazy extraction instead.
  @Deprecated('Use openBook for lazy loading without eager decompression')
  static Future<EpubBook> parseBook(Uint8List bytes) async {
    try {
      return await EpubReader.readBook(bytes);
    } catch (e, st) {
      AppLogger.w(
        '[EpubParser] EpubReader.readBook failed ($e); retrying with EpubXmlSanitizer.',
        e,
        st,
      );
      final sanitizedBytes = EpubXmlSanitizer.sanitizeEpubArchiveBytes(bytes);
      return EpubReader.readBook(sanitizedBytes);
    }
  }

  static final RegExp _scriptStyleTagRegex = RegExp(
    r'<(script|style)\b[^>]*>[\s\S]*?</\1>',
    caseSensitive: false,
  );
  static final RegExp _htmlTagRegex = RegExp(r'<[^>]+>');
  static final RegExp _entityRegex = RegExp(r'&(?:#\d+|#x[0-9a-fA-F]+|[a-zA-Z]+);');

  /// Estimates a realistic reading page count from raw HTML chapter strings
  /// using a ~275 words/page density (falling back to ~1500 chars/page).
  static int estimatePageCountFromHtmlContents(Iterable<String> htmlChapters) {
    var totalWords = 0;
    var totalChars = 0;

    for (final html in htmlChapters) {
      if (html.isEmpty) continue;
      final stripped = html
          .replaceAll(_scriptStyleTagRegex, ' ')
          .replaceAll(_htmlTagRegex, ' ')
          .replaceAll(_entityRegex, ' ');

      var inWord = false;
      for (final unit in stripped.codeUnits) {
        final isWs =
            unit == 0x20 ||
            unit == 0x0A ||
            unit == 0x0D ||
            unit == 0x09 ||
            unit == 0x0C ||
            unit == 0xA0;
        if (isWs) {
          inWord = false;
        } else {
          totalChars++;
          if (!inWord) {
            totalWords++;
            inWord = true;
          }
        }
      }
    }

    if (totalWords > 0) {
      return (totalWords / 275).ceil().clamp(1, 100000);
    }
    if (totalChars > 0) {
      return (totalChars / 1500).ceil().clamp(1, 100000);
    }
    return 1;
  }

  /// Extracts standard [DocumentMetadata] from a lazily opened [EpubBookRef].
  static Future<DocumentMetadata> extractMetadataFromRef(
    EpubBookRef bookRef, {
    bool includeCover = true,
  }) async {
    final title = bookRef.Title?.trim();
    final author = bookRef.Author?.trim();

    final spineEntries = await resolveSpineEntries(bookRef);
    final chapterCount = spineEntries.isNotEmpty ? spineEntries.length : 1;

    final htmlChapters = <String>[];
    for (final entry in spineEntries) {
      try {
        final fileRef = entry.fileRef;
        if (fileRef is ArchiveFile) {
          htmlChapters.add(
            utf8.decode(fileRef.content as List<int>, allowMalformed: true),
          );
        } else if (fileRef != null) {
          final content = await (fileRef as dynamic).readContentAsText();
          if (content is String) {
            htmlChapters.add(content);
          }
        }
      } catch (_) {}
    }
    final pageCount = htmlChapters.isNotEmpty
        ? estimatePageCountFromHtmlContents(htmlChapters)
        : chapterCount;

    Uint8List? coverRgba;
    int? coverWidth;
    int? coverHeight;

    if (includeCover) {
      try {
        final cover = await bookRef.readCover();
        if (cover != null) {
          coverWidth = cover.width;
          coverHeight = cover.height;
          coverRgba = Uint8List.fromList(cover.getBytes());
        }
      } catch (_) {}
    }

    return DocumentMetadata(
      title: (title != null && title.isNotEmpty) ? title : null,
      author: (author != null && author.isNotEmpty) ? author : null,
      pageCount: pageCount,
      chapterCount: chapterCount,
      coverRgba: coverRgba,
      coverWidth: coverWidth,
      coverHeight: coverHeight,
    );
  }

  /// Extracts standard [DocumentMetadata] from an [EpubBook].
  static DocumentMetadata extractMetadata(
    EpubBook book, {
    bool includeCover = true,
  }) {
    final title = book.Title?.trim();
    final author = book.Author?.trim();

    final spineHrefs = _resolveSpineHrefsFromSchema(
      book.Schema,
      book.Content?.Html?.keys,
    );
    final chapters = book.Chapters ?? const [];
    final chapterCount = spineHrefs.isNotEmpty
        ? spineHrefs.length
        : (chapters.isNotEmpty ? chapters.length : 1);

    final htmlMap = book.Content?.Html;
    final htmlChapters = <String>[];
    if (htmlMap != null && htmlMap.isNotEmpty) {
      if (spineHrefs.isNotEmpty) {
        for (final href in spineHrefs) {
          final content = htmlMap[href]?.Content;
          if (content != null) htmlChapters.add(content);
        }
      }
      if (htmlChapters.isEmpty) {
        for (final file in htmlMap.values) {
          if (file.Content != null) htmlChapters.add(file.Content!);
        }
      }
    }
    final pageCount = htmlChapters.isNotEmpty
        ? estimatePageCountFromHtmlContents(htmlChapters)
        : chapterCount;

    Uint8List? coverRgba;
    int? coverWidth;
    int? coverHeight;

    if (includeCover && book.CoverImage != null) {
      final cover = book.CoverImage!;
      coverWidth = cover.width;
      coverHeight = cover.height;
      coverRgba = Uint8List.fromList(cover.getBytes());
    }

    return DocumentMetadata(
      title: (title != null && title.isNotEmpty) ? title : null,
      author: (author != null && author.isNotEmpty) ? author : null,
      pageCount: pageCount,
      chapterCount: chapterCount,
      coverRgba: coverRgba,
      coverWidth: coverWidth,
      coverHeight: coverHeight,
    );
  }

  /// Resolves the canonical linear OPF spine entries for [bookRef] in reading order.
  ///
  /// Every resolvable HTML/XHTML `<spine>` `<itemref>` is included regardless of
  /// `linear="no"` so that auxiliary pages and notes remain reachable. Falls back
  /// to depth-first deduplicated TOC files or HTML manifest entries only if the
  /// OPF spine is empty or unresolvable.
  static Future<List<EpubSpineEntry>> resolveSpineEntries(
    EpubBookRef bookRef,
  ) async {
    final spineItems = bookRef.Schema?.Package?.Spine?.Items ?? const [];
    final manifestItems = bookRef.Schema?.Package?.Manifest?.Items ?? const [];
    final contentDir = bookRef.Schema?.ContentDirectoryPath;
    final entries = <EpubSpineEntry>[];

    if (spineItems.isNotEmpty && manifestItems.isNotEmpty) {
      final manifestById = <String, EpubManifestItem>{};
      final manifestByLowerId = <String, EpubManifestItem>{};
      for (final item in manifestItems) {
        final id = item.Id;
        if (id == null) continue;
        manifestById[id] = item;
        manifestByLowerId[id.toLowerCase()] = item;
      }

      for (final spineItem in spineItems) {
        final idRef = spineItem.IdRef;
        if (idRef == null || idRef.isEmpty) continue;
        final manifestItem =
            manifestById[idRef] ?? manifestByLowerId[idRef.toLowerCase()];
        final href = manifestItem?.Href;
        if (href == null || href.isEmpty) continue;

        final fileRef = _resolveHtmlContentFileRef(
          bookRef,
          href,
          contentDir: contentDir,
        );
        if (fileRef == null) continue;

        entries.add(
          EpubSpineEntry(
            chapterIndex: entries.length,
            href: href,
            fileRef: fileRef,
          ),
        );
      }
    }

    if (entries.isNotEmpty) {
      return entries;
    }

    // Fallback for malformed EPUBs without a usable OPF <spine>
    final seenFiles = <dynamic>{};
    final chapters = await _getNavChaptersSafely(bookRef);
    void collectFromChapters(List<EpubChapterRef> list) {
      for (final ch in list) {
        final ref = ch.epubTextContentFileRef;
        if (ref != null && seenFiles.add(ref)) {
          entries.add(
            EpubSpineEntry(
              chapterIndex: entries.length,
              href: ch.ContentFileName ?? ref.FileName ?? '',
              fileRef: ref,
            ),
          );
        }
        if (ch.SubChapters != null && ch.SubChapters!.isNotEmpty) {
          collectFromChapters(ch.SubChapters!);
        }
      }
    }

    collectFromChapters(chapters);
    if (entries.isNotEmpty) {
      return entries;
    }

    final htmlFiles = bookRef.Content?.Html ?? const {};
    for (final entry in htmlFiles.entries) {
      if (seenFiles.add(entry.value)) {
        entries.add(
          EpubSpineEntry(
            chapterIndex: entries.length,
            href: entry.key,
            fileRef: entry.value,
          ),
        );
      }
    }
    return entries;
  }

  static String _normalizeArchiveHref(String rawHref) {
    var clean = rawHref.split('?').first.split('#').first.trim();
    try {
      clean = Uri.decodeFull(clean);
    } catch (_) {}
    clean = clean.replaceAll('\\', '/');
    if (clean.isEmpty) return '';
    var normalized = p.posix.normalize(clean);
    while (normalized.startsWith('./')) {
      normalized = normalized.substring(2);
    }
    while (normalized.startsWith('/')) {
      normalized = normalized.substring(1);
    }
    return normalized == '.' ? '' : normalized;
  }

  static List<String> _buildHrefLookupKeys(
    String rawHref, {
    String? contentDir,
  }) {
    final clean = rawHref.split('?').first.split('#').first.trim();
    String decoded = clean;
    try {
      decoded = Uri.decodeFull(clean);
    } catch (_) {}
    final normalized = _normalizeArchiveHref(rawHref);
    final keys = <String>[
      if (clean.isNotEmpty) clean,
      if (decoded.isNotEmpty) decoded,
      if (normalized.isNotEmpty) normalized,
      if (normalized.isNotEmpty) normalized.toLowerCase(),
    ];

    if (contentDir != null &&
        contentDir.isNotEmpty &&
        normalized.isNotEmpty) {
      final normDir = _normalizeArchiveHref(contentDir);
      if (normDir.isNotEmpty) {
        if (normalized.toLowerCase().startsWith('${normDir.toLowerCase()}/')) {
          final stripped = normalized.substring(normDir.length + 1);
          keys.add(stripped);
          keys.add(stripped.toLowerCase());
        } else {
          final prefixed = p.posix.normalize('$normDir/$normalized');
          keys.add(prefixed);
          keys.add(prefixed.toLowerCase());
        }
      }
    }
    return keys;
  }

  static bool _isTextHtmlRef(dynamic ref, String key) {
    final mime = (ref.ContentMimeType as String?)?.toLowerCase() ?? '';
    if (mime.contains('html') || mime.contains('xml')) return true;
    final ext = p.posix.extension(_normalizeArchiveHref(key)).toLowerCase();
    return ext == '.xhtml' || ext == '.html' || ext == '.htm' || ext == '.xml';
  }

  static dynamic _resolveHtmlContentFileRef(
    EpubBookRef bookRef,
    String rawHref, {
    String? contentDir,
  }) {
    final htmlFiles = bookRef.Content?.Html ?? const {};
    final allFiles = bookRef.Content?.AllFiles ?? const {};
    final candidateKeys = _buildHrefLookupKeys(rawHref, contentDir: contentDir);

    dynamic matchInMap(
      Map<String, dynamic> files, {
      required bool requireText,
    }) {
      if (files.isEmpty) return null;
      for (final key in candidateKeys) {
        final direct = files[key];
        if (direct != null && (!requireText || _isTextHtmlRef(direct, key))) {
          return direct;
        }
      }

      final normalizedTarget = _normalizeArchiveHref(rawHref).toLowerCase();
      final baseTarget = p.posix.basename(normalizedTarget);

      for (final entry in files.entries) {
        if (requireText && !_isTextHtmlRef(entry.value, entry.key)) continue;
        final normKey = _normalizeArchiveHref(entry.key).toLowerCase();
        final normFile = _normalizeArchiveHref(
          entry.value.FileName ?? '',
        ).toLowerCase();
        if (normKey == normalizedTarget ||
            normFile == normalizedTarget ||
            (normalizedTarget.isNotEmpty &&
                (normKey.endsWith('/$normalizedTarget') ||
                    normFile.endsWith('/$normalizedTarget')))) {
          return entry.value;
        }
      }

      if (baseTarget.isNotEmpty) {
        for (final entry in files.entries) {
          if (requireText && !_isTextHtmlRef(entry.value, entry.key)) continue;
          final keyBase = p.posix
              .basename(_normalizeArchiveHref(entry.key))
              .toLowerCase();
          final fileBase = p.posix
              .basename(_normalizeArchiveHref(entry.value.FileName ?? ''))
              .toLowerCase();
          if (keyBase == baseTarget || fileBase == baseTarget) {
            return entry.value;
          }
        }
      }
      return null;
    }

    return matchInMap(htmlFiles, requireText: false) ??
        matchInMap(allFiles, requireText: true);
  }

  static List<String> _resolveSpineHrefsFromSchema(
    EpubSchema? schema,
    Iterable<String>? htmlKeys,
  ) {
    final spineItems = schema?.Package?.Spine?.Items ?? const [];
    final manifestItems = schema?.Package?.Manifest?.Items ?? const [];
    if (spineItems.isEmpty || manifestItems.isEmpty) {
      return htmlKeys?.toList() ?? const [];
    }

    final manifestById = <String, EpubManifestItem>{};
    final manifestByLowerId = <String, EpubManifestItem>{};
    for (final item in manifestItems) {
      final id = item.Id;
      if (id == null) continue;
      manifestById[id] = item;
      manifestByLowerId[id.toLowerCase()] = item;
    }

    final hrefs = <String>[];
    for (final spineItem in spineItems) {
      final idRef = spineItem.IdRef;
      if (idRef == null || idRef.isEmpty) continue;
      final manifestItem =
          manifestById[idRef] ?? manifestByLowerId[idRef.toLowerCase()];
      final href = manifestItem?.Href;
      if (href != null && href.isNotEmpty) {
        hrefs.add(href);
      }
    }
    return hrefs;
  }

  static Map<String, int> _buildSpineIndexLookup(
    Iterable<({int index, String href})> spineItems, {
    String? contentDir,
  }) {
    final lookup = <String, int>{};
    final basenameCounts = <String, int>{};
    final basenameFirstIndex = <String, int>{};

    for (final item in spineItems) {
      for (final key in _buildHrefLookupKeys(item.href, contentDir: contentDir)) {
        lookup.putIfAbsent(key, () => item.index);
      }
      final base = p.posix
          .basename(_normalizeArchiveHref(item.href))
          .toLowerCase();
      if (base.isNotEmpty) {
        basenameCounts[base] = (basenameCounts[base] ?? 0) + 1;
        basenameFirstIndex.putIfAbsent(base, () => item.index);
      }
    }

    // Only register basenames that uniquely identify a single spine item
    for (final entry in basenameCounts.entries) {
      if (entry.value == 1) {
        lookup.putIfAbsent(entry.key, () => basenameFirstIndex[entry.key]!);
      }
    }

    return lookup;
  }

  static int? _resolveSpineIndexForHref(
    String? rawHref,
    Map<String, int> spineLookup, {
    String? contentDir,
  }) {
    if (rawHref == null || rawHref.trim().isEmpty) return null;
    for (final key in _buildHrefLookupKeys(rawHref, contentDir: contentDir)) {
      final idx = spineLookup[key];
      if (idx != null) return idx;
    }
    final base = p.posix.basename(_normalizeArchiveHref(rawHref)).toLowerCase();
    return base.isNotEmpty ? spineLookup[base] : null;
  }

  static Future<List<EpubChapterRef>> _getNavChaptersSafely(
    EpubBookRef bookRef,
  ) async {
    try {
      final chapters = await bookRef.getChapters();
      if (chapters.isNotEmpty) {
        return chapters;
      }
    } catch (_) {
      // Fallback below handles EPUB 3 nav/NCX edge cases where epubx throws.
    }
    return _extractFallbackChapterRefs(bookRef);
  }

  static List<EpubChapterRef> _extractFallbackChapterRefs(
    EpubBookRef bookRef,
  ) {
    final archive = bookRef.EpubArchive();
    final pkg = bookRef.Schema?.Package;
    if (archive == null || pkg == null) return const [];

    final contentDir = bookRef.Schema?.ContentDirectoryPath ?? '';
    final manifestItems = pkg.Manifest?.Items ?? const <EpubManifestItem>[];

    // Prefer EPUB 3 nav document (properties token includes "nav")
    final navItem = manifestItems.firstWhereOrNull((item) {
      final props = item.Properties?.split(RegExp(r'\s+')) ?? const [];
      return props.contains('nav');
    });
    if (navItem?.Href != null) {
      final navPath = _normalizeArchiveHref(
        contentDir.isEmpty ? navItem!.Href! : '$contentDir/${navItem!.Href!}',
      );
      final navFile = _findFileInArchive(archive, navPath);
      if (navFile != null) {
        try {
          final navDir = p.posix.dirname(navPath);
          final doc = EpubXmlSanitizer.parseXmlResilient(
            utf8.decode(navFile.content as List<int>, allowMalformed: true),
          );
          final navEls = doc.findAllElements('nav');
          xml.XmlElement? tocNav;
          for (final nav in navEls) {
            final epubType = nav.attributes
                .firstWhereOrNull((a) => a.name.local == 'type')
                ?.value
                .split(RegExp(r'\s+'));
            if (epubType != null && epubType.contains('toc')) {
              tocNav = nav;
              break;
            }
          }
          tocNav ??= navEls.firstOrNull;
          final rootOl = tocNav?.findElements('ol').firstOrNull;
          if (rootOl != null) {
            return _parseNavOlToChapterRefs(
              rootOl,
              bookRef: bookRef,
              baseDir: navDir == '.' ? '' : navDir,
              contentDir: contentDir,
            );
          }
        } catch (_) {}
      }
    }

    // Fallback to EPUB 2 NCX
    final tocId = pkg.Spine?.TableOfContents;
    final ncxItem = tocId != null && tocId.isNotEmpty
        ? manifestItems.firstWhereOrNull(
            (m) => m.Id?.toLowerCase() == tocId.toLowerCase(),
          )
        : manifestItems.firstWhereOrNull(
            (m) =>
                m.MediaType?.toLowerCase() == 'application/x-dtbncx+xml' ||
                (m.Href?.toLowerCase().endsWith('.ncx') ?? false),
          );
    if (ncxItem?.Href != null) {
      final ncxPath = _normalizeArchiveHref(
        contentDir.isEmpty ? ncxItem!.Href! : '$contentDir/${ncxItem!.Href!}',
      );
      final ncxFile = _findFileInArchive(archive, ncxPath);
      if (ncxFile != null) {
        try {
          final ncxDir = p.posix.dirname(ncxPath);
          final doc = EpubXmlSanitizer.parseXmlResilient(
            utf8.decode(ncxFile.content as List<int>, allowMalformed: true),
          );
          final navMap = doc.findAllElements('navMap').firstOrNull;
          if (navMap != null) {
            return _parseNcxPointsToChapterRefs(
              navMap,
              bookRef: bookRef,
              baseDir: ncxDir == '.' ? '' : ncxDir,
              contentDir: contentDir,
            );
          }
        } catch (_) {}
      }
    }

    return const [];
  }

  static List<EpubChapterRef> _parseNavOlToChapterRefs(
    xml.XmlElement olElement, {
    required EpubBookRef bookRef,
    required String baseDir,
    required String contentDir,
  }) {
    final result = <EpubChapterRef>[];
    for (final li in olElement.childElements.where(
      (e) => e.name.local.toLowerCase() == 'li',
    )) {
      final aEl = li.childElements.firstWhereOrNull(
        (e) => e.name.local.toLowerCase() == 'a',
      );
      final spanEl = li.childElements.firstWhereOrNull(
        (e) => e.name.local.toLowerCase() == 'span',
      );
      final label = (aEl ?? spanEl)?.innerText.trim() ?? '';
      final rawHref = aEl?.getAttribute('href');
      final subOl = li.childElements.firstWhereOrNull(
        (e) => e.name.local.toLowerCase() == 'ol',
      );

      final subChapters = subOl != null
          ? _parseNavOlToChapterRefs(
              subOl,
              bookRef: bookRef,
              baseDir: baseDir,
              contentDir: contentDir,
            )
          : <EpubChapterRef>[];

      if (label.isEmpty && rawHref == null && subChapters.isEmpty) continue;

      String? contentFileName;
      String? anchor;
      dynamic htmlRef;

      if (rawHref != null && rawHref.isNotEmpty) {
        final hashIdx = rawHref.indexOf('#');
        final rawFile = hashIdx == -1 ? rawHref : rawHref.substring(0, hashIdx);
        if (hashIdx != -1 && hashIdx + 1 < rawHref.length) {
          anchor = rawHref.substring(hashIdx + 1);
        }
        final combined = baseDir.isEmpty ? rawFile : '$baseDir/$rawFile';
        contentFileName = _normalizeArchiveHref(combined);
        final resolved = _resolveHtmlContentFileRef(
          bookRef,
          contentFileName,
          contentDir: contentDir,
        );
        if (resolved != null && _isTextHtmlRef(resolved, contentFileName)) {
          htmlRef = resolved;
        }
      }

      final chRef = EpubChapterRef(htmlRef)
        ..Title = label
        ..ContentFileName = contentFileName
        ..Anchor = anchor
        ..SubChapters = subChapters;
      result.add(chRef);
    }
    return result;
  }

  static List<EpubChapterRef> _parseNcxPointsToChapterRefs(
    xml.XmlElement parent, {
    required EpubBookRef bookRef,
    required String baseDir,
    required String contentDir,
  }) {
    final result = <EpubChapterRef>[];
    for (final point in parent.childElements.where(
      (e) => e.name.local.toLowerCase() == 'navpoint',
    )) {
      final label =
          point
              .findElements('navLabel')
              .firstOrNull
              ?.findElements('text')
              .firstOrNull
              ?.innerText
              .trim() ??
          '';
      final src = point.findElements('content').firstOrNull?.getAttribute('src');
      final subChapters = _parseNcxPointsToChapterRefs(
        point,
        bookRef: bookRef,
        baseDir: baseDir,
        contentDir: contentDir,
      );

      String? contentFileName;
      String? anchor;
      dynamic htmlRef;
      if (src != null && src.isNotEmpty) {
        final hashIdx = src.indexOf('#');
        final rawFile = hashIdx == -1 ? src : src.substring(0, hashIdx);
        if (hashIdx != -1 && hashIdx + 1 < src.length) {
          anchor = src.substring(hashIdx + 1);
        }
        final combined = baseDir.isEmpty ? rawFile : '$baseDir/$rawFile';
        contentFileName = _normalizeArchiveHref(combined);
        final resolved = _resolveHtmlContentFileRef(
          bookRef,
          contentFileName,
          contentDir: contentDir,
        );
        if (resolved != null && _isTextHtmlRef(resolved, contentFileName)) {
          htmlRef = resolved;
        }
      }

      final chRef = EpubChapterRef(htmlRef)
        ..Title = label
        ..ContentFileName = contentFileName
        ..Anchor = anchor
        ..SubChapters = subChapters;
      result.add(chRef);
    }
    return result;
  }

  /// Extracts the hierarchical Table of Contents ([TocEntry] list) from an [EpubBookRef].
  static Future<List<TocEntry>> extractTableOfContentsFromRef(
    EpubBookRef bookRef,
  ) async {
    final chapters = await _getNavChaptersSafely(bookRef);
    final spineEntries = await resolveSpineEntries(bookRef);
    final contentDir = bookRef.Schema?.ContentDirectoryPath;
    final spineLookup = _buildSpineIndexLookup(
      spineEntries.map((e) => (index: e.chapterIndex, href: e.href)),
      contentDir: contentDir,
    );

    final entries = <TocEntry>[];
    for (var i = 0; i < chapters.length; i++) {
      entries.add(
        _mapChapterRefToToc(
          chapters[i],
          spineLookup: spineLookup,
          contentDir: contentDir,
          fallbackOrderIndex: i,
        ),
      );
    }

    return entries;
  }

  static TocEntry _mapChapterRefToToc(
    EpubChapterRef chapter, {
    required Map<String, int> spineLookup,
    String? contentDir,
    int fallbackOrderIndex = 0,
  }) {
    final children = <TocEntry>[];
    if (chapter.SubChapters != null) {
      for (var i = 0; i < chapter.SubChapters!.length; i++) {
        children.add(
          _mapChapterRefToToc(
            chapter.SubChapters![i],
            spineLookup: spineLookup,
            contentDir: contentDir,
            fallbackOrderIndex: i,
          ),
        );
      }
    }

    int? resolvedIndex = _resolveSpineIndexForHref(
      chapter.ContentFileName,
      spineLookup,
      contentDir: contentDir,
    );
    if (resolvedIndex == null && children.isNotEmpty) {
      resolvedIndex = children
          .map((c) => c.pageIndex)
          .firstWhereOrNull((idx) => idx >= 0);
    }
    final pageIndex = resolvedIndex ?? -1;

    final rawTitle = chapter.Title?.trim() ?? '';
    final String title = rawTitle.isNotEmpty
        ? rawTitle
        : 'Chapter ${(pageIndex >= 0 ? pageIndex : fallbackOrderIndex) + 1}';

    final fileName = chapter.ContentFileName?.trim();
    final anchor = chapter.Anchor?.trim();
    final String? uri = (fileName != null && fileName.isNotEmpty)
        ? ((anchor != null && anchor.isNotEmpty) ? '$fileName#$anchor' : fileName)
        : null;

    return TocEntry(
      title: title,
      pageIndex: pageIndex,
      uri: uri,
      children: children,
    );
  }

  /// Extracts the hierarchical Table of Contents ([TocEntry] list) from an [EpubBook].
  static List<TocEntry> extractTableOfContents(EpubBook book) {
    final chapters = book.Chapters ?? const [];
    final contentDir = book.Schema?.ContentDirectoryPath;
    final spineHrefs = _resolveSpineHrefsFromSchema(
      book.Schema,
      book.Content?.Html?.keys,
    );
    final spineLookup = _buildSpineIndexLookup([
      for (var i = 0; i < spineHrefs.length; i++)
        (index: i, href: spineHrefs[i]),
    ], contentDir: contentDir);

    final entries = <TocEntry>[];
    for (var i = 0; i < chapters.length; i++) {
      entries.add(
        _mapChapterToToc(
          chapters[i],
          spineLookup: spineLookup,
          contentDir: contentDir,
          fallbackOrderIndex: i,
        ),
      );
    }

    return entries;
  }

  static TocEntry _mapChapterToToc(
    EpubChapter chapter, {
    required Map<String, int> spineLookup,
    String? contentDir,
    int fallbackOrderIndex = 0,
  }) {
    final children = <TocEntry>[];
    if (chapter.SubChapters != null) {
      for (var i = 0; i < chapter.SubChapters!.length; i++) {
        children.add(
          _mapChapterToToc(
            chapter.SubChapters![i],
            spineLookup: spineLookup,
            contentDir: contentDir,
            fallbackOrderIndex: i,
          ),
        );
      }
    }

    int? resolvedIndex = _resolveSpineIndexForHref(
      chapter.ContentFileName,
      spineLookup,
      contentDir: contentDir,
    );
    if (resolvedIndex == null && children.isNotEmpty) {
      resolvedIndex = children
          .map((c) => c.pageIndex)
          .firstWhereOrNull((idx) => idx >= 0);
    }
    final pageIndex = resolvedIndex ?? -1;

    final rawTitle = chapter.Title?.trim() ?? '';
    final String title = rawTitle.isNotEmpty
        ? rawTitle
        : 'Chapter ${(pageIndex >= 0 ? pageIndex : fallbackOrderIndex) + 1}';

    final fileName = chapter.ContentFileName?.trim();
    final anchor = chapter.Anchor?.trim();
    final String? uri = (fileName != null && fileName.isNotEmpty)
        ? ((anchor != null && anchor.isNotEmpty) ? '$fileName#$anchor' : fileName)
        : null;

    return TocEntry(
      title: title,
      pageIndex: pageIndex,
      uri: uri,
      children: children,
    );
  }

  /// Parses the raw [html] of an EPUB chapter into a semantic [DocumentNode] list.
  ///
  /// Embedded images are looked up in [images] or [imageBytes] and decoded directly into [ImageNode]s.
  /// Optional [cssTexts] (alongside inline `<style>` blocks) are scanned for drop-cap rules.
  static List<DocumentNode> parseChapterHtml(
    String html,
    Map<String, EpubByteContentFile>? images, {
    Map<String, List<int>>? imageBytes,
    List<String>? cssTexts,
  }) {
    return parseChapterHtmlWithAnchors(
      html,
      images,
      imageBytes: imageBytes,
      cssTexts: cssTexts,
    ).nodes;
  }

  /// Parses [html] into semantic [DocumentNode]s while recording HTML fragment
  /// `id` / `<a name>` targets mapped to their corresponding node indices.
  static ({List<DocumentNode> nodes, Map<String, int> anchorNodeIndices})
  parseChapterHtmlWithAnchors(
    String html,
    Map<String, EpubByteContentFile>? images, {
    Map<String, List<int>>? imageBytes,
    List<String>? cssTexts,
  }) {
    if (html.trim().isEmpty) {
      return (nodes: const [], anchorNodeIndices: const {});
    }

    final document = html_parser.parse(html);
    final body = document.body ?? document.documentElement;
    if (body == null) {
      return (nodes: const [], anchorNodeIndices: const {});
    }

    final allCss = <String>[
      for (final styleEl in document.querySelectorAll('style'))
        if (styleEl.text.trim().isNotEmpty) styleEl.text,
      ...?cssTexts,
    ];
    final cssRules = _DropCapCssRules.parse(allCss);

    final nodes = <DocumentNode>[];
    final anchorMap = <String, int>{};
    final pendingAnchors = <String>[];
    _walkNodes(
      body,
      nodes,
      images,
      imageBytes: imageBytes,
      cssRules: cssRules,
      anchorMap: anchorMap,
      pendingAnchors: pendingAnchors,
    );
    if (pendingAnchors.isNotEmpty && nodes.isNotEmpty) {
      final lastIndex = nodes.length - 1;
      for (final id in pendingAnchors) {
        anchorMap.putIfAbsent(id, () => lastIndex);
      }
      pendingAnchors.clear();
    }
    _applyOpeningBoldDropCapFallback(nodes);
    return (nodes: nodes, anchorNodeIndices: anchorMap);
  }

  static void _collectDirectAnchorId(
    dom.Element element,
    List<String>? pendingAnchors,
  ) {
    if (pendingAnchors == null) return;
    final id = element.attributes['id']?.trim();
    if (id != null && id.isNotEmpty) {
      pendingAnchors.add(id);
    }
    if (element.localName?.toLowerCase() == 'a') {
      final name = element.attributes['name']?.trim();
      if (name != null && name.isNotEmpty) {
        pendingAnchors.add(name);
      }
    }
  }

  static void _collectDescendantAnchorIds(
    dom.Element element,
    List<String>? pendingAnchors,
  ) {
    if (pendingAnchors == null) return;
    for (final child in element.children) {
      _collectDirectAnchorId(child, pendingAnchors);
      _collectDescendantAnchorIds(child, pendingAnchors);
    }
  }

  static void _emitNodeWithAnchors(
    DocumentNode node,
    List<DocumentNode> out,
    Map<String, int>? anchorMap,
    List<String>? pendingAnchors,
  ) {
    final index = out.length;
    out.add(node);
    if (anchorMap != null &&
        pendingAnchors != null &&
        pendingAnchors.isNotEmpty) {
      for (final id in pendingAnchors) {
        anchorMap.putIfAbsent(id, () => index);
      }
      pendingAnchors.clear();
    }
  }

  static bool _hasImage(dom.Element element) {
    final tag = element.localName?.toLowerCase() ?? '';
    if (tag == 'img' || tag == 'image' || tag == 'svg') return true;
    return element.querySelector('img, image, svg') != null;
  }

  static ImageNode? _tryExtractImageNode(
    dom.Element element,
    Map<String, EpubByteContentFile>? images, {
    Map<String, List<int>>? imageBytes,
  }) {
    final tag = element.localName?.toLowerCase() ?? '';
    if (tag == 'img') {
      final src = element.attributes['src'];
      final alt = element.attributes['alt'] ?? '';
      final bytes = resolveImageBytes(src, images, imageBytes: imageBytes);
      if (bytes != null) {
        return ImageNode(bytes, alt);
      }
    } else if (tag == 'image' || tag == 'svg') {
      final src =
          element.attributes['href'] ??
          element.attributes['xlink:href'] ??
          element.querySelector('image')?.attributes['xlink:href'] ??
          element.querySelector('image')?.attributes['href'];
      final alt = element.attributes['alt'] ?? '';
      final bytes = resolveImageBytes(src, images, imageBytes: imageBytes);
      if (bytes != null) {
        return ImageNode(bytes, alt);
      }
    }
    return null;
  }

  static void _walkMixedContainer(
    dom.Element container,
    List<DocumentNode> out,
    Map<String, EpubByteContentFile>? images, {
    Map<String, List<int>>? imageBytes,
    _DropCapCssRules cssRules = _DropCapCssRules.empty,
    bool isLi = false,
    Map<String, int>? anchorMap,
    List<String>? pendingAnchors,
  }) {
    final currentSegments = <TextSegment>[];
    bool isFirstParagraph = true;

    void flushSegments() {
      if (currentSegments.isEmpty) return;
      final cleaned = _cleanAndMergeSegments(currentSegments);
      currentSegments.clear();
      if (cleaned.isNotEmpty) {
        final node = (isLi && isFirstParagraph)
            ? ParagraphNode([const TextSegment('• '), ...cleaned])
            : ParagraphNode(cleaned);
        if (isLi && isFirstParagraph) {
          isFirstParagraph = false;
        }
        _emitNodeWithAnchors(node, out, anchorMap, pendingAnchors);
      }
    }

    void process(
      dom.Node current, {
      bool isBold = false,
      bool isItalic = false,
      bool isDropCap = false,
      String? href,
    }) {
      if (current is dom.Text) {
        final normalized = current.text.replaceAll(RegExp(r'\s+'), ' ');
        if (normalized.isNotEmpty) {
          currentSegments.add(
            TextSegment(
              normalized,
              isBold: isBold,
              isItalic: isItalic,
              isDropCap: isDropCap,
              href: href,
            ),
          );
        }
        return;
      }

      if (current is! dom.Element) return;

      _collectDirectAnchorId(current, pendingAnchors);
      final tag = current.localName?.toLowerCase() ?? '';

      // Direct image element
      if (tag == 'img' || tag == 'image' || tag == 'svg') {
        final img = _tryExtractImageNode(
          current,
          images,
          imageBytes: imageBytes,
        );
        if (img != null) {
          flushSegments();
          _emitNodeWithAnchors(img, out, anchorMap, pendingAnchors);
        }
        return;
      }

      if (tag == 'br') {
        currentSegments.add(
          TextSegment('\n', isBold: isBold, isItalic: isItalic, href: href),
        );
        return;
      }

      // Check styling on current element
      final style = current.attributes['style']?.toLowerCase() ?? '';
      final childBold =
          isBold ||
          tag == 'b' ||
          tag == 'strong' ||
          style.contains('font-weight: bold') ||
          style.contains('font-weight:bold') ||
          style.contains('font-weight: 700') ||
          style.contains('font-weight:700');

      final childItalic =
          isItalic ||
          tag == 'i' ||
          tag == 'em' ||
          tag == 'cite' ||
          tag == 'dfn' ||
          style.contains('font-style: italic') ||
          style.contains('font-style:italic');

      final childDropCap =
          isDropCap || _isDropCapInlineElement(current, cssRules);

      final childHref =
          href ?? (tag == 'a' ? current.attributes['href'] : null);

      final hasImg = _hasImage(current);

      if (!hasImg) {
        // If this child is a block-level element (e.g. nested <p>, <h1-6>, <div>, <figcaption>)
        if (_blockTags.contains(tag) && tag != 'span' && tag != 'a') {
          flushSegments();
          _walkNodes(
            current,
            out,
            images,
            imageBytes: imageBytes,
            cssRules: cssRules,
            anchorMap: anchorMap,
            pendingAnchors: pendingAnchors,
          );
        } else {
          // Inline element without images (e.g. <span>, <b>, <i>, <a>)
          _collectDescendantAnchorIds(current, pendingAnchors);
          final segs = _extractSegments(
            current,
            isBold: childBold,
            isItalic: childItalic,
            isDropCap: childDropCap,
            href: childHref,
            cssRules: cssRules,
          );
          currentSegments.addAll(segs);
        }
      } else {
        // Child contains an image (e.g. <a><img/></a>, <figure><img/><figcaption></figure>, <div>...<img/>...</div>)
        // If this child is a block element, flush preceding segments
        if (_blockTags.contains(tag) && tag != 'span' && tag != 'a') {
          flushSegments();
        }
        // Walk into its children
        for (final child in current.nodes) {
          process(
            child,
            isBold: childBold,
            isItalic: childItalic,
            isDropCap: childDropCap,
            href: childHref,
          );
        }
      }
    }

    for (final child in container.nodes) {
      process(child);
    }

    flushSegments();
  }

  static void _walkNodes(
    dom.Node node,
    List<DocumentNode> out,
    Map<String, EpubByteContentFile>? images, {
    Map<String, List<int>>? imageBytes,
    _DropCapCssRules cssRules = _DropCapCssRules.empty,
    Map<String, int>? anchorMap,
    List<String>? pendingAnchors,
  }) {
    if (node is dom.Text) {
      final text = node.text.trim();
      if (text.isNotEmpty) {
        _emitNodeWithAnchors(
          ParagraphNode([TextSegment(text)]),
          out,
          anchorMap,
          pendingAnchors,
        );
      }
      return;
    }

    if (node is! dom.Element) return;

    _collectDirectAnchorId(node, pendingAnchors);
    final tag = node.localName?.toLowerCase() ?? '';

    // Document root containers
    if (tag == 'body' || tag == 'html') {
      for (final child in node.nodes) {
        _walkNodes(
          child,
          out,
          images,
          imageBytes: imageBytes,
          cssRules: cssRules,
          anchorMap: anchorMap,
          pendingAnchors: pendingAnchors,
        );
      }
      return;
    }

    // Standard Image tag
    if (tag == 'img') {
      final img = _tryExtractImageNode(node, images, imageBytes: imageBytes);
      if (img != null) {
        _emitNodeWithAnchors(img, out, anchorMap, pendingAnchors);
      }
      return;
    }

    // SVG Embedded Image tag
    if (tag == 'image' || tag == 'svg') {
      final img = _tryExtractImageNode(node, images, imageBytes: imageBytes);
      if (img != null) {
        _emitNodeWithAnchors(img, out, anchorMap, pendingAnchors);
      }
      return;
    }

    // Headings (h1 - h6)
    if (RegExp(r'^h[1-6]$').hasMatch(tag)) {
      if (_hasImage(node)) {
        _walkMixedContainer(
          node,
          out,
          images,
          imageBytes: imageBytes,
          cssRules: cssRules,
          anchorMap: anchorMap,
          pendingAnchors: pendingAnchors,
        );
      } else {
        _collectDescendantAnchorIds(node, pendingAnchors);
        final level = int.tryParse(tag[1]) ?? 1;
        final segments = _extractSegments(node, cssRules: cssRules);
        if (segments.isNotEmpty) {
          _emitNodeWithAnchors(
            HeadingNode(level, segments),
            out,
            anchorMap,
            pendingAnchors,
          );
        }
      }
      return;
    }

    // Check if element contains any image tags (e.g. <p>, <blockquote>, <li>, <figure>, <div>)
    if (_hasImage(node)) {
      _walkMixedContainer(
        node,
        out,
        images,
        imageBytes: imageBytes,
        cssRules: cssRules,
        isLi: tag == 'li',
        anchorMap: anchorMap,
        pendingAnchors: pendingAnchors,
      );
      return;
    }

    // Paragraph or Blockquote (without images)
    if (tag == 'p' || tag == 'blockquote') {
      _collectDescendantAnchorIds(node, pendingAnchors);
      final segments = _extractSegments(node, cssRules: cssRules);
      if (segments.isNotEmpty) {
        final finalSegments = _maybeApplyParagraphDropCap(
          node,
          segments,
          out: out,
          cssRules: cssRules,
        );
        _emitNodeWithAnchors(
          ParagraphNode(finalSegments),
          out,
          anchorMap,
          pendingAnchors,
        );
      }
      return;
    }

    // List item (li) (without images)
    if (tag == 'li') {
      _collectDescendantAnchorIds(node, pendingAnchors);
      final segments = _extractSegments(node, cssRules: cssRules);
      if (segments.isNotEmpty) {
        _emitNodeWithAnchors(
          ParagraphNode([const TextSegment('• '), ...segments]),
          out,
          anchorMap,
          pendingAnchors,
        );
      }
      return;
    }

    // Check if container element has block-level children
    final hasBlockChildren = node.children.any(
      (c) => _blockTags.contains(c.localName?.toLowerCase()),
    );

    if (hasBlockChildren) {
      for (final child in node.nodes) {
        _walkNodes(
          child,
          out,
          images,
          imageBytes: imageBytes,
          cssRules: cssRules,
          anchorMap: anchorMap,
          pendingAnchors: pendingAnchors,
        );
      }
    } else {
      // Leaf container without block children (e.g. <div>text</div>)
      _collectDescendantAnchorIds(node, pendingAnchors);
      final segments = _extractSegments(node, cssRules: cssRules);
      if (segments.isNotEmpty) {
        final finalSegments = _maybeApplyParagraphDropCap(
          node,
          segments,
          out: out,
          cssRules: cssRules,
        );
        _emitNodeWithAnchors(
          ParagraphNode(finalSegments),
          out,
          anchorMap,
          pendingAnchors,
        );
      }
    }
  }

  /// Cleans whitespace and merges consecutive identical segments.
  static List<TextSegment> _cleanAndMergeSegments(
    List<TextSegment> rawSegments,
  ) {
    if (rawSegments.isEmpty) return const [];

    final list = List<TextSegment>.from(rawSegments);

    // Remove empty segments
    list.removeWhere((s) => s.text.isEmpty);
    if (list.isEmpty) return const [];

    // Trim leading whitespace from first segment(s)
    while (list.isNotEmpty) {
      final first = list.first;
      final trimmed = first.text.replaceFirst(RegExp(r'^\s+'), '');
      if (trimmed.isEmpty) {
        list.removeAt(0);
      } else {
        if (trimmed != first.text) {
          list[0] = TextSegment(
            trimmed,
            isBold: first.isBold,
            isItalic: first.isItalic,
            isDropCap: first.isDropCap,
            href: first.href,
          );
        }
        break;
      }
    }

    if (list.isEmpty) return const [];

    // Trim trailing whitespace from last segment(s)
    while (list.isNotEmpty) {
      final last = list.last;
      final trimmed = last.text.replaceFirst(RegExp(r'\s+$'), '');
      if (trimmed.isEmpty) {
        list.removeLast();
      } else {
        if (trimmed != last.text) {
          list[list.length - 1] = TextSegment(
            trimmed,
            isBold: last.isBold,
            isItalic: last.isItalic,
            isDropCap: last.isDropCap,
            href: last.href,
          );
        }
        break;
      }
    }

    // Merge consecutive segments with identical styling
    final merged = <TextSegment>[];
    for (final seg in list) {
      if (seg.text.isEmpty) continue;
      if (merged.isNotEmpty &&
          merged.last.isBold == seg.isBold &&
          merged.last.isItalic == seg.isItalic &&
          merged.last.isDropCap == seg.isDropCap &&
          merged.last.href == seg.href) {
        final prev = merged.removeLast();
        merged.add(
          TextSegment(
            '${prev.text}${seg.text}',
            isBold: seg.isBold,
            isItalic: seg.isItalic,
            isDropCap: seg.isDropCap,
            href: seg.href,
          ),
        );
      } else {
        merged.add(seg);
      }
    }

    return merged;
  }

  /// Extracts styled [TextSegment]s recursively from [node].
  static List<TextSegment> _extractSegments(
    dom.Node node, {
    bool isBold = false,
    bool isItalic = false,
    bool isDropCap = false,
    String? href,
    _DropCapCssRules cssRules = _DropCapCssRules.empty,
  }) {
    final rawSegments = <TextSegment>[];

    void collect(
      dom.Node current, {
      required bool b,
      required bool i,
      required bool dc,
      required String? h,
    }) {
      for (final child in current.nodes) {
        if (child is dom.Text) {
          final normalized = child.text.replaceAll(RegExp(r'\s+'), ' ');
          if (normalized.isNotEmpty) {
            rawSegments.add(
              TextSegment(
                normalized,
                isBold: b,
                isItalic: i,
                isDropCap: dc,
                href: h,
              ),
            );
          }
        } else if (child is dom.Element) {
          final tag = child.localName?.toLowerCase() ?? '';
          if (tag == 'br') {
            rawSegments.add(TextSegment('\n', isBold: b, isItalic: i, href: h));
            continue;
          }

          final style = child.attributes['style']?.toLowerCase() ?? '';
          final childBold =
              b ||
              tag == 'b' ||
              tag == 'strong' ||
              style.contains('font-weight: bold') ||
              style.contains('font-weight:bold') ||
              style.contains('font-weight: 700') ||
              style.contains('font-weight:700');

          final childItalic =
              i ||
              tag == 'i' ||
              tag == 'em' ||
              tag == 'cite' ||
              tag == 'dfn' ||
              style.contains('font-style: italic') ||
              style.contains('font-style:italic');

          final childDropCap = dc || _isDropCapInlineElement(child, cssRules);

          final childHref = h ?? (tag == 'a' ? child.attributes['href'] : null);

          collect(
            child,
            b: childBold,
            i: childItalic,
            dc: childDropCap,
            h: childHref,
          );
        }
      }
    }

    collect(node, b: isBold, i: isItalic, dc: isDropCap, h: href);

    return _cleanAndMergeSegments(rawSegments);
  }

  static final RegExp _semanticDropCapClassRegex = RegExp(
    r'^(?:drop[-_]?caps?|initial[-_]?caps?|first[-_]?letter|lettrine|big[-_]?cap|cap[-_]?drop)$',
    caseSensitive: false,
  );

  static bool _hasSemanticDropCapClass(dom.Element element) {
    for (final cls in element.classes) {
      if (_semanticDropCapClassRegex.hasMatch(cls.trim())) {
        return true;
      }
    }
    return false;
  }

  static bool _isDropCapInlineElement(
    dom.Element element,
    _DropCapCssRules cssRules,
  ) {
    final trimmed = element.text.trim();
    if (trimmed.isEmpty ||
        trimmed.length > 3 ||
        !RegExp(r'\p{L}', unicode: true).hasMatch(trimmed)) {
      return false;
    }

    if (_hasSemanticDropCapClass(element)) return true;

    for (final cls in element.classes) {
      if (cssRules.dropCapClasses.contains(cls.trim())) {
        return true;
      }
    }

    final inlineStyle = element.attributes['style']?.toLowerCase() ?? '';
    return _DropCapCssRules.hasDropCapDeclarations(inlineStyle);
  }

  static List<TextSegment> _maybeApplyParagraphDropCap(
    dom.Element element,
    List<TextSegment> segments, {
    required List<DocumentNode> out,
    required _DropCapCssRules cssRules,
  }) {
    if (segments.isEmpty || segments.any((s) => s.isDropCap)) {
      return segments;
    }

    final isFirstParagraph = !out.any((n) => n is ParagraphNode);
    final isAfterHeading = out.isNotEmpty && out.last is HeadingNode;

    final matchesBlockDropCap =
        _hasSemanticDropCapClass(element) ||
        cssRules.matchesFirstLetter(
          element,
          isFirstParagraph: isFirstParagraph,
          isAfterHeading: isAfterHeading,
        );

    if (!matchesBlockDropCap) return segments;

    return _promoteLeadingGlyphToDropCap(segments);
  }

  static List<TextSegment> _promoteLeadingGlyphToDropCap(
    List<TextSegment> segments,
  ) {
    if (segments.isEmpty) return segments;
    final first = segments.first;
    final match = RegExp(
      r'''^(["“‘'(\[«]?\p{L})''',
      unicode: true,
    ).firstMatch(first.text);
    if (match == null) return segments;

    final glyph = match.group(1)!;
    final rest = first.text.substring(glyph.length);

    return [
      TextSegment(
        glyph,
        isBold: first.isBold,
        isItalic: first.isItalic,
        isDropCap: true,
        href: first.href,
      ),
      if (rest.isNotEmpty)
        TextSegment(
          rest,
          isBold: first.isBold,
          isItalic: first.isItalic,
          href: first.href,
        ),
      ...segments.skip(1),
    ];
  }

  static void _applyOpeningBoldDropCapFallback(List<DocumentNode> nodes) {
    for (var i = 0; i < nodes.length; i++) {
      final node = nodes[i];
      if (node is! ParagraphNode) continue;

      // Only inspect the chapter's first text-bearing paragraph.
      if (!node.hasDropCap && node.segments.length >= 2) {
        final first = node.segments[0];
        final second = node.segments[1];
        if (first.isBold &&
            RegExp(
              r'''^["“‘'(\[«]?\p{L}$''',
              unicode: true,
            ).hasMatch(first.text) &&
            RegExp(r'^\p{L}', unicode: true).hasMatch(second.text)) {
          nodes[i] = ParagraphNode([
            TextSegment(
              first.text,
              isBold: first.isBold,
              isItalic: first.isItalic,
              isDropCap: true,
              href: first.href,
            ),
            ...node.segments.skip(1),
          ]);
        }
      }
      break;
    }
  }

  /// Resolves image binary bytes for a given [src] reference from [images] or [imageBytes].
  static Uint8List? resolveImageBytes(
    String? src,
    Map<String, EpubByteContentFile>? images, {
    Map<String, List<int>>? imageBytes,
  }) {
    if (src == null || src.trim().isEmpty) return null;
    final cleanSrc = src.split('?').first.split('#').first.trim();
    final decoded = Uri.decodeFull(cleanSrc);
    final lowerDecoded = decoded.toLowerCase();
    final base = p.basename(decoded);
    final lowerBase = base.toLowerCase();

    if (imageBytes != null && imageBytes.isNotEmpty) {
      if (imageBytes.containsKey(cleanSrc)) {
        return Uint8List.fromList(imageBytes[cleanSrc]!);
      }
      if (imageBytes.containsKey(decoded)) {
        return Uint8List.fromList(imageBytes[decoded]!);
      }
      for (final entry in imageBytes.entries) {
        if (entry.key.toLowerCase() == lowerDecoded) {
          return Uint8List.fromList(entry.value);
        }
      }

      final normalized = p.normalize(decoded).replaceAll(r'\', '/');
      final lowerNormalized = normalized.toLowerCase();
      for (final entry in imageBytes.entries) {
        final key = p.normalize(entry.key).replaceAll(r'\', '/');
        final lowerKey = key.toLowerCase();
        if (key == normalized ||
            key.endsWith('/$normalized') ||
            lowerKey == lowerNormalized ||
            lowerKey.endsWith('/$lowerNormalized')) {
          return Uint8List.fromList(entry.value);
        }
      }

      for (final entry in imageBytes.entries) {
        final entryBase = p.basename(entry.key);
        if (entryBase == base || entryBase.toLowerCase() == lowerBase) {
          return Uint8List.fromList(entry.value);
        }
      }
    }

    if (images == null || images.isEmpty) return null;

    // 1. Exact key match (exact & case-insensitive)
    if (images.containsKey(cleanSrc)) {
      final c = images[cleanSrc]!.Content;
      if (c != null) return Uint8List.fromList(c);
    }
    if (images.containsKey(decoded)) {
      final c = images[decoded]!.Content;
      if (c != null) return Uint8List.fromList(c);
    }
    for (final entry in images.entries) {
      if (entry.key.toLowerCase() == lowerDecoded) {
        final c = entry.value.Content;
        if (c != null) return Uint8List.fromList(c);
      }
    }

    // 2. Normalized path suffix match (exact & case-insensitive)
    final normalized = p.normalize(decoded).replaceAll(r'\', '/');
    final lowerNormalized = normalized.toLowerCase();
    for (final entry in images.entries) {
      final key = p.normalize(entry.key).replaceAll(r'\', '/');
      final lowerKey = key.toLowerCase();
      if (key == normalized ||
          key.endsWith('/$normalized') ||
          lowerKey == lowerNormalized ||
          lowerKey.endsWith('/$lowerNormalized')) {
        final c = entry.value.Content;
        if (c != null) return Uint8List.fromList(c);
      }
    }

    // 3. Basename fallback match (exact & case-insensitive)
    for (final entry in images.entries) {
      final entryBase = p.basename(entry.key);
      if (entryBase == base || entryBase.toLowerCase() == lowerBase) {
        final c = entry.value.Content;
        if (c != null) return Uint8List.fromList(c);
      }
    }

    return null;
  }
}

class _DropCapCssRules {
  const _DropCapCssRules({
    required this.dropCapClasses,
    required this.firstLetterSelectors,
  });

  static const _DropCapCssRules empty = _DropCapCssRules(
    dropCapClasses: <String>{},
    firstLetterSelectors: <String>[],
  );

  final Set<String> dropCapClasses;
  final List<String> firstLetterSelectors;

  static final RegExp _commentRegex = RegExp(r'/\*[\s\S]*?\*/');
  static final RegExp _ruleRegex = RegExp(r'([^{}@]+)\{([^{}]+)\}');
  static final RegExp _floatLeftRegex = RegExp(
    r'\bfloat\s*:\s*left\b',
    caseSensitive: false,
  );
  static final RegExp _initialLetterRegex = RegExp(
    r'\binitial-letter\s*:',
    caseSensitive: false,
  );
  static final RegExp _fontSizeRegex = RegExp(
    r'\bfont-size\s*:\s*([0-9]+(?:\.[0-9]+)?)\s*(em|rem|%|pt|px)\b',
    caseSensitive: false,
  );

  static bool hasDropCapDeclarations(String declarations) {
    if (declarations.isEmpty) return false;
    if (_floatLeftRegex.hasMatch(declarations) ||
        _initialLetterRegex.hasMatch(declarations)) {
      return true;
    }
    for (final m in _fontSizeRegex.allMatches(declarations)) {
      final value = double.tryParse(m.group(1) ?? '');
      final unit = m.group(2)?.toLowerCase();
      if (value == null || unit == null) continue;
      if ((unit == 'em' || unit == 'rem') && value >= 1.5) return true;
      if (unit == '%' && value >= 150.0) return true;
      if (unit == 'pt' && value >= 22.0) return true;
      if (unit == 'px' && value >= 26.0) return true;
    }
    return false;
  }

  static _DropCapCssRules parse(List<String> cssTexts) {
    if (cssTexts.isEmpty) return empty;
    final classes = <String>{};
    final firstLetters = <String>[];

    for (final rawCss in cssTexts) {
      if (rawCss.trim().isEmpty) continue;
      final stripped = rawCss.replaceAll(_commentRegex, ' ');
      for (final m in _ruleRegex.allMatches(stripped)) {
        final selectorGroup = m.group(1)?.trim() ?? '';
        final declarations = m.group(2)?.toLowerCase() ?? '';
        if (selectorGroup.isEmpty || !hasDropCapDeclarations(declarations)) {
          continue;
        }

        for (final rawSel in selectorGroup.split(',')) {
          final sel = rawSel.trim();
          if (sel.isEmpty) continue;
          final firstLetterMatch = RegExp(
            r'^(.+?)::?first-letter$',
            caseSensitive: false,
          ).firstMatch(sel);
          if (firstLetterMatch != null) {
            final baseSel = firstLetterMatch.group(1)?.trim();
            if (baseSel != null && baseSel.isNotEmpty) {
              firstLetters.add(baseSel);
            }
            continue;
          }

          final rightmost = sel.split(RegExp(r'[\s>+~]+')).last;
          for (final cm in RegExp(
            r'\.([A-Za-z0-9_-]+)',
          ).allMatches(rightmost)) {
            final cls = cm.group(1);
            if (cls != null && cls.isNotEmpty) {
              classes.add(cls);
            }
          }
        }
      }
    }

    if (classes.isEmpty && firstLetters.isEmpty) return empty;
    return _DropCapCssRules(
      dropCapClasses: classes,
      firstLetterSelectors: firstLetters,
    );
  }

  bool matchesFirstLetter(
    dom.Element element, {
    required bool isFirstParagraph,
    required bool isAfterHeading,
  }) {
    if (firstLetterSelectors.isEmpty) return false;
    final elTag = element.localName?.toLowerCase() ?? '';
    final elId = element.attributes['id']?.trim() ?? '';
    final elClasses = element.classes;

    for (final rawSel in firstLetterSelectors) {
      var sel = rawSel.trim();
      var requiresAfterHeading = false;
      if (sel.contains('+')) {
        final parts = sel.split('+');
        final prevPart = parts[parts.length - 2].trim().toLowerCase();
        if (RegExp(r'^h[1-6]\b').hasMatch(prevPart)) {
          requiresAfterHeading = true;
        }
        sel = parts.last.trim();
      } else if (sel.contains('>') || sel.contains(' ')) {
        sel = sel.split(RegExp(r'[\s>]+')).last.trim();
      }

      if (requiresAfterHeading && !isAfterHeading) continue;

      final requiresFirst =
          sel.contains(':first-of-type') || sel.contains(':first-child');
      if (requiresFirst && !isFirstParagraph) continue;

      sel = sel.replaceAll(RegExp(r':[A-Za-z-]+(?:\([^)]*\))?'), '').trim();
      if (sel.isEmpty) continue;

      final tagMatch = RegExp(r'^([A-Za-z0-9*]+)').firstMatch(sel);
      if (tagMatch != null) {
        final targetTag = tagMatch.group(1)!.toLowerCase();
        if (targetTag != '*' && targetTag != elTag) continue;
      }

      final idMatch = RegExp(r'#([A-Za-z0-9_-]+)').firstMatch(sel);
      if (idMatch != null && idMatch.group(1) != elId) continue;

      var allClassesMatch = true;
      for (final cm in RegExp(r'\.([A-Za-z0-9_-]+)').allMatches(sel)) {
        final reqCls = cm.group(1)!;
        if (!elClasses.contains(reqCls)) {
          allClassesMatch = false;
          break;
        }
      }
      if (allClassesMatch) return true;
    }

    return false;
  }
}
