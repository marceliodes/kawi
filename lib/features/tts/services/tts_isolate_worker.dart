import 'dart:async';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../../core/utils/logger.dart';
import '../models/tts_models.dart';
import 'onnx_thread_profiler.dart';
import 'tts_acceleration_guard.dart';
import 'tts_engine_bridge.dart';
import 'tts_text_normalizer.dart';

/// Worker class running completely inside a dedicated background isolate.
///
/// Handles text tokenization, lookahead synthesis, queue sequencing,
/// and delegates speech synthesis & word-boundary emission to [TtsEngineBridge].
class TtsIsolateWorker {
  TtsIsolateWorker(
    this._toMainPort, [
    this._engineBridge,
    int? lookaheadDepth,
    Duration? idleUnloadTimeout,
    int? memoryPressureCooldownUtterances,
    TtsAccelerationGuard? accelerationGuard,
  ]) : _hasInjectedBridge = _engineBridge != null,
       _lookaheadDepth = lookaheadDepth ?? computeLookaheadDepth(),
       _idleUnloadTimeout = idleUnloadTimeout ?? defaultIdleUnloadTimeout,
       _memoryPressureCooldownUtterances =
           memoryPressureCooldownUtterances ??
           defaultMemoryPressureCooldownUtterances,
       _accelerationGuard = accelerationGuard ?? TtsAccelerationGuard();

  static const Duration defaultIdleUnloadTimeout = Duration(minutes: 3);
  static const int defaultMemoryPressureCooldownUtterances = 3;
  static int get defaultLookaheadDepth => computeLookaheadDepth();

  final SendPort _toMainPort;
  final ReceivePort _fromMainPort = ReceivePort();
  final bool _hasInjectedBridge;
  final int _lookaheadDepth;
  final Duration _idleUnloadTimeout;
  final int _memoryPressureCooldownUtterances;

  TtsEngineBridge? _engineBridge;
  RootIsolateToken? _rootIsolateToken;
  List<SentenceChunk> _sentences = const [];
  int _currentIndex = 0;
  TtsState _state = const TtsState();

  String? _activeVoiceId;
  TtsEngineType? _activeEngineType;
  Future<void>? _initializingBridgeFuture;
  String? _initializingVoiceId;
  TtsEngineType? _initializingEngineType;
  String? _lastInitError;

  int _playbackGeneration = 0;
  int _lookaheadGeneration = 0;
  int? _synthesizingIndex;
  Future<void>? _activeSynthesisFuture;
  int _activePreviewRequestId = 0;
  int _previewInvalidationEpoch = 0;
  bool _isPreviewActive = false;
  int _memoryPressureCooldownRemaining = 0;
  final Set<int> _dispatchedIndices = {};
  final TtsTelemetryTracker _telemetry = TtsTelemetryTracker();
  final TtsAccelerationGuard _accelerationGuard;
  TtsAccelerationMode _accelerationMode = TtsAccelerationMode.auto;
  RecoveredInflightEpCrash? _recoveredCrash;
  bool _hasRecoveredCrashCheck = false;
  TtsTelemetrySnapshot _lastTelemetry = const TtsTelemetrySnapshot();
  Timer? _idleUnloadTimer;
  Future<void>? _unloadingBridgeFuture;

  int get _effectiveLookaheadDepth =>
      _memoryPressureCooldownRemaining > 0 ? 0 : _lookaheadDepth;

  /// Entry point called by [Isolate.spawn].
  static void entryPoint(SendPort mainSendPort) {
    final worker = TtsIsolateWorker(mainSendPort);
    worker._init();
  }

  /// Entry point factory for testing with a custom [TtsEngineBridge],
  /// optional [lookaheadDepth], [idleUnloadTimeout],
  /// [memoryPressureCooldownUtterances], and [accelerationGuard].
  static void Function(SendPort) entryPointWithBridge(
    TtsEngineBridge Function() createBridge, {
    int? lookaheadDepth,
    Duration? idleUnloadTimeout,
    int? memoryPressureCooldownUtterances,
    TtsAccelerationGuard? Function()? createGuard,
  }) {
    return (SendPort mainSendPort) {
      final worker = TtsIsolateWorker(
        mainSendPort,
        createBridge(),
        lookaheadDepth,
        idleUnloadTimeout,
        memoryPressureCooldownUtterances,
        createGuard?.call(),
      );
      worker._init();
    };
  }

  /// Dispatches [command] directly without spawning a secondary isolate.
  @visibleForTesting
  void handleCommandForTesting(TtsCommand command) => _handleCommand(command);

  void _init() {
    AppLogger.setIsolateForwarder((level, message, error, stackTrace, tag) {
      _toMainPort.send(
        TtsWorkerLogEvent(
          levelName: level.name,
          message: message,
          tag: tag,
          error: error?.toString(),
          stackTrace: stackTrace?.toString(),
        ),
      );
    });
    _toMainPort.send(IsolateReadyEvent(_fromMainPort.sendPort));

    _fromMainPort.listen((message) {
      if (message is TtsCommand) {
        _handleCommand(message);
      }
    });
  }

  void _invalidatePreview() {
    _previewInvalidationEpoch++;
    _isPreviewActive = false;
  }

  void _invalidateLookahead([int? clientGeneration]) {
    if (clientGeneration != null) {
      _playbackGeneration = clientGeneration;
    } else {
      _playbackGeneration++;
    }
    _lookaheadGeneration++;
    _synthesizingIndex = null;
    _dispatchedIndices.clear();
  }

  Future<void> _startTrackedSynthesis(Future<void> Function() task) {
    final prev = _activeSynthesisFuture;
    late final Future<void> current;
    current = () async {
      if (prev != null) {
        try {
          await prev;
        } catch (_) {}
      }
      await task();
    }();
    _activeSynthesisFuture = current;
    current.whenComplete(() {
      if (identical(_activeSynthesisFuture, current)) {
        _activeSynthesisFuture = null;
        if (_state.isPlaying && _synthesizingIndex == null) {
          _pumpLookahead();
        }
      }
    });
    return current;
  }

  void _handleCommand(TtsCommand command) {
    switch (command) {
      case InitIsolateCommand(
        :final rootIsolateToken,
        :final accelerationMode,
      ):
        _rootIsolateToken = rootIsolateToken;
        if (accelerationMode != null) {
          _accelerationMode = accelerationMode;
        }
        if (rootIsolateToken != null) {
          try {
            BackgroundIsolateBinaryMessenger.ensureInitialized(
              rootIsolateToken,
            );
          } catch (_) {}
        }
        if (!_hasInjectedBridge && _accelerationGuard.isPersistenceEnabled) {
          unawaited(_ensureCrashRecoveryChecked());
        }

      case ConfigureVoiceCommand(
        :final voice,
        :final rootIsolateToken,
        :final initializeImmediately,
        :final generation,
        :final accelerationMode,
      ):
        _cancelIdleUnloadTimer();
        if (rootIsolateToken != null) {
          _rootIsolateToken = rootIsolateToken;
        }
        if (accelerationMode != null) {
          _accelerationMode = accelerationMode;
        }
        _invalidateLookahead(generation);
        _configureVoice(voice, initializeImmediately: initializeImmediately);

      case ConfigureAccelerationCommand(:final mode, :final generation):
        _cancelIdleUnloadTimer();
        _invalidateLookahead(generation);
        unawaited(_configureAccelerationMode(mode));

      case ResetEpBlacklistCommand():
        unawaited(_resetEpBlacklist());

      case LoadTextCommand(
        :final text,
        :final startSentenceIndex,
        :final generation,
      ):
        _cancelIdleUnloadTimer();
        AppLogger.d(
          '[TTS Worker] LoadTextCommand received with ${text.length} chars (startSentenceIndex: $startSentenceIndex)',
        );
        _loadText(text, startSentenceIndex, generation: generation);

      case LoadChunksCommand(
        :final chunks,
        :final startSentenceIndex,
        :final generation,
      ):
        _cancelIdleUnloadTimer();
        AppLogger.d(
          '[TTS Worker] LoadChunksCommand received with ${chunks.length} chunks (startSentenceIndex: $startSentenceIndex)',
        );
        _loadChunks(chunks, startSentenceIndex, generation: generation);

      case PlayCommand(:final generation):
        _cancelIdleUnloadTimer();
        if (generation != null && generation != _playbackGeneration) {
          _playbackGeneration = generation;
        }
        AppLogger.d(
          '[TTS Worker] PlayCommand received (sentences: ${_sentences.length}, currentIndex: $_currentIndex)',
        );
        _play();

      case PauseCommand(:final generation):
        _cancelIdleUnloadTimer();
        if (generation != null && generation > _playbackGeneration) {
          _playbackGeneration = generation;
        }
        _pause();

      case PauseAtSentenceCommand(:final sentenceIndex, :final generation):
        _cancelIdleUnloadTimer();
        _pauseAtSentence(sentenceIndex, generation: generation);

      case StopCommand(:final generation):
        _stop(generation: generation);

      case NextSentenceCommand(:final generation):
        _cancelIdleUnloadTimer();
        _nextSentence(generation: generation);

      case PreviousSentenceCommand(:final generation):
        _cancelIdleUnloadTimer();
        _previousSentence(generation: generation);

      case SeekSentenceCommand(:final sentenceIndex, :final generation):
        _cancelIdleUnloadTimer();
        _seekSentence(sentenceIndex, generation: generation);

      case SetRateCommand(:final rate, :final generation):
        _invalidateLookahead(generation);
        _state = _state.copyWith(speechRate: rate);
        _emitState();
        if (_state.isPlaying) {
          _pumpLookahead();
        }

      case SetPitchCommand(:final pitch, :final generation):
        _invalidateLookahead(generation);
        _state = _state.copyWith(pitch: pitch);
        _emitState();
        if (_state.isPlaying) {
          _pumpLookahead();
        }

      case UtteranceCompletedCommand(
        :final alreadyPlaying,
        :final nextIndex,
        :final generation,
      ):
        if (generation != null && generation != _playbackGeneration) {
          return;
        }
        _onUtteranceCompleted(
          alreadyPlaying: alreadyPlaying,
          nextIndex: nextIndex,
        );

      case UnloadEngineCommand(:final generation):
        _cancelIdleUnloadTimer();
        if (generation != null && generation > _playbackGeneration) {
          _playbackGeneration = generation;
        }
        if (!_state.isPlaying) {
          _lookaheadGeneration++;
          _synthesizingIndex = null;
          _dispatchedIndices.clear();
          unawaited(
            _unloadEngineSession(
              expectedStates: const {
                TtsPlaybackState.paused,
                TtsPlaybackState.stopped,
                TtsPlaybackState.completed,
              },
            ),
          );
        }

      case MemoryPressureCommand(:final isPlaying):
        if (isPlaying || _state.isPlaying) {
          _handleMemoryPressureWhilePlaying();
        } else {
          _cancelIdleUnloadTimer();
          _invalidatePreview();
          _lookaheadGeneration++;
          _synthesizingIndex = null;
          _dispatchedIndices.clear();
          unawaited(
            _unloadEngineSession(
              expectedStates: const {
                TtsPlaybackState.paused,
                TtsPlaybackState.stopped,
                TtsPlaybackState.completed,
              },
            ),
          );
        }

      case PreviewVoiceCommand():
        unawaited(_handlePreviewVoice(command));

      case CancelPreviewCommand(:final requestId, :final unloadIfNonActive):
        _handleCancelPreview(
          requestId: requestId,
          unloadIfNonActive: unloadIfNonActive,
        );

      case DisposeCommand():
        AppLogger.setIsolateForwarder(null);
        _cancelIdleUnloadTimer();
        _invalidatePreview();
        _invalidateLookahead();
        _activeVoiceId = null;
        _activeEngineType = null;
        _initializingBridgeFuture = null;
        _initializingVoiceId = null;
        _initializingEngineType = null;
        _engineBridge?.dispose();
        _engineBridge = null;
        _fromMainPort.close();
    }
  }

  TtsVoiceModel? _configuredVoice;

  Future<void> _configureVoice(
    TtsVoiceModel? voice, {
    bool initializeImmediately = false,
  }) async {
    _invalidatePreview();
    AppLogger.d(
      '>>> [TTS ISOLATE] _configureVoice called (voice: ${voice?.name}, engine: ${voice?.engineType}) <<<',
    );
    if (voice == null) {
      _activeVoiceId = null;
      _activeEngineType = null;
      _initializingBridgeFuture = null;
      _initializingVoiceId = null;
      _initializingEngineType = null;
      await _engineBridge?.stop();
      _engineBridge?.dispose();
      _engineBridge = null;
      _configuredVoice = null;
      _state = _state.copyWith(
        clearActiveVoice: true,
        hasInstalledModels: false,
      );
      _emitState();
      return;
    }

    if (_configuredVoice?.id == voice.id &&
        _configuredVoice?.engineType == voice.engineType) {
      if (initializeImmediately &&
          (_engineBridge == null || !_engineBridge!.isInitialized)) {
        await _initializeEngineBridge(voice);
      }
      return;
    }

    _configuredVoice = voice;
    _state = _state.copyWith(activeVoice: voice, hasInstalledModels: true);
    _emitState();

    if (initializeImmediately || _state.isPlaying) {
      final configGen = _playbackGeneration;
      await _initializeEngineBridge(voice);
      if (_state.isPlaying && _playbackGeneration == configGen) {
        await _play();
      }
    }
  }

  Future<void> _initializeEngineBridge(TtsVoiceModel voice) async {
    if (_unloadingBridgeFuture != null) {
      await _unloadingBridgeFuture;
    }
    if (_initializingBridgeFuture != null) {
      if (_initializingVoiceId == voice.id &&
          _initializingEngineType == voice.engineType) {
        await _initializingBridgeFuture;
        return;
      }
      await _initializingBridgeFuture;
    }
    if (_engineBridge != null &&
        _engineBridge!.isInitialized &&
        _activeVoiceId == voice.id &&
        _activeEngineType == voice.engineType) {
      return;
    }

    _initializingVoiceId = voice.id;
    _initializingEngineType = voice.engineType;
    final future = _doInitializeEngineBridge(voice);
    _initializingBridgeFuture = future;
    try {
      await future;
    } finally {
      if (identical(_initializingBridgeFuture, future)) {
        _initializingBridgeFuture = null;
        _initializingVoiceId = null;
        _initializingEngineType = null;
      }
    }
  }

  Future<void> _ensureCrashRecoveryChecked() async {
    if (_hasRecoveredCrashCheck) return;
    _hasRecoveredCrashCheck = true;
    final recovered = await _accelerationGuard.recoverCrashedInflightEp();
    if (recovered != null) {
      _recoveredCrash = recovered;
      AppLogger.w(
        '[TTS Worker] Recovered from native EP crash on ${recovered.engine.name}/${recovered.epName} during ${recovered.stage}; blacklisted and falling back to CPU.',
      );
    }
  }

  Future<void> _configureAccelerationMode(TtsAccelerationMode mode) async {
    if (_accelerationMode == mode) return;
    _accelerationMode = mode;
    _telemetry.reset();
    _emitBackendTelemetrySnapshot();

    final configuredVoice = _configuredVoice;
    if (_hasInjectedBridge || _engineBridge == null || configuredVoice == null) {
      return;
    }

    final wasPlaying = _state.isPlaying;
    final configGen = _playbackGeneration;
    await _unloadEngineSession(
      expectedStates: {
        TtsPlaybackState.playing,
        TtsPlaybackState.paused,
        TtsPlaybackState.stopped,
        TtsPlaybackState.completed,
      },
      reason: 'acceleration mode change (${mode.name})',
    );
    if (wasPlaying && _playbackGeneration == configGen) {
      await _initializeEngineBridge(configuredVoice);
      if (_state.isPlaying && _playbackGeneration == configGen) {
        await _play();
      }
    }
  }

  Future<void> _resetEpBlacklist() async {
    await _accelerationGuard.clearBlacklist();
    _recoveredCrash = null;
    _telemetry.reset();
    _emitBackendTelemetrySnapshot(clearFallbackReason: true);

    final configuredVoice = _configuredVoice;
    if (_hasInjectedBridge ||
        _engineBridge == null ||
        configuredVoice == null ||
        _state.isPlaying) {
      return;
    }
    await _unloadEngineSession(
      expectedStates: const {
        TtsPlaybackState.paused,
        TtsPlaybackState.stopped,
        TtsPlaybackState.completed,
      },
      reason: 'blacklist reset',
    );
  }

  ({
    String activeProvider,
    int sessionInitMs,
    int intraOpThreads,
    int interOpThreads,
    String? fallbackReason,
    bool hasBlacklistedEp,
    List<String> blacklistedEps,
  })
  _readBridgeTelemetryMetadata() {
    final bridge = _engineBridge;
    final recoveredNote = _recoveredCrash != null
        ? 'Recovered native crash on ${_recoveredCrash!.epName}; using CPU'
        : null;
    final guardLabels = _accelerationGuard.listBlacklistedEpLabelsSync();
    if (bridge is KokoroEngineBridge) {
      final merged = <String>{...guardLabels, ...bridge.blacklistedEps}.toList()
        ..sort();
      return (
        activeProvider: bridge.activeProvider,
        sessionInitMs: bridge.sessionInitMs,
        intraOpThreads: bridge.intraOpThreads,
        interOpThreads: bridge.interOpThreads,
        fallbackReason: bridge.fallbackReason ?? recoveredNote,
        hasBlacklistedEp:
            bridge.hasBlacklistedEp ||
            _accelerationGuard.hasAnyBlacklistedEntriesSync(),
        blacklistedEps: List<String>.unmodifiable(merged),
      );
    }
    if (bridge is PiperEngineBridge) {
      final merged = <String>{...guardLabels, ...bridge.blacklistedEps}.toList()
        ..sort();
      return (
        activeProvider: bridge.activeProvider,
        sessionInitMs: bridge.sessionInitMs,
        intraOpThreads: bridge.intraOpThreads,
        interOpThreads: bridge.interOpThreads,
        fallbackReason: bridge.fallbackReason ?? recoveredNote,
        hasBlacklistedEp:
            bridge.hasBlacklistedEp ||
            _accelerationGuard.hasAnyBlacklistedEntriesSync(),
        blacklistedEps: List<String>.unmodifiable(merged),
      );
    }
    return (
      activeProvider: 'CPU',
      sessionInitMs: 0,
      intraOpThreads: 0,
      interOpThreads: 0,
      fallbackReason: recoveredNote,
      hasBlacklistedEp: _accelerationGuard.hasAnyBlacklistedEntriesSync(),
      blacklistedEps: guardLabels,
    );
  }

  void _emitBackendTelemetrySnapshot({bool clearFallbackReason = false}) {
    final meta = _readBridgeTelemetryMetadata();
    final snapshot = _lastTelemetry.copyWith(
      ttfaMs: 0,
      lastSynthesisMs: 0,
      lastAudioDurationMs: 0,
      rtf: 0.0,
      medianRtf: 0.0,
      engineType: _activeEngineType ?? _configuredVoice?.engineType,
      requestedMode: _accelerationMode,
      activeProvider: meta.activeProvider,
      sessionInitMs: meta.sessionInitMs,
      intraOpThreads: meta.intraOpThreads,
      interOpThreads: meta.interOpThreads,
      fallbackReason: clearFallbackReason ? null : meta.fallbackReason,
      clearFallbackReason: clearFallbackReason || meta.fallbackReason == null,
      hasBlacklistedEp: meta.hasBlacklistedEp,
      blacklistedEps: meta.blacklistedEps,
    );
    _lastTelemetry = snapshot;
    _toMainPort.send(
      TtsTelemetryEvent(snapshot, generation: _playbackGeneration),
    );
  }

  Future<void> _doInitializeEngineBridge(TtsVoiceModel voice) async {
    _activeVoiceId = voice.id;
    _activeEngineType = voice.engineType;
    _lastInitError = null;
    _telemetry.reset();

    try {
      await _ensureCrashRecoveryChecked();
      if (!_hasInjectedBridge) {
        if (_engineBridge != null) {
          await _engineBridge!.stop();
          final pendingSynth = _activeSynthesisFuture;
          if (pendingSynth != null) {
            try {
              await pendingSynth;
            } catch (_) {}
          }
          await _engineBridge!.dispose();
          _engineBridge = null;
        }
        _engineBridge ??= createEngineBridge(
          voice.engineType,
          accelerationGuard: _accelerationGuard,
          accelerationMode: _accelerationMode,
        );
      }
      AppLogger.d(
        '>>> [TTS ISOLATE] Created engine bridge: ${_engineBridge.runtimeType} <<<',
      );
      await _engineBridge!.initialize(
        voice: voice,
        rootIsolateToken: _rootIsolateToken,
      );
      _emitBackendTelemetrySnapshot();
      final meta = _readBridgeTelemetryMetadata();
      AppLogger.i(
        '>>> [TTS ISOLATE] Session ready: engine=${voice.engineType.name}, ep=${meta.activeProvider}, mode=${_accelerationMode.name}, initMs=${meta.sessionInitMs}, intra=${meta.intraOpThreads}, inter=${meta.interOpThreads}${meta.fallbackReason != null ? ', fallback=${meta.fallbackReason}' : ''} <<<',
      );
    } catch (e, st) {
      _activeVoiceId = null;
      _activeEngineType = null;
      _lastInitError = e.toString();
      AppLogger.e(
        '>>> [TTS ISOLATE] Engine bridge initialization FAILED: $e <<<',
        e,
        st,
      );
    }
  }

  void _loadText(String rawText, int startSentenceIndex, {int? generation}) {
    final chunks = TtsTextNormalizer.splitIntoSentences(rawText);
    _loadChunks(chunks, startSentenceIndex, generation: generation);
  }

  void _loadChunks(
    List<SentenceChunk> chunks,
    int startSentenceIndex, {
    int? generation,
  }) {
    _invalidateLookahead(generation);
    _engineBridge?.stop();
    _sentences = chunks;

    _currentIndex = _sentences.isEmpty
        ? 0
        : startSentenceIndex.clamp(0, _sentences.length - 1);

    final currentChunk = _sentences.isNotEmpty
        ? _sentences[_currentIndex]
        : null;

    _state = _state.copyWith(
      playbackState: TtsPlaybackState.stopped,
      currentSentenceIndex: _currentIndex,
      totalSentences: _sentences.length,
      currentSentenceText: currentChunk?.text ?? '',
      currentSentenceStartAnchor: currentChunk?.startAnchor,
      currentSentenceEndAnchor: currentChunk?.endAnchor,
      clearSentenceAnchors: currentChunk?.startAnchor == null,
    );

    _emitState();
  }

  Future<void> _play() async {
    _invalidatePreview();
    if (_sentences.isEmpty) {
      AppLogger.w('[TTS Worker] Play aborted: sentences list is empty.');
      return;
    }

    if (_currentIndex >= _sentences.length) {
      _stop();
      return;
    }

    final voiceToUse = _configuredVoice ?? _state.activeVoice;
    if (_engineBridge == null && voiceToUse == null) {
      AppLogger.w(
        '>>> [TTS ISOLATE] Play aborted: no engine bridge and no active voice <<<',
      );
      _toMainPort.send(const TtsErrorEvent('No TTS engine downloaded.'));
      return;
    }

    if (voiceToUse != null &&
        (_engineBridge == null ||
            !_engineBridge!.isInitialized ||
            _activeVoiceId != voiceToUse.id ||
            _activeEngineType != voiceToUse.engineType)) {
      await _initializeEngineBridge(voiceToUse);
    }

    if (_engineBridge == null || !_engineBridge!.isInitialized) {
      final detail = _lastInitError;
      final message = (detail != null && detail.isNotEmpty)
          ? 'Failed to initialize TTS engine: $detail'
          : 'Failed to initialize TTS engine.';
      _toMainPort.send(TtsErrorEvent(message));
      return;
    }

    final currentSentence = _sentences[_currentIndex];
    var cleanSentenceText = TtsTextNormalizer.filterPlaceholdersAndTags(
      currentSentence.text,
    );
    cleanSentenceText = cleanSentenceText
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleanSentenceText.isEmpty ||
        !TtsTextNormalizer.hasAlphanumeric(cleanSentenceText)) {
      _onUtteranceCompleted(alreadyPlaying: true);
      return;
    }

    AppLogger.d(
      '>>> [TTS ISOLATE] Received synthesis command for: "${currentSentence.text}" (engine=${_engineBridge?.runtimeType}, index=${_currentIndex + 1}/${_sentences.length}) <<<',
    );

    _telemetry.startTtfaTimer();
    final activeGen = _playbackGeneration;

    _state = _state.copyWith(
      playbackState: TtsPlaybackState.playing,
      currentSentenceIndex: _currentIndex,
      totalSentences: _sentences.length,
      currentSentenceText: currentSentence.text,
      currentSentenceStartAnchor: currentSentence.startAnchor,
      currentSentenceEndAnchor: currentSentence.endAnchor,
      clearSentenceAnchors: currentSentence.startAnchor == null,
    );
    _emitState();

    _toMainPort.send(
      SpeakChunkEvent(
        sentenceIndex: _currentIndex,
        text: currentSentence.text,
        generation: activeGen,
      ),
    );

    // If this sentence was already dispatched or is currently synthesizing, never double-synthesize
    if (_dispatchedIndices.contains(_currentIndex) ||
        _synthesizingIndex == _currentIndex) {
      _pumpLookahead();
      return;
    }

    if (_engineBridge != null) {
      final targetIndex = _currentIndex;
      _synthesizingIndex = targetIndex;
      final synthWatch = Stopwatch()..start();
      var didCallOnDone = false;
      final bridge = _engineBridge!;
      await _startTrackedSynthesis(() async {
        if (_playbackGeneration != activeGen || !_state.isPlaying) {
          if (_synthesizingIndex == targetIndex) {
            _synthesizingIndex = null;
          }
          return;
        }
        try {
          await bridge.speak(
            currentSentence.text,
            rate: _state.speechRate,
            pitch: _state.pitch,
            isCancelled: () =>
                _playbackGeneration != activeGen || !_state.isPlaying,
            onDone: () {
              didCallOnDone = true;
            },
            onAudioBytes: (wavBytes, durationMs) {
              if (_playbackGeneration != activeGen) return;
              if (_synthesizingIndex == targetIndex) {
                _synthesizingIndex = null;
              }
              _dispatchedIndices.add(targetIndex);
              synthWatch.stop();
              _emitTelemetry(
                synthesisMs: synthWatch.elapsedMilliseconds,
                audioDurationMs: durationMs,
                isFirstAudio: true,
              );
              AppLogger.d(
                '>>> [TTS ISOLATE] onAudioBytes: ${wavBytes.length} bytes, ${durationMs}ms for sentence index $targetIndex <<<',
              );
              _toMainPort.send(
                PlayAudioBytesEvent(
                  sentenceIndex: targetIndex,
                  transferableWav: TransferableTypedData.fromList([wavBytes]),
                  durationMs: durationMs,
                  sentenceText: currentSentence.text,
                  startAnchor: currentSentence.startAnchor,
                  endAnchor: currentSentence.endAnchor,
                  generation: activeGen,
                ),
              );
              _pumpLookahead();
            },
          );
          if (_playbackGeneration == activeGen &&
              _state.isPlaying &&
              !didCallOnDone &&
              !_dispatchedIndices.contains(targetIndex)) {
            if (_synthesizingIndex == targetIndex) {
              _synthesizingIndex = null;
            }
            _state = _state.copyWith(playbackState: TtsPlaybackState.stopped);
            AppLogger.w('[TTS Worker] TTS synthesis produced no audio.');
            _toMainPort.send(
              const TtsErrorEvent('TTS synthesis produced no audio.'),
            );
          }
        } catch (e, st) {
          if (_playbackGeneration == activeGen) {
            if (_synthesizingIndex == targetIndex) {
              _synthesizingIndex = null;
            }
            _state = _state.copyWith(playbackState: TtsPlaybackState.stopped);
            AppLogger.e(
              '>>> [TTS ISOLATE] ERROR in _engineBridge.speak(): $e <<<',
              e,
              st,
            );
            _toMainPort.send(TtsErrorEvent('TTS synthesis failed: $e'));
          }
        }
      });
    } else {
      AppLogger.w(
        '>>> [TTS ISOLATE] _engineBridge is null, no synthesis performed <<<',
      );
    }
  }

  /// Pumps the lookahead window up to [_effectiveLookaheadDepth] chunks ahead of [_currentIndex].
  ///
  /// Strictly serialized via [_activeSynthesisFuture] so two native synthesis
  /// calls never overlap. Each chunk is synthesized and dispatched to the main
  /// thread **at most once** per generation.
  void _pumpLookahead() {
    if (!_state.isPlaying || _engineBridge == null) return;
    if (_synthesizingIndex != null || _activeSynthesisFuture != null) return;
    final depth = _effectiveLookaheadDepth;
    if (depth <= 0) return;

    int? targetIndex;
    final maxTarget = (_currentIndex + depth).clamp(
      0,
      _sentences.length - 1,
    );
    for (var idx = _currentIndex + 1; idx <= maxTarget; idx++) {
      if (!_dispatchedIndices.contains(idx)) {
        targetIndex = idx;
        break;
      }
    }
    if (targetIndex == null) return;

    final nextIndex = targetIndex;
    _synthesizingIndex = nextIndex;
    final activeGen = _playbackGeneration;
    final activeLookaheadGen = _lookaheadGeneration;
    final nextSentence = _sentences[nextIndex];
    final synthWatch = Stopwatch()..start();
    final bridge = _engineBridge!;

    AppLogger.d(
      '>>> [TTS ISOLATE] Lookahead: Pre-buffering sentence [${nextIndex + 1}/${_sentences.length}]: "${nextSentence.text}" <<<',
    );

    unawaited(
      _startTrackedSynthesis(() async {
        if (_playbackGeneration != activeGen ||
            _lookaheadGeneration != activeLookaheadGen ||
            !_state.isPlaying) {
          if (_synthesizingIndex == nextIndex) {
            _synthesizingIndex = null;
          }
          return;
        }
        try {
          await bridge.speak(
            nextSentence.text,
            rate: _state.speechRate,
            pitch: _state.pitch,
            isCancelled: () =>
                _playbackGeneration != activeGen ||
                _lookaheadGeneration != activeLookaheadGen ||
                !_state.isPlaying,
            onDone: () {},
            onAudioBytes: (wavBytes, durationMs) {
              if (_playbackGeneration != activeGen ||
                  _lookaheadGeneration != activeLookaheadGen) {
                return;
              }
              if (_synthesizingIndex == nextIndex) {
                _synthesizingIndex = null;
              }
              _dispatchedIndices.add(nextIndex);
              synthWatch.stop();
              _emitTelemetry(
                synthesisMs: synthWatch.elapsedMilliseconds,
                audioDurationMs: durationMs,
                isFirstAudio: false,
              );

              AppLogger.d(
                '>>> [TTS ISOLATE] Lookahead: Pre-buffering COMPLETE for sentence [${nextIndex + 1}/${_sentences.length}] (${wavBytes.length} bytes, ${durationMs}ms) <<<',
              );

              final transferable = TransferableTypedData.fromList([wavBytes]);
              if (_currentIndex == nextIndex) {
                _toMainPort.send(
                  PlayAudioBytesEvent(
                    sentenceIndex: nextIndex,
                    transferableWav: transferable,
                    durationMs: durationMs,
                    sentenceText: nextSentence.text,
                    startAnchor: nextSentence.startAnchor,
                    endAnchor: nextSentence.endAnchor,
                    generation: activeGen,
                  ),
                );
              } else {
                _toMainPort.send(
                  PrebufferedAudioBytesEvent(
                    sentenceIndex: nextIndex,
                    transferableWav: transferable,
                    durationMs: durationMs,
                    sentenceText: nextSentence.text,
                    startAnchor: nextSentence.startAnchor,
                    endAnchor: nextSentence.endAnchor,
                    generation: activeGen,
                  ),
                );
              }

              _pumpLookahead();
            },
          );
        } catch (e, st) {
          if (_playbackGeneration == activeGen &&
              _lookaheadGeneration == activeLookaheadGen) {
            if (_synthesizingIndex == nextIndex) {
              _synthesizingIndex = null;
            }
            AppLogger.w(
              '>>> [TTS ISOLATE] Lookahead pre-buffering error: $e <<<',
              e,
              st,
            );
          }
        }
      }),
    );
  }

  void _handleMemoryPressureWhilePlaying() {
    AppLogger.w(
      '>>> [TTS ISOLATE] Memory pressure during playback; evicting lookahead and capping depth to 0 for $_memoryPressureCooldownUtterances utterance(s) <<<',
    );
    _lookaheadGeneration++;
    _dispatchedIndices.removeWhere((idx) => idx > _currentIndex);
    _memoryPressureCooldownRemaining = _memoryPressureCooldownUtterances;
    if (_synthesizingIndex != null && _synthesizingIndex! > _currentIndex) {
      _synthesizingIndex = null;
      _engineBridge?.stop();
    }
  }

  void _emitTelemetry({
    required int synthesisMs,
    required int audioDurationMs,
    required bool isFirstAudio,
  }) {
    final ttfaMs = isFirstAudio
        ? _telemetry.stopTtfaTimer()
        : _telemetry.lastTtfaMs;
    final rtf = TtsTelemetryTracker.computeRtf(
      synthesisMs: synthesisMs,
      audioDurationMs: audioDurationMs,
    );
    _telemetry.recordRtf(rtf);
    final meta = _readBridgeTelemetryMetadata();
    final snapshot = TtsTelemetrySnapshot(
      ttfaMs: ttfaMs,
      lastSynthesisMs: synthesisMs,
      lastAudioDurationMs: audioDurationMs,
      rtf: rtf,
      medianRtf: _telemetry.medianRtf,
      underrunCount: _telemetry.underrunCount,
      ringBufferDepth: (_dispatchedIndices
          .where((i) => i > _currentIndex)
          .length),
      engineType: _activeEngineType ?? _configuredVoice?.engineType,
      requestedMode: _accelerationMode,
      activeProvider: meta.activeProvider,
      sessionInitMs: meta.sessionInitMs,
      intraOpThreads: meta.intraOpThreads,
      interOpThreads: meta.interOpThreads,
      fallbackReason: meta.fallbackReason,
      hasBlacklistedEp: meta.hasBlacklistedEp,
      blacklistedEps: meta.blacklistedEps,
    );
    _lastTelemetry = snapshot;
    _toMainPort.send(
      TtsTelemetryEvent(
        snapshot,
        generation: _playbackGeneration,
      ),
    );
  }

  void _pause() {
    _engineBridge?.pause();
    _state = _state.copyWith(playbackState: TtsPlaybackState.paused);
    _emitState();
    _toMainPort.send(PauseAudioEvent(generation: _playbackGeneration));
    _scheduleIdleUnloadTimer();
  }

  void _pauseAtSentence(int sentenceIndex, {int? generation}) {
    _invalidateLookahead(generation);
    _engineBridge?.stop();
    if (_sentences.isEmpty) {
      _state = _state.copyWith(playbackState: TtsPlaybackState.paused);
      _emitState();
      _scheduleIdleUnloadTimer();
      return;
    }
    _currentIndex = sentenceIndex.clamp(0, _sentences.length - 1);
    final chunk = _sentences[_currentIndex];
    _state = _state.copyWith(
      playbackState: TtsPlaybackState.paused,
      currentSentenceIndex: _currentIndex,
      totalSentences: _sentences.length,
      currentSentenceText: chunk.text,
      currentSentenceStartAnchor: chunk.startAnchor,
      currentSentenceEndAnchor: chunk.endAnchor,
      clearSentenceAnchors: chunk.startAnchor == null,
    );
    _emitState();
    _scheduleIdleUnloadTimer();
  }

  void _cancelIdleUnloadTimer() {
    _idleUnloadTimer?.cancel();
    _idleUnloadTimer = null;
  }

  void _scheduleIdleUnloadTimer() {
    _cancelIdleUnloadTimer();
    if (_state.isPlaying || _isPreviewActive) return;
    if (_engineBridge == null &&
        _initializingBridgeFuture == null &&
        _activeSynthesisFuture == null) {
      return;
    }
    _idleUnloadTimer = Timer(_idleUnloadTimeout, () {
      _idleUnloadTimer = null;
      unawaited(
        _unloadEngineSession(
          expectedStates: const {
            TtsPlaybackState.paused,
            TtsPlaybackState.stopped,
            TtsPlaybackState.completed,
          },
          reason: 'idle timeout (${_idleUnloadTimeout.inMilliseconds}ms)',
        ),
      );
    });
  }

  Future<void> _unloadEngineSession({
    required Set<TtsPlaybackState> expectedStates,
    String reason = 'explicit unload',
  }) async {
    if (_unloadingBridgeFuture != null) {
      return _unloadingBridgeFuture!;
    }
    if (!expectedStates.contains(_state.playbackState)) return;

    final unloadFuture = () async {
      if (_synthesizingIndex != null || _activeSynthesisFuture != null) {
        await _engineBridge?.stop();
      }
      final pendingSynth = _activeSynthesisFuture;
      if (pendingSynth != null) {
        try {
          await pendingSynth;
        } catch (_) {}
      }
      final pendingInit = _initializingBridgeFuture;
      if (pendingInit != null) {
        try {
          await pendingInit;
        } catch (_) {}
      }
      if (!expectedStates.contains(_state.playbackState)) {
        return;
      }

      _dispatchedIndices.clear();
      _synthesizingIndex = null;

      final bridge = _engineBridge;
      if (bridge == null || !bridge.isInitialized) return;

      AppLogger.d(
        '>>> [TTS ISOLATE] Unloading TTS engine session ($reason) <<<',
      );

      if (!_hasInjectedBridge) {
        _engineBridge = null;
      }
      _activeVoiceId = null;
      _activeEngineType = null;

      try {
        await bridge.dispose();
      } catch (e, st) {
        AppLogger.w(
          '>>> [TTS ISOLATE] Error unloading TTS session: $e <<<',
          e,
          st,
        );
      }
      _toMainPort.send(
        EngineSessionUnloadedEvent(generation: _playbackGeneration),
      );
    }();

    _unloadingBridgeFuture = unloadFuture;
    try {
      await unloadFuture;
    } finally {
      if (identical(_unloadingBridgeFuture, unloadFuture)) {
        _unloadingBridgeFuture = null;
      }
    }
  }

  void _stop({int? generation}) {
    _cancelIdleUnloadTimer();
    _invalidateLookahead(generation);
    _engineBridge?.stop();
    _state = _state.copyWith(
      playbackState: TtsPlaybackState.stopped,
    );
    _emitState();
    _toMainPort.send(StopAudioEvent(generation: _playbackGeneration));
    unawaited(
      _unloadEngineSession(
        expectedStates: const {TtsPlaybackState.stopped},
        reason: 'explicit stop',
      ),
    );
  }

  void _nextSentence({int? generation}) {
    if (_sentences.isEmpty) return;

    if (_currentIndex < _sentences.length - 1) {
      _seekSentence(_currentIndex + 1, generation: generation);
    } else if (!_state.isPaused) {
      _stop(generation: generation);
    }
  }

  void _previousSentence({int? generation}) {
    if (_sentences.isEmpty) return;

    if (_currentIndex > 0) {
      _seekSentence(_currentIndex - 1, generation: generation);
    } else {
      _seekSentence(0, generation: generation);
    }
  }

  void _seekSentence(int index, {int? generation}) {
    if (_sentences.isEmpty) return;

    _invalidateLookahead(generation);
    _engineBridge?.stop();
    final wasPlaying = _state.isPlaying;
    final wasPaused = _state.isPaused;
    _currentIndex = index.clamp(0, _sentences.length - 1);
    final chunk = _sentences[_currentIndex];
    final nextPlaybackState = wasPlaying
        ? TtsPlaybackState.playing
        : (wasPaused ? TtsPlaybackState.paused : TtsPlaybackState.stopped);

    _state = _state.copyWith(
      currentSentenceIndex: _currentIndex,
      currentSentenceText: chunk.text,
      currentSentenceStartAnchor: chunk.startAnchor,
      currentSentenceEndAnchor: chunk.endAnchor,
      clearSentenceAnchors: chunk.startAnchor == null,
      playbackState: nextPlaybackState,
    );
    _emitState();

    if (wasPlaying) {
      _play();
    } else if (wasPaused) {
      _scheduleIdleUnloadTimer();
    }
  }

  void _onUtteranceCompleted({bool alreadyPlaying = false, int? nextIndex}) {
    if (_sentences.isEmpty) return;

    final targetIndex = nextIndex ?? (_currentIndex + 1);
    if (targetIndex < _sentences.length) {
      _currentIndex = targetIndex;
      _dispatchedIndices.removeWhere((idx) => idx < _currentIndex);
      if (_memoryPressureCooldownRemaining > 0) {
        _memoryPressureCooldownRemaining--;
      }
      final chunk = _sentences[_currentIndex];
      AppLogger.d(
        '[TTS Worker] Utterance completed. Advancing to sentence [${_currentIndex + 1}/${_sentences.length}] (alreadyPlaying: $alreadyPlaying)',
      );

      _state = _state.copyWith(
        playbackState: TtsPlaybackState.playing,
        currentSentenceIndex: _currentIndex,
        totalSentences: _sentences.length,
        currentSentenceText: chunk.text,
        currentSentenceStartAnchor: chunk.startAnchor,
        currentSentenceEndAnchor: chunk.endAnchor,
        clearSentenceAnchors: chunk.startAnchor == null,
      );
      _emitState();

      _toMainPort.send(
        SpeakChunkEvent(
          sentenceIndex: _currentIndex,
          text: chunk.text,
          generation: _playbackGeneration,
        ),
      );

      if (alreadyPlaying ||
          _dispatchedIndices.contains(_currentIndex) ||
          _synthesizingIndex == _currentIndex) {
        _pumpLookahead();
      } else {
        _play();
      }
    } else {
      AppLogger.d(
        '[TTS Worker] Utterance completed. All ${_sentences.length} sentences finished.',
      );
      _state = _state.copyWith(
        playbackState: TtsPlaybackState.completed,
      );
      _emitState();
      _scheduleIdleUnloadTimer();
    }
  }

  void _emitState() {
    _toMainPort.send(
      StateUpdatedEvent(_state, generation: _playbackGeneration),
    );
  }

  bool _isLoadedEngineNonActivePreview() {
    final bridge = _engineBridge;
    if (bridge == null || !bridge.isInitialized) return false;
    final configured = _configuredVoice;
    if (configured == null) return true;
    if (_activeEngineType != configured.engineType) return true;
    if (configured.engineType == TtsEngineType.piper &&
        _activeVoiceId != configured.id) {
      return true;
    }
    return false;
  }

  void _handleCancelPreview({
    required int requestId,
    required bool unloadIfNonActive,
  }) {
    if (requestId >= _activePreviewRequestId) {
      _activePreviewRequestId = requestId;
      _isPreviewActive = false;
      if (!_state.isPlaying) {
        _engineBridge?.stop();
      }
    }
    if (unloadIfNonActive && !_state.isPlaying && _isLoadedEngineNonActivePreview()) {
      unawaited(
        _unloadEngineSession(
          expectedStates: const {
            TtsPlaybackState.paused,
            TtsPlaybackState.stopped,
            TtsPlaybackState.completed,
          },
          reason: 'non-active preview dismissed',
        ),
      );
    }
  }

  Future<void> _handlePreviewVoice(PreviewVoiceCommand command) async {
    _cancelIdleUnloadTimer();
    if (command.rootIsolateToken != null) {
      _rootIsolateToken = command.rootIsolateToken;
    }
    if (command.accelerationMode != null) {
      _accelerationMode = command.accelerationMode!;
    }

    if (command.requestId <= _activePreviewRequestId) {
      return;
    }

    _activePreviewRequestId = command.requestId;
    final epoch = _previewInvalidationEpoch;
    _isPreviewActive = true;

    _lookaheadGeneration++;
    _synthesizingIndex = null;
    _dispatchedIndices.clear();
    _engineBridge?.stop();

    final reqId = command.requestId;
    final voice = command.voice;
    bool isCancelled() =>
        _activePreviewRequestId != reqId ||
        _previewInvalidationEpoch != epoch ||
        _state.isPlaying;

    await _startTrackedSynthesis(() async {
      if (isCancelled()) return;
      try {
        if (_unloadingBridgeFuture != null) {
          await _unloadingBridgeFuture;
        }
        if (isCancelled()) return;
        if (_initializingBridgeFuture != null) {
          await _initializingBridgeFuture;
        }
        if (isCancelled()) return;

        await _ensureCrashRecoveryChecked();
        if (isCancelled()) return;

        final existing = _engineBridge;
        final canReuseKokoro =
            !_hasInjectedBridge &&
            existing is KokoroEngineBridge &&
            !existing.isUsingPiperFallback &&
            existing.isInitialized &&
            voice.engineType == TtsEngineType.kokoro;
        final canReusePiper =
            !_hasInjectedBridge &&
            existing is PiperEngineBridge &&
            existing.isInitialized &&
            _activeVoiceId == voice.id &&
            voice.engineType == TtsEngineType.piper;
        final canReuseInjected =
            _hasInjectedBridge &&
            existing != null &&
            existing.isInitialized &&
            _activeVoiceId == voice.id &&
            _activeEngineType == voice.engineType;

        String? kokoroStyleOverride;
        if (canReuseKokoro) {
          kokoroStyleOverride = voice.voiceStyle ?? 'Default';
        } else if (!canReusePiper && !canReuseInjected) {
          if (!_hasInjectedBridge && existing != null) {
            await existing.stop();
            await existing.dispose();
            _engineBridge = null;
            _activeVoiceId = null;
            _activeEngineType = null;
          }
          if (isCancelled()) return;

          final bridge = _hasInjectedBridge
              ? _engineBridge!
              : createEngineBridge(
                  voice.engineType,
                  accelerationGuard: _accelerationGuard,
                  accelerationMode: _accelerationMode,
                );
          _engineBridge = bridge;
          _activeVoiceId = voice.id;
          _activeEngineType = voice.engineType;

          try {
            if (bridge is KokoroEngineBridge) {
              await bridge.initialize(
                voice: voice,
                rootIsolateToken: _rootIsolateToken,
                allowPiperFallback: false,
              );
            } else {
              await bridge.initialize(
                voice: voice,
                rootIsolateToken: _rootIsolateToken,
              );
            }
            _emitBackendTelemetrySnapshot();
          } catch (e, st) {
            _activeVoiceId = null;
            _activeEngineType = null;
            if (!_hasInjectedBridge) {
              try {
                await bridge.dispose();
              } catch (_) {}
              if (identical(_engineBridge, bridge)) {
                _engineBridge = null;
              }
            }
            AppLogger.e(
              '[TTS Worker] Preview initialization failed for ${voice.id}: $e',
              e,
              st,
            );
            if (!isCancelled()) {
              _toMainPort.send(
                PreviewFailedEvent(
                  requestId: reqId,
                  voiceId: voice.id,
                  errorMessage: 'Failed to initialize ${voice.name}: $e',
                ),
              );
            }
            return;
          }
        }

        if (isCancelled()) return;

        final bridge = _engineBridge;
        if (bridge == null || !bridge.isInitialized) {
          if (!isCancelled()) {
            _toMainPort.send(
              PreviewFailedEvent(
                requestId: reqId,
                voiceId: voice.id,
                errorMessage: 'Preview engine is not initialized.',
              ),
            );
          }
          return;
        }

        var emittedAudio = false;
        if (bridge is KokoroEngineBridge) {
          await bridge.speak(
            command.text,
            rate: command.rate,
            pitch: command.pitch,
            isCancelled: isCancelled,
            voiceStyleOverride: kokoroStyleOverride,
            allowPiperFallback: false,
            onDone: () {},
            onAudioBytes: (wavBytes, durationMs) {
              if (isCancelled()) return;
              emittedAudio = true;
              _toMainPort.send(
                PreviewAudioBytesEvent(
                  requestId: reqId,
                  voiceId: voice.id,
                  transferableWav: TransferableTypedData.fromList([wavBytes]),
                  durationMs: durationMs,
                ),
              );
            },
          );
        } else {
          await bridge.speak(
            command.text,
            rate: command.rate,
            pitch: command.pitch,
            isCancelled: isCancelled,
            onDone: () {},
            onAudioBytes: (wavBytes, durationMs) {
              if (isCancelled()) return;
              emittedAudio = true;
              _toMainPort.send(
                PreviewAudioBytesEvent(
                  requestId: reqId,
                  voiceId: voice.id,
                  transferableWav: TransferableTypedData.fromList([wavBytes]),
                  durationMs: durationMs,
                ),
              );
            },
          );
        }

        if (!emittedAudio && !isCancelled()) {
          _toMainPort.send(
            PreviewFailedEvent(
              requestId: reqId,
              voiceId: voice.id,
              errorMessage: 'Preview synthesis produced no audio.',
            ),
          );
        }
      } catch (e, st) {
        AppLogger.e(
          '[TTS Worker] Preview synthesis failed for ${voice.id}: $e',
          e,
          st,
        );
        if (!isCancelled()) {
          _toMainPort.send(
            PreviewFailedEvent(
              requestId: reqId,
              voiceId: voice.id,
              errorMessage: 'Preview failed: $e',
            ),
          );
        }
      } finally {
        if (_activePreviewRequestId == reqId &&
            _previewInvalidationEpoch == epoch) {
          _isPreviewActive = false;
          if (!_state.isPlaying) {
            _scheduleIdleUnloadTimer();
          }
        }
      }
    });
  }
}
