import 'dart:math' as math;

import 'package:flutter/rendering.dart';

import '../models/highlight.dart';
import '../models/search_models.dart';
import 'document_extractor.dart';
import 'pdf_page_word_cache.dart';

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

  /// Scales a normalized (`0.0..1.0`) PDF rectangle into widget pixel
  /// coordinates for [widgetSize].
  static Rect scaleNormalizedRectToWidget(
    Rect normalizedRect, {
    required Size widgetSize,
  }) {
    if (widgetSize.width <= 0 || widgetSize.height <= 0) {
      return Rect.zero;
    }
    final left = (normalizedRect.left * widgetSize.width).clamp(
      0.0,
      widgetSize.width,
    );
    final top = (normalizedRect.top * widgetSize.height).clamp(
      0.0,
      widgetSize.height,
    );
    final right = (normalizedRect.right * widgetSize.width).clamp(
      0.0,
      widgetSize.width,
    );
    final bottom = (normalizedRect.bottom * widgetSize.height).clamp(
      0.0,
      widgetSize.height,
    );
    if (right <= left || bottom <= top) {
      return Rect.zero;
    }
    return Rect.fromLTRB(left, top, right, bottom);
  }

  /// Maps a tap/drag point [point] (optionally transformed by a zoom/pan
  /// [viewerTransform]) into normalized PDF page coordinates (`0.0..1.0`).
  ///
  /// Returns `null` if [widgetSize] is empty, [viewerTransform] is singular, or
  /// [clampToBounds] is `false` and the point falls outside `[0..1]`.
  static Offset? screenToNormalizedPagePoint(
    Offset point, {
    required Size widgetSize,
    Matrix4? viewerTransform,
    bool clampToBounds = true,
  }) {
    if (widgetSize.width <= 0 || widgetSize.height <= 0) {
      return null;
    }
    var local = point;
    if (viewerTransform != null) {
      final inverse = Matrix4.tryInvert(viewerTransform);
      if (inverse == null) return null;
      local = MatrixUtils.transformPoint(inverse, point);
    }
    final rawX = local.dx / widgetSize.width;
    final rawY = local.dy / widgetSize.height;
    if (!clampToBounds &&
        (rawX < 0.0 || rawX > 1.0 || rawY < 0.0 || rawY > 1.0)) {
      return null;
    }
    return Offset(rawX.clamp(0.0, 1.0), rawY.clamp(0.0, 1.0));
  }

  /// Converts PDF-point [WordBounds] into normalized (`0.0..1.0`) words.
  static List<NormalizedPdfWord> normalizeWords(
    List<WordBounds> words, {
    required double pageWidth,
    required double pageHeight,
  }) {
    if (words.isEmpty || pageWidth <= 0 || pageHeight <= 0) {
      return const [];
    }
    final result = <NormalizedPdfWord>[];
    for (var i = 0; i < words.length; i++) {
      final w = words[i];
      final nx0 = (w.x0 / pageWidth).clamp(0.0, 1.0);
      final ny0 = (w.y0 / pageHeight).clamp(0.0, 1.0);
      final nx1 = (w.x1 / pageWidth).clamp(0.0, 1.0);
      final ny1 = (w.y1 / pageHeight).clamp(0.0, 1.0);
      result.add(
        NormalizedPdfWord(
          word: w.word,
          index: i,
          nx0: math.min(nx0, nx1),
          ny0: math.min(ny0, ny1),
          nx1: math.max(nx0, nx1),
          ny1: math.max(ny0, ny1),
        ),
      );
    }
    return List<NormalizedPdfWord>.unmodifiable(result);
  }

  /// Hit-tests a normalized point [normalizedPoint] (`0.0..1.0`) against
  /// [words] for an initial long-press. Uses a tight touch slop so pressing
  /// blank margins or empty whitespace returns `null`.
  static int? hitTestWordAtNormalizedPoint(
    Offset normalizedPoint, {
    required List<NormalizedPdfWord> words,
    required Size widgetSize,
    double touchSlopPx = 8.0,
  }) {
    if (words.isEmpty || widgetSize.width <= 0 || widgetSize.height <= 0) {
      return null;
    }
    final nx = normalizedPoint.dx;
    final ny = normalizedPoint.dy;

    // 1. Direct containment check
    for (var i = 0; i < words.length; i++) {
      final w = words[i];
      if (nx >= w.nx0 && nx <= w.nx1 && ny >= w.ny0 && ny <= w.ny1) {
        return i;
      }
    }

    // 2. Tight touch-slop neighborhood check (for small PDF fonts)
    final slopX = (touchSlopPx / widgetSize.width).clamp(0.004, 0.04);
    final slopY = (touchSlopPx / widgetSize.height).clamp(0.004, 0.04);

    int? bestIdx;
    double bestDistSq = double.infinity;
    for (var i = 0; i < words.length; i++) {
      final w = words[i];
      if (nx >= w.nx0 - slopX &&
          nx <= w.nx1 + slopX &&
          ny >= w.ny0 - slopY &&
          ny <= w.ny1 + slopY) {
        final cx = nx.clamp(w.nx0, w.nx1);
        final cy = ny.clamp(w.ny0, w.ny1);
        final dx = (nx - cx) * widgetSize.width;
        final dy = (ny - cy) * widgetSize.height;
        final distSq = dx * dx + dy * dy;
        if (distSq < bestDistSq) {
          bestDistSq = distSq;
          bestIdx = i;
        }
      }
    }
    return bestIdx;
  }

  /// Resolves the nearest word index in reading layout while dragging a
  /// selection or start/end handle across words, spaces, or lines.
  static int? resolveNearestWordIndexForDrag(
    Offset normalizedPoint, {
    required List<NormalizedPdfWord> words,
  }) {
    if (words.isEmpty) return null;

    final nx = normalizedPoint.dx.clamp(0.0, 1.0);
    final ny = normalizedPoint.dy.clamp(0.0, 1.0);

    // Group words into visual lines in reading order.
    final lines = <({double top, double bottom, List<int> indices})>[];
    for (var i = 0; i < words.length; i++) {
      final w = words[i];
      if (lines.isEmpty) {
        lines.add((top: w.ny0, bottom: w.ny1, indices: [i]));
        continue;
      }
      final cur = lines.last;
      final curMid = (cur.top + cur.bottom) * 0.5;
      final wMid = (w.ny0 + w.ny1) * 0.5;
      final minH = math.min(cur.bottom - cur.top, w.ny1 - w.ny0);
      final tol = math.max(minH * 0.65, 0.004);
      final prevWord = words[cur.indices.last];
      final sameLine =
          (curMid - wMid).abs() <= tol && w.nx0 >= prevWord.nx0 - 0.01;
      if (sameLine) {
        cur.indices.add(i);
        lines[lines.length - 1] = (
          top: math.min(cur.top, w.ny0),
          bottom: math.max(cur.bottom, w.ny1),
          indices: cur.indices,
        );
      } else {
        lines.add((top: w.ny0, bottom: w.ny1, indices: [i]));
      }
    }

    // Pick straddling line or vertically closest line.
    var targetLine = lines.first;
    var bestLineDist = double.infinity;
    for (final line in lines) {
      if (ny >= line.top && ny <= line.bottom) {
        targetLine = line;
        bestLineDist = 0.0;
        break;
      }
      final dist = ny < line.top ? (line.top - ny) : (ny - line.bottom);
      if (dist < bestLineDist) {
        bestLineDist = dist;
        targetLine = line;
      }
    }

    // Within targetLine, pick containing or horizontally closest word.
    var bestWordIdx = targetLine.indices.first;
    var bestDx = double.infinity;
    for (final idx in targetLine.indices) {
      final w = words[idx];
      if (nx >= w.nx0 && nx <= w.nx1) {
        return idx;
      }
      final dx = nx < w.nx0 ? (w.nx0 - nx) : (nx - w.nx1);
      if (dx < bestDx) {
        bestDx = dx;
        bestWordIdx = idx;
      }
    }
    return bestWordIdx;
  }

  /// Merges normalized (`0.0..1.0`) word boxes on the same visual line into
  /// clean continuous per-line rectangles.
  static List<Rect> mergeNormalizedLineRects(List<Rect> normalizedRects) {
    if (normalizedRects.isEmpty) return const [];
    final merged = <Rect>[];
    var current = normalizedRects.first;

    for (var i = 1; i < normalizedRects.length; i++) {
      final next = normalizedRects[i];
      final currentMidY = (current.top + current.bottom) * 0.5;
      final nextMidY = (next.top + next.bottom) * 0.5;
      final minHeight = math.min(current.height, next.height);
      final tolerance = math.max(minHeight * 0.65, 0.004);
      final sameLine =
          (currentMidY - nextMidY).abs() <= tolerance &&
          next.left >= current.left - 0.01;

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
    return List<Rect>.unmodifiable(merged);
  }

  /// Builds a normalized selection span (ordered start/end indices, merged
  /// per-line normalized rects, and clean selected text) for [anchorWordIndex]
  /// through [extentWordIndex].
  static ({
    int startWordIndex,
    int endWordIndex,
    List<Rect> normalizedRects,
    String selectedText,
  })
  buildWordRangeSelection({
    required int anchorWordIndex,
    required int extentWordIndex,
    required List<NormalizedPdfWord> words,
  }) {
    if (words.isEmpty) {
      return (
        startWordIndex: 0,
        endWordIndex: 0,
        normalizedRects: const [],
        selectedText: '',
      );
    }
    final maxIdx = words.length - 1;
    final startIdx = math.min(anchorWordIndex, extentWordIndex).clamp(0, maxIdx);
    final endIdx = math.max(anchorWordIndex, extentWordIndex).clamp(0, maxIdx);

    final slice = words.sublist(startIdx, endIdx + 1);
    final mergedRects = mergeNormalizedLineRects([
      for (final w in slice) w.normalizedRect,
    ]);

    final textBuffer = StringBuffer();
    for (var i = 0; i < slice.length; i++) {
      final token = slice[i].word.trim();
      if (token.isEmpty) continue;
      if (textBuffer.isNotEmpty) {
        final prev = slice[i - 1];
        final cur = slice[i];
        final prevMid = (prev.ny0 + prev.ny1) * 0.5;
        final curMid = (cur.ny0 + cur.ny1) * 0.5;
        final minH = math.min(prev.ny1 - prev.ny0, cur.ny1 - cur.ny0);
        final newLine = (curMid - prevMid).abs() > math.max(minH * 0.65, 0.004);
        final prevStr = textBuffer.toString();
        if (newLine &&
            prevStr.endsWith('-') &&
            prevStr.length >= 2 &&
            !prevStr.endsWith(' -')) {
          final trimmed = prevStr.substring(0, prevStr.length - 1);
          textBuffer
            ..clear()
            ..write(trimmed);
        } else {
          textBuffer.write(' ');
        }
      }
      textBuffer.write(token);
    }

    return (
      startWordIndex: startIdx,
      endWordIndex: endIdx,
      normalizedRects: mergedRects,
      selectedText: textBuffer.toString(),
    );
  }

  /// Hit-tests a normalized tap point [normalizedPoint] against saved
  /// [highlights] on a PDF page.
  static Highlight? hitTestSavedHighlight(
    Offset normalizedPoint, {
    required List<Highlight> highlights,
    double slop = 0.006,
  }) {
    final nx = normalizedPoint.dx;
    final ny = normalizedPoint.dy;
    for (var i = highlights.length - 1; i >= 0; i--) {
      final hl = highlights[i];
      final rects = hl.normalizedRects;
      if (rects == null || rects.isEmpty) continue;
      for (final r in rects) {
        if (nx >= r.left - slop &&
            nx <= r.right + slop &&
            ny >= r.top - slop &&
            ny <= r.bottom + slop) {
          return hl;
        }
      }
    }
    return null;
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
