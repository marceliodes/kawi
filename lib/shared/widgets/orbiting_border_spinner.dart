import 'dart:async';

import 'package:material_ui/material_ui.dart';

/// Wraps a rounded-rectangle or pill-shaped [child] with a non-blocking,
/// orbiting perimeter loading stroke that adapts live to [child]'s size.
///
/// Includes an anti-flicker grace [delay] so brief operations complete without
/// ever revealing the indicator, and smooth fade-in / fade-out transitions when
/// it does appear.
class OrbitingBorderSpinner extends StatefulWidget {
  const OrbitingBorderSpinner({
    super.key,
    required this.isLoading,
    required this.borderRadius,
    required this.color,
    required this.child,
    this.strokeWidth = 2.0,
    this.arcFraction = 0.24,
    this.delay = const Duration(milliseconds: 150),
    this.fadeInDuration = const Duration(milliseconds: 150),
    this.fadeOutDuration = const Duration(milliseconds: 200),
    this.orbitDuration = const Duration(milliseconds: 1300),
  });

  final bool isLoading;
  final double borderRadius;
  final Color color;
  final Widget child;
  final double strokeWidth;
  final double arcFraction;
  final Duration delay;
  final Duration fadeInDuration;
  final Duration fadeOutDuration;
  final Duration orbitDuration;

  @override
  State<OrbitingBorderSpinner> createState() => _OrbitingBorderSpinnerState();
}

class _OrbitingBorderSpinnerState extends State<OrbitingBorderSpinner>
    with TickerProviderStateMixin {
  Timer? _delayTimer;
  late final AnimationController _orbitController;
  late final AnimationController _opacityController;
  late final CurvedAnimation _curvedOpacity;
  late final Listenable _repaintListenable;

  @override
  void initState() {
    super.initState();
    _orbitController = AnimationController(
      vsync: this,
      duration: widget.orbitDuration,
    );
    _opacityController = AnimationController(
      vsync: this,
      duration: widget.fadeInDuration,
      reverseDuration: widget.fadeOutDuration,
    );
    _curvedOpacity = CurvedAnimation(
      parent: _opacityController,
      curve: Curves.easeOut,
      reverseCurve: Curves.easeIn,
    );
    _opacityController.addStatusListener(_handleOpacityStatusChanged);
    _repaintListenable = Listenable.merge([
      _orbitController,
      _curvedOpacity,
    ]);

    if (widget.isLoading) {
      _scheduleReveal();
    }
  }

  @override
  void didUpdateWidget(covariant OrbitingBorderSpinner oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (oldWidget.orbitDuration != widget.orbitDuration) {
      _orbitController.duration = widget.orbitDuration;
      if (_orbitController.isAnimating) {
        _orbitController.repeat();
      }
    }
    if (oldWidget.fadeInDuration != widget.fadeInDuration) {
      _opacityController.duration = widget.fadeInDuration;
    }
    if (oldWidget.fadeOutDuration != widget.fadeOutDuration) {
      _opacityController.reverseDuration = widget.fadeOutDuration;
    }

    if (widget.isLoading != oldWidget.isLoading) {
      if (widget.isLoading) {
        _scheduleReveal();
      } else {
        _hideSpinner();
      }
    }
  }

  void _handleOpacityStatusChanged(AnimationStatus status) {
    if (status == AnimationStatus.dismissed && !widget.isLoading) {
      _orbitController.stop();
      _orbitController.value = 0.0;
    }
  }

  void _scheduleReveal() {
    _delayTimer?.cancel();
    _delayTimer = null;

    // If already visible or fading out, resume immediately without waiting.
    if (_opacityController.value > 0.0 ||
        _opacityController.status == AnimationStatus.forward) {
      if (!_orbitController.isAnimating) {
        _orbitController.repeat();
      }
      _opacityController.forward();
      return;
    }

    if (widget.delay <= Duration.zero) {
      _showSpinner();
      return;
    }

    _delayTimer = Timer(widget.delay, () {
      _delayTimer = null;
      if (!mounted || !widget.isLoading) return;
      _showSpinner();
    });
  }

  void _showSpinner() {
    if (!_orbitController.isAnimating) {
      _orbitController.repeat();
    }
    _opacityController.forward();
  }

  void _hideSpinner() {
    _delayTimer?.cancel();
    _delayTimer = null;
    if (_opacityController.value > 0.0 ||
        _opacityController.status == AnimationStatus.forward) {
      _opacityController.reverse();
    } else if (_orbitController.isAnimating) {
      _orbitController.stop();
      _orbitController.value = 0.0;
    }
  }

  @override
  void dispose() {
    _delayTimer?.cancel();
    _delayTimer = null;
    _opacityController.removeStatusListener(_handleOpacityStatusChanged);
    _curvedOpacity.dispose();
    _orbitController.dispose();
    _opacityController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.passthrough,
      children: [
        widget.child,
        Positioned.fill(
          child: IgnorePointer(
            child: RepaintBoundary(
              child: CustomPaint(
                key: const ValueKey('orbiting_border_spinner_paint'),
                painter: OrbitingBorderPainter(
                  orbit: _orbitController,
                  opacity: _curvedOpacity,
                  color: widget.color,
                  borderRadius: widget.borderRadius,
                  strokeWidth: widget.strokeWidth,
                  arcFraction: widget.arcFraction,
                  repaint: _repaintListenable,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Custom painter that renders a tapered gradient comet stroke orbiting the
/// rounded-pill perimeter computed dynamically from the widget's live [Size].
class OrbitingBorderPainter extends CustomPainter {
  OrbitingBorderPainter({
    required this.orbit,
    required this.opacity,
    required this.color,
    required this.borderRadius,
    required this.strokeWidth,
    required this.arcFraction,
    required Listenable repaint,
  }) : super(repaint: repaint);

  static const int _segmentCount = 20;

  final Animation<double> orbit;
  final Animation<double> opacity;
  final Color color;
  final double borderRadius;
  final double strokeWidth;
  final double arcFraction;

  @override
  void paint(Canvas canvas, Size size) {
    final currentOpacity = opacity.value;
    if (currentOpacity <= 0.001 || size.isEmpty) return;

    final inset = strokeWidth / 2;
    final rect = Rect.fromLTWH(
      inset,
      inset,
      (size.width - strokeWidth).clamp(0.0, size.width),
      (size.height - strokeWidth).clamp(0.0, size.height),
    );
    if (rect.width <= 0 || rect.height <= 0) return;

    final effectiveRadius = borderRadius.clamp(0.0, rect.shortestSide / 2);
    final path = Path()
      ..addRRect(RRect.fromRectAndRadius(rect, Radius.circular(effectiveRadius)));

    final metrics = path.computeMetrics().toList(growable: false);
    if (metrics.isEmpty) return;
    final metric = metrics.first;
    final totalLength = metric.length;
    if (totalLength <= 0) return;

    final arcLength = totalLength * arcFraction.clamp(0.02, 0.9);
    final headDistance = (orbit.value % 1.0) * totalLength;
    final tailStart = headDistance - arcLength;
    final segLength = arcLength / _segmentCount;

    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..isAntiAlias = true;

    for (var i = 0; i < _segmentCount; i++) {
      // Quadratic alpha ramp: subtle transparent tail -> solid accent head.
      final progress = (i + 1) / _segmentCount;
      final segAlpha = (progress * progress) * currentOpacity * color.a;
      if (segAlpha <= 0.001) continue;

      var segStart = tailStart + i * segLength;
      var segEnd = segStart + segLength * 1.08; // Slight overlap avoids seams.

      // Normalize into [0, totalLength).
      segStart %= totalLength;
      if (segStart < 0) segStart += totalLength;
      segEnd = segStart + segLength * 1.08;

      paint.color = color.withValues(alpha: segAlpha.clamp(0.0, 1.0));

      if (segEnd <= totalLength) {
        canvas.drawPath(metric.extractPath(segStart, segEnd), paint);
      } else {
        canvas.drawPath(metric.extractPath(segStart, totalLength), paint);
        final wrapEnd = segEnd - totalLength;
        if (wrapEnd > 0) {
          canvas.drawPath(metric.extractPath(0.0, wrapEnd), paint);
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant OrbitingBorderPainter oldDelegate) {
    return oldDelegate.color != color ||
        oldDelegate.borderRadius != borderRadius ||
        oldDelegate.strokeWidth != strokeWidth ||
        oldDelegate.arcFraction != arcFraction ||
        oldDelegate.orbit != orbit ||
        oldDelegate.opacity != opacity;
  }
}
