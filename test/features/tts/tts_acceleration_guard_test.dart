import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/services.dart';
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/utils/wav_encoder.dart';
import 'package:kawi/features/reader/models/reader_settings.dart';
import 'package:kawi/features/tts/benchmark/tts_benchmark_runner.dart';
import 'package:kawi/features/tts/models/tts_models.dart';
import 'package:kawi/features/tts/providers/tts_provider.dart';
import 'package:kawi/features/tts/services/onnx_thread_profiler.dart';
import 'package:kawi/features/tts/services/tts_acceleration_guard.dart';
import 'package:kawi/features/tts/services/tts_engine_bridge.dart';
import 'package:kawi/features/tts/services/tts_isolate_worker.dart';
import 'package:path/path.dart' as p;
import 'package:piper_tts/piper_tts.dart';

class _FakeOrtSession implements OrtSession {
  _FakeOrtSession(this._onRun);

  final Future<Map<String, OrtValue>> Function(
    Map<String, OrtValue> inputs, {
    OrtRunOptions? options,
  })
  _onRun;

  bool closed = false;

  @override
  String get id => 'fake_session';

  @override
  List<String> get inputNames => const ['input_ids', 'style', 'speed'];

  @override
  List<String> get outputNames => const ['audio'];

  @override
  Future<Map<String, OrtValue>> run(
    Map<String, OrtValue> inputs, {
    OrtRunOptions? options,
  }) => _onRun(inputs, options: options);

  @override
  Future<void> close() async {
    closed = true;
  }

  @override
  Future<List<Map<String, dynamic>>> getInputInfo() async => const [];

  @override
  Future<OrtModelMetadata> getMetadata() async =>
      OrtModelMetadata(producerName: '', graphName: '', domain: '', description: '', version: 0, customMetadataMap: const {});

  @override
  Future<List<Map<String, dynamic>>> getOutputInfo() async => const [];
}

class _FakeAudioBridge implements TtsEngineBridge {
  bool _initialized = false;
  bool _isSpeaking = false;
  bool _isPaused = false;

  @override
  bool get isInitialized => _initialized;

  @override
  bool get isSpeaking => _isSpeaking;

  @override
  bool get isPaused => _isPaused;

  @override
  Future<void> initialize({
    required TtsVoiceModel voice,
    RootIsolateToken? rootIsolateToken,
  }) async {
    _initialized = true;
  }

  @override
  Future<void> speak(
    String text, {
    double rate = 1.0,
    double pitch = 1.0,
    bool Function()? isCancelled,
    required UtteranceDoneCallback onDone,
    AudioBytesCallback? onAudioBytes,
  }) async {
    _isSpeaking = true;
    final wav = _buildVoicedWav();
    onAudioBytes?.call(wav, 300);
    _isSpeaking = false;
  }

  @override
  Future<void> pause() async {
    _isPaused = true;
  }

  @override
  Future<void> stop() async {
    _isSpeaking = false;
  }

  @override
  Future<void> dispose() async {
    _initialized = false;
  }
}

Float32List _buildVoicedSamples({int count = 8000}) {
  final samples = Float32List(count);
  for (var i = 0; i < count; i++) {
    samples[i] = 0.25 * math.sin(2 * math.pi * 440 * i / 24000);
  }
  return samples;
}

Uint8List _buildVoicedWav({int sampleRate = 22050, int count = 6615}) {
  final samples = Float32List(count);
  for (var i = 0; i < count; i++) {
    samples[i] = 0.25 * math.sin(2 * math.pi * 330 * i / sampleRate);
  }
  return encodeWav(samples: samples, sampleRate: sampleRate);
}

Uint8List _buildSilentWav({int sampleRate = 22050, int count = 6615}) {
  return encodeWav(samples: Float32List(count), sampleRate: sampleRate);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const ortChannel = MethodChannel('flutter_onnxruntime');
  final Map<String, List<double>> tensorStore = <String, List<double>>{};
  var nextTensorId = 0;

  setUp(() {
    KokoroEngineBridge.resetAvailability();
    tensorStore.clear();
    nextTensorId = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ortChannel, (call) async {
          switch (call.method) {
            case 'createOrtValue':
              final args = Map<Object?, Object?>.from(call.arguments as Map);
              final id = 'tensor_${++nextTensorId}';
              return <String, dynamic>{
                'valueId': id,
                'dataType': args['sourceType'] as String,
                'shape': List<int>.from(args['shape'] as List),
              };
            case 'getOrtValueData':
              final args = Map<Object?, Object?>.from(call.arguments as Map);
              final id = args['valueId'] as String;
              return <String, dynamic>{
                'data': tensorStore[id] ?? <double>[],
              };
            case 'releaseOrtValue':
              final args = Map<Object?, Object?>.from(call.arguments as Map);
              tensorStore.remove(args['valueId']);
              return null;
            default:
              return null;
          }
        });
  });

  tearDown(() {
    KokoroEngineBridge.resetAvailability();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ortChannel, null);
  });

  group('TtsAccelerationGuard plans and persistence', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('kawi_ep_guard_test_');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('resolvePiperPlan routes modes properly across Android and desktop', () async {
      final androidGuard = TtsAccelerationGuard(
        supportDirProvider: () async => tempDir,
        isAndroidOverride: true,
        androidApiLevelOverride: 34,
        osVersionOverride: 'Android 14',
      );
      final desktopGuard = TtsAccelerationGuard(
        supportDirProvider: () async => tempDir,
        isAndroidOverride: false,
        osVersionOverride: 'Linux 6.8',
      );

      final autoPlan = await androidGuard.resolvePiperPlan(
        mode: TtsAccelerationMode.auto,
      );
      expect(autoPlan.providerName, 'CPU');
      expect(autoPlan.piperProvider, PiperExecutionProvider.cpu);

      final cpuOnlyPlan = await androidGuard.resolvePiperPlan(
        mode: TtsAccelerationMode.cpuOnly,
      );
      expect(cpuOnlyPlan.providerName, 'CPU');
      expect(cpuOnlyPlan.piperProvider, PiperExecutionProvider.cpu);

      final expAndroidPlan = await androidGuard.resolvePiperPlan(
        mode: TtsAccelerationMode.experimental,
      );
      expect(expAndroidPlan.providerName, 'XNNPACK');
      expect(expAndroidPlan.piperProvider, PiperExecutionProvider.xnnpack);
      expect(expAndroidPlan.isNonCpu, isTrue);

      final expDesktopPlan = await desktopGuard.resolvePiperPlan(
        mode: TtsAccelerationMode.experimental,
      );
      expect(expDesktopPlan.providerName, 'CPU');
      expect(expDesktopPlan.isNonCpu, isFalse);
    });

    test('resolveKokoroPlan keeps Kokoro on CPU under experimental mode', () async {
      final guard = TtsAccelerationGuard(
        supportDirProvider: () async => tempDir,
        isAndroidOverride: true,
        androidApiLevelOverride: 34,
        osVersionOverride: 'Android 14',
      );

      final expPlan = await guard.resolveKokoroPlan(
        mode: TtsAccelerationMode.experimental,
      );
      expect(expPlan.providerName, 'CPU');
      expect(expPlan.ortProviders, [OrtProvider.CPU]);
      expect(expPlan.isNonCpu, isFalse);
    });

    test('NNAPI requires Android API >= 29 and defaults to CPU_DISABLED', () async {
      final oldApiGuard = TtsAccelerationGuard(
        supportDirProvider: () async => tempDir,
        isAndroidOverride: true,
        androidApiLevelOverride: 28,
        osVersionOverride: 'Android 9',
      );
      final modernApiGuard = TtsAccelerationGuard(
        supportDirProvider: () async => tempDir,
        isAndroidOverride: true,
        androidApiLevelOverride: 29,
        osVersionOverride: 'Android 10',
      );

      final blockedPiper = await oldApiGuard.resolvePiperPlan(
        mode: TtsAccelerationMode.experimental,
        explicitProvider: PiperExecutionProvider.nnapi,
      );
      expect(blockedPiper.providerName, 'CPU');
      expect(blockedPiper.fallbackReason, contains('API >= 29'));

      final blockedKokoro = await oldApiGuard.resolveKokoroPlan(
        mode: TtsAccelerationMode.auto,
        explicitProviders: [OrtProvider.NNAPI, OrtProvider.CPU],
      );
      expect(blockedKokoro.providerName, 'CPU');
      expect(blockedKokoro.fallbackReason, contains('API >= 29'));

      final allowedPiper = await modernApiGuard.resolvePiperPlan(
        mode: TtsAccelerationMode.experimental,
        explicitProvider: PiperExecutionProvider.nnapi,
      );
      expect(allowedPiper.providerName, 'NNAPI');
      expect(allowedPiper.epFlags, PiperNnapiFlags.cpuDisabled);
    });

    test('self-healing blacklist prunes stale ORT or OS versions', () async {
      final guardOld = TtsAccelerationGuard(
        supportDirProvider: () async => tempDir,
        isAndroidOverride: true,
        androidApiLevelOverride: 34,
        osVersionOverride: 'Android 14',
        ortVersion: '1.31.0',
      );
      await guardOld.ensureSupportDir();
      guardOld.recordFailureSync(
        engine: TtsEngineType.piper,
        epName: 'XNNPACK',
        stage: 'session_init',
        reason: 'Old ORT bug',
      );
      expect(guardOld.isBlacklistedSync(TtsEngineType.piper, 'XNNPACK'), isTrue);

      final guardUpgradedOrt = TtsAccelerationGuard(
        supportDirProvider: () async => tempDir,
        isAndroidOverride: true,
        androidApiLevelOverride: 34,
        osVersionOverride: 'Android 14',
        ortVersion: '1.33.0',
      );
      final planAfterUpgrade = await guardUpgradedOrt.resolvePiperPlan(
        mode: TtsAccelerationMode.experimental,
      );
      expect(planAfterUpgrade.providerName, 'XNNPACK');
      expect(planAfterUpgrade.hasBlacklistedEp, isFalse);
      expect(
        File(p.join(tempDir.path, kTtsEpBlacklistFileName)).existsSync(),
        isFalse,
      );
    });

    test('Layer 4 sentinel crash recovery promotes to blacklist and cleans sentinel', () async {
      final guard1 = TtsAccelerationGuard(
        supportDirProvider: () async => tempDir,
        isAndroidOverride: true,
        androidApiLevelOverride: 34,
        osVersionOverride: 'Android 14',
      );
      await guard1.ensureSupportDir();
      guard1.writeInflightSentinelSync(
        engine: TtsEngineType.piper,
        epName: 'XNNPACK',
        stage: 'run_inference',
      );
      expect(
        File(p.join(tempDir.path, kTtsEpInflightFileName)).existsSync(),
        isTrue,
      );

      final guard2 = TtsAccelerationGuard(
        supportDirProvider: () async => tempDir,
        isAndroidOverride: true,
        androidApiLevelOverride: 34,
        osVersionOverride: 'Android 14',
      );
      final recovered = await guard2.recoverCrashedInflightEp();
      expect(recovered, isNotNull);
      expect(recovered!.engine, TtsEngineType.piper);
      expect(recovered.epName, 'XNNPACK');
      expect(recovered.stage, 'run_inference');
      expect(
        File(p.join(tempDir.path, kTtsEpInflightFileName)).existsSync(),
        isFalse,
      );

      final nextPlan = await guard2.resolvePiperPlan(
        mode: TtsAccelerationMode.experimental,
      );
      expect(nextPlan.providerName, 'CPU');
      expect(nextPlan.hasBlacklistedEp, isTrue);
      expect(nextPlan.fallbackReason, contains('Native crash'));

      await TtsAccelerationGuard.clearPersistedFiles(
        supportDirProvider: () async => tempDir,
      );
      expect(
        File(p.join(tempDir.path, kTtsEpBlacklistFileName)).existsSync(),
        isFalse,
      );
    });
  });

  group('KokoroEngineBridge EP fallback order and Layer 1-4 safety', () {
    late Directory tempDir;
    late Directory kokoroDir;
    late File modelFile;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('kawi_kokoro_ep_test_');
      kokoroDir = Directory(p.join(tempDir.path, 'kokoro'))
        ..createSync(recursive: true);
      modelFile = File(p.join(kokoroDir.path, 'model_quantized.onnx'))
        ..writeAsBytesSync(const [1, 2, 3, 4]);
      Directory(p.join(kokoroDir.path, 'voices')).createSync(recursive: true);
      File(
        p.join(kokoroDir.path, 'voices', 'af.bin'),
      ).writeAsBytesSync(Uint8List(256 * 4));
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    TtsVoiceModel dummyKokoroVoice() => TtsVoiceModel(
      id: 'kokoro-af',
      name: 'Kokoro Default',
      engineType: TtsEngineType.kokoro,
      localPath: modelFile.path,
    );

    test('Layer 1: non-CPU init failure falls back to Kokoro CPU before Piper', () async {
      final guard = TtsAccelerationGuard(
        supportDirProvider: () async => tempDir,
        isAndroidOverride: true,
        androidApiLevelOverride: 34,
        osVersionOverride: 'Android 14',
      );
      final attempts = <List<OrtProvider>?>[];

      final bridge = KokoroEngineBridge(
        accelerationGuard: guard,
        providersOverride: [OrtProvider.XNNPACK, OrtProvider.CPU],
        sessionFactoryOverride: (path, options) async {
          attempts.add(options.providers);
          if (options.providers?.contains(OrtProvider.XNNPACK) ?? false) {
            throw Exception('XNNPACK delegate failed');
          }
          return _FakeOrtSession((inputs, {options}) async => const {});
        },
        phonemizerOverride: (_) => 'həloʊ',
      )..debugResolvedModelPath = modelFile.path;

      await bridge.initialize(voice: dummyKokoroVoice());

      expect(attempts, [
        [OrtProvider.XNNPACK, OrtProvider.CPU],
        [OrtProvider.CPU],
      ]);
      expect(bridge.isInitialized, isTrue);
      expect(bridge.isUsingPiperFallback, isFalse);
      expect(KokoroEngineBridge.isKokoroSupported, isTrue);
      expect(bridge.activeProvider, 'CPU');
      expect(bridge.fallbackReason, contains('XNNPACK init failed'));
      expect(guard.isBlacklistedSync(TtsEngineType.kokoro, 'XNNPACK'), isTrue);
      expect(
        File(p.join(tempDir.path, kTtsEpInflightFileName)).existsSync(),
        isFalse,
      );

      await bridge.dispose();
    });

    test('Layer 2: mid-utterance non-CPU run failure retries on Kokoro CPU first', () async {
      final guard = TtsAccelerationGuard(
        supportDirProvider: () async => tempDir,
        isAndroidOverride: true,
        androidApiLevelOverride: 34,
        osVersionOverride: 'Android 14',
      );
      final inflightFile = File(p.join(tempDir.path, kTtsEpInflightFileName));

      final bridge = KokoroEngineBridge(
        accelerationGuard: guard,
        providersOverride: [OrtProvider.NNAPI, OrtProvider.CPU],
        sessionFactoryOverride: (path, options) async {
          final isNnapi =
              options.providers?.contains(OrtProvider.NNAPI) ?? false;
          return _FakeOrtSession((inputs, {options}) async {
            if (isNnapi) {
              expect(inflightFile.existsSync(), isTrue);
              throw PlatformException(code: 'ORT_ERROR', message: 'NNAPI fail');
            }
            const outId = 'cpu_ok';
            tensorStore[outId] = _buildVoicedSamples().toList();
            return {
              'audio': OrtValue.fromMap({
                'valueId': outId,
                'dataType': 'float32',
                'shape': [1, 8000],
              }),
            };
          });
        },
        phonemizerOverride: (_) => 'həloʊ',
      )..debugResolvedModelPath = modelFile.path;

      await bridge.initialize(voice: dummyKokoroVoice());
      expect(bridge.activeProvider, 'NNAPI');
      expect(inflightFile.existsSync(), isFalse);

      Uint8List? emittedWav;
      await bridge.speak(
        'Hello world.',
        onDone: () {},
        onAudioBytes: (bytes, _) => emittedWav = bytes,
      );

      expect(emittedWav, isNotNull);
      expect(emittedWav!.length, greaterThan(44));
      expect(bridge.activeProvider, 'CPU');
      expect(bridge.isUsingPiperFallback, isFalse);
      expect(KokoroEngineBridge.isKokoroSupported, isTrue);
      expect(guard.isBlacklistedSync(TtsEngineType.kokoro, 'NNAPI'), isTrue);
      expect(inflightFile.existsSync(), isFalse);

      await bridge.dispose();
    });

    test('Layer 3: NaN/silent non-CPU output falls back to Kokoro CPU and re-synthesizes', () async {
      final guard = TtsAccelerationGuard(
        supportDirProvider: () async => tempDir,
        isAndroidOverride: true,
        androidApiLevelOverride: 34,
        osVersionOverride: 'Android 14',
      );

      final bridge = KokoroEngineBridge(
        accelerationGuard: guard,
        providersOverride: [OrtProvider.XNNPACK, OrtProvider.CPU],
        sessionFactoryOverride: (path, options) async {
          final isXnn =
              options.providers?.contains(OrtProvider.XNNPACK) ?? false;
          return _FakeOrtSession((inputs, {options}) async {
            final outId = isXnn ? 'bad_xnn' : 'good_cpu';
            tensorStore[outId] = isXnn
                ? List<double>.filled(8000, double.nan)
                : _buildVoicedSamples().toList();
            return {
              'audio': OrtValue.fromMap({
                'valueId': outId,
                'dataType': 'float32',
                'shape': [1, 8000],
              }),
            };
          });
        },
        phonemizerOverride: (_) => 'həloʊ',
      )..debugResolvedModelPath = modelFile.path;

      await bridge.initialize(voice: dummyKokoroVoice());

      Uint8List? emittedWav;
      await bridge.speak(
        'Testing clean speech.',
        onDone: () {},
        onAudioBytes: (bytes, _) => emittedWav = bytes,
      );

      expect(emittedWav, isNotNull);
      final sanity = validateBenchmarkAudio(wavBytes: emittedWav!);
      expect(sanity.passed, isTrue);
      expect(bridge.activeProvider, 'CPU');
      expect(bridge.isUsingPiperFallback, isFalse);
      expect(guard.isBlacklistedSync(TtsEngineType.kokoro, 'XNNPACK'), isTrue);

      await bridge.dispose();
    });

    test('cancellation during non-CPU run does not blacklist EP', () async {
      final guard = TtsAccelerationGuard(
        supportDirProvider: () async => tempDir,
        isAndroidOverride: true,
        androidApiLevelOverride: 34,
        osVersionOverride: 'Android 14',
      );
      var cancelled = false;

      final bridge = KokoroEngineBridge(
        accelerationGuard: guard,
        providersOverride: [OrtProvider.XNNPACK, OrtProvider.CPU],
        sessionFactoryOverride: (path, options) async {
          return _FakeOrtSession((inputs, {options}) async {
            cancelled = true;
            throw Exception('Cancelled mid-run');
          });
        },
        phonemizerOverride: (_) => 'həloʊ',
      )..debugResolvedModelPath = modelFile.path;

      await bridge.initialize(voice: dummyKokoroVoice());
      await bridge.speak(
        'Cancelled sentence.',
        isCancelled: () => cancelled,
        onDone: () {},
        onAudioBytes: (_, _) => fail('Cancelled speak must not emit audio'),
      );

      expect(
        guard.isBlacklistedSync(TtsEngineType.kokoro, 'XNNPACK'),
        isFalse,
      );
      expect(
        File(p.join(tempDir.path, kTtsEpInflightFileName)).existsSync(),
        isFalse,
      );

      await bridge.dispose();
    });
  });

  group('PiperEngineBridge EP fallback and Layer 1-4 safety', () {
    late Directory tempDir;
    late File modelFile;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('kawi_piper_ep_test_');
      modelFile = File(p.join(tempDir.path, 'piper.onnx'))
        ..writeAsBytesSync(const [1, 2, 3, 4]);
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    TtsVoiceModel dummyPiperVoice() => TtsVoiceModel(
      id: 'piper-test',
      name: 'Piper Test',
      engineType: TtsEngineType.piper,
      localPath: modelFile.path,
    );

    test('Layer 1: experimental XNNPACK init failure blacklists and falls back to CPU', () async {
      final guard = TtsAccelerationGuard(
        supportDirProvider: () async => tempDir,
        isAndroidOverride: true,
        androidApiLevelOverride: 34,
        osVersionOverride: 'Android 14',
      );
      final inflightFile = File(p.join(tempDir.path, kTtsEpInflightFileName));
      final attempts = <PiperSessionOptions>[];
      var cleared = false;

      final bridge = PiperEngineBridge(
        accelerationGuard: guard,
        accelerationMode: TtsAccelerationMode.experimental,
        initModelOverride: (path, options) {
          attempts.add(options);
          if (options.executionProvider == PiperExecutionProvider.xnnpack) {
            expect(inflightFile.existsSync(), isTrue);
            throw StateError('XNNPACK unavailable');
          }
        },
        clearModelOverride: () => cleared = true,
      );

      await bridge.initialize(voice: dummyPiperVoice());

      expect(attempts.length, 2);
      expect(attempts[0].executionProvider, PiperExecutionProvider.xnnpack);
      expect(attempts[0].intraOpNumThreads, greaterThan(0));
      expect(attempts[1].executionProvider, PiperExecutionProvider.cpu);
      expect(cleared, isTrue);
      expect(bridge.activeProvider, 'CPU');
      expect(bridge.fallbackReason, contains('XNNPACK init failed'));
      expect(guard.isBlacklistedSync(TtsEngineType.piper, 'XNNPACK'), isTrue);
      expect(inflightFile.existsSync(), isFalse);

      await bridge.dispose();
    });

    test('Layer 3: silent WAV on XNNPACK blacklists EP, re-inits CPU, and emits clean audio', () async {
      final guard = TtsAccelerationGuard(
        supportDirProvider: () async => tempDir,
        isAndroidOverride: true,
        androidApiLevelOverride: 34,
        osVersionOverride: 'Android 14',
      );
      final inflightFile = File(p.join(tempDir.path, kTtsEpInflightFileName));
      var currentEp = PiperExecutionProvider.cpu;

      final bridge = PiperEngineBridge(
        accelerationGuard: guard,
        accelerationMode: TtsAccelerationMode.experimental,
        initModelOverride: (path, options) {
          currentEp = options.executionProvider;
        },
        generateSpeechOverride: (text) async {
          final out = File(p.join(tempDir.path, 'out_${currentEp.ortName}.wav'));
          if (currentEp == PiperExecutionProvider.xnnpack) {
            expect(inflightFile.existsSync(), isTrue);
            out.writeAsBytesSync(_buildSilentWav());
          } else {
            out.writeAsBytesSync(_buildVoicedWav());
          }
          return out;
        },
        clearModelOverride: () {},
      );

      await bridge.initialize(voice: dummyPiperVoice());
      expect(bridge.activeProvider, 'XNNPACK');
      expect(inflightFile.existsSync(), isFalse);

      Uint8List? emittedWav;
      await bridge.speak(
        'Hello from Piper.',
        onDone: () {},
        onAudioBytes: (bytes, _) => emittedWav = bytes,
      );

      expect(emittedWav, isNotNull);
      final sanity = validateBenchmarkAudio(wavBytes: emittedWav!);
      expect(sanity.passed, isTrue);
      expect(bridge.activeProvider, 'CPU');
      expect(guard.isBlacklistedSync(TtsEngineType.piper, 'XNNPACK'), isTrue);
      expect(inflightFile.existsSync(), isFalse);

      await bridge.dispose();
    });

    test('cancellation on Piper XNNPACK skips blacklisting', () async {
      final guard = TtsAccelerationGuard(
        supportDirProvider: () async => tempDir,
        isAndroidOverride: true,
        androidApiLevelOverride: 34,
        osVersionOverride: 'Android 14',
      );
      var cancelled = false;

      final bridge = PiperEngineBridge(
        accelerationGuard: guard,
        accelerationMode: TtsAccelerationMode.experimental,
        initModelOverride: (path, options) {},
        generateSpeechOverride: (text) async {
          cancelled = true;
          throw StateError('Cancelled');
        },
        clearModelOverride: () {},
      );

      await bridge.initialize(voice: dummyPiperVoice());
      await bridge.speak(
        'Abort.',
        isCancelled: () => cancelled,
        onDone: () {},
        onAudioBytes: (_, _) => fail('Cancelled speak must not emit audio'),
      );

      expect(guard.isBlacklistedSync(TtsEngineType.piper, 'XNNPACK'), isFalse);
      await bridge.dispose();
    });
  });

  group('Telemetry, Settings, Benchmark EP Resolution, and Worker Commands', () {
    test('TtsTelemetryTracker maintains 5-sample rolling median RTF and ignores invalid inputs', () {
      final tracker = TtsTelemetryTracker();
      expect(tracker.medianRtf, 0.0);

      tracker.recordRtf(0.0);
      tracker.recordRtf(-1.0);
      tracker.recordRtf(double.nan);
      expect(tracker.medianRtf, 0.0);

      for (final value in [0.90, 0.20, 0.50, 0.30, 0.40, 0.60]) {
        tracker.recordRtf(value);
      }
      // Last 5 samples: [0.20, 0.50, 0.30, 0.40, 0.60] -> sorted median is 0.40
      expect(tracker.medianRtf, closeTo(0.40, 1e-6));
    });

    test('ReaderSettings persists and restores ttsAccelerationMode', () {
      const settings = ReaderSettings(
        ttsAccelerationMode: TtsAccelerationMode.experimental,
      );
      final map = settings.toSettingsMap();
      expect(map['reader_tts_accel_mode'], 'experimental');

      final restored = ReaderSettings.fromSettingsMap(map);
      expect(restored.ttsAccelerationMode, TtsAccelerationMode.experimental);

      final defaulted = ReaderSettings.fromSettingsMap(const {
        'reader_tts_accel_mode': 'invalid_value',
      });
      expect(defaulted.ttsAccelerationMode, TtsAccelerationMode.auto);
    });

    test('TtsTelemetryNotifier resetBlacklist clears persisted files cleanly without AudioPlayer', () async {
      final tempDir = Directory.systemTemp.createTempSync('kawi_notifier_test_');
      try {
        final guard = TtsAccelerationGuard(supportDirProvider: () async => tempDir);
        await guard.ensureSupportDir();
        guard.recordFailureSync(
          engine: TtsEngineType.piper,
          epName: 'XNNPACK',
          stage: 'session_init',
          reason: 'Test fail',
        );
        expect(
          File(p.join(tempDir.path, kTtsEpBlacklistFileName)).existsSync(),
          isTrue,
        );

        final container = ProviderContainer();
        addTearDown(container.dispose);

        await TtsAccelerationGuard.clearPersistedFiles(
          supportDirProvider: () async => tempDir,
        );
        expect(
          File(p.join(tempDir.path, kTtsEpBlacklistFileName)).existsSync(),
          isFalse,
        );

        final notifier = container.read(ttsTelemetryProvider.notifier);
        final valueNotifier = ValueNotifier<TtsTelemetrySnapshot>(
          const TtsTelemetrySnapshot(
            activeProvider: 'NNAPI',
            hasBlacklistedEp: true,
            fallbackReason: 'Fallback',
          ),
        );
        notifier.attach(valueNotifier);
        expect(container.read(ttsTelemetryProvider).hasBlacklistedEp, isTrue);

        await notifier.resetBlacklist();
        expect(container.read(ttsTelemetryProvider).hasBlacklistedEp, isFalse);
        expect(container.read(ttsTelemetryProvider).fallbackReason, isNull);
        valueNotifier.dispose();
      } finally {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });

    test('TtsIsolateWorker emits telemetry on ConfigureAccelerationCommand and ResetEpBlacklistCommand', () async {
      final tempDir = Directory.systemTemp.createTempSync('kawi_worker_ep_test_');
      final receivePort = ReceivePort();
      final events = <TtsEvent>[];
      final sub = receivePort.listen((msg) {
        if (msg is TtsEvent) {
          events.add(msg);
        }
      });

      final guard = TtsAccelerationGuard(
        supportDirProvider: () async => tempDir,
        isAndroidOverride: true,
        androidApiLevelOverride: 34,
        osVersionOverride: 'Android 14',
      );
      await guard.ensureSupportDir();
      guard.recordFailureSync(
        engine: TtsEngineType.piper,
        epName: 'XNNPACK',
        stage: 'run_inference',
        reason: 'Boom',
      );

      final fakeBridge = _FakeAudioBridge();
      final worker = TtsIsolateWorker(
        receivePort.sendPort,
        fakeBridge,
        0,
        null,
        null,
        guard,
      );

      try {
        worker.handleCommandForTesting(
          const ConfigureAccelerationCommand(TtsAccelerationMode.experimental),
        );
        await Future<void>.delayed(const Duration(milliseconds: 40));

        final telemetryAfterConfig = events
            .whereType<TtsTelemetryEvent>()
            .lastOrNull;
        expect(telemetryAfterConfig, isNotNull);
        expect(
          telemetryAfterConfig!.snapshot.requestedMode,
          TtsAccelerationMode.experimental,
        );
        expect(telemetryAfterConfig.snapshot.hasBlacklistedEp, isTrue);
        expect(
          telemetryAfterConfig.snapshot.blacklistedEps,
          ['piper/XNNPACK'],
        );

        worker.handleCommandForTesting(const ResetEpBlacklistCommand());
        await Future<void>.delayed(const Duration(milliseconds: 40));

        final telemetryAfterReset = events
            .whereType<TtsTelemetryEvent>()
            .lastOrNull;
        expect(telemetryAfterReset, isNotNull);
        expect(telemetryAfterReset!.snapshot.hasBlacklistedEp, isFalse);
        expect(telemetryAfterReset.snapshot.blacklistedEps, isEmpty);
        expect(
          guard.isBlacklistedSync(TtsEngineType.piper, 'XNNPACK'),
          isFalse,
        );

        worker.handleCommandForTesting(const DisposeCommand());
      } finally {
        await sub.cancel();
        receivePort.close();
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });

    test('listBlacklistedEpLabelsSync and readPersistedBlacklistedEps return sorted labels', () async {
      final tempDir = Directory.systemTemp.createTempSync('kawi_bl_labels_');
      try {
        final guard = TtsAccelerationGuard(
          supportDirProvider: () async => tempDir,
          isAndroidOverride: true,
          osVersionOverride: 'Android 14',
        );
        await guard.ensureSupportDir();
        guard.recordFailureSync(
          engine: TtsEngineType.piper,
          epName: 'XNNPACK',
          stage: 'run_inference',
          reason: 'Fail 1',
        );
        guard.recordFailureSync(
          engine: TtsEngineType.kokoro,
          epName: 'NNAPI',
          stage: 'session_init',
          reason: 'Fail 2',
        );

        expect(guard.listBlacklistedEpLabelsSync(), [
          'kokoro/NNAPI',
          'piper/XNNPACK',
        ]);
        final persisted = await TtsAccelerationGuard.readPersistedBlacklistedEps(
          supportDirProvider: () async => tempDir,
          isAndroidOverride: true,
          osVersionOverride: 'Android 14',
        );
        expect(persisted, ['kokoro/NNAPI', 'piper/XNNPACK']);
      } finally {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });

    test('resolvePiperSessionConfig maps CPU, XNNPACK, and NNAPI (CPU_DISABLED)', () {
      const defaults = OnnxThreadConfig(
        intraOpNumThreads: 2,
        interOpNumThreads: 1,
        totalProcessors: 8,
      );

      final cpuCfg = resolvePiperSessionConfig(
        config: const TtsBenchmarkConfig(
          engines: [TtsEngineType.piper],
          providers: [OrtProvider.CPU],
          providersRaw: 'cpu',
          threadsOverride: null,
          runsPerSentence: 1,
          autoExit: true,
          autoDownload: false,
          kokoroModelPathOverride: null,
          piperModelPathOverride: null,
        ),
        defaultThreads: defaults,
      );
      expect(cpuCfg.executionProvider, PiperExecutionProvider.cpu);
      expect(cpuCfg.effectiveProviderSummary, 'CPU (Piper FFI)');
      expect(
        cpuCfg.effectiveThreadSummary,
        'intraOp=2 (auto), interOp=1, ORT_ENABLE_EXTENDED',
      );

      final xnnCfg = resolvePiperSessionConfig(
        config: const TtsBenchmarkConfig(
          engines: [TtsEngineType.piper],
          providers: [OrtProvider.XNNPACK, OrtProvider.CPU],
          providersRaw: 'xnnpack',
          threadsOverride: null,
          runsPerSentence: 1,
          autoExit: true,
          autoDownload: false,
          kokoroModelPathOverride: null,
          piperModelPathOverride: null,
        ),
        defaultThreads: defaults,
      );
      expect(xnnCfg.executionProvider, PiperExecutionProvider.xnnpack);
      expect(xnnCfg.epFlags, PiperNnapiFlags.none);
      expect(xnnCfg.intraOpThreads, 2);
      expect(xnnCfg.effectiveProviderSummary, 'XNNPACK (Piper FFI)');

      final nnapiCfg = resolvePiperSessionConfig(
        config: const TtsBenchmarkConfig(
          engines: [TtsEngineType.piper],
          providers: [OrtProvider.NNAPI, OrtProvider.CPU],
          providersRaw: 'nnapi',
          threadsOverride: null,
          runsPerSentence: 1,
          autoExit: true,
          autoDownload: false,
          kokoroModelPathOverride: null,
          piperModelPathOverride: null,
        ),
        defaultThreads: defaults,
      );
      expect(nnapiCfg.executionProvider, PiperExecutionProvider.nnapi);
      expect(nnapiCfg.epFlags, PiperNnapiFlags.cpuDisabled);
      expect(
        nnapiCfg.effectiveProviderSummary,
        'NNAPI (Piper FFI, CPU_DISABLED)',
      );
    });
  });
}
