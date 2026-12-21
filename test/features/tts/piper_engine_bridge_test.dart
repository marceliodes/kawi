import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/features/tts/models/tts_models.dart';
import 'package:kawi/features/tts/services/onnx_thread_profiler.dart';
import 'package:kawi/features/tts/services/tts_engine_bridge.dart';
import 'package:piper_tts/piper_tts.dart';

void main() {
  group('PiperEngineBridge Tests', () {
    test('initial state has correct defaults', () {
      final bridge = PiperEngineBridge();
      expect(bridge.isInitialized, isFalse);
      expect(bridge.isSpeaking, isFalse);
      expect(bridge.isPaused, isFalse);
    });

    test('initialize sets isInitialized to true', () async {
      final bridge = PiperEngineBridge();
      const voice = TtsVoiceModel(
        id: 'piper-en_US-lessac-medium',
        name: 'Piper - Lessac',
        engineType: TtsEngineType.piper,
        localPath: '/tmp/nonexistent_model.onnx',
      );

      await bridge.initialize(voice: voice);
      expect(bridge.isInitialized, isTrue);
    });

    test('pause and stop toggle state correctly', () async {
      final bridge = PiperEngineBridge();
      await bridge.pause();
      expect(bridge.isPaused, isTrue);

      await bridge.stop();
      expect(bridge.isSpeaking, isFalse);
      expect(bridge.isPaused, isFalse);
    });

    test('dispose resets state and clears model session', () async {
      final bridge = PiperEngineBridge();
      const voice = TtsVoiceModel(
        id: 'piper-en_US-lessac-medium',
        name: 'Piper - Lessac',
        engineType: TtsEngineType.piper,
      );

      await bridge.initialize(voice: voice);
      expect(bridge.isInitialized, isTrue);

      await bridge.dispose();
      expect(bridge.isInitialized, isFalse);
    });

    test('speak with empty text invokes onDone immediately', () async {
      final bridge = PiperEngineBridge();
      var doneCalled = false;

      await bridge.speak(
        '   ',
        onDone: () {
          doneCalled = true;
        },
      );

      expect(doneCalled, isTrue);
    });

    test('PiperGraphOptimizationLevel maps to explicit FFI constants and ORT names', () {
      expect(PiperGraphOptimizationLevel.disableAll.ffiValue, 0);
      expect(PiperGraphOptimizationLevel.disableAll.ortName, 'ORT_DISABLE_ALL');
      expect(PiperGraphOptimizationLevel.basic.ffiValue, 1);
      expect(PiperGraphOptimizationLevel.basic.ortName, 'ORT_ENABLE_BASIC');
      expect(PiperGraphOptimizationLevel.extended.ffiValue, 2);
      expect(
        PiperGraphOptimizationLevel.extended.ortName,
        'ORT_ENABLE_EXTENDED',
      );
      expect(PiperGraphOptimizationLevel.all.ffiValue, 99);
      expect(PiperGraphOptimizationLevel.all.ortName, 'ORT_ENABLE_ALL');
    });

    test('default PiperEngineBridge uses computeOnnxThreadConfig and ORT_ENABLE_EXTENDED', () {
      final bridge = PiperEngineBridge();
      const fakeThreadConfig = OnnxThreadConfig(
        intraOpNumThreads: 2,
        interOpNumThreads: 1,
        totalProcessors: 4,
      );
      final opts = bridge.buildSessionOptionsForTesting(
        threadConfig: fakeThreadConfig,
      );
      expect(opts.intraOpNumThreads, 2);
      expect(opts.interOpNumThreads, 1);
      expect(
        opts.graphOptimizationLevel,
        PiperGraphOptimizationLevel.extended,
      );

      final liveConfig = computeOnnxThreadConfig();
      final liveOpts = bridge.buildSessionOptionsForTesting();
      expect(liveOpts.intraOpNumThreads, liveConfig.intraOpNumThreads);
      expect(liveOpts.interOpNumThreads, liveConfig.interOpNumThreads);
      expect(
        liveOpts.graphOptimizationLevel,
        PiperGraphOptimizationLevel.extended,
      );
    });

    test('PiperEngineBridge preserves explicit 0 overrides for ORT default threading', () {
      final bridge = PiperEngineBridge(
        intraOpThreadsOverride: 0,
        interOpThreadsOverride: 0,
        graphOptimizationLevelOverride: PiperGraphOptimizationLevel.disableAll,
      );
      const fakeThreadConfig = OnnxThreadConfig(
        intraOpNumThreads: 5,
        interOpNumThreads: 1,
        totalProcessors: 8,
      );
      final opts = bridge.buildSessionOptionsForTesting(
        threadConfig: fakeThreadConfig,
      );
      expect(opts.intraOpNumThreads, 0);
      expect(opts.interOpNumThreads, 0);
      expect(
        opts.graphOptimizationLevel,
        PiperGraphOptimizationLevel.disableAll,
      );
    });

    test('PiperEngineBridge forwards explicit thread and graph optimization overrides', () {
      final bridge = PiperEngineBridge(
        intraOpThreadsOverride: 4,
        interOpThreadsOverride: 1,
        graphOptimizationLevelOverride: PiperGraphOptimizationLevel.all,
      );
      final opts = bridge.buildSessionOptionsForTesting();
      expect(opts.intraOpNumThreads, 4);
      expect(opts.interOpNumThreads, 1);
      expect(opts.graphOptimizationLevel, PiperGraphOptimizationLevel.all);
    });

    test('negative thread overrides throw ArgumentError before native FFI', () {
      final negIntra = PiperEngineBridge(intraOpThreadsOverride: -1);
      expect(negIntra.buildSessionOptionsForTesting, throwsArgumentError);

      final negInter = PiperEngineBridge(interOpThreadsOverride: -2);
      expect(negInter.buildSessionOptionsForTesting, throwsArgumentError);

      expect(
        () => Piper.initModel('/tmp/nonexistent.onnx', intraOpNumThreads: -1),
        throwsArgumentError,
      );
      expect(
        () => Piper.initModel('/tmp/nonexistent.onnx', interOpNumThreads: -1),
        throwsArgumentError,
      );
    });

    test('selectLinuxOrtPreloadCandidates skips provider helpers and prioritizes SONAME/linker names', () {
      final selected = selectLinuxOrtPreloadCandidates(const [
        'libonnxruntime_providers_shared.so',
        'libpiper.so',
        'libonnxruntime.so.1.32.0',
        'libonnxruntime.so',
        'libonnxruntime.so.1',
        'libonnxruntime_providers_cuda.so',
      ]);
      expect(selected, [
        'libonnxruntime.so.1',
        'libonnxruntime.so',
        'libonnxruntime.so.1.32.0',
      ]);
    });

    test('selectLinuxOrtPreloadCandidates falls back to versioned .so when symlinks are absent', () {
      final selected = selectLinuxOrtPreloadCandidates(const [
        'libonnxruntime_providers_shared.so',
        'libonnxruntime.so.1.32.0',
      ]);
      expect(selected, ['libonnxruntime.so.1.32.0']);
    });
  });
}
