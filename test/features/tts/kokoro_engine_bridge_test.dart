import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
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

    test('clause splitter keeps short sentences untouched and follows punctuation priority', () {
      expect(KokoroEngineBridge.defaultMaxTokensPerChunk, equals(220));

      // Short sentence <= 220 tokens returns single chunk untouched.
      const shortSentence = 'The lantern flickered once before the hallway went dark.';
      final shortChunks = KokoroEngineBridge.splitTextIntoTokenBoundedChunks(
        shortSentence,
        maxTokens: 220,
        countTokens: (s) => s.length,
      );
      expect(shortChunks, hasLength(1));
      expect(shortChunks.first.text, equals(shortSentence));
      expect(shortChunks.first.hasNaturalEndPause, isTrue);

      // Tier 1 (semicolon/colon) wins over Tier 2 (em dash) and Tier 3 (comma).
      const tier1Text =
          'The rain rattled steadily against the slate roof; '
          'meanwhile — out in the dark orchard, lantern light flickered softly.';
      final t1 = KokoroEngineBridge.findBestClauseSplit(tier1Text);
      expect(t1, isNotNull);
      expect(t1!.left.text, endsWith(';'));
      expect(t1.left.hasNaturalEndPause, isTrue);
      expect(t1.right.text, startsWith('meanwhile'));

      // Tier 2 (em/en dash) wins over Tier 3 (comma) and ignores intra-word hyphen.
      const tier2Text =
          'Rudeus faced the Man-God silently, clutching the letter — '
          'and he finally understood the quiet warning hidden inside.';
      final t2 = KokoroEngineBridge.findBestClauseSplit(tier2Text);
      expect(t2, isNotNull);
      expect(t2!.left.text, endsWith('—'));
      expect(t2.left.text, contains('Man-God'));
      expect(t2.left.hasNaturalEndPause, isTrue);

      // Tier 3 (comma) keeps closing quotes attached and skips numeric commas.
      const tier3Text =
          'He checked the ledger of 1,000 crowns carefully and said “Consult Nanahoshi,” '
          'while the wind howled outside the tall stone courtyard archway.';
      final t3 = KokoroEngineBridge.findBestClauseSplit(tier3Text);
      expect(t3, isNotNull);
      expect(t3!.left.text, endsWith('“Consult Nanahoshi,”'));
      expect(t3.left.hasNaturalEndPause, isTrue);

      // Abbreviations and decimals never split mid-token.
      const abbrevText =
          'At 10:30 Dr. Smith measured 3.14 units with e.g. copper wire '
          'and carefully recorded every single reading for Mr. Vance to review.';
      final abbrevSplit = KokoroEngineBridge.findBestClauseSplit(abbrevText);
      expect(abbrevSplit, isNotNull);
      expect(abbrevSplit!.left.text, isNot(endsWith('Dr.')));
      expect(abbrevSplit.left.text, isNot(endsWith('Mr.')));
      expect(abbrevSplit.left.text, isNot(endsWith('e.g.')));
      expect(abbrevSplit.left.text, isNot(endsWith('10:')));
      expect(abbrevSplit.left.text, isNot(endsWith('3.')));

      // Tier 5: 120-word zero-punctuation stream splits on whitespace without synthetic comma.
      final noPunc = List.generate(120, (i) => i == 60 ? 'and' : 'word').join(' ');
      final noPuncChunks = KokoroEngineBridge.splitTextIntoTokenBoundedChunks(
        noPunc,
        maxTokens: 150,
        countTokens: (s) => s.length,
      );
      expect(noPuncChunks.length, greaterThan(2));
      expect(noPuncChunks.first.hasNaturalEndPause, isFalse);
      expect(
        KokoroEngineBridge.prepareChunkTextForPhonemizer(
          noPuncChunks.first.text,
          isFinalChunk: false,
          hasNaturalEndPause: noPuncChunks.first.hasNaturalEndPause,
        ),
        isNot(endsWith(',')),
      );
      // Em-dash is never mutated into "—,".
      expect(
        KokoroEngineBridge.prepareChunkTextForPhonemizer(
          'He hesitated —',
          isFinalChunk: false,
          hasNaturalEndPause: true,
        ),
        equals('He hesitated —'),
      );
      // Final chunk without punctuation still gets trailing comma.
      expect(
        KokoroEngineBridge.prepareChunkTextForPhonemizer(
          noPuncChunks.last.text,
          isFinalChunk: true,
          hasNaturalEndPause: true,
        ),
        endsWith(','),
      );

      // Tier 6: pathological unbroken token terminates under maxTokens.
      final solid = 'a' * 500;
      final solidChunks = KokoroEngineBridge.splitTextIntoTokenBoundedChunks(
        solid,
        maxTokens: 100,
        countTokens: (s) => s.length,
      );
      expect(solidChunks.length, greaterThanOrEqualTo(5));
      for (final c in solidChunks) {
        expect(c.text.length, lessThanOrEqualTo(100));
      }
    });

    test('stitchPcmSubchunks handles tiny chunks safely and trims trailing + leading silence', () {
      // Single chunk returned directly with zero modification.
      final single = Float32List.fromList([0.1, 0.2, 0.3]);
      expect(
        identical(
          KokoroEngineBridge.stitchPcmSubchunks(
            [single],
            naturalPauseFlags: const [true],
          ),
          single,
        ),
        isTrue,
      );

      // Tiny sub-chunks (0, 1, 2, 3, 50 samples) must never throw RangeError.
      for (final lens in const [
        [0, 1],
        [1, 1],
        [1, 2, 3],
        [2, 5, 1, 4],
        [50, 10, 50],
      ]) {
        final parts = lens.map((len) {
          final arr = Float32List(len);
          for (var i = 0; i < len; i++) {
            arr[i] = 0.25;
          }
          return arr;
        }).toList();
        final stitched = KokoroEngineBridge.stitchPcmSubchunks(
          parts,
          naturalPauseFlags: List.filled(parts.length, false),
          sampleRate: 24000,
        );
        for (final s in stitched) {
          expect(s.isFinite, isTrue);
        }
      }

      // Leading near-silence on non-first chunk capped to 25ms (600 samples at 24kHz)
      // AND trailing near-silence on non-final whitespace chunk capped to 60ms (1440 samples).
      Float32List makeChunk({
        required int leadingSilence,
        required int activeSamples,
        required int trailingSilence,
      }) {
        final out = Float32List(leadingSilence + activeSamples + trailingSilence);
        for (var i = 0; i < activeSamples; i++) {
          out[leadingSilence + i] =
              0.4 * math.cos(2 * math.pi * 440 * i / 24000);
        }
        return out;
      }

      final c1Ws = makeChunk(
        leadingSilence: 0,
        activeSamples: 1000,
        trailingSilence: 8000, // 333ms trailing silence -> should cap to 1440 (60ms)
      );
      final c2 = makeChunk(
        leadingSilence: 5000, // 208ms leading silence -> should cap to 600 (25ms)
        activeSamples: 1000,
        trailingSilence: 0,
      );
      final stitchedWs = KokoroEngineBridge.stitchPcmSubchunks(
        [c1Ws, c2],
        naturalPauseFlags: const [false, true],
        sampleRate: 24000,
      );
      // Expected: (1000 + 1440) + (600 + 1000) - 144 crossfade = 3896 samples
      expect(stitchedWs.length, equals(1000 + 1440 + 600 + 1000 - 144));

      // Clause punctuation chunk caps trailing silence to 120ms (2880 samples) + 25ms leading (600).
      final stitchedClause = KokoroEngineBridge.stitchPcmSubchunks(
        [c1Ws, c2],
        naturalPauseFlags: const [true, true],
        sampleRate: 24000,
      );
      expect(stitchedClause.length, equals(1000 + 2880 + 600 + 1000 - 144));
    });

    test('serial mutex prevents dispose racing runInference, disposes all OrtValues on error, and cancels queued speak', () async {
      final tempDir = Directory.systemTemp.createTempSync('kokoro_serial_test_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      final voicesDir = Directory('${tempDir.path}/voices')..createSync();
      // 16 style vectors of length 256
      File('${voicesDir.path}/af.bin').writeAsBytesSync(
        Float32List(16 * 256).buffer.asUint8List(),
      );

      const channel = MethodChannel('flutter_onnxruntime');
      var nextValId = 0;
      final liveValueIds = <String>{};
      final events = <String>[];
      Completer<void>? runGate;
      var failGetData = false;
      var failThirdCreate = false;
      var runCount = 0;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            switch (call.method) {
              case 'createSession':
                return <String, dynamic>{
                  'sessionId': 'serial-sess-1',
                  'inputNames': <String>['input_ids', 'style', 'speed'],
                  'outputNames': <String>['audio'],
                };
              case 'createOrtValue':
                final id = 'val_${nextValId++}';
                if (failThirdCreate && nextValId == 3) {
                  throw PlatformException(
                    code: 'CREATE_ERR',
                    message: 'simulated tensor alloc failure',
                  );
                }
                liveValueIds.add(id);
                final args = call.arguments as Map<Object?, Object?>;
                return <String, dynamic>{
                  'valueId': id,
                  'dataType': args['sourceType'],
                  'shape': args['shape'],
                };
              case 'runInference':
                runCount++;
                events.add('run_start_$runCount');
                final gate = runGate;
                if (gate != null) {
                  await gate.future;
                }
                events.add('run_end_$runCount');
                final outId = 'out_${nextValId++}';
                liveValueIds.add(outId);
                return <String, dynamic>{
                  'audio': <dynamic>[outId, 'float32', <int>[1, 4]],
                };
              case 'getOrtValueData':
                if (failGetData) {
                  throw PlatformException(
                    code: 'DATA_ERR',
                    message: 'simulated data extraction failure',
                  );
                }
                return <String, dynamic>{
                  'data': Float32List.fromList([0.1, 0.2, -0.1, -0.2]),
                  'shape': <int>[1, 4],
                };
              case 'releaseOrtValue':
                final args = call.arguments as Map<Object?, Object?>;
                liveValueIds.remove(args['valueId']);
                events.add('release_${args['valueId']}');
                return null;
              case 'closeSession':
                events.add('closeSession');
                return null;
              default:
                return null;
            }
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final session = await OnnxRuntime().createSession('/tmp/fake.onnx');
      final bridge = KokoroEngineBridge(enablePiperFallback: false)
        ..debugResolvedModelPath = '${tempDir.path}/model_quantized.onnx'
        ..debugSessionForTesting = session;

      // 1) Partial tensor allocation failure cleans up already-created input tensors
      //    and does NOT poison _serialOpQueue for subsequent calls.
      failThirdCreate = true;
      await expectLater(
        bridge.runTokenInferenceForTesting([0, 1, 2, 0], voiceStyle: 'Default'),
        throwsA(isA<PlatformException>()),
      );
      expect(liveValueIds, isEmpty);
      failThirdCreate = false;

      // 2) getOrtValueData failure still releases ALL input & output OrtValues
      //    and does NOT poison _serialOpQueue.
      failGetData = true;
      await expectLater(
        bridge.runTokenInferenceForTesting([0, 1, 2, 0], voiceStyle: 'Default'),
        throwsA(isA<PlatformException>()),
      );
      expect(liveValueIds, isEmpty);
      failGetData = false;

      // 3) Queued call cancelled via stop() exits immediately without running chunk 1,
      //    and dispose() waits until in-flight runInference completes before closeSession.
      events.clear();
      runCount = 0;
      runGate = Completer<void>();

      final firstRun = bridge.runTokenInferenceForTesting(
        [0, 1, 2, 0],
        voiceStyle: 'Default',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(events, contains('run_start_1'));

      // Enqueue a second run behind firstRun, then immediately stop() so it must cancel on entry.
      final queuedRun = bridge.runTokenInferenceForTesting(
        [0, 3, 4, 0],
        voiceStyle: 'Default',
      );
      await bridge.stop();
      final disposeFuture = bridge.dispose();

      await Future<void>.delayed(const Duration(milliseconds: 20));
      // closeSession MUST NOT have fired while run_start_1 is still in flight.
      expect(events, isNot(contains('closeSession')));

      runGate.complete();
      runGate = null;
      await Future.wait([firstRun, queuedRun, disposeFuture]);

      expect(runCount, equals(1)); // queuedRun never executed!
      expect(liveValueIds, isEmpty);
      final runEndIdx = events.indexOf('run_end_1');
      final closeIdx = events.indexOf('closeSession');
      expect(runEndIdx, greaterThanOrEqualTo(0));
      expect(closeIdx, greaterThan(runEndIdx));
    });
  });
}
