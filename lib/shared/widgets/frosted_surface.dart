import 'dart:ui' show ImageFilter, TileMode;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/reader_theme.dart';
import '../../features/reader/providers/reader_settings_provider.dart';

/// Reusable GPU-safe frosted-glass surface for reader bars, the floating TTS
/// island, and modal dialogs.
///
/// Uses a standard clipped [BackdropFilter] with [TileMode.clamp] and a cached
/// [ImageFilter] instance (avoiding `BackdropGroup` to prevent Impeller
/// save-layer offset issues). Automatically falls back to a crisp 100% opaque
/// theme surface with a 1px border when:
/// - [suspendBlur] is true (e.g., while a modal dialog is open above it),
/// - a High Contrast theme preset is active,
/// - `MediaQuery.highContrastOf(context)` is true, or
/// - the user enables `reduceTransparency` in settings.
class FrostedSurface extends ConsumerWidget {
  const FrostedSurface({
    super.key,
    required this.child,
    this.borderRadius,
    this.border,
    this.solidBorder,
    this.blurSigma = defaultBlurSigma,
    this.tintOpacity = defaultBarTintOpacity,
    this.baseColor,
    this.boxShadow,
    this.padding,
    this.suspendBlur = false,
  });

  static const double defaultBlurSigma = 14.0;
  static const double defaultBarTintOpacity = 0.82;
  static const double defaultSheetTintOpacity = 0.87;

  static final ImageFilter _defaultBlurFilter = ImageFilter.blur(
    sigmaX: defaultBlurSigma,
    sigmaY: defaultBlurSigma,
    tileMode: TileMode.clamp,
  );
  static final Map<double, ImageFilter> _blurFilterCache = {
    defaultBlurSigma: _defaultBlurFilter,
  };

  static ImageFilter _filterForSigma(double sigma) {
    final clamped = sigma.clamp(12.0, 16.0);
    if (clamped == defaultBlurSigma) return _defaultBlurFilter;
    return _blurFilterCache.putIfAbsent(
      clamped,
      () => ImageFilter.blur(
        sigmaX: clamped,
        sigmaY: clamped,
        tileMode: TileMode.clamp,
      ),
    );
  }

  final Widget child;
  final BorderRadius? borderRadius;
  final BoxBorder? border;
  final BoxBorder? solidBorder;
  final double blurSigma;
  final double tintOpacity;
  final Color? baseColor;
  final List<BoxShadow>? boxShadow;
  final EdgeInsetsGeometry? padding;
  final bool suspendBlur;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = ReaderTheme.of(context);
    final reduceTransparency = ref.watch(
      readerSettingsProvider.select((s) => s.reduceTransparency),
    );
    final highContrastOs = MediaQuery.highContrastOf(context);
    final shouldBypassBlur =
        suspendBlur ||
        theme.isHighContrast ||
        highContrastOs ||
        reduceTransparency;

    final effectiveBaseColor = baseColor ?? theme.bgCard;

    if (shouldBypassBlur) {
      final resolvedSolidBorder =
          solidBorder ??
          border ??
          Border.all(color: theme.borderSubtle, width: 1.0);
      return DecoratedBox(
        decoration: BoxDecoration(
          color: effectiveBaseColor.withValues(alpha: 1.0),
          borderRadius: borderRadius,
          border: resolvedSolidBorder,
          boxShadow: boxShadow,
        ),
        child: padding != null ? Padding(padding: padding!, child: child) : child,
      );
    }

    final hairlineColor = theme.isDark
        ? Colors.white.withValues(alpha: 0.12)
        : Colors.black.withValues(alpha: 0.10);
    final resolvedBorder =
        border ?? Border.all(color: hairlineColor, width: 1.0);

    final innerContent = DecoratedBox(
      decoration: BoxDecoration(
        color: effectiveBaseColor.withValues(alpha: tintOpacity),
        borderRadius: borderRadius,
        border: resolvedBorder,
      ),
      child: padding != null ? Padding(padding: padding!, child: child) : child,
    );

    final filtered = BackdropFilter(
      filter: _filterForSigma(blurSigma),
      child: innerContent,
    );

    final clipped = borderRadius != null
        ? ClipRRect(borderRadius: borderRadius!, child: filtered)
        : ClipRect(child: filtered);

    if (boxShadow != null && boxShadow!.isNotEmpty) {
      return DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: borderRadius,
          boxShadow: boxShadow,
        ),
        child: clipped,
      );
    }

    return clipped;
  }
}
