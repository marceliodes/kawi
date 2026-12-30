import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/theme/accessibility_palette.dart';
import '../../../core/theme/reader_theme_data.dart';
import '../models/reader_settings.dart';
import '../services/pdf_highlight_mapper.dart';

/// Paint specification for a persisted user highlight on a PDF page, expressed
/// in normalized (`0.0..1.0`) page coordinates so it scales cleanly at any zoom.
@immutable
class PdfSavedHighlightPaint {
  const PdfSavedHighlightPaint({
    required this.normalizedRects,
    required this.color,
    this.isUnderline = false,
  });

  final List<Rect> normalizedRects;
  final Color color;
  final bool isUnderline;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PdfSavedHighlightPaint &&
          runtimeType == other.runtimeType &&
          color == other.color &&
          isUnderline == other.isUnderline &&
          listEquals(normalizedRects, other.normalizedRects);

  @override
  int get hashCode =>
      Object.hash(color, isUnderline, Object.hashAll(normalizedRects));
}

/// Paints persisted user highlights, geometric TTS sentence highlights,
/// in-book search match rectangles, and active text selection highlights on
/// top of a rasterized PDF page.
class PdfPageOverlayPainter extends CustomPainter {
  const PdfPageOverlayPainter({
    required this.pageWidth,
    required this.pageHeight,
    required this.theme,
    this.savedHighlights = const [],
    this.passiveSearchRects = const [],
    this.activeSearchRects = const [],
    this.ttsRects = const [],
    this.ttsHighlightStyle = TtsHighlightStyle.background,
    this.colorblindSafe = false,
    this.activeSelectionNormalizedRects = const [],
  });

  final double pageWidth;
  final double pageHeight;
  final ReaderThemeData theme;
  final List<PdfSavedHighlightPaint> savedHighlights;
  final List<Rect> passiveSearchRects;
  final List<Rect> activeSearchRects;
  final List<Rect> ttsRects;
  final TtsHighlightStyle ttsHighlightStyle;
  final bool colorblindSafe;
  final List<Rect> activeSelectionNormalizedRects;

  @override
  void paint(Canvas canvas, Size size) {
    if (pageWidth <= 0 || pageHeight <= 0 || size.isEmpty) return;

    // 1. Saved user highlights (normalized 0.0..1.0 coordinates)
    if (savedHighlights.isNotEmpty) {
      for (final hl in savedHighlights) {
        if (hl.normalizedRects.isEmpty) continue;
        if (hl.isUnderline) {
          final underlinePaint = Paint()
            ..color = hl.color
            ..strokeWidth = 2.0
            ..style = PaintingStyle.stroke;
          for (final nr in hl.normalizedRects) {
            final rect = _paddedNormalizedWidgetRect(nr, size);
            if (rect != Rect.zero) {
              canvas.drawLine(
                Offset(rect.left, rect.bottom),
                Offset(rect.right, rect.bottom),
                underlinePaint,
              );
            }
          }
        } else {
          final fillPaint = Paint()
            ..color = hl.color.withValues(alpha: theme.isDark ? 0.42 : 0.35)
            ..style = PaintingStyle.fill;
          for (final nr in hl.normalizedRects) {
            final rect = _paddedNormalizedWidgetRect(nr, size);
            if (rect != Rect.zero) {
              canvas.drawRRect(
                RRect.fromRectAndRadius(rect, const Radius.circular(2)),
                fillPaint,
              );
            }
          }
        }
      }
    }

    // 2. Passive search match highlights
    if (passiveSearchRects.isNotEmpty) {
      final passivePaint = Paint()
        ..color = AccessibilityPalette.resolvePassiveSearchFill(
          theme: theme,
          colorblindSafe: colorblindSafe,
        )
        ..style = PaintingStyle.fill;

      for (final pdfRect in passiveSearchRects) {
        final rect = _paddedWidgetRect(pdfRect, size);
        if (rect != Rect.zero) {
          canvas.drawRRect(
            RRect.fromRectAndRadius(rect, const Radius.circular(2)),
            passivePaint,
          );
        }
      }
    }

    // 3. Active search match highlights (high-contrast fill + accent underline)
    if (activeSearchRects.isNotEmpty) {
      final activeFill = Paint()
        ..color = AccessibilityPalette.resolveActiveSearchFill(
          theme: theme,
          colorblindSafe: colorblindSafe,
        )
        ..style = PaintingStyle.fill;
      final activeUnderline = Paint()
        ..color = AccessibilityPalette.resolveTtsUnderlineColor(
          theme: theme,
          colorblindSafe: colorblindSafe,
        )
        ..strokeWidth = 2.5
        ..style = PaintingStyle.stroke;

      for (final pdfRect in activeSearchRects) {
        final rect = _paddedWidgetRect(pdfRect, size);
        if (rect != Rect.zero) {
          canvas.drawRRect(
            RRect.fromRectAndRadius(rect, const Radius.circular(2)),
            activeFill,
          );
          canvas.drawLine(
            Offset(rect.left, rect.bottom),
            Offset(rect.right, rect.bottom),
            activeUnderline,
          );
        }
      }
    }

    // 4. TTS sentence highlights (Fill, Underline, or Fill + Underline)
    if (ttsRects.isNotEmpty) {
      final ttsFill = ttsHighlightStyle.hasFill
          ? (Paint()
              ..color = AccessibilityPalette.resolveTtsFillColor(
                theme: theme,
                colorblindSafe: colorblindSafe,
              )
              ..style = PaintingStyle.fill)
          : null;
      final ttsUnderline = ttsHighlightStyle.hasUnderline
          ? (Paint()
              ..color = AccessibilityPalette.resolveTtsUnderlineColor(
                theme: theme,
                colorblindSafe: colorblindSafe,
              )
              ..strokeWidth = 2.0
              ..style = PaintingStyle.stroke)
          : null;

      for (final pdfRect in ttsRects) {
        final rect = _paddedWidgetRect(pdfRect, size);
        if (rect != Rect.zero) {
          if (ttsFill != null) {
            canvas.drawRRect(
              RRect.fromRectAndRadius(rect, const Radius.circular(2)),
              ttsFill,
            );
          }
          if (ttsUnderline != null) {
            canvas.drawLine(
              Offset(rect.left, rect.bottom),
              Offset(rect.right, rect.bottom),
              ttsUnderline,
            );
          }
        }
      }
    }

    // 5. Active text selection highlights (normalized 0.0..1.0 coordinates)
    if (activeSelectionNormalizedRects.isNotEmpty) {
      final selectionFill = Paint()
        ..color = theme.accent.withValues(alpha: theme.isDark ? 0.34 : 0.26)
        ..style = PaintingStyle.fill;
      final stemPaint = Paint()
        ..color = theme.accent
        ..strokeWidth = 2.0
        ..style = PaintingStyle.stroke;

      Rect? firstPainted;
      Rect? lastPainted;
      for (final nr in activeSelectionNormalizedRects) {
        final rect = _paddedNormalizedWidgetRect(nr, size);
        if (rect != Rect.zero) {
          firstPainted ??= rect;
          lastPainted = rect;
          canvas.drawRRect(
            RRect.fromRectAndRadius(rect, const Radius.circular(2)),
            selectionFill,
          );
        }
      }
      if (firstPainted != null && lastPainted != null) {
        canvas.drawLine(
          Offset(firstPainted.left, firstPainted.top),
          Offset(firstPainted.left, firstPainted.bottom),
          stemPaint,
        );
        canvas.drawLine(
          Offset(lastPainted.right, lastPainted.top),
          Offset(lastPainted.right, lastPainted.bottom),
          stemPaint,
        );
      }
    }
  }

  Rect _paddedWidgetRect(Rect pdfRect, Size size) {
    final scaled = PdfHighlightMapper.scalePdfRectToWidget(
      pdfRect,
      pageWidth: pageWidth,
      pageHeight: pageHeight,
      widgetSize: size,
    );
    if (scaled == Rect.zero) return Rect.zero;
    return Rect.fromLTRB(
      (scaled.left - 1.5).clamp(0.0, size.width),
      (scaled.top - 1.0).clamp(0.0, size.height),
      (scaled.right + 1.5).clamp(0.0, size.width),
      (scaled.bottom + 1.0).clamp(0.0, size.height),
    );
  }

  Rect _paddedNormalizedWidgetRect(Rect normalizedRect, Size size) {
    final scaled = PdfHighlightMapper.scaleNormalizedRectToWidget(
      normalizedRect,
      widgetSize: size,
    );
    if (scaled == Rect.zero) return Rect.zero;
    return Rect.fromLTRB(
      (scaled.left - 1.5).clamp(0.0, size.width),
      (scaled.top - 1.0).clamp(0.0, size.height),
      (scaled.right + 1.5).clamp(0.0, size.width),
      (scaled.bottom + 1.0).clamp(0.0, size.height),
    );
  }

  @override
  bool shouldRepaint(covariant PdfPageOverlayPainter oldDelegate) {
    return pageWidth != oldDelegate.pageWidth ||
        pageHeight != oldDelegate.pageHeight ||
        theme != oldDelegate.theme ||
        ttsHighlightStyle != oldDelegate.ttsHighlightStyle ||
        colorblindSafe != oldDelegate.colorblindSafe ||
        !listEquals(savedHighlights, oldDelegate.savedHighlights) ||
        !listEquals(passiveSearchRects, oldDelegate.passiveSearchRects) ||
        !listEquals(activeSearchRects, oldDelegate.activeSearchRects) ||
        !listEquals(ttsRects, oldDelegate.ttsRects) ||
        !listEquals(
          activeSelectionNormalizedRects,
          oldDelegate.activeSelectionNormalizedRects,
        );
  }
}
