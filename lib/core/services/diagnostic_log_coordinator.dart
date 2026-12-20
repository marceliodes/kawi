import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:file_picker_linux/file_picker_linux.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../utils/log_sanitizer.dart';
import '../utils/logger.dart';
import '../utils/rolling_file_logger.dart';
import 'platform_window_service.dart';

typedef SaveDiagnosticLogFileFn = Future<Uri?> Function({
  required String fileName,
  required Uint8List bytes,
  String? dialogTitle,
});

typedef CopyDiagnosticTextFn = Future<void> Function(String text);

/// Provides the active [RollingFileLogger] instance (overridable in tests).
final rollingFileLoggerProvider = Provider<RollingFileLogger?>((ref) {
  final existing = AppLogger.fileLogger;
  if (existing != null) return existing;
  if (kIsWeb || Platform.environment.containsKey('FLUTTER_TEST')) {
    return null;
  }
  return AppLogger.initializeFileLogging();
});

/// Overridable save-file transport reusing Kawi's unified `FilePicker.saveFile`
/// flow across Linux, Windows, and Android.
final saveDiagnosticLogFileProvider = Provider<SaveDiagnosticLogFileFn>((ref) {
  return ({
    required String fileName,
    required Uint8List bytes,
    String? dialogTitle,
  }) async {
    String? parentWindow;
    if (!kIsWeb && Platform.isLinux) {
      parentWindow = await PlatformWindowService.getWindowHandle();
    }
    return FilePicker.saveFile(
      fileName: fileName,
      bytes: bytes,
      mimeType: 'text/plain',
      dialogTitle: dialogTitle ?? 'Export Kawi Error Logs',
      type: FileType.custom,
      allowedExtensions: const ['txt'],
      linuxOptions: FilePickerLinuxOptions(
        parentWindow: parentWindow,
        lockParentWindow: true,
      ),
    );
  };
});

/// Overridable clipboard writer defaulting to Flutter's system [Clipboard].
final copyDiagnosticTextProvider = Provider<CopyDiagnosticTextFn>((ref) {
  return (text) => Clipboard.setData(ClipboardData(text: text));
});

/// Overridable UTC clock provider for deterministic export filenames in tests.
final diagnosticLogNowProvider = Provider<DateTime Function()>((ref) {
  return () => DateTime.now().toUtc();
});

final diagnosticLogCoordinatorProvider = Provider<DiagnosticLogCoordinator>((
  ref,
) {
  return DiagnosticLogCoordinator(ref);
});

sealed class DiagnosticLogExportResult {
  const DiagnosticLogExportResult();
}

class DiagnosticLogExportSuccess extends DiagnosticLogExportResult {
  const DiagnosticLogExportSuccess({
    required this.uri,
    required this.fileName,
  });

  final Uri uri;
  final String fileName;
}

class DiagnosticLogExportCancelled extends DiagnosticLogExportResult {
  const DiagnosticLogExportCancelled();
}

/// Coordinates log size lookup, GitHub-Issue Markdown copying, full log export,
/// and clearing of local rolling error logs for [AboutTab].
class DiagnosticLogCoordinator {
  DiagnosticLogCoordinator(this._ref);

  final Ref _ref;

  /// Formats a total log byte count for display (e.g. `Empty`, `< 1 KB`, `18 KB`).
  static String formatLogSize(int bytes) {
    if (bytes <= 0) return 'Empty';
    if (bytes < 1024) return '< 1 KB';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).round()} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  /// Computes a Markdown code fence with length `max(3, longestRun + 1)` so
  /// embedded backtick runs inside log lines can never break the code block.
  static String computeFence(String content) {
    var longestRun = 0;
    for (final match in RegExp(r'`+').allMatches(content)) {
      final len = match.end - match.start;
      if (len > longestRun) longestRun = len;
    }
    return '`' * math.max(3, longestRun + 1);
  }

  /// Builds a GitHub-Issue-ready Markdown snippet containing [debugInfo] and a
  /// collapsible `<details>` section for [recentLines].
  static String buildIssueMarkdownSnippet({
    required String debugInfo,
    required List<String> recentLines,
  }) {
    final scrubbedInfo = LogSanitizer.scrubHomePaths(debugInfo.trimRight());
    final infoFence = computeFence(scrubbedInfo);
    final count = recentLines.length;
    final lineLabel = count == 1 ? '1 line' : '$count lines';

    final buffer = StringBuffer()
      ..writeln('### Debug Info')
      ..writeln('${infoFence}text')
      ..writeln(scrubbedInfo)
      ..writeln(infoFence)
      ..writeln()
      ..writeln('<details>')
      ..writeln('<summary>Recent Logs ($lineLabel)</summary>')
      ..writeln();

    if (recentLines.isEmpty) {
      buffer.writeln('_No recent logs recorded._');
    } else {
      final logsBody = recentLines.join('\n');
      final logsFence = computeFence(logsBody);
      buffer
        ..writeln('${logsFence}text')
        ..writeln(logsBody)
        ..writeln(logsFence);
    }

    buffer
      ..writeln()
      ..write('</details>');

    return buffer.toString();
  }

  /// Builds the export filename `kawi-logs-YYYYMMDD.txt` from [nowUtc].
  static String buildExportFileName(DateTime nowUtc) {
    final utc = nowUtc.toUtc();
    final y = utc.year.toString().padLeft(4, '0');
    final m = utc.month.toString().padLeft(2, '0');
    final d = utc.day.toString().padLeft(2, '0');
    return 'kawi-logs-$y$m$d.txt';
  }

  Future<int> getTotalLogSizeBytes() async {
    final logger = _ref.read(rollingFileLoggerProvider);
    if (logger == null) return 0;
    return logger.getTotalLogSizeBytes();
  }

  Future<String> copyDebugInfoAndLogs({
    required String debugInfo,
    int maxLines = 100,
  }) async {
    final logger = _ref.read(rollingFileLoggerProvider);
    final recentLines = logger == null
        ? const <String>[]
        : await logger.readRecentLines(maxLines: maxLines);
    final markdown = buildIssueMarkdownSnippet(
      debugInfo: debugInfo,
      recentLines: recentLines,
    );
    final copyFn = _ref.read(copyDiagnosticTextProvider);
    await copyFn(markdown);
    return markdown;
  }

  Future<DiagnosticLogExportResult> exportLogFile({
    required String debugInfo,
  }) async {
    final logger = _ref.read(rollingFileLoggerProvider);
    final nowUtc = _ref.read(diagnosticLogNowProvider)();
    final fileName = buildExportFileName(nowUtc);

    final content = logger != null
        ? await logger.buildCombinedExportContent(debugInfo: debugInfo)
        : '=== Kawi Debug Info ===\n'
              '${LogSanitizer.scrubHomePaths(debugInfo.trimRight())}\n'
              'Exported: ${nowUtc.toUtc().toIso8601String()}\n\n'
              '=== Current Log (${RollingFileLogger.activeLogFileName}) ===\n'
              '(empty)\n';

    final bytes = Uint8List.fromList(utf8.encode(content));
    final saveFn = _ref.read(saveDiagnosticLogFileProvider);
    final savedUri = await saveFn(
      fileName: fileName,
      bytes: bytes,
      dialogTitle: 'Export Kawi Error Logs',
    );

    if (savedUri == null) {
      return const DiagnosticLogExportCancelled();
    }

    final savedName = savedUri.pathSegments.isNotEmpty
        ? savedUri.pathSegments.last
        : fileName;
    return DiagnosticLogExportSuccess(
      uri: savedUri,
      fileName: savedName.isNotEmpty ? savedName : fileName,
    );
  }

  Future<void> clearLogs() async {
    final logger = _ref.read(rollingFileLoggerProvider);
    if (logger == null) return;
    await logger.clearLogs();
  }
}
