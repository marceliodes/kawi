import 'dart:isolate';

import 'package:flutter/services.dart';

import '../../reader/models/reading_anchor.dart';

/// Short ~3-3.5s sample phrase synthesized live for voice auditioning & self-test.
const String kVoicePreviewSampleText =
    'The lantern flickered softly as the story began on a quiet evening.';

/// Playback states for live on-device voice preview.
enum VoicePreviewStatus { idle, loading, playing, error }

/// Reactive state of the active voice preview request.
class VoicePreviewState {
  const VoicePreviewState({
    this.status = VoicePreviewStatus.idle,
    this.voiceId,
    this.requestId = 0,
    this.errorMessage,
  });

  const VoicePreviewState.idle() : this();

  final VoicePreviewStatus status;
  final String? voiceId;
  final int requestId;
  final String? errorMessage;

  bool isLoadingVoice(String id) =>
      status == VoicePreviewStatus.loading && voiceId == id;
  bool isPlayingVoice(String id) =>
      status == VoicePreviewStatus.playing && voiceId == id;
  bool isActiveForVoice(String id) =>
      (status == VoicePreviewStatus.loading ||
          status == VoicePreviewStatus.playing) &&
      voiceId == id;
  bool get isBusy =>
      status == VoicePreviewStatus.loading ||
      status == VoicePreviewStatus.playing;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is VoicePreviewState &&
          runtimeType == other.runtimeType &&
          status == other.status &&
          voiceId == other.voiceId &&
          requestId == other.requestId &&
          errorMessage == other.errorMessage;

  @override
  int get hashCode => Object.hash(status, voiceId, requestId, errorMessage);

  @override
  String toString() =>
      'VoicePreviewState(status: $status, voiceId: $voiceId, requestId: $requestId${errorMessage != null ? ', error: $errorMessage' : ''})';
}

/// Supported offline TTS engine families.
enum TtsEngineType {
  kokoro,
  piper,
  mock;

  /// Concise 1-line resource/performance hint shown in TTS selectors.
  String? get resourceHint => switch (this) {
    TtsEngineType.piper =>
      'Lightweight & fast — best for battery and older devices',
    TtsEngineType.kokoro => 'Natural neural voice — higher CPU & RAM usage',
    TtsEngineType.mock => null,
  };

  /// Human-readable engine name for About, Diagnostics, and status UI.
  String get displayLabel => switch (this) {
    TtsEngineType.kokoro => 'Kokoro Neural',
    TtsEngineType.piper => 'Piper',
    TtsEngineType.mock => 'Mock',
  };
}

/// User-selectable Android TTS hardware acceleration policy.
enum TtsAccelerationMode {
  auto('Auto (Recommended)', 'Auto'),
  cpuOnly('CPU Only', 'CPU Only'),
  experimental('Experimental Acceleration', 'Experimental');

  const TtsAccelerationMode(this.label, this.shortLabel);

  final String label;
  final String shortLabel;
}

/// Represents a downloadable or installed TTS voice model.
class TtsVoiceModel {
  const TtsVoiceModel({
    required this.id,
    required this.name,
    required this.engineType,
    this.locale = 'en-US',
    this.isInstalled = false,
    this.isDefault = false,
    this.sizeBytes = 0,
    this.downloadUrl,
    this.localPath,
    this.description = '',
    this.voiceStyle,
  });

  final String id;
  final String name;
  final TtsEngineType engineType;
  final String locale;
  final bool isInstalled;
  final bool isDefault;
  final int sizeBytes;
  final String? downloadUrl;
  final String? localPath;
  final String description;
  final String? voiceStyle;

  TtsVoiceModel copyWith({
    String? id,
    String? name,
    TtsEngineType? engineType,
    String? locale,
    bool? isInstalled,
    bool? isDefault,
    int? sizeBytes,
    String? downloadUrl,
    String? localPath,
    String? description,
    String? voiceStyle,
  }) {
    return TtsVoiceModel(
      id: id ?? this.id,
      name: name ?? this.name,
      engineType: engineType ?? this.engineType,
      locale: locale ?? this.locale,
      isInstalled: isInstalled ?? this.isInstalled,
      isDefault: isDefault ?? this.isDefault,
      sizeBytes: sizeBytes ?? this.sizeBytes,
      downloadUrl: downloadUrl ?? this.downloadUrl,
      localPath: localPath ?? this.localPath,
      description: description ?? this.description,
      voiceStyle: voiceStyle ?? this.voiceStyle,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TtsVoiceModel &&
          runtimeType == other.runtimeType &&
          id == other.id;

  @override
  int get hashCode => id.hashCode;

  @override
  String toString() =>
      'TtsVoiceModel(id: $id, name: $name, engine: $engineType, installed: $isInstalled)';
}

/// Playback states for the TTS engine.
enum TtsPlaybackState { stopped, playing, paused, completed }

/// Input paragraph with its canonical chapter and paragraph indices.
class TtsParagraphInput {
  const TtsParagraphInput({
    required this.chapterIndex,
    required this.paragraphIndex,
    required this.text,
  });

  final int chapterIndex;
  final int paragraphIndex;
  final String text;
}

/// Maps a word token between TTS-normalized text and the original paragraph plainText.
class WordOffsetSpan {
  const WordOffsetSpan({
    required this.origStart,
    required this.origEnd,
    required this.normStart,
    required this.normEnd,
  });

  final int origStart;
  final int origEnd;
  final int normStart;
  final int normEnd;
}

/// Represents a parsed sentence/clause chunk with word offsets and optional document anchors.
class SentenceChunk {
  const SentenceChunk({
    required this.index,
    required this.text,
    required this.charStart,
    required this.charEnd,
    required this.words,
    this.startAnchor,
    this.endAnchor,
    this.wordSpans = const [],
  });

  final int index;
  final String text;
  final int charStart;
  final int charEnd;
  final List<String> words;
  final ReadingAnchor? startAnchor;
  final ReadingAnchor? endAnchor;
  final List<WordOffsetSpan> wordSpans;

  @override
  String toString() =>
      'SentenceChunk(index: $index, anchor: $startAnchor..$endAnchor, text: "$text")';
}

/// Telemetry snapshot for TTS synthesis, active EP backend, and streaming health.
class TtsTelemetrySnapshot {
  const TtsTelemetrySnapshot({
    this.ttfaMs = 0,
    this.lastSynthesisMs = 0,
    this.lastAudioDurationMs = 0,
    this.rtf = 0.0,
    this.medianRtf = 0.0,
    this.underrunCount = 0,
    this.ringBufferDepth = 0,
    this.engineType,
    this.requestedMode = TtsAccelerationMode.auto,
    this.activeProvider = 'CPU',
    this.sessionInitMs = 0,
    this.intraOpThreads = 0,
    this.interOpThreads = 0,
    this.fallbackReason,
    this.hasBlacklistedEp = false,
    this.blacklistedEps = const [],
  });

  final int ttfaMs;
  final int lastSynthesisMs;
  final int lastAudioDurationMs;
  final double rtf;
  final double medianRtf;
  final int underrunCount;
  final int ringBufferDepth;
  final TtsEngineType? engineType;
  final TtsAccelerationMode requestedMode;
  final String activeProvider;
  final int sessionInitMs;
  final int intraOpThreads;
  final int interOpThreads;
  final String? fallbackReason;
  final bool hasBlacklistedEp;
  final List<String> blacklistedEps;

  TtsTelemetrySnapshot copyWith({
    int? ttfaMs,
    int? lastSynthesisMs,
    int? lastAudioDurationMs,
    double? rtf,
    double? medianRtf,
    int? underrunCount,
    int? ringBufferDepth,
    TtsEngineType? engineType,
    bool clearEngineType = false,
    TtsAccelerationMode? requestedMode,
    String? activeProvider,
    int? sessionInitMs,
    int? intraOpThreads,
    int? interOpThreads,
    String? fallbackReason,
    bool clearFallbackReason = false,
    bool? hasBlacklistedEp,
    List<String>? blacklistedEps,
  }) {
    return TtsTelemetrySnapshot(
      ttfaMs: ttfaMs ?? this.ttfaMs,
      lastSynthesisMs: lastSynthesisMs ?? this.lastSynthesisMs,
      lastAudioDurationMs: lastAudioDurationMs ?? this.lastAudioDurationMs,
      rtf: rtf ?? this.rtf,
      medianRtf: medianRtf ?? this.medianRtf,
      underrunCount: underrunCount ?? this.underrunCount,
      ringBufferDepth: ringBufferDepth ?? this.ringBufferDepth,
      engineType: clearEngineType ? null : (engineType ?? this.engineType),
      requestedMode: requestedMode ?? this.requestedMode,
      activeProvider: activeProvider ?? this.activeProvider,
      sessionInitMs: sessionInitMs ?? this.sessionInitMs,
      intraOpThreads: intraOpThreads ?? this.intraOpThreads,
      interOpThreads: interOpThreads ?? this.interOpThreads,
      fallbackReason: clearFallbackReason
          ? null
          : (fallbackReason ?? this.fallbackReason),
      hasBlacklistedEp: hasBlacklistedEp ?? this.hasBlacklistedEp,
      blacklistedEps: blacklistedEps ?? this.blacklistedEps,
    );
  }

  @override
  String toString() =>
      'TtsTelemetry(ep: $activeProvider, mode: ${requestedMode.name}, init: ${sessionInitMs}ms, ttfa: ${ttfaMs}ms, synth: ${lastSynthesisMs}ms, audio: ${lastAudioDurationMs}ms, rtf: ${rtf.toStringAsFixed(2)}, medianRtf: ${medianRtf.toStringAsFixed(2)}, underruns: $underrunCount, depth: $ringBufferDepth${fallbackReason != null ? ', fallback: $fallbackReason' : ''})';
}

/// State of TTS playback exposed to the UI.
class TtsState {
  const TtsState({
    this.playbackState = TtsPlaybackState.stopped,
    this.currentSentenceIndex = 0,
    this.totalSentences = 0,
    this.currentSentenceText = '',
    this.currentSentenceStartAnchor,
    this.currentSentenceEndAnchor,
    this.speechRate = 1.0,
    this.pitch = 1.0,
    this.activeVoice,
    this.hasInstalledModels = false,
    this.isLoadingAudio = false,
    this.errorMessage,
  });

  final TtsPlaybackState playbackState;
  final int currentSentenceIndex;
  final int totalSentences;
  final String currentSentenceText;
  final ReadingAnchor? currentSentenceStartAnchor;
  final ReadingAnchor? currentSentenceEndAnchor;
  final double speechRate;
  final double pitch;
  final TtsVoiceModel? activeVoice;
  final bool hasInstalledModels;
  final bool isLoadingAudio;
  final String? errorMessage;

  bool get isPlaying => playbackState == TtsPlaybackState.playing;
  bool get isPaused => playbackState == TtsPlaybackState.paused;
  bool get isStopped => playbackState == TtsPlaybackState.stopped;
  bool get isCompleted => playbackState == TtsPlaybackState.completed;

  TtsState copyWith({
    TtsPlaybackState? playbackState,
    int? currentSentenceIndex,
    int? totalSentences,
    String? currentSentenceText,
    ReadingAnchor? currentSentenceStartAnchor,
    ReadingAnchor? currentSentenceEndAnchor,
    bool clearSentenceAnchors = false,
    double? speechRate,
    double? pitch,
    TtsVoiceModel? activeVoice,
    bool clearActiveVoice = false,
    bool? hasInstalledModels,
    bool? isLoadingAudio,
    String? errorMessage,
  }) {
    return TtsState(
      playbackState: playbackState ?? this.playbackState,
      currentSentenceIndex: currentSentenceIndex ?? this.currentSentenceIndex,
      totalSentences: totalSentences ?? this.totalSentences,
      currentSentenceText: currentSentenceText ?? this.currentSentenceText,
      currentSentenceStartAnchor: clearSentenceAnchors
          ? null
          : (currentSentenceStartAnchor ?? this.currentSentenceStartAnchor),
      currentSentenceEndAnchor: clearSentenceAnchors
          ? null
          : (currentSentenceEndAnchor ?? this.currentSentenceEndAnchor),
      speechRate: speechRate ?? this.speechRate,
      pitch: pitch ?? this.pitch,
      activeVoice: clearActiveVoice ? null : (activeVoice ?? this.activeVoice),
      hasInstalledModels: hasInstalledModels ?? this.hasInstalledModels,
      isLoadingAudio: isLoadingAudio ?? this.isLoadingAudio,
      errorMessage: errorMessage ?? this.errorMessage,
    );
  }
}

// -------------------------------------------------------------
// Message passing: Main UI Thread -> Background Isolate
// -------------------------------------------------------------

sealed class TtsCommand {
  const TtsCommand();
}

class InitIsolateCommand extends TtsCommand {
  const InitIsolateCommand(
    this.mainSendPort, {
    this.rootIsolateToken,
    this.accelerationMode,
  });
  final SendPort mainSendPort;
  final RootIsolateToken? rootIsolateToken;
  final TtsAccelerationMode? accelerationMode;
}

class ConfigureVoiceCommand extends TtsCommand {
  const ConfigureVoiceCommand({
    required this.voice,
    this.rootIsolateToken,
    this.initializeImmediately = false,
    this.generation,
    this.accelerationMode,
  });
  final TtsVoiceModel? voice;
  final RootIsolateToken? rootIsolateToken;
  final bool initializeImmediately;
  final int? generation;
  final TtsAccelerationMode? accelerationMode;
}

class ConfigureAccelerationCommand extends TtsCommand {
  const ConfigureAccelerationCommand(this.mode, {this.generation});
  final TtsAccelerationMode mode;
  final int? generation;
}

class ResetEpBlacklistCommand extends TtsCommand {
  const ResetEpBlacklistCommand({this.generation});
  final int? generation;
}

class LoadTextCommand extends TtsCommand {
  const LoadTextCommand(
    this.text, {
    this.startSentenceIndex = 0,
    this.generation,
  });
  final String text;
  final int startSentenceIndex;
  final int? generation;
}

class LoadChunksCommand extends TtsCommand {
  const LoadChunksCommand(
    this.chunks, {
    this.startSentenceIndex = 0,
    this.generation,
  });
  final List<SentenceChunk> chunks;
  final int startSentenceIndex;
  final int? generation;
}

class PlayCommand extends TtsCommand {
  const PlayCommand({this.generation});
  final int? generation;
}

class PauseCommand extends TtsCommand {
  const PauseCommand({this.generation});
  final int? generation;
}

class PauseAtSentenceCommand extends TtsCommand {
  const PauseAtSentenceCommand(this.sentenceIndex, {this.generation});
  final int sentenceIndex;
  final int? generation;
}

class StopCommand extends TtsCommand {
  const StopCommand({this.generation});
  final int? generation;
}

class NextSentenceCommand extends TtsCommand {
  const NextSentenceCommand({this.generation});
  final int? generation;
}

class PreviousSentenceCommand extends TtsCommand {
  const PreviousSentenceCommand({this.generation});
  final int? generation;
}

class SeekSentenceCommand extends TtsCommand {
  const SeekSentenceCommand(this.sentenceIndex, {this.generation});
  final int sentenceIndex;
  final int? generation;
}

class SetRateCommand extends TtsCommand {
  const SetRateCommand(this.rate, {this.generation});
  final double rate;
  final int? generation;
}

class SetPitchCommand extends TtsCommand {
  const SetPitchCommand(this.pitch, {this.generation});
  final double pitch;
  final int? generation;
}

class UtteranceCompletedCommand extends TtsCommand {
  const UtteranceCompletedCommand({
    this.alreadyPlaying = false,
    this.nextIndex,
    this.generation,
  });
  final bool alreadyPlaying;
  final int? nextIndex;
  final int? generation;
}

class UnloadEngineCommand extends TtsCommand {
  const UnloadEngineCommand({this.generation});
  final int? generation;
}

class MemoryPressureCommand extends TtsCommand {
  const MemoryPressureCommand({required this.isPlaying, this.generation});
  final bool isPlaying;
  final int? generation;
}

class PreviewVoiceCommand extends TtsCommand {
  const PreviewVoiceCommand({
    required this.voice,
    required this.text,
    required this.requestId,
    this.rate = 1.0,
    this.pitch = 1.0,
    this.rootIsolateToken,
    this.accelerationMode,
  });
  final TtsVoiceModel voice;
  final String text;
  final int requestId;
  final double rate;
  final double pitch;
  final RootIsolateToken? rootIsolateToken;
  final TtsAccelerationMode? accelerationMode;
}

class CancelPreviewCommand extends TtsCommand {
  const CancelPreviewCommand({
    required this.requestId,
    this.unloadIfNonActive = false,
  });
  final int requestId;
  final bool unloadIfNonActive;
}

class DisposeCommand extends TtsCommand {
  const DisposeCommand();
}

// -------------------------------------------------------------
// Message passing: Background Isolate -> Main UI Thread
// -------------------------------------------------------------

sealed class TtsEvent {
  const TtsEvent();
}

class IsolateReadyEvent extends TtsEvent {
  const IsolateReadyEvent(this.isolateSendPort);
  final SendPort isolateSendPort;
}

class SpeakChunkEvent extends TtsEvent {
  const SpeakChunkEvent({
    required this.sentenceIndex,
    required this.text,
    this.generation = 0,
  });

  final int sentenceIndex;
  final String text;
  final int generation;
}

class PauseAudioEvent extends TtsEvent {
  const PauseAudioEvent({this.generation = 0});
  final int generation;
}

class StopAudioEvent extends TtsEvent {
  const StopAudioEvent({this.generation = 0});
  final int generation;
}

class StateUpdatedEvent extends TtsEvent {
  const StateUpdatedEvent(this.state, {this.generation = 0});
  final TtsState state;
  final int generation;
}

class PlayAudioBytesEvent extends TtsEvent {
  PlayAudioBytesEvent({
    required this.sentenceIndex,
    Uint8List? wavBytes,
    TransferableTypedData? transferableWav,
    this.durationMs = 0,
    this.sentenceText = '',
    this.startAnchor,
    this.endAnchor,
    this.generation = 0,
  }) : assert(
         wavBytes != null || transferableWav != null,
         'Either wavBytes or transferableWav must be provided.',
       ),
       _wavBytes = wavBytes,
       _transferableWav = transferableWav;

  final int sentenceIndex;
  Uint8List? _wavBytes;
  TransferableTypedData? _transferableWav;
  final int durationMs;
  final String sentenceText;
  final ReadingAnchor? startAnchor;
  final ReadingAnchor? endAnchor;
  final int generation;

  /// Materializes the transferred WAV buffer at most once, caching the
  /// resulting [Uint8List] and clearing the single-use [TransferableTypedData].
  Uint8List materializeWavBytes() {
    final cached = _wavBytes;
    if (cached != null) return cached;
    final transferable = _transferableWav;
    if (transferable != null) {
      _transferableWav = null;
      final bytes = transferable.materialize().asUint8List();
      _wavBytes = bytes;
      return bytes;
    }
    final empty = Uint8List(0);
    _wavBytes = empty;
    return empty;
  }

  Uint8List get wavBytes => materializeWavBytes();
}

class PrebufferedAudioBytesEvent extends TtsEvent {
  PrebufferedAudioBytesEvent({
    required this.sentenceIndex,
    Uint8List? wavBytes,
    TransferableTypedData? transferableWav,
    this.durationMs = 0,
    this.sentenceText = '',
    this.startAnchor,
    this.endAnchor,
    this.generation = 0,
  }) : assert(
         wavBytes != null || transferableWav != null,
         'Either wavBytes or transferableWav must be provided.',
       ),
       _wavBytes = wavBytes,
       _transferableWav = transferableWav;

  final int sentenceIndex;
  Uint8List? _wavBytes;
  TransferableTypedData? _transferableWav;
  final int durationMs;
  final String sentenceText;
  final ReadingAnchor? startAnchor;
  final ReadingAnchor? endAnchor;
  final int generation;

  /// Materializes the transferred WAV buffer at most once, caching the
  /// resulting [Uint8List] and clearing the single-use [TransferableTypedData].
  Uint8List materializeWavBytes() {
    final cached = _wavBytes;
    if (cached != null) return cached;
    final transferable = _transferableWav;
    if (transferable != null) {
      _transferableWav = null;
      final bytes = transferable.materialize().asUint8List();
      _wavBytes = bytes;
      return bytes;
    }
    final empty = Uint8List(0);
    _wavBytes = empty;
    return empty;
  }

  Uint8List get wavBytes => materializeWavBytes();
}

class TtsTelemetryEvent extends TtsEvent {
  const TtsTelemetryEvent(this.snapshot, {this.generation = 0});
  final TtsTelemetrySnapshot snapshot;
  final int generation;
}

class TtsErrorEvent extends TtsEvent {
  const TtsErrorEvent(this.errorMessage);
  final String errorMessage;
}

class PreviewAudioBytesEvent extends TtsEvent {
  PreviewAudioBytesEvent({
    required this.requestId,
    required this.voiceId,
    Uint8List? wavBytes,
    TransferableTypedData? transferableWav,
    this.durationMs = 0,
  }) : assert(
         wavBytes != null || transferableWav != null,
         'Either wavBytes or transferableWav must be provided.',
       ),
       _wavBytes = wavBytes,
       _transferableWav = transferableWav;

  final int requestId;
  final String voiceId;
  Uint8List? _wavBytes;
  TransferableTypedData? _transferableWav;
  final int durationMs;

  /// Materializes the transferred WAV buffer at most once, caching the
  /// resulting [Uint8List] and clearing the single-use [TransferableTypedData].
  Uint8List materializeWavBytes() {
    final cached = _wavBytes;
    if (cached != null) return cached;
    final transferable = _transferableWav;
    if (transferable != null) {
      _transferableWav = null;
      final bytes = transferable.materialize().asUint8List();
      _wavBytes = bytes;
      return bytes;
    }
    final empty = Uint8List(0);
    _wavBytes = empty;
    return empty;
  }

  Uint8List get wavBytes => materializeWavBytes();
}

class PreviewFailedEvent extends TtsEvent {
  const PreviewFailedEvent({
    required this.requestId,
    required this.voiceId,
    required this.errorMessage,
  });
  final int requestId;
  final String voiceId;
  final String errorMessage;
}

/// Emitted by [TtsIsolateWorker] after unloading the native engine session
/// (idle timeout, explicit unload, stop, or memory pressure while idle/paused).
class EngineSessionUnloadedEvent extends TtsEvent {
  const EngineSessionUnloadedEvent({this.generation = 0});
  final int generation;
}

/// Log entry forwarded from [TtsIsolateWorker] / [TtsEngineBridge] over the
/// existing worker `SendPort` so only the main isolate writes to `kawi.log`.
class TtsWorkerLogEvent extends TtsEvent {
  const TtsWorkerLogEvent({
    required this.levelName,
    required this.message,
    this.tag,
    this.error,
    this.stackTrace,
  });

  final String levelName;
  final String message;
  final String? tag;
  final String? error;
  final String? stackTrace;
}
