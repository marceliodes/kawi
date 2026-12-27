import 'dart:io';

import 'package:flutter/foundation.dart';

/// Threading configuration for an ONNX Runtime inference session.
@immutable
class OnnxThreadConfig {
  const OnnxThreadConfig({
    required this.intraOpNumThreads,
    required this.interOpNumThreads,
    required this.totalProcessors,
  });

  final int intraOpNumThreads;
  final int interOpNumThreads;
  final int totalProcessors;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is OnnxThreadConfig &&
          runtimeType == other.runtimeType &&
          intraOpNumThreads == other.intraOpNumThreads &&
          interOpNumThreads == other.interOpNumThreads &&
          totalProcessors == other.totalProcessors;

  @override
  int get hashCode =>
      Object.hash(intraOpNumThreads, interOpNumThreads, totalProcessors);

  @override
  String toString() =>
      'OnnxThreadConfig(intraOp: $intraOpNumThreads, interOp: $interOpNumThreads, cores: $totalProcessors)';
}

/// Computes dynamic ONNX Runtime thread counts based on [processorCount]
/// (defaulting to [Platform.numberOfProcessors]) and [isAndroid] (defaulting
/// to `!kIsWeb && Platform.isAndroid`).
///
/// Reserves CPU cores for Flutter's UI, raster, audio playback, and OS threads
/// so scrolling and rendering stay at 60fps during background neural synthesis.
/// Because desktop ONNX Runtime runs on a dedicated native worker thread,
/// 4-core desktops use `2` intra-op threads (leaving 2 cores for UI/audio).
/// On Android big.LITTLE SoCs with `> 4` cores, caps intra-op threads to `2`
/// so inference stays on performance cores instead of stalling on efficiency cores.
OnnxThreadConfig computeOnnxThreadConfig({
  int? processorCount,
  bool? isAndroid,
}) {
  final cores = (processorCount ?? Platform.numberOfProcessors).clamp(1, 128);
  final effectiveIsAndroid = isAndroid ?? (!kIsWeb && Platform.isAndroid);

  final int intraOp;
  if (cores <= 3) {
    intraOp = 1;
  } else if (cores == 4) {
    intraOp = effectiveIsAndroid ? 1 : 2;
  } else if (effectiveIsAndroid) {
    intraOp = 2;
  } else if (cores <= 8) {
    intraOp = (cores - 3).clamp(2, 6);
  } else {
    intraOp = (cores - 4).clamp(4, 6);
  }

  return OnnxThreadConfig(
    intraOpNumThreads: intraOp,
    interOpNumThreads: 1,
    totalProcessors: cores,
  );
}

/// Computes adaptive lookahead synthesis depth based on [processorCount]
/// (defaulting to [Platform.numberOfProcessors]) and [isAndroid] (defaulting
/// to `!kIsWeb && Platform.isAndroid`).
///
/// Always uses `1` on Android so 8-core big.LITTLE 4 GB phones (e.g., Poco M5)
/// never pre-synthesize 3 sentences ahead. On desktop, uses `1` on `<= 4` core
/// machines and `3` on higher-core CPUs.
int computeLookaheadDepth({int? processorCount, bool? isAndroid}) {
  final effectiveIsAndroid = isAndroid ?? (!kIsWeb && Platform.isAndroid);
  if (effectiveIsAndroid) return 1;
  final cores = (processorCount ?? Platform.numberOfProcessors).clamp(1, 128);
  return cores <= 4 ? 1 : 3;
}

/// Lightweight, release-safe telemetry helper tracking TTFA, underruns, and
/// a bounded rolling median RTF window.
class TtsTelemetryTracker {
  static const int maxRtfSamples = 5;

  int _underrunCount = 0;
  int _lastTtfaMs = 0;
  Stopwatch? _ttfaStopwatch;
  final List<double> _recentRtfs = <double>[];

  int get underrunCount => _underrunCount;
  int get lastTtfaMs => _lastTtfaMs;

  double get medianRtf {
    if (_recentRtfs.isEmpty) return 0.0;
    final sorted = List<double>.from(_recentRtfs)..sort();
    final mid = sorted.length ~/ 2;
    if (sorted.length.isOdd) {
      return sorted[mid];
    }
    return (sorted[mid - 1] + sorted[mid]) / 2.0;
  }

  void startTtfaTimer() {
    _ttfaStopwatch = Stopwatch()..start();
  }

  int stopTtfaTimer() {
    final sw = _ttfaStopwatch;
    if (sw == null) return _lastTtfaMs;
    sw.stop();
    _lastTtfaMs = sw.elapsedMilliseconds;
    _ttfaStopwatch = null;
    return _lastTtfaMs;
  }

  void recordUnderrun() {
    _underrunCount++;
  }

  void recordRtf(double rtf) {
    if (!rtf.isFinite || rtf <= 0.0) return;
    _recentRtfs.add(rtf);
    if (_recentRtfs.length > maxRtfSamples) {
      _recentRtfs.removeAt(0);
    }
  }

  void reset() {
    _underrunCount = 0;
    _lastTtfaMs = 0;
    _ttfaStopwatch = null;
    _recentRtfs.clear();
  }

  static double computeRtf({
    required int synthesisMs,
    required int audioDurationMs,
  }) {
    if (audioDurationMs <= 0) return 0.0;
    return synthesisMs / audioDurationMs;
  }
}
