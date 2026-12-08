import 'package:flutter/material.dart';

import '../../../core/theme/reader_theme.dart';
import '../../../core/theme/spacing.dart';
import '../../../core/theme/typography.dart';

/// Shared layout constants for framed PDF page sheets and inter-page separators.
abstract final class PdfPageLayoutMetrics {
  static const double pageGap = 16.0;
  static const double dividerTopSpacing = Spacing.xs;
  static const double compactBreakpoint = 600.0;
  static const double compactOuterHorizontalPadding = Spacing.sm;
  static const double compactSheetInset = Spacing.md;
  static const double desktopSheetInset = Spacing.lg;
  static const double borderWidth = 1.0;
}

/// Renders an individual PDF page inside a framed, elevated paper sheet.
class PdfPageSheet extends StatelessWidget {
  const PdfPageSheet({
    super.key,
    required this.theme,
    required this.isCompact,
    required this.child,
  });

  final ReaderThemeData theme;
  final bool isCompact;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: EdgeInsets.all(
        isCompact
            ? PdfPageLayoutMetrics.compactSheetInset
            : PdfPageLayoutMetrics.desktopSheetInset,
      ),
      decoration: BoxDecoration(
        color: theme.pdfPageSurface,
        borderRadius: BorderRadius.circular(Radii.sm),
        border: Border.all(
          color: theme.pdfPageBorder,
          width: PdfPageLayoutMetrics.borderWidth,
        ),
        boxShadow: theme.pdfPageShadows,
      ),
      child: child,
    );
  }
}

/// Renders an unobtrusive page number caption in the gap beneath a PDF page sheet.
class PdfPageFooterDivider extends StatelessWidget {
  const PdfPageFooterDivider({
    super.key,
    required this.pageNumber,
    required this.pageCount,
    required this.isLastPage,
    required this.theme,
  });

  final int pageNumber;
  final int pageCount;
  final bool isLastPage;
  final ReaderThemeData theme;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(
        top: PdfPageLayoutMetrics.dividerTopSpacing,
        bottom: isLastPage
            ? PdfPageLayoutMetrics.dividerTopSpacing
            : PdfPageLayoutMetrics.pageGap,
      ),
      child: Center(
        child: Text(
          'Page $pageNumber of $pageCount',
          style: AppTypography.micro.copyWith(
            color: theme.textMuted.withValues(alpha: 0.85),
            letterSpacing: 0.4,
          ),
        ),
      ),
    );
  }
}
