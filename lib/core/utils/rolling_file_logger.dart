import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'app_data_directory.dart';
import 'log_sanitizer.dart';

/// Severity levels persisted by [RollingFileLogger].
enum LogLevel {
  warn('WARN'),
  error('ERROR'),
  fatal('FATAL');

  const LogLevel(this.label);
  final String label;
}

/// Startup metadata payload used to format the session banner.
typedef SessionBannerInfo = ({
  String versionWithBuild,
  String platformSummary,
});

/// Lightweight, zero-dependency rolling local error log sink using pure
/// `dart:io`.
///
/// Designed for single-writer main-isolate usage:
/// - 2-file rotation (`kawi.log` + `kawi.log.1`), capped at 512 KB per file.
/// - Synchronous consecutive duplicate suppression before queue enqueue.
/// - Serialized `Future<void>` write queue with bounded crash-loop backpressure.
/// - Silent I/O failure handling so logging can never crash the app.
class RollingFileLogger {
  RollingFileLogger({
    Future<Directory> Function()? logDirectoryProvider,
    DateTime Function()? nowProvider,
    this.maxFileBytes = defaultMaxFileBytes,
    this.maxPendingWrites = defaultMaxPendingWrites,
    this.maxStackFrames = LogSanitizer.defaultMaxStackFrames,
    this.environment,
  }) : _logDirectoryProvider = logDirectoryProvider ?? defaultLogDirectory,
       _nowProvider = nowProvider ?? _defaultUtcNow;

  static const int defaultMaxFileBytes = 512 * 1024; // 512 KB
  static const int defaultMaxPendingWrites = 200;
  static const String activeLogFileName = 'kawi.log';
  static const String rotatedLogFileName = 'kawi.log.1';

  final Future<Directory> Function() _logDirectoryProvider;
  final DateTime Function() _nowProvider;
  final int maxFileBytes;
  final int maxPendingWrites;
  final int maxStackFrames;
  final Map<String, String>? environment;

  // Serialized async write queue state.
  Future<void> _writeChain = Future<void>.value();
  int _pendingCount = 0;
  int _droppedCount = 0;

  // Synchronous deduplication state (main isolate only).
  String? _lastSignature;
  int _repeatCount = 0;
  String? _lastRepeatIso;

  // Cached disk state (accessed strictly inside `_writeChain` tasks).
  Directory? _resolvedLogDir;
  bool _hasStattedActiveFile = false;
  int _currentBytes = 0;

  static DateTime _defaultUtcNow() => DateTime.now().toUtc();

  /// Resolves Kawi's persistent logs directory under `<AppDataDirectory>/kawi/logs/`
  /// (avoiding `kawi/kawi/logs` when the Linux XDG fallback already ends in `kawi`).
  static Future<Directory> defaultLogDirectory() async {
    final baseDir = await getKawiDataDirectory();
    if (p.basename(baseDir.path).toLowerCase() == 'kawi') {
      return Directory(p.join(baseDir.path, 'logs'));
    }
    return Directory(p.join(baseDir.path, 'kawi', 'logs'));
  }

  /// Synchronously chains an async startup banner loader as the first task in
  /// `_writeChain` so early startup errors are guaranteed to queue after the
  /// session banner without blocking `runApp()`.
  void enqueueStartupBanner(Future<SessionBannerInfo> Function() loadInfo) {
    _resetDeduplicationState();
    _writeChain = _writeChain
        .then((_) async {
          try {
            final info = await loadInfo();
            final banner = _formatSessionBanner(
              versionWithBuild: info.versionWithBuild,
              platformSummary: info.platformSummary,
            );
            await _appendPayloadSerialized(banner);
          } catch (_) {
            // Silent failure: logging must never crash startup.
          }
        })
        .catchError((_) {});
  }

  /// Writes a one-line session start banner synchronously into the queue.
  void writeSessionBanner({
    required String versionWithBuild,
    required String platformSummary,
  }) {
    _resetDeduplicationState();
    final banner = _formatSessionBanner(
      versionWithBuild: versionWithBuild,
      platformSummary: platformSummary,
    );
    _enqueueUnbounded(banner);
  }

  /// Records a warning, error, or fatal entry.
  ///
  /// Consecutive duplicates (matching level, tag, scrubbed message, and top
  /// stack frame) are suppressed synchronously before enqueuing so runaway
  /// crash/layout loops cannot exhaust queue capacity.
  void log({
    required LogLevel level,
    required String message,
    String? tag,
    Object? error,
    StackTrace? stackTrace,
  }) {
    try {
      final nowIso = _nowProvider().toUtc().toIso8601String();
      final scrubbedMsg = LogSanitizer.truncateMessage(
        LogSanitizer.scrubHomePaths(message, environment: environment),
      );
      final scrubbedError = error == null
          ? null
          : LogSanitizer.truncateMessage(
              LogSanitizer.scrubHomePaths(
                error.toString(),
                environment: environment,
              ),
            );
      final topFrame = LogSanitizer.extractTopFrame(
        stackTrace,
        environment: environment,
      );
      final cleanTag = tag?.trim();
      final signature =
          '${level.label}|${cleanTag ?? ''}|$scrubbedMsg|$topFrame';

      if (signature == _lastSignature) {
        _repeatCount++;
        _lastRepeatIso = nowIso;
        return;
      }

      final pendingRepeatCount = _repeatCount;
      final pendingRepeatIso = _lastRepeatIso;
      _repeatCount = 0;
      _lastRepeatIso = null;
      _lastSignature = signature;

      if (_pendingCount >= maxPendingWrites) {
        _droppedCount++;
        return;
      }

      final entryBuffer = StringBuffer();
      if (pendingRepeatCount > 0) {
        final repeatTs = pendingRepeatIso ?? nowIso;
        entryBuffer.writeln('$repeatTs [repeated ${pendingRepeatCount}x]');
      }

      entryBuffer.write('$nowIso [${level.label}]');
      if (cleanTag != null && cleanTag.isNotEmpty) {
        entryBuffer.write(' [$cleanTag]');
      }
      entryBuffer.write(' $scrubbedMsg');

      if (scrubbedError != null &&
          scrubbedError.isNotEmpty &&
          !scrubbedMsg.contains(scrubbedError)) {
        entryBuffer.write(' | Error: $scrubbedError');
      }

      if (stackTrace != null) {
        final formattedStack = LogSanitizer.formatAndTruncateStackTrace(
          stackTrace,
          maxFrames: maxStackFrames,
          environment: environment,
        );
        if (formattedStack.isNotEmpty) {
          entryBuffer.write('\n$formattedStack');
        }
      }
      entryBuffer.write('\n');

      final payload = entryBuffer.toString();
      _pendingCount++;
      _writeChain = _writeChain
          .then((_) async {
            if (_droppedCount > 0) {
              final dropped = _droppedCount;
              _droppedCount = 0;
              final dropTs = _nowProvider().toUtc().toIso8601String();
              await _appendPayloadSerialized(
                '$dropTs [WARN] [Logger] Dropped $dropped log '
                '${dropped == 1 ? 'entry' : 'entries'} due to write queue backpressure.\n',
              );
            }
            await _appendPayloadSerialized(payload);
          })
          .catchError((_) {})
          .whenComplete(() {
            if (_pendingCount > 0) _pendingCount--;
          });
    } catch (_) {
      // Silent failure: logging must never throw.
    }
  }

  /// Flushes any pending `[repeated Nx]` summary line and awaits all queued
  /// disk writes.
  Future<void> flush() async {
    final pendingRepeatCount = _repeatCount;
    final pendingRepeatIso = _lastRepeatIso;
    _resetDeduplicationState();

    if (pendingRepeatCount > 0) {
      final ts = pendingRepeatIso ?? _nowProvider().toUtc().toIso8601String();
      _enqueueUnbounded('$ts [repeated ${pendingRepeatCount}x]\n');
    }

    try {
      await _writeChain;
    } catch (_) {}
  }

  /// Returns total size in bytes across `kawi.log` and `kawi.log.1` via file
  /// stat without loading file contents into memory.
  Future<int> getTotalLogSizeBytes() async {
    try {
      while (true) {
        final chainSnapshot = _writeChain;
        await chainSnapshot;
        final dir = await _ensureLogDir();
        if (dir == null) return 0;

        var total = 0;
        for (final name in const [activeLogFileName, rotatedLogFileName]) {
          final file = File(p.join(dir.path, name));
          if (await file.exists()) {
            final stat = await file.stat();
            total += stat.size;
          }
        }
        // If a write or clearLogs() was enqueued while statting, re-read after it settles.
        if (identical(chainSnapshot, _writeChain)) {
          return total;
        }
      }
    } catch (_) {
      return 0;
    }
  }

  /// Flushes pending writes and returns up to the last [maxLines] lines across
  /// `kawi.log.1` and `kawi.log`.
  Future<List<String>> readRecentLines({int maxLines = 100}) async {
    if (maxLines <= 0) return const [];
    try {
      await flush();
      final dir = await _ensureLogDir();
      if (dir == null) return const [];

      final activeFile = File(p.join(dir.path, activeLogFileName));
      final activeLines = await _readLinesSafe(activeFile);

      if (activeLines.length >= maxLines) {
        return activeLines.sublist(activeLines.length - maxLines);
      }

      final rotatedFile = File(p.join(dir.path, rotatedLogFileName));
      final rotatedLines = await _readLinesSafe(rotatedFile);
      final combined = <String>[...rotatedLines, ...activeLines];
      if (combined.length <= maxLines) {
        return combined;
      }
      return combined.sublist(combined.length - maxLines);
    } catch (_) {
      return const [];
    }
  }

  /// Flushes pending writes and combines [debugInfo] + `kawi.log.1` +
  /// `kawi.log` into a single plain-text payload suitable for export.
  Future<String> buildCombinedExportContent({
    required String debugInfo,
  }) async {
    try {
      await flush();
      final dir = await _ensureLogDir();
      final scrubbedDebugInfo = LogSanitizer.scrubHomePaths(
        debugInfo.trimRight(),
        environment: environment,
      );
      final exportedAt = _nowProvider().toUtc().toIso8601String();

      final buffer = StringBuffer()
        ..writeln('=== Kawi Debug Info ===')
        ..writeln(scrubbedDebugInfo)
        ..writeln('Exported: $exportedAt')
        ..writeln();

      if (dir != null) {
        final rotatedFile = File(p.join(dir.path, rotatedLogFileName));
        final rotatedText = await _readTextSafe(rotatedFile);
        if (rotatedText.trim().isNotEmpty) {
          buffer
            ..writeln('=== Previous Log ($rotatedLogFileName) ===')
            ..writeln(rotatedText.trimRight())
            ..writeln();
        }

        final activeFile = File(p.join(dir.path, activeLogFileName));
        final activeText = await _readTextSafe(activeFile);
        buffer.writeln('=== Current Log ($activeLogFileName) ===');
        if (activeText.trim().isNotEmpty) {
          buffer.writeln(activeText.trimRight());
        } else {
          buffer.writeln('(empty)');
        }
      } else {
        buffer
          ..writeln('=== Current Log ($activeLogFileName) ===')
          ..writeln('(empty)');
      }

      return buffer.toString();
    } catch (_) {
      return '=== Kawi Debug Info ===\n$debugInfo\n';
    }
  }

  /// Deletes both `kawi.log` and `kawi.log.1`, resetting deduplication and
  /// active file byte counters cleanly.
  Future<void> clearLogs() async {
    _resetDeduplicationState();
    _droppedCount = 0;

    final clearTask = _writeChain
        .then((_) async {
          try {
            final dir = await _ensureLogDir();
            if (dir == null) return;
            for (final name in const [activeLogFileName, rotatedLogFileName]) {
              final file = File(p.join(dir.path, name));
              try {
                if (await file.exists()) {
                  await file.delete();
                }
              } catch (_) {}
            }
            _currentBytes = 0;
            _hasStattedActiveFile = true;
          } catch (_) {}
        })
        .catchError((_) {});

    _writeChain = clearTask;
    await clearTask;
  }

  void _resetDeduplicationState() {
    _repeatCount = 0;
    _lastRepeatIso = null;
    _lastSignature = null;
  }

  String _formatSessionBanner({
    required String versionWithBuild,
    required String platformSummary,
  }) {
    final nowIso = _nowProvider().toUtc().toIso8601String();
    final raw =
        '--- Session Start: Kawi v$versionWithBuild | $platformSummary | $nowIso ---\n';
    return LogSanitizer.scrubHomePaths(raw, environment: environment);
  }

  void _enqueueUnbounded(String payload) {
    _writeChain = _writeChain
        .then((_) => _appendPayloadSerialized(payload))
        .catchError((_) {});
  }

  Future<Directory?> _ensureLogDir() async {
    try {
      var dir = _resolvedLogDir;
      if (dir == null) {
        dir = await _logDirectoryProvider();
        _resolvedLogDir = dir;
      }
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return dir;
    } catch (_) {
      return null;
    }
  }

  Future<void> _appendPayloadSerialized(String payload) async {
    try {
      final dir = await _ensureLogDir();
      if (dir == null) return;

      final activeFile = File(p.join(dir.path, activeLogFileName));
      final rotatedFile = File(p.join(dir.path, rotatedLogFileName));

      if (!_hasStattedActiveFile) {
        if (await activeFile.exists()) {
          _currentBytes = (await activeFile.stat()).size;
        } else {
          _currentBytes = 0;
        }
        _hasStattedActiveFile = true;
      }

      final bytes = utf8.encode(payload);

      if (_currentBytes > 0 && _currentBytes + bytes.length > maxFileBytes) {
        await _rotateFiles(activeFile: activeFile, rotatedFile: rotatedFile);
      }

      await activeFile.writeAsBytes(bytes, mode: FileMode.append, flush: true);
      _currentBytes += bytes.length;
    } catch (_) {
      // Silent failure: logging must never crash the app.
    }
  }

  Future<void> _rotateFiles({
    required File activeFile,
    required File rotatedFile,
  }) async {
    try {
      if (await rotatedFile.exists()) {
        await rotatedFile.delete();
      }
    } catch (_) {}

    try {
      if (await activeFile.exists()) {
        await activeFile.rename(rotatedFile.path);
        _currentBytes = 0;
        return;
      }
      _currentBytes = 0;
    } catch (_) {
      // Windows fallback: if `rename` fails due to a transient read handle
      // (e.g. antivirus/indexer), copy to `.1` and truncate `kawi.log`.
      // Only reset `_currentBytes = 0` if truncation actually succeeds.
      try {
        if (await activeFile.exists()) {
          await activeFile.copy(rotatedFile.path);
          await activeFile.writeAsBytes(
            const [],
            mode: FileMode.writeOnly,
            flush: true,
          );
          _currentBytes = 0;
        }
      } catch (_) {
        // Leave `_currentBytes` unchanged (re-stat on next opportunity if needed).
        try {
          if (await activeFile.exists()) {
            _currentBytes = (await activeFile.stat()).size;
          }
        } catch (_) {}
      }
    }
  }

  Future<String> _readTextSafe(File file) async {
    try {
      if (!await file.exists()) return '';
      final rawBytes = await file.readAsBytes();
      return utf8.decode(rawBytes, allowMalformed: true);
    } catch (_) {
      return '';
    }
  }

  Future<List<String>> _readLinesSafe(File file) async {
    final text = await _readTextSafe(file);
    if (text.isEmpty) return const [];
    final lines = const LineSplitter().convert(text);
    // Drop trailing empty line caused by final newline if any.
    while (lines.isNotEmpty && lines.last.isEmpty) {
      lines.removeLast();
    }
    return lines;
  }
}
