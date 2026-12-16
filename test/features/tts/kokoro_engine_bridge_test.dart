import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/features/tts/models/tts_models.dart';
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
  });
}
