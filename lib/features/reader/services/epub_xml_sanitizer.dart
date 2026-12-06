import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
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

      // Numeric entity (decimal or hex) - keep if followed by ';'.
      if (decDigits != null || hexDigits != null) {
        final end = match.end;
        if (end < text.length && text[end] == ';') {
          return full;
        }
        // Missing semicolon after &#digits; fall through to escape '&'.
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

  /// Re-encodes an EPUB ZIP archive with sanitized `container.xml`, `.opf`,
  /// `.ncx`, and `.xhtml`/`.html` files so `epubx` can open quirky EPUBs.
  static Uint8List sanitizeEpubArchiveBytes(Uint8List bytes) {
    final archive = ZipDecoder().decodeBytes(bytes);
    final sanitizedArchive = Archive();

    for (final file in archive.files) {
      if (!file.isFile) {
        sanitizedArchive.addFile(file);
        continue;
      }

      final lowerName = file.name.toLowerCase();
      final isXmlLike =
          lowerName == 'meta-inf/container.xml' ||
          lowerName.endsWith('.opf') ||
          lowerName.endsWith('.ncx') ||
          lowerName.endsWith('.xml');

      if (isXmlLike) {
        final rawText = utf8.decode(
          file.content as List<int>,
          allowMalformed: true,
        );
        final sanitized = sanitizeXml(rawText);
        final encoded = utf8.encode(sanitized);
        sanitizedArchive.addFile(
          ArchiveFile(file.name, encoded.length, encoded),
        );
      } else {
        sanitizedArchive.addFile(file);
      }
    }

    final outBytes = ZipEncoder().encode(sanitizedArchive);
    return Uint8List.fromList(outBytes);
  }
}
