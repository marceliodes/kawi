import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../../../core/utils/logger.dart';
import '../../../core/utils/rolling_file_logger.dart';
import '../../../core/utils/wav_encoder.dart';
import '../../reader/models/reading_anchor.dart';
import '../models/tts_models.dart';
import 'kokoro_model_storage.dart';
import 'media_session_bridge.dart';
import 'tts_acceleration_guard.dart';
import 'tts_isolate_worker.dart';
import 'tts_text_normalizer.dart';

class _ChunkEvictionFlag {
  bool evicted = false;
}

class _ReadyAudioChunk {
  final int sentenceIndex;
  final Uint8List wavBytes;
  final int durationMs;
  final String sentenceText;
  final ReadingAnchor? startAnchor;
  final ReadingAnchor? endAnchor;
  final Future<String>? filePathFuture;
  final _ChunkEvictionFlag _evictionFlag;

  bool get evicted => _evictionFlag.evicted;
  set evicted(bool value) => _evictionFlag.evicted = value;

  _ReadyAudioChunk({
    required this.sentenceIndex,
    required this.wavBytes,
    required this.durationMs,
    required this.sentenceText,
    required this.startAnchor,
    required this.endAnchor,
    this.filePathFuture,
    _ChunkEvictionFlag? evictionFlag,
  }) : _evictionFlag = evictionFlag ?? _ChunkEvictionFlag();
}

/// Coordinator service managing the TTS isolate, voice configuration,
/// playback state, word-boundary events, and main UI thread audio playback.
///
/// Acts as the single authoritative owner of sentence playback progression
/// and active `TtsState` sentence/anchor fields during playback.
class AudioPlaybackService {
  AudioPlaybackService({
    AudioPlayer? audioPlayer,
    MediaSessionBridge? mediaSessionBridge,
    @visibleForTesting void Function(SendPort)? workerEntryPoint,
    @visibleForTesting this._completionWatchdogGrace,
  }) : _audioPlayer = audioPlayer ?? AudioPlayer(),
       _mediaSessionBridge =
           mediaSessionBridge ?? createPlatformMediaSessionBridge(),
       _workerEntryPoint = workerEntryPoint ?? TtsIsolateWorker.entryPoint {
    stateNotifier.addListener(_syncMediaSessionState);
    _mediaSessionBridge.bindCallbacks(
      MediaSessionCallbacks(
        isPlaying: () =>
            currentState.isPlaying || _isAudioPlaying || _isWaitingForAudio,
        onPlay: () {
          if (_onExternalPlay != null) {
            _onExternalPlay!();
          } else {
            play();
          }
        },
        onPause: pause,
        onTransientPause: () => pause(clearTransientInterruption: false),
        onStop: () {
          if (_onExternalStop != null) {
            _onExternalStop!();
          } else {
            stop();
          }
        },
        onNext: () {
          if (_onExternalNext != null) {
            _onExternalNext!();
          } else {
            nextSentence();
          }
        },
        onPrevious: () {
          if (_onExternalPrevious != null) {
            _onExternalPrevious!();
          } else {
            previousSentence();
          }
        },
      ),
    );
  }

  final AudioPlayer _audioPlayer;
  final MediaSessionBridge _mediaSessionBridge;
  final void Function(SendPort) _workerEntryPoint;
  final Duration? _completionWatchdogGrace;
  VoidCallback? _onExternalPlay;
  VoidCallback? _onExternalStop;
  VoidCallback? _onExternalNext;
  VoidCallback? _onExternalPrevious;
  bool Function()? _shouldGracefullyPauseNow;
  void Function(int nextSentenceIndex)? _onGracefulPauseCompleted;
  StreamSubscription<void>? _playerCompleteSubscription;
  bool _isAudioPlaying = false;
  bool _isWaitingForAudio = false;
  bool _pauseAfterCurrentSentence = false;
  bool _pausedAtSentenceBoundary = false;
  bool _hasPendingLoad = false;
  int? _activePlayingIndex;
  int _awaitingSentenceIndex = 0;
  bool _awaitingIndexPinned = false;
  int _activePlayToken = 0;
  int? _armedPlayToken;
  static final Future<void> _completedFuture = Future<void>.value();
  Future<void> _playerOpQueue = _completedFuture;
  Timer? _completionWatchdog;
  int _activeChunkDurationMs = 0;
  int _accumulatedPlayedMs = 0;
  Stopwatch? _playbackStopwatch;

  final Map<int, _ReadyAudioChunk> _prebufferedQueue = {};
  int _playbackGeneration = 1;
  int _underrunCount = 0;
  Future<Directory>? _tempRootDirFuture;
  int? _ensuredGeneration;
  Future<Directory>? _ensuredGenerationDirFuture;
  Future<void> _tempCleanupQueue = _completedFuture;

  bool get hasPrebufferedAudio => _prebufferedQueue.isNotEmpty;
  int? get prebufferedSentenceIndex => _prebufferedQueue.isEmpty
      ? null
      : _prebufferedQueue.keys.reduce((a, b) => a < b ? a : b);

  void _clearPrebufferedQueue({Set<int> preserveTempFileIndices = const {}}) {
    for (final entry in _prebufferedQueue.entries) {
      if (!preserveTempFileIndices.contains(entry.key)) {
        entry.value.evicted = true;
      }
    }
    _prebufferedQueue.clear();
  }

  /// Handles OS memory-pressure notifications (`didHaveMemoryPressure()` /
  /// Android `onTrimMemory`).
  ///
  /// - While actively playing or waiting for audio: NEVER kills playback or
  ///   unloads the active ORT session; evicts queued lookahead buffers,
  ///   preserves temp WAV files for both `_activePlayingIndex` and
  ///   `_awaitingSentenceIndex` (transition safety), deletes strictly greater
  ///   or stale lookahead temp files, and instructs the worker to cap lookahead
  ///   depth to `0` temporarily.
  /// - While paused, stopped, or completed: evicts all buffers/temp WAVs,
  ///   stops/releases `_audioPlayer`, marks paused state for transparent
  ///   re-synthesis on resume, and immediately unloads the native ORT session.
  void handleMemoryPressure() {
    if (_isDisposed) return;
    final isActivelyPlaying =
        currentState.isPlaying || _isAudioPlaying || _isWaitingForAudio;
    if (isActivelyPlaying) {
      final keepIndices = <int>{
        ?_activePlayingIndex,
        _awaitingSentenceIndex,
      };
      _clearPrebufferedQueue(preserveTempFileIndices: keepIndices);
      unawaited(
        _cleanupTempFiles(
          keepGeneration: _playbackGeneration,
          keepSentenceIndices: keepIndices,
        ),
      );
      if (_toIsolatePort != null) {
        _toIsolatePort!.send(
          MemoryPressureCommand(
            isPlaying: true,
            generation: _playbackGeneration,
          ),
        );
      }
      return;
    }

    _clearPrebufferedQueue();
    unawaited(_cleanupTempFiles());
    _cancelCompletionWatchdog();
    _armedPlayToken = null;
    if (currentState.isPaused) {
      _pausedAtSentenceBoundary = true;
    }
    if (_isInitialized || _toIsolatePort != null || _activePlayingIndex != null) {
      _enqueuePlayerOpSafe(_audioPlayer.stop);
    }
    if (_toIsolatePort != null) {
      _toIsolatePort!.send(
        MemoryPressureCommand(
          isPlaying: false,
          generation: _playbackGeneration,
        ),
      );
    }
  }

  /// Unloads the native TTS engine session immediately when idle/paused
  /// (e.g., when leaving `ReaderScreen` while not playing). No-op during
  /// active foreground or background playback.
  void unloadIdleEngine() {
    if (_isDisposed) return;
    if (currentState.isPlaying || _isAudioPlaying || _isWaitingForAudio) {
      return;
    }
    _clearPrebufferedQueue();
    unawaited(_cleanupTempFiles());
    _cancelCompletionWatchdog();
    _armedPlayToken = null;
    if (currentState.isPaused) {
      _pausedAtSentenceBoundary = true;
    }
    if (_isInitialized || _toIsolatePort != null || _activePlayingIndex != null) {
      _enqueuePlayerOpSafe(_audioPlayer.stop);
    }
    if (_toIsolatePort != null) {
      _toIsolatePort!.send(
        UnloadEngineCommand(generation: _playbackGeneration),
      );
    }
  }

  @visibleForTesting
  int get debugPrebufferedRetainedWavBytes =>
      _prebufferedQueue.values.fold<int>(0, (sum, c) => sum + c.wavBytes.length);

  @visibleForTesting
  int get debugPrebufferedCount => _prebufferedQueue.length;

  AudioPlayer get audioPlayer => _audioPlayer;
  MediaSessionBridge get mediaSessionBridge => _mediaSessionBridge;

  /// Binds higher-level session coordinator callbacks for OS media controls.
  void bindSessionTransportCallbacks({
    VoidCallback? onPlay,
    VoidCallback? onStop,
    VoidCallback? onNext,
    VoidCallback? onPrevious,
  }) {
    _onExternalPlay = onPlay;
    _onExternalStop = onStop;
    _onExternalNext = onNext;
    _onExternalPrevious = onPrevious;
  }

  /// Binds sleep-timer callbacks for graceful sentence-boundary pausing.
  void bindSleepTimerCallbacks({
    bool Function()? shouldGracefullyPauseNow,
    void Function(int nextSentenceIndex)? onGracefulPauseCompleted,
  }) {
    _shouldGracefullyPauseNow = shouldGracefullyPauseNow;
    _onGracefulPauseCompleted = onGracefulPauseCompleted;
  }

  /// Requests playback to pause cleanly as soon as the current sentence ends.
  void requestPauseAfterCurrentSentence() {
    if (!_isAudioPlaying) {
      if (currentState.isPlaying || _isWaitingForAudio) {
        _completeGracefulPauseAtSentence(_awaitingSentenceIndex);
      }
      return;
    }
    _pauseAfterCurrentSentence = true;
  }

  /// Cancels a pending sentence-boundary pause (e.g., when extending timer).
  void cancelPauseAfterCurrentSentence() {
    _pauseAfterCurrentSentence = false;
  }

  void _syncMediaSessionState() {
    final s = stateNotifier.value;
    _mediaSessionBridge.updatePlaybackState(
      playbackState: s.playbackState,
      sentenceIndex: s.currentSentenceIndex,
      totalSentences: s.totalSentences,
      isLoadingAudio: s.isLoadingAudio,
    );
  }

  Isolate? _isolate;
  SendPort? _toIsolatePort;
  ReceivePort? _fromIsolatePort;
  StreamSubscription<dynamic>? _fromIsolateSub;
  Completer<void>? _initCompleter;
  final List<TtsCommand> _pendingCommands = [];

  final ValueNotifier<TtsState> stateNotifier = ValueNotifier<TtsState>(
    const TtsState(),
  );

  /// Debug/profile telemetry snapshot.
  final ValueNotifier<TtsTelemetrySnapshot> telemetryNotifier =
      ValueNotifier<TtsTelemetrySnapshot>(const TtsTelemetrySnapshot());

  /// Reactive state for live on-device voice previews (isolated from book playback).
  final ValueNotifier<VoicePreviewState> previewStateNotifier =
      ValueNotifier<VoicePreviewState>(const VoicePreviewState.idle());

  int _previewRequestCounter = 0;
  int? _activePreviewRequestId;
  bool _isPreviewAudioPlaying = false;
  int _previewPlayToken = 0;
  int? _armedPreviewPlayToken;
  Timer? _previewWatchdog;
  Future<void> _previewCleanupQueue = _completedFuture;

  bool _isInitialized = false;
  bool _isDisposed = false;
  Future<void>? _initFuture;
  TtsVoiceModel? _activeVoice;
  TtsAccelerationMode _accelerationMode = TtsAccelerationMode.auto;

  TtsState get currentState => stateNotifier.value;

  void _sendCommand(TtsCommand command) {
    if (_toIsolatePort != null) {
      _toIsolatePort!.send(command);
    } else {
      _pendingCommands.add(command);
    }
  }

  /// Initializes the background isolate and registers audio player listeners on the main UI thread.
  Future<void> initialize() async {
    if (_isInitialized) return;
    if (_initFuture != null) return _initFuture!;
    _initFuture = _doInitialize();
    return _initFuture!;
  }

  Future<void> _doInitialize() async {
    if (!kIsWeb &&
        Platform.isAndroid &&
        !Platform.environment.containsKey('FLUTTER_TEST')) {
      try {
        await _audioPlayer.setAudioContext(
          AudioContext(
            android: const AudioContextAndroid(
              stayAwake: true,
              contentType: AndroidContentType.speech,
              audioFocus: AndroidAudioFocus.none,
            ),
          ),
        );
      } catch (e) {
        AppLogger.w('[AudioPlaybackService] Failed to set AudioContext: $e');
      }
    }
    unawaited(_mediaSessionBridge.initialize());
    if (!kIsWeb && !Platform.environment.containsKey('FLUTTER_TEST')) {
      unawaited(KokoroModelStorage().ensureEspeakData());
    }

    await _playerCompleteSubscription?.cancel();
    _playerCompleteSubscription = _audioPlayer.onPlayerComplete.listen(
      (_) {
        if (_isPreviewAudioPlaying && _activePreviewRequestId != null) {
          unawaited(
            _onPreviewPlaybackComplete(expectedToken: _armedPreviewPlayToken),
          );
          return;
        }
        unawaited(_onAudioPlaybackComplete(expectedToken: _armedPlayToken));
      },
      onError: (Object error, StackTrace st) {
        AppLogger.w(
          '[AudioPlaybackService] AudioPlayer completion stream error: $error',
          error,
          st,
        );
        if (_isPreviewAudioPlaying && _armedPreviewPlayToken != null) {
          unawaited(
            _onPreviewPlaybackComplete(
              expectedToken: _armedPreviewPlayToken,
              fromWatchdog: true,
            ),
          );
          return;
        }
        if (_isAudioPlaying && _armedPlayToken != null) {
          unawaited(
            _onAudioPlaybackComplete(
              expectedToken: _armedPlayToken,
              fromWatchdog: true,
            ),
          );
        }
      },
    );

    await _fromIsolateSub?.cancel();
    _fromIsolateSub = null;
    _fromIsolatePort?.close();
    final fromPort = ReceivePort();
    _fromIsolatePort = fromPort;

    final completer = Completer<void>();
    _initCompleter = completer;

    _fromIsolateSub = fromPort.listen((message) {
      if (message is IsolateReadyEvent) {
        _toIsolatePort = message.isolateSendPort;

        final rootToken = RootIsolateToken.instance;
        _toIsolatePort?.send(
          InitIsolateCommand(
            fromPort.sendPort,
            rootIsolateToken: rootToken,
            accelerationMode: _accelerationMode,
          ),
        );

        if (_activeVoice != null) {
          _pendingCommands.removeWhere(
            (cmd) =>
                cmd is ConfigureVoiceCommand &&
                cmd.voice?.id == _activeVoice?.id &&
                cmd.voice?.engineType == _activeVoice?.engineType,
          );
          _toIsolatePort?.send(
            ConfigureVoiceCommand(
              voice: _activeVoice,
              rootIsolateToken: rootToken,
              generation: _playbackGeneration,
              accelerationMode: _accelerationMode,
            ),
          );
        }

        for (final cmd in _pendingCommands) {
          _toIsolatePort?.send(cmd);
        }
        _pendingCommands.clear();

        if (!completer.isCompleted) {
          completer.complete();
        }
      } else if (message is PlayAudioBytesEvent) {
        if (message.generation != 0 &&
            message.generation != _playbackGeneration) {
          return;
        }
        _enqueueOrPlayChunk(
          _ReadyAudioChunk(
            sentenceIndex: message.sentenceIndex,
            wavBytes: message.materializeWavBytes(),
            durationMs: message.durationMs,
            sentenceText: message.sentenceText,
            startAnchor: message.startAnchor,
            endAnchor: message.endAnchor,
          ),
        );
      } else if (message is PrebufferedAudioBytesEvent) {
        if (message.generation != 0 &&
            message.generation != _playbackGeneration) {
          return;
        }
        _enqueueOrPlayChunk(
          _ReadyAudioChunk(
            sentenceIndex: message.sentenceIndex,
            wavBytes: message.materializeWavBytes(),
            durationMs: message.durationMs,
            sentenceText: message.sentenceText,
            startAnchor: message.startAnchor,
            endAnchor: message.endAnchor,
          ),
          isPrebuffer: true,
        );
      } else if (message is StateUpdatedEvent) {
        if (message.generation != 0 &&
            message.generation != _playbackGeneration) {
          return;
        }
        _handleWorkerStateUpdate(message.state);
      } else if (message is TtsTelemetryEvent) {
        telemetryNotifier.value = message.snapshot.copyWith(
          underrunCount: _underrunCount,
        );
        AppLogger.d('[TTS Telemetry] ${telemetryNotifier.value}');
      } else if (message is PauseAudioEvent) {
        if (message.generation != 0 &&
            message.generation != _playbackGeneration) {
          return;
        }
        if (_isAudioPlaying || currentState.isPlaying) {
          return;
        }
        _cancelCompletionWatchdog(recordElapsed: true);
        _enqueuePlayerOpSafe(_audioPlayer.pause);
      } else if (message is StopAudioEvent) {
        if (message.generation != 0 &&
            message.generation != _playbackGeneration) {
          return;
        }
        _isAudioPlaying = false;
        _isWaitingForAudio = false;
        _activePlayingIndex = null;
        _armedPlayToken = null;
        _cancelCompletionWatchdog();
        _activePlayToken++;
        _clearPrebufferedQueue();
        unawaited(_cleanupTempFiles());
        _enqueuePlayerOpSafe(_audioPlayer.stop);
      } else if (message is EngineSessionUnloadedEvent) {
        if (message.generation != 0 &&
            message.generation != _playbackGeneration) {
          return;
        }
        if (currentState.isPlaying || _isAudioPlaying || _isWaitingForAudio) {
          return;
        }
        _clearPrebufferedQueue();
        unawaited(_cleanupTempFiles());
        _cancelCompletionWatchdog();
        _armedPlayToken = null;
        if (currentState.isPaused) {
          _pausedAtSentenceBoundary = true;
        }
        _enqueuePlayerOpSafe(_audioPlayer.stop);
      } else if (message is TtsWorkerLogEvent) {
        final level = switch (message.levelName) {
          'fatal' => LogLevel.fatal,
          'error' => LogLevel.error,
          _ => LogLevel.warn,
        };
        AppLogger.logTagged(
          level: level,
          tag: message.tag ?? 'TTS Isolate',
          message: message.message,
          error: message.error,
          stackTrace: message.stackTrace != null
              ? StackTrace.fromString(message.stackTrace!)
              : null,
          echoToConsole: false,
        );
      } else if (message is PreviewAudioBytesEvent) {
        _handlePreviewAudioBytes(message);
      } else if (message is PreviewFailedEvent) {
        _handlePreviewFailed(message);
      } else if (message is TtsErrorEvent) {
        debugPrint(
          '[AudioPlaybackService] TTS Isolate Error: ${message.errorMessage}',
        );
        _isAudioPlaying = false;
        _isWaitingForAudio = false;
        _activePlayingIndex = null;
        stateNotifier.value = stateNotifier.value.copyWith(
          errorMessage: message.errorMessage,
          playbackState: TtsPlaybackState.stopped,
          isLoadingAudio: false,
        );
      } else if (message is List && message.length == 2) {
        // Uncaught isolate crash forwarded via `Isolate.spawn(..., onError: ...)`.
        _handleWorkerIsolateCrash(message[0], message[1]);
      }
    });

    try {
      _isolate = await Isolate.spawn(
        _workerEntryPoint,
        fromPort.sendPort,
        onError: fromPort.sendPort,
      );

      await completer.future;
      if (!_isDisposed && identical(_fromIsolatePort, fromPort)) {
        _isInitialized = true;
      }
    } catch (e) {
      if (identical(_fromIsolatePort, fromPort)) {
        _cleanupDeadWorkerRefs(error: e);
      }
      rethrow;
    } finally {
      if (identical(_initCompleter, completer)) {
        _initCompleter = null;
      }
    }
  }

  void _handleWorkerIsolateCrash(Object? rawError, Object? rawStack) {
    final stackTrace = rawStack != null && '$rawStack'.trim().isNotEmpty
        ? StackTrace.fromString('$rawStack')
        : null;
    AppLogger.logTagged(
      level: LogLevel.fatal,
      tag: 'TTS Isolate',
      message: 'Uncaught TTS worker isolate error: $rawError',
      error: rawError,
      stackTrace: stackTrace,
    );

    _cleanupDeadWorkerRefs(
      error: StateError('TTS worker isolate crashed: $rawError'),
    );

    _playbackGeneration++;
    _activePlayToken++;
    _isAudioPlaying = false;
    _isWaitingForAudio = false;
    _activePlayingIndex = null;
    _armedPlayToken = null;
    _cancelCompletionWatchdog();
    _clearPrebufferedQueue();
    unawaited(_cleanupTempFiles());
    _enqueuePlayerOpSafe(_audioPlayer.stop);

    if (!_isDisposed) {
      stateNotifier.value = stateNotifier.value.copyWith(
        playbackState: TtsPlaybackState.stopped,
        isLoadingAudio: false,
        errorMessage: 'TTS engine encountered an unexpected error.',
      );
    }
  }

  void _cleanupDeadWorkerRefs({Object? error}) {
    _isInitialized = false;
    _initFuture = null;
    _toIsolatePort = null;
    final pendingInit = _initCompleter;
    _initCompleter = null;
    if (pendingInit != null && !pendingInit.isCompleted) {
      if (error != null) {
        pendingInit.completeError(error);
      } else {
        pendingInit.complete();
      }
    }
    unawaited(_fromIsolateSub?.cancel());
    _fromIsolateSub = null;
    _fromIsolatePort?.close();
    _fromIsolatePort = null;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
  }

  void _handleWorkerStateUpdate(TtsState workerState) {
    if (_isDisposed) return;
    // Guard against stale in-flight playing events arriving after a
    // synchronous local pause() before the worker acknowledges PauseCommand.
    if (currentState.isPaused && workerState.isPlaying) {
      return;
    }
    // During active playback or underrun recovery, AudioPlaybackService owns
    // sentenceIndex / sentenceText / sentenceAnchors so stale worker state
    // cannot overwrite or jump ahead of actual audio playback.
    if (_isAudioPlaying || _isWaitingForAudio) {
      stateNotifier.value = stateNotifier.value.copyWith(
        totalSentences: workerState.totalSentences,
        speechRate: workerState.speechRate,
        pitch: workerState.pitch,
        activeVoice: workerState.activeVoice,
        clearActiveVoice: workerState.activeVoice == null,
        hasInstalledModels: workerState.hasInstalledModels,
        isLoadingAudio: _isWaitingForAudio,
        errorMessage: workerState.errorMessage,
      );
      return;
    }
    stateNotifier.value = workerState.copyWith(isLoadingAudio: false);
  }

  /// Injects a worker [TtsEvent] directly for unit testing stale in-flight
  /// event guards without racing an isolate.
  @visibleForTesting
  void debugHandleWorkerEvent(TtsEvent event) {
    if (_isDisposed) return;
    if (event is StateUpdatedEvent) {
      if (event.generation != 0 && event.generation != _playbackGeneration) {
        return;
      }
      _handleWorkerStateUpdate(event.state);
    } else if (event is PlayAudioBytesEvent) {
      if (event.generation != 0 && event.generation != _playbackGeneration) {
        return;
      }
      _enqueueOrPlayChunk(
        _ReadyAudioChunk(
          sentenceIndex: event.sentenceIndex,
          wavBytes: event.materializeWavBytes(),
          durationMs: event.durationMs,
          sentenceText: event.sentenceText,
          startAnchor: event.startAnchor,
          endAnchor: event.endAnchor,
        ),
      );
    } else if (event is PrebufferedAudioBytesEvent) {
      if (event.generation != 0 && event.generation != _playbackGeneration) {
        return;
      }
      _enqueueOrPlayChunk(
        _ReadyAudioChunk(
          sentenceIndex: event.sentenceIndex,
          wavBytes: event.materializeWavBytes(),
          durationMs: event.durationMs,
          sentenceText: event.sentenceText,
          startAnchor: event.startAnchor,
          endAnchor: event.endAnchor,
        ),
        isPrebuffer: true,
      );
    } else if (event is PreviewAudioBytesEvent) {
      _handlePreviewAudioBytes(event);
    } else if (event is PreviewFailedEvent) {
      _handlePreviewFailed(event);
    } else if (event is EngineSessionUnloadedEvent) {
      if (event.generation != 0 && event.generation != _playbackGeneration) {
        return;
      }
      if (currentState.isPlaying || _isAudioPlaying || _isWaitingForAudio) {
        return;
      }
      _clearPrebufferedQueue();
      unawaited(_cleanupTempFiles());
      _cancelCompletionWatchdog();
      _armedPlayToken = null;
      if (currentState.isPaused) {
        _pausedAtSentenceBoundary = true;
      }
      _enqueuePlayerOpSafe(_audioPlayer.stop);
    }
  }

  @visibleForTesting
  bool get debugPausedAtSentenceBoundary => _pausedAtSentenceBoundary;

  Future<Directory> _getTempRootDir() {
    final existing = _tempRootDirFuture;
    if (existing != null) return existing;
    late final Future<Directory> future;
    future = () async {
      try {
        return await getTemporaryDirectory();
      } catch (_) {
        if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
          final testTemp = Directory(
            '${Directory.systemTemp.path}/kawi_tts_test_${pid}_${identityHashCode(this)}',
          );
          if (!await testTemp.exists()) {
            await testTemp.create(recursive: true);
          }
          return testTemp;
        }
        return Directory.systemTemp;
      }
    }().catchError((Object e, StackTrace st) {
      if (identical(_tempRootDirFuture, future)) {
        _tempRootDirFuture = null;
      }
      Error.throwWithStackTrace(e, st);
    });
    _tempRootDirFuture = future;
    return future;
  }

  Future<Directory> _ensureGenerationDir(int generation) {
    if (_ensuredGeneration == generation &&
        _ensuredGenerationDirFuture != null) {
      return _ensuredGenerationDirFuture!;
    }
    _ensuredGeneration = generation;
    final pendingCleanup = _tempCleanupQueue;
    late final Future<Directory> future;
    future = () async {
      if (pendingCleanup != _completedFuture) {
        try {
          await pendingCleanup;
        } catch (_) {}
      }
      final tempDir = await _getTempRootDir();
      final genDir = Directory('${tempDir.path}/kawi_tts_g$generation');
      return genDir.create(recursive: true);
    }().catchError((Object e, StackTrace st) {
      if (identical(_ensuredGenerationDirFuture, future)) {
        _ensuredGeneration = null;
        _ensuredGenerationDirFuture = null;
      }
      Error.throwWithStackTrace(e, st);
    });
    _ensuredGenerationDirFuture = future;
    return future;
  }

  Future<void> _enqueuePlayerOp(Future<void> Function() op) {
    final prev = _playerOpQueue;
    final completer = Completer<void>();
    late final Future<void> current;

    if (prev == _completedFuture) {
      Future<void> runNow() async {
        try {
          await op();
          if (!completer.isCompleted) {
            completer.complete();
          }
        } catch (e, st) {
          if (!completer.isCompleted) {
            completer.completeError(e, st);
          }
        }
      }
      current = runNow();
    } else {
      current = prev.then((_) async {
        try {
          await op();
          if (!completer.isCompleted) {
            completer.complete();
          }
        } catch (e, st) {
          if (!completer.isCompleted) {
            completer.completeError(e, st);
          }
        }
      });
    }

    _playerOpQueue = current;
    current.whenComplete(() {
      if (identical(_playerOpQueue, current)) {
        _playerOpQueue = _completedFuture;
      }
    });
    return completer.future;
  }

  void _enqueuePlayerOpSafe(Future<void> Function() op) {
    unawaited(
      _enqueuePlayerOp(op).catchError((Object e, StackTrace st) {
        AppLogger.w(
          '[AudioPlaybackService] AudioPlayer transport error: $e',
          e,
          st,
        );
      }),
    );
  }

  Duration _computeWatchdogGrace(int durationMs) {
    final override = _completionWatchdogGrace;
    if (override != null) return override;
    final scaled = (durationMs * 0.25).round().clamp(1500, 3000);
    return Duration(milliseconds: scaled);
  }

  void _armCompletionWatchdog(int token, int gen, int durationMs) {
    _cancelCompletionWatchdog();
    if (durationMs <= 0) return;

    // Speech rate is baked directly into the synthesized WAV by the TTS engine
    // bridges (and AudioPlayer.setPlaybackRate is not used), so durationMs
    // already matches real-time playback duration.
    final remainingMs = (durationMs - _accumulatedPlayedMs).clamp(0, durationMs);
    final timeout =
        Duration(milliseconds: remainingMs) + _computeWatchdogGrace(durationMs);

    _playbackStopwatch = Stopwatch()..start();
    _completionWatchdog = Timer(timeout, () {
      _completionWatchdog = null;
      _playbackStopwatch?.stop();
      _playbackStopwatch = null;
      if (!_isAudioPlaying ||
          gen != _playbackGeneration ||
          token != _activePlayToken ||
          _armedPlayToken != token) {
        return;
      }
      final idx = _activePlayingIndex ?? currentState.currentSentenceIndex;
      AppLogger.w(
        '[AudioPlaybackService] Playback completion watchdog fired for '
        'sentence $idx after ${timeout.inMilliseconds}ms '
        '(audioDuration: ${durationMs}ms). Resetting audio handle and advancing.',
      );
      unawaited(
        _onAudioPlaybackComplete(expectedToken: token, fromWatchdog: true),
      );
    });
  }

  void _cancelCompletionWatchdog({bool recordElapsed = false}) {
    _completionWatchdog?.cancel();
    _completionWatchdog = null;
    final sw = _playbackStopwatch;
    if (sw != null) {
      sw.stop();
      if (recordElapsed) {
        _accumulatedPlayedMs += sw.elapsedMilliseconds;
      }
      _playbackStopwatch = null;
    }
  }

  Future<File> _getTempWavFile(int sentenceIndex, int generation) async {
    final genDir = await _ensureGenerationDir(generation);
    return File('${genDir.path}/kawi_tts_temp_$sentenceIndex.wav');
  }

  Future<void> _deleteTempWavFile(int sentenceIndex, int generation) async {
    try {
      final tempDir = await _getTempRootDir();
      final file = File(
        '${tempDir.path}/kawi_tts_g$generation/kawi_tts_temp_$sentenceIndex.wav',
      );
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }

  void _bumpGenerationAndCleanupTempFiles() {
    _playbackGeneration++;
    _activePlayToken++;
    _armedPlayToken = null;
    _cancelCompletionWatchdog();
    _accumulatedPlayedMs = 0;
    _activeChunkDurationMs = 0;
    _isAudioPlaying = false;
    _isWaitingForAudio = false;
    _activePlayingIndex = null;
    _awaitingIndexPinned = false;
    _hasPendingLoad = false;
    _ensuredGeneration = null;
    _ensuredGenerationDirFuture = null;
    _clearPrebufferedQueue();
    unawaited(_cleanupTempFiles(keepGeneration: _playbackGeneration));
  }

  Future<void> _cleanupTempFiles({
    int? keepGeneration,
    Set<int>? keepSentenceIndices,
    Future<Directory>? tempRootOverride,
  }) {
    final isFullCleanup = keepGeneration == null;
    final cleanupForDispose = _isDisposed;
    final maxDeletableGeneration = keepGeneration != null
        ? keepGeneration - 1
        : _playbackGeneration;

    if (isFullCleanup) {
      _ensuredGeneration = null;
      _ensuredGenerationDirFuture = null;
    }

    final prevCleanup = _tempCleanupQueue;
    Future<void> executeCleanup() async {
      try {
        final tempDir = tempRootOverride != null
            ? await tempRootOverride
            : await _getTempRootDir();
        if (!await tempDir.exists()) return;
        await for (final entity in tempDir.list(followLinks: false)) {
          final name = entity.path.split(Platform.pathSeparator).last;
          if (entity is Directory && name.startsWith('kawi_tts_g')) {
            final genStr = name.substring('kawi_tts_g'.length);
            final gen = int.tryParse(genStr);
            final isActivelyUsingCurrentGen =
                !cleanupForDispose &&
                !_isDisposed &&
                gen == _playbackGeneration &&
                (currentState.isPlaying ||
                    _isAudioPlaying ||
                    _isWaitingForAudio);

            final bool shouldDeleteDir;
            if (cleanupForDispose || _isDisposed) {
              shouldDeleteDir = true;
            } else if (gen == null) {
              shouldDeleteDir = isFullCleanup;
            } else if (isFullCleanup) {
              // Full cleanup (e.g. idle/unload/chapter-end): delete up through
              // maxDeletableGeneration, but never touch a newer generation
              // started after this cleanup was queued or an actively resumed one.
              shouldDeleteDir =
                  gen <= maxDeletableGeneration && !isActivelyUsingCurrentGen;
            } else {
              // Generation-scoped cleanup: strictly monotonic (< keepGeneration)
              // and never touch the live active generation.
              shouldDeleteDir =
                  gen <= maxDeletableGeneration && gen != _playbackGeneration;
            }

            if (shouldDeleteDir) {
              try {
                await entity.delete(recursive: true);
              } catch (_) {}
            } else if (keepSentenceIndices != null &&
                gen == keepGeneration &&
                gen == _playbackGeneration) {
              await for (final child in entity.list(followLinks: false)) {
                if (child is! File) continue;
                final childName = child.path.split(Platform.pathSeparator).last;
                if (!childName.startsWith('kawi_tts_temp_') ||
                    !childName.endsWith('.wav')) {
                  continue;
                }
                final idxStr = childName.substring(
                  'kawi_tts_temp_'.length,
                  childName.length - '.wav'.length,
                );
                final idx = int.tryParse(idxStr);
                if (idx == null || !keepSentenceIndices.contains(idx)) {
                  try {
                    await child.delete();
                  } catch (_) {}
                }
              }
            }
          } else if (entity is File &&
              name.startsWith('kawi_tts_temp_') &&
              name.endsWith('.wav')) {
            try {
              await entity.delete();
            } catch (_) {}
          }
        }
      } catch (_) {
        // Never poison _tempCleanupQueue on transient filesystem errors.
      }
    }

    late final Future<void> runCleanup;
    runCleanup =
        (prevCleanup == _completedFuture
                ? executeCleanup()
                : prevCleanup.then((_) => executeCleanup()))
            .catchError((Object _) {});

    _tempCleanupQueue = runCleanup;
    runCleanup.whenComplete(() {
      if (identical(_tempCleanupQueue, runCleanup)) {
        _tempCleanupQueue = _completedFuture;
      }
    });
    return runCleanup;
  }

  void _enqueueOrPlayChunk(_ReadyAudioChunk chunk, {bool isPrebuffer = false}) {
    if (chunk.wavBytes.isEmpty) {
      if (!isPrebuffer && !currentState.isPaused) {
        stop();
      }
      return;
    }

    // Never start audio playback while locally paused (e.g., stale in-flight
    // PlayAudioBytesEvent arriving before PauseCommand is acknowledged).
    // Prebuffered lookahead chunks received during a mid-sentence pause are
    // still cached so resuming does not miss a dispatched sentence.
    if (currentState.isPaused) {
      if (!isPrebuffer || _pausedAtSentenceBoundary) {
        return;
      }
    }

    // Drop already-played chunks
    if (chunk.sentenceIndex < _awaitingSentenceIndex && !_isWaitingForAudio) {
      return;
    }
    if (_isWaitingForAudio && chunk.sentenceIndex < _awaitingSentenceIndex) {
      return;
    }

    // If waiting for this exact sentence (startup or underrun recovery), play immediately
    if (!currentState.isPaused &&
        _isWaitingForAudio &&
        chunk.sentenceIndex == _awaitingSentenceIndex) {
      _prebufferedQueue.remove(chunk.sentenceIndex);
      unawaited(_startPlayingChunk(chunk));
      return;
    }

    // Direct PlayAudioBytesEvent when not currently playing or waiting
    if (!currentState.isPaused && !isPrebuffer && !_isAudioPlaying) {
      _prebufferedQueue.remove(chunk.sentenceIndex);
      unawaited(_startPlayingChunk(chunk));
      return;
    }

    // Otherwise cache into prebuffer queue (single writer for this sentenceIndex).
    // Release the Dart Uint8List from the queued entry once fileFuture owns it
    // so prebuffered sentences do not hold 0.5-1.5 MB each in heap memory.
    final gen = _playbackGeneration;
    final bytesToWrite = chunk.wavBytes;
    final effectiveDurationMs = chunk.durationMs > 0
        ? chunk.durationMs
        : estimateWavDurationMs(bytesToWrite);

    final evictionFlag = _ChunkEvictionFlag();
    final fileFuture = () async {
      if (_isDisposed || gen != _playbackGeneration || evictionFlag.evicted) {
        return '';
      }
      final tempFile = await _getTempWavFile(chunk.sentenceIndex, gen);
      if (_isDisposed || gen != _playbackGeneration || evictionFlag.evicted) {
        return '';
      }
      await tempFile.parent.create(recursive: true);
      if (_isDisposed || gen != _playbackGeneration || evictionFlag.evicted) {
        return '';
      }
      await tempFile.writeAsBytes(bytesToWrite);
      if (_isDisposed || gen != _playbackGeneration || evictionFlag.evicted) {
        try {
          if (await tempFile.exists()) {
            await tempFile.delete();
          }
        } catch (_) {}
        return '';
      }
      return tempFile.path;
    }();
    // Prevent unhandled async errors if disk write fails before the chunk is awaited.
    fileFuture.catchError((Object _) => '');

    final readyChunk = _ReadyAudioChunk(
      sentenceIndex: chunk.sentenceIndex,
      wavBytes: Uint8List(0),
      durationMs: effectiveDurationMs,
      sentenceText: chunk.sentenceText,
      startAnchor: chunk.startAnchor,
      endAnchor: chunk.endAnchor,
      filePathFuture: fileFuture,
      evictionFlag: evictionFlag,
    );
    final previous = _prebufferedQueue.remove(chunk.sentenceIndex);
    previous?.evicted = true;
    _prebufferedQueue[chunk.sentenceIndex] = readyChunk;
  }

  Future<void> _startPlayingChunk(_ReadyAudioChunk chunk) async {
    if (_isDisposed || currentState.isPaused) {
      return;
    }
    if (_pauseAfterCurrentSentence || (_shouldGracefullyPauseNow?.call() ?? false)) {
      _completeGracefulPauseAtSentence(chunk.sentenceIndex);
      return;
    }
    final token = ++_activePlayToken;
    final gen = _playbackGeneration;
    final effectiveDurationMs = chunk.durationMs > 0
        ? chunk.durationMs
        : estimateWavDurationMs(chunk.wavBytes);

    _armedPlayToken = null;
    _cancelCompletionWatchdog();
    _accumulatedPlayedMs = 0;
    _activeChunkDurationMs = effectiveDurationMs;
    _isWaitingForAudio = false;
    _activePlayingIndex = chunk.sentenceIndex;
    _awaitingSentenceIndex = chunk.sentenceIndex + 1;
    _awaitingIndexPinned = false;

    // Synchronously update TtsState to match this exact sentence chunk
    final s = currentState;
    stateNotifier.value = s.copyWith(
      playbackState: TtsPlaybackState.playing,
      currentSentenceIndex: chunk.sentenceIndex,
      currentSentenceText: chunk.sentenceText.isNotEmpty
          ? chunk.sentenceText
          : s.currentSentenceText,
      currentSentenceStartAnchor:
          chunk.startAnchor ?? s.currentSentenceStartAnchor,
      currentSentenceEndAnchor: chunk.endAnchor ?? s.currentSentenceEndAnchor,
    );

    bool isStalePlay() =>
        _isDisposed ||
        gen != _playbackGeneration ||
        token != _activePlayToken ||
        currentState.isPaused;

    try {
      final String filePath;
      if (chunk.filePathFuture != null) {
        filePath = await chunk.filePathFuture!;
      } else {
        if (isStalePlay()) return;
        final tempFile = await _getTempWavFile(chunk.sentenceIndex, gen);
        if (isStalePlay()) return;
        await tempFile.parent.create(recursive: true);
        if (isStalePlay()) return;
        await tempFile.writeAsBytes(chunk.wavBytes);
        if (isStalePlay()) {
          try {
            if (await tempFile.exists()) {
              await tempFile.delete();
            }
          } catch (_) {}
          return;
        }
        filePath = tempFile.path;
      }

      if (isStalePlay()) {
        return;
      }
      if (filePath.isEmpty) {
        return;
      }

      await _enqueuePlayerOp(() => _audioPlayer.play(DeviceFileSource(filePath)));

      if (isStalePlay()) {
        return;
      }

      _isAudioPlaying = true;
      _armedPlayToken = token;
      if (currentState.isLoadingAudio) {
        stateNotifier.value = currentState.copyWith(isLoadingAudio: false);
      }
      _armCompletionWatchdog(token, gen, effectiveDurationMs);
    } catch (e, st) {
      if (isStalePlay()) {
        return;
      }
      AppLogger.e('[AudioPlaybackService] AudioPlayer.play: $e', e, st);
      _isAudioPlaying = false;
      _isWaitingForAudio = false;
      _armedPlayToken = null;
      _cancelCompletionWatchdog();
      stateNotifier.value = stateNotifier.value.copyWith(
        errorMessage: 'Audio playback failed: $e',
        playbackState: TtsPlaybackState.stopped,
        isLoadingAudio: false,
      );
      stop();
    }
  }

  /// Plays synthesized WAV bytes on the main thread via AudioPlayer.
  Future<void> playWavBytes(
    Uint8List wavBytes, {
    int sentenceIndex = 0,
    int durationMs = 0,
    String sentenceText = '',
    ReadingAnchor? startAnchor,
    ReadingAnchor? endAnchor,
  }) async {
    AppLogger.d(
      '[Kawi TTS] Received ${wavBytes.length} bytes for sentence index $sentenceIndex',
    );
    if (wavBytes.isEmpty) {
      AppLogger.e(
        '[Kawi TTS] Error: audio bytes are empty for sentence index $sentenceIndex',
      );
      _isAudioPlaying = false;
      stop();
      return;
    }

    _prebufferedQueue.remove(sentenceIndex);
    await _startPlayingChunk(
      _ReadyAudioChunk(
        sentenceIndex: sentenceIndex,
        wavBytes: wavBytes,
        durationMs: durationMs,
        sentenceText: sentenceText,
        startAnchor: startAnchor,
        endAnchor: endAnchor,
      ),
    );
  }

  Future<void> _onAudioPlaybackComplete({
    int? expectedToken,
    bool fromWatchdog = false,
  }) async {
    if (_isDisposed || !_isAudioPlaying || _armedPlayToken == null) return;
    if (expectedToken != null && expectedToken != _armedPlayToken) return;

    final completionGen = _playbackGeneration;
    _isAudioPlaying = false;
    _armedPlayToken = null;
    _cancelCompletionWatchdog();

    final completedIndex =
        _activePlayingIndex ?? currentState.currentSentenceIndex;
    final nextIndex = completedIndex + 1;

    if (fromWatchdog) {
      try {
        await _enqueuePlayerOp(() async {
          await _audioPlayer.stop();
          try {
            await _audioPlayer.release();
          } catch (_) {}
        });
      } catch (_) {}
      unawaited(_deleteTempWavFile(completedIndex, completionGen));
      if (completionGen != _playbackGeneration) return;
    } else if (!kIsWeb &&
        Platform.isWindows &&
        !Platform.environment.containsKey('FLUTTER_TEST')) {
      // Allow audioplayers_windows's OnPlaybackEnded() teardown to complete
      // before starting the next detached SetSourceUrl thread.
      try {
        await _enqueuePlayerOp(_audioPlayer.stop);
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 25));
      unawaited(_deleteTempWavFile(completedIndex, completionGen));
      if (completionGen != _playbackGeneration) return;
    } else {
      unawaited(_deleteTempWavFile(completedIndex, completionGen));
    }

    if (currentState.totalSentences > 0 &&
        nextIndex >= currentState.totalSentences) {
      _pauseAfterCurrentSentence = false;
      _activePlayingIndex = null;
      _isWaitingForAudio = false;
      _clearPrebufferedQueue();
      unawaited(_cleanupTempFiles());
      stateNotifier.value = currentState.copyWith(
        playbackState: TtsPlaybackState.completed,
        isLoadingAudio: false,
      );
      _sendCommand(
        UtteranceCompletedCommand(
          nextIndex: nextIndex,
          generation: _playbackGeneration,
        ),
      );
      return;
    }

    final shouldGracefullyPause =
        _pauseAfterCurrentSentence ||
        (_shouldGracefullyPauseNow?.call() ?? false);
    if (shouldGracefullyPause) {
      _completeGracefulPauseAtSentence(nextIndex);
      return;
    }

    final pre = _prebufferedQueue.remove(nextIndex);
    if (pre != null) {
      AppLogger.d(
        '>>> [Kawi TTS] Instant zero-gap transition to pre-buffered sentence index $nextIndex <<<',
      );
      _sendCommand(
        UtteranceCompletedCommand(
          alreadyPlaying: true,
          nextIndex: nextIndex,
          generation: _playbackGeneration,
        ),
      );
      await _startPlayingChunk(pre);
    } else {
      if (currentState.totalSentences > nextIndex) {
        _underrunCount++;
      }
      _activePlayingIndex = null;
      _isWaitingForAudio = true;
      _awaitingSentenceIndex = nextIndex;
      if (!currentState.isLoadingAudio) {
        stateNotifier.value = currentState.copyWith(isLoadingAudio: true);
      }
      _sendCommand(
        UtteranceCompletedCommand(
          nextIndex: nextIndex,
          generation: _playbackGeneration,
        ),
      );
    }
  }

  void _completeGracefulPauseAtSentence(int targetSentenceIndex) {
    final total = currentState.totalSentences;
    final clampedIndex = total > 0
        ? targetSentenceIndex.clamp(0, total - 1)
        : targetSentenceIndex;
    final cachedNext = _prebufferedQueue[clampedIndex];

    _pauseAfterCurrentSentence = false;
    _pausedAtSentenceBoundary = true;
    _mediaSessionBridge.clearTransientInterruption();
    unawaited(_mediaSessionBridge.releaseAudioSession());
    _bumpGenerationAndCleanupTempFiles();
    _awaitingSentenceIndex = clampedIndex;
    _enqueuePlayerOpSafe(_audioPlayer.stop);

    final s = currentState;
    stateNotifier.value = s.copyWith(
      playbackState: TtsPlaybackState.paused,
      isLoadingAudio: false,
      currentSentenceIndex: clampedIndex,
      currentSentenceText:
          (cachedNext != null && cachedNext.sentenceText.isNotEmpty)
          ? cachedNext.sentenceText
          : s.currentSentenceText,
      currentSentenceStartAnchor:
          cachedNext?.startAnchor ?? s.currentSentenceStartAnchor,
      currentSentenceEndAnchor:
          cachedNext?.endAnchor ?? s.currentSentenceEndAnchor,
    );

    _sendCommand(
      PauseAtSentenceCommand(clampedIndex, generation: _playbackGeneration),
    );
    _onGracefulPauseCompleted?.call(clampedIndex);
  }

  /// Starts a live on-device voice preview isolated from book playback state.
  ///
  /// Suspends any active book playback safely (marking `_pausedAtSentenceBoundary`
  /// and clearing book playback flags before stopping `_audioPlayer`) so the
  /// reading session is preserved and `onPlayerComplete` cannot advance the book.
  Future<void> previewVoice(
    TtsVoiceModel voice, {
    String text = kVoicePreviewSampleText,
    double? rate,
    double? pitch,
  }) async {
    if (_isDisposed) return;

    // 1. Suspend active book playback safely without clearing activeDocument.
    if (currentState.isPlaying || _isAudioPlaying || _isWaitingForAudio) {
      pause();
      _pausedAtSentenceBoundary = true;
      _isAudioPlaying = false;
      _isWaitingForAudio = false;
      _armedPlayToken = null;
      _activePlayToken++;
      _cancelCompletionWatchdog();
      _enqueuePlayerOpSafe(_audioPlayer.stop);
    } else if (currentState.isPaused) {
      _pausedAtSentenceBoundary = true;
      _isAudioPlaying = false;
      _isWaitingForAudio = false;
      _armedPlayToken = null;
      _activePlayToken++;
      _cancelCompletionWatchdog();
    }

    // 2. Cancel any prior preview request and schedule cleanup of stale preview files.
    final reqId = ++_previewRequestCounter;
    _activePreviewRequestId = reqId;
    _cancelPreviewWatchdog();
    _armedPreviewPlayToken = null;
    _previewPlayToken++;
    if (_isPreviewAudioPlaying) {
      _isPreviewAudioPlaying = false;
      _enqueuePlayerOpSafe(_audioPlayer.stop);
    }
    unawaited(_cleanupPreviewTempFiles());

    previewStateNotifier.value = VoicePreviewState(
      status: VoicePreviewStatus.loading,
      voiceId: voice.id,
      requestId: reqId,
    );

    final effectiveRate = rate ?? currentState.speechRate;
    final effectivePitch = pitch ?? currentState.pitch;

    try {
      await initialize();
    } catch (e) {
      if (_isDisposed || _activePreviewRequestId != reqId) return;
      _activePreviewRequestId = null;
      previewStateNotifier.value = VoicePreviewState(
        status: VoicePreviewStatus.error,
        voiceId: voice.id,
        requestId: reqId,
        errorMessage: 'Failed to start TTS worker: $e',
      );
      return;
    }

    if (_isDisposed || _activePreviewRequestId != reqId) return;

    _sendCommand(
      PreviewVoiceCommand(
        voice: voice,
        text: text,
        requestId: reqId,
        rate: effectiveRate,
        pitch: effectivePitch,
        rootIsolateToken: RootIsolateToken.instance,
        accelerationMode: _accelerationMode,
      ),
    );
  }

  /// Stops any active or loading voice preview and removes preview temp files.
  void stopPreview({bool unloadNonActivePreviewEngine = false}) {
    final hasActivePreview =
        _activePreviewRequestId != null ||
        _isPreviewAudioPlaying ||
        previewStateNotifier.value.status != VoicePreviewStatus.idle;
    if (!hasActivePreview && !unloadNonActivePreviewEngine) return;

    final cancelId = ++_previewRequestCounter;
    _activePreviewRequestId = null;
    _cancelPreviewWatchdog();
    _armedPreviewPlayToken = null;
    _previewPlayToken++;
    if (_isPreviewAudioPlaying) {
      _isPreviewAudioPlaying = false;
      _enqueuePlayerOpSafe(_audioPlayer.stop);
    }
    if (!_isDisposed) {
      previewStateNotifier.value = const VoicePreviewState.idle();
    }
    unawaited(_cleanupPreviewTempFiles());

    if (_toIsolatePort != null) {
      _toIsolatePort!.send(
        CancelPreviewCommand(
          requestId: cancelId,
          unloadIfNonActive: unloadNonActivePreviewEngine,
        ),
      );
    }
  }

  void _cancelPreviewWatchdog() {
    _previewWatchdog?.cancel();
    _previewWatchdog = null;
  }

  void _armPreviewWatchdog(int token, int reqId, int durationMs) {
    _cancelPreviewWatchdog();
    if (durationMs <= 0) return;
    final timeout =
        Duration(milliseconds: durationMs) + _computeWatchdogGrace(durationMs);
    _previewWatchdog = Timer(timeout, () {
      _previewWatchdog = null;
      if (_isDisposed ||
          !_isPreviewAudioPlaying ||
          _activePreviewRequestId != reqId ||
          _armedPreviewPlayToken != token) {
        return;
      }
      unawaited(
        _onPreviewPlaybackComplete(expectedToken: token, fromWatchdog: true),
      );
    });
  }

  Future<Directory> _getPreviewTempDir() async {
    final tempRoot = await _getTempRootDir();
    return Directory('${tempRoot.path}/kawi_tts_preview');
  }

  Future<void> _cleanupPreviewTempFiles({int? keepRequestId}) {
    final prev = _previewCleanupQueue;
    Future<void> run() async {
      try {
        final dir = await _getPreviewTempDir();
        if (!await dir.exists()) return;
        if (keepRequestId == null) {
          try {
            await dir.delete(recursive: true);
          } catch (_) {}
          return;
        }
        final keepName = 'preview_$keepRequestId.wav';
        await for (final entity in dir.list(followLinks: false)) {
          final name = entity.path.split(Platform.pathSeparator).last;
          if (name != keepName) {
            try {
              await entity.delete(recursive: true);
            } catch (_) {}
          }
        }
      } catch (_) {}
    }

    final future = (prev == _completedFuture ? run() : prev.then((_) => run()))
        .catchError((Object _) {});
    _previewCleanupQueue = future;
    future.whenComplete(() {
      if (identical(_previewCleanupQueue, future)) {
        _previewCleanupQueue = _completedFuture;
      }
    });
    return future;
  }

  Future<void> _handlePreviewAudioBytes(PreviewAudioBytesEvent event) async {
    if (_isDisposed || event.requestId != _activePreviewRequestId) {
      return;
    }

    final wavBytes = event.materializeWavBytes();
    if (wavBytes.isEmpty) {
      _handlePreviewFailed(
        PreviewFailedEvent(
          requestId: event.requestId,
          voiceId: event.voiceId,
          errorMessage: 'Preview synthesis produced no audio.',
        ),
      );
      return;
    }

    final reqId = event.requestId;
    final token = ++_previewPlayToken;
    final effectiveDurationMs = event.durationMs > 0
        ? event.durationMs
        : estimateWavDurationMs(wavBytes);

    bool isStale() =>
        _isDisposed ||
        _activePreviewRequestId != reqId ||
        _previewPlayToken != token;

    File? previewFile;
    try {
      final dir = await _getPreviewTempDir();
      if (isStale()) return;
      await dir.create(recursive: true);
      if (isStale()) return;
      previewFile = File('${dir.path}/preview_$reqId.wav');
      await previewFile.writeAsBytes(wavBytes, flush: true);
      if (isStale()) {
        try {
          if (await previewFile.exists()) {
            await previewFile.delete();
          }
        } catch (_) {}
        return;
      }

      await _enqueuePlayerOp(
        () => _audioPlayer.play(DeviceFileSource(previewFile!.path)),
      );
      if (isStale()) {
        _enqueuePlayerOpSafe(_audioPlayer.stop);
        try {
          if (await previewFile.exists()) {
            await previewFile.delete();
          }
        } catch (_) {}
        return;
      }

      _isPreviewAudioPlaying = true;
      _armedPreviewPlayToken = token;
      previewStateNotifier.value = VoicePreviewState(
        status: VoicePreviewStatus.playing,
        voiceId: event.voiceId,
        requestId: reqId,
      );
      _armPreviewWatchdog(token, reqId, effectiveDurationMs);
    } catch (e, st) {
      if (isStale()) return;
      AppLogger.e('[AudioPlaybackService] Preview playback failed: $e', e, st);
      if (previewFile != null) {
        try {
          if (await previewFile.exists()) {
            await previewFile.delete();
          }
        } catch (_) {}
      }
      _activePreviewRequestId = null;
      _isPreviewAudioPlaying = false;
      _armedPreviewPlayToken = null;
      _cancelPreviewWatchdog();
      previewStateNotifier.value = VoicePreviewState(
        status: VoicePreviewStatus.error,
        voiceId: event.voiceId,
        requestId: reqId,
        errorMessage: 'Preview playback failed: $e',
      );
    }
  }

  void _handlePreviewFailed(PreviewFailedEvent event) {
    if (_isDisposed || event.requestId != _activePreviewRequestId) {
      return;
    }
    _activePreviewRequestId = null;
    _isPreviewAudioPlaying = false;
    _armedPreviewPlayToken = null;
    _cancelPreviewWatchdog();
    unawaited(_cleanupPreviewTempFiles());
    previewStateNotifier.value = VoicePreviewState(
      status: VoicePreviewStatus.error,
      voiceId: event.voiceId,
      requestId: event.requestId,
      errorMessage: event.errorMessage,
    );
  }

  Future<void> _onPreviewPlaybackComplete({
    int? expectedToken,
    bool fromWatchdog = false,
  }) async {
    if (_isDisposed || !_isPreviewAudioPlaying || _armedPreviewPlayToken == null) {
      return;
    }
    if (expectedToken != null && expectedToken != _armedPreviewPlayToken) {
      return;
    }

    final completedReqId = _activePreviewRequestId;
    _isPreviewAudioPlaying = false;
    _armedPreviewPlayToken = null;
    _cancelPreviewWatchdog();

    if (fromWatchdog) {
      try {
        await _enqueuePlayerOp(() async {
          await _audioPlayer.stop();
          try {
            await _audioPlayer.release();
          } catch (_) {}
        });
      } catch (_) {}
    } else if (!kIsWeb &&
        Platform.isWindows &&
        !Platform.environment.containsKey('FLUTTER_TEST')) {
      try {
        await _enqueuePlayerOp(_audioPlayer.stop);
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }

    unawaited(_cleanupPreviewTempFiles());

    if (!_isDisposed && _activePreviewRequestId == completedReqId) {
      _activePreviewRequestId = null;
      previewStateNotifier.value = const VoicePreviewState.idle();
    }
  }

  /// Sets the active voice model and informs the isolate.
  void setActiveVoice(
    TtsVoiceModel? voice, {
    bool initializeImmediately = false,
  }) {
    if (!initializeImmediately &&
        _activeVoice?.id == voice?.id &&
        _activeVoice?.engineType == voice?.engineType &&
        _activeVoice?.voiceStyle == voice?.voiceStyle &&
        _activeVoice?.localPath == voice?.localPath) {
      return;
    }
    stopPreview();
    AppLogger.d(
      '>>> [Kawi TTS] setActiveVoice called (voice: ${voice?.name}, engine: ${voice?.engineType}, installed: ${voice?.isInstalled}, initImmediately: $initializeImmediately) <<<',
    );
    final wasPlaying = currentState.isPlaying || _isAudioPlaying;
    _activeVoice = voice;
    _bumpGenerationAndCleanupTempFiles();
    final waitForVoiceSwitch = wasPlaying && voice != null;
    if (waitForVoiceSwitch) {
      _isWaitingForAudio = true;
      _awaitingSentenceIndex = currentState.currentSentenceIndex;
      _enqueuePlayerOpSafe(_audioPlayer.stop);
    }
    stateNotifier.value = stateNotifier.value.copyWith(
      activeVoice: voice,
      hasInstalledModels: voice != null,
      isLoadingAudio: waitForVoiceSwitch,
    );

    _sendCommand(
      ConfigureVoiceCommand(
        voice: voice,
        rootIsolateToken: RootIsolateToken.instance,
        initializeImmediately: initializeImmediately,
        generation: _playbackGeneration,
        accelerationMode: _accelerationMode,
      ),
    );
  }

  /// Updates the Android ONNX Runtime hardware acceleration preference and
  /// forwards it to the TTS worker isolate.
  void setAccelerationMode(TtsAccelerationMode mode) {
    if (_accelerationMode == mode) return;
    _accelerationMode = mode;
    telemetryNotifier.value = telemetryNotifier.value.copyWith(
      requestedMode: mode,
    );
    if (_toIsolatePort == null) {
      _pendingCommands.removeWhere(
        (cmd) => cmd is ConfigureAccelerationCommand,
      );
    }
    _sendCommand(
      ConfigureAccelerationCommand(mode, generation: _playbackGeneration),
    );
  }

  /// Clears any persisted EP blacklist entries and notifies the worker isolate.
  Future<void> resetAccelerationBlacklist() async {
    await TtsAccelerationGuard.clearPersistedFiles();
    telemetryNotifier.value = telemetryNotifier.value.copyWith(
      hasBlacklistedEp: false,
      blacklistedEps: const [],
      clearFallbackReason: true,
    );
    _sendCommand(ResetEpBlacklistCommand(generation: _playbackGeneration));
  }

  /// Loads text into the worker queue, replacing soft line breaks within paragraphs.
  void loadText(String text, {int startSentenceIndex = 0}) {
    _pauseAfterCurrentSentence = false;
    _pausedAtSentenceBoundary = false;
    _bumpGenerationAndCleanupTempFiles();
    _hasPendingLoad = true;
    _awaitingSentenceIndex = startSentenceIndex;
    _awaitingIndexPinned = true;
    final normalized = TtsTextNormalizer.normalizeParagraphWhitespace(text);
    AppLogger.d(
      '[Kawi TTS] loadText called with ${normalized.length} chars (startSentenceIndex: $startSentenceIndex)',
    );
    _sendCommand(
      LoadTextCommand(
        normalized,
        startSentenceIndex: startSentenceIndex,
        generation: _playbackGeneration,
      ),
    );
  }

  /// Loads pre-segmented anchor-aware chunks into the worker queue.
  void loadChunks(List<SentenceChunk> chunks, {int startSentenceIndex = 0}) {
    _pauseAfterCurrentSentence = false;
    _pausedAtSentenceBoundary = false;
    _bumpGenerationAndCleanupTempFiles();
    _hasPendingLoad = true;
    _awaitingSentenceIndex = startSentenceIndex;
    _awaitingIndexPinned = true;
    AppLogger.d(
      '[Kawi TTS] loadChunks called with ${chunks.length} chunks (startSentenceIndex: $startSentenceIndex)',
    );
    _sendCommand(
      LoadChunksCommand(
        chunks,
        startSentenceIndex: startSentenceIndex,
        generation: _playbackGeneration,
      ),
    );
  }

  /// Loads text and immediately starts playback.
  void speak(String text, {int startSentenceIndex = 0}) {
    loadText(text, startSentenceIndex: startSentenceIndex);
    play();
  }

  /// Loads anchor-aware chunks and immediately starts playback.
  void speakChunks(List<SentenceChunk> chunks, {int startSentenceIndex = 0}) {
    loadChunks(chunks, startSentenceIndex: startSentenceIndex);
    play();
  }

  /// Starts or resumes playback.
  void play() {
    stopPreview();
    initialize();
    AppLogger.d(
      '[Kawi TTS] play called (hasVoice: ${_activeVoice != null}, isPaused: ${currentState.isPaused})',
    );
    if (_activeVoice == null && !currentState.hasInstalledModels) {
      AppLogger.w(
        '[AudioPlaybackService] Play aborted: No TTS engine downloaded.',
      );
      stateNotifier.value = stateNotifier.value.copyWith(
        errorMessage: 'No TTS engine downloaded.',
        playbackState: TtsPlaybackState.stopped,
        isLoadingAudio: false,
      );
      return;
    }

    unawaited(_mediaSessionBridge.prepareForPlayback());
    _mediaSessionBridge.clearTransientInterruption();

    if (currentState.isPaused && !_hasPendingLoad) {
      if (_pausedAtSentenceBoundary) {
        _pausedAtSentenceBoundary = false;
        _isAudioPlaying = false;
        _isWaitingForAudio = true;
        if (!_awaitingIndexPinned) {
          _awaitingSentenceIndex = currentState.currentSentenceIndex;
        }
        stateNotifier.value = currentState.copyWith(
          playbackState: TtsPlaybackState.playing,
          isLoadingAudio: true,
        );
      } else {
        _isAudioPlaying = true;
        final resumeToken = _activePlayToken;
        _armedPlayToken = resumeToken;
        stateNotifier.value = currentState.copyWith(
          playbackState: TtsPlaybackState.playing,
          isLoadingAudio: false,
        );
        _armCompletionWatchdog(
          resumeToken,
          _playbackGeneration,
          _activeChunkDurationMs,
        );
        _enqueuePlayerOpSafe(_audioPlayer.resume);
      }
    } else if (!_isAudioPlaying) {
      _hasPendingLoad = false;
      _pausedAtSentenceBoundary = false;
      _isWaitingForAudio = true;
      if (!_awaitingIndexPinned) {
        _awaitingSentenceIndex = currentState.currentSentenceIndex;
      }
      if (!currentState.isLoadingAudio || currentState.isPaused) {
        stateNotifier.value = currentState.copyWith(
          playbackState: currentState.isPaused
              ? TtsPlaybackState.playing
              : currentState.playbackState,
          isLoadingAudio: true,
        );
      }
    }

    _sendCommand(PlayCommand(generation: _playbackGeneration));
  }

  /// Pauses playback on the main thread and instructs the isolate.
  ///
  /// Pass [clearTransientInterruption] as `false` when pausing for a transient
  /// OS audio-focus interruption so auto-resume remains armed; manual user
  /// pauses keep the default `true` to cancel pending auto-resume.
  void pause({bool clearTransientInterruption = true}) {
    _pauseAfterCurrentSentence = false;
    if (clearTransientInterruption) {
      _mediaSessionBridge.clearTransientInterruption();
    }
    final wasAudioPlaying = _isAudioPlaying;
    final wasWaitingForAudio = _isWaitingForAudio;
    final wasLoadingOrPlaying =
        currentState.isPlaying || wasAudioPlaying || wasWaitingForAudio;

    if (!wasLoadingOrPlaying && !currentState.isPaused) {
      if (currentState.isLoadingAudio) {
        stateNotifier.value = currentState.copyWith(isLoadingAudio: false);
      }
      _enqueuePlayerOpSafe(_audioPlayer.pause);
      return;
    }

    if (currentState.isPaused &&
        _pausedAtSentenceBoundary &&
        !wasLoadingOrPlaying) {
      return;
    }

    final shouldMarkSentenceBoundary =
        _pausedAtSentenceBoundary ||
        (!wasAudioPlaying && (wasWaitingForAudio || !currentState.isPaused));
    _pausedAtSentenceBoundary = shouldMarkSentenceBoundary;

    _cancelCompletionWatchdog(recordElapsed: wasAudioPlaying);
    _isAudioPlaying = false;
    _isWaitingForAudio = false;
    _armedPlayToken = null;
    _activePlayToken++;

    if (!wasAudioPlaying && (wasWaitingForAudio || currentState.isPlaying)) {
      final targetIndex = _awaitingIndexPinned || wasWaitingForAudio
          ? _awaitingSentenceIndex
          : (_activePlayingIndex ?? currentState.currentSentenceIndex);
      _bumpGenerationAndCleanupTempFiles();
      _awaitingSentenceIndex = targetIndex;
      _awaitingIndexPinned = true;
      stateNotifier.value = currentState.copyWith(
        playbackState: TtsPlaybackState.paused,
        isLoadingAudio: false,
        currentSentenceIndex: targetIndex,
      );
      _enqueuePlayerOpSafe(_audioPlayer.stop);
      _sendCommand(
        PauseAtSentenceCommand(targetIndex, generation: _playbackGeneration),
      );
      return;
    }

    if (wasLoadingOrPlaying || currentState.isLoadingAudio) {
      stateNotifier.value = currentState.copyWith(
        playbackState: TtsPlaybackState.paused,
        isLoadingAudio: false,
      );
    }
    _enqueuePlayerOpSafe(_audioPlayer.pause);
    _sendCommand(PauseCommand(generation: _playbackGeneration));
  }

  /// Stops playback on the main thread and instructs the isolate.
  void stop() {
    stopPreview();
    _pauseAfterCurrentSentence = false;
    _pausedAtSentenceBoundary = false;
    _mediaSessionBridge.clearTransientInterruption();
    unawaited(_mediaSessionBridge.releaseAudioSession());
    _bumpGenerationAndCleanupTempFiles();
    _awaitingSentenceIndex = currentState.currentSentenceIndex;
    if (currentState.isLoadingAudio) {
      stateNotifier.value = currentState.copyWith(isLoadingAudio: false);
    }
    _enqueuePlayerOpSafe(_audioPlayer.stop);
    _sendCommand(StopCommand(generation: _playbackGeneration));
  }

  /// Advances to the next sentence chunk.
  void nextSentence() {
    _pauseAfterCurrentSentence = false;
    final wasPaused = currentState.isPaused;
    _pausedAtSentenceBoundary = wasPaused;
    _bumpGenerationAndCleanupTempFiles();
    final target = (currentState.currentSentenceIndex + 1).clamp(
      0,
      currentState.totalSentences > 0 ? currentState.totalSentences - 1 : 0,
    );
    _awaitingSentenceIndex = target;
    _awaitingIndexPinned = wasPaused;
    if (currentState.isPlaying) {
      _isWaitingForAudio = true;
      if (!currentState.isLoadingAudio) {
        stateNotifier.value = currentState.copyWith(isLoadingAudio: true);
      }
    }
    _enqueuePlayerOpSafe(_audioPlayer.stop);
    _sendCommand(NextSentenceCommand(generation: _playbackGeneration));
  }

  /// Rewinds to the previous sentence chunk.
  void previousSentence() {
    _pauseAfterCurrentSentence = false;
    final wasPaused = currentState.isPaused;
    _pausedAtSentenceBoundary = wasPaused;
    _bumpGenerationAndCleanupTempFiles();
    final target = (currentState.currentSentenceIndex - 1).clamp(
      0,
      currentState.totalSentences > 0 ? currentState.totalSentences - 1 : 0,
    );
    _awaitingSentenceIndex = target;
    _awaitingIndexPinned = wasPaused;
    if (currentState.isPlaying) {
      _isWaitingForAudio = true;
      if (!currentState.isLoadingAudio) {
        stateNotifier.value = currentState.copyWith(isLoadingAudio: true);
      }
    }
    _enqueuePlayerOpSafe(_audioPlayer.stop);
    _sendCommand(PreviousSentenceCommand(generation: _playbackGeneration));
  }

  /// Seeks to a specific sentence chunk by index.
  void seekSentence(int sentenceIndex) {
    _pauseAfterCurrentSentence = false;
    final wasPaused = currentState.isPaused;
    _pausedAtSentenceBoundary = wasPaused;
    _bumpGenerationAndCleanupTempFiles();
    _awaitingSentenceIndex = sentenceIndex;
    _awaitingIndexPinned = wasPaused;
    if (currentState.isPlaying) {
      _isWaitingForAudio = true;
      if (!currentState.isLoadingAudio) {
        stateNotifier.value = currentState.copyWith(isLoadingAudio: true);
      }
    }
    _enqueuePlayerOpSafe(_audioPlayer.stop);
    _sendCommand(
      SeekSentenceCommand(sentenceIndex, generation: _playbackGeneration),
    );
  }

  /// Adjusts speech rate (0.5 to 2.0).
  void setSpeechRate(double rate) {
    _bumpGenerationAndCleanupTempFiles();
    _awaitingSentenceIndex = currentState.currentSentenceIndex;
    stateNotifier.value = stateNotifier.value.copyWith(speechRate: rate);
    if (_toIsolatePort == null) {
      _pendingCommands.removeWhere((cmd) => cmd is SetRateCommand);
    }
    _sendCommand(SetRateCommand(rate, generation: _playbackGeneration));
  }

  /// Adjusts pitch (0.5 to 2.0).
  void setPitch(double pitch) {
    _bumpGenerationAndCleanupTempFiles();
    _awaitingSentenceIndex = currentState.currentSentenceIndex;
    stateNotifier.value = stateNotifier.value.copyWith(pitch: pitch);
    if (_toIsolatePort == null) {
      _pendingCommands.removeWhere((cmd) => cmd is SetPitchCommand);
    }
    _sendCommand(SetPitchCommand(pitch, generation: _playbackGeneration));
  }

  /// Cleans up player resources and isolates.
  void dispose() {
    if (_isDisposed) return;
    _isDisposed = true;
    _playbackGeneration++;
    _activePlayToken++;
    _pauseAfterCurrentSentence = false;
    _pausedAtSentenceBoundary = false;
    _shouldGracefullyPauseNow = null;
    _onGracefulPauseCompleted = null;
    _initFuture = null;
    _isInitialized = false;
    _isAudioPlaying = false;
    _isWaitingForAudio = false;
    _activePlayingIndex = null;
    _armedPlayToken = null;
    _cancelCompletionWatchdog();
    _cancelPreviewWatchdog();
    _activePreviewRequestId = null;
    _isPreviewAudioPlaying = false;
    _armedPreviewPlayToken = null;
    final existingTempRootFuture = _tempRootDirFuture;
    _tempRootDirFuture = null;
    _ensuredGeneration = null;
    _ensuredGenerationDirFuture = null;
    _clearPrebufferedQueue();
    _playerCompleteSubscription?.cancel();
    _playerCompleteSubscription = null;
    try {
      _audioPlayer.stop();
      _audioPlayer.dispose();
    } catch (_) {}
    if (existingTempRootFuture != null) {
      unawaited(_cleanupTempFiles(tempRootOverride: existingTempRootFuture));
      unawaited(
        existingTempRootFuture.then((root) async {
          try {
            final previewDir = Directory('${root.path}/kawi_tts_preview');
            if (await previewDir.exists()) {
              await previewDir.delete(recursive: true);
            }
          } catch (_) {}
        }).catchError((Object _) {}),
      );
    }
    _sendCommand(const DisposeCommand());
    final pendingInit = _initCompleter;
    _initCompleter = null;
    if (pendingInit != null && !pendingInit.isCompleted) {
      pendingInit.complete();
    }
    unawaited(_fromIsolateSub?.cancel());
    _fromIsolateSub = null;
    _fromIsolatePort?.close();
    _fromIsolatePort = null;
    _toIsolatePort = null;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    stateNotifier.removeListener(_syncMediaSessionState);
    unawaited(_mediaSessionBridge.dispose());
    telemetryNotifier.dispose();
    previewStateNotifier.dispose();
    stateNotifier.dispose();
  }
}
