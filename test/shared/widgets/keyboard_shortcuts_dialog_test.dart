import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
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
import 'package:kawi/features/reader/widgets/reader_canvas.dart';
import 'package:kawi/features/tts/providers/voice_manager_provider.dart';
import 'package:kawi/shared/widgets/about_tab.dart';
import 'package:kawi/shared/widgets/keyboard_shortcuts_dialog.dart';
import 'package:phosphoricons_flutter/phosphoricons_flutter.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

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

Widget _buildAboutHarness() {
  const appInfo = KawiAppInfo(
    appName: 'Kawi',
    appId: KawiAppInfo.defaultAppId,
    version: '1.0.0',
    buildNumber: '1',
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
    ],
    child: ReaderTheme(
      data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
      child: MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: AboutTab(updateService: updateService),
          ),
        ),
      ),
    ),
  );
}

Future<void> _sendQuestionMarkKey(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.slash);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
}

void main() {
  group('KeyboardShortcutsDialog', () {
    testWidgets('renders all audited categories on desktop and closes on Esc', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      try {
        await tester.pumpWidget(
          ReaderTheme(
            data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
            child: MaterialApp(
              home: Builder(
                builder: (context) => Scaffold(
                  body: Center(
                    child: ElevatedButton(
                      onPressed: () => KeyboardShortcutsDialog.show(context),
                      child: const Text('Open'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();

        expect(find.byType(KeyboardShortcutsDialog), findsOneWidget);
        expect(find.text('Keyboard Shortcuts'), findsOneWidget);
        expect(find.text('READING NAVIGATION'), findsOneWidget);
        expect(find.text('SEARCH'), findsOneWidget);
        expect(find.text('TEXT-TO-SPEECH'), findsOneWidget);
        expect(find.text('PDF ZOOM (ORIGINAL LAYOUT)'), findsOneWidget);
        expect(find.text('LIBRARY & GENERAL'), findsOneWidget);
        expect(find.text('Next page / Scroll down'), findsOneWidget);
        expect(find.text('Previous page / Scroll up'), findsOneWidget);
        expect(find.text('Ctrl'), findsWidgets);
        expect(find.text('⏯'), findsNothing);
        expect(
          find.byWidgetPredicate(
            (widget) =>
                widget is PhosphorIcon &&
                widget.icon == PhosphorIconsLight.playPause,
          ),
          findsOneWidget,
        );

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();

        expect(find.byType(KeyboardShortcutsDialog), findsNothing);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('uses Command symbol on macOS', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        await tester.pumpWidget(
          ReaderTheme(
            data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
            child: const MaterialApp(
              home: Scaffold(body: KeyboardShortcutsDialog()),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('⌘'), findsWidgets);
        expect(find.text('Ctrl'), findsNothing);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });

  group('AboutTab Keyboard Shortcuts entry point', () {
    testWidgets('is visible on desktop and opens KeyboardShortcutsDialog', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      try {
        await tester.pumpWidget(_buildAboutHarness());
        await tester.pumpAndSettle();

        final rowFinder = find.text('Keyboard Shortcuts');
        expect(rowFinder, findsOneWidget);

        await tester.tap(rowFinder);
        await tester.pumpAndSettle();

        expect(find.byType(KeyboardShortcutsDialog), findsOneWidget);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('is hidden on Android', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        await tester.pumpWidget(_buildAboutHarness());
        await tester.pumpAndSettle();

        expect(find.text('Keyboard Shortcuts'), findsNothing);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('is hidden on iOS', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        await tester.pumpWidget(_buildAboutHarness());
        await tester.pumpAndSettle();

        expect(find.text('Keyboard Shortcuts'), findsNothing);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });

  group('? shortcut trigger', () {
    testWidgets(
      'opens dialog on desktop when no text field is focused',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        try {
          await tester.pumpWidget(
            ReaderTheme(
              data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
              child: MaterialApp(
                home: Builder(
                  builder: (context) => Focus(
                    autofocus: true,
                    onKeyEvent: (_, event) =>
                        handleKeyboardShortcutsTrigger(context, event),
                    child: const Scaffold(body: SizedBox.expand()),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          await _sendQuestionMarkKey(tester);
          await tester.pumpAndSettle();
          expect(find.byType(KeyboardShortcutsDialog), findsOneWidget);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'ignores ? shortcut when TextField has focus',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        try {
          await tester.pumpWidget(
            ReaderTheme(
              data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
              child: MaterialApp(
                home: Builder(
                  builder: (context) => Focus(
                    onKeyEvent: (_, event) =>
                        handleKeyboardShortcutsTrigger(context, event),
                    child: const Scaffold(
                      body: TextField(autofocus: true),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          await _sendQuestionMarkKey(tester);
          await tester.pumpAndSettle();
          expect(find.byType(KeyboardShortcutsDialog), findsNothing);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets('does not open dialog on mobile', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        await tester.pumpWidget(
          ReaderTheme(
            data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
            child: MaterialApp(
              home: Builder(
                builder: (context) => Focus(
                  autofocus: true,
                  onKeyEvent: (_, event) =>
                      handleKeyboardShortcutsTrigger(context, event),
                  child: const Scaffold(body: SizedBox.expand()),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _sendQuestionMarkKey(tester);
        await tester.pumpAndSettle();
        expect(find.byType(KeyboardShortcutsDialog), findsNothing);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });

  group('Continuous mode navigation key safety', () {
    testWidgets(
      'navigation keys do not throw or touch PageController in PDF Continuous mode',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        try {
          final scrollController = ScrollController();
          final pageController = PageController();
          final itemScrollController = ItemScrollController();
          final itemPositionsListener = ItemPositionsListener.create();
          addTearDown(() {
            scrollController.dispose();
            pageController.dispose();
          });

          await tester.pumpWidget(
            ProviderScope(
              child: ReaderTheme(
                data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
                child: MaterialApp(
                  home: Scaffold(
                    body: ReaderCanvas(
                      documentId: 'pdf-continuous',
                      filePath: '/tmp/nonexistent.pdf',
                      pageCount: 5,
                      settings: const ReaderSettings(),
                      initialPageIndex: 0,
                      initialScrollOffset: 0,
                      scrollController: scrollController,
                      itemScrollController: itemScrollController,
                      itemPositionsListener: itemPositionsListener,
                      pageController: pageController,
                      onPageChanged: (_, _) {},
                      onToggleChrome: () {},
                      isReflowable: false,
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();

          for (final key in [
            LogicalKeyboardKey.arrowRight,
            LogicalKeyboardKey.arrowDown,
            LogicalKeyboardKey.pageDown,
            LogicalKeyboardKey.space,
            LogicalKeyboardKey.arrowLeft,
            LogicalKeyboardKey.arrowUp,
            LogicalKeyboardKey.pageUp,
            LogicalKeyboardKey.home,
            LogicalKeyboardKey.end,
          ]) {
            await tester.sendKeyEvent(key);
            await tester.pump();
          }

          // Verify PageController remained unattached and no exception occurred.
          expect(pageController.hasClients, isFalse);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  });
}
