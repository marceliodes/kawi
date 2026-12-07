import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../../core/theme/reader_theme_data.dart';
import '../constants/reader_layout_constants.dart';
import '../models/document_models.dart';
import '../models/highlight.dart';
import '../models/reader_settings.dart';
import '../models/search_models.dart';
import '../../tts/models/tts_models.dart';

class HighlightSpanBuilder {
  const HighlightSpanBuilder._();

  /// Slices [node] into styled [TextSpan]s combining segment attributes (bold, italic),
  /// user highlights (background tint or underline), and optional TTS focus without altering font metrics.
  static TextSpan buildSpans({
    required DocumentNode node,
    required TextStyle baseStyle,
    required int chapterIndex,
    required int paragraphIndex,
    int sliceCharOffset = 0,
    required List<Highlight> highlights,
    List<SearchMatch> searchMatches = const [],
    SearchMatch? activeSearchMatch,
    required ReaderThemeData theme,
    TtsState? ttsState,
    ({int start, int end})? ttsSentenceRange,
    TtsHighlightStyle ttsHighlightStyle = TtsHighlightStyle.background,
    void Function(Highlight highlight)? onHighlightTapped,
  }) {
    final plainText = node is ParagraphNode
        ? node.plainText
        : (node is HeadingNode ? node.plainText : '');
    final segments = node is ParagraphNode
        ? node.segments
        : (node is HeadingNode ? node.segments : const <TextSegment>[]);

    if (plainText.isEmpty) {
      return TextSpan(text: '', style: baseStyle);
    }

    // 1. Identify active highlight slices intersecting this node
    final activeSlices = <({Highlight highlight, int start, int end})>[];
    for (final h in highlights) {
      final slice = h.getParagraphSlice(
        chapterIndex: chapterIndex,
        paragraphIndex: paragraphIndex,
        paragraphLength: plainText.length + sliceCharOffset,
      );
      if (slice == null) continue;

      final nodeStart = (slice.start - sliceCharOffset).clamp(
        0,
        plainText.length,
      );
      final nodeEnd = (slice.end - sliceCharOffset).clamp(0, plainText.length);
      if (nodeStart < 0 ||
          nodeStart > plainText.length ||
          nodeEnd < 0 ||
          nodeEnd > plainText.length) {
        continue;
      }
      if (nodeStart < nodeEnd) {
        activeSlices.add((highlight: h, start: nodeStart, end: nodeEnd));
      }
    }

    // 2. Identify search match slices intersecting this node
    final activeSearchSlices =
        <({SearchMatch match, int start, int end, bool isActive})>[];
    for (final m in searchMatches) {
      if (m.chapterIndex != chapterIndex ||
          m.paragraphIndex != paragraphIndex) {
        continue;
      }
      final nodeStart = (m.startAnchor.charOffset - sliceCharOffset).clamp(
        0,
        plainText.length,
      );
      final nodeEnd = (m.endAnchor.charOffset - sliceCharOffset).clamp(
        0,
        plainText.length,
      );
      if (nodeStart < nodeEnd) {
        activeSearchSlices.add((
          match: m,
          start: nodeStart,
          end: nodeEnd,
          isActive: m.id == activeSearchMatch?.id,
        ));
      }
    }

    // 3. Identify TTS sentence and word ranges if active
    int ttsStart = -1;
    int ttsEnd = -1;
    if (ttsSentenceRange != null) {
      ttsStart = (ttsSentenceRange.start - sliceCharOffset).clamp(
        0,
        plainText.length,
      );
      ttsEnd = (ttsSentenceRange.end - sliceCharOffset).clamp(
        0,
        plainText.length,
      );
    } else if (ttsState != null && (ttsState.isPlaying || ttsState.isPaused)) {
      final sentence = ttsState.currentSentenceText.trim();
      if (sentence.isNotEmpty) {
        if (plainText.contains(sentence)) {
          ttsStart = plainText.indexOf(sentence);
          ttsEnd = ttsStart + sentence.length;
        } else {
          // Fallback to normalized word matching
          final normSentence = sentence.replaceAll(RegExp(r'\s+'), ' ').trim();
          final words = normSentence
              .split(' ')
              .where((w) => w.isNotEmpty)
              .toList();
          if (words.isNotEmpty) {
            final pattern = RegExp(
              words.map(RegExp.escape).join(r'\s+'),
              caseSensitive: false,
            );
            final match = pattern.firstMatch(plainText);
            if (match != null) {
              ttsStart = match.start;
              ttsEnd = match.end;
            }
          }
        }
      }
    }

    final hasValidTts =
        ttsStart >= 0 && ttsEnd <= plainText.length && ttsStart < ttsEnd;

    // Fast path: If no user highlights, no search matches, and no TTS, return standard spans immediately
    if (activeSlices.isEmpty &&
        activeSearchSlices.isEmpty &&
        !hasValidTts) {
      return TextSpan(
        style: baseStyle,
        children: [
          for (final s in segments)
            TextSpan(
              text: s.text,
              style: (s.isDropCap && sliceCharOffset == 0)
                  ? EpubPaginationMetrics.dropCapStyleFor(
                      baseStyle,
                      isItalic: s.isItalic,
                    )
                  : TextStyle(
                      fontFamily: s.isCode ? 'monospace' : null,
                      fontWeight: s.isBold ? FontWeight.bold : null,
                      fontStyle: s.isItalic ? FontStyle.italic : null,
                      backgroundColor: s.isCode
                          ? theme.borderSubtle.withValues(alpha: 0.35)
                          : null,
                    ),
            ),
        ],
      );
    }

    // Lightweight 3-span fast path for plain single-segment paragraphs during TTS playback
    if (activeSlices.isEmpty &&
        activeSearchSlices.isEmpty &&
        hasValidTts &&
        segments.length == 1 &&
        !(segments.first.isDropCap && sliceCharOffset == 0)) {
      final seg = segments.first;
      final segStyle = TextStyle(
        fontFamily: seg.isCode ? 'monospace' : null,
        fontWeight: seg.isBold ? FontWeight.bold : null,
        fontStyle: seg.isItalic ? FontStyle.italic : null,
        backgroundColor: seg.isCode
            ? theme.borderSubtle.withValues(alpha: 0.35)
            : null,
      );
      final ttsStyle = segStyle.copyWith(
        backgroundColor: ttsHighlightStyle == TtsHighlightStyle.background
            ? theme.ttsHighlight
            : null,
        decoration: ttsHighlightStyle == TtsHighlightStyle.underline
            ? TextDecoration.underline
            : null,
        decorationColor: ttsHighlightStyle == TtsHighlightStyle.underline
            ? theme.accent
            : null,
        decorationThickness: ttsHighlightStyle == TtsHighlightStyle.underline
            ? 2.0
            : null,
      );
      return TextSpan(
        style: baseStyle,
        children: [
          if (ttsStart > 0)
            TextSpan(
              text: plainText.substring(0, ttsStart),
              style: segStyle,
            ),
          TextSpan(
            text: plainText.substring(ttsStart, ttsEnd),
            style: ttsStyle,
          ),
          if (ttsEnd < plainText.length)
            TextSpan(
              text: plainText.substring(ttsEnd),
              style: segStyle,
            ),
        ],
      );
    }

    // 4. Collect and sort all boundary points (from segments, highlights, search, and TTS)
    final boundaries = <int>{0, plainText.length};
    var segOffset = 0;
    for (final seg in segments) {
      segOffset += seg.text.length;
      if (segOffset > 0 && segOffset < plainText.length) {
        boundaries.add(segOffset);
      }
    }
    for (final s in activeSlices) {
      if (s.start >= 0 && s.start <= plainText.length) {
        boundaries.add(s.start);
      }
      if (s.end >= 0 && s.end <= plainText.length) {
        boundaries.add(s.end);
      }
    }
    for (final s in activeSearchSlices) {
      if (s.start >= 0 && s.start <= plainText.length) {
        boundaries.add(s.start);
      }
      if (s.end >= 0 && s.end <= plainText.length) {
        boundaries.add(s.end);
      }
    }
    if (hasValidTts) {
      boundaries.add(ttsStart);
      boundaries.add(ttsEnd);
    }
    boundaries.removeWhere((b) => b < 0 || b > plainText.length);
    boundaries.add(0);
    boundaries.add(plainText.length);
    final sorted = boundaries.toList()..sort();

    // 5. Build spans for each interval [segStart, segEnd]
    final spans = <InlineSpan>[];
    for (var i = 0; i < sorted.length - 1; i++) {
      final segStart = sorted[i].clamp(0, plainText.length);
      final segEnd = sorted[i + 1].clamp(0, plainText.length);
      if (segStart >= segEnd) continue;

      final chunkText = plainText.substring(segStart, segEnd);

      // Resolve underlying segment style
      final segmentProps = _resolveSegmentProperties(segments, segStart);

      // Check for user highlight in this interval (most recently created takes priority if overlapping)
      final matchedSlice = activeSlices
          .where((s) => s.start <= segStart && s.end >= segEnd)
          .lastOrNull;

      // Check for search match in this interval
      final matchedSearchSlice = activeSearchSlices
          .where((s) => s.start <= segStart && s.end >= segEnd)
          .lastOrNull;

      // Check for TTS sentence in this interval
      final isTtsActive =
          hasValidTts && segStart >= ttsStart && segEnd <= ttsEnd;

      Color? background;
      TextDecoration? decoration;
      Color? decorationColor;
      double? decorationThickness;

      if (matchedSlice != null) {
        final hl = matchedSlice.highlight;
        if (hl.isUnderline) {
          decoration = TextDecoration.underline;
          decorationColor = hl.displayColor;
          decorationThickness = 2.0;
        } else {
          background = hl.getBackgroundTint(isDark: theme.isDark);
        }
      }

      if (matchedSearchSlice != null) {
        if (matchedSearchSlice.isActive) {
          // Active focused search match: high-contrast amber/orange background with accent underline
          background = theme.isDark
              ? const Color(0xFFFF9800).withValues(alpha: 0.75)
              : const Color(0xFFFF9800).withValues(alpha: 0.60);
          decoration = TextDecoration.underline;
          decorationColor = theme.accent;
          decorationThickness = 2.5;
        } else {
          // Passive search match: subtle translucent yellow background
          background = theme.isDark
              ? const Color(0xFFFFEB3B).withValues(alpha: 0.35)
              : const Color(0xFFFFD54F).withValues(alpha: 0.45);
        }
      }

      if (isTtsActive) {
        if (ttsHighlightStyle == TtsHighlightStyle.underline) {
          decoration = TextDecoration.underline;
          decorationColor = theme.accent;
          decorationThickness = 2.0;
        } else {
          background = theme.ttsHighlight;
        }
      }

      final TextStyle spanStyle =
          (segmentProps.isDropCap && sliceCharOffset == 0)
          ? EpubPaginationMetrics.dropCapStyleFor(
              baseStyle,
              isItalic: segmentProps.isItalic,
            ).copyWith(
              backgroundColor: background,
              decoration: decoration,
              decorationColor: decorationColor,
              decorationThickness: decorationThickness,
            )
          : TextStyle(
              fontFamily: segmentProps.isCode ? 'monospace' : null,
              fontWeight: segmentProps.isBold ? FontWeight.bold : null,
              fontStyle: segmentProps.isItalic ? FontStyle.italic : null,
              backgroundColor:
                  background ??
                  (segmentProps.isCode
                      ? theme.borderSubtle.withValues(alpha: 0.35)
                      : null),
              decoration: decoration,
              decorationColor: decorationColor,
              decorationThickness: decorationThickness,
            );

      final recognizer = (matchedSlice != null && onHighlightTapped != null)
          ? (TapGestureRecognizer()
              ..onTap = () => onHighlightTapped(matchedSlice.highlight))
          : null;

      spans.add(
        TextSpan(
          text: chunkText,
          style: spanStyle,
          recognizer: recognizer,
          mouseCursor: matchedSlice != null ? SystemMouseCursors.click : null,
        ),
      );
    }

    return TextSpan(style: baseStyle, children: spans);
  }

  static ({
    bool isBold,
    bool isItalic,
    bool isDropCap,
    bool isCode,
    String? href,
  })
  _resolveSegmentProperties(List<TextSegment> segments, int offset) {
    var accumulated = 0;
    for (final seg in segments) {
      final segLen = seg.text.length;
      if (offset >= accumulated && offset < accumulated + segLen) {
        return (
          isBold: seg.isBold,
          isItalic: seg.isItalic,
          isDropCap: seg.isDropCap,
          isCode: seg.isCode,
          href: seg.href,
        );
      }
      accumulated += segLen;
    }
    return (
      isBold: false,
      isItalic: false,
      isDropCap: false,
      isCode: false,
      href: null,
    );
  }
}
