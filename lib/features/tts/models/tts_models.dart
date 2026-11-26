import 'dart:isolate';

import 'package:flutter/services.dart';

import '../../reader/models/reading_anchor.dart';

/// Supported offline TTS engine families.
enum TtsEngineType { kokoro, piper, mock }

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

/// Represents a word within a sentence with character span and relative audio timing.
class SentenceWord {
  const SentenceWord({
    required this.word,
    required this.start,
    required this.end,
    this.startMs = 0,
    this.endMs = 0,
    this.origStart = -1,
    this.origEnd = -1,
  });

  final String word;
  final int start;
  final int end;
  final int startMs;
  final int endMs;
  final int origStart;
  final int origEnd;

  SentenceWord copyWith({
    String? word,
    int? start,
    int? end,
    int? startMs,
    int? endMs,
    int? origStart,
    int? origEnd,
  }) {
    return SentenceWord(
      word: word ?? this.word,
      start: start ?? this.start,
      end: end ?? this.end,
      startMs: startMs ?? this.startMs,
      endMs: endMs ?? this.endMs,
      origStart: origStart ?? this.origStart,
      origEnd: origEnd ?? this.origEnd,
    );
  }

  @override
  String toString() =>
      'SentenceWord(word: "$word", span: $start..$end, orig: $origStart..$origEnd, time: ${startMs}ms..${endMs}ms)';
}

/// Lightweight active word highlight range emitted to the active paragraph only.
class ActiveWordHighlight {
  const ActiveWordHighlight({
    required this.chapterIndex,
    required this.paragraphIndex,
    required this.charStart,
    required this.charEnd,
    required this.sentenceIndex,
    required this.word,
  });

  final int chapterIndex;
  final int paragraphIndex;
  final int charStart;
  final int charEnd;
  final int sentenceIndex;
  final String word;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ActiveWordHighlight &&
          runtimeType == other.runtimeType &&
          chapterIndex == other.chapterIndex &&
          paragraphIndex == other.paragraphIndex &&
          charStart == other.charStart &&
          charEnd == other.charEnd &&
          sentenceIndex == other.sentenceIndex;

  @override
  int get hashCode => Object.hash(
    chapterIndex,
    paragraphIndex,
    charStart,
    charEnd,
    sentenceIndex,
  );
}

/// Debug/profile telemetry snapshot for TTS synthesis and streaming health.
class TtsTelemetrySnapshot {
  const TtsTelemetrySnapshot({
    this.ttfaMs = 0,
    this.lastSynthesisMs = 0,
    this.lastAudioDurationMs = 0,
    this.rtf = 0.0,
    this.underrunCount = 0,
    this.ringBufferDepth = 0,
  });

  final int ttfaMs;
  final int lastSynthesisMs;
  final int lastAudioDurationMs;
  final double rtf;
  final int underrunCount;
  final int ringBufferDepth;

  @override
  String toString() =>
      'TtsTelemetry(ttfa: ${ttfaMs}ms, synth: ${lastSynthesisMs}ms, audio: ${lastAudioDurationMs}ms, rtf: ${rtf.toStringAsFixed(2)}, underruns: $underrunCount, depth: $ringBufferDepth)';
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
    this.currentWord = '',
    this.activeWordStart = 0,
    this.activeWordEnd = 0,
    this.speechRate = 1.0,
    this.pitch = 1.0,
    this.activeVoice,
    this.hasInstalledModels = false,
    this.errorMessage,
  });

  final TtsPlaybackState playbackState;
  final int currentSentenceIndex;
  final int totalSentences;
  final String currentSentenceText;
  final ReadingAnchor? currentSentenceStartAnchor;
  final ReadingAnchor? currentSentenceEndAnchor;
  final String currentWord;
  final int activeWordStart;
  final int activeWordEnd;
  final double speechRate;
  final double pitch;
  final TtsVoiceModel? activeVoice;
  final bool hasInstalledModels;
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
    String? currentWord,
    int? activeWordStart,
    int? activeWordEnd,
    double? speechRate,
    double? pitch,
    TtsVoiceModel? activeVoice,
    bool clearActiveVoice = false,
    bool? hasInstalledModels,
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
      currentWord: currentWord ?? this.currentWord,
      activeWordStart: activeWordStart ?? this.activeWordStart,
      activeWordEnd: activeWordEnd ?? this.activeWordEnd,
      speechRate: speechRate ?? this.speechRate,
      pitch: pitch ?? this.pitch,
      activeVoice: clearActiveVoice ? null : (activeVoice ?? this.activeVoice),
      hasInstalledModels: hasInstalledModels ?? this.hasInstalledModels,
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
  const InitIsolateCommand(this.mainSendPort, {this.rootIsolateToken});
  final SendPort mainSendPort;
  final RootIsolateToken? rootIsolateToken;
}

class ConfigureVoiceCommand extends TtsCommand {
  const ConfigureVoiceCommand({
    required this.voice,
    this.rootIsolateToken,
    this.initializeImmediately = false,
    this.generation,
  });
  final TtsVoiceModel? voice;
  final RootIsolateToken? rootIsolateToken;
  final bool initializeImmediately;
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

class UtteranceProgressCommand extends TtsCommand {
  const UtteranceProgressCommand({
    required this.word,
    required this.start,
    required this.end,
  });

  final String word;
  final int start;
  final int end;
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

class WordBoundaryEvent extends TtsEvent {
  const WordBoundaryEvent({
    required this.sentenceIndex,
    required this.word,
    required this.start,
    required this.end,
    this.generation = 0,
  });

  final int sentenceIndex;
  final String word;
  final int start;
  final int end;
  final int generation;
}

class AudioBufferEvent extends TtsEvent {
  const AudioBufferEvent({
    required this.sentenceIndex,
    required this.samples,
    this.sampleRate = 24000,
    this.generation = 0,
  });

  final int sentenceIndex;
  final List<double> samples;
  final int sampleRate;
  final int generation;
}

class PlayAudioBytesEvent extends TtsEvent {
  const PlayAudioBytesEvent({
    required this.sentenceIndex,
    required this.wavBytes,
    this.durationMs = 0,
    this.words = const [],
    this.sentenceText = '',
    this.startAnchor,
    this.endAnchor,
    this.generation = 0,
  });

  final int sentenceIndex;
  final Uint8List wavBytes;
  final int durationMs;
  final List<SentenceWord> words;
  final String sentenceText;
  final ReadingAnchor? startAnchor;
  final ReadingAnchor? endAnchor;
  final int generation;
}

class PrebufferedAudioBytesEvent extends TtsEvent {
  const PrebufferedAudioBytesEvent({
    required this.sentenceIndex,
    required this.wavBytes,
    this.durationMs = 0,
    this.words = const [],
    this.sentenceText = '',
    this.startAnchor,
    this.endAnchor,
    this.generation = 0,
  });

  final int sentenceIndex;
  final Uint8List wavBytes;
  final int durationMs;
  final List<SentenceWord> words;
  final String sentenceText;
  final ReadingAnchor? startAnchor;
  final ReadingAnchor? endAnchor;
  final int generation;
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
