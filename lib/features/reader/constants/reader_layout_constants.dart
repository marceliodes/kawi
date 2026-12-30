import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

/// Single source of truth for EPUB pagination viewport measurements and padding metrics.
abstract final class EpubPaginationMetrics {
  /// Top padding for paginated EPUB view, allowing room for auto-hiding header and status area.
  static const double topPadding = 64.0; // Spacing.xl + 32.0

  /// Bottom padding for paginated EPUB view, lean clean margin without bottom status bar bloat.
  static const double bottomPadding = 24.0;

  /// Exact fixed height for the page counter & chapter header row.
  static const double pageHeaderHeight = 32.0;

  /// Spacing between paragraphs.
  static const double paragraphSpacing = 16.0;

  /// Reserved bottom headroom for zero-reflow footer and floating overlays (e.g. TTS bar).
  static const double bottomHeadroom = 72.0;

  /// Total vertical chrome subtracted from the viewport constraints to get the content height:
  /// top padding (64.0) + bottom padding (24.0) + page header row height (32.0) = 120.0px.
  static const double verticalChromeHeight =
      topPadding + bottomPadding + pageHeaderHeight;

  /// Proportional scale factor for chapter opening raised initial caps.
  static const double dropCapScale = 2.4;

  /// Uniform strut style ensuring exact mathematical line-height parity
  /// between TextPainter measurement and widget rendering.
  ///
  /// When [hasDropCap] is true, [forceStrutHeight] is disabled so line 1
  /// expands upward naturally to fit the enlarged initial without clipping.
  static StrutStyle strutStyleFor(TextStyle style, {bool hasDropCap = false}) =>
      StrutStyle(
        fontFamily: style.fontFamily,
        fontSize: style.fontSize,
        height: style.height,
        forceStrutHeight: !hasDropCap,
      );

  /// TextStyle applied to a drop-cap segment relative to [baseStyle].
  static TextStyle dropCapStyleFor(
    TextStyle baseStyle, {
    bool isItalic = false,
  }) => TextStyle(
    fontSize: ((baseStyle.fontSize ?? 16.0) * dropCapScale).clamp(24.0, 84.0),
    fontWeight: FontWeight.w700,
    fontStyle: isItalic ? FontStyle.italic : null,
    height: 1.0,
  );

  /// Effective top padding taking system status bar / cutout insets into account.
  /// Keeps the existing [topPadding] floor (64.0) for standard status bars and desktop.
  static double effectiveTopPadding(double topInset) =>
      math.max(topPadding, topInset + 16.0);

  /// Effective bottom padding taking navigation bar insets into account.
  static double effectiveBottomPadding(double bottomInset) =>
      bottomPadding + bottomInset;

  /// Calculates the exact content column width for pagination and canvas constraints.
  static double computeColumnWidth({
    required double viewportWidth,
    required double horizontalPadding,
    required double maxContentWidth,
    double horizontalInset = 0.0,
  }) {
    return (viewportWidth - horizontalInset - (horizontalPadding * 2)).clamp(
      100.0,
      maxContentWidth,
    );
  }

  /// Calculates the exact content column height for pagination and canvas constraints.
  static double computeColumnHeight(
    double viewportHeight, {
    double topInset = 0.0,
    double bottomInset = 0.0,
  }) {
    final verticalChrome =
        effectiveTopPadding(topInset) +
        effectiveBottomPadding(bottomInset) +
        pageHeaderHeight;
    return (viewportHeight - verticalChrome).clamp(100.0, viewportHeight);
  }
}
