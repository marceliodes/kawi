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
import 'tts_acceleration_guard.dart';
import 'tts_audio_sanity.dart';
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
TtsEngineBridge createEngineBridge(
  TtsEngineType engineType, {
  TtsAccelerationGuard? accelerationGuard,
  TtsAccelerationMode accelerationMode = TtsAccelerationMode.auto,
}) {
  switch (engineType) {
    case TtsEngineType.kokoro:
      return KokoroEngineBridge(
        accelerationGuard: accelerationGuard,
        accelerationMode: accelerationMode,
      );
    case TtsEngineType.piper:
      return PiperEngineBridge(
        accelerationGuard: accelerationGuard,
        accelerationMode: accelerationMode,
      );
    case TtsEngineType.mock:
      return MockTtsEngineBridge();
  }
}

/// A clause-level sub-chunk emitted by [KokoroEngineBridge] when splitting
/// oversized sentences before ONNX inference.
@immutable
class KokoroClauseChunk {
  const KokoroClauseChunk({
    required this.text,
    required this.hasNaturalEndPause,
  });

  final String text;
  final bool hasNaturalEndPause;

  @override
  String toString() =>
      'KokoroClauseChunk(text: "$text", hasNaturalEndPause: $hasNaturalEndPause)';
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
    this.maxTokensPerChunkOverride,
    this.enablePiperFallback = true,
    this.onRawSamples,
    this.accelerationGuard,
    this.accelerationMode = TtsAccelerationMode.auto,
    this.enableHardwareGuard = true,
    this.graphOptimizationLevelOverride,
    this.executionModeOverride,
    this.sessionFactoryOverride,
    this.phonemizerOverride,
  });

  /// Safe per-inference phoneme token ceiling keeping Android single-utterance
  /// Peak RSS safely bounded below Kokoro's 510-token positional limit.
  static const int defaultMaxTokensPerChunk = 220;

  /// Hard upper bound accepted by the Kokoro ONNX model graph.
  static const int hardModelTokenLimit = 500;

  static const int _sampleRate = 24000;
  static const int _styleDim = 256;
  static const double _speedPrior = 0.8;

  final int? intraOpThreadsOverride;
  final int? interOpThreadsOverride;
  final List<OrtProvider>? providersOverride;
  final Map<String, Map<String, String>>? providerOptionsOverride;
  final Map<String, String>? sessionConfigEntriesOverride;
  final bool? enableMemPatternOverride;
  final int? maxTokensPerChunkOverride;
  final bool enablePiperFallback;
  final void Function(Float32List samples)? onRawSamples;
  final TtsAccelerationGuard? accelerationGuard;
  final TtsAccelerationMode accelerationMode;
  final bool enableHardwareGuard;
  final OrtGraphOptimizationLevel? graphOptimizationLevelOverride;
  final OrtExecutionMode? executionModeOverride;

  @visibleForTesting
  final Future<OrtSession> Function(String modelPath, OrtSessionOptions options)?
  sessionFactoryOverride;

  @visibleForTesting
  final String Function(String text)? phonemizerOverride;

  int get _effectiveMaxTokens =>
      (maxTokensPerChunkOverride ?? defaultMaxTokensPerChunk).clamp(
        16,
        hardModelTokenLimit,
      );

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
  TtsAccelerationGuard? _defaultGuard;

  TtsAccelerationGuard get _effectiveGuard =>
      accelerationGuard ?? (_defaultGuard ??= TtsAccelerationGuard());

  OrtSession? _session;
  bool _initialized = false;
  bool _isSpeaking = false;
  bool _isPaused = false;
  int _activeSpeakRunId = 0;
  int _lastChunkCount = 0;
  Future<void> _serialOpQueue = Future<void>.value();
  String _voiceStyle = 'Default';
  String? _modelPath;
  String? _resolvedModelPath;
  RootIsolateToken? _rootIsolateToken;
  PiperEngineBridge? _fallbackPiperBridge;
  ResolvedEngineEpPlan? _currentPlan;
  String _activeProvider = 'CPU';
  int _sessionInitMs = 0;
  int _intraOpThreads = 0;
  int _interOpThreads = 0;
  String? _fallbackReason;
  String? _kokoroToPiperFallbackReason;
  bool _verifiedNonCpuRun = true;

  /// Number of sub-chunks synthesized during the most recent `speak()` call.
  int get lastChunkCount => _lastChunkCount;

  /// Active ORT execution provider name (`CPU`, `XNNPACK`, `NNAPI`, etc.).
  String get activeProvider =>
      _fallbackPiperBridge?.activeProvider ?? _activeProvider;

  /// Last ORT session creation wall time in milliseconds.
  int get sessionInitMs =>
      _fallbackPiperBridge?.sessionInitMs ?? _sessionInitMs;

  /// Intra-op thread count configured for the active session.
  int get intraOpThreads =>
      _fallbackPiperBridge?.intraOpThreads ?? _intraOpThreads;

  /// Inter-op thread count configured for the active session.
  int get interOpThreads =>
      _fallbackPiperBridge?.interOpThreads ?? _interOpThreads;

  /// Reason an EP fallback occurred, or `null` when running the primary plan.
  String? get fallbackReason => _fallbackPiperBridge != null
      ? (_kokoroToPiperFallbackReason ?? _fallbackPiperBridge!.fallbackReason)
      : _fallbackReason;

  /// Whether Kokoro failed over to Piper for compatibility.
  bool get isUsingPiperFallback => _fallbackPiperBridge != null;

  /// Whether any EP is currently blacklisted for this ORT + OS combination.
  bool get hasBlacklistedEp => _effectiveGuard.hasAnyBlacklistedEntriesSync();

  /// Sorted `<engine>/<EP>` labels currently blacklisted for this runtime.
  List<String> get blacklistedEps =>
      _effectiveGuard.listBlacklistedEpLabelsSync();

  /// Executes [op] strictly sequentially with respect to other native session
  /// operations (`initialize`, `speak` inference, `dispose`). Chains the stored
  /// queue tail with `.catchError((_) {})` so a single failure never poisons
  /// subsequent operations, while surfacing the real result/error to callers.
  Future<T> _runSerialized<T>(Future<T> Function() op) {
    final completer = Completer<T>();
    final next = _serialOpQueue.then((_) async {
      try {
        final result = await op();
        if (!completer.isCompleted) {
          completer.complete(result);
        }
      } catch (e, st) {
        if (!completer.isCompleted) {
          completer.completeError(e, st);
        }
      }
    });
    _serialOpQueue = next.catchError((_) {});
    return completer.future;
  }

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
    _kokoroToPiperFallbackReason = kokoroError != null
        ? 'Kokoro CPU failed ($kokoroError); fell back to Piper'
        : 'Kokoro unavailable; fell back to Piper';
    _fallbackPiperBridge = PiperEngineBridge(
      accelerationGuard: _effectiveGuard,
      accelerationMode: accelerationMode,
      enableHardwareGuard: enableHardwareGuard,
    );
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
    List<OrtProvider>? resolvedProviders,
  }) {
    final effectiveIsAndroid = isAndroid ?? (!kIsWeb && Platform.isAndroid);
    final config =
        threadConfig ?? computeOnnxThreadConfig(isAndroid: effectiveIsAndroid);
    final effectiveProviders = resolvedProviders ?? providersOverride;
    final hasXnnpack =
        effectiveProviders?.contains(OrtProvider.XNNPACK) ?? false;
    final hasNnapi = effectiveProviders?.contains(OrtProvider.NNAPI) ?? false;

    final intraOpThreads =
        intraOpThreadsOverride ??
        ((effectiveIsAndroid && (hasXnnpack || hasNnapi))
            ? 1
            : config.intraOpNumThreads);
    final interOpThreads =
        interOpThreadsOverride ??
        ((effectiveIsAndroid && (hasXnnpack || hasNnapi))
            ? 1
            : config.interOpNumThreads);
    final effectiveEnableMemPattern =
        enableMemPatternOverride ?? (effectiveIsAndroid ? false : null);

    var effectiveProviderOptions = providerOptionsOverride;
    if (effectiveProviderOptions == null && (hasXnnpack || hasNnapi)) {
      effectiveProviderOptions = <String, Map<String, String>>{
        if (hasXnnpack)
          'XNNPACK': <String, String>{
            'intra_op_num_threads': '${config.intraOpNumThreads}',
          },
        if (hasNnapi)
          'NNAPI': const <String, String>{
            'use_fp16': '0',
            'cpu_disabled': '1',
          },
      };
    }

    var effectiveSessionConfig = sessionConfigEntriesOverride;
    if (effectiveSessionConfig == null && hasXnnpack && effectiveIsAndroid) {
      effectiveSessionConfig = const <String, String>{
        'session.intra_op.allow_spinning': '0',
      };
    }

    final effectiveExecutionMode =
        executionModeOverride ??
        ((hasXnnpack && effectiveIsAndroid)
            ? OrtExecutionMode.sequential
            : null);

    return OrtSessionOptions(
      intraOpNumThreads: intraOpThreads,
      interOpNumThreads: interOpThreads,
      providers: effectiveProviders,
      providerOptions: effectiveProviderOptions,
      sessionConfigEntries: effectiveSessionConfig,
      useArena: false,
      enableMemPattern: effectiveEnableMemPattern,
      graphOptimizationLevel: graphOptimizationLevelOverride,
      executionMode: effectiveExecutionMode,
    );
  }

  Future<OrtSession> _createSessionWithOptions(
    String modelPath,
    OrtSessionOptions options,
  ) {
    final customFactory = sessionFactoryOverride;
    if (customFactory != null) {
      return customFactory(modelPath, options);
    }
    return OnnxRuntime().createSession(modelPath, options: options);
  }

  Future<void> _ensureOrtSession({ResolvedEngineEpPlan? forcedPlan}) async {
    if (_session != null) return;

    if (sessionFactoryOverride == null) {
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
    }

    final plan =
        forcedPlan ??
        await _effectiveGuard.resolveKokoroPlan(
          mode: accelerationMode,
          explicitProviders: providersOverride,
          bypassBlacklist: !enableHardwareGuard,
        );

    final modelPath = _resolvedModelPath ?? _modelManager.modelPath;

    Future<void> openPlan(ResolvedEngineEpPlan targetPlan) async {
      final resolvedProviders = targetPlan.isNonCpu
          ? targetPlan.ortProviders
          : (providersOverride != null ? const [OrtProvider.CPU] : null);
      final options = buildSessionOptionsForTesting(
        resolvedProviders: resolvedProviders,
      );
      _intraOpThreads = options.intraOpNumThreads ?? 0;
      _interOpThreads = options.interOpNumThreads ?? 0;

      AppLogger.d(
        '>>> [KOKORO BRIDGE] Creating OrtSession (ep: ${targetPlan.providerName}, intraOp: ${options.intraOpNumThreads}, interOp: ${options.interOpNumThreads}, providers: ${options.providers}, providerOptions: ${options.providerOptions}, sessionConfigEntries: ${options.sessionConfigEntries}, enableMemPattern: ${options.enableMemPattern}, model: $modelPath) <<<',
      );

      final initWatch = Stopwatch()..start();
      final useSentinel = enableHardwareGuard && targetPlan.isNonCpu;
      if (useSentinel) {
        _effectiveGuard.writeInflightSentinelSync(
          engine: TtsEngineType.kokoro,
          epName: targetPlan.providerName,
          stage: 'session_init',
        );
      }
      try {
        _session = await _createSessionWithOptions(modelPath, options);
      } finally {
        if (useSentinel) {
          _effectiveGuard.clearInflightSentinelSync();
        }
      }
      initWatch.stop();

      _currentPlan = targetPlan;
      _activeProvider = targetPlan.providerName;
      _sessionInitMs = initWatch.elapsedMilliseconds;
      _fallbackReason = targetPlan.fallbackReason;
      _verifiedNonCpuRun = !targetPlan.isNonCpu;
    }

    try {
      await openPlan(plan);
    } catch (e, st) {
      if (!plan.isNonCpu) {
        rethrow;
      }
      AppLogger.w(
        '[KokoroEngineBridge] Session init failed on ${plan.providerName} ($e); falling back to Kokoro CPU.',
        e,
        st,
      );
      if (_session != null) {
        try {
          await _session!.close();
        } catch (_) {}
        _session = null;
      }
      if (enableHardwareGuard) {
        _effectiveGuard.recordFailureSync(
          engine: TtsEngineType.kokoro,
          epName: plan.providerName,
          stage: 'session_init',
          reason: '$e',
        );
      }
      final cpuPlan = ResolvedEngineEpPlan(
        requestedMode: accelerationMode,
        providerName: 'CPU',
        ortProviders: const [OrtProvider.CPU],
        piperProvider: PiperExecutionProvider.cpu,
        fallbackReason: '${plan.providerName} init failed ($e); fell back to CPU',
        hasBlacklistedEp: _effectiveGuard.hasAnyBlacklistedEntriesSync(),
      );
      await openPlan(cpuPlan);
    }
  }

  Future<Float32List> _fallbackKokoroToCpuAndResynthesize({
    required String normalizedText,
    required String voiceStyle,
    required double rate,
    required int runId,
    required String failedEp,
    required String stage,
    required String reason,
    bool Function()? isCancelled,
  }) async {
    if (_activeSpeakRunId != runId ||
        !_isSpeaking ||
        isCancelled?.call() == true) {
      return Float32List(0);
    }

    AppLogger.w(
      '[KokoroEngineBridge] $failedEp failed during $stage ($reason); blacklisting EP and retrying on Kokoro CPU.',
    );

    if (enableHardwareGuard) {
      _effectiveGuard.recordFailureSync(
        engine: TtsEngineType.kokoro,
        epName: failedEp,
        stage: stage,
        reason: reason,
      );
    }

    await _disposeSession();
    final cpuPlan = ResolvedEngineEpPlan(
      requestedMode: accelerationMode,
      providerName: 'CPU',
      ortProviders: const [OrtProvider.CPU],
      piperProvider: PiperExecutionProvider.cpu,
      fallbackReason: '$failedEp $stage failed ($reason); fell back to CPU',
      hasBlacklistedEp: _effectiveGuard.hasAnyBlacklistedEntriesSync(),
    );
    await _ensureOrtSession(forcedPlan: cpuPlan);

    return _synthesize(
      normalizedText,
      voiceStyle: voiceStyle,
      speed: rate,
      runId: runId,
      isCancelled: isCancelled,
    );
  }

  Future<void> _fallbackToPiperFromSpeak({
    required String text,
    required double rate,
    required double pitch,
    required Object error,
    required StackTrace stackTrace,
    required UtteranceDoneCallback onDone,
    bool Function()? isCancelled,
    AudioBytesCallback? onAudioBytes,
    bool allowPiperFallback = true,
  }) async {
    if (!enablePiperFallback || !allowPiperFallback) {
      AppLogger.w(
        '[KokoroEngineBridge] Synthesis failed ($error) with Piper fallback disabled.',
        error,
        stackTrace,
      );
      _isSpeaking = false;
      Error.throwWithStackTrace(error, stackTrace);
    }
    AppLogger.w(
      '[KokoroEngineBridge] Kokoro CPU synthesis failed ($error). Falling back to Piper.',
      error,
      stackTrace,
    );
    isKokoroSupported = false;
    _kokoroToPiperFallbackReason =
        'Kokoro CPU failed ($error); fell back to Piper';
    await _disposeSession();
    _fallbackPiperBridge = PiperEngineBridge(
      accelerationGuard: _effectiveGuard,
      accelerationMode: accelerationMode,
      enableHardwareGuard: enableHardwareGuard,
    );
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
    } catch (piperErr) {
      debugPrint(
        '[KokoroEngineBridge] Piper fallback synthesis failed: $piperErr',
      );
      _isSpeaking = false;
      rethrow;
    }
  }

  @override
  Future<void> initialize({
    required TtsVoiceModel voice,
    RootIsolateToken? rootIsolateToken,
    bool allowPiperFallback = true,
  }) async {
    final effectivePiperFallback = enablePiperFallback && allowPiperFallback;
    return _runSerialized(() async {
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

      if (!isKokoroSupported && effectivePiperFallback) {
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
        if (!effectivePiperFallback) {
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
    });
  }

  @override
  Future<void> speak(
    String text, {
    double rate = 1.0,
    double pitch = 1.0,
    bool Function()? isCancelled,
    required UtteranceDoneCallback onDone,
    AudioBytesCallback? onAudioBytes,
    String? voiceStyleOverride,
    bool allowPiperFallback = true,
  }) async {
    final effectiveVoiceStyle = voiceStyleOverride ?? _voiceStyle;
    final effectivePiperFallback = enablePiperFallback && allowPiperFallback;
    if (_fallbackPiperBridge != null) {
      if (!effectivePiperFallback) {
        throw StateError(
          'Kokoro engine is unavailable (Piper fallback is active).',
        );
      }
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
      '>>> [KOKORO BRIDGE] speak() called with: "$text" (rate=$rate, style=$effectiveVoiceStyle, modelPath=$_resolvedModelPath) <<<',
    );
    await stop();
    if (isCancelled?.call() == true) return;
    final myRunId = ++_activeSpeakRunId;
    _isSpeaking = true;
    _isPaused = false;
    _lastChunkCount = 0;

    var cleaned = TtsTextNormalizer.filterPlaceholdersAndTags(text);
    cleaned = cleaned.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (cleaned.isEmpty || !TtsTextNormalizer.hasAlphanumeric(cleaned)) {
      _isSpeaking = false;
      onDone();
      return;
    }

    final normalizedText = TtsTextNormalizer.normalizeAllCaps(cleaned);

    return _runSerialized(() async {
      // Entry cancellation check: exit immediately if stopped/superseded while queued.
      if (_activeSpeakRunId != myRunId ||
          !_isSpeaking ||
          isCancelled?.call() == true) {
        return;
      }

      if (_fallbackPiperBridge != null) {
        if (!effectivePiperFallback) {
          throw StateError(
            'Kokoro engine is unavailable (Piper fallback is active).',
          );
        }
        await _fallbackPiperBridge!.speak(
          text,
          rate: rate,
          pitch: pitch,
          isCancelled: isCancelled,
          onDone: onDone,
          onAudioBytes: onAudioBytes,
        );
        return;
      }

      Float32List pcm = Float32List(0);
      final resolvedPath = await _resolveKokoroModelPath();
      final modelReady = resolvedPath != null;

      if (modelReady || sessionFactoryOverride != null) {
        try {
          pcm = await _synthesize(
            normalizedText,
            voiceStyle: effectiveVoiceStyle,
            speed: rate,
            runId: myRunId,
            isCancelled: isCancelled,
          );
          if (_activeSpeakRunId != myRunId ||
              isCancelled?.call() == true ||
              !_isSpeaking) {
            return;
          }

          if (enableHardwareGuard && (_currentPlan?.isNonCpu ?? false)) {
            final sanity = validateRawFloatSamples(
              pcm,
            );
            if (!sanity.passed) {
              final failedEp = _currentPlan!.providerName;
              pcm = await _fallbackKokoroToCpuAndResynthesize(
                normalizedText: normalizedText,
                voiceStyle: effectiveVoiceStyle,
                rate: rate,
                runId: myRunId,
                failedEp: failedEp,
                stage: 'audio_sanity',
                reason: sanity.failureReason ?? 'Audio sanity check failed',
                isCancelled: isCancelled,
              );
              if (_activeSpeakRunId != myRunId ||
                  isCancelled?.call() == true ||
                  !_isSpeaking) {
                return;
              }
            } else {
              _verifiedNonCpuRun = true;
            }
          }

          final durationMs = (pcm.length / _sampleRate * 1000).round();
          AppLogger.d(
            '[TTS Worker] Kokoro finished inference: ${pcm.length} samples (${durationMs}ms, $_lastChunkCount chunk(s), ep=$_activeProvider) for sentence: "$text"',
          );
        } catch (e, st) {
          if (_activeSpeakRunId != myRunId ||
              !_isSpeaking ||
              isCancelled?.call() == true) {
            return;
          }

          if (enableHardwareGuard && (_currentPlan?.isNonCpu ?? false)) {
            final failedEp = _currentPlan!.providerName;
            try {
              pcm = await _fallbackKokoroToCpuAndResynthesize(
                normalizedText: normalizedText,
                voiceStyle: effectiveVoiceStyle,
                rate: rate,
                runId: myRunId,
                failedEp: failedEp,
                stage: 'run_inference',
                reason: '$e',
                isCancelled: isCancelled,
              );
              if (_activeSpeakRunId != myRunId ||
                  isCancelled?.call() == true ||
                  !_isSpeaking) {
                return;
              }
            } catch (cpuErr, cpuSt) {
              if (_activeSpeakRunId != myRunId ||
                  !_isSpeaking ||
                  isCancelled?.call() == true) {
                return;
              }
              await _fallbackToPiperFromSpeak(
                text: text,
                rate: rate,
                pitch: pitch,
                error: cpuErr,
                stackTrace: cpuSt,
                onDone: onDone,
                isCancelled: isCancelled,
                onAudioBytes: onAudioBytes,
                allowPiperFallback: effectivePiperFallback,
              );
              return;
            }
          } else {
            await _fallbackToPiperFromSpeak(
              text: text,
              rate: rate,
              pitch: pitch,
              error: e,
              stackTrace: st,
              onDone: onDone,
              isCancelled: isCancelled,
              onAudioBytes: onAudioBytes,
              allowPiperFallback: effectivePiperFallback,
            );
            return;
          }
        }
      } else {
        debugPrint('[KokoroEngineBridge] Kokoro model file not ready.');
        _isSpeaking = false;
        throw StateError('Kokoro model file not found or incomplete.');
      }

      if (_activeSpeakRunId != myRunId ||
          !_isSpeaking ||
          isCancelled?.call() == true) {
        return;
      }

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
    });
  }

  @visibleForTesting
  int get cachedVoiceEmbeddingCount => _voiceCache.length;

  @visibleForTesting
  set debugResolvedModelPath(String? path) => _resolvedModelPath = path;

  @visibleForTesting
  set debugSessionForTesting(OrtSession? session) {
    _session = session;
    _initialized = session != null;
  }

  @visibleForTesting
  Future<Float32List> runTokenInferenceForTesting(
    List<int> encodedTokens, {
    required String voiceStyle,
    double speed = 1.0,
    bool Function()? isCancelled,
  }) async {
    await stop();
    final myRunId = ++_activeSpeakRunId;
    _isSpeaking = true;
    _isPaused = false;
    return _runSerialized(() async {
      if (_activeSpeakRunId != myRunId ||
          !_isSpeaking ||
          isCancelled?.call() == true) {
        return Float32List(0);
      }
      return _runInferenceForTokens(
        encodedTokens,
        voiceStyle: voiceStyle,
        speed: speed,
        runId: myRunId,
        isCancelled: isCancelled,
      );
    });
  }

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
  ///
  /// Uses a zero-split single-pass fast path whenever the full sentence fits
  /// within [_effectiveMaxTokens] (`220` by default). Oversized sentences are
  /// recursively split at natural clause boundaries and stitched seamlessly
  /// into a single PCM buffer so sentence-level UI highlighting is untouched.
  Future<Float32List> _synthesize(
    String text, {
    required String voiceStyle,
    required double speed,
    required int runId,
    bool Function()? isCancelled,
  }) async {
    await _ensureOrtSession();
    if (_activeSpeakRunId != runId ||
        !_isSpeaking ||
        isCancelled?.call() == true) {
      return Float32List(0);
    }

    final normalizedQuotes = text
        .replaceAll('’', "'")
        .replaceAll('‘', "'")
        .replaceAll('“', '"')
        .replaceAll('”', '"');
    final preprocessed = _textPreprocessor.process(normalizedQuotes).trim();
    if (preprocessed.isEmpty) {
      return Float32List(0);
    }

    final maxTokens = _effectiveMaxTokens;
    final fullPrepared = prepareChunkTextForPhonemizer(
      preprocessed,
      isFinalChunk: true,
      hasNaturalEndPause: true,
    );
    final fullPhonemes = phonemizePreservingPunctuation(
      fullPrepared,
      phonemizerOverride ?? _phonemizer.phonemize,
    );
    final fullTokens = _textCleaner.encodeAndWrap(fullPhonemes);

    if (fullTokens.length <= maxTokens) {
      _lastChunkCount = 1;
      return _runInferenceForTokens(
        fullTokens,
        voiceStyle: voiceStyle,
        speed: speed,
        runId: runId,
        isCancelled: isCancelled,
      );
    }

    final clauseChunks = splitTextIntoTokenBoundedChunks(
      preprocessed,
      maxTokens: maxTokens,
      countTokens: (candidate) {
        final phonemes = phonemizePreservingPunctuation(
          candidate,
          phonemizerOverride ?? _phonemizer.phonemize,
        );
        return _textCleaner.encodeAndWrap(phonemes).length;
      },
    );

    _lastChunkCount = clauseChunks.length;
    final parts = <Float32List>[];
    final naturalPauseFlags = <bool>[];

    for (var i = 0; i < clauseChunks.length; i++) {
      if (_activeSpeakRunId != runId ||
          !_isSpeaking ||
          isCancelled?.call() == true) {
        return Float32List(0);
      }
      final clause = clauseChunks[i];
      final prepared = prepareChunkTextForPhonemizer(
        clause.text,
        isFinalChunk: i == clauseChunks.length - 1,
        hasNaturalEndPause: clause.hasNaturalEndPause,
      );
      if (prepared.isEmpty) continue;
      final phonemes = phonemizePreservingPunctuation(
        prepared,
        phonemizerOverride ?? _phonemizer.phonemize,
      );
      final encodedTokens = _textCleaner.encodeAndWrap(phonemes);
      final cappedTokens = encodedTokens.length > hardModelTokenLimit
          ? <int>[
              ...encodedTokens.take(hardModelTokenLimit - 1),
              0,
            ]
          : encodedTokens;
      final audio = await _runInferenceForTokens(
        cappedTokens,
        voiceStyle: voiceStyle,
        speed: speed,
        runId: runId,
        isCancelled: isCancelled,
      );
      if (_activeSpeakRunId != runId ||
          !_isSpeaking ||
          isCancelled?.call() == true) {
        return Float32List(0);
      }
      if (audio.isNotEmpty) {
        parts.add(audio);
        naturalPauseFlags.add(clause.hasNaturalEndPause);
      }
    }

    if (parts.isEmpty) return Float32List(0);
    if (parts.length == 1) return parts.first;
    final stitched = stitchPcmSubchunks(
      parts,
      naturalPauseFlags: naturalPauseFlags,
    );
    parts.clear();
    return stitched;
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

  static const Set<String> _clauseConjunctions = {
    'and',
    'but',
    'or',
    'nor',
    'yet',
    'so',
    'while',
    'although',
    'though',
    'because',
    'since',
    'which',
    'where',
    'when',
    'that',
    'who',
  };

  static bool _isAbbreviationBeforeDot(String text, int dotIndex) {
    final before = text.substring(0, dotIndex);
    final wordMatch = RegExp(r'([a-zA-Z.]+)$').firstMatch(before);
    return wordMatch != null &&
        _abbrevBeforeDot.contains(wordMatch.group(1)!.toLowerCase());
  }

  static bool _isDigitAt(String text, int index) {
    if (index < 0 || index >= text.length) return false;
    final code = text.codeUnitAt(index);
    return code >= 0x30 && code <= 0x39;
  }

  static bool _hasAlnum(String s) => TtsTextNormalizer.hasAlphanumeric(s);

  static bool _endsWithProsodicPunctuation(String text) {
    var i = text.length - 1;
    while (i >= 0 && '"\'”’»)]'.contains(text[i])) {
      i--;
    }
    if (i < 0) return false;
    return '.!?,;:—–…'.contains(text[i]);
  }

  /// Appends a trailing comma only for final chunks or natural clause boundaries
  /// that lack prosodic punctuation. Never mutates em/en dashes or appends a
  /// synthetic comma onto mid-phrase whitespace-fallback splits.
  @visibleForTesting
  static String prepareChunkTextForPhonemizer(
    String chunk, {
    required bool isFinalChunk,
    required bool hasNaturalEndPause,
  }) {
    final trimmed = chunk.trim();
    if (trimmed.isEmpty) return trimmed;
    if (_endsWithProsodicPunctuation(trimmed)) return trimmed;
    if (isFinalChunk || hasNaturalEndPause) return '$trimmed,';
    return trimmed;
  }

  static ({KokoroClauseChunk left, KokoroClauseChunk right})?
  _pickBestSplitCandidate(
    String text,
    List<({int splitAt, bool hasNaturalEndPause})> candidates, {
    required int minPos,
    required int maxPos,
  }) {
    final mid = text.length / 2.0;
    ({int splitAt, bool hasNaturalEndPause})? best;
    var bestDist = double.infinity;
    for (final c in candidates) {
      if (c.splitAt < minPos || c.splitAt > maxPos) continue;
      final left = text.substring(0, c.splitAt).trim();
      final right = text.substring(c.splitAt).trim();
      if (left.isEmpty || right.isEmpty) continue;
      if (!_hasAlnum(left) || !_hasAlnum(right)) continue;
      final dist = (c.splitAt - mid).abs();
      if (dist < bestDist) {
        bestDist = dist;
        best = c;
      }
    }
    if (best == null) return null;
    return (
      left: KokoroClauseChunk(
        text: text.substring(0, best.splitAt).trim(),
        hasNaturalEndPause: best.hasNaturalEndPause,
      ),
      right: KokoroClauseChunk(
        text: text.substring(best.splitAt).trim(),
        hasNaturalEndPause: true,
      ),
    );
  }

  /// Splits [text] at the most natural balanced clause boundary using priority:
  /// 1. Major clause (`;` / `:`)
  /// 2. Dash clause (`—`, `–`, or whitespace-bounded `--`)
  /// 3. Comma clause (`,`)
  /// 4. Internal sentence / ellipsis (`.`, `!`, `?`, `…`, `...`)
  /// 5. Whitespace fallback (preferring coordinating conjunctions/relatives)
  /// 6. Hard character midpoint fallback (pathological unbroken strings)
  @visibleForTesting
  static ({KokoroClauseChunk left, KokoroClauseChunk right})?
  findBestClauseSplit(String text) {
    final trimmed = text.trim();
    final len = trimmed.length;
    if (len < 2) return null;

    final primaryMin = (len * 0.25).floor();
    final primaryMax = (len * 0.75).ceil();
    final wideMin = (len * 0.15).floor();
    final wideMax = (len * 0.85).ceil();

    // Tier 1: Semicolon or colon followed by optional closing quotes + whitespace
    final tier1 = <({int splitAt, bool hasNaturalEndPause})>[];
    final tier1Regex = RegExp(r"""([;:])(["'”’»\)\]]*)\s+""");
    for (final m in tier1Regex.allMatches(trimmed)) {
      if (m.group(1) == ':' &&
          _isDigitAt(trimmed, m.start - 1) &&
          _isDigitAt(trimmed, m.start + 1)) {
        continue;
      }
      tier1.add((
        splitAt: m.start + 1 + (m.group(2)?.length ?? 0),
        hasNaturalEndPause: true,
      ));
    }

    // Tier 2: Em dash, en dash, or whitespace-bounded double hyphen (never single intra-word hyphen)
    final tier2 = <({int splitAt, bool hasNaturalEndPause})>[];
    final tier2Regex = RegExp(r'(?:[—–]|(?<=\s)--(?=\s))');
    for (final m in tier2Regex.allMatches(trimmed)) {
      tier2.add((splitAt: m.end, hasNaturalEndPause: true));
    }

    // Tier 3: Comma followed by optional closing quotes + whitespace
    final tier3 = <({int splitAt, bool hasNaturalEndPause})>[];
    final tier3Regex = RegExp(r""",(["'”’»\)\]]*)\s+""");
    for (final m in tier3Regex.allMatches(trimmed)) {
      if (_isDigitAt(trimmed, m.start - 1) &&
          _isDigitAt(trimmed, m.start + 1)) {
        continue;
      }
      tier3.add((
        splitAt: m.start + 1 + (m.group(1)?.length ?? 0),
        hasNaturalEndPause: true,
      ));
    }

    // Tier 4: Internal terminal punctuation or ellipsis followed by optional closing quotes + whitespace
    final tier4 = <({int splitAt, bool hasNaturalEndPause})>[];
    final tier4Regex = RegExp(r"""(\.\.\.|[!?….])(["'”’»\)\]]*)\s+""");
    for (final m in tier4Regex.allMatches(trimmed)) {
      final punc = m.group(1)!;
      if (punc == '.') {
        if (_isAbbreviationBeforeDot(trimmed, m.start)) continue;
        if (_isDigitAt(trimmed, m.start - 1) &&
            _isDigitAt(trimmed, m.start + 1)) {
          continue;
        }
      }
      tier4.add((
        splitAt: m.start + punc.length + (m.group(2)?.length ?? 0),
        hasNaturalEndPause: true,
      ));
    }

    for (final candidates in [tier1, tier2, tier3, tier4]) {
      if (candidates.isEmpty) continue;
      final primary = _pickBestSplitCandidate(
        trimmed,
        candidates,
        minPos: primaryMin,
        maxPos: primaryMax,
      );
      if (primary != null) return primary;
      final wide = _pickBestSplitCandidate(
        trimmed,
        candidates,
        minPos: wideMin,
        maxPos: wideMax,
      );
      if (wide != null) return wide;
    }

    // Tier 5: Whitespace fallback (prefer conjunctions/relatives in [30%..70%])
    final wsConjunctions = <({int splitAt, bool hasNaturalEndPause})>[];
    final wsAll = <({int splitAt, bool hasNaturalEndPause})>[];
    final wsRegex = RegExp(r'\s+');
    for (final m in wsRegex.allMatches(trimmed)) {
      if (m.start > 0 &&
          trimmed[m.start - 1] == '.' &&
          _isAbbreviationBeforeDot(trimmed, m.start - 1)) {
        continue;
      }
      wsAll.add((splitAt: m.end, hasNaturalEndPause: false));
      final tail = trimmed.substring(m.end);
      final wordMatch = RegExp(r'^([a-zA-Z]+)\b').firstMatch(tail);
      if (wordMatch != null &&
          _clauseConjunctions.contains(wordMatch.group(1)!.toLowerCase())) {
        wsConjunctions.add((splitAt: m.end, hasNaturalEndPause: false));
      }
    }

    if (wsConjunctions.isNotEmpty) {
      final conj = _pickBestSplitCandidate(
        trimmed,
        wsConjunctions,
        minPos: (len * 0.30).floor(),
        maxPos: (len * 0.70).ceil(),
      );
      if (conj != null) return conj;
    }
    if (wsAll.isNotEmpty) {
      final wsPrimary = _pickBestSplitCandidate(
        trimmed,
        wsAll,
        minPos: primaryMin,
        maxPos: primaryMax,
      );
      if (wsPrimary != null) return wsPrimary;
      final wsWide = _pickBestSplitCandidate(
        trimmed,
        wsAll,
        minPos: wideMin,
        maxPos: wideMax,
      );
      if (wsWide != null) return wsWide;
      final wsAny = _pickBestSplitCandidate(
        trimmed,
        wsAll,
        minPos: 1,
        maxPos: len - 1,
      );
      if (wsAny != null) return wsAny;
    }

    // Tier 6: Pathological unbroken token fallback (no spaces, no punctuation)
    final mid = (len ~/ 2).clamp(1, len - 1);
    final left = trimmed.substring(0, mid).trim();
    final right = trimmed.substring(mid).trim();
    if (left.isEmpty || right.isEmpty) return null;
    return (
      left: KokoroClauseChunk(text: left, hasNaturalEndPause: false),
      right: KokoroClauseChunk(text: right, hasNaturalEndPause: false),
    );
  }

  /// Recursively splits [text] until every sub-chunk satisfies
  /// `countTokens(preparedChunk) <= maxTokens` (or hits [maxDepth]).
  @visibleForTesting
  static List<KokoroClauseChunk> splitTextIntoTokenBoundedChunks(
    String text, {
    required int maxTokens,
    required int Function(String chunkText) countTokens,
    int maxDepth = 16,
  }) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return const [];

    final out = <KokoroClauseChunk>[];
    void recurse(
      String segment, {
      required bool isFinalChunk,
      required bool hasNaturalEndPause,
      required int depth,
    }) {
      final clean = segment.trim();
      if (clean.isEmpty) return;

      final prepared = prepareChunkTextForPhonemizer(
        clean,
        isFinalChunk: isFinalChunk,
        hasNaturalEndPause: hasNaturalEndPause,
      );
      if (countTokens(prepared) <= maxTokens ||
          depth >= maxDepth ||
          clean.length < 2) {
        out.add(
          KokoroClauseChunk(
            text: clean,
            hasNaturalEndPause: hasNaturalEndPause,
          ),
        );
        return;
      }

      final split = findBestClauseSplit(clean);
      if (split == null ||
          split.left.text == clean ||
          split.right.text == clean) {
        out.add(
          KokoroClauseChunk(
            text: clean,
            hasNaturalEndPause: hasNaturalEndPause,
          ),
        );
        return;
      }

      recurse(
        split.left.text,
        isFinalChunk: false,
        hasNaturalEndPause: split.left.hasNaturalEndPause,
        depth: depth + 1,
      );
      recurse(
        split.right.text,
        isFinalChunk: isFinalChunk,
        hasNaturalEndPause: hasNaturalEndPause,
        depth: depth + 1,
      );
    }

    recurse(
      trimmed,
      isFinalChunk: true,
      hasNaturalEndPause: true,
      depth: 0,
    );
    return out;
  }

  /// Concatenates PCM sub-chunks of a single sentence seamlessly:
  /// - Caps trailing near-silence on non-final chunks (`60 ms` whitespace split,
  ///   `120 ms` clause-punctuation split) so dead air never builds up.
  /// - Caps leading near-silence on non-first chunks (`25 ms`) so trailing and
  ///   leading silence never stack into an audible hiccup.
  /// - Applies a bounded raised-cosine overlap-add crossfade (`<= 6 ms`,
  ///   `min(baseFade, min(prev.length ~/ 2, next.length ~/ 2))`) to eliminate
  ///   DC/phase clicks while remaining safe for tiny sub-chunks.
  @visibleForTesting
  static Float32List stitchPcmSubchunks(
    List<Float32List> parts, {
    required List<bool> naturalPauseFlags,
    int sampleRate = _sampleRate,
    double silenceThreshold = 1e-3,
    int maxTrailingSilenceMsWhitespace = 60,
    int maxTrailingSilenceMsClause = 120,
    int maxLeadingSilenceMsNonFirst = 25,
    int crossfadeMs = 6,
  }) {
    final activeParts = <Float32List>[];
    final activeFlags = <bool>[];
    for (var i = 0; i < parts.length; i++) {
      final p = parts[i];
      if (p.isEmpty) continue;
      activeParts.add(p);
      activeFlags.add(i < naturalPauseFlags.length ? naturalPauseFlags[i] : true);
    }

    if (activeParts.isEmpty) return Float32List(0);
    if (activeParts.length == 1) return activeParts.first;

    final maxLeadSamples =
        (sampleRate * maxLeadingSilenceMsNonFirst / 1000).round();
    final maxTrailWsSamples =
        (sampleRate * maxTrailingSilenceMsWhitespace / 1000).round();
    final maxTrailClauseSamples =
        (sampleRate * maxTrailingSilenceMsClause / 1000).round();
    final baseFadeSamples = (sampleRate * crossfadeMs / 1000).round();

    final trimmed = <Float32List>[];
    for (var i = 0; i < activeParts.length; i++) {
      final part = activeParts[i];
      var start = 0;
      var end = part.length;

      if (i > 0 && maxLeadSamples >= 0) {
        var firstActive = 0;
        while (firstActive < part.length &&
            part[firstActive].abs() < silenceThreshold) {
          firstActive++;
        }
        if (firstActive > maxLeadSamples) {
          start = firstActive - maxLeadSamples;
        }
      }

      if (i < activeParts.length - 1) {
        var lastActiveExclusive = part.length;
        while (lastActiveExclusive > start &&
            part[lastActiveExclusive - 1].abs() < silenceThreshold) {
          lastActiveExclusive--;
        }
        final maxTrailSamples = activeFlags[i]
            ? maxTrailClauseSamples
            : maxTrailWsSamples;
        final trailingSilence = part.length - lastActiveExclusive;
        if (trailingSilence > maxTrailSamples) {
          end = (lastActiveExclusive + maxTrailSamples).clamp(start, part.length);
        }
      }

      if (end > start) {
        trimmed.add(Float32List.sublistView(part, start, end));
      }
    }

    if (trimmed.isEmpty) return Float32List(0);
    if (trimmed.length == 1) return Float32List.fromList(trimmed.first);

    final fades = List<int>.filled(trimmed.length, 0);
    var totalLen = trimmed[0].length;
    for (var i = 1; i < trimmed.length; i++) {
      final fade = min(
        baseFadeSamples,
        min(trimmed[i - 1].length ~/ 2, trimmed[i].length ~/ 2),
      );
      fades[i] = fade;
      totalLen += trimmed[i].length - fade;
    }

    final result = Float32List(totalLen);
    var writeOffset = trimmed[0].length;
    result.setRange(0, writeOffset, trimmed[0]);
    trimmed[0] = Float32List(0);

    for (var i = 1; i < trimmed.length; i++) {
      final next = trimmed[i];
      final fadeSamples = fades[i];
      if (fadeSamples > 0) {
        for (var k = 0; k < fadeSamples; k++) {
          final t = (k + 0.5) / fadeSamples;
          final fadeOut = 0.5 * (1.0 + cos(pi * t));
          final fadeIn = 0.5 * (1.0 - cos(pi * t));
          final pos = writeOffset - fadeSamples + k;
          result[pos] = result[pos] * fadeOut + next[k] * fadeIn;
        }
      }
      final tailLen = next.length - fadeSamples;
      if (tailLen > 0) {
        result.setRange(writeOffset, writeOffset + tailLen, next, fadeSamples);
        writeOffset += tailLen;
      }
      trimmed[i] = Float32List(0);
    }

    return result;
  }

  /// Phonemizes [text] clause-by-clause while preserving punctuation tokens
  /// (`; : , . ! ? ¡ ¿ — – …`) attached directly to the preceding IPA word.
  ///
  /// `espeak_TextToPhonemes` drops clause punctuation internally; re-attaching
  /// it ensures Kokoro receives accurate prosodic pause cues (e.g. `self,`).
  @visibleForTesting
  static String phonemizePreservingPunctuation(
    String text,
    String Function(String segment) phonemizeSegment,
  ) {
    if (text.trim().isEmpty) return '';
    final puncRegex = RegExp(r'([;:,.\!\?¡¿—–…]+)');
    final out = <String>[];
    var cursor = 0;

    for (final m in puncRegex.allMatches(text)) {
      final punc = m.group(1)!;
      if (punc == '.') {
        if (_isAbbreviationBeforeDot(text, m.start)) {
          continue;
        }
        if (_isDigitAt(text, m.start - 1) && _isDigitAt(text, m.end)) {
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

  Future<Float32List> _runInferenceForTokens(
    List<int> encodedTokens, {
    required String voiceStyle,
    required double speed,
    required int runId,
    bool Function()? isCancelled,
  }) async {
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

    if (_activeSpeakRunId != runId ||
        !_isSpeaking ||
        isCancelled?.call() == true) {
      return Float32List(0);
    }

    final effectiveSpeed = speed * _speedPrior;
    OrtValue? inputIds;
    OrtValue? styleTensor;
    OrtValue? speedTensor;
    Map<String, OrtValue> outputs = const {};
    Float32List audio = Float32List(0);

    try {
      inputIds = await OrtValue.fromList(
        Int64List.fromList(encodedTokens),
        [1, encodedTokens.length],
      );
      styleTensor = await OrtValue.fromList(style, [1, _styleDim]);
      speedTensor = await OrtValue.fromList([effectiveSpeed], [1]);

      final useSentinel =
          enableHardwareGuard &&
          (_currentPlan?.isNonCpu ?? false) &&
          !_verifiedNonCpuRun;
      if (useSentinel) {
        _effectiveGuard.writeInflightSentinelSync(
          engine: TtsEngineType.kokoro,
          epName: _currentPlan!.providerName,
          stage: 'run_inference',
        );
      }
      try {
        outputs = await _session!.run({
          'input_ids': inputIds,
          'style': styleTensor,
          'speed': speedTensor,
        });
      } finally {
        if (useSentinel) {
          _effectiveGuard.clearInflightSentinelSync();
        }
      }

      if (_activeSpeakRunId != runId ||
          !_isSpeaking ||
          isCancelled?.call() == true) {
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
        return Float32List(0);
      }

      final rawList = await audioOut.asFlattenedList();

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
    } finally {
      for (final v in outputs.values) {
        try {
          await v.dispose();
        } catch (_) {}
      }
      if (inputIds != null) {
        try {
          await inputIds.dispose();
        } catch (_) {}
      }
      if (styleTensor != null) {
        try {
          await styleTensor.dispose();
        } catch (_) {}
      }
      if (speedTensor != null) {
        try {
          await speedTensor.dispose();
        } catch (_) {}
      }
    }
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
    _activeSpeakRunId++;
    await _fallbackPiperBridge?.stop();
  }

  @override
  Future<void> dispose() async {
    await stop();
    return _runSerialized(() async {
      await _fallbackPiperBridge?.dispose();
      _fallbackPiperBridge = null;
      await _disposeSession();
      _resolvedModelPath = null;
      _currentPlan = null;
      _activeProvider = 'CPU';
      _sessionInitMs = 0;
      _intraOpThreads = 0;
      _interOpThreads = 0;
      _fallbackReason = null;
      _kokoroToPiperFallbackReason = null;
      _verifiedNonCpuRun = true;
      _initialized = false;
    });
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

class _PiperAudioSanityException implements Exception {
  const _PiperAudioSanityException(this.message);
  final String message;

  @override
  String toString() => message;
}

class PiperEngineBridge implements TtsEngineBridge {
  PiperEngineBridge({
    this.intraOpThreadsOverride,
    this.interOpThreadsOverride,
    this.graphOptimizationLevelOverride,
    this.executionProviderOverride,
    this.epFlagsOverride,
    this.accelerationGuard,
    this.accelerationMode = TtsAccelerationMode.auto,
    this.enableHardwareGuard = true,
    this.initModelOverride,
    this.generateSpeechOverride,
    this.clearModelOverride,
  });

  /// Optional override for Piper ONNX Runtime intra-op thread count (`0` = ORT default).
  final int? intraOpThreadsOverride;

  /// Optional override for Piper ONNX Runtime inter-op thread count (`0` = ORT default).
  final int? interOpThreadsOverride;

  /// Optional override for Piper ONNX Runtime graph optimization level.
  final PiperGraphOptimizationLevel? graphOptimizationLevelOverride;

  /// Optional override for Piper ONNX Runtime execution provider.
  final PiperExecutionProvider? executionProviderOverride;

  /// Optional bitmask of provider-specific EP flags (such as [PiperNnapiFlags]).
  final int? epFlagsOverride;

  /// Guard managing Android EP resolution, blacklisting, and crash sentinels.
  final TtsAccelerationGuard? accelerationGuard;

  /// Requested acceleration policy (`auto`, `cpuOnly`, `experimental`).
  final TtsAccelerationMode accelerationMode;

  /// Whether automatic hardware EP fallback & persistence are enabled.
  final bool enableHardwareGuard;

  @visibleForTesting
  final void Function(String path, PiperSessionOptions options)?
  initModelOverride;

  @visibleForTesting
  final Future<File> Function(String text)? generateSpeechOverride;

  @visibleForTesting
  final void Function()? clearModelOverride;

  TtsAccelerationGuard? _defaultGuard;

  TtsAccelerationGuard get _effectiveGuard =>
      accelerationGuard ?? (_defaultGuard ??= TtsAccelerationGuard());

  bool get _useMockNativeOverrides =>
      initModelOverride != null ||
      generateSpeechOverride != null ||
      clearModelOverride != null;

  bool _initialized = false;
  bool _isSpeaking = false;
  bool _isPaused = false;
  int _activeSpeakRunId = 0;
  Future<void> _serialOpQueue = Future<void>.value();
  String? _activeVoiceId;
  String? _modelPath;
  String? _resolvedModelPath;
  ResolvedEngineEpPlan? _currentPlan;
  String _activeProvider = 'CPU';
  int _sessionInitMs = 0;
  int _intraOpThreads = 0;
  int _interOpThreads = 0;
  String? _fallbackReason;
  double? _lastNativeRtf;
  bool _verifiedNonCpuRun = true;

  /// Active ORT execution provider name (`CPU`, `XNNPACK`, `NNAPI`).
  String get activeProvider => _activeProvider;

  /// Last ORT session creation wall time in milliseconds.
  int get sessionInitMs => _sessionInitMs;

  /// Intra-op thread count configured for the active session.
  int get intraOpThreads => _intraOpThreads;

  /// Inter-op thread count configured for the active session.
  int get interOpThreads => _interOpThreads;

  /// Reason an EP fallback occurred, or `null` when running the primary plan.
  String? get fallbackReason => _fallbackReason;

  /// Native RTF reported by the most recent [Piper.generateSpeech] call, if any.
  double? get lastNativeRtf => _lastNativeRtf;

  /// Whether any EP is currently blacklisted for this ORT + OS combination.
  bool get hasBlacklistedEp => _effectiveGuard.hasAnyBlacklistedEntriesSync();

  /// Sorted `<engine>/<EP>` labels currently blacklisted for this runtime.
  List<String> get blacklistedEps =>
      _effectiveGuard.listBlacklistedEpLabelsSync();

  /// Executes [op] strictly sequentially with respect to other Piper native
  /// calls (`initialize`, `generateSpeech`, `clearModel`). Chains the stored
  /// tail with `.catchError((_) {})` so a single failure never poisons the queue.
  Future<T> _runSerialized<T>(Future<T> Function() op) {
    final completer = Completer<T>();
    final next = _serialOpQueue.then((_) async {
      try {
        final result = await op();
        if (!completer.isCompleted) {
          completer.complete(result);
        }
      } catch (e, st) {
        if (!completer.isCompleted) {
          completer.completeError(e, st);
        }
      }
    });
    _serialOpQueue = next.catchError((_) {});
    return completer.future;
  }

  /// Resolves the effective [PiperSessionOptions] passed to [Piper.initModel].
  ///
  /// Defaults to [computeOnnxThreadConfig] for CPU and XNNPACK (native `piper.cpp`
  /// forwards `intraOpNumThreads` to XNNPACK's `intra_op_num_threads` while
  /// fixing ORT threads at `1, 1`), or `(1, 1)` on Android for NNAPI, and
  /// [PiperGraphOptimizationLevel.extended] (`ORT_ENABLE_EXTENDED`). Explicit
  /// `0` overrides are preserved so benchmark A/B runs can request ORT's
  /// built-in default thread counts (`0, 0`).
  @visibleForTesting
  PiperSessionOptions buildSessionOptionsForTesting({
    OnnxThreadConfig? threadConfig,
    PiperExecutionProvider? executionProvider,
    int? epFlags,
    bool? isAndroid,
  }) {
    final effectiveIsAndroid = isAndroid ?? (!kIsWeb && Platform.isAndroid);
    final effectiveEp =
        executionProvider ??
        executionProviderOverride ??
        PiperExecutionProvider.cpu;
    final effectiveFlags =
        epFlags ?? epFlagsOverride ?? PiperNnapiFlags.none;
    final config =
        threadConfig ?? computeOnnxThreadConfig(isAndroid: effectiveIsAndroid);
    final isNnapiOnAndroid =
        effectiveIsAndroid && effectiveEp == PiperExecutionProvider.nnapi;
    final intraOp =
        intraOpThreadsOverride ??
        (isNnapiOnAndroid ? 1 : config.intraOpNumThreads);
    final interOp =
        interOpThreadsOverride ??
        (isNnapiOnAndroid ? 1 : config.interOpNumThreads);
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
      executionProvider: effectiveEp,
      epFlags: effectiveFlags,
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

  void _invokeNativeInitModel(String modelPath, PiperSessionOptions options) {
    final customInit = initModelOverride;
    if (customInit != null) {
      customInit(modelPath, options);
      return;
    }
    Piper.modelPath = modelPath;
    Piper.initModel(
      modelPath,
      intraOpNumThreads: options.intraOpNumThreads,
      interOpNumThreads: options.interOpNumThreads,
      graphOptimizationLevel: options.graphOptimizationLevel,
      executionProvider: options.executionProvider,
      epFlags: options.epFlags,
    );
  }

  void _invokeNativeClearModel() {
    final customClear = clearModelOverride;
    if (customClear != null) {
      customClear();
      return;
    }
    if (!_useMockNativeOverrides) {
      Piper.clearModel();
    }
  }

  Future<File> _invokeNativeGenerateSpeech(String text) {
    final customGen = generateSpeechOverride;
    if (customGen != null) {
      return customGen(text);
    }
    return Piper.generateSpeech(text);
  }

  void _initPiperSessionWithPlan(
    String modelPath,
    ResolvedEngineEpPlan plan,
  ) {
    final sessionOpts = buildSessionOptionsForTesting(
      executionProvider: plan.piperProvider,
      epFlags: plan.epFlags,
    );
    _intraOpThreads = sessionOpts.intraOpNumThreads;
    _interOpThreads = sessionOpts.interOpNumThreads;

    final initWatch = Stopwatch()..start();
    final useSentinel = enableHardwareGuard && plan.isNonCpu;
    if (useSentinel) {
      _effectiveGuard.writeInflightSentinelSync(
        engine: TtsEngineType.piper,
        epName: plan.providerName,
        stage: 'session_init',
      );
    }
    try {
      _invokeNativeInitModel(modelPath, sessionOpts);
    } finally {
      if (useSentinel) {
        _effectiveGuard.clearInflightSentinelSync();
      }
    }
    initWatch.stop();

    _currentPlan = plan;
    _activeProvider = plan.providerName;
    _sessionInitMs = initWatch.elapsedMilliseconds;
    _fallbackReason = plan.fallbackReason;
    _verifiedNonCpuRun = !plan.isNonCpu;
    AppLogger.d(
      '>>> [PIPER BRIDGE] Persistent Piper session loaded (ep: $_activeProvider, initMs: $_sessionInitMs) for: $modelPath ($sessionOpts) <<<',
    );
  }

  @override
  Future<void> initialize({
    required TtsVoiceModel voice,
    RootIsolateToken? rootIsolateToken,
  }) async {
    return _runSerialized(() async {
      if (rootIsolateToken != null) {
        try {
          BackgroundIsolateBinaryMessenger.ensureInitialized(rootIsolateToken);
        } catch (_) {
          // May already be initialized in this isolate
        }
      }
      if (!_useMockNativeOverrides) {
        _ensureNativeLibrariesLoaded();
      }
      _activeVoiceId = voice.id;
      _modelPath = voice.localPath;
      _resolvedModelPath = await _resolvePiperModelPath(voice.id);
      try {
        final plan = await _effectiveGuard.resolvePiperPlan(
          mode: accelerationMode,
          explicitProvider: executionProviderOverride,
          explicitEpFlags: epFlagsOverride ?? PiperNnapiFlags.none,
          bypassBlacklist: !enableHardwareGuard,
        );
        _currentPlan = plan;
        _activeProvider = plan.providerName;
        _fallbackReason = plan.fallbackReason;
        _verifiedNonCpuRun = !plan.isNonCpu;

        if (_resolvedModelPath != null &&
            _resolvedModelPath!.isNotEmpty &&
            File(_resolvedModelPath!).existsSync()) {
          if (!_useMockNativeOverrides) {
            await _configurePiperRuntimePaths();
          }
          try {
            _initPiperSessionWithPlan(_resolvedModelPath!, plan);
          } catch (e, st) {
            if (!(enableHardwareGuard && plan.isNonCpu)) {
              rethrow;
            }
            AppLogger.w(
              '>>> [PIPER BRIDGE] Native init failed on ${plan.providerName} ($e); falling back to CPU <<<',
              e,
              st,
            );
            _effectiveGuard.recordFailureSync(
              engine: TtsEngineType.piper,
              epName: plan.providerName,
              stage: 'session_init',
              reason: '$e',
            );
            _invokeNativeClearModel();
            final cpuPlan = ResolvedEngineEpPlan(
              requestedMode: accelerationMode,
              providerName: 'CPU',
              ortProviders: const [OrtProvider.CPU],
              piperProvider: PiperExecutionProvider.cpu,
              fallbackReason:
                  '${plan.providerName} init failed ($e); fell back to CPU',
              hasBlacklistedEp: _effectiveGuard.hasAnyBlacklistedEntriesSync(),
            );
            _initPiperSessionWithPlan(_resolvedModelPath!, cpuPlan);
          }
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
    });
  }

  Future<Uint8List?> _synthesizeRawWav(
    String normalizedText, {
    required String modelPath,
    required int runId,
    required bool validateSanity,
    bool Function()? isCancelled,
  }) async {
    if (_activeSpeakRunId != runId ||
        !_isSpeaking ||
        isCancelled?.call() == true) {
      return null;
    }

    if (!_useMockNativeOverrides) {
      Piper.modelPath = modelPath;
    }
    AppLogger.d(
      '>>> [PIPER BRIDGE] Starting Piper speech generation (ep: $_activeProvider) for: $modelPath <<<',
    );

    final useSentinel =
        enableHardwareGuard &&
        (_currentPlan?.isNonCpu ?? false) &&
        !_verifiedNonCpuRun;
    if (useSentinel) {
      _effectiveGuard.writeInflightSentinelSync(
        engine: TtsEngineType.piper,
        epName: _currentPlan!.providerName,
        stage: 'run_inference',
      );
    }

    final File file;
    try {
      file = await _invokeNativeGenerateSpeech(normalizedText);
    } finally {
      if (useSentinel) {
        _effectiveGuard.clearInflightSentinelSync();
      }
    }

    AppLogger.d(
      '>>> [PIPER BRIDGE] Piper generateSpeech returned file: ${file.path} (exists: ${file.existsSync()}) <<<',
    );

    try {
      if (_activeSpeakRunId != runId ||
          !_isSpeaking ||
          isCancelled?.call() == true) {
        return null;
      }
      if (!file.existsSync()) {
        return Uint8List(0);
      }
      final rawBytes = await file.readAsBytes();
      if (_activeSpeakRunId != runId ||
          !_isSpeaking ||
          isCancelled?.call() == true) {
        return null;
      }
      if (rawBytes.length <= 44) {
        return rawBytes;
      }
      if (validateSanity) {
        final sanity = validateBenchmarkAudio(
          wavBytes: rawBytes,
          trailingSilenceMs: 0,
        );
        if (!sanity.passed) {
          throw _PiperAudioSanityException(
            sanity.failureReason ?? 'Audio sanity check failed',
          );
        }
      }
      if (!_useMockNativeOverrides) {
        _lastNativeRtf = Piper.getLastSynthesisMetrics()?.realTimeFactor;
      }
      return rawBytes;
    } finally {
      try {
        if (file.existsSync()) {
          file.deleteSync();
        }
      } catch (_) {}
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
    if (!_useMockNativeOverrides) {
      _ensureNativeLibrariesLoaded();
    }
    await stop();
    if (isCancelled?.call() == true) return;
    final myRunId = ++_activeSpeakRunId;
    _isSpeaking = true;
    _isPaused = false;
    _lastNativeRtf = null;

    var cleaned = TtsTextNormalizer.filterPlaceholdersAndTags(text);
    cleaned = cleaned.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (cleaned.isEmpty || !TtsTextNormalizer.hasAlphanumeric(cleaned)) {
      _isSpeaking = false;
      onDone();
      return;
    }

    final normalizedText = TtsTextNormalizer.normalizeAllCaps(cleaned);

    return _runSerialized(() async {
      // Entry cancellation check: exit immediately if stopped/superseded while queued.
      if (_activeSpeakRunId != myRunId ||
          !_isSpeaking ||
          isCancelled?.call() == true) {
        return;
      }

      final modelPath =
          _resolvedModelPath ?? await _resolvePiperModelPath(_activeVoiceId);
      if (modelPath != null && _resolvedModelPath != modelPath) {
        _resolvedModelPath = modelPath;
        if (!_useMockNativeOverrides) {
          Piper.modelPath = modelPath;
        }
      }
      AppLogger.d(
        '>>> [PIPER BRIDGE] speak() called with text: "$text", model: "$modelPath" <<<',
      );

      if (modelPath != null && File(modelPath).existsSync()) {
        try {
          if (!_useMockNativeOverrides) {
            await _configurePiperRuntimePaths();
          }
          if (_activeSpeakRunId != myRunId ||
              !_isSpeaking ||
              isCancelled?.call() == true) {
            return;
          }

          final isNonCpuAttempt =
              enableHardwareGuard && (_currentPlan?.isNonCpu ?? false);
          Uint8List? rawBytes;
          try {
            rawBytes = await _synthesizeRawWav(
              normalizedText,
              modelPath: modelPath,
              runId: myRunId,
              validateSanity: isNonCpuAttempt,
              isCancelled: isCancelled,
            );
            if (_activeSpeakRunId != myRunId ||
                !_isSpeaking ||
                isCancelled?.call() == true) {
              return;
            }
            if (isNonCpuAttempt && rawBytes != null && rawBytes.length > 44) {
              _verifiedNonCpuRun = true;
            }
          } catch (e, st) {
            if (_activeSpeakRunId != myRunId ||
                !_isSpeaking ||
                isCancelled?.call() == true) {
              return;
            }
            if (!isNonCpuAttempt) {
              rethrow;
            }
            final failedEp = _currentPlan!.providerName;
            final stage = e is _PiperAudioSanityException
                ? 'audio_sanity'
                : 'run_inference';
            AppLogger.w(
              '>>> [PIPER BRIDGE] $failedEp failed during $stage ($e); blacklisting EP and falling back to CPU <<<',
              e,
              st,
            );
            _effectiveGuard.recordFailureSync(
              engine: TtsEngineType.piper,
              epName: failedEp,
              stage: stage,
              reason: '$e',
            );
            _invokeNativeClearModel();
            final cpuPlan = ResolvedEngineEpPlan(
              requestedMode: accelerationMode,
              providerName: 'CPU',
              ortProviders: const [OrtProvider.CPU],
              piperProvider: PiperExecutionProvider.cpu,
              fallbackReason:
                  '$failedEp $stage failed ($e); fell back to CPU',
              hasBlacklistedEp: _effectiveGuard.hasAnyBlacklistedEntriesSync(),
            );
            _initPiperSessionWithPlan(modelPath, cpuPlan);

            if (_activeSpeakRunId != myRunId ||
                !_isSpeaking ||
                isCancelled?.call() == true) {
              return;
            }
            rawBytes = await _synthesizeRawWav(
              normalizedText,
              modelPath: modelPath,
              runId: myRunId,
              validateSanity: false,
              isCancelled: isCancelled,
            );
            if (_activeSpeakRunId != myRunId ||
                !_isSpeaking ||
                isCancelled?.call() == true) {
              return;
            }
          }

          if (rawBytes != null && rawBytes.length > 44) {
            final bytes = appendSilenceToWav(
              rawBytes,
              trailingSilenceMs: kTtsTrailingSilenceMs,
            );
            final durationMs = estimateWavDurationMs(bytes);
            AppLogger.d(
              '>>> [PIPER BRIDGE] Piper finished synthesis: ${bytes.length} bytes (${durationMs}ms, ep=$_activeProvider) for sentence: "$text" <<<',
            );
            onAudioBytes?.call(bytes, durationMs);
            return;
          }
          if (_activeSpeakRunId != myRunId ||
              !_isSpeaking ||
              isCancelled?.call() == true) {
            return;
          }
        } catch (e, st) {
          if (_activeSpeakRunId != myRunId ||
              !_isSpeaking ||
              isCancelled?.call() == true) {
            return;
          }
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
    });
  }

  @override
  Future<void> pause() async {
    _isPaused = true;
  }

  @override
  Future<void> stop() async {
    _isSpeaking = false;
    _isPaused = false;
    _activeSpeakRunId++;
  }

  @override
  Future<void> dispose() async {
    await stop();
    return _runSerialized(() async {
      _invokeNativeClearModel();
      _resolvedModelPath = null;
      _currentPlan = null;
      _activeProvider = 'CPU';
      _sessionInitMs = 0;
      _intraOpThreads = 0;
      _interOpThreads = 0;
      _fallbackReason = null;
      _lastNativeRtf = null;
      _verifiedNonCpuRun = true;
      _initialized = false;
    });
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
