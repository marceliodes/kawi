import '../models/document_models.dart';

/// Pure calculator for character-length-weighted reading progress across
/// reflowable documents (EPUB, FB2, Markdown, TXT).
///
/// Fixed-layout PDFs continue using page-based ratios (`(page + 1) / pageCount`)
/// and do not need chapter weighting.
abstract final class ReadingProgressCalculator {
  /// Computes the overall book reading fraction in `[0.0, 1.0]` using
  /// per-chapter character weights and the current intra-chapter fraction.
  ///
  /// When [chapterWeights] is empty or invalid, falls back to an unweighted
  /// chapter index calculation using [chapterIndex] and [totalChaptersFallback].
  static double computeWeightedBookProgress({
    required List<int> chapterWeights,
    required int chapterIndex,
    required double intraChapterFraction,
    int? totalChaptersFallback,
  }) {
    final clampedIntra = intraChapterFraction.isNaN
        ? 0.0
        : intraChapterFraction.clamp(0.0, 1.0);

    if (chapterWeights.isEmpty) {
      final total = totalChaptersFallback ?? 0;
      if (total <= 0) return 0.0;
      final clampedIdx = chapterIndex.clamp(0, total - 1);
      return ((clampedIdx + clampedIntra) / total).clamp(0.0, 1.0);
    }

    final count = chapterWeights.length;
    final clampedIdx = chapterIndex.clamp(0, count - 1);

    var totalWeight = 0;
    var priorWeight = 0;
    for (var i = 0; i < count; i++) {
      final w = chapterWeights[i] > 0 ? chapterWeights[i] : 1;
      totalWeight += w;
      if (i < clampedIdx) {
        priorWeight += w;
      }
    }

    if (totalWeight <= 0) return 0.0;
    final currentWeight =
        chapterWeights[clampedIdx] > 0 ? chapterWeights[clampedIdx] : 1;
    final weighted = (priorWeight + clampedIntra * currentWeight) / totalWeight;
    return weighted.clamp(0.0, 1.0);
  }

  /// Computes intra-chapter fraction in `[0.0, 1.0]` for paginated mode.
  ///
  /// - Returns `1.0` when on the final page of the final chapter.
  /// - Returns `0.0` on single-page non-final chapters or page 0.
  /// - Otherwise returns `pageIndexInChapter / totalPagesInChapter`, which
  ///   advances monotonically on every page turn and stays smooth across
  ///   chapter boundaries.
  static double computePaginatedIntraChapterFraction({
    required int pageIndexInChapter,
    required int totalPagesInChapter,
    required int chapterIndex,
    required int totalChapters,
  }) {
    if (totalPagesInChapter <= 0) return 0.0;
    final maxPage = totalPagesInChapter - 1;
    final clampedPage = pageIndexInChapter < 0
        ? maxPage
        : pageIndexInChapter.clamp(0, maxPage);

    final isLastChapter =
        totalChapters > 0 && chapterIndex >= totalChapters - 1;
    if (isLastChapter && clampedPage >= maxPage) {
      return 1.0;
    }
    if (totalPagesInChapter <= 1) {
      return 0.0;
    }
    return (clampedPage / totalPagesInChapter).clamp(0.0, 1.0);
  }

  /// Computes intra-chapter fraction in `[0.0, 1.0]` for continuous scroll
  /// mode from `ScrollablePositionedList` item edge coordinates.
  static double computeContinuousIntraChapterFraction({
    required double itemLeadingEdge,
    required double itemTrailingEdge,
    required bool isLastChapter,
  }) {
    if (itemLeadingEdge.isNaN || itemTrailingEdge.isNaN) return 0.0;
    final chapterSpan = itemTrailingEdge - itemLeadingEdge;
    if (chapterSpan > 1.0) {
      final scrollableSpan = chapterSpan - 1.0;
      return (-itemLeadingEdge / scrollableSpan).clamp(0.0, 1.0);
    }
    if (isLastChapter && itemTrailingEdge <= 1.0) {
      return 1.0;
    }
    return 0.0;
  }

  /// Computes an approximate intra-chapter fraction in `[0.0, 1.0]` from a
  /// paragraph/character anchor inside [chapterNodes] (e.g., for background TTS
  /// progress persistence).
  static double computeAnchorIntraChapterFraction({
    required List<DocumentNode> chapterNodes,
    required int paragraphIndex,
    int charOffset = 0,
  }) {
    if (chapterNodes.isEmpty) return 0.0;
    final clampedNodeIdx = paragraphIndex.clamp(0, chapterNodes.length - 1);

    var totalChars = 0;
    var priorChars = 0;
    var currentNodeChars = 0;

    for (var i = 0; i < chapterNodes.length; i++) {
      final len = _nodeCharLength(chapterNodes[i]);
      totalChars += len;
      if (i < clampedNodeIdx) {
        priorChars += len;
      } else if (i == clampedNodeIdx) {
        currentNodeChars = len;
      }
    }

    if (totalChars <= 0) {
      return (clampedNodeIdx / chapterNodes.length).clamp(0.0, 1.0);
    }

    final clampedCharOffset = currentNodeChars > 0
        ? charOffset.clamp(0, currentNodeChars)
        : 0;
    return ((priorChars + clampedCharOffset) / totalChars).clamp(0.0, 1.0);
  }

  static int _nodeCharLength(DocumentNode node) {
    if (node is ParagraphNode) return node.plainText.length;
    if (node is HeadingNode) return node.plainText.length;
    return 0;
  }

  /// Formats a book progress fraction in `[0.0, 1.0]` into a display integer
  /// percentage. Shows `100` only when truly at the end (`>= 0.999`).
  static int formatProgressPercent(double fraction) {
    final clamped = fraction.isNaN ? 0.0 : fraction.clamp(0.0, 1.0);
    if (clamped >= 0.999) return 100;
    return (clamped * 100).round().clamp(0, 99);
  }
}
