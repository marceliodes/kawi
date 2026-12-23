import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
// ignore: implementation_imports
import 'package:flutter_kokoro_tts/src/phonemizer.dart';
// ignore: implementation_imports
import 'package:flutter_kokoro_tts/src/text_cleaner.dart';
// ignore: implementation_imports
import 'package:flutter_kokoro_tts/src/text_preprocessor.dart';
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:piper_tts/piper_tts.dart';

import '../../../core/utils/app_data_directory.dart';
import '../../../core/utils/logger.dart';
import '../../../core/utils/wav_encoder.dart';
import '../models/tts_models.dart';
import 'kokoro_model_storage.dart';
import 'onnx_thread_profiler.dart';
import 'tts_text_normalizer.dart';

/// Trailing zero-PCM silence appended to every synthesized sentence WAV so
/// Windows Media Foundation / WASAPI drains pure silence at EOF instead of
/// stalling or looping the final speech buffer.
const int kTtsTrailingSilenceMs = 150;

typedef UtteranceDoneCallback = void Function();
typedef AudioBytesCallback = void Function(
  Uint8List wavBytes,
  int durationMs,
);

/// Abstract engine bridge running strictly in the background TTS isolate context.
///
/// Synthesizes audio samples off the main UI thread and passes encoded WAV bytes
/// back to the worker for dispatch to the main UI thread.
/// DOES NOT initialize or invoke AudioPlayer or GStreamer.
abstract class TtsEngineBridge {
  bool get isInitialized;
  bool get isSpeaking;
  bool get isPaused;

  /// Initializes the engine with the provided voice model and optional isolate token.
  Future<void> initialize({
    required TtsVoiceModel voice,
    RootIsolateToken? rootIsolateToken,
  });

  /// Synthesizes speech for [text], calling [onAudioBytes] when encoded WAV data
  /// is ready for main thread playback, and [onDone] if there is no audio to await.
  Future<void> speak(
    String text, {
    double rate = 1.0,
    double pitch = 1.0,
    bool Function()? isCancelled,
    required UtteranceDoneCallback onDone,
    AudioBytesCallback? onAudioBytes,
  });

  /// Pauses current word boundaries / generation.
  Future<void> pause();

  /// Stops current speech generation and cancels word boundary timers.
  Future<void> stop();

  /// Disposes of any resources, file handles, or ONNX sessions.
  Future<void> dispose();
}

/// Factory function to create an engine bridge matching the given engine type.
TtsEngineBridge createEngineBridge(TtsEngineType engineType) {
  switch (engineType) {
    case TtsEngineType.kokoro:
      return KokoroEngineBridge();
    case TtsEngineType.piper:
      return PiperEngineBridge();
    case TtsEngineType.mock:
      return MockTtsEngineBridge();
  }
}

/// Kokoro 82M TTS Engine implementation.
///
/// Wraps `flutter_onnxruntime` directly (reusing [KokoroModelManager],
/// [Phonemizer], [TextCleaner], and [TextPreprocessor] from `flutter_kokoro_tts`)
/// so [OrtSessionOptions] can dynamically size intra-op / inter-op threads
/// based on [Platform.numberOfProcessors].
class KokoroEngineBridge implements TtsEngineBridge {
  KokoroEngineBridge({
    this.intraOpThreadsOverride,
    this.interOpThreadsOverride,
    this.providersOverride,
    this.providerOptionsOverride,
    this.sessionConfigEntriesOverride,
    this.enableMemPatternOverride,
    this.enablePiperFallback = true,
    this.onRawSamples,
  });

  static const int _maxTokens = 500;
  static const int _sampleRate = 24000;
  static const int _styleDim = 256;
  static const double _speedPrior = 0.8;

  final int? intraOpThreadsOverride;
  final int? interOpThreadsOverride;
  final List<OrtProvider>? providersOverride;
  final Map<String, Map<String, String>>? providerOptionsOverride;
  final Map<String, String>? sessionConfigEntriesOverride;
  final bool? enableMemPatternOverride;
  final bool enablePiperFallback;
  final void Function(Float32List samples)? onRawSamples;

  static const Map<String, String> _voiceFileMap = {
    'Default': 'af.bin',
    'Bella': 'af_bella.bin',
    'Nicole': 'af_nicole.bin',
    'Sarah': 'af_sarah.bin',
    'Adam': 'am_adam.bin',
    'Michael': 'am_michael.bin',
  };

  final KokoroModelStorage _modelManager = KokoroModelStorage();
  final Phonemizer _phonemizer = Phonemizer();
  final TextCleaner _textCleaner = TextCleaner();
  final TextPreprocessor _textPreprocessor = TextPreprocessor();
  final Map<String, Float32List> _voiceCache = {};

  OrtSession? _session;
  bool _initialized = false;
  bool _isSpeaking = false;
  bool _isPaused = false;
  String _voiceStyle = 'Default';
  String? _modelPath;
  String? _resolvedModelPath;
  RootIsolateToken? _rootIsolateToken;
  PiperEngineBridge? _fallbackPiperBridge;

  /// Global flag tracking whether the Kokoro ONNX model opset is supported
  /// by the native onnxruntime library linked on this platform.
  static bool isKokoroSupported = true;
  static bool get isAvailable => isKokoroSupported;
  static set isAvailable(bool value) => isKokoroSupported = value;
  static void resetAvailability() => isKokoroSupported = true;

  @override
  bool get isInitialized => _fallbackPiperBridge?.isInitialized ?? _initialized;

  @override
  bool get isSpeaking => _fallbackPiperBridge?.isSpeaking ?? _isSpeaking;

  @override
  bool get isPaused => _fallbackPiperBridge?.isPaused ?? _isPaused;

  Future<void> _initializePiperFallback(
    TtsVoiceModel voice,
    RootIsolateToken? rootIsolateToken, {
    Object? kokoroError,
  }) async {
    _fallbackPiperBridge = PiperEngineBridge();
    try {
      await _fallbackPiperBridge!.initialize(
        voice: voice,
        rootIsolateToken: rootIsolateToken,
      );
      _initialized = _fallbackPiperBridge!.isInitialized;
      AppLogger.d(
        '>>> [KOKORO BRIDGE] Successfully initialized Piper fallback engine bridge <<<',
      );
    } catch (piperErr, st) {
      AppLogger.e(
        '[KokoroEngineBridge] Piper fallback initialization failed: $piperErr',
        piperErr,
        st,
      );
      _initialized = false;
      if (kokoroError != null) {
        throw kokoroError;
      }
      rethrow;
    }
  }

  Future<String?> _resolveKokoroModelPath() async {
    if (_resolvedModelPath != null && File(_resolvedModelPath!).existsSync()) {
      return _resolvedModelPath;
    }
    if (_modelPath != null && _modelPath!.isNotEmpty) {
      final f = File(_modelPath!);
      if (f.existsSync() && f.lengthSync() > 10 * 1024 * 1024) {
        _resolvedModelPath = _modelPath;
        return _resolvedModelPath;
      }
    }
    try {
      final appDir = await getKawiDataDirectory();
      final defaultFile = File(
        p.join(
          appDir.path,
          'kokoro',
          'Kokoro-82M-ONNX',
          'model_quantized.onnx',
        ),
      );
      if (defaultFile.existsSync() &&
          defaultFile.lengthSync() > 10 * 1024 * 1024) {
        _resolvedModelPath = defaultFile.path;
        return _resolvedModelPath;
      }
    } catch (_) {}
    return null;
  }

  String _resolveEspeakDataPath() {
    final baseDir = _modelManager.kokoroBaseDir;
    if (baseDir.isNotEmpty) {
      final phontab = File(p.join(baseDir, 'espeak-ng-data', 'phontab'));
      if (phontab.existsSync()) {
        return baseDir;
      }
    }
    if (Platform.isWindows) {
      final exeDir = p.dirname(Platform.resolvedExecutable);
      final exePhontab = File(p.join(exeDir, 'espeak-ng-data', 'phontab'));
      if (exePhontab.existsSync()) {
        return exeDir;
      }
    }
    return baseDir;
  }

  @visibleForTesting
  OrtSessionOptions buildSessionOptionsForTesting({
    OnnxThreadConfig? threadConfig,
    bool? isAndroid,
  }) {
    final effectiveIsAndroid = isAndroid ?? (!kIsWeb && Platform.isAndroid);
    final config =
        threadConfig ?? computeOnnxThreadConfig(isAndroid: effectiveIsAndroid);
    final intraOpThreads =
        intraOpThreadsOverride ?? config.intraOpNumThreads;
    final interOpThreads =
        interOpThreadsOverride ?? config.interOpNumThreads;
    final effectiveEnableMemPattern =
        enableMemPatternOverride ?? (effectiveIsAndroid ? false : null);
    return OrtSessionOptions(
      intraOpNumThreads: intraOpThreads,
      interOpNumThreads: interOpThreads,
      providers: providersOverride,
      providerOptions: providerOptionsOverride,
      sessionConfigEntries: sessionConfigEntriesOverride,
      useArena: false,
      enableMemPattern: effectiveEnableMemPattern,
    );
  }

  Future<void> _ensureOrtSession() async {
    if (_session != null) return;

    final hasExplicitModel =
        _resolvedModelPath != null && File(_resolvedModelPath!).existsSync();
    if (!hasExplicitModel) {
      await _modelManager.download();
    }
    await _modelManager.ensureEspeakData();
    final espeakDataPath = _resolveEspeakDataPath();
    AppLogger.d(
      '>>> [KOKORO BRIDGE] Initializing Phonemizer (dataPath: $espeakDataPath) <<<',
    );
    _phonemizer.initialize(dataPath: espeakDataPath);

    final options = buildSessionOptionsForTesting();

    final modelPath = _resolvedModelPath ?? _modelManager.modelPath;
    final ort = OnnxRuntime();
    AppLogger.d(
      '>>> [KOKORO BRIDGE] Creating OrtSession (intraOp: ${options.intraOpNumThreads}, interOp: ${options.interOpNumThreads}, providers: $providersOverride, providerOptions: $providerOptionsOverride, sessionConfigEntries: $sessionConfigEntriesOverride, enableMemPattern: ${options.enableMemPattern}, model: $modelPath) <<<',
    );
    _session = await ort.createSession(modelPath, options: options);
  }

  @override
  Future<void> initialize({
    required TtsVoiceModel voice,
    RootIsolateToken? rootIsolateToken,
  }) async {
    _voiceStyle = voice.voiceStyle ?? 'Default';
    _modelPath = voice.localPath;
    _rootIsolateToken = rootIsolateToken;

    if (rootIsolateToken != null) {
      try {
        BackgroundIsolateBinaryMessenger.ensureInitialized(rootIsolateToken);
      } catch (_) {
        // May already be initialized in this isolate
      }
    }

    _resolvedModelPath = await _resolveKokoroModelPath();

    if (!isKokoroSupported && enablePiperFallback) {
      debugPrint(
        '[KokoroEngineBridge] Kokoro marked unsupported on this runtime. Falling back to Piper.',
      );
      await _initializePiperFallback(voice, rootIsolateToken);
      return;
    }

    try {
      await _ensureOrtSession();
      _initialized = true;
      AppLogger.d(
        '>>> [KOKORO BRIDGE] Persistent ONNX session initialized successfully <<<',
      );
    } catch (e, st) {
      if (!enablePiperFallback) {
        AppLogger.e(
          '[KokoroEngineBridge] Initialization failed ($e) with Piper fallback disabled.',
          e,
          st,
        );
        _initialized = false;
        await _disposeSession();
        rethrow;
      }
      AppLogger.e(
        '[KokoroEngineBridge] Initialization failed ($e). Falling back to Piper.',
        e,
        st,
      );
      isKokoroSupported = false;
      await _disposeSession();
      await _initializePiperFallback(voice, rootIsolateToken, kokoroError: e);
    }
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
    if (_fallbackPiperBridge != null) {
      return _fallbackPiperBridge!.speak(
        text,
        rate: rate,
        pitch: pitch,
        isCancelled: isCancelled,
        onDone: onDone,
        onAudioBytes: onAudioBytes,
      );
    }

    AppLogger.d(
      '>>> [KOKORO BRIDGE] speak() called with: "$text" (rate=$rate, modelPath=$_resolvedModelPath) <<<',
    );
    await stop();
    if (isCancelled?.call() == true) return;
    _isSpeaking = true;
    _isPaused = false;

    var cleaned = TtsTextNormalizer.filterPlaceholdersAndTags(text);
    cleaned = cleaned.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (cleaned.isEmpty || !TtsTextNormalizer.hasAlphanumeric(cleaned)) {
      onDone();
      return;
    }

    final normalizedText = TtsTextNormalizer.normalizeAllCaps(cleaned);

    Float32List pcm = Float32List(0);
    final resolvedPath = await _resolveKokoroModelPath();
    final modelReady = resolvedPath != null;

    if (modelReady) {
      try {
        pcm = await _synthesize(
          normalizedText,
          voiceStyle: _voiceStyle,
          speed: rate,
          isCancelled: isCancelled,
        );
        if (isCancelled?.call() == true || !_isSpeaking) return;

        final durationMs = (pcm.length / _sampleRate * 1000).round();
        AppLogger.d(
          '[TTS Worker] Kokoro finished inference: ${pcm.length} samples (${durationMs}ms) for sentence: "$text"',
        );
      } catch (e, st) {
        if (!enablePiperFallback) {
          AppLogger.w(
            '[KokoroEngineBridge] Synthesis failed ($e) with Piper fallback disabled.',
            e,
            st,
          );
          _isSpeaking = false;
          rethrow;
        }
        AppLogger.w(
          '[KokoroEngineBridge] Synthesis failed ($e). Falling back to Piper.',
          e,
          st,
        );
        isKokoroSupported = false;
        await _disposeSession();
        _fallbackPiperBridge = PiperEngineBridge();
        try {
          await _fallbackPiperBridge!.initialize(
            voice: const TtsVoiceModel(
              id: 'piper-fallback',
              name: 'Piper Fallback',
              engineType: TtsEngineType.piper,
            ),
            rootIsolateToken: _rootIsolateToken,
          );
          await _fallbackPiperBridge!.speak(
            text,
            rate: rate,
            pitch: pitch,
            isCancelled: isCancelled,
            onDone: onDone,
            onAudioBytes: onAudioBytes,
          );
          return;
        } catch (piperErr) {
          debugPrint(
            '[KokoroEngineBridge] Piper fallback synthesis failed: $piperErr',
          );
          _isSpeaking = false;
          rethrow;
        }
      }
    } else {
      debugPrint('[KokoroEngineBridge] Kokoro model file not ready.');
      _isSpeaking = false;
      throw StateError('Kokoro model file not found or incomplete.');
    }

    if (!_isSpeaking || isCancelled?.call() == true) return;

    if (pcm.isNotEmpty) {
      onRawSamples?.call(pcm);
      final wavBytes = encodeWav(
        samples: pcm,
        sampleRate: _sampleRate,
        trailingSilenceMs: kTtsTrailingSilenceMs,
      );
      final durationMs =
          (pcm.length / _sampleRate * 1000).round() + kTtsTrailingSilenceMs;
      onAudioBytes?.call(wavBytes, durationMs);
    } else {
      _isSpeaking = false;
      debugPrint(
        '[KokoroEngineBridge] No audio synthesized for sentence. Playback stopped.',
      );
      throw StateError('Kokoro synthesis produced no audio.');
    }
  }

  @visibleForTesting
  int get cachedVoiceEmbeddingCount => _voiceCache.length;

  @visibleForTesting
  set debugResolvedModelPath(String? path) => _resolvedModelPath = path;

  @visibleForTesting
  Future<Float32List> loadVoiceEmbeddingForTesting(String voice) =>
      _getVoiceEmbedding(voice);

  Future<Float32List> _getVoiceEmbedding(String voice) async {
    final cached = _voiceCache[voice];
    if (cached != null) return cached;

    final fileName = _voiceFileMap[voice] ?? _voiceFileMap['Default']!;
    final modelDir = _resolvedModelPath != null
        ? p.dirname(_resolvedModelPath!)
        : _modelManager.modelDir;
    final path = p.join(modelDir, 'voices', fileName);
    final bytes = await File(path).readAsBytes();
    final embedding = bytes.buffer.asFloat32List(
      bytes.offsetInBytes,
      bytes.lengthInBytes ~/ Float32List.bytesPerElement,
    );
    _voiceCache
      ..clear()
      ..[voice] = embedding;
    return embedding;
  }

  /// Synthesizes raw speech samples off the UI thread reusing the persistent ONNX session.
  Future<Float32List> _synthesize(
    String text, {
    required String voiceStyle,
    required double speed,
    bool Function()? isCancelled,
  }) async {
    await _ensureOrtSession();
    if (isCancelled?.call() == true) return Float32List(0);

    final chunks = _splitIntoModelChunks(text);
    final parts = <Float32List>[];

    for (final chunk in chunks) {
      if (isCancelled?.call() == true || !_isSpeaking) {
        return Float32List(0);
      }
      final audio = await _synthesizeChunk(
        chunk,
        voiceStyle: voiceStyle,
        speed: speed,
        isCancelled: isCancelled,
      );
      if (audio.isNotEmpty) parts.add(audio);
    }

    if (parts.isEmpty) return Float32List(0);
    if (parts.length == 1) return parts.first;

    final total = parts.fold<int>(0, (sum, part) => sum + part.length);
    final result = Float32List(total);
    var offset = 0;
    for (final part in parts) {
      result.setRange(offset, offset + part.length, part);
      offset += part.length;
    }
    return result;
  }

  static const Set<String> _abbrevBeforeDot = {
    'mr',
    'mrs',
    'ms',
    'dr',
    'prof',
    'sr',
    'jr',
    'st',
    'vs',
    'etc',
    'e.g',
    'i.e',
  };

  /// Phonemizes [text] clause-by-clause while preserving punctuation tokens
  /// (`; : , . ! ? ¡ ¿ — …`) attached directly to the preceding IPA word.
  ///
  /// `espeak_TextToPhonemes` drops clause punctuation internally; re-attaching
  /// it ensures Kokoro receives accurate prosodic pause cues (e.g. `self,`).
  @visibleForTesting
  static String phonemizePreservingPunctuation(
    String text,
    String Function(String segment) phonemizeSegment,
  ) {
    if (text.trim().isEmpty) return '';
    final puncRegex = RegExp(r'([;:,.\!\?¡¿—…]+)');
    final out = <String>[];
    var cursor = 0;

    for (final m in puncRegex.allMatches(text)) {
      final punc = m.group(1)!;
      if (punc == '.') {
        final before = text.substring(0, m.start);
        final wordMatch = RegExp(r'([a-zA-Z.]+)$').firstMatch(before);
        if (wordMatch != null &&
            _abbrevBeforeDot.contains(wordMatch.group(1)!.toLowerCase())) {
          continue;
        }
        if (m.start > 0 &&
            m.end < text.length &&
            RegExp(r'\d').hasMatch(text[m.start - 1]) &&
            RegExp(r'\d').hasMatch(text[m.end])) {
          continue;
        }
      }

      final seg = text.substring(cursor, m.start).trim();
      if (seg.isNotEmpty) {
        final ipa = phonemizeSegment(seg).trim();
        if (ipa.isNotEmpty) {
          out.add('$ipa$punc');
        } else {
          out.add(punc);
        }
      } else if (out.isNotEmpty) {
        out[out.length - 1] = '${out.last}$punc';
      }
      cursor = m.end;
    }

    final tail = text.substring(cursor).trim();
    if (tail.isNotEmpty) {
      final ipa = phonemizeSegment(tail).trim();
      if (ipa.isNotEmpty) {
        out.add(ipa);
      }
    }

    return out.join(' ').trim();
  }

  Future<Float32List> _synthesizeChunk(
    String chunk, {
    required String voiceStyle,
    required double speed,
    bool Function()? isCancelled,
  }) async {
    final normalizedQuotes = chunk
        .replaceAll('’', "'")
        .replaceAll('‘', "'")
        .replaceAll('“', '"')
        .replaceAll('”', '"');
    final cleanText = _textPreprocessor.process(normalizedQuotes);
    final cleanWithPunc = _addTrailingPunctuation(cleanText.trim());
    final phonemes = phonemizePreservingPunctuation(
      cleanWithPunc,
      _phonemizer.phonemize,
    );
    final encodedTokens = _textCleaner.encodeAndWrap(phonemes);

    if (encodedTokens.length > _maxTokens) {
      final charMid = (chunk.length ~/ 2).clamp(0, chunk.length);
      var splitAt = chunk.indexOf(RegExp(r'[.!?,;:\s]'), charMid);
      if (splitAt < 0 || splitAt >= chunk.length - 1) {
        splitAt = charMid;
      } else if (chunk[splitAt].trim().isNotEmpty) {
        // Keep punctuation attached to firstHalf
        splitAt += 1;
      }
      final firstHalf = chunk.substring(0, splitAt).trim();
      final secondHalf = chunk.substring(splitAt).trim();
      final parts = <Float32List>[];
      if (firstHalf.isNotEmpty) {
        parts.add(
          await _synthesizeChunk(
            firstHalf,
            voiceStyle: voiceStyle,
            speed: speed,
            isCancelled: isCancelled,
          ),
        );
      }
      if (secondHalf.isNotEmpty && isCancelled?.call() != true) {
        parts.add(
          await _synthesizeChunk(
            secondHalf,
            voiceStyle: voiceStyle,
            speed: speed,
            isCancelled: isCancelled,
          ),
        );
      }
      if (parts.isEmpty) return Float32List(0);
      if (parts.length == 1) return parts.first;
      final total = parts.fold<int>(0, (sum, part) => sum + part.length);
      final result = Float32List(total);
      var offset = 0;
      for (final part in parts) {
        result.setRange(offset, offset + part.length, part);
        offset += part.length;
      }
      return result;
    }

    final styleAll = await _getVoiceEmbedding(voiceStyle);
    final numVectors = styleAll.length ~/ _styleDim;
    if (numVectors == 0) {
      throw Exception('Voice file for "$voiceStyle" has no style vectors.');
    }
    final tokenLen = encodedTokens.length.clamp(0, numVectors - 1);
    final style = Float32List.sublistView(
      styleAll,
      tokenLen * _styleDim,
      (tokenLen + 1) * _styleDim,
    );

    final effectiveSpeed = speed * _speedPrior;
    final inputIds = await OrtValue.fromList(
      Int64List.fromList(encodedTokens),
      [1, encodedTokens.length],
    );
    final styleTensor = await OrtValue.fromList(style, [1, _styleDim]);
    final speedTensor = await OrtValue.fromList([effectiveSpeed], [1]);

    Map<String, OrtValue> outputs = const {};
    try {
      outputs = await _session!.run({
        'input_ids': inputIds,
        'style': styleTensor,
        'speed': speedTensor,
      });
    } finally {
      await inputIds.dispose();
      await styleTensor.dispose();
      await speedTensor.dispose();
    }

    if (isCancelled?.call() == true || !_isSpeaking) {
      for (final v in outputs.values) {
        await v.dispose();
      }
      return Float32List(0);
    }

    OrtValue? audioOut;
    var audioLen = 0;
    for (final entry in outputs.entries) {
      final len = entry.value.shape.fold<int>(1, (a, b) => a * b);
      if (len > audioLen) {
        audioOut = entry.value;
        audioLen = len;
      }
    }

    if (audioOut == null) {
      for (final v in outputs.values) {
        await v.dispose();
      }
      return Float32List(0);
    }

    final rawList = await audioOut.asFlattenedList();
    for (final v in outputs.values) {
      await v.dispose();
    }

    Float32List audio;
    if (rawList is Float32List) {
      audio = rawList;
    } else if (rawList is List<double>) {
      audio = Float32List.fromList(rawList);
    } else {
      audio = Float32List(rawList.length);
      for (var i = 0; i < rawList.length; i++) {
        audio[i] = (rawList[i] as num).toDouble();
      }
    }

    if (audio.length > 5000) {
      audio = Float32List.sublistView(audio, 0, audio.length - 5000);
    }
    return audio;
  }

  List<String> _splitIntoModelChunks(String text, {int maxLen = 200}) {
    final sentences = text.split(RegExp(r'(?<=[.!?])\s+'));
    final chunks = <String>[];
    final buf = StringBuffer();
    for (final s in sentences) {
      final trimmed = s.trim();
      if (trimmed.isEmpty) continue;
      if (buf.length + trimmed.length + 1 > maxLen && buf.isNotEmpty) {
        chunks.add(_addTrailingPunctuation(buf.toString().trim()));
        buf.clear();
      }
      if (buf.isNotEmpty) buf.write(' ');
      buf.write(trimmed);
    }
    if (buf.isNotEmpty) {
      chunks.add(_addTrailingPunctuation(buf.toString().trim()));
    }
    return chunks.isEmpty ? [_addTrailingPunctuation(text.trim())] : chunks;
  }

  static String _addTrailingPunctuation(String t) {
    final trimmed = t.trim();
    if (trimmed.isEmpty) return trimmed;
    return '.!?,;:'.contains(trimmed[trimmed.length - 1])
        ? trimmed
        : '$trimmed,';
  }

  Future<void> _disposeSession() async {
    if (_session != null) {
      try {
        await _session!.close();
      } catch (_) {}
      _session = null;
    }
    try {
      _phonemizer.dispose();
    } catch (_) {}
    _voiceCache.clear();
  }

  @override
  Future<void> pause() async {
    _isPaused = true;
    await _fallbackPiperBridge?.pause();
  }

  @override
  Future<void> stop() async {
    _isSpeaking = false;
    _isPaused = false;
    await _fallbackPiperBridge?.stop();
  }

  @override
  Future<void> dispose() async {
    await stop();
    await _fallbackPiperBridge?.dispose();
    _fallbackPiperBridge = null;
    await _disposeSession();
    _resolvedModelPath = null;
    _initialized = false;
  }
}

/// Piper VITS TTS Engine implementation.
/// Selects and orders Linux `libonnxruntime.so*` candidates for pre-loading.
///
/// Excludes provider helper libraries (`libonnxruntime_providers_*`) and
/// prioritizes SONAME/linker names (`libonnxruntime.so.1`, `libonnxruntime.so`)
/// ahead of explicit versioned files (e.g. `libonnxruntime.so.1.32.0`).
@visibleForTesting
List<String> selectLinuxOrtPreloadCandidates(Iterable<String> fileNames) {
  final candidates = <String>{};
  for (final name in fileNames) {
    if (name.startsWith('libonnxruntime_providers_')) continue;
    if (name == 'libonnxruntime.so' || name.startsWith('libonnxruntime.so.')) {
      candidates.add(name);
    }
  }
  final ordered = <String>[];
  for (final preferred in const ['libonnxruntime.so.1', 'libonnxruntime.so']) {
    if (candidates.remove(preferred)) {
      ordered.add(preferred);
    }
  }
  final remaining = candidates.toList()..sort((a, b) => b.compareTo(a));
  ordered.addAll(remaining);
  return ordered;
}

class PiperEngineBridge implements TtsEngineBridge {
  PiperEngineBridge({
    this.intraOpThreadsOverride,
    this.interOpThreadsOverride,
    this.graphOptimizationLevelOverride,
  });

  /// Optional override for Piper ONNX Runtime intra-op thread count (`0` = ORT default).
  final int? intraOpThreadsOverride;

  /// Optional override for Piper ONNX Runtime inter-op thread count (`0` = ORT default).
  final int? interOpThreadsOverride;

  /// Optional override for Piper ONNX Runtime graph optimization level.
  final PiperGraphOptimizationLevel? graphOptimizationLevelOverride;

  bool _initialized = false;
  bool _isSpeaking = false;
  bool _isPaused = false;
  String? _activeVoiceId;
  String? _modelPath;
  String? _resolvedModelPath;

  /// Resolves the effective [PiperSessionOptions] passed to [Piper.initModel].
  ///
  /// Defaults to [computeOnnxThreadConfig] for intra/inter-op threads and
  /// [PiperGraphOptimizationLevel.extended] (`ORT_ENABLE_EXTENDED`). Explicit
  /// `0` overrides are preserved so benchmark A/B runs can request ORT's
  /// built-in default thread counts (`0, 0`).
  @visibleForTesting
  PiperSessionOptions buildSessionOptionsForTesting({
    OnnxThreadConfig? threadConfig,
  }) {
    final config = threadConfig ?? computeOnnxThreadConfig();
    final intraOp = intraOpThreadsOverride ?? config.intraOpNumThreads;
    final interOp = interOpThreadsOverride ?? config.interOpNumThreads;
    if (intraOp < 0) {
      throw ArgumentError.value(
        intraOp,
        'intraOpThreadsOverride',
        'Must be >= 0',
      );
    }
    if (interOp < 0) {
      throw ArgumentError.value(
        interOp,
        'interOpThreadsOverride',
        'Must be >= 0',
      );
    }
    return PiperSessionOptions(
      intraOpNumThreads: intraOp,
      interOpNumThreads: interOp,
      graphOptimizationLevel:
          graphOptimizationLevelOverride ??
          PiperGraphOptimizationLevel.extended,
    );
  }

  @override
  bool get isInitialized => _initialized;

  @override
  bool get isSpeaking => _isSpeaking;

  @override
  bool get isPaused => _isPaused;

  Future<String?> _resolvePiperModelPath(String? voiceId) async {
    if (_resolvedModelPath != null && File(_resolvedModelPath!).existsSync()) {
      return _resolvedModelPath;
    }
    if (_modelPath != null &&
        _modelPath!.isNotEmpty &&
        File(_modelPath!).existsSync()) {
      _resolvedModelPath = _modelPath;
      return _resolvedModelPath;
    }
    try {
      final appDir = await getApplicationSupportDirectory();
      final piperDir = p.join(appDir.path, 'piper_models');
      if (voiceId != null) {
        final f = File(p.join(piperDir, '$voiceId.onnx'));
        if (f.existsSync()) {
          _resolvedModelPath = f.path;
          return _resolvedModelPath;
        }
      }
      final dir = Directory(piperDir);
      if (dir.existsSync()) {
        final onnxFiles = dir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.onnx'))
            .toList();
        if (onnxFiles.isNotEmpty) {
          _resolvedModelPath = onnxFiles.first.path;
          return _resolvedModelPath;
        }
      }
    } catch (_) {}
    return null;
  }

  static bool _nativeLibsLoaded = false;
  static bool _runtimePathsConfigured = false;

  Future<void> _configurePiperRuntimePaths() async {
    if (_runtimePathsConfigured) return;

    var hasEspeakData = false;
    final storage = KokoroModelStorage();
    await storage.ensureEspeakData();
    final base = storage.kokoroBaseDir;
    if (base.isNotEmpty) {
      final espeakDir = Directory(p.join(base, 'espeak-ng-data'));
      final phontabFile = File(p.join(espeakDir.path, 'phontab'));
      if (espeakDir.existsSync() && phontabFile.existsSync()) {
        Piper.setEspeakDataPath(espeakDir.path);
        hasEspeakData = true;
        AppLogger.d(
          '>>> [PIPER BRIDGE] Configured espeak-ng-data path: ${espeakDir.path} <<<',
        );
      }
    }

    if (!hasEspeakData && Platform.isAndroid) {
      throw StateError(
        'espeak-ng-data not found at ${p.join(base, 'espeak-ng-data')}. '
        'Asset extraction may have failed.',
      );
    }

    Directory tempDir;
    try {
      tempDir = await getTemporaryDirectory();
    } catch (_) {
      tempDir = Directory.systemTemp;
    }
    if (!tempDir.existsSync()) {
      tempDir.createSync(recursive: true);
    }
    Piper.setTempDir(tempDir.path);
    AppLogger.d(
      '>>> [PIPER BRIDGE] Configured Piper temp dir: ${tempDir.path} <<<',
    );

    _runtimePathsConfigured = true;
  }

  static void _ensureNativeLibrariesLoaded() {
    if (_nativeLibsLoaded) return;
    if (!Platform.isLinux && !Platform.isWindows && !Platform.isAndroid) return;

    try {
      final exeDir = p.dirname(Platform.resolvedExecutable);
      final searchDirs = [
        p.join(exeDir, 'lib'),
        p.join(exeDir, 'data', 'lib'),
        p.join(exeDir, '..', 'bundle', 'lib'),
        p.join(
          Directory.current.path,
          'build',
          'linux',
          'x64',
          'debug',
          'bundle',
          'lib',
        ),
      ];

      for (final dir in searchDirs) {
        if (!Directory(dir).existsSync()) continue;

        if (Platform.isLinux) {
          final dirEntries = Directory(dir).listSync(followLinks: false);
          final ortCandidates = selectLinuxOrtPreloadCandidates(
            dirEntries.map((e) => p.basename(e.path)),
          );
          for (final ortName in ortCandidates) {
            final onnx = File(p.join(dir, ortName));
            if (!onnx.existsSync()) continue;
            try {
              DynamicLibrary.open(onnx.path);
              AppLogger.d(
                '>>> [PIPER BRIDGE] Pre-loaded onnxruntime from: ${onnx.path} <<<',
              );
              break;
            } catch (e, st) {
              AppLogger.w(
                '>>> [PIPER BRIDGE] Note on loading ${onnx.path}: $e <<<',
                e,
                st,
              );
            }
          }

          final piper = File(p.join(dir, 'libpiper.so'));
          if (piper.existsSync()) {
            try {
              DynamicLibrary.open(piper.path);
              AppLogger.d(
                '>>> [PIPER BRIDGE] Pre-loaded piper from: ${piper.path} <<<',
              );
            } catch (e, st) {
              AppLogger.w(
                '>>> [PIPER BRIDGE] Note on loading ${piper.path}: $e <<<',
                e,
                st,
              );
            }
          }
        }
      }
      _nativeLibsLoaded = true;
    } catch (e, st) {
      AppLogger.e(
        '>>> [PIPER BRIDGE] Error during native library pre-loading: $e <<<',
        e,
        st,
      );
    }
  }

  @override
  Future<void> initialize({
    required TtsVoiceModel voice,
    RootIsolateToken? rootIsolateToken,
  }) async {
    if (rootIsolateToken != null) {
      try {
        BackgroundIsolateBinaryMessenger.ensureInitialized(rootIsolateToken);
      } catch (_) {
        // May already be initialized in this isolate
      }
    }
    _ensureNativeLibrariesLoaded();
    _activeVoiceId = voice.id;
    _modelPath = voice.localPath;
    _resolvedModelPath = await _resolvePiperModelPath(voice.id);
    try {
      if (_resolvedModelPath != null &&
          _resolvedModelPath!.isNotEmpty &&
          File(_resolvedModelPath!).existsSync()) {
        await _configurePiperRuntimePaths();
        final sessionOpts = buildSessionOptionsForTesting();
        Piper.modelPath = _resolvedModelPath!;
        Piper.initModel(
          _resolvedModelPath!,
          intraOpNumThreads: sessionOpts.intraOpNumThreads,
          interOpNumThreads: sessionOpts.interOpNumThreads,
          graphOptimizationLevel: sessionOpts.graphOptimizationLevel,
        );
        AppLogger.d(
          '>>> [PIPER BRIDGE] Persistent Piper session loaded in memory for: $_resolvedModelPath ($sessionOpts) <<<',
        );
      }
      AppLogger.d(
        '>>> [PIPER BRIDGE] initialize() for voice: ${voice.name} (id: ${voice.id}), resolvedPath: $_resolvedModelPath (exists: ${_resolvedModelPath != null && File(_resolvedModelPath!).existsSync()}) <<<',
      );
      _initialized = true;
    } catch (e, st) {
      AppLogger.e(
        '>>> [PIPER BRIDGE] Native initialization error: $e <<<',
        e,
        st,
      );
      rethrow;
    }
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
    _ensureNativeLibrariesLoaded();
    await stop();
    if (isCancelled?.call() == true) return;
    _isSpeaking = true;
    _isPaused = false;

    final modelPath =
        _resolvedModelPath ?? await _resolvePiperModelPath(_activeVoiceId);
    if (modelPath != null && _resolvedModelPath != modelPath) {
      _resolvedModelPath = modelPath;
      Piper.modelPath = modelPath;
    }
    AppLogger.d(
      '>>> [PIPER BRIDGE] speak() called with text: "$text", model: "$modelPath" <<<',
    );

    var cleaned = TtsTextNormalizer.filterPlaceholdersAndTags(text);
    cleaned = cleaned.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (cleaned.isEmpty || !TtsTextNormalizer.hasAlphanumeric(cleaned)) {
      onDone();
      return;
    }

    final normalizedText = TtsTextNormalizer.normalizeAllCaps(cleaned);

    if (modelPath != null && File(modelPath).existsSync()) {
      try {
        await _configurePiperRuntimePaths();
        Piper.modelPath = modelPath;
        AppLogger.d(
          '>>> [PIPER BRIDGE] Starting Piper speech generation with in-memory model session: $modelPath <<<',
        );
        final file = await Piper.generateSpeech(normalizedText);
        AppLogger.d(
          '>>> [PIPER BRIDGE] Piper generateSpeech returned file: ${file.path} (exists: ${file.existsSync()}) <<<',
        );
        try {
          if (file.existsSync() && _isSpeaking) {
            final rawBytes = await file.readAsBytes();
            if (rawBytes.length > 44) {
              final bytes = appendSilenceToWav(
                rawBytes,
                trailingSilenceMs: kTtsTrailingSilenceMs,
              );
              final durationMs = estimateWavDurationMs(bytes);
              AppLogger.d(
                '>>> [PIPER BRIDGE] Piper finished synthesis: ${bytes.length} bytes (${durationMs}ms) for sentence: "$text" <<<',
              );
              onAudioBytes?.call(bytes, durationMs);
              return;
            }
          }
          if (!_isSpeaking || isCancelled?.call() == true) {
            return;
          }
        } finally {
          try {
            if (file.existsSync()) {
              file.deleteSync();
            }
          } catch (_) {}
        }
      } catch (e, st) {
        _isSpeaking = false;
        AppLogger.e(
          '>>> [PIPER BRIDGE] ERROR in Piper synthesis: $e <<<',
          e,
          st,
        );
        rethrow;
      }
    } else {
      _isSpeaking = false;
      AppLogger.w(
        '>>> [PIPER BRIDGE] Piper model file not found at: $modelPath <<<',
      );
      throw StateError('Piper model file not found at: $modelPath');
    }

    // If no audio was generated, surface an error instead of hanging indefinitely.
    _isSpeaking = false;
    AppLogger.w('[PiperEngineBridge] Piper generation produced no audio.');
    throw StateError('Piper generation produced no audio.');
  }

  @override
  Future<void> pause() async {
    _isPaused = true;
  }

  @override
  Future<void> stop() async {
    _isSpeaking = false;
    _isPaused = false;
  }

  @override
  Future<void> dispose() async {
    await stop();
    Piper.clearModel();
    _resolvedModelPath = null;
    _initialized = false;
  }
}

/// Lightweight mock engine bridge for fast unit testing and zero-binary environments.
class MockTtsEngineBridge implements TtsEngineBridge {
  MockTtsEngineBridge({this.wordDurationMs = 20});

  final int wordDurationMs;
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
    await stop();
    if (isCancelled?.call() == true) return;
    _isSpeaking = true;
    _isPaused = false;

    var cleaned = TtsTextNormalizer.filterPlaceholdersAndTags(text);
    cleaned = cleaned.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (cleaned.isEmpty || !TtsTextNormalizer.hasAlphanumeric(cleaned)) {
      onDone();
      return;
    }

    final wordCount = RegExp(r'\S+').allMatches(cleaned).length;
    if (wordCount == 0) {
      onDone();
      return;
    }

    final durationMs = max(100, (wordCount * wordDurationMs / rate).round());

    const sampleRate = 22050;
    final sampleCount = (durationMs * sampleRate / 1000).round();
    final pcm = Float32List(sampleCount);
    for (var i = 0; i < sampleCount; i++) {
      pcm[i] = (sin(2 * pi * 440 * i / sampleRate) * 0.05).clamp(-1.0, 1.0);
    }
    final wavBytes = encodeWav(samples: pcm, sampleRate: sampleRate);

    if (onAudioBytes != null) {
      onAudioBytes(wavBytes, durationMs);
    } else {
      onDone();
    }
  }

  @override
  Future<void> pause() async {
    _isPaused = true;
  }

  @override
  Future<void> stop() async {
    _isSpeaking = false;
    _isPaused = false;
  }

  @override
  Future<void> dispose() async {
    await stop();
    _initialized = false;
  }
}
