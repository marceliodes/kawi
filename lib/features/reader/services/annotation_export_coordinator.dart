import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:file_picker_linux/file_picker_linux.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/services/platform_window_service.dart';
import '../models/highlight.dart';
import '../providers/document_content_provider.dart';
import 'annotation_export_service.dart';
import 'document_extractor.dart';

typedef SaveMarkdownFileFn = Future<Uri?> Function({
  required String fileName,
  required Uint8List bytes,
  String? dialogTitle,
});

typedef CopyTextToClipboardFn = Future<void> Function(String text);

/// Overridable save-file transport using `FilePicker.saveFile` and Linux
/// modal parent-window handle resolution.
final saveMarkdownFileProvider = Provider<SaveMarkdownFileFn>((ref) {
  return ({
    required String fileName,
    required Uint8List bytes,
    String? dialogTitle,
  }) async {
    String? parentWindow;
    if (Platform.isLinux) {
      parentWindow = await PlatformWindowService.getWindowHandle();
    }
    return FilePicker.saveFile(
      fileName: fileName,
      bytes: bytes,
      mimeType: 'text/markdown',
      dialogTitle: dialogTitle ?? 'Export Notes as Markdown',
      type: FileType.custom,
      allowedExtensions: const ['md'],
      linuxOptions: FilePickerLinuxOptions(
        parentWindow: parentWindow,
        lockParentWindow: true,
      ),
    );
  };
});

/// Overridable clipboard writer defaulting to Flutter's system `Clipboard`.
final copyToClipboardProvider = Provider<CopyTextToClipboardFn>((ref) {
  return (text) => Clipboard.setData(ClipboardData(text: text));
});

/// Result of a Markdown file save attempt.
sealed class AnnotationSaveResult {
  const AnnotationSaveResult();
}

class AnnotationSaveSuccess extends AnnotationSaveResult {
  const AnnotationSaveSuccess({
    required this.uri,
    required this.fileName,
    required this.count,
  });

  final Uri uri;
  final String fileName;
  final int count;
}

class AnnotationSaveCancelled extends AnnotationSaveResult {
  const AnnotationSaveCancelled();
}

/// Coordinates metadata/TOC resolution, Markdown formatting, file saving,
/// and clipboard copying for reader annotations.
class AnnotationExportCoordinator {
  AnnotationExportCoordinator(this._ref);

  final Ref _ref;

  Future<AnnotationSaveResult> saveHighlightsAsMarkdown({
    required String documentId,
    required String filePath,
    required List<Highlight> highlights,
    String? documentTitle,
    String? documentAuthor,
  }) async {
    final payload = await _buildDocumentExportPayload(
      documentId: documentId,
      filePath: filePath,
      highlights: highlights,
      documentTitle: documentTitle,
      documentAuthor: documentAuthor,
    );

    final saveFn = _ref.read(saveMarkdownFileProvider);
    final bytes = Uint8List.fromList(utf8.encode(payload.markdown));
    final savedUri = await saveFn(
      fileName: payload.fileName,
      bytes: bytes,
      dialogTitle: 'Export Notes as Markdown',
    );

    if (savedUri == null) {
      return const AnnotationSaveCancelled();
    }

    final savedName = savedUri.pathSegments.isNotEmpty
        ? savedUri.pathSegments.last
        : payload.fileName;
    return AnnotationSaveSuccess(
      uri: savedUri,
      fileName: savedName.isNotEmpty ? savedName : payload.fileName,
      count: highlights.length,
    );
  }

  Future<int> copyHighlightsAsMarkdown({
    required String documentId,
    required String filePath,
    required List<Highlight> highlights,
    String? documentTitle,
    String? documentAuthor,
  }) async {
    final payload = await _buildDocumentExportPayload(
      documentId: documentId,
      filePath: filePath,
      highlights: highlights,
      documentTitle: documentTitle,
      documentAuthor: documentAuthor,
    );

    final copyFn = _ref.read(copyToClipboardProvider);
    await copyFn(payload.markdown);
    return highlights.length;
  }

  Future<void> copySingleHighlightAsMarkdown({
    required String filePath,
    required Highlight highlight,
    String? chapterTitle,
  }) async {
    final isFixedLayout = !filePath.toLowerCase().endsWith('.epub');
    var resolvedChapterTitle = chapterTitle;
    if (resolvedChapterTitle == null) {
      final titles = await _resolveChapterTitles(
        filePath: filePath,
        chapterIndices: {highlight.startAnchor.chapterIndex},
        isFixedLayout: isFixedLayout,
      );
      resolvedChapterTitle = titles[highlight.startAnchor.chapterIndex];
    }

    final markdown = AnnotationExportService.formatSingleHighlightMarkdown(
      highlight: highlight,
      chapterTitle: resolvedChapterTitle,
      isFixedLayout: isFixedLayout,
    );

    final copyFn = _ref.read(copyToClipboardProvider);
    await copyFn(markdown);
  }

  Future<({String markdown, String fileName})> _buildDocumentExportPayload({
    required String documentId,
    required String filePath,
    required List<Highlight> highlights,
    String? documentTitle,
    String? documentAuthor,
  }) async {
    final metadata = await _resolveMetadata(
      documentId: documentId,
      filePath: filePath,
      documentTitle: documentTitle,
      documentAuthor: documentAuthor,
    );

    final chapterIndices = highlights
        .map((h) => h.startAnchor.chapterIndex)
        .toSet();
    final chapterTitles = await _resolveChapterTitles(
      filePath: filePath,
      chapterIndices: chapterIndices,
      isFixedLayout: metadata.isFixedLayout,
    );

    final markdown = AnnotationExportService.formatDocumentMarkdown(
      metadata: metadata,
      highlights: highlights,
      chapterTitles: chapterTitles,
    );
    final fileName = AnnotationExportService.buildSuggestedFileName(
      metadata.title,
    );
    return (markdown: markdown, fileName: fileName);
  }

  Future<AnnotationExportMetadata> _resolveMetadata({
    required String documentId,
    required String filePath,
    String? documentTitle,
    String? documentAuthor,
  }) async {
    var title = documentTitle?.trim() ?? '';
    var author = documentAuthor?.trim();
    var isFixedLayout = !filePath.toLowerCase().endsWith('.epub');

    if (title.isEmpty || author == null) {
      try {
        final entry = await _ref.read(documentEntryProvider(documentId).future);
        if (entry != null) {
          if (title.isEmpty) title = entry.title.trim();
          author ??= entry.author?.trim();
          isFixedLayout =
              entry.format.toLowerCase() != 'epub' &&
              !entry.filePath.toLowerCase().endsWith('.epub');
        }
      } catch (_) {}
    }

    if (title.isEmpty) {
      final base = p.basenameWithoutExtension(filePath).trim();
      title = base.isNotEmpty ? base : 'Untitled';
    }

    return AnnotationExportMetadata(
      title: title,
      author: author,
      isFixedLayout: isFixedLayout,
    );
  }

  Future<Map<int, String>> _resolveChapterTitles({
    required String filePath,
    required Set<int> chapterIndices,
    required bool isFixedLayout,
  }) async {
    if (chapterIndices.isEmpty) return const {};

    List<TocEntry> toc;
    try {
      toc = await _ref.read(documentTocProvider(filePath).future);
    } catch (_) {
      return const {};
    }
    if (toc.isEmpty) return const {};

    final flat = <TocEntry>[];
    void flatten(List<TocEntry> list) {
      for (final e in list) {
        flat.add(e);
        if (e.children.isNotEmpty) flatten(e.children);
      }
    }

    flatten(toc);
    if (!isFixedLayout) {
      final result = <int, String>{};
      for (final idx in chapterIndices) {
        for (final entry in flat) {
          if (entry.pageIndex == idx && entry.title.trim().isNotEmpty) {
            result[idx] = entry.title.trim();
            break;
          }
        }
      }
      return result;
    }

    flat.sort((a, b) => a.pageIndex.compareTo(b.pageIndex));
    final result = <int, String>{};
    for (final idx in chapterIndices) {
      String? closest;
      for (final entry in flat) {
        if (entry.pageIndex <= idx && entry.title.trim().isNotEmpty) {
          closest = entry.title.trim();
        } else if (entry.pageIndex > idx) {
          break;
        }
      }
      if (closest != null) {
        result[idx] = closest;
      }
    }
    return result;
  }
}

final annotationExportCoordinatorProvider =
    Provider<AnnotationExportCoordinator>((ref) {
      return AnnotationExportCoordinator(ref);
    });
