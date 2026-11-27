import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../../../core/utils/logger.dart';
import '../../reader/models/reading_anchor.dart';
import '../models/tts_models.dart';
import 'tts_isolate_worker.dart';
import 'tts_text_normalizer.dart';

class _ReadyAudioChunk {
  final int sentenceIndex;
  final Uint8List wavBytes;
  final int durationMs;
  final List<SentenceWord> words;
  final String sentenceText;
  final ReadingAnchor? startAnchor;
  final ReadingAnchor? endAnchor;
  final Future<String>? filePathFuture;

  _ReadyAudioChunk({
    required this.sentenceIndex,
    required this.wavBytes,
    required this.durationMs,
    required this.words,
    required this.sentenceText,
    required this.startAnchor,
    required this.endAnchor,
    this.filePathFuture,
  });
}

/// Coordinator service managing the TTS isolate, voice configuration,
/// playback state, word-boundary events, and main UI thread audio playback.
///
/// Acts as the single authoritative owner of sentence playback progression
/// and active `TtsState` sentence/anchor fields during playback.
class AudioPlaybackService {
  AudioPlaybackService({
    AudioPlayer? audioPlayer,
    @visibleForTesting void Function(SendPort)? workerEntryPoint,
  }) : _audioPlayer = audioPlayer ?? AudioPlayer(),
       _workerEntryPoint = workerEntryPoint ?? TtsIsolateWorker.entryPoint;

  final AudioPlayer _audioPlayer;
  final void Function(SendPort) _workerEntryPoint;
  StreamSubscription<void>? _playerCompleteSubscription;
  StreamSubscription<Duration>? _positionSubscription;
  bool _isAudioPlaying = false;
  bool _isWaitingForAudio = false;
  int? _activePlayingIndex;
  int _awaitingSentenceIndex = 0;
  int _activePlayToken = 0;

  final Map<int, _ReadyAudioChunk> _prebufferedQueue = {};
  List<SentenceWord> _activeWords = const [];
  int _activeWordIndex = -1;
  int _playbackGeneration = 1;
  int _underrunCount = 0;

  bool get hasPrebufferedAudio => _prebufferedQueue.isNotEmpty;
  int? get prebufferedSentenceIndex => _prebufferedQueue.isEmpty
      ? null
      : _prebufferedQueue.keys.reduce((a, b) => a < b ? a : b);

  AudioPlayer get audioPlayer => _audioPlayer;

  Isolate? _isolate;
  SendPort? _toIsolatePort;
  final ReceivePort _fromIsolatePort = ReceivePort();
  final List<TtsCommand> _pendingCommands = [];

  final ValueNotifier<TtsState> stateNotifier = ValueNotifier<TtsState>(
    const TtsState(),
  );

  /// Emits only when the active spoken word changes, avoiding full-screen rebuilds.
  final ValueNotifier<ActiveWordHighlight?> activeWordNotifier =
      ValueNotifier<ActiveWordHighlight?>(null);

  /// Debug/profile telemetry snapshot.
  final ValueNotifier<TtsTelemetrySnapshot> telemetryNotifier =
      ValueNotifier<TtsTelemetrySnapshot>(const TtsTelemetrySnapshot());

  final StreamController<WordBoundaryEvent> _wordBoundaryController =
      StreamController<WordBoundaryEvent>.broadcast();
  Stream<WordBoundaryEvent> get wordBoundaryStream =>
      _wordBoundaryController.stream;

  final StreamController<AudioBufferEvent> _audioBufferController =
      StreamController<AudioBufferEvent>.broadcast();
  Stream<AudioBufferEvent> get audioBufferStream =>
      _audioBufferController.stream;

  bool _isInitialized = false;
  Future<void>? _initFuture;
  TtsVoiceModel? _activeVoice;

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
    _playerCompleteSubscription = _audioPlayer.onPlayerComplete.listen((_) {
      _onAudioPlaybackComplete();
    });
    _positionSubscription = _audioPlayer.onPositionChanged.listen(
      _onPositionChanged,
    );

    final completer = Completer<void>();

    _fromIsolatePort.listen((message) {
      if (message is IsolateReadyEvent) {
        _toIsolatePort = message.isolateSendPort;

        final rootToken = RootIsolateToken.instance;
        _toIsolatePort?.send(
          InitIsolateCommand(
            _fromIsolatePort.sendPort,
            rootIsolateToken: rootToken,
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
            wavBytes: message.wavBytes,
            durationMs: message.durationMs,
            words: message.words,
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
            wavBytes: message.wavBytes,
            durationMs: message.durationMs,
            words: message.words,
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
      } else if (message is WordBoundaryEvent) {
        if (message.generation != 0 &&
            message.generation != _playbackGeneration) {
          return;
        }
        _wordBoundaryController.add(message);
      } else if (message is AudioBufferEvent) {
        if (message.generation != 0 &&
            message.generation != _playbackGeneration) {
          return;
        }
        _audioBufferController.add(message);
      } else if (message is TtsTelemetryEvent) {
        if (!kReleaseMode) {
          telemetryNotifier.value = TtsTelemetrySnapshot(
            ttfaMs: message.snapshot.ttfaMs,
            lastSynthesisMs: message.snapshot.lastSynthesisMs,
            lastAudioDurationMs: message.snapshot.lastAudioDurationMs,
            rtf: message.snapshot.rtf,
            underrunCount: _underrunCount,
            ringBufferDepth: message.snapshot.ringBufferDepth,
          );
          AppLogger.d('[TTS Telemetry] ${telemetryNotifier.value}');
        }
      } else if (message is PauseAudioEvent) {
        if (message.generation != 0 &&
            message.generation != _playbackGeneration) {
          return;
        }
        try {
          _audioPlayer.pause();
        } catch (_) {}
      } else if (message is StopAudioEvent) {
        if (message.generation != 0 &&
            message.generation != _playbackGeneration) {
          return;
        }
        _isAudioPlaying = false;
        _isWaitingForAudio = false;
        _activePlayingIndex = null;
        _activePlayToken++;
        _clearWordTracking();
        _prebufferedQueue.clear();
        try {
          _audioPlayer.stop();
        } catch (_) {}
      } else if (message is TtsErrorEvent) {
        debugPrint(
          '[AudioPlaybackService] TTS Isolate Error: ${message.errorMessage}',
        );
        _isAudioPlaying = false;
        _isWaitingForAudio = false;
        _activePlayingIndex = null;
        _clearWordTracking();
        stateNotifier.value = stateNotifier.value.copyWith(
          errorMessage: message.errorMessage,
          playbackState: TtsPlaybackState.stopped,
        );
      }
    });

    _isolate = await Isolate.spawn(
      _workerEntryPoint,
      _fromIsolatePort.sendPort,
    );

    await completer.future;
    _isInitialized = true;
  }

  void _handleWorkerStateUpdate(TtsState workerState) {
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
        errorMessage: workerState.errorMessage,
      );
      return;
    }
    stateNotifier.value = workerState;
  }

  Future<Directory> _getTempRootDir() async {
    try {
      return await getTemporaryDirectory();
    } catch (_) {
      return Directory.systemTemp;
    }
  }

  Future<File> _getTempWavFile(int sentenceIndex, int generation) async {
    final tempDir = await _getTempRootDir();
    final genDir = Directory('${tempDir.path}/kawi_tts_g$generation');
    if (!genDir.existsSync()) {
      genDir.createSync(recursive: true);
    }
    return File('${genDir.path}/kawi_tts_temp_${sentenceIndex % 4}.wav');
  }

  void _bumpGenerationAndCleanupTempFiles() {
    _playbackGeneration++;
    _activePlayToken++;
    _isAudioPlaying = false;
    _isWaitingForAudio = false;
    _activePlayingIndex = null;
    _prebufferedQueue.clear();
    _clearWordTracking();
    unawaited(_cleanupTempFiles(keepGeneration: _playbackGeneration));
  }

  Future<void> _cleanupTempFiles({int? keepGeneration}) async {
    try {
      final tempDir = await _getTempRootDir();
      if (!tempDir.existsSync()) return;
      await for (final entity in tempDir.list(followLinks: false)) {
        final name = entity.path.split(Platform.pathSeparator).last;
        if (entity is Directory && name.startsWith('kawi_tts_g')) {
          final genStr = name.substring('kawi_tts_g'.length);
          final gen = int.tryParse(genStr);
          if (keepGeneration == null ||
              (gen != null && gen != keepGeneration)) {
            try {
              await entity.delete(recursive: true);
            } catch (_) {}
          }
        } else if (entity is File &&
            name.startsWith('kawi_tts_temp_') &&
            name.endsWith('.wav')) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  void _enqueueOrPlayChunk(_ReadyAudioChunk chunk, {bool isPrebuffer = false}) {
    if (chunk.wavBytes.isEmpty) {
      if (!isPrebuffer) {
        stop();
      }
      return;
    }

    // Drop already-played chunks
    if (chunk.sentenceIndex < _awaitingSentenceIndex && !_isWaitingForAudio) {
      return;
    }
    if (_isWaitingForAudio && chunk.sentenceIndex < _awaitingSentenceIndex) {
      return;
    }

    // If waiting for this exact sentence (startup or underrun recovery), play immediately
    if (_isWaitingForAudio && chunk.sentenceIndex == _awaitingSentenceIndex) {
      _prebufferedQueue.remove(chunk.sentenceIndex);
      unawaited(_startPlayingChunk(chunk));
      return;
    }

    // Direct PlayAudioBytesEvent when not currently playing or waiting
    if (!isPrebuffer && !_isAudioPlaying) {
      _prebufferedQueue.remove(chunk.sentenceIndex);
      unawaited(_startPlayingChunk(chunk));
      return;
    }

    // Otherwise cache into prebuffer queue (single writer for this sentenceIndex)
    final gen = _playbackGeneration;
    final fileFuture = () async {
      final tempFile = await _getTempWavFile(chunk.sentenceIndex, gen);
      await tempFile.writeAsBytes(chunk.wavBytes, flush: true);
      return tempFile.path;
    }();

    _prebufferedQueue[chunk.sentenceIndex] = _ReadyAudioChunk(
      sentenceIndex: chunk.sentenceIndex,
      wavBytes: chunk.wavBytes,
      durationMs: chunk.durationMs,
      words: chunk.words,
      sentenceText: chunk.sentenceText,
      startAnchor: chunk.startAnchor,
      endAnchor: chunk.endAnchor,
      filePathFuture: fileFuture,
    );
  }

  Future<void> _startPlayingChunk(_ReadyAudioChunk chunk) async {
    final token = ++_activePlayToken;
    final gen = _playbackGeneration;

    _isWaitingForAudio = false;
    _activePlayingIndex = chunk.sentenceIndex;
    _awaitingSentenceIndex = chunk.sentenceIndex + 1;

    // Synchronously update TtsState and reset activeWordNotifier to match this exact chunk
    _clearWordTracking();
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
      currentWord: '',
      activeWordStart: 0,
      activeWordEnd: 0,
    );
    _startWordTracking(chunk.words);

    try {
      final String filePath;
      if (chunk.filePathFuture != null) {
        filePath = await chunk.filePathFuture!;
      } else {
        final tempFile = await _getTempWavFile(chunk.sentenceIndex, gen);
        await tempFile.writeAsBytes(chunk.wavBytes, flush: true);
        filePath = tempFile.path;
      }

      if (gen != _playbackGeneration || token != _activePlayToken) {
        return;
      }

      _isAudioPlaying = true;
      await _audioPlayer.play(DeviceFileSource(filePath));
    } catch (e, st) {
      AppLogger.e('[AudioPlaybackService] AudioPlayer.play: $e', e, st);
      if (gen == _playbackGeneration && token == _activePlayToken) {
        _isAudioPlaying = false;
        stop();
      }
    }
  }

  /// Plays synthesized WAV bytes on the main thread via AudioPlayer.
  Future<void> playWavBytes(
    Uint8List wavBytes, {
    int sentenceIndex = 0,
    int durationMs = 0,
    List<SentenceWord> words = const [],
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
        words: words,
        sentenceText: sentenceText,
        startAnchor: startAnchor,
        endAnchor: endAnchor,
      ),
    );
  }

  void _startWordTracking(List<SentenceWord> words) {
    _activeWords = words;
    _activeWordIndex = -1;
    if (words.isNotEmpty) {
      _emitWordHighlight(0);
    } else {
      activeWordNotifier.value = null;
    }
  }

  void _clearWordTracking() {
    _activeWords = const [];
    _activeWordIndex = -1;
    activeWordNotifier.value = null;
  }

  void _onPositionChanged(Duration position) {
    if (!_isAudioPlaying || _activeWords.isEmpty) return;
    final posMs = position.inMilliseconds;

    var low = 0;
    var high = _activeWords.length - 1;
    var found = -1;
    while (low <= high) {
      final mid = (low + high) >> 1;
      final w = _activeWords[mid];
      if (posMs < w.startMs) {
        high = mid - 1;
      } else if (posMs >= w.endMs) {
        low = mid + 1;
      } else {
        found = mid;
        break;
      }
    }
    if (found != -1 && found != _activeWordIndex) {
      _emitWordHighlight(found);
    }
  }

  void _emitWordHighlight(int wordIndex) {
    if (wordIndex < 0 || wordIndex >= _activeWords.length) return;
    _activeWordIndex = wordIndex;
    final w = _activeWords[wordIndex];
    final anchor = currentState.currentSentenceStartAnchor;

    if (anchor != null && w.origStart >= 0 && w.origEnd > w.origStart) {
      activeWordNotifier.value = ActiveWordHighlight(
        chapterIndex: anchor.chapterIndex,
        paragraphIndex: anchor.paragraphIndex,
        charStart: w.origStart,
        charEnd: w.origEnd,
        sentenceIndex: currentState.currentSentenceIndex,
        word: w.word,
      );
    }
    _wordBoundaryController.add(
      WordBoundaryEvent(
        sentenceIndex: currentState.currentSentenceIndex,
        word: w.word,
        start: w.start,
        end: w.end,
        generation: _playbackGeneration,
      ),
    );
  }

  Future<void> _onAudioPlaybackComplete() async {
    if (!_isAudioPlaying) return;
    _isAudioPlaying = false;

    final completedIndex =
        _activePlayingIndex ?? currentState.currentSentenceIndex;
    final nextIndex = completedIndex + 1;

    if (currentState.totalSentences > 0 &&
        nextIndex >= currentState.totalSentences) {
      _activePlayingIndex = null;
      _isWaitingForAudio = false;
      _clearWordTracking();
      stateNotifier.value = currentState.copyWith(
        playbackState: TtsPlaybackState.completed,
        currentWord: '',
        activeWordStart: 0,
        activeWordEnd: 0,
      );
      _sendCommand(
        UtteranceCompletedCommand(
          nextIndex: nextIndex,
          generation: _playbackGeneration,
        ),
      );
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
      if (!kReleaseMode && currentState.totalSentences > nextIndex) {
        _underrunCount++;
      }
      _activePlayingIndex = null;
      _isWaitingForAudio = true;
      _awaitingSentenceIndex = nextIndex;
      _clearWordTracking();
      _sendCommand(
        UtteranceCompletedCommand(
          nextIndex: nextIndex,
          generation: _playbackGeneration,
        ),
      );
    }
  }

  /// Sets the active voice model and informs the isolate.
  void setActiveVoice(
    TtsVoiceModel? voice, {
    bool initializeImmediately = false,
  }) {
    AppLogger.d(
      '>>> [Kawi TTS] setActiveVoice called (voice: ${voice?.name}, engine: ${voice?.engineType}, installed: ${voice?.isInstalled}, initImmediately: $initializeImmediately) <<<',
    );
    _activeVoice = voice;
    _bumpGenerationAndCleanupTempFiles();
    stateNotifier.value = stateNotifier.value.copyWith(
      activeVoice: voice,
      hasInstalledModels: voice != null,
    );

    _sendCommand(
      ConfigureVoiceCommand(
        voice: voice,
        rootIsolateToken: RootIsolateToken.instance,
        initializeImmediately: initializeImmediately,
        generation: _playbackGeneration,
      ),
    );
  }

  /// Loads text into the worker queue, replacing soft line breaks within paragraphs.
  void loadText(String text, {int startSentenceIndex = 0}) {
    _bumpGenerationAndCleanupTempFiles();
    _awaitingSentenceIndex = startSentenceIndex;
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
    _bumpGenerationAndCleanupTempFiles();
    _awaitingSentenceIndex = startSentenceIndex;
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
      );
      return;
    }

    if (currentState.isPaused) {
      _isAudioPlaying = true;
      try {
        _audioPlayer.resume();
      } catch (_) {}
    } else if (!_isAudioPlaying) {
      _isWaitingForAudio = true;
      _awaitingSentenceIndex = currentState.currentSentenceIndex;
    }

    _sendCommand(PlayCommand(generation: _playbackGeneration));
  }

  /// Pauses playback on the main thread and instructs the isolate.
  void pause() {
    _isAudioPlaying = false;
    _isWaitingForAudio = false;
    try {
      _audioPlayer.pause();
    } catch (_) {}
    _sendCommand(PauseCommand(generation: _playbackGeneration));
  }

  /// Stops playback on the main thread and instructs the isolate.
  void stop() {
    _bumpGenerationAndCleanupTempFiles();
    _awaitingSentenceIndex = 0;
    try {
      _audioPlayer.stop();
    } catch (_) {}
    _sendCommand(StopCommand(generation: _playbackGeneration));
  }

  /// Advances to the next sentence chunk.
  void nextSentence() {
    _bumpGenerationAndCleanupTempFiles();
    final target = (currentState.currentSentenceIndex + 1).clamp(
      0,
      currentState.totalSentences > 0 ? currentState.totalSentences - 1 : 0,
    );
    _awaitingSentenceIndex = target;
    if (currentState.isPlaying) {
      _isWaitingForAudio = true;
    }
    try {
      _audioPlayer.stop();
    } catch (_) {}
    _sendCommand(NextSentenceCommand(generation: _playbackGeneration));
  }

  /// Rewinds to the previous sentence chunk.
  void previousSentence() {
    _bumpGenerationAndCleanupTempFiles();
    final target = (currentState.currentSentenceIndex - 1).clamp(
      0,
      currentState.totalSentences > 0 ? currentState.totalSentences - 1 : 0,
    );
    _awaitingSentenceIndex = target;
    if (currentState.isPlaying) {
      _isWaitingForAudio = true;
    }
    try {
      _audioPlayer.stop();
    } catch (_) {}
    _sendCommand(PreviousSentenceCommand(generation: _playbackGeneration));
  }

  /// Seeks to a specific sentence chunk by index.
  void seekSentence(int sentenceIndex) {
    _bumpGenerationAndCleanupTempFiles();
    _awaitingSentenceIndex = sentenceIndex;
    if (currentState.isPlaying) {
      _isWaitingForAudio = true;
    }
    try {
      _audioPlayer.stop();
    } catch (_) {}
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
    _initFuture = null;
    _isInitialized = false;
    _isAudioPlaying = false;
    _isWaitingForAudio = false;
    _activePlayingIndex = null;
    _prebufferedQueue.clear();
    _clearWordTracking();
    _playerCompleteSubscription?.cancel();
    _playerCompleteSubscription = null;
    _positionSubscription?.cancel();
    _positionSubscription = null;
    try {
      _audioPlayer.stop();
      _audioPlayer.dispose();
    } catch (_) {}
    unawaited(_cleanupTempFiles());
    _sendCommand(const DisposeCommand());
    _fromIsolatePort.close();
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _wordBoundaryController.close();
    _audioBufferController.close();
    activeWordNotifier.dispose();
    telemetryNotifier.dispose();
    stateNotifier.dispose();
  }
}
