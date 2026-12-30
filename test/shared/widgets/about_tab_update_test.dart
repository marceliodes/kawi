import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kawi/core/theme/reader_theme.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';
import 'package:kawi/core/theme/theme_provider.dart';
import 'package:kawi/core/utils/app_info_service.dart';
import 'package:kawi/core/utils/app_update_service.dart';
import 'package:kawi/features/reader/models/reader_settings.dart';
import 'package:kawi/features/reader/providers/reader_settings_provider.dart';
import 'package:kawi/features/tts/providers/voice_manager_provider.dart';
import 'package:kawi/shared/widgets/about_tab.dart';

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

Widget _buildAboutHarness({
  required AppUpdateService updateService,
  String version = '0.9.4',
  String buildNumber = '5',
}) {
  final appInfo = KawiAppInfo(
    appName: 'Kawi',
    appId: KawiAppInfo.defaultAppId,
    version: version,
    buildNumber: buildNumber,
    osSummary: 'linux',
    cpuCores: 4,
  );

  return ProviderScope(
    overrides: [
      kawiAppInfoProvider.overrideWith((ref) async => appInfo),
      readerSettingsProvider.overrideWith(_TestReaderSettingsNotifier.new),
      voiceManagerProvider.overrideWith(_TestVoiceManagerNotifier.new),
      themePresetProvider.overrideWith(_TestThemeNotifier.new),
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

void main() {
  testWidgets('AboutTab does not check for updates automatically on mount', (
    tester,
  ) async {
    var requestCount = 0;
    final service = AppUpdateService(
      client: MockClient((_) async {
        requestCount++;
        return http.Response('{}', 200);
      }),
    );

    await tester.pumpWidget(_buildAboutHarness(updateService: service));
    await tester.pumpAndSettle();

    expect(requestCount, 0);
    expect(find.text('Check for Updates'), findsOneWidget);
  });

  testWidgets('AboutTab shows up-to-date state after manual check', (
    tester,
  ) async {
    final completer = Completer<http.Response>();
    final service = AppUpdateService(
      client: MockClient((_) => completer.future),
      platform: UpdatePlatform.linux,
    );

    await tester.pumpWidget(
      _buildAboutHarness(
        updateService: service,
        version: '1.0.0',
        buildNumber: '6',
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Check for Updates'));
    await tester.pump();
    expect(find.text('Checking for updates...'), findsOneWidget);

    completer.complete(
      http.Response(
        jsonEncode({
          'tag_name': 'v1.0.0',
          'html_url': 'https://github.com/marceliodes/kawi/releases/tag/v1.0.0',
          'assets': [],
        }),
        200,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text("You're on the latest version"), findsOneWidget);
  });

  testWidgets('AboutTab shows update available with Download and Release Notes', (
    tester,
  ) async {
    final service = AppUpdateService(
      client: MockClient((_) async {
        return http.Response(
          jsonEncode({
            'tag_name': 'v1.0.0',
            'html_url':
                'https://github.com/marceliodes/kawi/releases/tag/v1.0.0',
            'assets': [
              {
                'name': 'kawi-1.0.0-linux-x64.AppImage',
                'browser_download_url':
                    'https://github.com/marceliodes/kawi/releases/download/v1.0.0/kawi-1.0.0-linux-x64.AppImage',
              },
            ],
          }),
          200,
        );
      }),
      platform: UpdatePlatform.linux,
    );

    await tester.pumpWidget(_buildAboutHarness(updateService: service));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Check for Updates'));
    await tester.pumpAndSettle();

    expect(find.text('Update available: v1.0.0'), findsOneWidget);
    expect(find.text('Download'), findsOneWidget);
    expect(find.text('Release Notes'), findsOneWidget);
  });

  testWidgets('AboutTab shows error state when update check fails', (
    tester,
  ) async {
    final errorService = AppUpdateService(
      client: MockClient((_) async => throw const SocketException('offline')),
    );

    await tester.pumpWidget(_buildAboutHarness(updateService: errorService));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Check for Updates'));
    await tester.pumpAndSettle();

    expect(
      find.text('You appear to be offline. Unable to check for updates.'),
      findsOneWidget,
    );
    expect(find.text('Try Again'), findsOneWidget);
  });

  testWidgets('AboutTab safely ignores disposal mid-flight', (tester) async {
    final completer = Completer<http.Response>();
    final pendingService = AppUpdateService(
      client: MockClient((_) => completer.future),
    );
    await tester.pumpWidget(_buildAboutHarness(updateService: pendingService));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Check for Updates'));
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    completer.complete(
      http.Response(jsonEncode({'tag_name': 'v1.0.0', 'assets': []}), 200),
    );
    await tester.pumpAndSettle();
  });
}
