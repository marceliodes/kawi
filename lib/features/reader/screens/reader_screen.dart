import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:drift/drift.dart' hide Column;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:phosphoricons_flutter/phosphoricons_flutter.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

import '../../../core/database/app_database.dart';
import '../../../core/database/database_provider.dart';
import '../../../core/theme/reader_theme.dart';
import '../../../core/theme/spacing.dart';
import '../../../core/theme/typography.dart';
import '../../../core/utils/app_data_directory.dart';
import '../../../core/utils/bmp_encoder.dart';
import '../../../core/utils/logger.dart';
import '../constants/reader_layout_constants.dart';
import '../models/document_models.dart';
import '../providers/document_content_provider.dart';
import '../models/bookmark.dart';
import '../providers/bookmarks_provider.dart';
import '../providers/reader_settings_provider.dart';
import '../services/chapter_paginator.dart';
import '../services/document_extractor.dart';
import '../services/mupdf_document_service.dart';
import '../services/pdf_page_raster_cache.dart';
import '../services/pdf_page_word_cache.dart';
import '../services/pdf_text_sanitizer.dart';
import '../services/reading_progress_calculator.dart';
import '../../../shared/widgets/frosted_surface.dart';
import '../../../shared/widgets/keyboard_shortcuts_dialog.dart';
import '../../../shared/widgets/settings_modal.dart';
import '../widgets/reader_canvas.dart';
import '../widgets/reader_navigation_drawer.dart';
import '../widgets/reader_search_hud.dart';
import '../widgets/tts_control_bar.dart';
import '../providers/search_provider.dart';
import '../../tts/providers/tts_provider.dart';
import '../../tts/providers/tts_session_provider.dart';
import '../../tts/providers/tts_sleep_timer_provider.dart';
import '../../tts/providers/voice_manager_provider.dart';
import '../../tts/screens/voice_manager_screen.dart';
import '../../tts/services/audio_playback_service.dart';
import '../../tts/services/tts_text_normalizer.dart';

/// Intent to toggle in-book search HUD.
class ToggleSearchIntent extends Intent {
  const ToggleSearchIntent();
}

/// Intent to jump to the next in-book search match.
class NextSearchMatchIntent extends Intent {
  const NextSearchMatchIntent();
}

/// Intent to jump to the previous in-book search match.
class PreviousSearchMatchIntent extends Intent {
  const PreviousSearchMatchIntent();
}

/// Intent to toggle bookmark state at the active reading anchor.
class ToggleBookmarkIntent extends Intent {
  const ToggleBookmarkIntent();
}

/// Intent to toggle the side navigation drawer (Contents & Bookmarks).
class ToggleNavigationDrawerIntent extends Intent {
  const ToggleNavigationDrawerIntent();
}

/// Intent to toggle TTS playback (Play/Pause/Resume/Start).
class ToggleTtsPlaybackIntent extends Intent {
  const ToggleTtsPlaybackIntent();
}

/// Intent to skip forward to next TTS segment.
class TtsSeekForwardIntent extends Intent {
  const TtsSeekForwardIntent();
}

/// Intent to skip backward to previous TTS segment.
class TtsSeekBackwardIntent extends Intent {
  const TtsSeekBackwardIntent();
}

/// Intent to turn to next page in reader canvas.
class ReaderNextPageIntent extends Intent {
  const ReaderNextPageIntent();
}

/// Intent to turn to previous page in reader canvas.
class ReaderPreviousPageIntent extends Intent {
  const ReaderPreviousPageIntent();
}

/// Intent to turn to first page in reader canvas.
class ReaderFirstPageIntent extends Intent {
  const ReaderFirstPageIntent();
}

/// Intent to turn to last page in reader canvas.
class ReaderLastPageIntent extends Intent {
  const ReaderLastPageIntent();
}

/// Intent to zoom in on a fixed-layout Original Layout PDF page.
class PdfZoomInIntent extends Intent {
  const PdfZoomInIntent();
}

/// Intent to zoom out on a fixed-layout Original Layout PDF page.
class PdfZoomOutIntent extends Intent {
  const PdfZoomOutIntent();
}

/// Intent to reset PDF zoom to 100%.
class PdfZoomResetIntent extends Intent {
  const PdfZoomResetIntent();
}

class ReaderScreen extends ConsumerStatefulWidget {
  const ReaderScreen({super.key, required this.document});

  final DocumentEntry document;

  @override
  ConsumerState<ReaderScreen> createState() => _ReaderScreenState();
}

class _ReaderScreenState extends ConsumerState<ReaderScreen>
    with WidgetsBindingObserver {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  final GlobalKey<ReaderCanvasState> _canvasKey =
      GlobalKey<ReaderCanvasState>();
  late final ScrollController _scrollController;
  late final PageController _pageController;
  late final ItemScrollController _itemScrollController;
  late final ItemPositionsListener _itemPositionsListener;

  bool _isChromeVisible = true;
  bool _isChromeMounted = true;
  bool _isSettingsOpen = false;
  bool _isTtsBarVisible = false;
  Timer? _autoHideTimer;
  Timer? _progressSaveDebounce;

  int _currentPageIndex = 0;
  int _currentChapterIndex = 0;
  late int _effectivePageCount;
  int? _continuousInitialNodesChapter;
  final ValueNotifier<int> _activeChapterIndexNotifier = ValueNotifier<int>(0);
  final ValueNotifier<String?> _chapterTitleNotifier = ValueNotifier<String?>(
    null,
  );
  final ValueNotifier<double?> _bookProgressNotifier = ValueNotifier<double?>(
    null,
  );
  final ValueNotifier<int> _ttsBarCollapseTrigger = ValueNotifier<int>(0);

  List<int> _chapterWeights = const [];
  double _currentIntraChapterFraction = 0.0;
  int _lastObservedChapterPageCount = 0;
  int _currentPageIndexInChapter = 0;
  bool _lastKnownIsPaginated = true;
  List<PageChunk> _currentChapterPages = const [];
  double _currentScrollOffset = 0.0;
  String? _currentChapterTitle;
  bool _isRestoring = true;
  bool _hasLoadedInitialProgress = false;
  ReadingAnchor? _lastKnownAnchor;
  int? _restoredSentenceIndex;
  String? _activeTtsDocumentId;
  bool _isUserDesyncedFromTts = false;
  int? _speakingChapterIndex;
  int? _speakingPageIndexInChapter;
  bool _isSearchHudVisible = false;
  NavigationDrawerTab _drawerInitialTab = NavigationDrawerTab.contents;
  bool _drawerAutoFocusSearch = false;

  double? _currentColumnWidth;
  double? _currentColumnHeight;
  late final AppDatabase _db;
  late final BookSearchController _searchNotifier;
  late final AudioPlaybackService _ttsService;
  late final TtsSessionNotifier _ttsSessionNotifier;
  late final TtsSleepTimerNotifier _sleepTimerNotifier;

  bool get _isReflowable => widget.document.isReflowable;
  bool get _isTextSearchable =>
      DocumentFormat.isTextSearchable(widget.document.filePath);

  @override
  void initState() {
    super.initState();
    _db = ref.read(databaseProvider);
    _effectivePageCount = widget.document.pageCount;
    _searchNotifier = ref.read(searchControllerProvider.notifier);
    _ttsService = ref.read(ttsServiceProvider);
    _ttsSessionNotifier = ref.read(ttsSessionProvider.notifier);
    _sleepTimerNotifier = ref.read(ttsSleepTimerProvider.notifier);
    WidgetsBinding.instance.addObserver(this);
    _scrollController = ScrollController();
    _pageController = PageController();
    _itemScrollController = ItemScrollController();
    _itemPositionsListener = ItemPositionsListener.create();

    Future.microtask(() {
      if (mounted) {
        _ttsSessionNotifier.markReaderMounted(widget.document.id, true);
      }
    });

    if (_isReflowable) {
      Future.microtask(() {
        if (mounted && !_hasLoadedInitialProgress) {
          ref.read(activeReadingAnchorProvider.notifier).clearAnchor();
        }
      });
    }

    if (_isTextSearchable) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _searchNotifier.setDocumentFilePath(widget.document.filePath);
        }
      });
    }

    _loadInitialProgress();
    _reconcileDocumentMetadata();
    if (_isReflowable) {
      unawaited(_loadChapterWeights());
    }
  }

  Future<void> _loadChapterWeights() async {
    try {
      final weights = await ref.read(
        epubChapterWeightsProvider(widget.document.filePath).future,
      );
      if (!mounted || weights.isEmpty) return;
      _chapterWeights = weights;
      _recomputeBookProgress();
    } catch (_) {}
  }

  double? _computeBookProgressFraction({
    int? chapterIndex,
    double? intraChapterFraction,
  }) {
    final chIdx = chapterIndex ?? _currentChapterIndex;
    if (_isReflowable) {
      final total = _chapterWeights.isNotEmpty
          ? _chapterWeights.length
          : _effectivePageCount;
      if (total <= 0) return null;
      return ReadingProgressCalculator.computeWeightedBookProgress(
        chapterWeights: _chapterWeights,
        chapterIndex: chIdx,
        intraChapterFraction:
            intraChapterFraction ?? _currentIntraChapterFraction,
        totalChaptersFallback: total,
      );
    }
    if (_effectivePageCount <= 0) return null;
    return ((chIdx + 1) / _effectivePageCount).clamp(0.0, 1.0);
  }

  void _recomputeBookProgress({
    int? chapterIndex,
    double? intraChapterFraction,
  }) {
    final next = _computeBookProgressFraction(
      chapterIndex: chapterIndex,
      intraChapterFraction: intraChapterFraction,
    );
    if (_bookProgressNotifier.value != next) {
      _bookProgressNotifier.value = next;
    }
  }

  Future<void> _reconcileDocumentMetadata() async {
    final file = File(widget.document.filePath);
    if (!file.existsSync()) return;

    try {
      final persisted = await _db.getDocumentById(widget.document.id);
      if (persisted == null || !mounted) return;

      final existingCover = persisted.coverPath;
      final needsCover =
          !_isReflowable &&
          (existingCover == null ||
              existingCover.isEmpty ||
              !File(existingCover).existsSync());

      final meta = await DocumentExtractor.extractMetadata(
        widget.document.filePath,
        includeCover: needsCover,
      );
      if (!mounted) return;

      final chapterCount = meta.chapterCount ?? meta.pageCount;
      if (chapterCount > 0 && chapterCount != _effectivePageCount) {
        if (!mounted) return;
        setState(() {
          _effectivePageCount = chapterCount;
        });
        _ttsSessionNotifier.updateTotalChapters(
          widget.document.id,
          chapterCount,
        );
      }

      if (meta.pageCount > 0 && meta.pageCount != persisted.pageCount) {
        await _db.updateDocumentPageCount(widget.document.id, meta.pageCount);
      }

      if (needsCover && meta.hasCover) {
        final dataDir = await getKawiDataDirectory();
        final coversDir = Directory(p.join(dataDir.path, 'kawi', 'covers'));
        if (!coversDir.existsSync()) {
          coversDir.createSync(recursive: true);
        }
        final bmpBytes = BmpEncoder.encodeRgba(
          meta.coverRgba!,
          meta.coverWidth!,
          meta.coverHeight!,
        );
        final targetCoverPath = p.join(
          coversDir.path,
          '${widget.document.id}.bmp',
        );
        await File(targetCoverPath).writeAsBytes(bmpBytes);
        await _db.updateDocumentCover(widget.document.id, targetCoverPath);
      }
    } catch (_) {}
  }

  Future<void> _loadInitialProgress() async {
    try {
      final db = ref.read(databaseProvider);

      // Update lastReadAt for the document without blocking initial position restore
      unawaited(
        db
            .insertOrUpdateDocument(
              widget.document
                  .toCompanion(true)
                  .copyWith(lastReadAt: Value(DateTime.now())),
            )
            .catchError((_) {}),
      );

      // If an active background TTS session is already running for this document,
      // sync directly to its live chapter/sentence instead of stale DB progress.
      final activeSession = ref.read(ttsSessionProvider);
      final activeTts = ref.read(ttsStateProvider);
      _activeTtsDocumentId = activeSession.activeDocument?.id;
      if (activeSession.activeDocument?.id == widget.document.id &&
          (activeTts.isPlaying || activeTts.isPaused)) {
        final maxIdx = _effectivePageCount > 0 ? _effectivePageCount - 1 : 0;
        final syncedChapter = activeSession.activeChapterIndex.clamp(0, maxIdx);
        final syncedAnchor = activeTts.currentSentenceStartAnchor;
        _isRestoring = true;
        _hasLoadedInitialProgress = true;
        _lastKnownAnchor = syncedAnchor;
        _restoredSentenceIndex = null;
        setState(() {
          _currentPageIndex = syncedChapter;
          _currentChapterIndex = syncedChapter;
          _currentPageIndexInChapter = 0;
          _currentScrollOffset = 0.0;
          _continuousInitialNodesChapter = syncedChapter;
          _isTtsBarVisible = true;
          _isUserDesyncedFromTts = false;
        });
        _activeChapterIndexNotifier.value = syncedChapter;
        _resolveChapterTitle(syncedChapter);
        if (_isReflowable && syncedAnchor != null) {
          ref
              .read(activeReadingAnchorProvider.notifier)
              .updateAnchor(
                chapterIndex: syncedAnchor.chapterIndex,
                paragraphIndex: syncedAnchor.paragraphIndex,
                charOffset: syncedAnchor.charOffset,
              );
        }
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          final settings = ref.read(readerSettingsProvider);
          if (_isReflowable) {
            _canvasKey.currentState?.restoreReadingPosition(
              anchor: syncedAnchor,
            );
          } else if (settings.isPaginated) {
            if (_pageController.hasClients &&
                _pageController.positions.length == 1 &&
                syncedChapter > 0) {
              _pageController.jumpToPage(syncedChapter);
            }
          } else if (syncedChapter > 0) {
            _continuousInitialNodesChapter = syncedChapter;
            _canvasKey.currentState?.scrollToPage(syncedChapter);
          }
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _isRestoring = false;
          });
        });
        return;
      }

      // Retrieve saved progress
      final progress = await db.getProgressForDocument(widget.document.id);
      if (progress != null && mounted) {
        final maxIdx = _effectivePageCount > 0 ? _effectivePageCount - 1 : 0;
        final restoredChapter = progress.lastReadPageIndex.clamp(0, maxIdx);
        final restoredPageInChapter = progress.lastReadSentenceIndex < 0
            ? 0
            : progress.lastReadSentenceIndex;

        ReadingAnchor? restoredAnchor;
        if (_isReflowable) {
          if (progress.anchorParagraphIndex != null) {
            restoredAnchor = ReadingAnchor(
              chapterIndex: restoredChapter,
              paragraphIndex: progress.anchorParagraphIndex!,
              charOffset: progress.anchorCharOffset ?? 0,
            );
          } else if (restoredPageInChapter == 0) {
            restoredAnchor = ReadingAnchor(
              chapterIndex: restoredChapter,
              paragraphIndex: 0,
              charOffset: 0,
            );
          }
        }

        _isRestoring = true;
        _hasLoadedInitialProgress = true;
        _lastKnownAnchor = restoredAnchor;
        _restoredSentenceIndex =
            !_isReflowable && restoredPageInChapter > 0
            ? restoredPageInChapter
            : null;
        setState(() {
          _currentPageIndex = restoredChapter;
          _currentChapterIndex = restoredChapter;
          _currentPageIndexInChapter = restoredPageInChapter;
          _currentScrollOffset = progress.lastReadScrollOffset;
          _currentChapterTitle = progress.currentChapter;
          _continuousInitialNodesChapter = restoredChapter;
        });
        _activeChapterIndexNotifier.value = _currentChapterIndex;
        _chapterTitleNotifier.value = progress.currentChapter;

        _resolveChapterTitle(_currentChapterIndex);

        if (_isReflowable && restoredAnchor != null) {
          ref
              .read(activeReadingAnchorProvider.notifier)
              .updateAnchor(
                chapterIndex: restoredAnchor.chapterIndex,
                paragraphIndex: restoredAnchor.paragraphIndex,
                charOffset: restoredAnchor.charOffset,
              );
        }

        // Restore scroll or page position after layout
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          final settings = ref.read(readerSettingsProvider);
          if (_isReflowable) {
            _canvasKey.currentState?.restoreReadingPosition(
              anchor: restoredAnchor,
              fallbackPageIndexInChapter: restoredPageInChapter,
            );
          } else if (settings.isPaginated) {
            if (_pageController.hasClients &&
                _pageController.positions.length == 1 &&
                _currentPageIndex > 0) {
              _pageController.jumpToPage(_currentPageIndex);
            }
          } else if (_currentPageIndex > 0) {
            _canvasKey.currentState?.scrollToPage(_currentPageIndex);
          }
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _isRestoring = false;
          });
        });
      } else if (mounted) {
        _hasLoadedInitialProgress = true;
        _isRestoring = false;
        if (_isReflowable) {
          const initialAnchor = ReadingAnchor(
            chapterIndex: 0,
            paragraphIndex: 0,
            charOffset: 0,
          );
          _lastKnownAnchor = initialAnchor;
          ref
              .read(activeReadingAnchorProvider.notifier)
              .updateAnchor(chapterIndex: 0, paragraphIndex: 0, charOffset: 0);
        }
        _resolveChapterTitle(0);
      }
    } catch (_) {
      _hasLoadedInitialProgress = true;
      _isRestoring = false;
    }
  }

  bool _hasActiveTtsForCurrentDocument() {
    try {
      final session = ref.read(ttsSessionProvider);
      final ttsState = ref.read(ttsStateProvider);
      _activeTtsDocumentId = session.activeDocument?.id;
      return session.activeDocument?.id == widget.document.id &&
          (ttsState.isPlaying || ttsState.isPaused);
    } catch (_) {
      final ttsState = _ttsService.currentState;
      return _activeTtsDocumentId == widget.document.id &&
          (ttsState.isPlaying || ttsState.isPaused);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      if (_hasActiveTtsForCurrentDocument()) {
        unawaited(_ttsSessionNotifier.persistCurrentProgress());
      } else {
        unawaited(_flushSaveProgress());
      }
    } else if (state == AppLifecycleState.resumed) {
      _sleepTimerNotifier.syncWithClock();
      _syncWithActiveTtsSessionOnResume();
    }
  }

  void _syncWithActiveTtsSessionOnResume() {
    if (!mounted) return;
    final session = ref.read(ttsSessionProvider);
    final ttsState = ref.read(ttsStateProvider);
    if (session.activeDocument?.id != widget.document.id) return;
    if (!ttsState.isPlaying && !ttsState.isPaused) return;

    if (!_isTtsBarVisible) {
      setState(() => _isTtsBarVisible = true);
    }

    if (_isUserDesyncedFromTts) return;

    final maxIdx = _effectivePageCount > 0 ? _effectivePageCount - 1 : 0;
    final targetChapter = session.activeChapterIndex.clamp(0, maxIdx);
    if (targetChapter != _currentChapterIndex) {
      _navigateToPage(targetChapter);
    }
    final resumeAnchor = ttsState.currentSentenceStartAnchor;
    if (_isReflowable && resumeAnchor != null) {
      ref
          .read(activeReadingAnchorProvider.notifier)
          .updateAnchor(
            chapterIndex: resumeAnchor.chapterIndex,
            paragraphIndex: resumeAnchor.paragraphIndex,
            charOffset: resumeAnchor.charOffset,
          );
    }
  }

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    if (_hasActiveTtsForCurrentDocument()) {
      await _ttsSessionNotifier.persistCurrentProgress();
    } else {
      await _flushSaveProgress();
    }
    return AppExitResponse.exit;
  }

  @override
  void dispose() {
    var persistedByTtsSession = false;
    try {
      _sleepTimerNotifier.cancelOnReaderExit(widget.document.id);
      if (_hasActiveTtsForCurrentDocument()) {
        persistedByTtsSession = true;
        unawaited(
          _ttsSessionNotifier.persistIfActiveDocument(widget.document.id),
        );
      }
      if (!_ttsService.currentState.isPlaying) {
        _ttsService.unloadIdleEngine();
      }
      _ttsSessionNotifier.markReaderMounted(widget.document.id, false);
    } catch (_) {}
    WidgetsBinding.instance.removeObserver(this);
    if (!persistedByTtsSession) {
      _flushSaveProgress();
    }
    _autoHideTimer?.cancel();
    _scrollController.dispose();
    _pageController.dispose();
    _activeChapterIndexNotifier.dispose();
    _chapterTitleNotifier.dispose();
    _bookProgressNotifier.dispose();
    _ttsBarCollapseTrigger.dispose();
    _searchNotifier.clearSearch();
    PdfPageRasterCache.instance.evictForDocument(widget.document.filePath);
    PdfPageWordCache.instance.evictForDocument(widget.document.filePath);
    MuPdfDocumentService.evictLayoutCacheForDocument(widget.document.filePath);
    DocumentExtractor.evictDocumentContentCache(widget.document.filePath);
    super.dispose();
  }

  void _toggleChrome() {
    setState(() {
      _isChromeVisible = !_isChromeVisible;
      if (_isChromeVisible) {
        _isChromeMounted = true;
      }
    });
  }

  void _showChrome() {
    if (!_isChromeVisible || !_isChromeMounted) {
      setState(() {
        _isChromeVisible = true;
        _isChromeMounted = true;
      });
    }
  }

  void _hideChrome() {
    if (_isChromeVisible) {
      setState(() => _isChromeVisible = false);
    }
  }

  bool get _isMobileViewport => MediaQuery.sizeOf(context).width < 600;

  void _onPageOrScrollChanged(int pageIndex, double offset) {
    if (_isRestoring) return;

    final pageChanged =
        _currentPageIndex != pageIndex || _currentChapterIndex != pageIndex;
    final offsetChanged = (_currentScrollOffset - offset).abs() > 0.05;

    if (pageChanged) {
      _restoredSentenceIndex = null;
      final isContinuous = !ref.read(readerSettingsProvider).isPaginated;
      if (isContinuous && _isReflowable) {
        _currentPageIndex = pageIndex;
        _currentChapterIndex = pageIndex;
        _currentPageIndexInChapter = 0;
        _currentScrollOffset = offset;
        _activeChapterIndexNotifier.value = pageIndex;
      } else {
        setState(() {
          _currentPageIndex = pageIndex;
          _currentChapterIndex = pageIndex;
          _currentPageIndexInChapter = 0;
          _currentScrollOffset = offset;
        });
        _activeChapterIndexNotifier.value = pageIndex;
      }

      _resolveChapterTitle(pageIndex);
      _debounceSaveProgress(pageIndex, offset);
      if (_isMobileViewport) {
        _hideChrome();
      }
    } else if (offsetChanged) {
      _currentScrollOffset = offset;
      _debounceSaveProgress(pageIndex, offset);
    }
  }

  void _onEpubPageChanged(int chapterIndex, int pageIndexInChapter) {
    if (_isRestoring) return;
    final chapterChanged = _currentChapterIndex != chapterIndex;
    setState(() {
      _currentPageIndex = chapterIndex;
      _currentChapterIndex = chapterIndex;
      if (pageIndexInChapter >= 0) {
        _currentPageIndexInChapter = pageIndexInChapter;
      }
    });
    _activeChapterIndexNotifier.value = chapterIndex;
    if (chapterChanged || _currentChapterTitle == null) {
      _resolveChapterTitle(chapterIndex);
    }
    final totalChapters = _chapterWeights.isNotEmpty
        ? _chapterWeights.length
        : _effectivePageCount;
    final intraFraction = _currentChapterPages.isNotEmpty
        ? ReadingProgressCalculator.computePaginatedIntraChapterFraction(
            pageIndexInChapter: pageIndexInChapter >= 0
                ? pageIndexInChapter
                : _currentPageIndexInChapter,
            totalPagesInChapter: _currentChapterPages.length,
            chapterIndex: chapterIndex,
            totalChapters: totalChapters,
          )
        : 0.0;
    _currentIntraChapterFraction = intraFraction;
    _recomputeBookProgress(
      chapterIndex: chapterIndex,
      intraChapterFraction: intraFraction,
    );
    _debounceSaveProgress(
      chapterIndex,
      0.0,
      pageIndexInChapter: pageIndexInChapter,
    );
    if (_isMobileViewport) {
      _hideChrome();
    }
  }

  void _onEpubContinuousProgressChanged(
    int chapterIndex,
    double intraChapterFraction,
  ) {
    if (_isRestoring || !_isReflowable) return;
    _currentIntraChapterFraction = intraChapterFraction;
    _recomputeBookProgress(
      chapterIndex: chapterIndex,
      intraChapterFraction: intraChapterFraction,
    );
    _debounceSaveProgress(chapterIndex, 0.0);
  }

  void _navigateToNextChapter() {
    final totalChapters = _effectivePageCount > 0
        ? _effectivePageCount
        : 1;
    if (_currentChapterIndex < totalChapters - 1) {
      _restoredSentenceIndex = null;
      final targetChapter = _currentChapterIndex + 1;
      final settings = ref.read(readerSettingsProvider);
      if (_isReflowable && settings.isPaginated) {
        setState(() {
          _currentChapterIndex = targetChapter;
          _currentPageIndex = targetChapter;
          _currentPageIndexInChapter = 0;
          _currentScrollOffset = 0.0;
        });
        _currentIntraChapterFraction = 0.0;
        _lastObservedChapterPageCount = 0;
        _recomputeBookProgress(
          chapterIndex: targetChapter,
          intraChapterFraction: 0.0,
        );
        _resolveChapterTitle(targetChapter);
        _debounceSaveProgress(targetChapter, 0.0, pageIndexInChapter: 0);
      } else {
        _navigateToPage(targetChapter);
      }
    }
  }

  void _navigateToPreviousChapter() {
    if (_currentChapterIndex <= 0) return;
    _restoredSentenceIndex = null;

    final targetChapter = _currentChapterIndex - 1;
    final settings = ref.read(readerSettingsProvider);

    if (_isReflowable && settings.isPaginated) {
      setState(() {
        _currentChapterIndex = targetChapter;
        _currentPageIndex = targetChapter;
        _currentPageIndexInChapter =
            -1; // Sentinel: resolve to pages.length - 1 once paginated
        _currentScrollOffset = 0.0;
      });
      _lastObservedChapterPageCount = 0;
      _resolveChapterTitle(targetChapter);
      _debounceSaveProgress(targetChapter, 0.0, pageIndexInChapter: -1);
    } else {
      _navigateToPage(targetChapter);
    }
  }

  Future<void> _resolveChapterTitle(int chapterIndex) async {
    try {
      final title = await ref.read(
        documentChapterTitleProvider((
          filePath: widget.document.filePath,
          chapterIndex: chapterIndex,
        )).future,
      );
      if (mounted) {
        final resolved = (title != null && title.trim().isNotEmpty)
            ? title.trim()
            : (_isReflowable
                  ? 'Chapter ${chapterIndex + 1}'
                  : 'Page ${chapterIndex + 1}');
        if (_currentChapterTitle != resolved) {
          _currentChapterTitle = resolved;
          _chapterTitleNotifier.value = resolved;
        }
      }
    } catch (_) {}
  }

  ReadingAnchor? _captureLiveAnchor() {
    if (!_isReflowable) return null;
    if (mounted) {
      try {
        final isPaginated = ref.read(readerSettingsProvider).isPaginated;
        if (!isPaginated) {
          final liveContinuous = _canvasKey.currentState
              ?.computeLeadingContinuousAnchor();
          if (liveContinuous != null) {
            _lastKnownAnchor = liveContinuous;
            return liveContinuous;
          }
        }
        final providerAnchor = ref.read(activeReadingAnchorProvider);
        if (providerAnchor != null) {
          _lastKnownAnchor = providerAnchor;
          return providerAnchor;
        }
      } catch (_) {
        // Safe fallback during dispose() when ref.read may be unavailable.
      }
    }
    return _lastKnownAnchor;
  }

  Future<void> _flushSaveProgress({
    int? pageIndex,
    double? offset,
    int? pageIndexInChapter,
    ReadingAnchor? anchor,
  }) async {
    _progressSaveDebounce?.cancel();
    _progressSaveDebounce = null;
    if (!_hasLoadedInitialProgress) return;
    try {
      final db = _db;
      final effectiveAnchor = anchor ?? _captureLiveAnchor();
      final resolvedPageIndex =
          pageIndex ??
          (_isReflowable && effectiveAnchor != null
              ? effectiveAnchor.chapterIndex
              : _currentPageIndex);
      final rawSentenceIndex =
          pageIndexInChapter ?? _currentPageIndexInChapter;
      final resolvedSentenceIndex = rawSentenceIndex < 0
          ? (_currentChapterPages.isNotEmpty
                ? _currentChapterPages.length - 1
                : 0)
          : rawSentenceIndex;
      final resolvedOffset = offset ?? _currentScrollOffset;
      final resolvedIntra =
          (_isReflowable &&
              _lastKnownIsPaginated &&
              _currentChapterPages.isNotEmpty)
          ? ReadingProgressCalculator.computePaginatedIntraChapterFraction(
              pageIndexInChapter: resolvedSentenceIndex,
              totalPagesInChapter: _currentChapterPages.length,
              chapterIndex: resolvedPageIndex,
              totalChapters: _chapterWeights.isNotEmpty
                  ? _chapterWeights.length
                  : _effectivePageCount,
            )
          : _currentIntraChapterFraction;
      final resolvedProgressFraction = _computeBookProgressFraction(
        chapterIndex: resolvedPageIndex,
        intraChapterFraction: resolvedIntra,
      );

      await db.updateProgress(
        ReadingProgressesCompanion.insert(
          documentId: widget.document.id,
          lastReadPageIndex: Value(resolvedPageIndex),
          lastReadSentenceIndex: Value(resolvedSentenceIndex),
          lastReadScrollOffset: Value(resolvedOffset),
          anchorParagraphIndex: Value(effectiveAnchor?.paragraphIndex),
          anchorCharOffset: Value(effectiveAnchor?.charOffset),
          progressFraction: Value(resolvedProgressFraction),
          currentChapter: Value(_currentChapterTitle),
          updatedAt: DateTime.now(),
        ),
      );
    } catch (e, st) {
      AppLogger.w('Failed to flush reading progress: $e', e, st);
    }
  }

  void _debounceSaveProgress(
    int pageIndex,
    double offset, {
    int? pageIndexInChapter,
    ReadingAnchor? anchor,
  }) {
    if (!_hasLoadedInitialProgress) return;
    _progressSaveDebounce?.cancel();
    _progressSaveDebounce = Timer(const Duration(milliseconds: 500), () {
      _flushSaveProgress(
        pageIndex: pageIndex,
        offset: offset,
        pageIndexInChapter: pageIndexInChapter,
        anchor: anchor,
      );
    });
  }

  void _navigateToPage(int pageIndex) {
    if (pageIndex < 0) return;
    final total = _effectivePageCount > 0 ? _effectivePageCount : 1;
    final clampedPage = pageIndex.clamp(0, total - 1);
    if (clampedPage != _currentPageIndex) {
      _restoredSentenceIndex = null;
    }
    final isReflowable = _isReflowable;

    setState(() {
      _currentPageIndex = clampedPage;
      _currentChapterIndex = clampedPage;
      _currentPageIndexInChapter = 0;
      _currentScrollOffset = 0.0;
    });
    _activeChapterIndexNotifier.value = clampedPage;
    if (isReflowable) {
      _currentIntraChapterFraction = 0.0;
      _lastObservedChapterPageCount = 0;
      _recomputeBookProgress(
        chapterIndex: clampedPage,
        intraChapterFraction: 0.0,
      );
    }

    final settings = ref.read(readerSettingsProvider);
    if (settings.isPaginated) {
      if (isReflowable) {
        _canvasKey.currentState?.jumpToPageInChapter(0);
      } else if (_pageController.hasClients &&
          _pageController.positions.length == 1) {
        _pageController.jumpToPage(clampedPage);
      }
    } else {
      if (_itemScrollController.isAttached) {
        _itemScrollController.jumpTo(index: clampedPage);
      } else {
        _canvasKey.currentState?.scrollToPage(clampedPage);
      }
    }

    if (isReflowable) {
      ref
          .read(activeReadingAnchorProvider.notifier)
          .updateAnchor(
            chapterIndex: clampedPage,
            paragraphIndex: 0,
            charOffset: 0,
          );
    }

    _resolveChapterTitle(clampedPage);
    _debounceSaveProgress(
      clampedPage,
      _currentScrollOffset,
      pageIndexInChapter: 0,
    );
  }

  Future<String> _extractSnippetForAnchor(ReadingAnchor anchor) async {
    if (_isReflowable) {
      try {
        final nodes = await ref.read(
          documentChapterNodesProvider((
            filePath: widget.document.filePath,
            chapterIndex: anchor.chapterIndex,
          )).future,
        );

        if (anchor.paragraphIndex >= 0 &&
            anchor.paragraphIndex < nodes.length) {
          final node = nodes[anchor.paragraphIndex];
          String fullText = '';
          if (node is ParagraphNode) {
            fullText = node.plainText;
          } else if (node is HeadingNode) {
            fullText = node.plainText;
          }

          if (fullText.trim().isNotEmpty) {
            String rawSlice = fullText;
            if (anchor.charOffset > 0 && anchor.charOffset < fullText.length) {
              rawSlice = fullText.substring(anchor.charOffset);
            }
            final clean = rawSlice.replaceAll(RegExp(r'\s+'), ' ').trim();
            if (clean.length > 120) {
              return '${clean.substring(0, 117)}...';
            }
            return clean;
          }
        }
      } catch (_) {
        // Fallback below
      }
    }

    // Fallback for PDF or unloaded EPUB nodes
    final firstSnippet = _canvasKey.currentState?.getFirstVisibleTextSnippet();
    if (firstSnippet != null && firstSnippet.trim().isNotEmpty) {
      final clean = firstSnippet.replaceAll(RegExp(r'\s+'), ' ').trim();
      return clean.length > 120 ? '${clean.substring(0, 117)}...' : clean;
    }

    return _isReflowable
        ? 'Chapter ${anchor.chapterIndex + 1} bookmark'
        : 'Page ${anchor.chapterIndex + 1} bookmark';
  }

  Future<void> _toggleBookmark({Bookmark? existingBookmark}) async {
    final settings = ref.read(readerSettingsProvider);
    final anchor =
        ref.read(activeReadingAnchorProvider) ??
        ReadingAnchor(
          chapterIndex: _currentChapterIndex,
          paragraphIndex: 0,
          charOffset: 0,
        );

    existingBookmark ??= findBookmarkForActivePage(
      bookmarks:
          ref.read(bookmarksStreamProvider(widget.document.id)).value ??
          const [],
      chapterIndex: _currentChapterIndex,
      activePageChunk:
          (_currentChapterPages.isNotEmpty &&
              _currentPageIndexInChapter >= 0 &&
              _currentPageIndexInChapter < _currentChapterPages.length)
          ? _currentChapterPages[_currentPageIndexInChapter]
          : null,
      activeAnchor: anchor,
      isPaginated: settings.isPaginated,
      isEpub: _isReflowable,
    );

    final snippet = await _extractSnippetForAnchor(anchor);
    final result = await ref
        .read(bookmarksControllerProvider)
        .toggleBookmark(
          documentId: widget.document.id,
          anchor: anchor,
          existingBookmarkOnPage: existingBookmark,
          chapterTitle: _currentChapterTitle,
          snippet: snippet,
        );

    if (mounted) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            result == 'added' ? 'Bookmark added' : 'Bookmark removed',
          ),
          duration: const Duration(milliseconds: 1500),
          behavior: SnackBarBehavior.floating,
          width: 200,
        ),
      );
    }
  }

  void _openNavigationDrawer({
    NavigationDrawerTab initialTab = NavigationDrawerTab.contents,
    bool autoFocusSearch = false,
  }) {
    _canvasKey.currentState?.clearAllSelections();
    setState(() {
      _drawerInitialTab = initialTab;
      _drawerAutoFocusSearch = autoFocusSearch;
    });
    _scaffoldKey.currentState?.openDrawer();
  }

  void _openSearchHud() {
    if (!_isTextSearchable) return;
    if (_scaffoldKey.currentState?.isDrawerOpen == true) {
      Navigator.of(context).pop();
    }
    setState(() {
      _isSearchHudVisible = true;
    });
  }

  void _openSearchFromShortcut() {
    if (!_isTextSearchable) return;
    final isMobile = MediaQuery.sizeOf(context).width < 600;
    if (isMobile) {
      _openSearchDrawer();
    } else {
      _openSearchHud();
    }
  }

  void _openSearchDrawer() {
    if (!_isTextSearchable) return;
    if (_isSearchHudVisible) {
      setState(() {
        _isSearchHudVisible = false;
      });
    }
    _openNavigationDrawer(autoFocusSearch: true);
  }

  void _stepSearchMatch({required bool forward}) {
    if (!_isTextSearchable) return;
    final notifier = ref.read(searchControllerProvider.notifier);
    final match = forward ? notifier.nextMatch() : notifier.previousMatch();
    if (match != null) {
      _navigateToAnchor(match.startAnchor);
    }
  }

  void _toggleNavigationDrawer() {
    if (_scaffoldKey.currentState?.isDrawerOpen == true) {
      Navigator.of(context).pop();
    } else {
      _openNavigationDrawer();
    }
  }

  Future<void> _navigateToTocEntry(TocEntry entry) async {
    if (entry.pageIndex < 0) return;
    var paragraphIndex = 0;
    final fragment = entry.fragment;
    if (_isReflowable && fragment != null) {
      try {
        paragraphIndex =
            await DocumentExtractor.resolveFragmentParagraphIndex(
              widget.document.filePath,
              entry.pageIndex,
              fragment,
            ) ??
            0;
      } catch (_) {}
    }
    if (!mounted) return;
    final tocTitle = entry.title.trim();
    if (tocTitle.isNotEmpty) {
      _currentChapterTitle = tocTitle;
      _chapterTitleNotifier.value = tocTitle;
    }
    await _navigateToAnchor(
      ReadingAnchor(
        chapterIndex: entry.pageIndex,
        paragraphIndex: paragraphIndex,
        charOffset: 0,
      ),
    );
  }

  Future<void> _navigateToAnchor(ReadingAnchor anchor) async {
    final total = _effectivePageCount > 0 ? _effectivePageCount : 1;
    final clampedChapter = anchor.chapterIndex.clamp(0, total - 1);
    final isReflowable = _isReflowable;

    if (!isReflowable) {
      _navigateToPage(clampedChapter);
      return;
    }

    final settings = ref.read(readerSettingsProvider);
    if (settings.isPaginated) {
      if (_currentChapterIndex == clampedChapter &&
          _currentChapterPages.isNotEmpty) {
        final targetPage = ChapterPaginator.findPageForAnchor(
          pages: _currentChapterPages,
          paragraphIndex: anchor.paragraphIndex,
          charOffset: anchor.charOffset,
        );
        setState(() {
          _currentPageIndexInChapter = targetPage;
        });
        _canvasKey.currentState?.jumpToPageInChapter(targetPage);
        ref
            .read(activeReadingAnchorProvider.notifier)
            .updateAnchor(
              chapterIndex: clampedChapter,
              paragraphIndex: anchor.paragraphIndex,
              charOffset: anchor.charOffset,
            );
        _debounceSaveProgress(
          clampedChapter,
          0.0,
          pageIndexInChapter: targetPage,
        );
      } else {
        setState(() {
          _currentPageIndex = clampedChapter;
          _currentChapterIndex = clampedChapter;
          _currentPageIndexInChapter = 0;
          _currentScrollOffset = 0.0;
        });
        ref
            .read(activeReadingAnchorProvider.notifier)
            .updateAnchor(
              chapterIndex: clampedChapter,
              paragraphIndex: anchor.paragraphIndex,
              charOffset: anchor.charOffset,
            );
        _resolveChapterTitle(clampedChapter);

        try {
          final paginationParams = PaginationParams(
            filePath: widget.document.filePath,
            chapterIndex: clampedChapter,
            maxWidth: _currentColumnWidth ?? 600.0,
            maxHeight: _currentColumnHeight ?? 800.0,
            textStyle: settings.toReaderTextStyle(
              ReaderTheme.of(context).textPrimary,
            ),
            paragraphSpacing: settings.paragraphSpacing,
            textAlign: settings.textAlignment.toFlutterTextAlign(),
          );
          final pages = await ref.read(
            chapterPagesProvider(paginationParams).future,
          );
          if (mounted && pages.isNotEmpty) {
            _currentChapterPages = pages;
            final targetPage = ChapterPaginator.findPageForAnchor(
              pages: pages,
              paragraphIndex: anchor.paragraphIndex,
              charOffset: anchor.charOffset,
            );
            setState(() {
              _currentPageIndexInChapter = targetPage;
            });
            _canvasKey.currentState?.jumpToPageInChapter(targetPage);
            _debounceSaveProgress(
              clampedChapter,
              0.0,
              pageIndexInChapter: targetPage,
            );
          }
        } catch (_) {
          _canvasKey.currentState?.jumpToPageInChapter(0);
        }
      }
    } else {
      setState(() {
        _currentPageIndex = clampedChapter;
        _currentChapterIndex = clampedChapter;
      });
      _activeChapterIndexNotifier.value = clampedChapter;
      _canvasKey.currentState?.navigateToAnchor(anchor);
      _resolveChapterTitle(clampedChapter);
      _debounceSaveProgress(clampedChapter, 0.0);
    }
  }

  Future<void> _openSettingsModal([
    SettingsTab initialTab = SettingsTab.display,
  ]) async {
    _canvasKey.currentState?.clearAllSelections();
    setState(() => _isSettingsOpen = true);
    try {
      await SettingsModal.show(
        context,
        initialTab: initialTab,
        onToggleTts: _toggleTtsPlayback,
        showTextAlignment: _isReflowable,
        activeFilePath: widget.document.filePath,
      );
    } finally {
      if (mounted) {
        setState(() => _isSettingsOpen = false);
      }
    }
    if (!mounted) return;
    _canvasKey.currentState?.requestFocus();
  }

  Future<void> _startTts({
    String? fromSentence,
    ReadingAnchor? fromAnchor,
  }) async {
    final hadExplicitTarget = fromSentence != null || fromAnchor != null;
    if (!hadExplicitTarget) {
      final visibleSnippet = _canvasKey.currentState
          ?.getFirstVisibleTextSnippet();
      if (visibleSnippet != null && visibleSnippet.trim().isNotEmpty) {
        fromSentence = visibleSnippet.trim();
        AppLogger.d(
          '>>> [TTS UI] _startTts resolved visible snippet: "$fromSentence" <<<',
        );
      }
    }

    AppLogger.d(
      '>>> [TTS UI] _startTts called (fromSentence: ${fromSentence != null}, fromAnchor: $fromAnchor) <<<',
    );
    setState(() {
      _isUserDesyncedFromTts = false;
    });
    try {
      if (_isReflowable) {
        final settings = ref.read(readerSettingsProvider);
        final totalChapters = _effectivePageCount > 0 ? _effectivePageCount : 1;
        ReadingAnchor? fallbackAnchor = fromAnchor;
        if (fallbackAnchor == null && !hadExplicitTarget) {
          final storedAnchor = ref.read(activeReadingAnchorProvider);
          if (storedAnchor != null &&
              storedAnchor.chapterIndex == _currentPageIndex) {
            if (!settings.isPaginated || _currentChapterPages.isEmpty) {
              fallbackAnchor = storedAnchor;
            } else {
              final anchorPage = ChapterPaginator.findPageForAnchor(
                pages: _currentChapterPages,
                paragraphIndex: storedAnchor.paragraphIndex,
                charOffset: storedAnchor.charOffset,
              );
              if (anchorPage == _currentPageIndexInChapter) {
                fallbackAnchor = storedAnchor;
              }
            }
          }
        }

        final started = await _ttsSessionNotifier.startSession(
          document: widget.document,
          chapterIndex: _currentPageIndex,
          totalChapters: totalChapters,
          fromSentence: fromSentence,
          fromAnchor: fallbackAnchor,
        );
        if (started) {
          _activeTtsDocumentId = widget.document.id;
          if (mounted) {
            setState(() {
              _isTtsBarVisible = true;
            });
          }
          return;
        }
        if (!mounted) return;

        String textToRead = '';

        if (settings.isPaginated) {
          List<PageChunk> pages = _currentChapterPages;
          if (pages.isEmpty) {
            final width =
                _currentColumnWidth ??
                (MediaQuery.sizeOf(context).width -
                        (settings.horizontalPadding * 2))
                    .clamp(100.0, settings.contentMaxWidth);
            final height =
                _currentColumnHeight ??
                (MediaQuery.sizeOf(context).height -
                        (Spacing.xl * 2 + 80.0) -
                        32.0)
                    .clamp(100.0, MediaQuery.sizeOf(context).height);
            final theme = ReaderTheme.of(context);
            final paginationParams = PaginationParams(
              filePath: widget.document.filePath,
              chapterIndex: _currentPageIndex,
              maxWidth: width,
              maxHeight: height,
              textStyle: settings.toReaderTextStyle(theme.textPrimary),
              paragraphSpacing: settings.paragraphSpacing,
              textAlign: settings.textAlignment.toFlutterTextAlign(),
            );
            try {
              pages = await ref.read(
                chapterPagesProvider(paginationParams).future,
              );
              _currentChapterPages = pages;
            } catch (_) {}
          }

          var chunkIdx = 0;
          final canvas = _canvasKey.currentState;
          if (_isReflowable) {
            final safePage = canvas?.safeGetEpubPage();
            if (safePage != null) {
              chunkIdx = safePage.round();
            } else {
              chunkIdx = _currentPageIndexInChapter;
            }
          } else {
            final safePage = canvas?.safeGetPage();
            if (safePage != null) {
              chunkIdx = safePage.round();
            } else {
              chunkIdx = _currentPageIndexInChapter;
            }
          }
          chunkIdx = chunkIdx.clamp(0, pages.isNotEmpty ? pages.length - 1 : 0);

          if (fromSentence != null &&
              fromSentence.trim().isNotEmpty &&
              pages.isNotEmpty) {
            final lowerFrom = fromSentence.toLowerCase().trim();
            for (var p = 0; p < pages.length; p++) {
              if (pages[p].plainText.toLowerCase().contains(lowerFrom)) {
                chunkIdx = p;
                break;
              }
            }
          }

          // If the current page is an image or has no text, advance to the first subsequent page with text
          while (chunkIdx < pages.length &&
              pages[chunkIdx].plainText.trim().isEmpty) {
            chunkIdx++;
          }
          if (chunkIdx >= pages.length) {
            // No text in remainder of chapter
            return;
          }
          if (chunkIdx != _currentPageIndexInChapter) {
            if (_isReflowable) {
              _canvasKey.currentState?.animateToPageInChapter(chunkIdx);
            } else if (_pageController.hasClients &&
                _pageController.positions.length == 1) {
              final curP = _canvasKey.currentState?.safeGetPage();
              if (curP?.round() != chunkIdx) {
                _pageController.animateToPage(
                  chunkIdx,
                  duration: const Duration(milliseconds: 250),
                  curve: Curves.easeInOut,
                );
              }
            }
            setState(() {
              _currentPageIndexInChapter = chunkIdx;
            });
          }

          final buffer = StringBuffer();
          for (var i = chunkIdx; i < pages.length; i++) {
            final t = pages[i].plainText.trim();
            if (t.isNotEmpty) {
              if (buffer.isNotEmpty) buffer.write('\n\n');
              buffer.write(t);
            }
          }
          textToRead = buffer.toString();
        } else {
          // Continuous mode or fallback: extract from semantic AST nodes
          final chapterNodes = await ref.read(
            documentChapterNodesProvider((
              filePath: widget.document.filePath,
              chapterIndex: _currentPageIndex,
            )).future,
          );

          final texts = <String>[];
          for (final node in chapterNodes) {
            if (node is ParagraphNode) {
              final t = node.plainText.trim();
              if (t.isNotEmpty) texts.add(t);
            } else if (node is HeadingNode) {
              final t = node.plainText.trim();
              if (t.isNotEmpty) texts.add(t);
            }
          }
          textToRead = texts.join('\n\n');
        }

        if (fromSentence != null && fromSentence.trim().isNotEmpty) {
          final needle = fromSentence.replaceAll(RegExp(r'\s+'), ' ').trim();
          final words = needle
              .replaceAll(RegExp(r'[“”"’‘\.,;:!?\(\)\[\]]'), ' ')
              .split(RegExp(r'\s+'))
              .where((w) => w.length > 1)
              .toList();

          int matchStart = -1;

          // 1. Direct contains check
          final directIdx = textToRead.indexOf(needle);
          if (directIdx != -1) {
            matchStart = directIdx;
          } else {
            // 2. Normalized word sequence match (first 3-6 significant words)
            final searchWords = words.length >= 3
                ? words.take(5).toList()
                : words;
            if (searchWords.isNotEmpty) {
              final pattern = RegExp(
                searchWords.map(RegExp.escape).join(r'[\s\S]{1,15}?'),
                caseSensitive: false,
              );
              final match = pattern.firstMatch(textToRead);
              if (match != null) {
                var sStart = match.start;
                while (sStart > 0 &&
                    textToRead[sStart - 1] != '\n' &&
                    textToRead[sStart - 1] != '.' &&
                    textToRead[sStart - 1] != '!' &&
                    textToRead[sStart - 1] != '?') {
                  sStart--;
                }
                while (sStart < match.start &&
                    (textToRead[sStart].trim().isEmpty ||
                        textToRead[sStart] == '.' ||
                        textToRead[sStart] == '"' ||
                        textToRead[sStart] == '”' ||
                        textToRead[sStart] == '’' ||
                        textToRead[sStart] == "'")) {
                  sStart++;
                }
                matchStart = sStart;
              }
            }
          }

          if (matchStart != -1 && matchStart < textToRead.length) {
            textToRead = textToRead.substring(matchStart).trim();
            AppLogger.d(
              '>>> [TTS UI] _startTts sliced textToRead to ${textToRead.length} chars (starts with: "${textToRead.substring(0, textToRead.length.clamp(0, 50))}") <<<',
            );
          }
        } else if (!settings.isPaginated) {
          // If starting without a selected sentence in continuous mode, start from the active reading anchor if on this chapter
          final anchor = ref.read(activeReadingAnchorProvider);
          if (anchor != null &&
              anchor.chapterIndex == _currentPageIndex &&
              (anchor.paragraphIndex > 0 || anchor.charOffset > 0)) {
            final chapterNodes = await ref.read(
              documentChapterNodesProvider((
                filePath: widget.document.filePath,
                chapterIndex: _currentPageIndex,
              )).future,
            );
            var charCount = 0;
            var startIndex = 0;
            for (var i = 0; i < chapterNodes.length; i++) {
              final node = chapterNodes[i];
              final nodeText = (node is ParagraphNode)
                  ? node.plainText.trim()
                  : (node is HeadingNode)
                  ? node.plainText.trim()
                  : '';
              if (nodeText.isEmpty) continue;

              if (i == anchor.paragraphIndex) {
                startIndex =
                    charCount + anchor.charOffset.clamp(0, nodeText.length);
                break;
              }
              charCount += nodeText.length + 2; // +2 for '\n\n'
            }
            if (startIndex > 0 && startIndex < textToRead.length) {
              textToRead = textToRead.substring(startIndex).trim();
            }
          }
        }

        textToRead = textToRead.trim();
        if (textToRead.isEmpty ||
            !TtsTextNormalizer.hasAlphanumeric(textToRead)) {
          _showNoExtractableTtsTextNotice();
          return;
        }

        if (mounted) {
          setState(() {
            _isTtsBarVisible = true;
          });
        }

        AppLogger.d(
          '>>> [TTS UI] starting EPUB fallback session with ${textToRead.length} chars (chapter $_currentPageIndex) <<<',
        );
        await _ttsSessionNotifier.startSession(
          document: widget.document,
          chapterIndex: _currentPageIndex,
          totalChapters: totalChapters,
          preExtractedText: textToRead,
        );
        return;
      }

      final totalPageCount = _effectivePageCount > 0
          ? _effectivePageCount
          : 1;

      // 1. Determine chapter page range [chapterStartPage, chapterEndPage) from TOC
      int chapterStartPage = _currentPageIndex;
      int chapterEndPage = _currentPageIndex + 1;

      try {
        final tocAsync = ref.read(
          documentTocProvider(widget.document.filePath),
        );
        final entries = tocAsync.asData?.value;
        if (entries != null && entries.isNotEmpty) {
          final flatList = <TocEntry>[];
          void flatten(List<TocEntry> list) {
            for (final item in list) {
              flatList.add(item);
              if (item.children.isNotEmpty) flatten(item.children);
            }
          }

          flatten(entries);
          flatList.sort((a, b) => a.pageIndex.compareTo(b.pageIndex));

          TocEntry? currentChapter;
          int? nextChapterStart;
          for (var i = 0; i < flatList.length; i++) {
            if (flatList[i].pageIndex <= _currentPageIndex) {
              currentChapter = flatList[i];
              for (var j = i + 1; j < flatList.length; j++) {
                if (flatList[j].pageIndex > currentChapter.pageIndex) {
                  nextChapterStart = flatList[j].pageIndex;
                  break;
                }
              }
            }
          }

          if (currentChapter != null) {
            chapterStartPage = currentChapter.pageIndex;
            if (nextChapterStart != null &&
                nextChapterStart > chapterStartPage) {
              chapterEndPage = nextChapterStart;
            } else {
              chapterEndPage = totalPageCount;
            }
          }
        }
      } catch (_) {}

      // 2. Also take into account visible items if continuous scroll is active
      final settings = ref.read(readerSettingsProvider);
      var effectiveEndPage = chapterEndPage;
      if (!settings.isPaginated &&
          _itemPositionsListener.itemPositions.value.isNotEmpty) {
        for (final pos in _itemPositionsListener.itemPositions.value) {
          if (pos.itemTrailingEdge > 0.0 && pos.itemLeadingEdge < 1.0) {
            if (pos.index + 1 > effectiveEndPage) {
              effectiveEndPage = pos.index + 1;
            }
          }
        }
      }

      // 3. Collect page text blocks across the full chapter / visible range
      final pageTexts = <String>[];
      final startIdx = _currentPageIndex;
      final targetEnd = effectiveEndPage > startIdx
          ? effectiveEndPage
          : (startIdx + 1);

      for (var idx = startIdx; idx < targetEnd && idx < totalPageCount; idx++) {
        final pageContent = await ref.read(
          documentPageContentProvider((
            filePath: widget.document.filePath,
            pageIndex: idx,
          )).future,
        );
        var raw = pageContent.plainText.trim();
        if (raw.isNotEmpty) {
          raw = TtsTextNormalizer.flattenSoftLineBreaks(raw);
          if (raw.isNotEmpty) {
            pageTexts.add(raw);
          }
        }
      }

      // If the collected text is short (e.g. only a heading < 1500 chars) and more pages exist in the chapter/document,
      // continue collecting subsequent pages so the complete chapter text is passed.
      var nextIdx = targetEnd;
      while (nextIdx < totalPageCount) {
        var currentCombined = pageTexts.join('\n\n');
        currentCombined = TtsTextNormalizer.filterPlaceholdersAndTags(
          currentCombined,
        );
        if (currentCombined.trim().length >= 1500) break;

        final nextContent = await ref.read(
          documentPageContentProvider((
            filePath: widget.document.filePath,
            pageIndex: nextIdx,
          )).future,
        );
        var raw = nextContent.plainText.trim();
        if (raw.isNotEmpty) {
          raw = TtsTextNormalizer.flattenSoftLineBreaks(raw);
          if (raw.isNotEmpty) {
            pageTexts.add(raw);
          }
        }
        nextIdx++;
      }

      var textToRead = pageTexts.join('\n\n');

      // 4. Filter out [image] placeholders and non-text tokens
      textToRead = TtsTextNormalizer.filterPlaceholdersAndTags(textToRead);

      // Normalize line breaks into paragraph structure
      textToRead = TtsTextNormalizer.flattenSoftLineBreaks(textToRead);

      final restoredPdfSentenceIndex =
          !hadExplicitTarget ? _restoredSentenceIndex : null;
      if ((restoredPdfSentenceIndex == null || restoredPdfSentenceIndex == 0) &&
          fromSentence != null &&
          fromSentence.trim().isNotEmpty) {
        final needle = fromSentence.replaceAll(RegExp(r'\s+'), ' ').trim();
        final words = needle.split(' ').where((w) => w.isNotEmpty).toList();
        if (words.isNotEmpty) {
          final needlePattern = RegExp(
            words.map(RegExp.escape).join(r'\s+'),
            caseSensitive: false,
          );
          final match = needlePattern.firstMatch(textToRead);
          if (match != null) {
            textToRead = textToRead.substring(match.start);
          } else {
            // If needle was not found in visible text, search subsequent pages
            for (var i = nextIdx; i < totalPageCount; i++) {
              final content = await ref.read(
                documentPageContentProvider((
                  filePath: widget.document.filePath,
                  pageIndex: i,
                )).future,
              );
              var pText = content.plainText;
              pText = TtsTextNormalizer.filterPlaceholdersAndTags(pText);
              pText = TtsTextNormalizer.flattenSoftLineBreaks(pText);
              final pMatch = needlePattern.firstMatch(pText);
              if (pMatch != null) {
                textToRead = pText.substring(pMatch.start);
                break;
              }
            }
          }
        }
      }

      // Final cleanup of residual orphan brackets and whitespace check
      textToRead = textToRead.replaceAll(
        RegExp(r'\[image[^\]]*\]', caseSensitive: false),
        '',
      );
      textToRead = textToRead.replaceAll(RegExp(r'<[^>]*>'), '');
      textToRead = textToRead.replaceAll(RegExp(r'\[\s*\]'), '');
      textToRead = textToRead.trim();

      final sanitization = PdfTextSanitizer.sanitizeForTts(textToRead);
      if (sanitization.isEntirelyUnreadable) {
        AppLogger.w(
          '[ReaderScreen] PDF page $_currentPageIndex text layer is corrupted/unreadable; skipping TTS.',
        );
        if (!ref.read(ttsStateProvider).isStopped) {
          ref.read(ttsStateProvider.notifier).stop();
        }
        _showUnreadablePdfTtsNotice();
        return;
      }
      if (sanitization.hadGarbledContent) {
        AppLogger.w(
          '[ReaderScreen] Skipped ${sanitization.skippedSegmentCount} corrupted segment(s) on PDF page $_currentPageIndex.',
        );
      }
      textToRead = sanitization.sanitizedText;

      if (textToRead.isEmpty || !TtsTextNormalizer.hasAlphanumeric(textToRead)) {
        if (!ref.read(ttsStateProvider).isStopped) {
          ref.read(ttsStateProvider.notifier).stop();
        }
        _showNoExtractableTtsTextNotice();
        return;
      }

      if (mounted) {
        setState(() {
          _isTtsBarVisible = true;
        });
      }

      AppLogger.d(
        '>>> [TTS UI] starting session with ${textToRead.length} chars <<<',
      );
      await _ttsSessionNotifier.startSession(
        document: widget.document,
        chapterIndex: _currentPageIndex,
        totalChapters: totalPageCount,
        preExtractedText: textToRead,
        startSentenceIndex: restoredPdfSentenceIndex ?? 0,
      );
    } catch (e, st) {
      AppLogger.e('Error starting TTS: $e', e, st);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('TTS failed to start: $e'),
            duration: const Duration(seconds: 6),
          ),
        );
      }
    }
  }

  void _showUnreadablePdfTtsNotice() {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(
          content: Text(
            'This PDF page has an unreadable or corrupted text encoding and cannot be read aloud.',
          ),
          behavior: SnackBarBehavior.floating,
        ),
      );
  }

  void _showNoExtractableTtsTextNotice() {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(
          content: Text(
            'No extractable text available for Read Aloud on this page.',
          ),
          behavior: SnackBarBehavior.floating,
          duration: Duration(seconds: 3),
        ),
      );
  }

  void _toggleTtsPlayback() {
    AppLogger.d('>>> [TTS UI] _toggleTtsPlayback called <<<');
    final hasInstalledModels = ref.read(hasInstalledTtsModelsProvider);
    if (!hasInstalledModels) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('No TTS engine downloaded.'),
          duration: Duration(seconds: 2),
        ),
      );
      VoiceManagerScreen.show(context);
      return;
    }

    final ttsState = ref.read(ttsStateProvider);
    if (ttsState.isPlaying) {
      ref.read(ttsStateProvider.notifier).pause();
    } else if (ttsState.isPaused) {
      ref.read(ttsStateProvider.notifier).play();
      setState(() => _isTtsBarVisible = true);
    } else {
      _startTts();
    }
  }

  void _seekForwardTts() {
    final ttsState = ref.read(ttsStateProvider);
    if (ttsState.totalSentences > 0) {
      ref.read(ttsStateProvider.notifier).nextSentence();
    } else if (ttsState.isStopped) {
      _startTts();
    }
  }

  void _seekBackwardTts() {
    final ttsState = ref.read(ttsStateProvider);
    if (ttsState.totalSentences > 0) {
      ref.read(ttsStateProvider.notifier).previousSentence();
    }
  }

  void _turnToNextPage() {
    _canvasKey.currentState?.goToNextPage();
  }

  void _turnToPreviousPage() {
    _canvasKey.currentState?.goToPreviousPage();
  }

  void _turnToFirstPage() {
    _canvasKey.currentState?.goToFirstPage();
  }

  void _turnToLastPage() {
    _canvasKey.currentState?.goToLastPage();
  }

  @override
  Widget build(BuildContext context) {
    final theme = ReaderTheme.of(context);
    final settings = ref.watch(readerSettingsProvider);
    final isTtsPlaying = ref.watch(ttsStateProvider.select((s) => s.isPlaying));
    final isReflowable = _isReflowable;
    _lastKnownIsPaginated = settings.isPaginated;

    // Keep mounted reader viewport synced when the headless TTS session
    // advances chapters (including after background/lock-screen playback).
    ref.listen<TtsSessionState>(ttsSessionProvider, (previous, next) {
      _activeTtsDocumentId = next.activeDocument?.id;
      if (next.activeDocument?.id == widget.document.id &&
          previous?.activeChapterIndex != next.activeChapterIndex &&
          !_isUserDesyncedFromTts &&
          next.activeChapterIndex != _currentChapterIndex) {
        _navigateToPage(next.activeChapterIndex);
      }
    });

    ref.listen<String?>(ttsStateProvider.select((s) => s.errorMessage), (
      previous,
      next,
    ) {
      if (next != null && next.isNotEmpty && next != previous && mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(next),
              duration: const Duration(seconds: 6),
            ),
          );
      }
    });

    ref.listen<ReadingAnchor?>(activeReadingAnchorProvider, (previous, next) {
      if (!_isReflowable || next == null) return;
      if (!_hasLoadedInitialProgress || _isRestoring) return;
      _lastKnownAnchor = next;
      if (!ref.read(readerSettingsProvider).isPaginated && next != previous) {
        _debounceSaveProgress(next.chapterIndex, 0.0, anchor: next);
      }
    });

    final shortcuts = <ShortcutActivator, Intent>{
      // In-Book Search Toggle: Ctrl + F, Cmd + F
      const SingleActivator(LogicalKeyboardKey.keyF, control: true):
          const ToggleSearchIntent(),
      const SingleActivator(LogicalKeyboardKey.keyF, meta: true):
          const ToggleSearchIntent(),

      // Next / Previous Search Match: F3, Shift+F3, Ctrl/Cmd+G, Ctrl/Cmd+Shift+G
      const SingleActivator(LogicalKeyboardKey.f3):
          const NextSearchMatchIntent(),
      const SingleActivator(LogicalKeyboardKey.f3, shift: true):
          const PreviousSearchMatchIntent(),
      const SingleActivator(LogicalKeyboardKey.keyG, control: true):
          const NextSearchMatchIntent(),
      const SingleActivator(LogicalKeyboardKey.keyG, meta: true):
          const NextSearchMatchIntent(),
      const SingleActivator(LogicalKeyboardKey.keyG, control: true, shift: true):
          const PreviousSearchMatchIntent(),
      const SingleActivator(LogicalKeyboardKey.keyG, meta: true, shift: true):
          const PreviousSearchMatchIntent(),

      // Bookmark Toggle: Ctrl + D, Cmd + D
      const SingleActivator(LogicalKeyboardKey.keyD, control: true):
          const ToggleBookmarkIntent(),
      const SingleActivator(LogicalKeyboardKey.keyD, meta: true):
          const ToggleBookmarkIntent(),

      // Navigation Drawer Toggle: Ctrl + T, Cmd + T
      const SingleActivator(LogicalKeyboardKey.keyT, control: true):
          const ToggleNavigationDrawerIntent(),
      const SingleActivator(LogicalKeyboardKey.keyT, meta: true):
          const ToggleNavigationDrawerIntent(),

      // TTS Toggle: Ctrl + Space, hardware media keys
      const SingleActivator(LogicalKeyboardKey.space, control: true):
          const ToggleTtsPlaybackIntent(),
      const SingleActivator(LogicalKeyboardKey.space, meta: true):
          const ToggleTtsPlaybackIntent(),
      const SingleActivator(LogicalKeyboardKey.mediaPlayPause):
          const ToggleTtsPlaybackIntent(),
      const SingleActivator(LogicalKeyboardKey.mediaPlay):
          const ToggleTtsPlaybackIntent(),
      const SingleActivator(LogicalKeyboardKey.mediaPause):
          const ToggleTtsPlaybackIntent(),

      // Seek / Skip TTS: Alt + Right Arrow (forward), Alt + Left Arrow (backward)
      const SingleActivator(LogicalKeyboardKey.arrowRight, alt: true):
          const TtsSeekForwardIntent(),
      const SingleActivator(LogicalKeyboardKey.arrowLeft, alt: true):
          const TtsSeekBackwardIntent(),

      // Standard page navigation: Arrow Left/Right/Up/Down without Alt, PageUp/PageDown, Space / Shift + Space, Home / End
      const SingleActivator(LogicalKeyboardKey.arrowRight):
          const ReaderNextPageIntent(),
      const SingleActivator(LogicalKeyboardKey.arrowDown):
          const ReaderNextPageIntent(),
      const SingleActivator(LogicalKeyboardKey.pageDown):
          const ReaderNextPageIntent(),
      const SingleActivator(LogicalKeyboardKey.space):
          const ReaderNextPageIntent(),
      const SingleActivator(LogicalKeyboardKey.space, shift: true):
          const ReaderPreviousPageIntent(),
      const SingleActivator(LogicalKeyboardKey.arrowLeft):
          const ReaderPreviousPageIntent(),
      const SingleActivator(LogicalKeyboardKey.arrowUp):
          const ReaderPreviousPageIntent(),
      const SingleActivator(LogicalKeyboardKey.pageUp):
          const ReaderPreviousPageIntent(),
      const SingleActivator(LogicalKeyboardKey.home):
          const ReaderFirstPageIntent(),
      const SingleActivator(LogicalKeyboardKey.end):
          const ReaderLastPageIntent(),

      // PDF Original Layout Zoom: Ctrl/Cmd + (= / +), (-), (0)
      const SingleActivator(LogicalKeyboardKey.equal, control: true):
          const PdfZoomInIntent(),
      const SingleActivator(LogicalKeyboardKey.equal, control: true, shift: true):
          const PdfZoomInIntent(),
      const SingleActivator(LogicalKeyboardKey.add, control: true):
          const PdfZoomInIntent(),
      const SingleActivator(LogicalKeyboardKey.numpadAdd, control: true):
          const PdfZoomInIntent(),
      const SingleActivator(LogicalKeyboardKey.equal, meta: true):
          const PdfZoomInIntent(),
      const SingleActivator(LogicalKeyboardKey.equal, meta: true, shift: true):
          const PdfZoomInIntent(),
      const SingleActivator(LogicalKeyboardKey.add, meta: true):
          const PdfZoomInIntent(),
      const SingleActivator(LogicalKeyboardKey.numpadAdd, meta: true):
          const PdfZoomInIntent(),
      const SingleActivator(LogicalKeyboardKey.minus, control: true):
          const PdfZoomOutIntent(),
      const SingleActivator(LogicalKeyboardKey.numpadSubtract, control: true):
          const PdfZoomOutIntent(),
      const SingleActivator(LogicalKeyboardKey.minus, meta: true):
          const PdfZoomOutIntent(),
      const SingleActivator(LogicalKeyboardKey.numpadSubtract, meta: true):
          const PdfZoomOutIntent(),
      const SingleActivator(LogicalKeyboardKey.digit0, control: true):
          const PdfZoomResetIntent(),
      const SingleActivator(LogicalKeyboardKey.numpad0, control: true):
          const PdfZoomResetIntent(),
      const SingleActivator(LogicalKeyboardKey.digit0, meta: true):
          const PdfZoomResetIntent(),
      const SingleActivator(LogicalKeyboardKey.numpad0, meta: true):
          const PdfZoomResetIntent(),
    };

    final actions = <Type, Action<Intent>>{
      ToggleSearchIntent: CallbackAction<ToggleSearchIntent>(
        onInvoke: (_) => _openSearchFromShortcut(),
      ),
      NextSearchMatchIntent: CallbackAction<NextSearchMatchIntent>(
        onInvoke: (_) => _stepSearchMatch(forward: true),
      ),
      PreviousSearchMatchIntent: CallbackAction<PreviousSearchMatchIntent>(
        onInvoke: (_) => _stepSearchMatch(forward: false),
      ),
      ToggleBookmarkIntent: CallbackAction<ToggleBookmarkIntent>(
        onInvoke: (_) => _toggleBookmark(),
      ),
      ToggleNavigationDrawerIntent:
          CallbackAction<ToggleNavigationDrawerIntent>(
            onInvoke: (_) => _toggleNavigationDrawer(),
          ),
      ToggleTtsPlaybackIntent: CallbackAction<ToggleTtsPlaybackIntent>(
        onInvoke: (_) => _toggleTtsPlayback(),
      ),
      TtsSeekForwardIntent: CallbackAction<TtsSeekForwardIntent>(
        onInvoke: (_) => _seekForwardTts(),
      ),
      TtsSeekBackwardIntent: CallbackAction<TtsSeekBackwardIntent>(
        onInvoke: (_) => _seekBackwardTts(),
      ),
      ReaderNextPageIntent: CallbackAction<ReaderNextPageIntent>(
        onInvoke: (_) => _turnToNextPage(),
      ),
      ReaderPreviousPageIntent: CallbackAction<ReaderPreviousPageIntent>(
        onInvoke: (_) => _turnToPreviousPage(),
      ),
      ReaderFirstPageIntent: CallbackAction<ReaderFirstPageIntent>(
        onInvoke: (_) => _turnToFirstPage(),
      ),
      ReaderLastPageIntent: CallbackAction<ReaderLastPageIntent>(
        onInvoke: (_) => _turnToLastPage(),
      ),
      PdfZoomInIntent: CallbackAction<PdfZoomInIntent>(
        onInvoke: (_) => _canvasKey.currentState?.zoomInPdf(),
      ),
      PdfZoomOutIntent: CallbackAction<PdfZoomOutIntent>(
        onInvoke: (_) => _canvasKey.currentState?.zoomOutPdf(),
      ),
      PdfZoomResetIntent: CallbackAction<PdfZoomResetIntent>(
        onInvoke: (_) => _canvasKey.currentState?.resetPdfZoom(),
      ),
    };

    return Shortcuts(
      shortcuts: shortcuts,
      child: Actions(
        actions: actions,
        child: Focus(
          autofocus: true,
          onKeyEvent: (_, event) =>
              handleKeyboardShortcutsTrigger(context, event),
          child: Scaffold(
            key: _scaffoldKey,
            backgroundColor: isReflowable
                ? theme.bgCanvas
                : theme.pdfViewportBackdrop,
            drawer: ReaderNavigationDrawer(
              documentId: widget.document.id,
              filePath: widget.document.filePath,
              documentTitle: widget.document.title,
              documentAuthor: widget.document.author,
              currentPageIndex: _currentChapterIndex,
              isPaginated: settings.isPaginated,
              initialTab: _drawerInitialTab,
              autoFocusSearch: _drawerAutoFocusSearch,
              onSelectPage: (pageIndex) {
                Navigator.of(context).pop();
                setState(() {
                  _currentPageIndexInChapter = 0;
                });
                _navigateToPage(pageIndex);
              },
              onSelectAnchor: (anchor) {
                Navigator.of(context).pop();
                _navigateToAnchor(anchor);
              },
              onSelectTocEntry: (entry) {
                Navigator.of(context).pop();
                _navigateToTocEntry(entry);
              },
              onSelectSearchMatch: (match) {
                Navigator.of(context).pop();
                _navigateToAnchor(match.startAnchor);
                setState(() {
                  _isSearchHudVisible = true;
                });
              },
            ),
            body: LayoutBuilder(
              builder: (context, constraints) {
                final columnWidth = EpubPaginationMetrics.computeColumnWidth(
                  viewportWidth: constraints.maxWidth,
                  horizontalPadding: settings.horizontalPadding,
                  maxContentWidth: settings.contentMaxWidth,
                );
                final columnHeight = EpubPaginationMetrics.computeColumnHeight(
                  constraints.maxHeight,
                );
                _currentColumnWidth = columnWidth;
                _currentColumnHeight = columnHeight;

                List<PageChunk>? epubChunks;
                List<DocumentNode>? epubNodes;

                if (isReflowable) {
                  if (settings.isPaginated) {
                    final paginationParams = PaginationParams(
                      filePath: widget.document.filePath,
                      chapterIndex: _currentChapterIndex,
                      maxWidth: columnWidth,
                      maxHeight: columnHeight,
                      textStyle: settings.toReaderTextStyle(theme.textPrimary),
                      paragraphSpacing: settings.paragraphSpacing,
                      textAlign: settings.textAlignment.toFlutterTextAlign(),
                    );
                    final pagesAsync = ref.watch(
                      chapterPagesProvider(paginationParams),
                    );
                    epubChunks = pagesAsync.asData?.value;
                    if (epubChunks != null && epubChunks.isNotEmpty) {
                      _currentChapterPages = epubChunks;
                      if (_lastObservedChapterPageCount != epubChunks.length) {
                        _lastObservedChapterPageCount = epubChunks.length;
                        final totalForPostFrame = _chapterWeights.isNotEmpty
                            ? _chapterWeights.length
                            : _effectivePageCount;
                        final intraForPostFrame =
                            ReadingProgressCalculator
                                .computePaginatedIntraChapterFraction(
                                  pageIndexInChapter:
                                      _currentPageIndexInChapter,
                                  totalPagesInChapter: epubChunks.length,
                                  chapterIndex: _currentChapterIndex,
                                  totalChapters: totalForPostFrame,
                                );
                        _currentIntraChapterFraction = intraForPostFrame;
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          if (!mounted) return;
                          _recomputeBookProgress(
                            chapterIndex: _currentChapterIndex,
                            intraChapterFraction: intraForPostFrame,
                          );
                        });
                      }
                    }
                  } else {
                    _continuousInitialNodesChapter ??= _currentChapterIndex;
                    final nodesAsync = ref.watch(
                      documentChapterNodesProvider((
                        filePath: widget.document.filePath,
                        chapterIndex: _continuousInitialNodesChapter!,
                      )),
                    );
                    epubNodes = nodesAsync.asData?.value;
                  }
                }

                final isMobile = constraints.maxWidth < 600;
                final bottomPadding = MediaQuery.paddingOf(context).bottom;
                final ttsBarBottom = isMobile
                    ? bottomPadding + (_isChromeVisible ? 72 : Spacing.lg)
                    : Spacing.xl + bottomPadding + 16;
                final jumpChipBottom = isMobile
                    ? ttsBarBottom + 76
                    : Spacing.xl + bottomPadding + 76;

                return Stack(
                  children: [
                    // Top edge hover detector to reveal chrome
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      height: 32,
                      child: MouseRegion(
                        onHover: (_) => _showChrome(),
                        child: const SizedBox.expand(),
                      ),
                    ),

                    // Main Reading Canvas
                    Positioned.fill(
                      child: NotificationListener<ScrollNotification>(
                        onNotification: (notification) {
                          if (notification is ScrollStartNotification &&
                              notification.dragDetails != null) {
                            if (isMobile) {
                              _hideChrome();
                            }
                            if (isTtsPlaying) {
                              _ttsBarCollapseTrigger.value++;
                            }
                          }
                          return false;
                        },
                        child: KeyedSubtree(
                          key: ValueKey(
                            '${widget.document.id}_${isReflowable ? (settings.isPaginated ? "paginated" : "continuous") : "fixed"}',
                          ),
                          child: ReaderCanvas(
                          key: _canvasKey,
                          documentId: widget.document.id,
                          filePath: widget.document.filePath,
                          pageCount: _effectivePageCount,
                          settings: settings,
                          initialPageIndex: _currentChapterIndex,
                          initialChapterIndex: isReflowable && !settings.isPaginated
                              ? _continuousInitialNodesChapter
                              : _currentChapterIndex,
                          initialScrollOffset: _currentScrollOffset,
                          scrollController: _scrollController,
                          itemScrollController: _itemScrollController,
                          itemPositionsListener: _itemPositionsListener,
                          pageController: _pageController,
                          onPageChanged: _onPageOrScrollChanged,
                          onToggleChrome: _toggleChrome,
                          onPlayFromHere: (sentence, {startAnchor}) {
                            _startTts(
                              fromSentence: sentence,
                              fromAnchor: startAnchor,
                            );
                          },
                          onToggleTts: _toggleTtsPlayback,
                          isTtsBarVisible: _isTtsBarVisible,
                          epubChunks: epubChunks,
                          epubNodes: settings.isPaginated ? null : epubNodes,
                          isEpub: isReflowable,
                          isReflowable: isReflowable,
                          chapterIndex: _currentChapterIndex,
                          pageIndexInChapter: _currentPageIndexInChapter,
                          onNextChapter: _navigateToNextChapter,
                          onPreviousChapter: _navigateToPreviousChapter,
                          onEpubPageChanged: _onEpubPageChanged,
                          onEpubContinuousProgressChanged:
                              _onEpubContinuousProgressChanged,
                          onChapterChanged: (newChapterIndex) {
                            if (_currentChapterIndex != newChapterIndex) {
                              final isPaginated = ref
                                  .read(readerSettingsProvider)
                                  .isPaginated;
                              if (isPaginated) {
                                setState(() {
                                  _currentChapterIndex = newChapterIndex;
                                  _currentPageIndex = newChapterIndex;
                                  _currentPageIndexInChapter = 0;
                                });
                              } else {
                                _currentChapterIndex = newChapterIndex;
                                _currentPageIndex = newChapterIndex;
                                _currentPageIndexInChapter = 0;
                              }
                              _activeChapterIndexNotifier.value =
                                  newChapterIndex;
                              _resolveChapterTitle(newChapterIndex);
                              _debounceSaveProgress(newChapterIndex, 0.0);
                            }
                          },
                          isUserDesyncedFromTts: _isUserDesyncedFromTts,
                          onUserNavigated: () {
                            if (!_isUserDesyncedFromTts) {
                              setState(() {
                                _isUserDesyncedFromTts = true;
                              });
                            }
                          },
                          onSpeakingPageDiscovered: (ch, page) {
                            _speakingChapterIndex = ch;
                            _speakingPageIndexInChapter = page;
                          },
                        ),
                      ),
                    ),
                    ),

                    // Auto-hiding Top Navigation Bar (unmounts BackdropFilter after fade-out)
                    if (_isChromeMounted)
                      Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        child: IgnorePointer(
                          ignoring: !_isChromeVisible,
                          child: AnimatedSlide(
                            duration: const Duration(milliseconds: 200),
                            curve: Curves.easeInOut,
                            offset: _isChromeVisible
                                ? Offset.zero
                                : const Offset(0, -1),
                            child: AnimatedOpacity(
                              duration: const Duration(milliseconds: 200),
                              opacity: _isChromeVisible ? 1.0 : 0.0,
                              onEnd: () {
                                if (!_isChromeVisible &&
                                    _isChromeMounted &&
                                    mounted) {
                                  setState(() => _isChromeMounted = false);
                                }
                              },
                              child: RepaintBoundary(
                                child: isMobile
                                    ? _buildMobileTopBar(theme)
                                    : _buildTopAppBar(theme, isTtsPlaying),
                              ),
                            ),
                          ),
                        ),
                      ),

                    // Auto-hiding Mobile Bottom Bar (< 600px, unmounts BackdropFilter after fade-out)
                    if (isMobile && _isChromeMounted)
                      Positioned(
                        bottom: 0,
                        left: 0,
                        right: 0,
                        child: IgnorePointer(
                          ignoring: !_isChromeVisible,
                          child: AnimatedSlide(
                            duration: const Duration(milliseconds: 200),
                            curve: Curves.easeInOut,
                            offset: _isChromeVisible
                                ? Offset.zero
                                : const Offset(0, 1),
                            child: AnimatedOpacity(
                              duration: const Duration(milliseconds: 200),
                              opacity: _isChromeVisible ? 1.0 : 0.0,
                              child: RepaintBoundary(
                                child: _buildMobileBottomBar(
                                  theme,
                                  isTtsPlaying,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),

                    // Jump to speaking sentence chip
                    if (_isUserDesyncedFromTts && isTtsPlaying)
                      AnimatedPositioned(
                        duration: const Duration(milliseconds: 200),
                        curve: Curves.easeInOut,
                        bottom: jumpChipBottom,
                        left: 0,
                        right: 0,
                        child: Center(
                          child: ActionChip(
                            avatar: PhosphorIcon(
                              PhosphorIconsLight.arrowBendUpLeft,
                              size: 16,
                              color: theme.accent,
                            ),
                            label: const Text('Jump to speaking sentence'),
                            onPressed: () {
                              setState(() {
                                _isUserDesyncedFromTts = false;
                              });
                              if (_speakingChapterIndex != null &&
                                  _speakingChapterIndex !=
                                      _currentChapterIndex) {
                                setState(() {
                                  _currentChapterIndex = _speakingChapterIndex!;
                                  _currentPageIndex = _speakingChapterIndex!;
                                  _currentPageIndexInChapter =
                                      _speakingPageIndexInChapter ?? 0;
                                });
                                _resolveChapterTitle(_currentChapterIndex);
                                _debounceSaveProgress(
                                  _currentChapterIndex,
                                  0.0,
                                );
                              } else if (_speakingPageIndexInChapter != null &&
                                  _speakingPageIndexInChapter !=
                                      _currentPageIndexInChapter) {
                                setState(() {
                                  _currentPageIndexInChapter =
                                      _speakingPageIndexInChapter!;
                                });
                                if (_isReflowable) {
                                  _canvasKey.currentState
                                      ?.animateToPageInChapter(
                                        _speakingPageIndexInChapter!,
                                      );
                                } else if (_pageController.hasClients &&
                                    _pageController.positions.length == 1) {
                                  _pageController.animateToPage(
                                    _speakingPageIndexInChapter!,
                                    duration: const Duration(milliseconds: 250),
                                    curve: Curves.easeInOut,
                                  );
                                }
                              }
                            },
                          ),
                        ),
                      ),

                    // Floating Media Control Bar for TTS
                    if (_isTtsBarVisible || isTtsPlaying)
                      AnimatedPositioned(
                        duration: const Duration(milliseconds: 200),
                        curve: Curves.easeInOut,
                        bottom: ttsBarBottom,
                        left: 0,
                        right: 0,
                        child: Center(
                          child: RepaintBoundary(
                            child: TtsControlBar(
                              onPlay: _startTts,
                              collapseTrigger: _ttsBarCollapseTrigger,
                              isReflowable: isReflowable,
                              documentId: widget.document.id,
                              suspendBlur: _isSettingsOpen,
                              onClose: () {
                                setState(() => _isTtsBarVisible = false);
                              },
                            ),
                          ),
                        ),
                      ),

                    // Floating Search HUD (Ctrl+F)
                    if (_isSearchHudVisible)
                      Positioned(
                        top:
                            (isMobile
                                ? MediaQuery.paddingOf(context).top
                                : 0) +
                            (_isChromeVisible ? 64 : 16),
                        left: isMobile ? Spacing.md : null,
                        right: isMobile ? Spacing.md : 24,
                        child: RepaintBoundary(
                          child: ReaderSearchHud(
                            onClose: () {
                              setState(() {
                                _isSearchHudVisible = false;
                              });
                              ref
                                  .read(searchControllerProvider.notifier)
                                  .clearSearch();
                              _canvasKey.currentState?.requestFocus();
                            },
                            onNavigateToMatch: (match) {
                              _navigateToAnchor(match.startAnchor);
                            },
                            onOpenAllResults: () {
                              setState(() {
                                _isSearchHudVisible = false;
                              });
                              _openNavigationDrawer(autoFocusSearch: true);
                            },
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTopAppBar(ReaderThemeData theme, bool isTtsPlaying) {
    final hasInstalledModels = ref.watch(hasInstalledTtsModelsProvider);

    return FrostedSurface(
      suspendBlur: _isSettingsOpen,
      blurSigma: FrostedSurface.defaultBlurSigma,
      tintOpacity: FrostedSurface.defaultBarTintOpacity,
      border: Border(
        bottom: BorderSide(
          color: theme.isDark
              ? Colors.white.withValues(alpha: 0.10)
              : Colors.black.withValues(alpha: 0.08),
        ),
      ),
      solidBorder: Border(bottom: BorderSide(color: theme.borderSubtle)),
      boxShadow: [
        BoxShadow(
          color: Colors.black.withValues(alpha: 0.04),
          blurRadius: 8,
          offset: const Offset(0, 2),
        ),
      ],
      padding: EdgeInsets.only(
        top: MediaQuery.paddingOf(context).top + Spacing.xs,
        bottom: Spacing.xs,
        left: Spacing.md,
        right: Spacing.md,
      ),
      child: Row(
        children: [
          // Back to Library Button
          Semantics(
            button: true,
            label: 'Back to library',
            excludeSemantics: true,
            child: IconButton(
              tooltip: 'Back to Library',
              icon: PhosphorIcon(
                PhosphorIconsLight.arrowLeft,
                size: 20,
                color: theme.textPrimary,
              ),
              onPressed: () => Navigator.of(context).pop(),
            ),
          ),

          // Unified Navigation Drawer Toggle (TOC + Bookmarks)
          Semantics(
            button: true,
            label: 'Table of contents',
            excludeSemantics: true,
            child: IconButton(
              tooltip: 'Table of Contents',
              icon: PhosphorIcon(
                PhosphorIconsLight.sidebarSimple,
                size: 20,
                color: theme.textPrimary,
              ),
              onPressed: _toggleNavigationDrawer,
            ),
          ),

          const SizedBox(width: Spacing.xs),

          // Document Title and Active Chapter
          Expanded(
            child: Semantics(
              header: true,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    widget.document.title,
                    style: AppTypography.headline.copyWith(
                      color: theme.textPrimary,
                      fontSize: 13,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                  ),
                  ValueListenableBuilder<String?>(
                    valueListenable: _chapterTitleNotifier,
                    builder: (context, chapterTitle, _) {
                      return ValueListenableBuilder<int>(
                        valueListenable: _activeChapterIndexNotifier,
                        builder: (context, activeChapterIdx, _) {
                          final baseTitle =
                              (chapterTitle != null && chapterTitle.isNotEmpty)
                              ? chapterTitle
                              : (_isReflowable
                                    ? 'Chapter ${activeChapterIdx + 1}'
                                    : 'Page ${activeChapterIdx + 1}');
                          if (!_isReflowable) {
                            return Text(
                              baseTitle,
                              style: AppTypography.micro.copyWith(
                                color: theme.textMuted,
                                fontSize: 11,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                            );
                          }
                          return ValueListenableBuilder<double?>(
                            valueListenable: _bookProgressNotifier,
                            builder: (context, fraction, _) {
                              final subtitle = fraction != null
                                  ? '$baseTitle · ${ReadingProgressCalculator.formatProgressPercent(fraction)}%'
                                  : baseTitle;
                              return Text(
                                subtitle,
                                key: const ValueKey(
                                  'reader_top_bar_progress_subtitle',
                                ),
                                style: AppTypography.micro.copyWith(
                                  color: theme.textMuted,
                                  fontSize: 11,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.center,
                              );
                            },
                          );
                        },
                      );
                    },
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(width: Spacing.xs),

          // Search in Book Button (Ctrl+F)
          if (_isTextSearchable)
            Semantics(
              button: true,
              label: 'Search in book',
              excludeSemantics: true,
              child: IconButton(
                tooltip: 'Find in book (Ctrl+F)',
                icon: PhosphorIcon(
                  PhosphorIconsLight.magnifyingGlass,
                  size: 20,
                  color: theme.textPrimary,
                ),
                onPressed: _openSearchHud,
              ),
            ),

          // Bookmark Toggle Button
          _buildBookmarkButton(theme),

          // Dedicated Read Aloud (TTS) Button
          Semantics(
            button: true,
            toggled: _isTtsBarVisible || isTtsPlaying,
            label: _isTtsBarVisible || isTtsPlaying
                ? 'Hide read aloud controls'
                : 'Read aloud',
            excludeSemantics: true,
            child: IconButton(
              tooltip: 'Read aloud',
              icon: PhosphorIcon(
                _isTtsBarVisible || isTtsPlaying
                    ? PhosphorIconsFill.speakerHigh
                    : PhosphorIconsLight.speakerHigh,
                size: 20,
                color: !hasInstalledModels
                    ? theme.textMuted.withValues(alpha: 0.35)
                    : (_isTtsBarVisible || isTtsPlaying
                          ? theme.accent
                          : theme.textPrimary),
              ),
              onPressed: _toggleTtsPlayback,
            ),
          ),

          // Unified Settings (Display, Audio, About)
          Semantics(
            button: true,
            label: 'Reading settings',
            excludeSemantics: true,
            child: IconButton(
              tooltip: 'Settings',
              icon: PhosphorIcon(
                PhosphorIconsLight.faders,
                size: 20,
                color: theme.textPrimary,
              ),
              onPressed: _openSettingsModal,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMobileTopBar(ReaderThemeData theme) {
    return FrostedSurface(
      suspendBlur: _isSettingsOpen,
      blurSigma: FrostedSurface.defaultBlurSigma,
      tintOpacity: FrostedSurface.defaultBarTintOpacity,
      border: Border(
        bottom: BorderSide(
          color: theme.isDark
              ? Colors.white.withValues(alpha: 0.10)
              : Colors.black.withValues(alpha: 0.08),
        ),
      ),
      solidBorder: Border(bottom: BorderSide(color: theme.borderSubtle)),
      boxShadow: [
        BoxShadow(
          color: Colors.black.withValues(alpha: 0.04),
          blurRadius: 8,
          offset: const Offset(0, 2),
        ),
      ],
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Spacing.sm,
            vertical: Spacing.xs,
          ),
          child: Row(
            children: [
              Semantics(
                button: true,
                label: 'Back to library',
                excludeSemantics: true,
                child: IconButton(
                  tooltip: 'Back to Library',
                  icon: PhosphorIcon(
                    PhosphorIconsLight.arrowLeft,
                    size: 20,
                    color: theme.textPrimary,
                  ),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ),
              const SizedBox(width: Spacing.xxs),
              Expanded(
                child: Semantics(
                  header: true,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        widget.document.title,
                        style: AppTypography.headline.copyWith(
                          color: theme.textPrimary,
                          fontSize: 14,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                      ),
                      ValueListenableBuilder<String?>(
                        valueListenable: _chapterTitleNotifier,
                        builder: (context, chapterTitle, _) {
                          return ValueListenableBuilder<int>(
                            valueListenable: _activeChapterIndexNotifier,
                            builder: (context, activeChapterIdx, _) {
                              final baseTitle =
                                  (chapterTitle != null &&
                                      chapterTitle.isNotEmpty)
                                  ? chapterTitle
                                  : (_isReflowable
                                        ? 'Chapter ${activeChapterIdx + 1}'
                                        : 'Page ${activeChapterIdx + 1}');
                              if (!_isReflowable) {
                                return Text(
                                  baseTitle,
                                  style: AppTypography.micro.copyWith(
                                    color: theme.textMuted,
                                    fontSize: 11,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  textAlign: TextAlign.center,
                                );
                              }
                              return ValueListenableBuilder<double?>(
                                valueListenable: _bookProgressNotifier,
                                builder: (context, fraction, _) {
                                  final subtitle = fraction != null
                                      ? '$baseTitle · ${ReadingProgressCalculator.formatProgressPercent(fraction)}%'
                                      : baseTitle;
                                  return Text(
                                    subtitle,
                                    style: AppTypography.micro.copyWith(
                                      color: theme.textMuted,
                                      fontSize: 11,
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    textAlign: TextAlign.center,
                                  );
                                },
                              );
                            },
                          );
                        },
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: Spacing.xxs),
              _buildBookmarkButton(theme),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMobileBottomBar(ReaderThemeData theme, bool isTtsPlaying) {
    final hasInstalledModels = ref.watch(hasInstalledTtsModelsProvider);

    return FrostedSurface(
      suspendBlur: _isSettingsOpen,
      blurSigma: FrostedSurface.defaultBlurSigma,
      tintOpacity: FrostedSurface.defaultBarTintOpacity,
      border: Border(
        top: BorderSide(
          color: theme.isDark
              ? Colors.white.withValues(alpha: 0.10)
              : Colors.black.withValues(alpha: 0.08),
        ),
      ),
      solidBorder: Border(top: BorderSide(color: theme.borderSubtle)),
      boxShadow: [
        BoxShadow(
          color: Colors.black.withValues(alpha: 0.04),
          blurRadius: 8,
          offset: const Offset(0, -2),
        ),
      ],
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Spacing.sm,
            vertical: Spacing.xxs,
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              Semantics(
                button: true,
                label: 'Table of contents',
                excludeSemantics: true,
                child: IconButton(
                  tooltip: 'Table of Contents',
                  icon: PhosphorIcon(
                    PhosphorIconsLight.sidebarSimple,
                    size: 22,
                    color: theme.textPrimary,
                  ),
                  onPressed: _toggleNavigationDrawer,
                ),
              ),
              Semantics(
                button: true,
                enabled: _isTextSearchable,
                label: 'Search in book',
                excludeSemantics: true,
                child: IconButton(
                  tooltip: 'Find in book (Ctrl+F)',
                  icon: PhosphorIcon(
                    PhosphorIconsLight.magnifyingGlass,
                    size: 22,
                    color: _isTextSearchable
                        ? theme.textPrimary
                        : theme.textMuted.withValues(alpha: 0.35),
                  ),
                  onPressed: _isTextSearchable ? _openSearchDrawer : null,
                ),
              ),
              Semantics(
                button: true,
                toggled: _isTtsBarVisible || isTtsPlaying,
                label: _isTtsBarVisible || isTtsPlaying
                    ? 'Hide read aloud controls'
                    : 'Read aloud',
                excludeSemantics: true,
                child: IconButton(
                  tooltip: 'Read aloud',
                  icon: PhosphorIcon(
                    _isTtsBarVisible || isTtsPlaying
                        ? PhosphorIconsFill.speakerHigh
                        : PhosphorIconsLight.speakerHigh,
                    size: 22,
                    color: !hasInstalledModels
                        ? theme.textMuted.withValues(alpha: 0.35)
                        : (_isTtsBarVisible || isTtsPlaying
                              ? theme.accent
                              : theme.textPrimary),
                  ),
                  onPressed: _toggleTtsPlayback,
                ),
              ),
              Semantics(
                button: true,
                label: 'Reading settings',
                excludeSemantics: true,
                child: IconButton(
                  tooltip: 'Settings',
                  icon: PhosphorIcon(
                    PhosphorIconsLight.faders,
                    size: 22,
                    color: theme.textPrimary,
                  ),
                  onPressed: _openSettingsModal,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBookmarkButton(ReaderThemeData theme) {
    return ValueListenableBuilder<int>(
      valueListenable: _activeChapterIndexNotifier,
      builder: (context, activeChapterIdx, _) {
        final bookmarksAsync = ref.watch(
          bookmarksStreamProvider(widget.document.id),
        );
        final isPaginated = ref.watch(
          readerSettingsProvider.select((s) => s.isPaginated),
        );
        final activeAnchor = ref.watch(activeReadingAnchorProvider);
        final activeBookmark = findBookmarkForActivePage(
          bookmarks: bookmarksAsync.value ?? const [],
          chapterIndex: activeChapterIdx,
          activePageChunk:
              (_currentChapterPages.isNotEmpty &&
                  _currentPageIndexInChapter >= 0 &&
                  _currentPageIndexInChapter < _currentChapterPages.length)
              ? _currentChapterPages[_currentPageIndexInChapter]
              : null,
          activeAnchor: activeAnchor,
          isPaginated: isPaginated,
          isEpub: _isReflowable,
        );
        final isBookmarked = activeBookmark != null;

        return Semantics(
          button: true,
          toggled: isBookmarked,
          label: isBookmarked ? 'Remove bookmark' : 'Bookmark',
          excludeSemantics: true,
          child: IconButton(
            tooltip: isBookmarked
                ? 'Remove Bookmark (Ctrl+D)'
                : 'Add Bookmark (Ctrl+D)',
            icon: PhosphorIcon(
              isBookmarked
                  ? PhosphorIconsFill.bookmarkSimple
                  : PhosphorIconsLight.bookmarkSimple,
              size: 20,
              color: isBookmarked ? theme.accent : theme.textPrimary,
            ),
            onPressed: () => _toggleBookmark(existingBookmark: activeBookmark),
          ),
        );
      },
    );
  }
}
