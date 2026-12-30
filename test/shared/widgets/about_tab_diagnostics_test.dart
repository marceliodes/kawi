import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kawi/core/services/diagnostic_log_coordinator.dart';
import 'package:kawi/core/theme/reader_theme.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';
import 'package:kawi/core/theme/theme_provider.dart';
import 'package:kawi/core/utils/app_info_service.dart';
import 'package:kawi/core/utils/app_update_service.dart';
import 'package:kawi/core/utils/rolling_file_logger.dart';
import 'package:kawi/features/reader/models/reader_settings.dart';
import 'package:kawi/features/reader/providers/reader_settings_provider.dart';
import 'package:kawi/features/tts/providers/voice_manager_provider.dart';
import 'package:kawi/shared/widgets/about_tab.dart';
import 'package:path/path.dart' as p;

class _TestReaderSettingsNotifier extends ReaderSettingsNotifier {
  @override
  ReaderSettings build() => const ReaderSettings();
}

class _TestVoiceManagerNotifier extends VoiceManagerNotifier {
  @override
  VoiceManagerState build() => const VoiceManagerState();
}

class _TestThemeNotifier extends ThemePresetNotifier {
  @override
  ReaderThemePreset build() => ReaderThemePreset.paper;
}

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('kawi_about_diag_test_');
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  Widget buildHarness({
    required RollingFileLogger logger,
    required CopyDiagnosticTextFn onCopy,
    required SaveDiagnosticLogFileFn onSave,
  }) {
    const appInfo = KawiAppInfo(
      appName: 'Kawi',
      appId: KawiAppInfo.defaultAppId,
      version: '1.0.1',
      buildNumber: '7',
      osSummary: 'linux',
      cpuCores: 4,
    );

    final updateService = AppUpdateService(
      client: MockClient((_) async => http.Response('{}', 200)),
    );

    return ProviderScope(
      overrides: [
        kawiAppInfoProvider.overrideWith((ref) async => appInfo),
        readerSettingsProvider.overrideWith(_TestReaderSettingsNotifier.new),
        voiceManagerProvider.overrideWith(_TestVoiceManagerNotifier.new),
        themePresetProvider.overrideWith(_TestThemeNotifier.new),
        rollingFileLoggerProvider.overrideWithValue(logger),
        copyDiagnosticTextProvider.overrideWithValue(onCopy),
        saveDiagnosticLogFileProvider.overrideWithValue(onSave),
        diagnosticLogNowProvider.overrideWithValue(
          () => DateTime.utc(2026, 12, 20, 15),
        ),
      ],
      child: MaterialApp(
        home: ReaderTheme(
          data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
          child: Scaffold(
            body: SingleChildScrollView(
              child: AboutTab(updateService: updateService),
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('AboutTab displays log size, copies Markdown, exports .txt, and clears logs', (
    tester,
  ) async {
    final logger = RollingFileLogger(
      logDirectoryProvider: () async => tempDir,
      nowProvider: () => DateTime.utc(2026, 12, 20, 15),
    );

    // Seed both kawi.log.1 and kawi.log (real dart:io inside runAsync).
    await tester.runAsync(() async {
      File(p.join(tempDir.path, 'kawi.log.1')).writeAsStringSync(
        '2026-12-20T14:00:00.000Z [WARN] Previous log line\n',
      );
      logger.log(
        level: LogLevel.error,
        tag: 'TTS',
        message: 'Current log line ${'A' * 2048}',
      );
      await logger.flush();
    });

    String? copiedText;
    String? exportedFileName;
    Uint8List? exportedBytes;

    await tester.pumpWidget(
      buildHarness(
        logger: logger,
        onCopy: (text) async {
          copiedText = text;
        },
        onSave: ({
          required String fileName,
          required Uint8List bytes,
          String? dialogTitle,
        }) async {
          exportedFileName = fileName;
          exportedBytes = bytes;
          return Uri.file('/tmp/$fileName');
        },
      ),
    );
    Future<void> pumpIo({
      required bool Function() until,
      Duration timeout = const Duration(seconds: 5),
    }) async {
      final sw = Stopwatch()..start();
      while (true) {
        await tester.pump();
        if (until()) break;
        if (sw.elapsed >= timeout) {
          fail(
            'Timed out after ${timeout.inMilliseconds}ms waiting for async diagnostic I/O condition.',
          );
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
      }
      // Flush any trailing microtasks/setState queued right after the predicate matched.
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
    }

    await pumpIo(until: () => find.text('Logs: 2 KB').evaluate().isNotEmpty);

    // Displays non-empty log size (~2 KB).
    expect(find.text('Logs: 2 KB'), findsOneWidget);

    // Copy Debug Info + Logs.
    await tester.ensureVisible(find.text('Copy Debug Info + Logs'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy Debug Info + Logs'));
    await pumpIo(
      until: () =>
          copiedText != null && find.text('Copied').evaluate().isNotEmpty,
    );

    expect(copiedText, isNotNull);
    expect(copiedText, contains('Kawi Version: 1.0.1+7'));
    expect(copiedText, contains('<summary>Recent Logs (2 lines)</summary>'));
    expect(copiedText, contains('Previous log line'));
    expect(copiedText, contains('Current log line'));

    // Export Log File.
    await tester.ensureVisible(find.text('Export Log File'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export Log File'));
    await pumpIo(
      until: () =>
          exportedFileName != null &&
          find.text('Export Log File').evaluate().isNotEmpty,
    );

    expect(exportedFileName, 'kawi-logs-20261220.txt');
    expect(exportedBytes, isNotNull);
    final exportedContent = utf8.decode(exportedBytes!);
    expect(exportedContent, contains('=== Kawi Debug Info ==='));
    expect(exportedContent, contains('Previous log line'));
    expect(exportedContent, contains('Current log line'));

    // Clear Logs.
    await tester.ensureVisible(find.text('Clear Logs'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Clear Logs'));
    await pumpIo(
      until: () =>
          find.text('Logs: Empty').evaluate().isNotEmpty &&
          !File(p.join(tempDir.path, 'kawi.log')).existsSync() &&
          !File(p.join(tempDir.path, 'kawi.log.1')).existsSync(),
    );

    expect(find.text('Logs: Empty'), findsOneWidget);
    expect(File(p.join(tempDir.path, 'kawi.log')).existsSync(), isFalse);
    expect(File(p.join(tempDir.path, 'kawi.log.1')).existsSync(), isFalse);

    // Advance past 2s copied reset timer so no pending timers remain.
    await tester.pump(const Duration(seconds: 3));
  });
}
