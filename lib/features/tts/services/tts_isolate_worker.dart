import 'dart:async';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../../core/utils/logger.dart';
import '../models/tts_models.dart';
import 'onnx_thread_profiler.dart';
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
  ]) : _hasInjectedBridge = _engineBridge != null,
       _lookaheadDepth = lookaheadDepth ?? computeLookaheadDepth(),
       _idleUnloadTimeout = idleUnloadTimeout ?? defaultIdleUnloadTimeout;

  static const Duration defaultIdleUnloadTimeout = Duration(minutes: 3);
  static int get defaultLookaheadDepth => computeLookaheadDepth();

  final SendPort _toMainPort;
  final ReceivePort _fromMainPort = ReceivePort();
  final bool _hasInjectedBridge;
  final int _lookaheadDepth;
  final Duration _idleUnloadTimeout;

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
  int? _synthesizingIndex;
  final Set<int> _dispatchedIndices = {};
  final TtsTelemetryTracker _telemetry = TtsTelemetryTracker();
  Timer? _idleUnloadTimer;
  Future<void>? _unloadingBridgeFuture;

  /// Entry point called by [Isolate.spawn].
  static void entryPoint(SendPort mainSendPort) {
    final worker = TtsIsolateWorker(mainSendPort);
    worker._init();
  }

  /// Entry point factory for testing with a custom [TtsEngineBridge],
  /// optional [lookaheadDepth], and optional [idleUnloadTimeout].
  static void Function(SendPort) entryPointWithBridge(
    TtsEngineBridge Function() createBridge, {
    int? lookaheadDepth,
    Duration? idleUnloadTimeout,
  }) {
    return (SendPort mainSendPort) {
      final worker = TtsIsolateWorker(
        mainSendPort,
        createBridge(),
        lookaheadDepth,
        idleUnloadTimeout,
      );
      worker._init();
    };
  }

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

  void _invalidateLookahead([int? clientGeneration]) {
    if (clientGeneration != null) {
      _playbackGeneration = clientGeneration;
    } else {
      _playbackGeneration++;
    }
    _synthesizingIndex = null;
    _dispatchedIndices.clear();
  }

  void _handleCommand(TtsCommand command) {
    switch (command) {
      case InitIsolateCommand(:final rootIsolateToken):
        _rootIsolateToken = rootIsolateToken;
        if (rootIsolateToken != null) {
          try {
            BackgroundIsolateBinaryMessenger.ensureInitialized(
              rootIsolateToken,
            );
          } catch (_) {}
        }

      case ConfigureVoiceCommand(
        :final voice,
        :final rootIsolateToken,
        :final initializeImmediately,
        :final generation,
      ):
        _cancelIdleUnloadTimer();
        if (rootIsolateToken != null) {
          _rootIsolateToken = rootIsolateToken;
        }
        _invalidateLookahead(generation);
        _configureVoice(voice, initializeImmediately: initializeImmediately);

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

      case DisposeCommand():
        AppLogger.setIsolateForwarder(null);
        _cancelIdleUnloadTimer();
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

  Future<void> _doInitializeEngineBridge(TtsVoiceModel voice) async {
    _activeVoiceId = voice.id;
    _activeEngineType = voice.engineType;
    _lastInitError = null;

    try {
      if (!_hasInjectedBridge) {
        if (_engineBridge != null) {
          await _engineBridge!.dispose();
          _engineBridge = null;
        }
        _engineBridge ??= createEngineBridge(voice.engineType);
      }
      AppLogger.d(
        '>>> [TTS ISOLATE] Created engine bridge: ${_engineBridge.runtimeType} <<<',
      );
      await _engineBridge!.initialize(
        voice: voice,
        rootIsolateToken: _rootIsolateToken,
      );
      AppLogger.d(
        '>>> [TTS ISOLATE] Engine bridge initialized successfully <<<',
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
            _activeVoiceId != voiceToUse.id)) {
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
      final synthWatch = kReleaseMode ? null : (Stopwatch()..start());
      var didCallOnDone = false;
      try {
        await _engineBridge!.speak(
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
            synthWatch?.stop();
            _emitTelemetry(
              synthesisMs: synthWatch?.elapsedMilliseconds ?? 0,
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
    } else {
      AppLogger.w(
        '>>> [TTS ISOLATE] _engineBridge is null, no synthesis performed <<<',
      );
    }
  }

  /// Pumps the lookahead window up to [_lookaheadDepth] chunks ahead of [_currentIndex].
  ///
  /// Each chunk is synthesized and dispatched to the main thread **at most once**
  /// per generation, preventing duplicate writes or underrun double-advancement.
  void _pumpLookahead() {
    if (!_state.isPlaying || _engineBridge == null) return;
    if (_synthesizingIndex != null) return;

    int? targetIndex;
    final maxTarget = (_currentIndex + _lookaheadDepth).clamp(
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
    final nextSentence = _sentences[nextIndex];
    final synthWatch = kReleaseMode ? null : (Stopwatch()..start());

    AppLogger.d(
      '>>> [TTS ISOLATE] Lookahead: Pre-buffering sentence [${nextIndex + 1}/${_sentences.length}]: "${nextSentence.text}" <<<',
    );

    _engineBridge!
        .speak(
          nextSentence.text,
          rate: _state.speechRate,
          pitch: _state.pitch,
          isCancelled: () =>
              _playbackGeneration != activeGen || !_state.isPlaying,
          onDone: () {},
          onAudioBytes: (wavBytes, durationMs) {
            if (_playbackGeneration != activeGen) {
              return;
            }
            if (_synthesizingIndex == nextIndex) {
              _synthesizingIndex = null;
            }
            _dispatchedIndices.add(nextIndex);
            synthWatch?.stop();
            _emitTelemetry(
              synthesisMs: synthWatch?.elapsedMilliseconds ?? 0,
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
        )
        .catchError((e, st) {
          if (_playbackGeneration == activeGen) {
            if (_synthesizingIndex == nextIndex) {
              _synthesizingIndex = null;
            }
            AppLogger.w(
              '>>> [TTS ISOLATE] Lookahead pre-buffering error: $e <<<',
              e,
              st,
            );
          }
        });
  }

  void _emitTelemetry({
    required int synthesisMs,
    required int audioDurationMs,
    required bool isFirstAudio,
  }) {
    if (kReleaseMode) return;
    final ttfaMs = isFirstAudio
        ? _telemetry.stopTtfaTimer()
        : _telemetry.lastTtfaMs;
    final rtf = TtsTelemetryTracker.computeRtf(
      synthesisMs: synthesisMs,
      audioDurationMs: audioDurationMs,
    );
    _toMainPort.send(
      TtsTelemetryEvent(
        TtsTelemetrySnapshot(
          ttfaMs: ttfaMs,
          lastSynthesisMs: synthesisMs,
          lastAudioDurationMs: audioDurationMs,
          rtf: rtf,
          underrunCount: _telemetry.underrunCount,
          ringBufferDepth: (_dispatchedIndices
              .where((i) => i > _currentIndex)
              .length),
        ),
        generation: _playbackGeneration,
      ),
    );
  }

  void _pause() {
    _engineBridge?.pause();
    _state = _state.copyWith(playbackState: TtsPlaybackState.paused);
    _emitState();
    _toMainPort.send(PauseAudioEvent(generation: _playbackGeneration));
  }

  void _pauseAtSentence(int sentenceIndex, {int? generation}) {
    _invalidateLookahead(generation);
    _engineBridge?.stop();
    if (_sentences.isEmpty) {
      _state = _state.copyWith(playbackState: TtsPlaybackState.paused);
      _emitState();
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
  }

  void _cancelIdleUnloadTimer() {
    _idleUnloadTimer?.cancel();
    _idleUnloadTimer = null;
  }

  void _scheduleIdleUnloadTimer() {
    _cancelIdleUnloadTimer();
    if (_state.isPaused || _state.isPlaying) return;
    if (_engineBridge == null && _initializingBridgeFuture == null) return;
    _idleUnloadTimer = Timer(_idleUnloadTimeout, () {
      _idleUnloadTimer = null;
      unawaited(_unloadIdleSession());
    });
  }

  Future<void> _unloadIdleSession() async {
    if (!_state.isStopped && !_state.isCompleted) return;
    if (_synthesizingIndex != null) return;

    if (_initializingBridgeFuture != null) {
      try {
        await _initializingBridgeFuture;
      } catch (_) {}
      if ((!_state.isStopped && !_state.isCompleted) ||
          _synthesizingIndex != null) {
        return;
      }
    }

    final bridge = _engineBridge;
    if (bridge == null || !bridge.isInitialized) return;

    AppLogger.d(
      '>>> [TTS ISOLATE] Idle timeout (${_idleUnloadTimeout.inMilliseconds}ms) reached; unloading TTS engine session <<<',
    );

    if (!_hasInjectedBridge) {
      _engineBridge = null;
    }
    _activeVoiceId = null;
    _activeEngineType = null;

    final unloadFuture = () async {
      try {
        await bridge.dispose();
      } catch (e, st) {
        AppLogger.w(
          '>>> [TTS ISOLATE] Error unloading idle TTS session: $e <<<',
          e,
          st,
        );
      }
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
    _invalidateLookahead(generation);
    _engineBridge?.stop();
    _state = _state.copyWith(
      playbackState: TtsPlaybackState.stopped,
    );
    _emitState();
    _toMainPort.send(StopAudioEvent(generation: _playbackGeneration));
    _scheduleIdleUnloadTimer();
  }

  void _nextSentence({int? generation}) {
    if (_sentences.isEmpty) return;

    if (_currentIndex < _sentences.length - 1) {
      _seekSentence(_currentIndex + 1, generation: generation);
    } else {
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
    _currentIndex = index.clamp(0, _sentences.length - 1);
    final chunk = _sentences[_currentIndex];

    _state = _state.copyWith(
      currentSentenceIndex: _currentIndex,
      currentSentenceText: chunk.text,
      currentSentenceStartAnchor: chunk.startAnchor,
      currentSentenceEndAnchor: chunk.endAnchor,
      clearSentenceAnchors: chunk.startAnchor == null,
      playbackState: wasPlaying
          ? TtsPlaybackState.playing
          : TtsPlaybackState.stopped,
    );
    _emitState();

    if (wasPlaying) {
      _play();
    }
  }

  void _onUtteranceCompleted({bool alreadyPlaying = false, int? nextIndex}) {
    if (_sentences.isEmpty) return;

    final targetIndex = nextIndex ?? (_currentIndex + 1);
    if (targetIndex < _sentences.length) {
      _currentIndex = targetIndex;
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
}
