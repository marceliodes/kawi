import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/utils/wav_encoder.dart';
import 'package:kawi/features/tts/benchmark/tts_benchmark_runner.dart';
import 'package:kawi/features/tts/models/tts_models.dart';
import 'package:kawi/features/tts/services/onnx_thread_profiler.dart';
import 'package:kawi/features/tts/services/tts_engine_bridge.dart';
import 'package:piper_tts/piper_tts.dart';

void main() {
  group('kTtsBenchmarkCorpus', () {
    test('has 3 fixed sentences with expected ~10 / ~25 / ~50 word counts', () {
      expect(kTtsBenchmarkCorpus, hasLength(3));
      for (final s in kTtsBenchmarkCorpus) {
        final actualWords = s.text.trim().split(RegExp(r'\s+')).length;
        expect(actualWords, s.wordCount, reason: 'Mismatch for ${s.id}');
      }
      expect(kTtsBenchmarkCorpus[0].wordCount, 10);
      expect(kTtsBenchmarkCorpus[1].wordCount, 25);
      expect(kTtsBenchmarkCorpus[2].wordCount, 50);
    });
  });

  group('Config parsers', () {
    test('parseBenchmarkEngines parses comma-separated engines cleanly', () {
      expect(
        parseBenchmarkEngines('kokoro,piper'),
        [TtsEngineType.kokoro, TtsEngineType.piper],
      );
      expect(
        parseBenchmarkEngines(' PIPER , unknown '),
        [TtsEngineType.piper],
      );
      expect(
        parseBenchmarkEngines(''),
        [TtsEngineType.kokoro, TtsEngineType.piper],
      );
    });

    test('parseBenchmarkProviders maps aliases and defaults to CPU', () {
      expect(
        parseBenchmarkProviders('xnnpack,cpu'),
        [OrtProvider.XNNPACK, OrtProvider.CPU],
      );
      expect(
        parseBenchmarkProviders('directml, web-gpu, webgpu, NNAPI, qnn'),
        [
          OrtProvider.DIRECT_ML,
          OrtProvider.WEBGPU,
          OrtProvider.NNAPI,
          OrtProvider.QNN,
        ],
      );
      expect(parseBenchmarkProviders('invalid'), [OrtProvider.CPU]);
    });

    test('parseWebGpuOptions parses comma-separated key=value pairs safely', () {
      expect(parseWebGpuOptions(''), isNull);
      expect(parseWebGpuOptions('   '), isNull);
      expect(parseWebGpuOptions('invalid_without_equals'), isNull);
      expect(
        parseWebGpuOptions('preferredLayout=NHWC, validationMode=disabled'),
        kTunedWebGpuOptions,
      );
    });

    test('OnnxRuntime.parseAvailableProviders handles WEBGPU and skips unknown future providers', () {
      final unknown = <String>[];
      final parsed = OnnxRuntime.parseAvailableProviders(
        const [
          'CPU',
          'WEBGPU',
          'VITIS_AI',
          'RK_NPU',
          'CPU',
          'FUTURE_EP_2028',
          'XNNPACK',
        ],
        onUnknownProvider: unknown.add,
      );

      expect(parsed, [
        OrtProvider.CPU,
        OrtProvider.WEBGPU,
        OrtProvider.XNNPACK,
      ]);
      expect(unknown, ['VITIS_AI', 'RK_NPU', 'FUTURE_EP_2028']);
    });

    test('buildProviderFallbackChain appends CPU fallback for accelerators', () {
      expect(
        buildProviderFallbackChain(OrtProvider.CPU),
        [OrtProvider.CPU],
      );
      expect(
        buildProviderFallbackChain(OrtProvider.XNNPACK),
        [OrtProvider.XNNPACK, OrtProvider.CPU],
      );
      expect(
        buildProviderFallbackChain(OrtProvider.NNAPI),
        [OrtProvider.NNAPI, OrtProvider.CPU],
      );
      expect(
        buildProviderFallbackChain(OrtProvider.WEBGPU),
        [OrtProvider.WEBGPU, OrtProvider.CPU],
      );
    });

    test('TtsBenchmarkConfig.copyWith updates fields and clears threadsOverride', () {
      const base = TtsBenchmarkConfig(
        engines: [TtsEngineType.kokoro, TtsEngineType.piper],
        providers: [OrtProvider.CPU],
        providersRaw: 'cpu',
        threadsOverride: 4,
        runsPerSentence: 3,
        autoExit: false,
        autoDownload: false,
        kokoroModelPathOverride: null,
        piperModelPathOverride: null,
      );

      final updated = base.copyWith(
        engines: const [TtsEngineType.kokoro],
        providers: buildProviderFallbackChain(OrtProvider.XNNPACK),
        providersRaw: 'xnnpack,cpu',
        clearThreadsOverride: true,
      );

      expect(updated.engines, [TtsEngineType.kokoro]);
      expect(updated.providers, [OrtProvider.XNNPACK, OrtProvider.CPU]);
      expect(updated.threadsOverride, isNull);
      expect(updated.runsPerSentence, 3);
      expect(updated.xnnpackTuned, isTrue);

      final untuned = updated.copyWith(xnnpackTuned: false);
      expect(untuned.xnnpackTuned, isFalse);
    });

    test('resolveKokoroSessionConfig handles CPU, tuned XNNPACK (auto/2/4 & provider order), and untuned XNNPACK', () {
      const androidDefaultThreads = OnnxThreadConfig(
        intraOpNumThreads: 2,
        interOpNumThreads: 1,
        totalProcessors: 8,
      );

      const base = TtsBenchmarkConfig(
        engines: [TtsEngineType.kokoro],
        providers: [OrtProvider.CPU],
        providersRaw: 'cpu',
        threadsOverride: null,
        runsPerSentence: 3,
        autoExit: false,
        autoDownload: false,
        kokoroModelPathOverride: null,
        piperModelPathOverride: null,
      );

      // 1. Standard CPU leaves providerOptions and sessionConfigEntries unset.
      final cpuResolved = resolveKokoroSessionConfig(
        config: base,
        defaultThreads: androidDefaultThreads,
      );
      expect(cpuResolved.xnnpackTunedActive, isFalse);
      expect(cpuResolved.providers, [OrtProvider.CPU]);
      expect(cpuResolved.ortIntraOpThreads, 2);
      expect(cpuResolved.providerOptions, isNull);
      expect(cpuResolved.sessionConfigEntries, isNull);

      // 2. Tuned XNNPACK with Auto threads uses defaultThreads (2) for XNNPACK and pins ORT=1.
      final xnnAuto = resolveKokoroSessionConfig(
        config: base.copyWith(
          providers: const [OrtProvider.CPU, OrtProvider.XNNPACK],
          xnnpackTuned: true,
        ),
        defaultThreads: androidDefaultThreads,
      );
      expect(xnnAuto.xnnpackTunedActive, isTrue);
      // Must always place XNNPACK strictly before CPU even if input order was reversed.
      expect(xnnAuto.providers, [OrtProvider.XNNPACK, OrtProvider.CPU]);
      expect(xnnAuto.ortIntraOpThreads, 1);
      expect(xnnAuto.ortInterOpThreads, 1);
      expect(xnnAuto.providerOptions, {
        'XNNPACK': {'intra_op_num_threads': '2'},
      });
      expect(xnnAuto.sessionConfigEntries, {
        'session.intra_op.allow_spinning': '0',
      });
      expect(xnnAuto.effectiveProviderSummary, 'XNNPACK+CPU (tuned)');

      // 3. Tuned XNNPACK with explicit 4 threads override.
      final xnn4 = resolveKokoroSessionConfig(
        config: base.copyWith(
          providers: const [OrtProvider.XNNPACK],
          threadsOverride: 4,
          xnnpackTuned: true,
        ),
        defaultThreads: androidDefaultThreads,
      );
      expect(xnn4.providers, [OrtProvider.XNNPACK, OrtProvider.CPU]);
      expect(xnn4.ortIntraOpThreads, 1);
      expect(xnn4.providerOptions, {
        'XNNPACK': {'intra_op_num_threads': '4'},
      });
      expect(xnn4.sessionConfigEntries, {
        'session.intra_op.allow_spinning': '0',
      });
      expect(
        xnn4.effectiveThreadSummary,
        contains('intra_op_num_threads: 4'),
      );
      expect(
        xnn4.effectiveThreadSummary,
        contains('session.intra_op.allow_spinning: 0'),
      );

      // 4. Untuned XNNPACK comparison mode leaves options null and passes threads to ORT.
      final xnnUntuned = resolveKokoroSessionConfig(
        config: base.copyWith(
          providers: const [OrtProvider.XNNPACK, OrtProvider.CPU],
          threadsOverride: 2,
          xnnpackTuned: false,
        ),
        defaultThreads: androidDefaultThreads,
      );
      expect(xnnUntuned.xnnpackTunedActive, isFalse);
      expect(xnnUntuned.ortIntraOpThreads, 2);
      expect(xnnUntuned.providerOptions, isNull);
      expect(xnnUntuned.sessionConfigEntries, isNull);
      expect(xnnUntuned.effectiveProviderSummary, 'XNNPACK+CPU (untuned)');
    });

    test('resolveKokoroSessionConfig & Markdown report include WebGPU fallback and providerOptions', () {
      const defaultThreads = OnnxThreadConfig(
        intraOpNumThreads: 2,
        interOpNumThreads: 1,
        totalProcessors: 8,
      );
      const base = TtsBenchmarkConfig(
        engines: [TtsEngineType.kokoro],
        providers: [OrtProvider.WEBGPU],
        providersRaw: 'webgpu',
        threadsOverride: null,
        runsPerSentence: 3,
        autoExit: false,
        autoDownload: false,
        kokoroModelPathOverride: null,
        piperModelPathOverride: null,
      );

      // Default WebGPU keeps providerOptions null and auto-appends CPU fallback.
      final defaultWebGpu = resolveKokoroSessionConfig(
        config: base,
        defaultThreads: defaultThreads,
      );
      expect(defaultWebGpu.providers, [OrtProvider.WEBGPU, OrtProvider.CPU]);
      expect(defaultWebGpu.providerOptions, isNull);
      expect(defaultWebGpu.providerOptionsSummary, 'none');
      expect(defaultWebGpu.effectiveProviderSummary, 'WEBGPU+CPU');
      expect(
        defaultWebGpu.effectiveThreadSummary,
        'intraOp=2, interOp=1; providerOptions=none',
      );

      // Tuned WebGPU populates providerOptionsSummary and Effective Config column.
      final tunedWebGpu = resolveKokoroSessionConfig(
        config: base.copyWith(
          providers: const [OrtProvider.CPU, OrtProvider.WEBGPU],
          webGpuOptions: parseWebGpuOptions(
            'preferredLayout=NHWC,validationMode=disabled',
          ),
        ),
        defaultThreads: defaultThreads,
      );
      expect(tunedWebGpu.providers, [OrtProvider.WEBGPU, OrtProvider.CPU]);
      expect(tunedWebGpu.providerOptions, {
        'WEBGPU': {'preferredLayout': 'NHWC', 'validationMode': 'disabled'},
      });
      expect(
        tunedWebGpu.providerOptionsSummary,
        '{WEBGPU: {preferredLayout: NHWC, validationMode: disabled}}',
      );
      expect(
        tunedWebGpu.effectiveThreadSummary,
        'intraOp=2, interOp=1; providerOptions={WEBGPU: {preferredLayout: NHWC, validationMode: disabled}}',
      );

      final env = BenchmarkEnvironmentInfo(
        timestampUtc: '2026-12-21T00:00:00.000Z',
        buildMode: 'profile',
        operatingSystem: 'linux',
        operatingSystemVersion: 'Linux 7.3',
        architecture: 'linux_x64',
        cpuCores: 4,
        availableOrtProviders: const ['CPU', 'WEBGPU'],
        ortPlatformVersion: 'Linux',
        detectedOrtBinary: 'libonnxruntime.so.1.32.0 (33.2 MB)',
        requestedProviders: tunedWebGpu.providers.map((p) => p.name).join(', '),
        defaultThreadConfig: defaultThreads,
        threadsOverride: null,
        runsPerSentence: 3,
        kokoroModelSummary: '`model_quantized.onnx` (88.1 MB)',
        piperModelSummary: 'not installed',
        kokoroProviderOptionsSummary: tunedWebGpu.providerOptionsSummary,
        kokoroSessionConfigSummary: tunedWebGpu.sessionConfigSummary,
      );
      final report = formatBenchmarkMarkdownReport(
        environment: env,
        results: [
          EngineBenchmarkResult(
            engineName: 'Kokoro',
            status: EngineBenchmarkStatus.passed,
            effectiveProviderSummary: tunedWebGpu.effectiveProviderSummary,
            effectiveThreadSummary: tunedWebGpu.effectiveThreadSummary,
            coldInitMs: 500.0,
            firstInferenceMs: 800.0,
            firstInferenceSanityPassed: true,
          ),
        ],
      );
      expect(
        report,
        contains(
          'providerOptions=`{WEBGPU: {preferredLayout: NHWC, validationMode: disabled}}`',
        ),
      );
      expect(
        report,
        contains(
          '| Kokoro | WEBGPU+CPU; intraOp=2, interOp=1; providerOptions={WEBGPU: {preferredLayout: NHWC, validationMode: disabled}} |',
        ),
      );
    });

    test('parseKokoroMemPattern, config copyWith, resolveKokoroSessionConfig & Markdown report handle enableMemPattern', () {
      expect(parseKokoroMemPattern(''), isNull);
      expect(parseKokoroMemPattern('default'), isNull);
      expect(parseKokoroMemPattern('  ORT_DEFAULT '), isNull);
      expect(parseKokoroMemPattern('auto'), isNull);
      expect(parseKokoroMemPattern('on'), isTrue);
      expect(parseKokoroMemPattern('TRUE'), isTrue);
      expect(parseKokoroMemPattern('1'), isTrue);
      expect(parseKokoroMemPattern('enabled'), isTrue);
      expect(parseKokoroMemPattern('off'), isFalse);
      expect(parseKokoroMemPattern('False'), isFalse);
      expect(parseKokoroMemPattern('0'), isFalse);
      expect(parseKokoroMemPattern('disabled'), isFalse);
      expect(parseKokoroMemPattern('unrecognized'), isNull);

      expect(formatKokoroMemPatternSummary(null, isAndroid: false), 'default (ON)');
      expect(formatKokoroMemPatternSummary(null, isAndroid: true), 'default (OFF)');
      expect(formatKokoroMemPatternSummary(true, isAndroid: false), 'ON');
      expect(formatKokoroMemPatternSummary(false, isAndroid: true), 'OFF');

      const defaultThreads = OnnxThreadConfig(
        intraOpNumThreads: 2,
        interOpNumThreads: 1,
        totalProcessors: 8,
      );
      const base = TtsBenchmarkConfig(
        engines: [TtsEngineType.kokoro],
        providers: [OrtProvider.CPU],
        providersRaw: 'cpu',
        threadsOverride: null,
        runsPerSentence: 3,
        autoExit: false,
        autoDownload: false,
        kokoroModelPathOverride: null,
        piperModelPathOverride: null,
      );

      final offCfg = base.copyWith(kokoroMemPattern: false);
      expect(offCfg.kokoroMemPattern, isFalse);
      final clearedCfg = offCfg.copyWith(clearKokoroMemPattern: true);
      expect(clearedCfg.kokoroMemPattern, isNull);

      // Default null keeps desktop effectiveThreadSummary identical to baseline.
      final desktopDefaultResolved = resolveKokoroSessionConfig(
        config: base,
        defaultThreads: defaultThreads,
        isAndroid: false,
      );
      expect(desktopDefaultResolved.enableMemPattern, isNull);
      expect(desktopDefaultResolved.memPatternSummary, isNull);
      expect(
        desktopDefaultResolved.effectiveThreadSummary,
        'intraOp=2, interOp=1',
      );

      // Default null reports OFF (auto) on Android while passing null to KokoroEngineBridge.
      final androidDefaultResolved = resolveKokoroSessionConfig(
        config: base,
        defaultThreads: defaultThreads,
        isAndroid: true,
      );
      expect(androidDefaultResolved.enableMemPattern, isNull);
      expect(androidDefaultResolved.memPatternSummary, 'OFF (auto)');
      expect(
        androidDefaultResolved.effectiveThreadSummary,
        'intraOp=2, interOp=1; memPattern=OFF (auto)',
      );

      // Explicit false appends memPattern=OFF across CPU, WebGPU, and tuned XNNPACK.
      final cpuOff = resolveKokoroSessionConfig(
        config: offCfg,
        defaultThreads: defaultThreads,
        isAndroid: false,
      );
      expect(cpuOff.enableMemPattern, isFalse);
      expect(cpuOff.memPatternSummary, 'OFF');
      expect(
        cpuOff.effectiveThreadSummary,
        'intraOp=2, interOp=1; memPattern=OFF',
      );

      final webGpuOff = resolveKokoroSessionConfig(
        config: offCfg.copyWith(providers: const [OrtProvider.WEBGPU]),
        defaultThreads: defaultThreads,
        isAndroid: false,
      );
      expect(webGpuOff.enableMemPattern, isFalse);
      expect(
        webGpuOff.effectiveThreadSummary,
        'intraOp=2, interOp=1; providerOptions=none; memPattern=OFF',
      );

      final xnnOff = resolveKokoroSessionConfig(
        config: offCfg.copyWith(
          providers: const [OrtProvider.XNNPACK],
          xnnpackTuned: true,
        ),
        defaultThreads: defaultThreads,
        isAndroid: true,
      );
      expect(xnnOff.enableMemPattern, isFalse);
      expect(xnnOff.effectiveThreadSummary, endsWith('; memPattern=OFF'));

      // Explicit true appends memPattern=ON on both desktop and Android.
      final cpuOn = resolveKokoroSessionConfig(
        config: base.copyWith(kokoroMemPattern: true),
        defaultThreads: defaultThreads,
        isAndroid: true,
      );
      expect(cpuOn.enableMemPattern, isTrue);
      expect(cpuOn.memPatternSummary, 'ON');
      expect(
        cpuOn.effectiveThreadSummary,
        'intraOp=2, interOp=1; memPattern=ON',
      );

      final envOff = BenchmarkEnvironmentInfo(
        timestampUtc: '2026-12-22T00:00:00.000Z',
        buildMode: 'profile',
        operatingSystem: 'linux',
        operatingSystemVersion: 'Linux 7.3',
        architecture: 'linux_x64',
        cpuCores: 4,
        availableOrtProviders: const ['CPU'],
        ortPlatformVersion: 'Linux',
        detectedOrtBinary: 'libonnxruntime.so.1.32.0 (33.2 MB)',
        requestedProviders: 'CPU',
        defaultThreadConfig: defaultThreads,
        threadsOverride: null,
        runsPerSentence: 3,
        kokoroModelSummary: '`model_quantized.onnx` (88.1 MB)',
        piperModelSummary: 'not installed',
        kokoroMemPattern: cpuOff.enableMemPattern,
        kokoroMemPatternSummary: cpuOff.memPatternSummary,
      );
      final reportOff = formatBenchmarkMarkdownReport(
        environment: envOff,
        results: [
          EngineBenchmarkResult(
            engineName: 'Kokoro',
            status: EngineBenchmarkStatus.passed,
            effectiveProviderSummary: cpuOff.effectiveProviderSummary,
            effectiveThreadSummary: cpuOff.effectiveThreadSummary,
            coldInitMs: 500.0,
            firstInferenceMs: 800.0,
            firstInferenceSanityPassed: true,
          ),
        ],
      );
      expect(reportOff, contains('memPattern=`OFF`'));
      expect(
        reportOff,
        contains('| Kokoro | CPU; intraOp=2, interOp=1; memPattern=OFF |'),
      );

      final envAndroidAuto = BenchmarkEnvironmentInfo(
        timestampUtc: '2026-12-24T00:00:00.000Z',
        buildMode: 'profile',
        operatingSystem: 'android',
        operatingSystemVersion: 'Android 14',
        architecture: 'android_arm64',
        cpuCores: 8,
        availableOrtProviders: const ['CPU'],
        ortPlatformVersion: 'Android 14',
        detectedOrtBinary: null,
        requestedProviders: 'CPU',
        defaultThreadConfig: defaultThreads,
        threadsOverride: null,
        runsPerSentence: 3,
        kokoroModelSummary: '`model_quantized.onnx` (88.1 MB)',
        piperModelSummary: 'not installed',
        kokoroMemPattern: androidDefaultResolved.enableMemPattern,
        kokoroMemPatternSummary: androidDefaultResolved.memPatternSummary,
      );
      final reportAndroidAuto = formatBenchmarkMarkdownReport(
        environment: envAndroidAuto,
        results: [
          EngineBenchmarkResult(
            engineName: 'Kokoro',
            status: EngineBenchmarkStatus.passed,
            effectiveProviderSummary:
                androidDefaultResolved.effectiveProviderSummary,
            effectiveThreadSummary:
                androidDefaultResolved.effectiveThreadSummary,
            coldInitMs: 1510.2,
            firstInferenceMs: 4105.6,
            firstInferenceSanityPassed: true,
          ),
        ],
      );
      expect(reportAndroidAuto, contains('memPattern=`OFF (auto)`'));
      expect(
        reportAndroidAuto,
        contains('| Kokoro | CPU; intraOp=2, interOp=1; memPattern=OFF (auto) |'),
      );

      const envDefault = BenchmarkEnvironmentInfo(
        timestampUtc: '2026-12-22T00:00:00.000Z',
        buildMode: 'profile',
        operatingSystem: 'linux',
        operatingSystemVersion: 'Linux 7.3',
        architecture: 'linux_x64',
        cpuCores: 4,
        availableOrtProviders: ['CPU'],
        ortPlatformVersion: 'Linux',
        detectedOrtBinary: 'libonnxruntime.so.1.32.0 (33.2 MB)',
        requestedProviders: 'CPU',
        defaultThreadConfig: defaultThreads,
        threadsOverride: null,
        runsPerSentence: 3,
        kokoroModelSummary: '`model_quantized.onnx` (88.1 MB)',
        piperModelSummary: 'not installed',
      );
      final reportDefault = formatBenchmarkMarkdownReport(
        environment: envDefault,
        results: const [],
      );
      expect(reportDefault, isNot(contains('memPattern=')));
    });
  });

  group('validateBenchmarkAudio', () {
    Float32List generateSine({
      required int sampleRate,
      required int durationMs,
      double amplitude = 0.25,
    }) {
      final count = (sampleRate * durationMs / 1000).round();
      final samples = Float32List(count);
      for (var i = 0; i < count; i++) {
        samples[i] =
            amplitude * math.sin(2 * math.pi * 440.0 * i / sampleRate);
      }
      return samples;
    }

    test('passes on valid sine wave and subtracts trailing silence from speechDurationMs', () {
      const sampleRate = 24000;
      const speechMs = 1000;
      final raw = generateSine(sampleRate: sampleRate, durationMs: speechMs);
      final wav = encodeWav(
        samples: raw,
        sampleRate: sampleRate,
        trailingSilenceMs: kTtsTrailingSilenceMs,
      );

      final result = validateBenchmarkAudio(
        wavBytes: wav,
        rawFloatSamples: raw,
      );

      expect(result.passed, isTrue);
      expect(result.nonFiniteCount, 0);
      expect(result.wavDurationMs, speechMs + kTtsTrailingSilenceMs);
      expect(result.speechDurationMs, speechMs);
      expect(result.rms, greaterThan(0.1));
      expect(result.acRms, greaterThan(0.1));
    });

    test('fails on empty WAV bytes', () {
      final result = validateBenchmarkAudio(wavBytes: Uint8List(0));
      expect(result.passed, isFalse);
      expect(result.failureReason, isNotNull);
    });

    test('catches NaN in raw float32 samples even after encodeWav masks it', () {
      final raw = generateSine(sampleRate: 24000, durationMs: 500);
      raw[100] = double.nan;
      final wav = encodeWav(
        samples: raw,
        sampleRate: 24000,
        trailingSilenceMs: kTtsTrailingSilenceMs,
      );

      final result = validateBenchmarkAudio(
        wavBytes: wav,
        rawFloatSamples: raw,
      );
      expect(result.passed, isFalse);
      expect(result.nonFiniteCount, 1);
      expect(result.failureReason, contains('NaN/Inf'));
    });

    test('catches Infinity in raw float32 samples even after encodeWav clamps it', () {
      final raw = generateSine(sampleRate: 24000, durationMs: 500);
      raw[42] = double.infinity;
      final wav = encodeWav(
        samples: raw,
        sampleRate: 24000,
        trailingSilenceMs: kTtsTrailingSilenceMs,
      );

      final result = validateBenchmarkAudio(
        wavBytes: wav,
        rawFloatSamples: raw,
      );
      expect(result.passed, isFalse);
      expect(result.nonFiniteCount, 1);
    });

    test('fails on all-zero silent WAV', () {
      final silent = Float32List(24000);
      final wav = encodeWav(
        samples: silent,
        sampleRate: 24000,
        trailingSilenceMs: kTtsTrailingSilenceMs,
      );

      final result = validateBenchmarkAudio(wavBytes: wav);
      expect(result.passed, isFalse);
      expect(result.failureReason, contains('Silent'));
    });

    test('fails on full-scale DC-railed WAV (clamped +Inf)', () {
      final railed = Float32List(24000)..fillRange(0, 24000, 1.0);
      final wav = encodeWav(
        samples: railed,
        sampleRate: 24000,
        trailingSilenceMs: kTtsTrailingSilenceMs,
      );

      final result = validateBenchmarkAudio(wavBytes: wav);
      expect(result.passed, isFalse);
      expect(result.failureReason, isNotNull);
    });
  });

  group('Statistics & Markdown formatting', () {
    test('computeMedian handles odd, even, and empty lists', () {
      expect(computeMedian(const []), 0.0);
      expect(computeMedian(const [30, 10, 20]), 20.0);
      expect(computeMedian(const [40, 10, 30, 20]), 25.0);
    });

    test('computeBenchmarkRtf computes synthesis_ms / audio_duration_ms', () {
      expect(
        computeBenchmarkRtf(synthesisMs: 500, audioDurationMs: 2000),
        closeTo(0.25, 1e-9),
      );
      expect(computeBenchmarkRtf(synthesisMs: 500, audioDurationMs: 0), 0.0);
    });

    test('formatBenchmarkMarkdownReport includes markers, notes, and honest per-engine config', () {
      const env = BenchmarkEnvironmentInfo(
        timestampUtc: '2026-12-21T00:00:00.000Z',
        buildMode: 'profile',
        operatingSystem: 'linux',
        operatingSystemVersion: 'Linux 6.12',
        architecture: 'linux_x64',
        cpuCores: 8,
        availableOrtProviders: ['CPU'],
        ortPlatformVersion: 'Linux',
        detectedOrtBinary: 'libonnxruntime.so.1.18.1 (14.2 MB)',
        requestedProviders: 'CPU',
        defaultThreadConfig: OnnxThreadConfig(
          intraOpNumThreads: 5,
          interOpNumThreads: 1,
          totalProcessors: 8,
        ),
        threadsOverride: null,
        runsPerSentence: 3,
        kokoroModelSummary: '`model_quantized.onnx` (86.0 MB)',
        piperModelSummary: '`piper-en_US-lessac-medium.onnx` (36.0 MB)',
      );

      final report = formatBenchmarkMarkdownReport(
        environment: env,
        results: const [
          EngineBenchmarkResult(
            engineName: 'Kokoro',
            status: EngineBenchmarkStatus.passed,
            effectiveProviderSummary: 'CPU',
            effectiveThreadSummary: 'intraOp=5, interOp=1',
            coldInitMs: 420.5,
            firstInferenceMs: 910.2,
            firstInferenceSanityPassed: true,
            sentences: [
              SentenceBenchmarkResult(
                sentenceId: 'short',
                label: 'Short',
                trialSynthesisMs: [300, 310, 320],
                medianSynthesisMs: 310.0,
                medianAudioDurationMs: 3100.0,
                rtf: 0.1,
                sanityPassedCount: 3,
                sanityTotalCount: 3,
              ),
              SentenceBenchmarkResult(
                sentenceId: 'medium',
                label: 'Medium',
                trialSynthesisMs: [600, 620, 640],
                medianSynthesisMs: 620.0,
                medianAudioDurationMs: 6200.0,
                rtf: 0.1,
                sanityPassedCount: 3,
                sanityTotalCount: 3,
              ),
              SentenceBenchmarkResult(
                sentenceId: 'long',
                label: 'Long',
                trialSynthesisMs: [1200, 1250, 1300],
                medianSynthesisMs: 1250.0,
                medianAudioDurationMs: 12500.0,
                rtf: 0.1,
                sanityPassedCount: 3,
                sanityTotalCount: 3,
              ),
            ],
            currentRssAfterRunMb: 280.4,
            peakRssMb: 312.8,
          ),
          EngineBenchmarkResult(
            engineName: 'Piper',
            status: EngineBenchmarkStatus.skipped,
            effectiveProviderSummary: 'CPU (hardcoded in piper.cpp)',
            effectiveThreadSummary: 'ORT default threads, ORT_DISABLE_ALL',
            skipOrErrorReason: 'no Piper model installed',
          ),
        ],
      );

      expect(report, startsWith(kBenchmarkReportStartMarker));
      expect(report.trimRight(), endsWith(kBenchmarkReportEndMarker));
      expect(report, contains('end-to-end `bridge.speak()` wall time'));
      expect(report, contains('CPU (hardcoded in piper.cpp)'));
      expect(report, contains('PASS (10/10)'));
      expect(report, contains('SKIPPED (no Piper model installed)'));
      expect(report, contains('providerOptions=`none`'));
      expect(report, contains('sessionConfigEntries=`none`'));

      const tunedEnv = BenchmarkEnvironmentInfo(
        timestampUtc: '2026-12-21T00:00:00.000Z',
        buildMode: 'profile',
        operatingSystem: 'android',
        operatingSystemVersion: 'Android 14',
        architecture: 'android_arm64',
        cpuCores: 8,
        availableOrtProviders: ['XNNPACK', 'CPU'],
        ortPlatformVersion: 'Android 14',
        detectedOrtBinary: null,
        requestedProviders: 'XNNPACK, CPU',
        defaultThreadConfig: OnnxThreadConfig(
          intraOpNumThreads: 2,
          interOpNumThreads: 1,
          totalProcessors: 8,
        ),
        threadsOverride: 4,
        runsPerSentence: 3,
        kokoroModelSummary: '`model_quantized.onnx` (88.1 MB)',
        piperModelSummary: 'not installed',
        xnnpackTuned: true,
        kokoroProviderOptionsSummary: '{XNNPACK: {intra_op_num_threads: 4}}',
        kokoroSessionConfigSummary: '{session.intra_op.allow_spinning: 0}',
      );

      final tunedReport = formatBenchmarkMarkdownReport(
        environment: tunedEnv,
        results: const [
          EngineBenchmarkResult(
            engineName: 'Kokoro',
            status: EngineBenchmarkStatus.passed,
            effectiveProviderSummary: 'XNNPACK+CPU (tuned)',
            effectiveThreadSummary:
                'ORT intraOp=1, interOp=1; providerOptions={XNNPACK: {intra_op_num_threads: 4}} (override); sessionConfig={session.intra_op.allow_spinning: 0}',
            coldInitMs: 900.0,
            firstInferenceMs: 1200.0,
            firstInferenceSanityPassed: true,
          ),
        ],
      );

      expect(
        tunedReport,
        contains('providerOptions=`{XNNPACK: {intra_op_num_threads: 4}}`'),
      );
      expect(
        tunedReport,
        contains(
          'sessionConfigEntries=`{session.intra_op.allow_spinning: 0}`',
        ),
      );
      expect(tunedReport, contains('XNNPACK+CPU (tuned)'));
      expect(
        tunedReport,
        contains(
          'Requested Piper Config**: provider=`CPU (Piper FFI)`, '
          'threads=`auto`, graphOpt=`ORT_ENABLE_EXTENDED`',
        ),
      );
    });
  });

  group('Piper benchmark configuration', () {
    const defaultThreads = OnnxThreadConfig(
      intraOpNumThreads: 2,
      interOpNumThreads: 1,
      totalProcessors: 8,
    );

    test('parsePiperOptLevel handles canonical, ORT, and fallback values', () {
      expect(
        parsePiperOptLevel('disable_all'),
        PiperGraphOptimizationLevel.disableAll,
      );
      expect(parsePiperOptLevel('basic'), PiperGraphOptimizationLevel.basic);
      expect(
        parsePiperOptLevel('extended'),
        PiperGraphOptimizationLevel.extended,
      );
      expect(parsePiperOptLevel('all'), PiperGraphOptimizationLevel.all);
      expect(
        parsePiperOptLevel('ORT_ENABLE_ALL'),
        PiperGraphOptimizationLevel.all,
      );
      expect(parsePiperOptLevel(''), PiperGraphOptimizationLevel.extended);
      expect(
        parsePiperOptLevel('unknown'),
        PiperGraphOptimizationLevel.extended,
      );
    });

    test('parsePiperThreadSelection honors BENCH_PIPER_THREADS and BENCH_THREADS fallback', () {
      final defaultSelection = parsePiperThreadSelection(
        piperThreadsRaw: '',
        globalThreadsOverride: null,
      );
      expect(defaultSelection.mode, PiperThreadMode.autoProfiled);
      expect(defaultSelection.explicitThreads, isNull);

      final globalFallback = parsePiperThreadSelection(
        piperThreadsRaw: '',
        globalThreadsOverride: 2,
      );
      expect(globalFallback.mode, PiperThreadMode.explicit);
      expect(globalFallback.explicitThreads, 2);

      final explicitOrtDefault = parsePiperThreadSelection(
        piperThreadsRaw: 'ort_default',
        globalThreadsOverride: 4,
      );
      expect(explicitOrtDefault.mode, PiperThreadMode.ortDefault);
      expect(explicitOrtDefault.explicitThreads, isNull);

      final autoProfiled = parsePiperThreadSelection(
        piperThreadsRaw: 'auto',
        globalThreadsOverride: null,
      );
      expect(autoProfiled.mode, PiperThreadMode.autoProfiled);
      expect(autoProfiled.explicitThreads, isNull);

      final explicitCount = parsePiperThreadSelection(
        piperThreadsRaw: '4',
        globalThreadsOverride: 2,
      );
      expect(explicitCount.mode, PiperThreadMode.explicit);
      expect(explicitCount.explicitThreads, 4);
    });

    test('resolvePiperSessionConfig resolves production default, baseline, graph-opt, and explicit modes', () {
      const baseCfg = TtsBenchmarkConfig(
        engines: [TtsEngineType.piper],
        providers: [OrtProvider.CPU],
        providersRaw: 'cpu',
        threadsOverride: null,
        runsPerSentence: 3,
        autoExit: false,
        autoDownload: false,
        kokoroModelPathOverride: null,
        piperModelPathOverride: null,
      );

      final productionDefault = resolvePiperSessionConfig(
        config: baseCfg,
        defaultThreads: defaultThreads,
      );
      expect(productionDefault.intraOpThreads, 2);
      expect(productionDefault.interOpThreads, 1);
      expect(
        productionDefault.graphOptimizationLevel,
        PiperGraphOptimizationLevel.extended,
      );
      expect(productionDefault.effectiveProviderSummary, 'CPU (Piper FFI)');
      expect(
        productionDefault.effectiveThreadSummary,
        'intraOp=2 (auto), interOp=1, ORT_ENABLE_EXTENDED',
      );

      final baseline = resolvePiperSessionConfig(
        config: baseCfg.copyWith(
          piperGraphOptLevel: PiperGraphOptimizationLevel.disableAll,
          piperThreadMode: PiperThreadMode.ortDefault,
        ),
        defaultThreads: defaultThreads,
      );
      expect(baseline.intraOpThreads, 0);
      expect(baseline.interOpThreads, 0);
      expect(
        baseline.graphOptimizationLevel,
        PiperGraphOptimizationLevel.disableAll,
      );
      expect(
        baseline.effectiveThreadSummary,
        'ORT default threads, ORT_DISABLE_ALL',
      );

      final graphOptOnly = resolvePiperSessionConfig(
        config: baseCfg.copyWith(
          piperGraphOptLevel: PiperGraphOptimizationLevel.all,
          piperThreadMode: PiperThreadMode.ortDefault,
        ),
        defaultThreads: defaultThreads,
      );
      expect(graphOptOnly.intraOpThreads, 0);
      expect(graphOptOnly.interOpThreads, 0);
      expect(
        graphOptOnly.effectiveThreadSummary,
        'ORT default threads, ORT_ENABLE_ALL',
      );

      final explicitThreads = resolvePiperSessionConfig(
        config: baseCfg.copyWith(
          piperGraphOptLevel: PiperGraphOptimizationLevel.extended,
          piperThreadMode: PiperThreadMode.explicit,
          piperThreadsOverride: 4,
        ),
        defaultThreads: defaultThreads,
      );
      expect(explicitThreads.intraOpThreads, 4);
      expect(explicitThreads.interOpThreads, 1);
      expect(
        explicitThreads.effectiveThreadSummary,
        'intraOp=4 (override), interOp=1, ORT_ENABLE_EXTENDED',
      );
    });

    test('formatBenchmarkMarkdownReport displays dynamic Piper config', () {
      const env = BenchmarkEnvironmentInfo(
        timestampUtc: '2026-12-21T00:00:00.000Z',
        buildMode: 'profile',
        operatingSystem: 'linux',
        operatingSystemVersion: 'Linux 6.12',
        architecture: 'linux_x64',
        cpuCores: 4,
        availableOrtProviders: ['CPU'],
        ortPlatformVersion: 'Linux',
        detectedOrtBinary: 'libonnxruntime.so.1.18.1 (14.2 MB)',
        requestedProviders: 'CPU',
        defaultThreadConfig: OnnxThreadConfig(
          intraOpNumThreads: 1,
          interOpNumThreads: 1,
          totalProcessors: 4,
        ),
        threadsOverride: null,
        runsPerSentence: 3,
        kokoroModelSummary: 'not installed',
        piperModelSummary: '`piper-en_US-lessac-medium.onnx` (60.3 MB)',
        piperGraphOptSummary: 'ORT_ENABLE_ALL',
        piperThreadSummary: 'intraOp=2 (override), interOp=1',
      );

      final report = formatBenchmarkMarkdownReport(
        environment: env,
        results: const [
          EngineBenchmarkResult(
            engineName: 'Piper',
            status: EngineBenchmarkStatus.passed,
            effectiveProviderSummary: 'CPU (Piper FFI)',
            effectiveThreadSummary:
                'intraOp=2 (override), interOp=1, ORT_ENABLE_ALL',
            coldInitMs: 450.0,
            firstInferenceMs: 120.0,
            firstInferenceSanityPassed: true,
          ),
        ],
      );

      expect(
        report,
        contains(
          'Requested Piper Config**: provider=`CPU (Piper FFI)`, '
          'threads=`intraOp=2 (override), interOp=1`, '
          'graphOpt=`ORT_ENABLE_ALL`',
        ),
      );
      expect(
        report,
        contains(
          'CPU (Piper FFI); intraOp=2 (override), interOp=1, ORT_ENABLE_ALL',
        ),
      );
    });

    test('selectPreferredBundledOrtBinaryName prefers full semantic version and skips provider helpers', () {
      expect(
        selectPreferredBundledOrtBinaryName(const [
          'libonnxruntime_providers_shared.so',
          'libonnxruntime.so',
          'libonnxruntime.so.1',
          'libonnxruntime.so.1.32.0',
        ]),
        'libonnxruntime.so.1.32.0',
      );
      expect(
        selectPreferredBundledOrtBinaryName(const [
          'libonnxruntime_providers_shared.so',
          'libonnxruntime.so.1',
        ]),
        'libonnxruntime.so.1',
      );
      expect(
        selectPreferredBundledOrtBinaryName(const [
          'mupdf.dll',
          'onnxruntime.dll',
        ]),
        'onnxruntime.dll',
      );
      expect(
        selectPreferredBundledOrtBinaryName(const [
          'libonnxruntime_providers_shared.so',
          'libpiper.so',
        ]),
        isNull,
      );
    });
  });

  group('Stress & Soak mode', () {
    test('defines a 135-word multi-clause stress sentence and 30 soak sentences', () {
      final wordCount = kStressLongSentence.text
          .trim()
          .split(RegExp(r'\s+'))
          .where((w) => RegExp(r'[A-Za-z0-9]').hasMatch(w))
          .length;
      expect(wordCount, equals(kStressLongSentence.wordCount));
      expect(kStressLongSentence.wordCount, equals(135));
      expect(kStressSoakSentences, hasLength(30));
    });

    test('formatBenchmarkMarkdownReport renders Stress & Soak section only when present', () {
      const env = BenchmarkEnvironmentInfo(
        timestampUtc: '2026-12-24T00:00:00.000Z',
        buildMode: 'profile',
        operatingSystem: 'linux',
        operatingSystemVersion: 'Linux 6.12',
        architecture: 'linux_x64',
        cpuCores: 8,
        availableOrtProviders: ['CPU'],
        ortPlatformVersion: 'Linux',
        detectedOrtBinary: 'libonnxruntime.so.1.32.0 (33.2 MB)',
        requestedProviders: 'CPU',
        defaultThreadConfig: OnnxThreadConfig(
          intraOpNumThreads: 5,
          interOpNumThreads: 1,
          totalProcessors: 8,
        ),
        threadsOverride: null,
        runsPerSentence: 3,
        kokoroModelSummary: '`model_quantized.onnx` (88.1 MB)',
        piperModelSummary: 'not installed',
      );
      const soak = StressSoakResult(
        longSentenceSynthesisMs: 2400.0,
        longSentenceAudioDurationMs: 32000.0,
        longSentenceChunkCount: 4,
        longSentenceSanityPassed: true,
        longSentenceCurrentRssMb: 420.5,
        longSentencePeakRssMb: 510.2,
        soakTotalCount: 30,
        soakSanityPassedCount: 30,
        soakSamples: [
          SoakRssSample(
            sentenceNumber: 1,
            currentRssMb: 410.0,
            peakRssMb: 510.2,
            chunkCount: 1,
          ),
          SoakRssSample(
            sentenceNumber: 30,
            currentRssMb: 412.0,
            peakRssMb: 510.2,
            chunkCount: 1,
          ),
        ],
        rssAfterDisposeMb: 190.4,
      );
      final report = formatBenchmarkMarkdownReport(
        environment: env,
        results: const [
          EngineBenchmarkResult(
            engineName: 'Kokoro',
            status: EngineBenchmarkStatus.passed,
            effectiveProviderSummary: 'CPU',
            effectiveThreadSummary: 'intraOp=5, interOp=1',
            firstInferenceSanityPassed: true,
            stressSoakResult: soak,
          ),
        ],
      );
      expect(report, contains('## Stress & Soak Results'));
      expect(report, contains('chunks=`4`'));
      expect(report, contains('sanity=`30/30`'));
      expect(report, contains('| S1 | 410.0 | 510.2 | 1 |'));
      expect(report, contains('| S30 | 412.0 | 510.2 | 1 |'));
      expect(report, contains('PASS (32/32)'));
    });
  });
}
