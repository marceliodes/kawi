import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/features/tts/models/tts_models.dart';
import 'package:kawi/features/tts/services/onnx_thread_profiler.dart';
import 'package:kawi/features/tts/services/tts_engine_bridge.dart';
import 'package:kawi/features/tts/services/voice_manager_service.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class MockPathProviderPlatform extends PathProviderPlatform {
  final Directory _tempDir = Directory.systemTemp.createTempSync(
    'kawi_tts_test_',
  );

  @override
  Future<String?> getApplicationDocumentsPath() async => _tempDir.path;

  @override
  Future<String?> getApplicationSupportPath() async => _tempDir.path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    PathProviderPlatform.instance = MockPathProviderPlatform();
  });

  group('KokoroEngineBridge Tests', () {
    setUp(KokoroEngineBridge.resetAvailability);

    tearDown(KokoroEngineBridge.resetAvailability);

    test('initial state has correct defaults', () {
      final bridge = KokoroEngineBridge();
      expect(bridge.isInitialized, isFalse);
      expect(bridge.isSpeaking, isFalse);
      expect(bridge.isPaused, isFalse);
      expect(KokoroEngineBridge.isKokoroSupported, isTrue);
      expect(KokoroEngineBridge.isAvailable, isTrue);
    });

    test('fallback to Piper when Kokoro ONNX session initialization fails', () async {
      final bridge = KokoroEngineBridge();
      const voice = TtsVoiceModel(
        id: 'kokoro-default',
        name: 'Kokoro - Default (af)',
        engineType: TtsEngineType.kokoro,
        localPath: '/tmp/nonexistent_kokoro_model.onnx',
      );

      // In unit test environment, Kokoro ONNX native library is not available,
      // simulating an invalid opset / missing library failure.
      await bridge.initialize(voice: voice);

      // It should mark Kokoro as unsupported and fall back to Piper
      expect(KokoroEngineBridge.isKokoroSupported, isFalse);
      expect(KokoroEngineBridge.isAvailable, isFalse);
      expect(bridge.isInitialized, isTrue);
    });

    test('when isKokoroSupported is false, initialize directly falls back to Piper', () async {
      KokoroEngineBridge.isKokoroSupported = false;

      final bridge = KokoroEngineBridge();
      const voice = TtsVoiceModel(
        id: 'kokoro-default',
        name: 'Kokoro - Default (af)',
        engineType: TtsEngineType.kokoro,
      );

      await bridge.initialize(voice: voice);
      expect(bridge.isInitialized, isTrue);
    });

    test('pause, stop, and dispose handle fallback state cleanly', () async {
      final bridge = KokoroEngineBridge();
      const voice = TtsVoiceModel(
        id: 'kokoro-default',
        name: 'Kokoro - Default (af)',
        engineType: TtsEngineType.kokoro,
      );

      await bridge.initialize(voice: voice);

      await bridge.pause();
      expect(bridge.isPaused, isTrue);

      await bridge.stop();
      expect(bridge.isSpeaking, isFalse);
      expect(bridge.isPaused, isFalse);

      await bridge.dispose();
      expect(bridge.isInitialized, isFalse);
    });

    test(
      'speak with empty text delegates and invokes onDone immediately',
      () async {
        final bridge = KokoroEngineBridge();
        const voice = TtsVoiceModel(
          id: 'kokoro-default',
          name: 'Kokoro - Default (af)',
          engineType: TtsEngineType.kokoro,
        );
        await bridge.initialize(voice: voice);

        var doneCalled = false;
        await bridge.speak(
          '   ',
          onDone: () {
            doneCalled = true;
          },
        );

        expect(doneCalled, isTrue);
      },
    );

    test('when Kokoro is unsupported, VoiceManagerService marks Kokoro voices as not installed', () async {
      KokoroEngineBridge.isKokoroSupported = false;

      final service = VoiceManagerService();
      final voices = await service.loadAllVoices();

      final kokoroVoices = voices.where(
        (v) => v.engineType == TtsEngineType.kokoro,
      );
      for (final kv in kokoroVoices) {
        expect(kv.isInstalled, isFalse);
        expect(kv.description, contains('Piper fallback active'));
      }
    });

    test('phonemizePreservingPunctuation keeps comma attached to "self," and preserves abbreviations', () {
      const sentence =
          'It was the morning after my encounter with the man who claimed to be my future self, and I hadn\'t slept a wink.';

      final segmentsSeen = <String>[];
      final ipa = KokoroEngineBridge.phonemizePreservingPunctuation(sentence, (
        seg,
      ) {
        segmentsSeen.add(seg);
        return seg
            .toLowerCase()
            .replaceAll('future', 'fjˈuːtʃɚ')
            .replaceAll('self', 'sˈɛlf')
            .replaceAll('wink', 'wˈɪŋk');
      });

      expect(segmentsSeen.length, equals(2));
      expect(segmentsSeen[0], endsWith('future self'));
      expect(segmentsSeen[1], startsWith('and'));
      expect(ipa, contains('fjˈuːtʃɚ sˈɛlf, and'));
      expect(ipa, isNot(contains('fjˈuːtʃɚ,')));
      expect(ipa, endsWith('wˈɪŋk.'));

      final abbrevSegments = <String>[];
      final abbrevIpa = KokoroEngineBridge.phonemizePreservingPunctuation(
        'Dr. Smith arrived, and left.',
        (seg) {
          abbrevSegments.add(seg);
          return seg.toLowerCase();
        },
      );
      expect(abbrevSegments, equals(['Dr. Smith arrived', 'and left']));
      expect(abbrevIpa, equals('dr. smith arrived, and left.'));
    });

    test('voice cache evicts previous voice style so at most 1 embedding stays resident', () async {
      final tempDir = Directory.systemTemp.createTempSync('kokoro_voice_cache_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final voicesDir = Directory('${tempDir.path}/voices')..createSync();
      File('${voicesDir.path}/af.bin').writeAsBytesSync(
        Float32List.fromList([1.0, 2.0, 3.0, 4.0]).buffer.asUint8List(),
      );
      File('${voicesDir.path}/af_bella.bin').writeAsBytesSync(
        Float32List.fromList([5.0, 6.0, 7.0, 8.0]).buffer.asUint8List(),
      );
      File('${voicesDir.path}/am_adam.bin').writeAsBytesSync(
        Float32List.fromList([9.0, 10.0, 11.0, 12.0]).buffer.asUint8List(),
      );

      final bridge = KokoroEngineBridge()
        ..debugResolvedModelPath = '${tempDir.path}/model_quantized.onnx';

      expect(bridge.cachedVoiceEmbeddingCount, equals(0));

      final defFirst = await bridge.loadVoiceEmbeddingForTesting('Default');
      expect(bridge.cachedVoiceEmbeddingCount, equals(1));
      expect(defFirst[0], equals(1.0));

      // Repeat lookup returns identical cached Float32List
      final defSecond = await bridge.loadVoiceEmbeddingForTesting('Default');
      expect(identical(defFirst, defSecond), isTrue);
      expect(bridge.cachedVoiceEmbeddingCount, equals(1));

      // Switching styles clears previous embedding so count never exceeds 1
      final bella = await bridge.loadVoiceEmbeddingForTesting('Bella');
      expect(bridge.cachedVoiceEmbeddingCount, equals(1));
      expect(bella[0], equals(5.0));

      final adam = await bridge.loadVoiceEmbeddingForTesting('Adam');
      expect(bridge.cachedVoiceEmbeddingCount, equals(1));
      expect(adam[0], equals(9.0));

      await bridge.dispose();
      expect(bridge.cachedVoiceEmbeddingCount, equals(0));
    });

    test('OrtSessionOptions.toMap omits empty/null providerOptions and sessionConfigEntries and serializes populated maps', () {
      final defaultOpts = OrtSessionOptions(
        intraOpNumThreads: 2,
        interOpNumThreads: 1,
        useArena: false,
      ).toMap();
      expect(defaultOpts.containsKey('providerOptions'), isFalse);
      expect(defaultOpts.containsKey('sessionConfigEntries'), isFalse);
      expect(defaultOpts['useArena'], isFalse);

      final emptyOpts = OrtSessionOptions(
        providerOptions: const {},
        sessionConfigEntries: const {},
      ).toMap();
      expect(emptyOpts.containsKey('providerOptions'), isFalse);
      expect(emptyOpts.containsKey('sessionConfigEntries'), isFalse);

      final tunedOpts = OrtSessionOptions(
        intraOpNumThreads: 1,
        interOpNumThreads: 1,
        providers: const [OrtProvider.XNNPACK, OrtProvider.CPU],
        useArena: false,
        providerOptions: const {
          'XNNPACK': {'intra_op_num_threads': '4'},
        },
        sessionConfigEntries: const {'session.intra_op.allow_spinning': '0'},
      ).toMap();

      expect(tunedOpts['intraOpNumThreads'], 1);
      expect(tunedOpts['interOpNumThreads'], 1);
      expect(tunedOpts['providers'], ['XNNPACK', 'CPU']);
      expect(tunedOpts['useArena'], isFalse);
      expect(tunedOpts['providerOptions'], {
        'XNNPACK': {'intra_op_num_threads': '4'},
      });
      expect(tunedOpts['sessionConfigEntries'], {
        'session.intra_op.allow_spinning': '0',
      });
    });

    test('KokoroEngineBridge plumbs providerOptionsOverride and sessionConfigEntriesOverride to MethodChannel', () async {
      const channel = MethodChannel('flutter_onnxruntime');
      Map<Object?, Object?>? capturedArgs;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'createSession') {
              capturedArgs = call.arguments as Map<Object?, Object?>?;
              return <String, dynamic>{
                'sessionId': 'test-session-1',
                'inputNames': <String>['input_ids', 'style', 'speed'],
                'outputNames': <String>['audio'],
              };
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      const threadCfg = OnnxThreadConfig(
        intraOpNumThreads: 2,
        interOpNumThreads: 1,
        totalProcessors: 8,
      );

      // Default bridge preserves desktop CPU defaults (enableMemPattern omitted)
      // and defaults to enableMemPattern: false on Android.
      final defaultBridge = KokoroEngineBridge();
      final desktopDefaultOptions = defaultBridge.buildSessionOptionsForTesting(
        threadConfig: threadCfg,
        isAndroid: false,
      );
      expect(desktopDefaultOptions.intraOpNumThreads, 2);
      expect(desktopDefaultOptions.interOpNumThreads, 1);
      expect(desktopDefaultOptions.useArena, isFalse);
      expect(desktopDefaultOptions.enableMemPattern, isNull);
      expect(
        desktopDefaultOptions.toMap().containsKey('enableMemPattern'),
        isFalse,
      );
      expect(desktopDefaultOptions.providerOptions, isNull);
      expect(desktopDefaultOptions.sessionConfigEntries, isNull);

      final androidDefaultOptions = defaultBridge.buildSessionOptionsForTesting(
        threadConfig: threadCfg,
        isAndroid: true,
      );
      expect(androidDefaultOptions.enableMemPattern, isFalse);
      expect(androidDefaultOptions.toMap()['enableMemPattern'], isFalse);

      // Explicit overrides win over platform defaults on both Android and desktop.
      final androidOverrideOn = KokoroEngineBridge(
        enableMemPatternOverride: true,
      ).buildSessionOptionsForTesting(
        threadConfig: threadCfg,
        isAndroid: true,
      );
      expect(androidOverrideOn.enableMemPattern, isTrue);
      expect(androidOverrideOn.toMap()['enableMemPattern'], isTrue);

      final desktopOverrideOff = KokoroEngineBridge(
        enableMemPatternOverride: false,
      ).buildSessionOptionsForTesting(
        threadConfig: threadCfg,
        isAndroid: false,
      );
      expect(desktopOverrideOff.enableMemPattern, isFalse);
      expect(desktopOverrideOff.toMap()['enableMemPattern'], isFalse);

      // Override bridge plumbs tuned XNNPACK options cleanly through MethodChannel.
      final tunedBridge = KokoroEngineBridge(
        intraOpThreadsOverride: 1,
        interOpThreadsOverride: 1,
        providersOverride: const [OrtProvider.XNNPACK, OrtProvider.CPU],
        providerOptionsOverride: const {
          'XNNPACK': {'intra_op_num_threads': '4'},
        },
        sessionConfigEntriesOverride: const {
          'session.intra_op.allow_spinning': '0',
        },
      );
      final tunedOptions = tunedBridge.buildSessionOptionsForTesting(
        threadConfig: threadCfg,
      );

      final session = await OnnxRuntime().createSession(
        '/tmp/fake_kokoro.onnx',
        options: tunedOptions,
      );
      expect(session.id, 'test-session-1');
      expect(capturedArgs, isNotNull);
      final sentOptions =
          capturedArgs!['sessionOptions'] as Map<Object?, Object?>;
      expect(sentOptions['intraOpNumThreads'], 1);
      expect(sentOptions['interOpNumThreads'], 1);
      expect(sentOptions['useArena'], isFalse);
      expect(sentOptions.containsKey('enableMemPattern'), isFalse);
      expect(sentOptions['providers'], ['XNNPACK', 'CPU']);
      expect(sentOptions['providerOptions'], {
        'XNNPACK': {'intra_op_num_threads': '4'},
      });
      expect(sentOptions['sessionConfigEntries'], {
        'session.intra_op.allow_spinning': '0',
      });

      // Verify live MethodChannel plumbing with explicit enableMemPattern=false and true.
      for (final flag in const [false, true]) {
        capturedArgs = null;
        final memPatternBridge = KokoroEngineBridge(
          enableMemPatternOverride: flag,
        );
        final memPatternOptions = memPatternBridge.buildSessionOptionsForTesting(
          threadConfig: threadCfg,
        );
        expect(memPatternOptions.enableMemPattern, flag);
        await OnnxRuntime().createSession(
          '/tmp/fake_kokoro.onnx',
          options: memPatternOptions,
        );
        final sentMemPatternOptions =
            capturedArgs!['sessionOptions'] as Map<Object?, Object?>;
        expect(sentMemPatternOptions['enableMemPattern'], flag);
      }

      // Verify WEBGPU + CPU provider list and WEBGPU providerOptions serialize cleanly.
      capturedArgs = null;
      final webGpuBridge = KokoroEngineBridge(
        intraOpThreadsOverride: 2,
        interOpThreadsOverride: 1,
        providersOverride: const [OrtProvider.WEBGPU, OrtProvider.CPU],
        providerOptionsOverride: const {
          'WEBGPU': {'preferredLayout': 'NHWC', 'validationMode': 'disabled'},
        },
      );
      final webGpuOptions = webGpuBridge.buildSessionOptionsForTesting(
        threadConfig: threadCfg,
      );
      await OnnxRuntime().createSession(
        '/tmp/fake_kokoro.onnx',
        options: webGpuOptions,
      );
      final sentWebGpuOptions =
          capturedArgs!['sessionOptions'] as Map<Object?, Object?>;
      expect(sentWebGpuOptions['providers'], ['WEBGPU', 'CPU']);
      expect(sentWebGpuOptions['providerOptions'], {
        'WEBGPU': {'preferredLayout': 'NHWC', 'validationMode': 'disabled'},
      });
    });
  });
}
