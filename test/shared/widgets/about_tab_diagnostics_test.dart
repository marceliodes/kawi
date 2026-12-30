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
import 'package:kawi/features/tts/models/tts_models.dart';
import 'package:kawi/features/tts/providers/tts_provider.dart';
import 'package:kawi/features/tts/providers/voice_manager_provider.dart';
import 'package:kawi/shared/widgets/about_tab.dart';
import 'package:path/path.dart' as p;

class _TestReaderSettingsNotifier extends ReaderSettingsNotifier {
  _TestReaderSettingsNotifier([this._initial = const ReaderSettings()]);
  final ReaderSettings _initial;
  @override
  ReaderSettings build() => _initial;
}

class _TestVoiceManagerNotifier extends VoiceManagerNotifier {
  _TestVoiceManagerNotifier([this._initial = const VoiceManagerState()]);
  final VoiceManagerState _initial;
  @override
  VoiceManagerState build() => _initial;
}

class _TestTelemetryNotifier extends TtsTelemetryNotifier {
  _TestTelemetryNotifier(this._initial);
  final TtsTelemetrySnapshot _initial;
  @override
  TtsTelemetrySnapshot build() => _initial;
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

  testWidgets('AboutTab renders compact TTS Status card, mirrors structured fields in Markdown and .txt export, and avoids overflow at 360px / 1.8x scale', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final logger = RollingFileLogger(
      logDirectoryProvider: () async => tempDir,
      nowProvider: () => DateTime.utc(2026, 12, 20, 15),
    );
    String? copiedText;
    Uint8List? exportedBytes;

    const appInfo = KawiAppInfo(
      appName: 'Kawi',
      appId: KawiAppInfo.defaultAppId,
      version: '1.6.0',
      buildNumber: '9',
      osSummary: 'android',
      cpuCores: 8,
    );
    const kokoroVoice = TtsVoiceModel(
      id: 'kokoro-bella',
      name: 'Kokoro - Bella (af_bella)',
      engineType: TtsEngineType.kokoro,
      voiceStyle: 'Bella',
      isInstalled: true,
      sizeBytes: 86 * 1024 * 1024,
    );
    const piperVoice = TtsVoiceModel(
      id: 'piper-en_US-lessac-medium',
      name: 'Piper - Lessac',
      engineType: TtsEngineType.piper,
      isInstalled: true,
      sizeBytes: 36 * 1024 * 1024,
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          kawiAppInfoProvider.overrideWith((ref) async => appInfo),
          readerSettingsProvider.overrideWith(
            () => _TestReaderSettingsNotifier(
              const ReaderSettings(
                ttsAccelerationMode: TtsAccelerationMode.experimental,
              ),
            ),
          ),
          voiceManagerProvider.overrideWith(
            () => _TestVoiceManagerNotifier(
              const VoiceManagerState(
                voices: [kokoroVoice, piperVoice],
                activeVoice: kokoroVoice,
                kokoroBundleBytes: 86 * 1024 * 1024,
                totalDiskUsageBytes: 122 * 1024 * 1024,
              ),
            ),
          ),
          ttsTelemetryProvider.overrideWith(
            () => _TestTelemetryNotifier(
              const TtsTelemetrySnapshot(
                engineType: TtsEngineType.kokoro,
                requestedMode: TtsAccelerationMode.experimental,
                sessionInitMs: 1620,
                medianRtf: 0.42,
                fallbackReason: 'XNNPACK failed; fell back to CPU',
                hasBlacklistedEp: true,
                blacklistedEps: ['piper/XNNPACK'],
              ),
            ),
          ),
          ttsPersistedBlacklistedEpsProvider.overrideWith(
            (ref) async => const ['kokoro/NNAPI'],
          ),
          themePresetProvider.overrideWith(_TestThemeNotifier.new),
          rollingFileLoggerProvider.overrideWithValue(logger),
          copyDiagnosticTextProvider.overrideWithValue((text) async {
            copiedText = text;
          }),
          saveDiagnosticLogFileProvider.overrideWithValue(({
            required String fileName,
            required Uint8List bytes,
            String? dialogTitle,
          }) async {
            exportedBytes = bytes;
            return Uri.file('/tmp/$fileName');
          }),
          diagnosticLogNowProvider.overrideWithValue(
            () => DateTime.utc(2026, 12, 20, 15),
          ),
        ],
        child: MediaQuery(
          data: const MediaQueryData(
            size: Size(360, 780),
            textScaler: TextScaler.linear(1.8),
          ),
          child: MaterialApp(
            home: ReaderTheme(
              data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
              child: Scaffold(
                body: SingleChildScrollView(
                  child: AboutTab(
                    updateService: AppUpdateService(
                      client: MockClient((_) async => http.Response('{}', 200)),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Zero overflow at 360px / 1.8x text scale
    expect(tester.takeException(), isNull);

    // Compact read-only TTS Status card shows every required field unambiguously
    expect(find.text('TTS Status'), findsOneWidget);
    expect(find.text('Kokoro Neural · Bella (af_bella)'), findsOneWidget);
    expect(find.text('Experimental'), findsOneWidget);
    expect(
      find.text('CPU (init: 1620ms, median RTF: 0.42x)'),
      findsOneWidget,
    );
    expect(
      find.text('Fallback: XNNPACK failed; fell back to CPU'),
      findsOneWidget,
    );
    expect(find.text('kokoro/NNAPI, piper/XNNPACK'), findsOneWidget);
    expect(
      find.text('Kokoro (1 style) + 1 Piper voice · 122.0 MB'),
      findsOneWidget,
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
            'Timed out after ${timeout.inMilliseconds}ms waiting for async diagnostic I/O.',
          );
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
      }
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
    }

    // Verify clipboard Markdown contains the exact same structured fields
    await tester.ensureVisible(find.text('Copy Debug Info + Logs'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy Debug Info + Logs'));
    await pumpIo(until: () => copiedText != null);

    // Verify .txt export contains the exact same structured fields
    await tester.ensureVisible(find.text('Export Log File'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export Log File'));
    await pumpIo(until: () => exportedBytes != null);

    final exportedText = utf8.decode(exportedBytes!);
    for (final line in const [
      'TTS Engine: Kokoro Neural',
      'TTS Voice: Bella (af_bella)',
      'TTS Acceleration Mode: Experimental',
      'TTS Execution Provider: CPU (init: 1620ms, median RTF: 0.42x)',
      'TTS Fallback Status: XNNPACK failed; fell back to CPU',
      'TTS Blacklisted EPs: kokoro/NNAPI, piper/XNNPACK',
      'TTS Installed Voices: Kokoro (1 style) + 1 Piper voice (122.0 MB)',
    ]) {
      expect(copiedText, contains(line));
      expect(exportedText, contains(line));
    }

    await tester.pump(const Duration(seconds: 3));
  });
}
