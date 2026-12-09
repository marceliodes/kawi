import 'dart:math' as math;
import 'dart:ui';

import '../models/search_models.dart';
import 'document_extractor.dart';

/// Pure-Dart geometric mapper converting PDF point coordinates (`WordBounds`,
/// `PdfLink`) and TTS/search state into merged per-line rects and widget-space rects.
abstract final class PdfHighlightMapper {
  static final RegExp _edgePunctuation = RegExp(
    r'''^[^\p{L}\p{N}]+|[^\p{L}\p{N}]+$''',
    unicode: true,
  );
  static final RegExp _whitespace = RegExp(r'\s+');

  /// Scales a rectangle in PDF point coordinates (origin top-left, size
  /// `[pageWidth] x [pageHeight]`) into widget pixel coordinates of [widgetSize].
  static Rect scalePdfRectToWidget(
    Rect pdfRect, {
    required double pageWidth,
    required double pageHeight,
    required Size widgetSize,
  }) {
    if (pageWidth <= 0 ||
        pageHeight <= 0 ||
        widgetSize.width <= 0 ||
        widgetSize.height <= 0) {
      return Rect.zero;
    }

    final sx = widgetSize.width / pageWidth;
    final sy = widgetSize.height / pageHeight;

    final left = (pdfRect.left * sx).clamp(0.0, widgetSize.width);
    final top = (pdfRect.top * sy).clamp(0.0, widgetSize.height);
    final right = (pdfRect.right * sx).clamp(0.0, widgetSize.width);
    final bottom = (pdfRect.bottom * sy).clamp(0.0, widgetSize.height);

    if (right <= left || bottom <= top) {
      return Rect.zero;
    }
    return Rect.fromLTRB(left, top, right, bottom);
  }

  /// Scales a [PdfLink] bounding rect into rendered widget coordinates.
  static Rect scaleLinkToWidget(
    PdfLink link, {
    required double pageWidth,
    required double pageHeight,
    required Size widgetSize,
  }) {
    return scalePdfRectToWidget(
      Rect.fromLTRB(link.x0, link.y0, link.x1, link.y1),
      pageWidth: pageWidth,
      pageHeight: pageHeight,
      widgetSize: widgetSize,
    );
  }

  /// Merges sequential word rectangles that lie on the same visual text line
  /// into clean, continuous per-line bounding rectangles.
  static List<Rect> mergeLineRects(List<Rect> wordRects) {
    if (wordRects.isEmpty) return const [];

    final merged = <Rect>[];
    var current = wordRects.first;

    for (var i = 1; i < wordRects.length; i++) {
      final next = wordRects[i];
      final currentMidY = (current.top + current.bottom) * 0.5;
      final nextMidY = (next.top + next.bottom) * 0.5;
      final minHeight = math.min(current.height, next.height);
      final tolerance = math.max(minHeight * 0.65, 2.0);
      final sameLine =
          (currentMidY - nextMidY).abs() <= tolerance &&
          next.left >= current.left - 4.0;

      if (sameLine) {
        current = Rect.fromLTRB(
          math.min(current.left, next.left),
          math.min(current.top, next.top),
          math.max(current.right, next.right),
          math.max(current.bottom, next.bottom),
        );
      } else {
        merged.add(current);
        current = next;
      }
    }

    merged.add(current);
    return merged;
  }

  /// Normalizes a token for fuzzy word matching across punctuation and casing.
  static String normalizeToken(String raw) {
    return raw.trim().toLowerCase().replaceAll(_edgePunctuation, '');
  }

  static List<String> _tokenize(String text) {
    return text
        .trim()
        .split(_whitespace)
        .map(normalizeToken)
        .where((t) => t.isNotEmpty)
        .toList(growable: false);
  }

  /// Maps an active TTS sentence to merged per-line PDF rectangles by finding
  /// the best matching contiguous span in [words].
  static List<Rect> mapTtsSentenceToPdfRects({
    required String sentenceText,
    required List<WordBounds> words,
  }) {
    if (sentenceText.trim().isEmpty || words.isEmpty) return const [];

    final targetTokens = _tokenize(sentenceText);
    if (targetTokens.isEmpty) return const [];

    final wordTokens = words
        .map((w) => normalizeToken(w.word))
        .toList(growable: false);

    // 1. Exact contiguous token sequence search
    final span = _findTokenSpan(wordTokens, targetTokens, startFrom: 0);
    if (span != null) {
      return mergeLineRects([
        for (var i = span.start; i < span.end; i++)
          Rect.fromLTRB(words[i].x0, words[i].y0, words[i].x1, words[i].y1),
      ]);
    }

    // 2. Fallback: match by first + last token window (handles ligatures/hyphens)
    if (targetTokens.length >= 3) {
      final first = targetTokens.first;
      final last = targetTokens.last;
      final maxWindow = (targetTokens.length * 1.4).ceil() + 2;

      for (var i = 0; i < wordTokens.length; i++) {
        if (wordTokens[i] != first) continue;
        final limit = math.min(wordTokens.length, i + maxWindow);
        for (var j = i + targetTokens.length - 2; j < limit; j++) {
          if (j >= i && wordTokens[j] == last) {
            return mergeLineRects([
              for (var k = i; k <= j; k++)
                Rect.fromLTRB(
                  words[k].x0,
                  words[k].y0,
                  words[k].x1,
                  words[k].y1,
                ),
            ]);
          }
        }
      }
    }

    return const [];
  }

  /// Maps search matches on a page to merged per-line PDF rectangles, split
  /// into passive matches and the active focused match.
  static ({List<Rect> passiveRects, List<Rect> activeRects})
  mapSearchMatchesToPdfRects({
    required List<SearchMatch> matches,
    required SearchMatch? activeMatch,
    required List<WordBounds> words,
  }) {
    if (matches.isEmpty || words.isEmpty) {
      return (passiveRects: const [], activeRects: const []);
    }

    final wordTokens = words
        .map((w) => normalizeToken(w.word))
        .toList(growable: false);

    final passive = <Rect>[];
    final active = <Rect>[];
    var cursor = 0;

    for (final match in matches) {
      final queryTokens = _tokenize(match.matchedText);
      if (queryTokens.isEmpty) continue;

      final isActive = activeMatch != null && match.id == activeMatch.id;
      var span = _findTokenSpan(
        wordTokens,
        queryTokens,
        startFrom: cursor,
        allowSubstringForSingleToken: true,
      );
      span ??= _findTokenSpan(
        wordTokens,
        queryTokens,
        startFrom: 0,
        allowSubstringForSingleToken: true,
      );

      if (span != null) {
        cursor = span.end;
        final rects = mergeLineRects([
          for (var i = span.start; i < span.end; i++)
            Rect.fromLTRB(words[i].x0, words[i].y0, words[i].x1, words[i].y1),
        ]);
        if (isActive) {
          active.addAll(rects);
        } else {
          passive.addAll(rects);
        }
      }
    }

    return (passiveRects: passive, activeRects: active);
  }

  static ({int start, int end})? _findTokenSpan(
    List<String> haystack,
    List<String> needle, {
    required int startFrom,
    bool allowSubstringForSingleToken = false,
  }) {
    if (needle.isEmpty || haystack.length < needle.length) return null;

    final maxStart = haystack.length - needle.length;
    for (var i = startFrom.clamp(0, haystack.length); i <= maxStart; i++) {
      var matched = true;
      for (var j = 0; j < needle.length; j++) {
        final h = haystack[i + j];
        final n = needle[j];
        final tokenOk = (needle.length == 1 && allowSubstringForSingleToken)
            ? h.contains(n)
            : (h == n || (j == needle.length - 1 && h.startsWith(n)));
        if (!tokenOk) {
          matched = false;
          break;
        }
      }
      if (matched) {
        return (start: i, end: i + needle.length);
      }
    }
    return null;
  }
}
