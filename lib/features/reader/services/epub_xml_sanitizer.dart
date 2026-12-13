import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart' as xml;

/// Sanitizes real-world EPUB XML/XHTML documents (such as Project Gutenberg EPUBs)
/// that contain BOMs, leading whitespace, DOCTYPE DTDs, HTML named entities,
/// or unescaped ampersands.
class EpubXmlSanitizer {
  const EpubXmlSanitizer._();

  static const Set<String> _standardXmlEntities = {
    'amp',
    'lt',
    'gt',
    'quot',
    'apos',
  };

  static final RegExp _doctypePattern = RegExp(
    r'<!DOCTYPE\b[^>]*?(?:\[[\s\S]*?\])?\s*>',
    caseSensitive: false,
  );

  static final RegExp _entityOrBareAmpPattern = RegExp(
    r'&(?:#(\d+)|#x([0-9a-fA-F]+)|([a-zA-Z][a-zA-Z0-9]*);|)',
  );

  /// Normalizes XML text so strict [xml.XmlDocument.parse] can handle common
  /// Project Gutenberg and legacy EPUB quirks.
  static String sanitizeXml(String input) {
    var text = input;

    // Strip UTF-8 BOM and any leading whitespace before XML declaration/root.
    if (text.startsWith('\uFEFF')) {
      text = text.substring(1);
    }
    text = text.trimLeft();

    // Remove <!DOCTYPE ...> declarations (including internal subsets) that can
    // cause XML parser failures or reference external DTDs.
    text = text.replaceAll(_doctypePattern, '');
    text = text.trimLeft();

    // Replace HTML named entities with numeric XML character references and
    // escape bare '&' characters that are not part of a valid entity.
    text = text.replaceAllMapped(_entityOrBareAmpPattern, (match) {
      final full = match.group(0)!;
      final decDigits = match.group(1);
      final hexDigits = match.group(2);
      final named = match.group(3);

      if (decDigits != null || hexDigits != null) {
        final end = match.end;
        if (end < text.length && text[end] == ';') {
          return full;
        }
        return '&amp;${full.substring(1)}';
      }

      if (named != null) {
        if (_standardXmlEntities.contains(named)) {
          return full;
        }
        final decoded = html_parser.parseFragment('&$named;').text;
        if (decoded != null &&
            decoded.isNotEmpty &&
            decoded != '&$named;') {
          final buffer = StringBuffer();
          for (final rune in decoded.runes) {
            buffer.write('&#$rune;');
          }
          return buffer.toString();
        }
        return '&amp;$named;';
      }

      // Bare '&' not starting a valid entity.
      return '&amp;';
    });

    return text;
  }

  /// Parses [input] as an [xml.XmlDocument], normalizing common EPUB XML quirks
  /// first and falling back to HTML5 DOM conversion if strict XML parsing fails.
  static xml.XmlDocument parseXmlResilient(String input) {
    final sanitized = sanitizeXml(input);
    try {
      return xml.XmlDocument.parse(sanitized);
    } on xml.XmlException {
      return _parseViaHtmlFallback(sanitized);
    }
  }

  static xml.XmlDocument _parseViaHtmlFallback(String input) {
    final htmlDoc = html_parser.parse(input);
    final rootElement = htmlDoc.documentElement;
    if (rootElement == null) {
      return xml.XmlDocument([]);
    }
    return xml.XmlDocument([_convertDomElement(rootElement)]);
  }

  static xml.XmlElement _convertDomElement(dom.Element element) {
    final name = element.localName ?? 'div';
    final attrs = element.attributes.entries.map((entry) {
      final key = entry.key.toString();
      return xml.XmlAttribute(xml.XmlName(key), entry.value);
    }).toList();

    final children = <xml.XmlNode>[];
    for (final node in element.nodes) {
      if (node is dom.Element) {
        children.add(_convertDomElement(node));
      } else if (node is dom.Text) {
        if (node.text.isNotEmpty) {
          children.add(xml.XmlText(node.text));
        }
      }
    }

    return xml.XmlElement(xml.XmlName(name), attrs, children);
  }

  /// Re-encodes an EPUB ZIP archive with sanitized XML/OPF/NCX/XHTML files,
  /// uncompressed `mimetype` first, and a minimal EPUB 3 `toc.ncx` fallback so
  /// `epubx` can open quirky EPUB 2 & 3 archives.
  static Uint8List sanitizeEpubArchiveBytes(Uint8List bytes) {
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes);
    } catch (e) {
      throw FormatException('EPUB archive is corrupted or incomplete: $e');
    }

    if (archive.files.isEmpty) {
      throw const FormatException('EPUB archive is empty or corrupted.');
    }

    final existingNames = <String>{
      for (final f in archive.files)
        if (f.isFile) f.name.toLowerCase(),
    };
    final syntheticFiles = <ArchiveFile>[];
    ArchiveFile? mimetypeFile;
    final otherFiles = <ArchiveFile>[];

    for (final file in archive.files) {
      if (!file.isFile) {
        otherFiles.add(file);
        continue;
      }

      final lowerName = file.name.toLowerCase();
      if (lowerName == 'mimetype') {
        final rawBytes = Uint8List.fromList(file.content as List<int>);
        mimetypeFile = ArchiveFile.noCompress(
          'mimetype',
          rawBytes.length,
          rawBytes,
        );
        continue;
      }

      final isXmlOrHtml =
          lowerName == 'meta-inf/container.xml' ||
          lowerName.endsWith('.opf') ||
          lowerName.endsWith('.ncx') ||
          lowerName.endsWith('.xml') ||
          lowerName.endsWith('.xhtml') ||
          lowerName.endsWith('.html') ||
          lowerName.endsWith('.htm');

      if (isXmlOrHtml) {
        final rawText = utf8.decode(
          file.content as List<int>,
          allowMalformed: true,
        );
        var sanitized = sanitizeXml(rawText);

        if (lowerName.endsWith('.opf')) {
          sanitized = _ensureOpfNcxCompatibility(
            opfText: sanitized,
            opfArchivePath: file.name,
            existingLowerPaths: existingNames,
            syntheticFiles: syntheticFiles,
          );
        } else if (lowerName.endsWith('.xhtml') ||
            lowerName.endsWith('.html') ||
            lowerName.endsWith('.htm')) {
          sanitized = _ensureXhtmlHead(sanitized);
        }

        final encoded = utf8.encode(sanitized);
        otherFiles.add(ArchiveFile(file.name, encoded.length, encoded));
      } else {
        otherFiles.add(file);
      }
    }

    final sanitizedArchive = Archive();
    if (mimetypeFile != null) {
      sanitizedArchive.addFile(mimetypeFile);
    } else {
      final mimeBytes = utf8.encode('application/epub+zip');
      sanitizedArchive.addFile(
        ArchiveFile.noCompress('mimetype', mimeBytes.length, mimeBytes),
      );
    }
    for (final file in otherFiles) {
      sanitizedArchive.addFile(file);
    }
    for (final file in syntheticFiles) {
      sanitizedArchive.addFile(file);
    }

    final outBytes = ZipEncoder().encode(sanitizedArchive);
    return Uint8List.fromList(outBytes);
  }

  static String _ensureOpfNcxCompatibility({
    required String opfText,
    required String opfArchivePath,
    required Set<String> existingLowerPaths,
    required List<ArchiveFile> syntheticFiles,
  }) {
    final xml.XmlDocument doc;
    try {
      doc = xml.XmlDocument.parse(opfText);
    } catch (_) {
      return opfText;
    }

    final spine = doc.findAllElements('spine').firstOrNull;
    final manifest = doc.findAllElements('manifest').firstOrNull;
    if (spine == null || manifest == null) return opfText;

    final existingTocId = spine.getAttribute('toc')?.trim();
    if (existingTocId != null && existingTocId.isNotEmpty) {
      return opfText;
    }

    // Check if an NCX item already exists in manifest.
    final ncxItem = manifest.findElements('item').where((item) {
      final mediaType = item.getAttribute('media-type')?.toLowerCase() ?? '';
      final href = item.getAttribute('href')?.toLowerCase() ?? '';
      return mediaType == 'application/x-dtbncx+xml' || href.endsWith('.ncx');
    }).firstOrNull;

    String tocId;
    if (ncxItem != null) {
      tocId = ncxItem.getAttribute('id')?.trim() ?? 'ncx';
      if (tocId.isEmpty) {
        tocId = 'ncx';
        ncxItem.setAttribute('id', tocId);
      }
    } else {
      tocId = 'kawi_ncx';
      const ncxFileName = 'kawi_toc.ncx';
      final opfDir = p.posix.dirname(opfArchivePath.replaceAll('\\', '/'));
      final ncxArchivePath = (opfDir.isEmpty || opfDir == '.')
          ? ncxFileName
          : '$opfDir/$ncxFileName';

      manifest.children.add(
        xml.XmlElement(xml.XmlName('item'), [
          xml.XmlAttribute(xml.XmlName('id'), tocId),
          xml.XmlAttribute(xml.XmlName('href'), ncxFileName),
          xml.XmlAttribute(
            xml.XmlName('media-type'),
            'application/x-dtbncx+xml',
          ),
        ]),
      );

      if (!existingLowerPaths.contains(ncxArchivePath.toLowerCase())) {
        existingLowerPaths.add(ncxArchivePath.toLowerCase());
        const minimalNcx =
            '<?xml version="1.0" encoding="utf-8"?>'
            '<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">'
            '<head><meta name="dtb:uid" content="kawi-fallback"/></head>'
            '<docTitle><text>Table of Contents</text></docTitle>'
            '<navMap></navMap>'
            '</ncx>';
        final ncxBytes = utf8.encode(minimalNcx);
        syntheticFiles.add(
          ArchiveFile(ncxArchivePath, ncxBytes.length, ncxBytes),
        );
      }
    }

    spine.setAttribute('toc', tocId);
    return doc.toXmlString();
  }

  static final RegExp _headTagRegex = RegExp(r'<head[\s>]', caseSensitive: false);
  static final RegExp _bodyTagRegex = RegExp(r'<body[\s>]', caseSensitive: false);

  static String _ensureXhtmlHead(String xhtml) {
    if (_headTagRegex.hasMatch(xhtml)) return xhtml;
    final bodyMatch = _bodyTagRegex.firstMatch(xhtml);
    if (bodyMatch == null) return xhtml;
    return '${xhtml.substring(0, bodyMatch.start)}<head><title>Document</title></head>${xhtml.substring(bodyMatch.start)}';
  }
}
