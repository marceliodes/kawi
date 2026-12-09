import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

import '../../../core/ffi/mupdf_bindings.dart';
import '../models/document_models.dart';
import '../models/search_models.dart';
import '../providers/document_content_provider.dart';
import 'document_extractor.dart';
import 'epub_parser.dart';
import 'fb2_document_service.dart';
import 'fixed_layout_text_normalizer.dart';
import 'markdown_document_service.dart';
import 'mupdf_document_service.dart';
import 'plain_text_document_service.dart';

/// Represents an active in-book search operation backed by a background worker isolate.
class BookSearchSession {
  BookSearchSession({
    required this.isolate,
    required this.receivePort,
  });

  final Isolate isolate;
  final ReceivePort receivePort;
  bool _isCancelled = false;

  bool get isCancelled => _isCancelled;

  /// Immediately terminates the background isolate and closes communication ports.
  void cancel() {
    if (_isCancelled) return;
    _isCancelled = true;
    receivePort.close();
    isolate.kill(priority: Isolate.immediate);
  }
}

/// Pure-Dart search coordinator that runs full-text EPUB scanning in a background isolate.
class BookSearchEngine {
  const BookSearchEngine._();

  /// Starts a full-text search across all chapters/pages of a supported document
  /// in a background isolate.
  ///
  /// Matches are mapped to canonical [ReadingAnchor] coordinates and streamed per
  /// chapter/page via [onBatch] as each unit completes scanning.
  static Future<BookSearchSession> startSearch({
    required String filePath,
    required SearchQuery query,
    required void Function(SearchResultGroup group) onBatch,
    required void Function(int scanned, int total) onProgress,
    required void Function(int totalMatches, int durationMs) onComplete,
    required void Function(Object error) onError,
    void Function(bool hasExtractableText)? onHasExtractableText,
  }) async {
    final receivePort = ReceivePort();

    final isolate = await Isolate.spawn(
      _searchWorkerEntryPoint,
      _SearchWorkerPayload(
        filePath: filePath,
        query: query.query,
        caseSensitive: query.caseSensitive,
        wholeWord: query.wholeWord,
        sendPort: receivePort.sendPort,
      ),
    );

    final session = BookSearchSession(
      isolate: isolate,
      receivePort: receivePort,
    );

    receivePort.listen(
      (message) {
        if (session.isCancelled) return;

        if (message is _BatchMessage) {
          onBatch(SearchResultGroup(
            chapterIndex: message.chapterIndex,
            chapterTitle: message.chapterTitle,
            matches: message.matches,
          ));
        } else if (message is _ProgressMessage) {
          onProgress(message.scannedChapters, message.totalChapters);
        } else if (message is _CompleteMessage) {
          onHasExtractableText?.call(message.hasExtractableText);
          onComplete(message.totalMatches, message.durationMs);
          session.cancel();
        } else if (message is _ErrorMessage) {
          onError(message.error);
          session.cancel();
        }
      },
      onError: (err) {
        if (!session.isCancelled) {
          onError(err);
          session.cancel();
        }
      },
    );

    return session;
  }

  /// Worker isolate entry point.
  static Future<void> _searchWorkerEntryPoint(_SearchWorkerPayload payload) async {
    final sw = Stopwatch()..start();
    final sendPort = payload.sendPort;

    try {
      final file = File(payload.filePath);
      if (!file.existsSync()) {
        sendPort.send(_ErrorMessage('File not found: ${payload.filePath}'));
        return;
      }

      final format = DocumentFormat.normalize(payload.filePath);
      if (!DocumentFormat.isTextSearchable(format)) {
        sendPort.send(
          _ErrorMessage(
            'Text search is not supported for ${DocumentFormat.badgeLabel(format)} files.',
          ),
        );
        return;
      }

      // Build regex pattern
      final escaped = RegExp.escape(payload.query);
      final patternStr = payload.wholeWord ? r'\b' + escaped + r'\b' : escaped;
      final regex = RegExp(patternStr, caseSensitive: payload.caseSensitive);

      if (DocumentFormat.isMuPdfBacked(format)) {
        final result = _scanMuPdfDocument(
          filePath: payload.filePath,
          regex: regex,
          sendPort: sendPort,
        );
        sw.stop();
        sendPort.send(
          _CompleteMessage(
            totalMatches: result.totalMatches,
            durationMs: sw.elapsedMilliseconds,
            hasExtractableText: result.hasExtractableText,
          ),
        );
        return;
      }

      final bytes = file.readAsBytesSync();
      final List<TocEntry> toc;
      final int totalChapters;
      final Future<List<DocumentNode>> Function(int chIdx) loadChapterNodes;

      if (format == 'fb2' || format == 'md' || format == 'txt') {
        final parsed = switch (format) {
          'fb2' => Fb2Parser.parseBytes(bytes, filePath: payload.filePath),
          'md' => MarkdownParser.parseBytes(bytes, filePath: payload.filePath),
          _ => PlainTextParser.parseBytes(bytes, filePath: payload.filePath),
        };
        toc = parsed.toc;
        totalChapters = parsed.chapters.length;
        loadChapterNodes = (chIdx) async => parsed.chapters[chIdx];
      } else {
        final bookRef = await EpubParser.openBook(bytes);
        toc = await EpubParser.extractTableOfContentsFromRef(bookRef);

        // Resolve canonical OPF spine chapter list
        final spineEntries = await EpubParser.resolveSpineEntries(bookRef);
        totalChapters = spineEntries.length;
        loadChapterNodes = (chIdx) async {
          String? html;
          try {
            html = await spineEntries[chIdx].fileRef.readContentAsText();
          } catch (_) {}
          if (html == null || html.trim().isEmpty) return const [];
          // Parse HTML text nodes only (passing null for images avoids decompressing image bytes)
          return EpubParser.parseChapterHtml(html, null);
        };
      }

      var globalMatchIndex = 0;

      for (var chIdx = 0; chIdx < totalChapters; chIdx++) {
        final chapterTitle = _resolveChapterTitle(toc, chIdx);
        final nodes = await loadChapterNodes(chIdx);

        if (nodes.isNotEmpty) {
          final chapterMatches = <SearchMatch>[];

          // Iterate the full node list by index to guarantee exact parity with ReadingAnchor coordinates
          for (var i = 0; i < nodes.length; i++) {
            final node = nodes[i];
            if (node is! ParagraphNode && node is! HeadingNode) {
              continue;
            }

            final plainText = node is ParagraphNode
                ? node.plainText
                : (node as HeadingNode).plainText;
            if (plainText.isEmpty) continue;

            globalMatchIndex = _collectParagraphMatches(
              plainText: plainText,
              unitIndex: chIdx,
              unitTitle: chapterTitle,
              paragraphIndex: i,
              regex: regex,
              globalMatchIndex: globalMatchIndex,
              outMatches: chapterMatches,
            );
          }

          if (chapterMatches.isNotEmpty) {
            sendPort.send(_BatchMessage(
              chapterIndex: chIdx,
              chapterTitle: chapterTitle,
              matches: chapterMatches,
            ));
          }
        }

        sendPort.send(_ProgressMessage(
          scannedChapters: chIdx + 1,
          totalChapters: totalChapters,
        ));
      }

      sw.stop();
      sendPort.send(_CompleteMessage(
        totalMatches: globalMatchIndex,
        durationMs: sw.elapsedMilliseconds,
      ));
    } catch (e) {
      sendPort.send(_ErrorMessage(e.toString()));
    }
  }

  static ({int totalMatches, bool hasExtractableText}) _scanMuPdfDocument({
    required String filePath,
    required RegExp regex,
    required SendPort sendPort,
  }) {
    final bindings = MuPdfBindings.instance;
    final ctx = bindings.createContext();
    var globalMatchIndex = 0;
    var hasExtractableText = false;

    try {
      final pathUtf8 = filePath.toNativeUtf8();
      Pointer<FzDocument> doc = nullptr;
      try {
        doc = bindings.fzOpenDocument(ctx, pathUtf8);
        if (doc == nullptr) {
          throw StateError('Unable to open document for search: $filePath');
        }

        final pageCount = bindings.fzCountPages(ctx, doc);
        final toc = MuPdfDocumentService.extractOutlineFromDoc(bindings, ctx, doc);

        for (var pageIdx = 0; pageIdx < pageCount; pageIdx++) {
          final pageTitle = _resolveChapterTitle(toc, pageIdx);
          final page = bindings.fzLoadPage(ctx, doc, pageIdx);
          if (page != nullptr) {
            try {
              final stextPage = bindings.fzNewStextPageFromPage(ctx, page, nullptr);
              if (stextPage != nullptr) {
                try {
                  final buffer = bindings.fzNewBufferFromStextPage(ctx, stextPage);
                  if (buffer != nullptr) {
                    try {
                      final strPtr = bindings.fzStringFromBuffer(ctx, buffer);
                      final rawText = strPtr != nullptr ? strPtr.toDartString() : '';
                      if (rawText.trim().isNotEmpty) {
                        hasExtractableText = true;
                        final paragraphs =
                            FixedLayoutTextNormalizer.extractParagraphs(rawText);
                        final pageMatches = <SearchMatch>[];
                        for (var pIdx = 0; pIdx < paragraphs.length; pIdx++) {
                          globalMatchIndex = _collectParagraphMatches(
                            plainText: paragraphs[pIdx],
                            unitIndex: pageIdx,
                            unitTitle: pageTitle,
                            paragraphIndex: pIdx,
                            regex: regex,
                            globalMatchIndex: globalMatchIndex,
                            outMatches: pageMatches,
                          );
                        }
                        if (pageMatches.isNotEmpty) {
                          sendPort.send(
                            _BatchMessage(
                              chapterIndex: pageIdx,
                              chapterTitle: pageTitle,
                              matches: pageMatches,
                            ),
                          );
                        }
                      }
                    } finally {
                      bindings.fzDropBuffer(ctx, buffer);
                    }
                  }
                } finally {
                  bindings.fzDropStextPage(ctx, stextPage);
                }
              }
            } finally {
              bindings.fzDropPage(ctx, page);
            }
          }

          sendPort.send(
            _ProgressMessage(
              scannedChapters: pageIdx + 1,
              totalChapters: pageCount,
            ),
          );
        }
      } finally {
        if (doc != nullptr) {
          bindings.fzDropDocument(ctx, doc);
        }
        calloc.free(pathUtf8);
      }
    } finally {
      bindings.dropContext(ctx);
    }

    return (
      totalMatches: globalMatchIndex,
      hasExtractableText: hasExtractableText,
    );
  }

  static int _collectParagraphMatches({
    required String plainText,
    required int unitIndex,
    required String? unitTitle,
    required int paragraphIndex,
    required RegExp regex,
    required int globalMatchIndex,
    required List<SearchMatch> outMatches,
  }) {
    var nextGlobalIndex = globalMatchIndex;
    for (final m in regex.allMatches(plainText)) {
      final startOffset = m.start;
      final endOffset = m.end;
      final matchedText = plainText.substring(startOffset, endOffset);

      final snippetData = extractSnippet(
        text: plainText,
        matchStart: startOffset,
        matchEnd: endOffset,
      );

      outMatches.add(
        SearchMatch(
          id: 'c${unitIndex}_p${paragraphIndex}_o$startOffset',
          chapterIndex: unitIndex,
          chapterTitle: unitTitle,
          paragraphIndex: paragraphIndex,
          startAnchor: ReadingAnchor(
            chapterIndex: unitIndex,
            paragraphIndex: paragraphIndex,
            charOffset: startOffset,
          ),
          endAnchor: ReadingAnchor(
            chapterIndex: unitIndex,
            paragraphIndex: paragraphIndex,
            charOffset: endOffset,
          ),
          matchedText: matchedText,
          snippet: snippetData.snippet,
          snippetMatchStart: snippetData.matchStartInSnippet,
          snippetMatchEnd: snippetData.matchEndInSnippet,
          matchIndexInBook: nextGlobalIndex++,
        ),
      );
    }
    return nextGlobalIndex;
  }

  static String? _resolveChapterTitle(List<TocEntry> toc, int chapterIndex) {
    String? search(List<TocEntry> entries) {
      for (final entry in entries) {
        if (entry.pageIndex == chapterIndex && entry.title.trim().isNotEmpty) {
          return entry.title.trim();
        }
        if (entry.children.isNotEmpty) {
          final nested = search(entry.children);
          if (nested != null) return nested;
        }
      }
      return null;
    }

    return search(toc);
  }

  /// Extracts contextual text around [matchStart..matchEnd] within [text],
  /// adhering to word boundaries so words are not severed abruptly.
  static ({String snippet, int matchStartInSnippet, int matchEndInSnippet}) extractSnippet({
    required String text,
    required int matchStart,
    required int matchEnd,
    int contextRadius = 40,
  }) {
    if (text.isEmpty ||
        matchStart < 0 ||
        matchEnd > text.length ||
        matchStart >= matchEnd) {
      return (snippet: '', matchStartInSnippet: 0, matchEndInSnippet: 0);
    }

    // 1. Determine snippet start boundary (snap to nearest whitespace if not at start)
    var start = matchStart - contextRadius;
    bool hasLeadingEllipsis = false;
    if (start <= 0) {
      start = 0;
    } else {
      hasLeadingEllipsis = true;
      // Search forward up to 15 chars for whitespace to avoid cutting a word in half
      final searchWindowEnd = (start + 15).clamp(start, matchStart);
      final spaceIdx = text.indexOf(' ', start);
      if (spaceIdx != -1 && spaceIdx <= searchWindowEnd) {
        start = spaceIdx + 1;
      }
    }

    // 2. Determine snippet end boundary (snap to nearest whitespace if not at end)
    var end = matchEnd + contextRadius;
    bool hasTrailingEllipsis = false;
    if (end >= text.length) {
      end = text.length;
    } else {
      hasTrailingEllipsis = true;
      // Search backward up to 15 chars for whitespace
      final searchWindowStart = (end - 15).clamp(matchEnd, end);
      final spaceIdx = text.lastIndexOf(' ', end);
      if (spaceIdx != -1 && spaceIdx >= searchWindowStart) {
        end = spaceIdx;
      }
    }

    final prefix = hasLeadingEllipsis ? '…' : '';
    final suffix = hasTrailingEllipsis ? '…' : '';
    final coreText = text.substring(start, end);
    final snippet = '$prefix$coreText$suffix';

    final matchStartInSnippet = prefix.length + (matchStart - start);
    final matchEndInSnippet = matchStartInSnippet + (matchEnd - matchStart);

    return (
      snippet: snippet,
      matchStartInSnippet: matchStartInSnippet,
      matchEndInSnippet: matchEndInSnippet,
    );
  }
}

class _SearchWorkerPayload {
  const _SearchWorkerPayload({
    required this.filePath,
    required this.query,
    required this.caseSensitive,
    required this.wholeWord,
    required this.sendPort,
  });

  final String filePath;
  final String query;
  final bool caseSensitive;
  final bool wholeWord;
  final SendPort sendPort;
}

class _BatchMessage {
  const _BatchMessage({
    required this.chapterIndex,
    this.chapterTitle,
    required this.matches,
  });

  final int chapterIndex;
  final String? chapterTitle;
  final List<SearchMatch> matches;
}

class _ProgressMessage {
  const _ProgressMessage({
    required this.scannedChapters,
    required this.totalChapters,
  });

  final int scannedChapters;
  final int totalChapters;
}

class _CompleteMessage {
  const _CompleteMessage({
    required this.totalMatches,
    required this.durationMs,
    this.hasExtractableText = true,
  });

  final int totalMatches;
  final int durationMs;
  final bool hasExtractableText;
}

class _ErrorMessage {
  const _ErrorMessage(this.error);
  final String error;
}
