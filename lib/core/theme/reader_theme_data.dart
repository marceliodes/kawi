import 'package:material_ui/material_ui.dart';

@immutable
class ReaderThemeData {
  const ReaderThemeData({
    required this.bgCanvas,
    required this.bgCard,
    required this.bgDock,
    required this.textPrimary,
    required this.textMuted,
    required this.accent,
    required this.ttsHighlight,
    required this.borderSubtle,
    required this.isDark,
    this.isHighContrast = false,
  });

  final Color bgCanvas;
  final Color bgCard;
  final Color bgDock;
  final Color textPrimary;
  final Color textMuted;
  final Color accent;
  final Color ttsHighlight;
  final Color borderSubtle;
  final bool isDark;
  final bool isHighContrast;

  Color get hoverOverlay => isDark
      ? const Color.fromRGBO(255, 255, 255, 0.06)
      : const Color.fromRGBO(0, 0, 0, 0.04);

  Color get pdfPageSurface =>
      bgCard.computeLuminance() >= bgCanvas.computeLuminance()
          ? bgCard
          : bgCanvas;

  Color get pdfViewportBackdrop {
    if (isDark) {
      return Color.lerp(bgCanvas, Colors.black, 0.25) ?? bgCanvas;
    }
    final darkerBase =
        bgCanvas.computeLuminance() <= bgCard.computeLuminance()
            ? bgCanvas
            : bgCard;
    return Color.lerp(darkerBase, borderSubtle, 0.50) ?? darkerBase;
  }

  Color get pdfPageBorder => borderSubtle;

  List<BoxShadow> get pdfPageShadows => isDark
      ? [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.32),
            blurRadius: 12,
            offset: const Offset(0, 3),
          ),
        ]
      : [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.06),
            blurRadius: 10,
            offset: const Offset(0, 2),
          ),
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.03),
            blurRadius: 2,
            offset: const Offset(0, 1),
          ),
        ];
}
