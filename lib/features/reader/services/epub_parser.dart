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

import '../models/document_models.dart';
import 'document_extractor.dart';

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
        final doc = xml.XmlDocument.parse(containerContent);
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
      opfDoc = xml.XmlDocument.parse(opfContent);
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
  static Future<EpubBookRef> openBook(Uint8List bytes) {
    return EpubReader.openBook(bytes);
  }

  /// Parses raw EPUB binary [bytes] into a fully-unpacked [EpubBook].
  ///
  /// Deprecated: Do not use on initial chapter/book open to prevent eager
  /// decompression of all chapters and images. Use [openBook] and lazy extraction instead.
  @Deprecated('Use openBook for lazy loading without eager decompression')
  static Future<EpubBook> parseBook(Uint8List bytes) {
    return EpubReader.readBook(bytes);
  }

  /// Extracts standard [DocumentMetadata] from a lazily opened [EpubBookRef].
  static Future<DocumentMetadata> extractMetadataFromRef(
    EpubBookRef bookRef, {
    bool includeCover = true,
  }) async {
    final title = bookRef.Title?.trim();
    final author = bookRef.Author?.trim();

    final chapters = await bookRef.getChapters();
    final spineCount = bookRef.Schema?.Package?.Spine?.Items?.length ?? 0;
    final pageCount = chapters.isNotEmpty
        ? chapters.length
        : (spineCount > 0 ? spineCount : 1);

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

    final chapters = book.Chapters ?? const [];
    final spineCount = book.Schema?.Package?.Spine?.Items?.length ?? 0;
    final pageCount = chapters.isNotEmpty
        ? chapters.length
        : (spineCount > 0 ? spineCount : 1);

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
      coverRgba: coverRgba,
      coverWidth: coverWidth,
      coverHeight: coverHeight,
    );
  }

  /// Extracts the hierarchical Table of Contents ([TocEntry] list) from an [EpubBookRef].
  static Future<List<TocEntry>> extractTableOfContentsFromRef(
    EpubBookRef bookRef,
  ) async {
    final chapters = await bookRef.getChapters();
    final entries = <TocEntry>[];

    for (var i = 0; i < chapters.length; i++) {
      entries.add(_mapChapterRefToToc(chapters[i], i));
    }

    return entries;
  }

  static TocEntry _mapChapterRefToToc(
    EpubChapterRef chapter,
    int chapterIndex,
  ) {
    final children = <TocEntry>[];
    if (chapter.SubChapters != null) {
      for (final sub in chapter.SubChapters!) {
        children.add(_mapChapterRefToToc(sub, chapterIndex));
      }
    }

    final rawTitle = chapter.Title?.trim() ?? '';
    final String title = rawTitle.isNotEmpty
        ? rawTitle
        : 'Chapter ${chapterIndex + 1}';

    return TocEntry(
      title: title,
      pageIndex: chapterIndex,
      uri: chapter.ContentFileName,
      children: children,
    );
  }

  /// Extracts the hierarchical Table of Contents ([TocEntry] list) from an [EpubBook].
  static List<TocEntry> extractTableOfContents(EpubBook book) {
    final chapters = book.Chapters ?? const [];
    final entries = <TocEntry>[];

    for (var i = 0; i < chapters.length; i++) {
      entries.add(_mapChapterToToc(chapters[i], i));
    }

    return entries;
  }

  static TocEntry _mapChapterToToc(EpubChapter chapter, int chapterIndex) {
    final children = <TocEntry>[];
    if (chapter.SubChapters != null) {
      for (final sub in chapter.SubChapters!) {
        children.add(_mapChapterToToc(sub, chapterIndex));
      }
    }

    final rawTitle = chapter.Title?.trim() ?? '';
    final String title = rawTitle.isNotEmpty
        ? rawTitle
        : 'Chapter ${chapterIndex + 1}';

    return TocEntry(
      title: title,
      pageIndex: chapterIndex,
      uri: chapter.ContentFileName,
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
    if (html.trim().isEmpty) return const [];

    final document = html_parser.parse(html);
    final body = document.body ?? document.documentElement;
    if (body == null) return const [];

    final allCss = <String>[
      for (final styleEl in document.querySelectorAll('style'))
        if (styleEl.text.trim().isNotEmpty) styleEl.text,
      ...?cssTexts,
    ];
    final cssRules = _DropCapCssRules.parse(allCss);

    final nodes = <DocumentNode>[];
    _walkNodes(body, nodes, images, imageBytes: imageBytes, cssRules: cssRules);
    _applyOpeningBoldDropCapFallback(nodes);
    return nodes;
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
  }) {
    final currentSegments = <TextSegment>[];
    bool isFirstParagraph = true;

    void flushSegments() {
      if (currentSegments.isEmpty) return;
      final cleaned = _cleanAndMergeSegments(currentSegments);
      currentSegments.clear();
      if (cleaned.isNotEmpty) {
        if (isLi && isFirstParagraph) {
          out.add(ParagraphNode([const TextSegment('• '), ...cleaned]));
          isFirstParagraph = false;
        } else {
          out.add(ParagraphNode(cleaned));
        }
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
          out.add(img);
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
          );
        } else {
          // Inline element without images (e.g. <span>, <b>, <i>, <a>)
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
  }) {
    if (node is dom.Text) {
      final text = node.text.trim();
      if (text.isNotEmpty) {
        out.add(ParagraphNode([TextSegment(text)]));
      }
      return;
    }

    if (node is! dom.Element) return;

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
        );
      }
      return;
    }

    // Standard Image tag
    if (tag == 'img') {
      final img = _tryExtractImageNode(node, images, imageBytes: imageBytes);
      if (img != null) {
        out.add(img);
      }
      return;
    }

    // SVG Embedded Image tag
    if (tag == 'image' || tag == 'svg') {
      final img = _tryExtractImageNode(node, images, imageBytes: imageBytes);
      if (img != null) {
        out.add(img);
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
        );
      } else {
        final level = int.tryParse(tag[1]) ?? 1;
        final segments = _extractSegments(node, cssRules: cssRules);
        if (segments.isNotEmpty) {
          out.add(HeadingNode(level, segments));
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
      );
      return;
    }

    // Paragraph or Blockquote (without images)
    if (tag == 'p' || tag == 'blockquote') {
      final segments = _extractSegments(node, cssRules: cssRules);
      if (segments.isNotEmpty) {
        final finalSegments = _maybeApplyParagraphDropCap(
          node,
          segments,
          out: out,
          cssRules: cssRules,
        );
        out.add(ParagraphNode(finalSegments));
      }
      return;
    }

    // List item (li) (without images)
    if (tag == 'li') {
      final segments = _extractSegments(node, cssRules: cssRules);
      if (segments.isNotEmpty) {
        out.add(ParagraphNode([const TextSegment('• '), ...segments]));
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
        );
      }
    } else {
      // Leaf container without block children (e.g. <div>text</div>)
      final segments = _extractSegments(node, cssRules: cssRules);
      if (segments.isNotEmpty) {
        final finalSegments = _maybeApplyParagraphDropCap(
          node,
          segments,
          out: out,
          cssRules: cssRules,
        );
        out.add(ParagraphNode(finalSegments));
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
