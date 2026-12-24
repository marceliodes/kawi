import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/database/app_database.dart';
import '../../../core/database/database_provider.dart';
import '../../../core/utils/logger.dart';
import '../../reader/models/document_models.dart';
import '../../reader/providers/document_content_provider.dart';
import '../../reader/services/document_extractor.dart';
import '../../reader/services/pdf_text_sanitizer.dart';
import '../../reader/services/reading_progress_calculator.dart';
import '../models/tts_models.dart';
import '../services/audio_playback_service.dart';
import '../services/tts_text_normalizer.dart';
import 'tts_provider.dart';
import 'tts_sleep_timer_provider.dart';

/// Tracks the active document-level TTS session across screen locks,
/// backgrounding, and route transitions.
class TtsSessionState {
  const TtsSessionState({
    this.activeDocument,
    this.activeChapterIndex = 0,
    this.totalChapters = 0,
    this.activeChapterTitle,
    this.mountedDocumentId,
  });

  final DocumentEntry? activeDocument;
  final int activeChapterIndex;
  final int totalChapters;
  final String? activeChapterTitle;
  final String? mountedDocumentId;

  bool get isActive => activeDocument != null;
  bool get isReaderMountedForActive =>
      activeDocument != null && mountedDocumentId == activeDocument!.id;

  TtsSessionState copyWith({
    DocumentEntry? activeDocument,
    bool clearActiveDocument = false,
    int? activeChapterIndex,
    int? totalChapters,
    String? activeChapterTitle,
    bool clearChapterTitle = false,
    String? mountedDocumentId,
    bool clearMountedDocumentId = false,
  }) {
    return TtsSessionState(
      activeDocument: clearActiveDocument
          ? null
          : (activeDocument ?? this.activeDocument),
      activeChapterIndex: activeChapterIndex ?? this.activeChapterIndex,
      totalChapters: totalChapters ?? this.totalChapters,
      activeChapterTitle: clearChapterTitle
          ? null
          : (activeChapterTitle ?? this.activeChapterTitle),
      mountedDocumentId: clearMountedDocumentId
          ? null
          : (mountedDocumentId ?? this.mountedDocumentId),
    );
  }
}

/// Headless coordinator that owns chapter-to-chapter TTS continuation,
/// Android MediaSession metadata, and background progress persistence.
class TtsSessionNotifier extends Notifier<TtsSessionState> {
  static const Duration midChapterPersistInterval = Duration(seconds: 10);
  static const int midChapterPersistSentenceStep = 5;

  AudioPlaybackService? _service;
  TtsPlaybackState _lastPlaybackState = TtsPlaybackState.stopped;
  bool _isAdvancingChapter = false;
  int _sessionGeneration = 0;
  int? _lastPersistedSentenceIndex;
  int? _lastPersistedChapterIndex;
  DateTime? _lastProgressPersistTime;

  bool get isAdvancingChapter => _isAdvancingChapter;

  void _resetPersistThrottle() {
    _lastPersistedSentenceIndex = null;
    _lastPersistedChapterIndex = null;
    _lastProgressPersistTime = null;
  }

  @override
  TtsSessionState build() {
    final service = ref.watch(ttsServiceProvider);
    _service = service;
    _lastPlaybackState = ref.read(ttsStateProvider).playbackState;

    ref.listen<TtsState>(ttsStateProvider, (previous, next) {
      _handleTtsStateChanged(next);
    });

    service.bindSessionTransportCallbacks(
      onPlay: () => ref.read(ttsStateProvider.notifier).play(),
      onStop: () => unawaited(stopSession()),
      onNext: () => unawaited(_handleNotificationNext()),
      onPrevious: service.previousSentence,
    );

    ref.onDispose(service.bindSessionTransportCallbacks);

    return const TtsSessionState();
  }

  void markReaderMounted(String documentId, bool mounted) {
    if (!ref.mounted) return;
    if (mounted) {
      state = state.copyWith(mountedDocumentId: documentId);
    } else if (state.mountedDocumentId == documentId) {
      state = state.copyWith(clearMountedDocumentId: true);
    }
  }

  void updateTotalChapters(String documentId, int totalChapters) {
    if (!ref.mounted) return;
    final doc = state.activeDocument;
    if (doc?.id == documentId && totalChapters > 0) {
      final changed = state.totalChapters != totalChapters;
      state = state.copyWith(totalChapters: totalChapters);
      if (changed && doc != null) {
        final title =
            state.activeChapterTitle ??
            _fallbackChapterTitle(doc, state.activeChapterIndex);
        _updateMediaMetadata(doc, state.activeChapterIndex, title);
      }
    }
  }

  /// Starts a TTS session for [document] at [chapterIndex].
  ///
  /// When [preExtractedText] is provided (e.g., fixed-layout visible page text),
  /// it is spoken directly for [chapterIndex], while subsequent chapters continue
  /// headlessly via [DocumentContentProvider].
  Future<bool> startSession({
    required DocumentEntry document,
    required int chapterIndex,
    required int totalChapters,
    String? fromSentence,
    ReadingAnchor? fromAnchor,
    String? preExtractedText,
    int startSentenceIndex = 0,
  }) async {
    final generation = ++_sessionGeneration;
    _isAdvancingChapter = false;
    _resetPersistThrottle();

    final effectiveTotal = totalChapters > 0 ? totalChapters : 1;
    final clampedChapter = chapterIndex.clamp(0, effectiveTotal - 1);
    final safeStartSentence = startSentenceIndex < 0 ? 0 : startSentenceIndex;

    state = state.copyWith(
      activeDocument: document,
      activeChapterIndex: clampedChapter,
      totalChapters: effectiveTotal,
      clearChapterTitle: true,
    );

    if (preExtractedText != null && preExtractedText.trim().isNotEmpty) {
      final fallbackTitle = _fallbackChapterTitle(document, clampedChapter);
      state = state.copyWith(activeChapterTitle: fallbackTitle);
      _updateMediaMetadata(document, clampedChapter, fallbackTitle);
      unawaited(
        _persistProgress(
          document,
          clampedChapter,
          fallbackTitle,
          sentenceIndex: safeStartSentence,
        ),
      );
      ref
          .read(ttsStateProvider.notifier)
          .speak(preExtractedText, startSentenceIndex: safeStartSentence);
      unawaited(
        _resolveAndSyncMetadata(
          document,
          clampedChapter,
          generation,
          initialSentenceIndex: safeStartSentence,
        ),
      );
      return true;
    }

    return _extractAndSpeakChapter(
      document: document,
      chapterIndex: clampedChapter,
      generation: generation,
      fromSentence: fromSentence,
      fromAnchor: fromAnchor,
    );
  }

  Future<void> stopSession() async {
    _sessionGeneration++;
    _isAdvancingChapter = false;
    final doc = state.activeDocument;
    final chapter = state.activeChapterIndex;
    final title = state.activeChapterTitle;
    final sentenceIndex = _service?.currentState.currentSentenceIndex ?? 0;

    if (doc != null) {
      unawaited(
        _persistProgress(doc, chapter, title, sentenceIndex: sentenceIndex),
      );
    }

    ref.read(ttsSleepTimerProvider.notifier).cancel();
    _resetPersistThrottle();

    state = state.copyWith(
      clearActiveDocument: true,
      clearChapterTitle: true,
      activeChapterIndex: 0,
      totalChapters: 0,
    );
    ref.read(ttsStateProvider.notifier).stop();
  }

  /// Persists the active session's current chapter and sentence index.
  Future<void> persistCurrentProgress({int? sentenceIndex}) async {
    final doc = state.activeDocument;
    if (doc == null) return;
    await _persistProgress(
      doc,
      state.activeChapterIndex,
      state.activeChapterTitle,
      sentenceIndex:
          sentenceIndex ?? _service?.currentState.currentSentenceIndex ?? 0,
    );
  }

  /// Persists progress if [documentId] matches the currently active session.
  /// Safe to call from `ReaderScreen.dispose()` because it checks `ref.mounted`.
  Future<void> persistIfActiveDocument(String documentId) async {
    if (!ref.mounted) return;
    if (state.activeDocument?.id != documentId) return;
    await persistCurrentProgress();
  }

  Future<void> advanceToNextChapter() async {
    final doc = state.activeDocument;
    if (doc == null || _isAdvancingChapter) return;
    await _advanceFromChapter(state.activeChapterIndex, _sessionGeneration);
  }

  void _handleTtsStateChanged(TtsState next) {
    final prevPlayback = _lastPlaybackState;
    _lastPlaybackState = next.playbackState;

    if (next.playbackState == TtsPlaybackState.playing &&
        state.activeDocument != null &&
        !_isAdvancingChapter) {
      final doc = state.activeDocument!;
      final chapterChanged =
          _lastPersistedChapterIndex != state.activeChapterIndex;
      final sentenceChanged =
          _lastPersistedSentenceIndex != next.currentSentenceIndex;
      if (chapterChanged || sentenceChanged) {
        final now = DateTime.now();
        final lastTime = _lastProgressPersistTime;
        final elapsedOk =
            lastTime == null ||
            now.difference(lastTime) >= midChapterPersistInterval;
        final sentenceStepOk =
            _lastPersistedSentenceIndex != null &&
            (next.currentSentenceIndex - _lastPersistedSentenceIndex!).abs() >=
                midChapterPersistSentenceStep;
        if (chapterChanged || elapsedOk || sentenceStepOk) {
          unawaited(
            _persistProgress(
              doc,
              state.activeChapterIndex,
              state.activeChapterTitle,
              sentenceIndex: next.currentSentenceIndex,
              anchorOverride: next.currentSentenceStartAnchor,
            ),
          );
        }
      }
    }

    if (prevPlayback != TtsPlaybackState.paused &&
        next.playbackState == TtsPlaybackState.paused) {
      final doc = state.activeDocument;
      if (doc != null) {
        unawaited(
          _persistProgress(
            doc,
            state.activeChapterIndex,
            state.activeChapterTitle,
            sentenceIndex: next.currentSentenceIndex,
            anchorOverride: next.currentSentenceStartAnchor,
          ),
        );
      }
    }

    if (prevPlayback != TtsPlaybackState.stopped &&
        next.playbackState == TtsPlaybackState.stopped &&
        state.activeDocument != null &&
        !_isAdvancingChapter) {
      final doc = state.activeDocument!;
      final chapter = state.activeChapterIndex;
      final title = state.activeChapterTitle;
      unawaited(
        _persistProgress(
          doc,
          chapter,
          title,
          sentenceIndex: next.currentSentenceIndex,
          anchorOverride: next.currentSentenceStartAnchor,
        ),
      );
      _resetPersistThrottle();
      state = state.copyWith(
        clearActiveDocument: true,
        clearChapterTitle: true,
        activeChapterIndex: 0,
        totalChapters: 0,
      );
      return;
    }

    if (prevPlayback != TtsPlaybackState.completed &&
        next.playbackState == TtsPlaybackState.completed &&
        state.activeDocument != null &&
        !_isAdvancingChapter) {
      final shouldStopAtBoundary = ref
          .read(ttsSleepTimerProvider.notifier)
          .consumeChapterBoundaryStop();
      if (shouldStopAtBoundary) {
        final doc = state.activeDocument!;
        final hasNextUnit = state.activeChapterIndex + 1 < state.totalChapters;
        final savedChapter = hasNextUnit
            ? state.activeChapterIndex + 1
            : state.activeChapterIndex;
        final savedSentence = hasNextUnit ? 0 : next.currentSentenceIndex;
        final savedTitle = hasNextUnit ? null : state.activeChapterTitle;
        unawaited(
          _persistProgress(
            doc,
            savedChapter,
            savedTitle,
            sentenceIndex: savedSentence,
            anchorOverride: hasNextUnit
                ? null
                : next.currentSentenceStartAnchor,
          ),
        );
        _resetPersistThrottle();
        state = state.copyWith(
          clearActiveDocument: true,
          clearChapterTitle: true,
          activeChapterIndex: 0,
          totalChapters: 0,
        );
        ref.read(ttsStateProvider.notifier).stop();
        return;
      }

      unawaited(
        _advanceFromChapter(state.activeChapterIndex, _sessionGeneration),
      );
    }
  }

  Future<void> _handleNotificationNext() async {
    final service = _service;
    if (service == null) return;
    final s = service.currentState;
    if (s.totalSentences > 0 && s.currentSentenceIndex + 1 < s.totalSentences) {
      service.nextSentence();
      return;
    }
    if (state.activeDocument != null &&
        state.activeChapterIndex + 1 < state.totalChapters) {
      await advanceToNextChapter();
    }
  }

  static const int maxConsecutiveUnreadableUnits = 15;

  Future<void> _advanceFromChapter(int completedChapter, int generation) async {
    final doc = state.activeDocument;
    if (doc == null || generation != _sessionGeneration) return;

    _isAdvancingChapter = true;
    var consecutiveSkipped = 0;
    try {
      var candidate = completedChapter + 1;
      while (candidate < state.totalChapters &&
          generation == _sessionGeneration &&
          ref.mounted) {
        final started = await _extractAndSpeakChapter(
          document: doc,
          chapterIndex: candidate,
          generation: generation,
        );
        if (started) {
          return;
        }
        consecutiveSkipped++;
        if (consecutiveSkipped >= maxConsecutiveUnreadableUnits) {
          AppLogger.w(
            '[TtsSessionNotifier] Stopped after $consecutiveSkipped consecutive unreadable/empty pages/chapters starting after $completedChapter.',
          );
          break;
        }
        candidate++;
      }

      if (generation == _sessionGeneration && ref.mounted) {
        await stopSession();
      }
    } finally {
      _isAdvancingChapter = false;
    }
  }

  Future<bool> _extractAndSpeakChapter({
    required DocumentEntry document,
    required int chapterIndex,
    required int generation,
    String? fromSentence,
    ReadingAnchor? fromAnchor,
  }) async {
    if (generation != _sessionGeneration) return false;

    try {
      if (document.isReflowable) {
        final chapterNodes = await ref.read(
          documentChapterNodesProvider((
            filePath: document.filePath,
            chapterIndex: chapterIndex,
          )).future,
        );
        if (generation != _sessionGeneration) return false;

        final paragraphs = <TtsParagraphInput>[];
        for (var i = 0; i < chapterNodes.length; i++) {
          final node = chapterNodes[i];
          final nodeText = (node is ParagraphNode)
              ? node.plainText
              : (node is HeadingNode ? node.plainText : '');
          if (nodeText.trim().isNotEmpty) {
            paragraphs.add(
              TtsParagraphInput(
                chapterIndex: chapterIndex,
                paragraphIndex: i,
                text: nodeText,
              ),
            );
          }
        }

        final chunks = TtsTextNormalizer.splitParagraphsWithAnchors(paragraphs);
        if (chunks.isEmpty) return false;

        var startIndex = 0;
        if (fromAnchor != null && fromAnchor.chapterIndex == chapterIndex) {
          startIndex = TtsTextNormalizer.findChunkIndexForAnchor(
            chunks,
            fromAnchor,
          );
        } else if (fromSentence != null && fromSentence.trim().isNotEmpty) {
          startIndex = _findMatchingChunkIndex(chunks, fromSentence);
        }

        final fallbackTitle = _fallbackChapterTitle(document, chapterIndex);
        if (!ref.mounted || generation != _sessionGeneration) return false;

        final startAnchor = chunks[startIndex].startAnchor;
        state = state.copyWith(
          activeDocument: document,
          activeChapterIndex: chapterIndex,
          activeChapterTitle: fallbackTitle,
        );
        _updateMediaMetadata(document, chapterIndex, fallbackTitle);
        unawaited(
          _persistProgress(
            document,
            chapterIndex,
            fallbackTitle,
            sentenceIndex: startIndex,
            anchorOverride: startAnchor,
          ),
        );

        ref
            .read(ttsStateProvider.notifier)
            .speakChunks(chunks, startSentenceIndex: startIndex);
        unawaited(
          _resolveAndSyncMetadata(
            document,
            chapterIndex,
            generation,
            initialSentenceIndex: startIndex,
            initialAnchor: startAnchor,
          ),
        );
        return true;
      }

      // Fixed-layout / non-EPUB page path
      final pageContent = await ref.read(
        documentPageContentProvider((
          filePath: document.filePath,
          pageIndex: chapterIndex,
        )).future,
      );
      if (generation != _sessionGeneration) return false;

      var textToRead = TtsTextNormalizer.filterPlaceholdersAndTags(
        pageContent.plainText,
      );
      textToRead = TtsTextNormalizer.flattenSoftLineBreaks(textToRead);
      textToRead = textToRead.replaceAll(
        RegExp(r'\[image[^\]]*\]', caseSensitive: false),
        '',
      );
      textToRead = textToRead.replaceAll(RegExp(r'<[^>]*>'), '');
      textToRead = textToRead.replaceAll(RegExp(r'\[\s*\]'), '').trim();

      final sanitization = PdfTextSanitizer.sanitizeForTts(textToRead);
      if (sanitization.isEntirelyUnreadable) {
        AppLogger.w(
          '[TtsSessionNotifier] Skipping corrupted/unreadable PDF page $chapterIndex.',
        );
        return false;
      }
      if (sanitization.hadGarbledContent) {
        AppLogger.w(
          '[TtsSessionNotifier] Skipped ${sanitization.skippedSegmentCount} corrupted segment(s) on PDF page $chapterIndex.',
        );
      }
      textToRead = sanitization.sanitizedText;

      if (fromSentence != null && fromSentence.trim().isNotEmpty) {
        final needle = fromSentence.replaceAll(RegExp(r'\s+'), ' ').trim();
        final words = needle.split(' ').where((w) => w.isNotEmpty).toList();
        if (words.isNotEmpty) {
          final pattern = RegExp(
            words.map(RegExp.escape).join(r'\s+'),
            caseSensitive: false,
          );
          final match = pattern.firstMatch(textToRead);
          if (match != null) {
            textToRead = textToRead.substring(match.start).trim();
          }
        }
      }

      if (textToRead.isEmpty || !TtsTextNormalizer.hasAlphanumeric(textToRead)) {
        return false;
      }

      final fallbackTitle = _fallbackChapterTitle(document, chapterIndex);
      if (!ref.mounted || generation != _sessionGeneration) return false;

      state = state.copyWith(
        activeDocument: document,
        activeChapterIndex: chapterIndex,
        activeChapterTitle: fallbackTitle,
      );
      _updateMediaMetadata(document, chapterIndex, fallbackTitle);
      unawaited(_persistProgress(document, chapterIndex, fallbackTitle));

      ref.read(ttsStateProvider.notifier).speak(textToRead);
      unawaited(_resolveAndSyncMetadata(document, chapterIndex, generation));
      return true;
    } catch (e) {
      // Extraction errors are already logged at the DocumentExtractor boundary;
      // avoid duplicating the same failure under a second tag.
      AppLogger.d(
        '[TtsSessionNotifier] Skipped chapter $chapterIndex after extraction error: $e',
      );
      return false;
    }
  }

  int _findMatchingChunkIndex(List<SentenceChunk> chunks, String snippet) {
    final needle = snippet.replaceAll(RegExp(r'\s+'), ' ').trim().toLowerCase();
    if (needle.isEmpty) return 0;

    for (var i = 0; i < chunks.length; i++) {
      if (chunks[i].text.toLowerCase().contains(needle)) {
        return i;
      }
    }

    final needleWords = needle
        .replaceAll(RegExp(r'[“”"’‘\.,;:!?\(\)\[\]]'), ' ')
        .split(RegExp(r'\s+'))
        .where((w) => w.length > 1 || RegExp(r'^\d+$').hasMatch(w))
        .take(5)
        .toList();
    if (needleWords.isNotEmpty) {
      for (var i = 0; i < chunks.length; i++) {
        final cText = chunks[i].text.toLowerCase();
        if (needleWords.every(cText.contains)) {
          return i;
        }
      }
    }
    return 0;
  }

  String _fallbackChapterTitle(DocumentEntry document, int chapterIndex) {
    return document.isReflowable
        ? 'Chapter ${chapterIndex + 1}'
        : 'Page ${chapterIndex + 1}';
  }

  Future<void> _resolveAndSyncMetadata(
    DocumentEntry document,
    int chapterIndex,
    int generation, {
    int? initialSentenceIndex,
    ReadingAnchor? initialAnchor,
  }) async {
    final title = await _resolveChapterTitle(document, chapterIndex);
    if (!ref.mounted || generation != _sessionGeneration) return;
    if (state.activeDocument?.id != document.id ||
        state.activeChapterIndex != chapterIndex) {
      return;
    }
    state = state.copyWith(activeChapterTitle: title);
    _updateMediaMetadata(document, chapterIndex, title);
    final liveState = _service?.currentState;
    final liveAnchor = liveState?.currentSentenceStartAnchor;
    final hasLiveChapterState =
        liveState != null &&
        ((liveAnchor != null && liveAnchor.chapterIndex == chapterIndex) ||
            (!document.isReflowable && liveState.totalSentences > 0));
    final resolvedSentence = hasLiveChapterState
        ? liveState.currentSentenceIndex
        : (initialSentenceIndex ?? 0);
    final resolvedAnchor =
        (liveAnchor != null && liveAnchor.chapterIndex == chapterIndex)
        ? liveAnchor
        : initialAnchor;
    unawaited(
      _persistProgress(
        document,
        chapterIndex,
        title,
        sentenceIndex: resolvedSentence,
        anchorOverride: resolvedAnchor,
      ),
    );
  }

  Future<String> _resolveChapterTitle(
    DocumentEntry document,
    int chapterIndex,
  ) async {
    final fallback = _fallbackChapterTitle(document, chapterIndex);
    try {
      final resolved = await ref.read(
        documentChapterTitleProvider((
          filePath: document.filePath,
          chapterIndex: chapterIndex,
        )).future,
      );
      if (resolved != null && resolved.trim().isNotEmpty) {
        return resolved.trim();
      }
    } catch (_) {}
    return fallback;
  }

  String _formatMediaSubtitle(
    DocumentEntry document,
    int chapterIndex,
    int totalChapters,
    String chapterTitle,
  ) {
    final total = totalChapters > 0 ? totalChapters : 1;
    final unitLabel = document.isReflowable
        ? chapterTitle
        : (chapterTitle != 'Page ${chapterIndex + 1}' &&
                  chapterTitle.trim().isNotEmpty
              ? 'Page ${chapterIndex + 1} of $total · $chapterTitle'
              : 'Page ${chapterIndex + 1} of $total');

    final author = document.author?.trim();
    if (author != null && author.isNotEmpty) {
      return '$unitLabel · $author';
    }
    return unitLabel;
  }

  void _updateMediaMetadata(
    DocumentEntry document,
    int chapterIndex,
    String chapterTitle,
  ) {
    final service = _service;
    if (service == null) return;

    Uri? artUri;
    final coverPath = document.coverPath;
    if (coverPath != null && coverPath.isNotEmpty) {
      final coverFile = File(coverPath);
      if (coverFile.existsSync()) {
        artUri = Uri.file(coverPath);
      }
    }

    final subtitle = _formatMediaSubtitle(
      document,
      chapterIndex,
      state.totalChapters,
      chapterTitle,
    );

    service.mediaSessionBridge.updateMetadata(
      id: '${document.id}#ch$chapterIndex',
      title: document.title,
      album: chapterTitle,
      artist: subtitle,
      artUri: artUri,
    );
  }

  Future<void> _persistProgress(
    DocumentEntry document,
    int chapterIndex,
    String? chapterTitle, {
    int sentenceIndex = 0,
    ReadingAnchor? anchorOverride,
  }) async {
    _lastPersistedChapterIndex = chapterIndex;
    _lastPersistedSentenceIndex = sentenceIndex;
    _lastProgressPersistTime = DateTime.now();
    final totalChaptersSnapshot = ref.mounted ? state.totalChapters : 0;
    try {
      final db = ref.read(databaseProvider);
      final ttsState = ref.read(ttsStateProvider);
      final ttsAnchor = anchorOverride ?? ttsState.currentSentenceStartAnchor;
      final matchingAnchor =
          (ttsAnchor != null && ttsAnchor.chapterIndex == chapterIndex)
          ? ttsAnchor
          : null;

      double? progressFraction;
      if (document.isReflowable) {
        final weights = await ref
            .read(epubChapterWeightsProvider(document.filePath).future)
            .catchError((_) => const <int>[]);
        double intraFraction = 0.0;
        if (matchingAnchor != null) {
          final nodes = DocumentExtractor.getCachedChapterNodes(
            document.filePath,
            chapterIndex,
          );
          if (nodes != null && nodes.isNotEmpty) {
            intraFraction =
                ReadingProgressCalculator.computeAnchorIntraChapterFraction(
                  chapterNodes: nodes,
                  paragraphIndex: matchingAnchor.paragraphIndex,
                  charOffset: matchingAnchor.charOffset,
                );
          }
        } else if (ttsState.totalSentences > 0) {
          intraFraction =
              (sentenceIndex / ttsState.totalSentences).clamp(0.0, 1.0);
        }
        final total = weights.isNotEmpty ? weights.length : totalChaptersSnapshot;
        if (total > 0) {
          progressFraction =
              ReadingProgressCalculator.computeWeightedBookProgress(
                chapterWeights: weights,
                chapterIndex: chapterIndex,
                intraChapterFraction: intraFraction,
                totalChaptersFallback: total,
              );
        }
      } else if (document.pageCount > 0) {
        progressFraction =
            ((chapterIndex + 1) / document.pageCount).clamp(0.0, 1.0);
      }

      await db.updateProgress(
        ReadingProgressesCompanion.insert(
          documentId: document.id,
          lastReadPageIndex: Value(chapterIndex),
          lastReadSentenceIndex: Value(sentenceIndex),
          lastReadScrollOffset: const Value(0.0),
          anchorParagraphIndex: Value(matchingAnchor?.paragraphIndex),
          anchorCharOffset: Value(matchingAnchor?.charOffset),
          progressFraction: Value(progressFraction),
          currentChapter: Value(chapterTitle),
          updatedAt: DateTime.now(),
        ),
      );
    } catch (e, st) {
      AppLogger.w(
        '[TtsSessionNotifier] Failed to persist background progress: $e',
        e,
        st,
      );
    }
  }
}

final ttsSessionProvider =
    NotifierProvider<TtsSessionNotifier, TtsSessionState>(
      TtsSessionNotifier.new,
    );
