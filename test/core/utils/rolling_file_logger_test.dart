import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/services/diagnostic_log_coordinator.dart';
import 'package:kawi/core/utils/log_sanitizer.dart';
import 'package:kawi/core/utils/logger.dart';
import 'package:kawi/core/utils/rolling_file_logger.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('kawi_rolling_log_test_');
  });

  tearDown(() {
    AppLogger.attachFileLogger(null);
    AppLogger.setIsolateForwarder(null);
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  RollingFileLogger createLogger({
    DateTime Function()? nowProvider,
    int maxFileBytes = RollingFileLogger.defaultMaxFileBytes,
    int maxPendingWrites = RollingFileLogger.defaultMaxPendingWrites,
    int maxStackFrames = LogSanitizer.defaultMaxStackFrames,
    Map<String, String>? environment,
  }) {
    return RollingFileLogger(
      logDirectoryProvider: () async => tempDir,
      nowProvider: nowProvider ?? () => DateTime.utc(2026, 12, 20, 10),
      maxFileBytes: maxFileBytes,
      maxPendingWrites: maxPendingWrites,
      maxStackFrames: maxStackFrames,
      environment: environment ?? const {},
    );
  }

  group('LogSanitizer', () {
    test('scrubs Linux, macOS, and Windows home paths and preserves delimiters', () {
      const input =
          'Opened (/home/alice/Books/book.epub), [/var/home/bob/data], '
          '{/Users/carol/Library/kawi}, "C:\\Users\\Dave\\Documents\\kawi.db", '
          'and file://D:/Users/Eve/Downloads/doc.pdf';

      final scrubbed = LogSanitizer.scrubHomePaths(input, environment: const {});

      expect(scrubbed, contains('(~/Books/book.epub)'));
      expect(scrubbed, contains('[~/data]'));
      expect(scrubbed, contains('{~/Library/kawi}'));
      expect(scrubbed, contains('"~\\Documents\\kawi.db"'));
      expect(scrubbed, contains('file://~/Downloads/doc.pdf'));
      expect(scrubbed, isNot(contains('alice')));
      expect(scrubbed, isNot(contains('bob')));
      expect(scrubbed, isNot(contains('carol')));
      expect(scrubbed, isNot(contains('Dave')));
      expect(scrubbed, isNot(contains('Eve')));
    });

    test('scrubs Windows USERPROFILE with spaces before regex fallback', () {
      const input =
          r'Failed reading C:\Users\John Doe\Documents\kawi\kawi.db '
          'and c:/users/john doe/Desktop/test.pdf';

      final scrubbed = LogSanitizer.scrubHomePaths(
        input,
        environment: const {'USERPROFILE': r'C:\Users\John Doe'},
      );

      expect(scrubbed, contains(r'~\Documents\kawi\kawi.db'));
      expect(scrubbed, contains('~/Desktop/test.pdf'));
      expect(scrubbed, isNot(contains('John Doe')));
      expect(scrubbed, isNot(contains('john doe')));
    });

    test('truncates stack traces to 25 frames and scrubs home paths', () {
      final rawFrames = List<String>.generate(
        40,
        (i) => '#$i      fn$i (file:///home/alice/project/lib/file_$i.dart:$i:1)',
      ).join('\n');

      final formatted = LogSanitizer.formatAndTruncateStackTrace(
        StackTrace.fromString(rawFrames),
        environment: const {},
      );

      final lines = const LineSplitter().convert(formatted);
      expect(lines.length, 26); // 25 frames + 1 truncation summary line
      expect(lines.first, contains('#0'));
      expect(lines.first, contains('~/project/lib/file_0.dart'));
      expect(lines[24], contains('#24'));
      expect(lines.last, '  ... (15 more frames truncated)');
      expect(formatted, isNot(contains('#25')));
      expect(formatted, isNot(contains('alice')));
    });
  });

  group('RollingFileLogger', () {
    test('strict startup banner ordering queues early errors after banner', () async {
      final logger = createLogger();
      final gate = Completer<void>();

      logger.enqueueStartupBanner(() async {
        await gate.future;
        return (
          versionWithBuild: '1.0.1+7',
          platformSummary: 'linux 6.12',
        );
      });

      // Logged synchronously before the async banner loader completes.
      logger.log(
        level: LogLevel.error,
        tag: 'Startup',
        message: 'Early startup failure',
      );

      gate.complete();
      await logger.flush();

      final lines = await logger.readRecentLines(maxLines: 10);
      expect(lines.length, 2);
      expect(
        lines[0],
        '--- Session Start: Kawi v1.0.1+7 | linux 6.12 | 2026-12-20T10:00:00.000Z ---',
      );
      expect(lines[1], contains('[ERROR] [Startup] Early startup failure'));
    });

    test('routes only warn/error/fatal from AppLogger to disk, keeping debug/info console-only', () async {
      final logger = createLogger();
      AppLogger.attachFileLogger(logger);

      AppLogger.d('debug noise');
      AppLogger.i('info noise');
      AppLogger.w('warn entry');
      AppLogger.e('error entry');
      AppLogger.f('fatal entry');
      await AppLogger.flush();

      final lines = await logger.readRecentLines(maxLines: 20);
      expect(lines.length, 3);
      expect(lines.join('\n'), isNot(contains('debug noise')));
      expect(lines.join('\n'), isNot(contains('info noise')));
      expect(lines[0], contains('[WARN] warn entry'));
      expect(lines[1], contains('[ERROR] error entry'));
      expect(lines[2], contains('[FATAL] fatal entry'));
    });

    test('rotates at 512 KB into kawi.log.1 and overwrites .1 on subsequent rollover', () async {
      final logger = createLogger();
      final activeFile = File(p.join(tempDir.path, 'kawi.log'));
      final rotatedFile = File(p.join(tempDir.path, 'kawi.log.1'));
      final payload = 'X' * 4000;

      // Write ~600 KB -> triggers first rotation (> 512 KB).
      for (var i = 0; i < 155; i++) {
        logger.log(
          level: LogLevel.error,
          message: 'batch1-$i $payload',
        );
      }
      await logger.flush();

      expect(activeFile.existsSync(), isTrue);
      expect(rotatedFile.existsSync(), isTrue);
      expect(activeFile.lengthSync(), lessThanOrEqualTo(512 * 1024));
      expect(rotatedFile.lengthSync(), lessThanOrEqualTo(512 * 1024));
      expect(
        File(p.join(tempDir.path, 'kawi.log.2')).existsSync(),
        isFalse,
      );

      // Write another ~600 KB -> triggers second rotation overwriting kawi.log.1.
      for (var i = 0; i < 155; i++) {
        logger.log(
          level: LogLevel.error,
          message: 'batch2-$i $payload',
        );
      }
      await logger.flush();

      expect(activeFile.lengthSync(), lessThanOrEqualTo(512 * 1024));
      expect(rotatedFile.lengthSync(), lessThanOrEqualTo(512 * 1024));
      final rotatedText = rotatedFile.readAsStringSync();
      expect(rotatedText, contains('batch2-'));
      expect(
        File(p.join(tempDir.path, 'kawi.log.2')).existsSync(),
        isFalse,
      );
    });

    test('lazy-stats existing kawi.log across restarts before rotating', () async {
      final activeFile = File(p.join(tempDir.path, 'kawi.log'));
      activeFile.writeAsBytesSync(List<int>.filled(512 * 1024 - 10, 65)); // 'A'

      final freshLogger = createLogger();
      freshLogger.log(
        level: LogLevel.error,
        message: 'Post-restart entry exceeding remaining 10 bytes',
      );
      await freshLogger.flush();

      final rotatedFile = File(p.join(tempDir.path, 'kawi.log.1'));
      expect(rotatedFile.existsSync(), isTrue);
      expect(rotatedFile.lengthSync(), 512 * 1024 - 10);
      expect(
        activeFile.readAsStringSync(),
        contains('Post-restart entry exceeding remaining 10 bytes'),
      );
    });

    test('suppresses consecutive duplicates synchronously without exhausting queue capacity', () async {
      var tick = 0;
      final logger = createLogger(
        maxPendingWrites: 5,
        nowProvider: () => DateTime.utc(2026, 12, 20, 10, 0, tick++),
      );
      final stack = StackTrace.fromString(
        '#0 RenderFlex.performLayout (package:flutter/flex.dart:10:5)\n'
        '#1 RenderObject.layout (package:flutter/object.dart:20:5)',
      );

      // Simulate a 500-frame runaway layout loop with maxPendingWrites=5.
      for (var i = 0; i < 500; i++) {
        logger.log(
          level: LogLevel.error,
          tag: 'FlutterError',
          message: 'RenderFlex overflowed',
          stackTrace: stack,
        );
      }

      // A distinct error arriving right after must NOT be dropped.
      logger.log(
        level: LogLevel.warn,
        tag: 'TTS',
        message: 'Subsequent distinct warning',
      );
      await logger.flush();

      final lines = await logger.readRecentLines(maxLines: 50);
      final text = lines.join('\n');
      expect(text, contains('[repeated 499x]'));
      expect(text, contains('[WARN] [TTS] Subsequent distinct warning'));
      expect(text, isNot(contains('Dropped')));
    });

    test('flush, writeSessionBanner, and clearLogs reset deduplication state', () async {
      final logger = createLogger();

      logger.log(level: LogLevel.error, message: 'Repeat me');
      logger.log(level: LogLevel.error, message: 'Repeat me');
      await logger.flush();

      var lines = await logger.readRecentLines(maxLines: 20);
      expect(lines.length, 2);
      expect(lines[1], contains('[repeated 1x]'));

      // Logging same message after flush logs a fresh entry (not suppressed).
      logger.log(level: LogLevel.error, message: 'Repeat me');
      logger.writeSessionBanner(
        versionWithBuild: '1.0.1+7',
        platformSummary: 'linux',
      );
      logger.log(level: LogLevel.error, message: 'Repeat me');
      await logger.flush();

      lines = await logger.readRecentLines(maxLines: 20);
      expect(
        lines.where((l) => l.contains('[ERROR] Repeat me')).length,
        3,
      );

      await logger.clearLogs();
      expect(await logger.getTotalLogSizeBytes(), 0);
      expect(await logger.readRecentLines(), isEmpty);
    });

    test('serializes concurrent writes cleanly without interleaving', () async {
      final logger = createLogger(maxPendingWrites: 500);

      await Future.wait(
        List<Future<void>>.generate(100, (i) async {
          logger.log(
            level: LogLevel.error,
            tag: 'Concurrent',
            message: 'Entry-$i-marker',
          );
        }),
      );
      await logger.flush();

      final lines = await logger.readRecentLines(maxLines: 200);
      expect(lines.length, 100);
      for (var i = 0; i < 100; i++) {
        expect(
          lines.where((l) => l.endsWith('[ERROR] [Concurrent] Entry-$i-marker')).length,
          1,
        );
      }
    });

    test('reads malformed UTF-8 bytes safely without throwing', () async {
      final activeFile = File(p.join(tempDir.path, 'kawi.log'));
      activeFile.writeAsBytesSync([
        ...utf8.encode('2026-12-20T10:00:00.000Z [ERROR] Valid line\n'),
        0xFF,
        0xFE,
        0xC3, // truncated UTF-8 sequence simulating crash mid-write
        ...utf8.encode('\n2026-12-20T10:00:01.000Z [WARN] After crash\n'),
      ]);

      final logger = createLogger();
      final lines = await logger.readRecentLines(maxLines: 10);
      expect(lines.length, 3);
      expect(lines.first, contains('Valid line'));
      expect(lines.last, contains('After crash'));

      final exportText = await logger.buildCombinedExportContent(
        debugInfo: 'Kawi Version: 1.0.1+7',
      );
      expect(exportText, contains('Valid line'));
      expect(exportText, contains('After crash'));
    });

    test('fails silently when log directory is unwritable', () async {
      final blockingFile = File(p.join(tempDir.path, 'not_a_dir'))
        ..writeAsStringSync('blocker');
      final brokenLogger = RollingFileLogger(
        logDirectoryProvider: () async =>
            Directory(p.join(blockingFile.path, 'nested')),
      );

      brokenLogger.log(level: LogLevel.error, message: 'Should not throw');
      await brokenLogger.flush();
      expect(await brokenLogger.getTotalLogSizeBytes(), 0);
      expect(await brokenLogger.readRecentLines(), isEmpty);
      await brokenLogger.clearLogs();
    });
  });

  group('DiagnosticLogCoordinator formatting', () {
    test('formats log sizes human-readably', () {
      expect(DiagnosticLogCoordinator.formatLogSize(0), 'Empty');
      expect(DiagnosticLogCoordinator.formatLogSize(512), '< 1 KB');
      expect(DiagnosticLogCoordinator.formatLogSize(18 * 1024), '18 KB');
      expect(
        DiagnosticLogCoordinator.formatLogSize(1024 * 1024),
        '1.0 MB',
      );
    });

    test('builds GitHub-Issue Markdown with dynamic fences and accurate line count', () {
      final emptyMd = DiagnosticLogCoordinator.buildIssueMarkdownSnippet(
        debugInfo: 'Kawi Version: 1.0.1+7',
        recentLines: const [],
      );
      expect(emptyMd, contains('<summary>Recent Logs (0 lines)</summary>'));
      expect(emptyMd, contains('_No recent logs recorded._'));
      expect(emptyMd, isNot(contains('```text\n\n```')));

      final withBackticksMd = DiagnosticLogCoordinator.buildIssueMarkdownSnippet(
        debugInfo: 'Kawi Version: 1.0.1+7',
        recentLines: const [
          '2026-12-20T10:00:00.000Z [ERROR] Bad ```markdown``` fence',
          '2026-12-20T10:00:01.000Z [WARN] Second line',
        ],
      );
      expect(withBackticksMd, contains('<summary>Recent Logs (2 lines)</summary>'));
      expect(withBackticksMd, contains('````text'));
      expect(withBackticksMd, contains('\n````\n'));
    });

    test('builds UTC YYYYMMDD export filename', () {
      expect(
        DiagnosticLogCoordinator.buildExportFileName(
          DateTime.utc(2026, 3, 5, 14, 30),
        ),
        'kawi-logs-20260305.txt',
      );
    });
  });
}
