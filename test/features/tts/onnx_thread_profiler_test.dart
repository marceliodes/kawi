import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/features/tts/services/onnx_thread_profiler.dart';

void main() {
  group('computeOnnxThreadConfig', () {
    test('reserves cores on <= 3 core CPUs (intraOp: 1, interOp: 1)', () {
      for (final cores in [1, 2, 3]) {
        expect(
          computeOnnxThreadConfig(processorCount: cores, isAndroid: false),
          OnnxThreadConfig(
            intraOpNumThreads: 1,
            interOpNumThreads: 1,
            totalProcessors: cores,
          ),
        );
        expect(
          computeOnnxThreadConfig(processorCount: cores, isAndroid: true),
          OnnxThreadConfig(
            intraOpNumThreads: 1,
            interOpNumThreads: 1,
            totalProcessors: cores,
          ),
        );
      }
    });

    test('uses intraOp: 2 on 4-core desktops and intraOp: 1 on 4-core Android', () {
      expect(
        computeOnnxThreadConfig(processorCount: 4, isAndroid: false),
        const OnnxThreadConfig(
          intraOpNumThreads: 2,
          interOpNumThreads: 1,
          totalProcessors: 4,
        ),
      );
      expect(
        computeOnnxThreadConfig(processorCount: 4, isAndroid: true),
        const OnnxThreadConfig(
          intraOpNumThreads: 1,
          interOpNumThreads: 1,
          totalProcessors: 4,
        ),
      );
    });

    test('caps intraOp threads at 2 on > 4 core Android big.LITTLE devices', () {
      for (final cores in [5, 6, 8, 12]) {
        expect(
          computeOnnxThreadConfig(processorCount: cores, isAndroid: true),
          OnnxThreadConfig(
            intraOpNumThreads: 2,
            interOpNumThreads: 1,
            totalProcessors: cores,
          ),
        );
      }
    });

    test('reserves 3 cores on 5-8 core desktop laptops', () {
      expect(
        computeOnnxThreadConfig(processorCount: 6, isAndroid: false),
        const OnnxThreadConfig(
          intraOpNumThreads: 3,
          interOpNumThreads: 1,
          totalProcessors: 6,
        ),
      );
      expect(
        computeOnnxThreadConfig(processorCount: 8, isAndroid: false),
        const OnnxThreadConfig(
          intraOpNumThreads: 5,
          interOpNumThreads: 1,
          totalProcessors: 8,
        ),
      );
    });

    test('caps intraOp threads at 6 on high-core desktop CPUs', () {
      expect(
        computeOnnxThreadConfig(processorCount: 16, isAndroid: false),
        const OnnxThreadConfig(
          intraOpNumThreads: 6,
          interOpNumThreads: 1,
          totalProcessors: 16,
        ),
      );
    });
  });

  group('computeLookaheadDepth', () {
    test('always uses 1 on Android including 8-core big.LITTLE devices', () {
      for (final cores in [1, 2, 4, 5, 8, 12, 16]) {
        expect(
          computeLookaheadDepth(processorCount: cores, isAndroid: true),
          equals(1),
          reason: 'Expected lookahead 1 on Android with $cores cores',
        );
      }
    });

    test('uses 1 on <= 4 core desktops and 3 on higher-core desktops', () {
      expect(computeLookaheadDepth(processorCount: 1, isAndroid: false), equals(1));
      expect(computeLookaheadDepth(processorCount: 2, isAndroid: false), equals(1));
      expect(computeLookaheadDepth(processorCount: 4, isAndroid: false), equals(1));
      expect(computeLookaheadDepth(processorCount: 5, isAndroid: false), equals(3));
      expect(computeLookaheadDepth(processorCount: 8, isAndroid: false), equals(3));
      expect(computeLookaheadDepth(processorCount: 16, isAndroid: false), equals(3));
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
