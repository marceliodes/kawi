import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/features/tts/services/onnx_thread_profiler.dart';

void main() {
  group('computeOnnxThreadConfig', () {
    test('reserves cores on <= 4 core CPUs (intraOp: 1, interOp: 1)', () {
      for (final cores in [1, 2, 3, 4]) {
        expect(
          computeOnnxThreadConfig(processorCount: cores),
          OnnxThreadConfig(
            intraOpNumThreads: 1,
            interOpNumThreads: 1,
            totalProcessors: cores,
          ),
        );
      }
    });

    test('reserves 3 cores on 5-8 core laptops', () {
      expect(
        computeOnnxThreadConfig(processorCount: 6),
        const OnnxThreadConfig(
          intraOpNumThreads: 3,
          interOpNumThreads: 1,
          totalProcessors: 6,
        ),
      );
      expect(
        computeOnnxThreadConfig(processorCount: 8),
        const OnnxThreadConfig(
          intraOpNumThreads: 5,
          interOpNumThreads: 1,
          totalProcessors: 8,
        ),
      );
    });

    test('caps intraOp threads at 6 on high-core CPUs', () {
      expect(
        computeOnnxThreadConfig(processorCount: 16),
        const OnnxThreadConfig(
          intraOpNumThreads: 6,
          interOpNumThreads: 1,
          totalProcessors: 16,
        ),
      );
    });
  });

  group('computeLookaheadDepth', () {
    test('uses 1 on <= 4 core CPUs and 3 on higher-core CPUs', () {
      expect(computeLookaheadDepth(processorCount: 1), equals(1));
      expect(computeLookaheadDepth(processorCount: 2), equals(1));
      expect(computeLookaheadDepth(processorCount: 4), equals(1));
      expect(computeLookaheadDepth(processorCount: 5), equals(3));
      expect(computeLookaheadDepth(processorCount: 8), equals(3));
      expect(computeLookaheadDepth(processorCount: 16), equals(3));
    });
  });

  group('TtsTelemetryTracker', () {
    test('computes RTF and tracks underruns', () {
      expect(
        TtsTelemetryTracker.computeRtf(synthesisMs: 250, audioDurationMs: 1000),
        closeTo(0.25, 0.001),
      );
      expect(
        TtsTelemetryTracker.computeRtf(synthesisMs: 100, audioDurationMs: 0),
        equals(0.0),
      );

      final tracker = TtsTelemetryTracker();
      tracker.recordUnderrun();
      tracker.recordUnderrun();
      expect(tracker.underrunCount, equals(2));
      tracker.reset();
      expect(tracker.underrunCount, equals(0));
    });
  });
}
