import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../../core/theme/reader_theme_data.dart';
import '../models/reader_settings.dart';
import '../services/pdf_highlight_mapper.dart';

/// Paints geometric TTS sentence and in-book search highlight rectangles on top
/// of a rasterized PDF page.
class PdfPageOverlayPainter extends CustomPainter {
  const PdfPageOverlayPainter({
    required this.pageWidth,
    required this.pageHeight,
    required this.theme,
    this.passiveSearchRects = const [],
    this.activeSearchRects = const [],
    this.ttsRects = const [],
    this.ttsHighlightStyle = TtsHighlightStyle.background,
  });

  final double pageWidth;
  final double pageHeight;
  final ReaderThemeData theme;
  final List<Rect> passiveSearchRects;
  final List<Rect> activeSearchRects;
  final List<Rect> ttsRects;
  final TtsHighlightStyle ttsHighlightStyle;

  @override
  void paint(Canvas canvas, Size size) {
    if (pageWidth <= 0 || pageHeight <= 0 || size.isEmpty) return;

    // 1. Passive search match highlights
    if (passiveSearchRects.isNotEmpty) {
      final passivePaint = Paint()
        ..color = theme.isDark
            ? const Color(0xFFFFEB3B).withValues(alpha: 0.35)
            : const Color(0xFFFFD54F).withValues(alpha: 0.45)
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

    // 2. Active search match highlights (high-contrast amber + accent underline)
    if (activeSearchRects.isNotEmpty) {
      final activeFill = Paint()
        ..color = theme.isDark
            ? const Color(0xFFFF9800).withValues(alpha: 0.65)
            : const Color(0xFFFF9800).withValues(alpha: 0.50)
        ..style = PaintingStyle.fill;
      final activeUnderline = Paint()
        ..color = theme.accent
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

    // 3. TTS sentence highlights
    if (ttsRects.isNotEmpty) {
      if (ttsHighlightStyle == TtsHighlightStyle.underline) {
        final ttsUnderline = Paint()
          ..color = theme.accent
          ..strokeWidth = 2.0
          ..style = PaintingStyle.stroke;

        for (final pdfRect in ttsRects) {
          final rect = _paddedWidgetRect(pdfRect, size);
          if (rect != Rect.zero) {
            canvas.drawLine(
              Offset(rect.left, rect.bottom),
              Offset(rect.right, rect.bottom),
              ttsUnderline,
            );
          }
        }
      } else {
        final ttsFill = Paint()
          ..color = theme.ttsHighlight
          ..style = PaintingStyle.fill;

        for (final pdfRect in ttsRects) {
          final rect = _paddedWidgetRect(pdfRect, size);
          if (rect != Rect.zero) {
            canvas.drawRRect(
              RRect.fromRectAndRadius(rect, const Radius.circular(2)),
              ttsFill,
            );
          }
        }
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

  @override
  bool shouldRepaint(covariant PdfPageOverlayPainter oldDelegate) {
    return pageWidth != oldDelegate.pageWidth ||
        pageHeight != oldDelegate.pageHeight ||
        theme != oldDelegate.theme ||
        ttsHighlightStyle != oldDelegate.ttsHighlightStyle ||
        !listEquals(passiveSearchRects, oldDelegate.passiveSearchRects) ||
        !listEquals(activeSearchRects, oldDelegate.activeSearchRects) ||
        !listEquals(ttsRects, oldDelegate.ttsRects);
  }
}
