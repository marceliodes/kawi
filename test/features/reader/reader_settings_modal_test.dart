import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/database/database_provider.dart';
import 'package:kawi/core/theme/reader_theme.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';
import 'package:kawi/core/theme/theme_provider.dart';
import 'package:kawi/core/theme/typography.dart';
import 'package:kawi/core/utils/app_info_service.dart';
import 'package:kawi/features/library/services/backup_coordinator.dart';
import 'package:kawi/features/reader/models/document_models.dart';
import 'package:kawi/features/reader/models/reader_settings.dart';
import 'package:kawi/features/reader/providers/document_content_provider.dart';
import 'package:kawi/features/reader/providers/reader_settings_provider.dart';
import 'package:kawi/features/reader/screens/reader_screen.dart';
import 'package:kawi/features/reader/services/document_extractor.dart';
import 'package:kawi/features/reader/widgets/reader_canvas.dart';
import 'package:kawi/shared/widgets/settings_modal.dart';
import 'package:kawi/features/tts/models/tts_models.dart';
import 'package:kawi/features/tts/providers/tts_provider.dart';
import 'package:kawi/features/tts/providers/voice_manager_provider.dart';
import 'package:kawi/features/tts/screens/voice_manager_screen.dart';

class _MockVoiceManagerNotifier extends VoiceManagerNotifier {
  @override
  VoiceManagerState build() {
    const mockVoice = TtsVoiceModel(
      id: 'mock-kokoro',
      name: 'Default (af)',
      engineType: TtsEngineType.kokoro,
      isInstalled: true,
    );
    return const VoiceManagerState(voices: [mockVoice], activeVoice: mockVoice);
  }
}

class _TrackingVoiceManagerNotifier extends VoiceManagerNotifier {
  _TrackingVoiceManagerNotifier(this._initialState);

  final VoiceManagerState _initialState;
  int selectVoiceCalls = 0;

  @override
  VoiceManagerState build() => _initialState;

  @override
  Future<void> refresh({bool showLoading = true}) async {}

  @override
  void selectVoice(TtsVoiceModel voice, {bool initializeImmediately = false}) {
    selectVoiceCalls += 1;
    super.selectVoice(voice, initializeImmediately: initializeImmediately);
  }
}

class _TestReaderSettingsNotifier extends ReaderSettingsNotifier {
  _TestReaderSettingsNotifier(this._initial);
  final ReaderSettings _initial;
  @override
  ReaderSettings build() => _initial;
}

final sampleToc = [
  const TocEntry(title: 'Chapter 1', pageIndex: 0),
  const TocEntry(title: 'Chapter 2', pageIndex: 1),
  const TocEntry(title: 'Chapter 3', pageIndex: 2),
];

final epubChunks = List.generate(
  3,
  (i) => PageChunk(
    pageIndexInChapter: i,
    chapterIndex: 0,
    startParagraphIndex: i,
    startCharOffset: 0,
    endParagraphIndex: i,
    endCharOffset: 30,
    nodes: [
      ParagraphNode([TextSegment('EPUB Page ${i + 1} content text.')]),
    ],
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late DocumentEntry testDoc;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    testDoc = DocumentEntry(
      id: 'test-doc-1',
      filePath: '/test/path/book.epub',
      title: 'Test Book',
      author: 'Author',
      format: 'epub',
      pageCount: 3,
      addedAt: DateTime.now(),
      isCompleted: false,
      fileSizeBytes: 4096,
    );
  });

  tearDown(() async {
    await db.close();
  });

  Widget createTestApp({
    required ProviderContainer container,
    SettingsTab initialTab = SettingsTab.display,
    VoidCallback? onToggleTts,
  }) {
    final themeData = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
    return UncontrolledProviderScope(
      container: container,
      child: ReaderTheme(
        data: themeData,
        child: MaterialApp(
          home: Scaffold(
            body: SettingsModal(
              initialTab: initialTab,
              onToggleTts: onToggleTts,
            ),
          ),
        ),
      ),
    );
  }

  Widget createReaderApp({required ProviderContainer container}) {
    final themeData = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
    return UncontrolledProviderScope(
      container: container,
      child: ReaderTheme(
        data: themeData,
        child: MaterialApp(
          theme: ThemeData(scaffoldBackgroundColor: themeData.bgCanvas),
          home: ReaderScreen(document: testDoc),
        ),
      ),
    );
  }

  group('SettingsModal Unit & Widget Tests', () {
    testWidgets('renders Display and Audio segmented tabs', (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(createTestApp(container: container));
      await tester.pumpAndSettle();

      expect(find.text('Settings'), findsOneWidget);
      expect(find.text('Display'), findsOneWidget);
      expect(find.text('Audio'), findsOneWidget);
      expect(find.text('Data'), findsOneWidget);
      expect(find.text('About'), findsOneWidget);

      // Default Display tab is selected
      expect(find.text('THEME'), findsOneWidget);
      expect(find.text('LAYOUT MODE'), findsOneWidget);
      expect(find.text('TYPEFACE'), findsOneWidget);
      expect(find.text('Font Size'), findsOneWidget);
      expect(find.text('Line Spacing'), findsOneWidget);
      expect(find.text('Paragraph Spacing'), findsOneWidget);
      expect(find.text('Column Width'), findsOneWidget);
      expect(find.text('Horizontal Margin'), findsOneWidget);
    });

    testWidgets('updates typeface and layout mode on Display tab', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(createTestApp(container: container));
      await tester.pumpAndSettle();

      // Change typeface to Inter
      await tester.ensureVisible(find.text('Inter'));
      await tester.tap(find.text('Inter'));
      await tester.pumpAndSettle();
      expect(
        container.read(readerSettingsProvider).fontFamily,
        AppTypography.readerSans,
      );

      // Change layout mode to Paginated
      await tester.ensureVisible(find.text('Paginated'));
      await tester.tap(find.text('Paginated'));
      await tester.pumpAndSettle();
      expect(
        container.read(readerSettingsProvider).mode,
        ReadingMode.paginated,
      );
    });

    testWidgets('updates theme preset on Display tab', (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(createTestApp(container: container));
      await tester.pumpAndSettle();

      // Tap Gruvbox Light preset
      await tester.tap(find.text(ReaderThemePreset.gruvboxLight.displayName));
      await tester.pumpAndSettle();

      expect(
        container.read(themePresetProvider),
        ReaderThemePreset.gruvboxLight,
      );
    });

    testWidgets(
      'switching to Audio tab displays TTS controls and updates settings',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            voiceManagerProvider.overrideWith(_MockVoiceManagerNotifier.new),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(createTestApp(container: container));
        await tester.pumpAndSettle();

        // Tap Audio tab
        await tester.tap(find.text('Audio'));
        await tester.pumpAndSettle();

        expect(find.text('VOICE ENGINE & MODEL'), findsOneWidget);
        expect(find.text('AUDIO PLAYBACK CONTROLS'), findsOneWidget);
        expect(find.text('SPEECH HIGHLIGHT & NAVIGATION'), findsOneWidget);
        expect(find.text('Speech Rate'), findsOneWidget);
        expect(find.text('Voice Pitch'), findsOneWidget);
        expect(find.text('Highlight Style'), findsOneWidget);
        expect(find.text('Auto-Advance Pages'), findsOneWidget);

        // Switch highlight style to Underline
        await tester.ensureVisible(find.text('Underline'));
        await tester.tap(find.text('Underline'));
        await tester.pumpAndSettle();

        expect(
          container.read(readerSettingsProvider).ttsHighlightStyle,
          TtsHighlightStyle.underline,
        );

        // Toggle Auto-Advance switch
        await tester.ensureVisible(find.byType(Switch));
        await tester.tap(find.byType(Switch));
        await tester.pumpAndSettle();

        expect(container.read(readerSettingsProvider).ttsAutoAdvance, isFalse);
      },
    );

    testWidgets('pressing Escape key dismisses modal dialog immediately', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final themeData = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: ReaderTheme(
            data: themeData,
            child: MaterialApp(
              home: Builder(
                builder: (context) => Scaffold(
                  body: ElevatedButton(
                    onPressed: () => SettingsModal.show(context),
                    child: const Text('Open Modal'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Open modal
      await tester.tap(find.text('Open Modal'));
      await tester.pumpAndSettle();

      expect(find.byType(SettingsModal), findsOneWidget);

      // Press Escape
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      expect(find.byType(SettingsModal), findsNothing);
    });

    testWidgets('closing modal via Esc restores focus back to reader canvas', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          hasInstalledTtsModelsProvider.overrideWithValue(true),
          documentTocProvider(testDoc.filePath)
              .overrideWith((ref) => Future.value(sampleToc)),
          chapterPagesProvider.overrideWith((ref, arg) async => epubChunks),
          documentChapterNodesProvider.overrideWith(
            (ref, arg) async => epubChunks.map((p) => p.nodes.first).toList(),
          ),
          readerSettingsProvider.overrideWith(
            () => _TestReaderSettingsNotifier(
              const ReaderSettings(
                mode: ReadingMode.paginated,
                fontSize: 16.0,
                lineHeight: 1.5,
              ),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(createReaderApp(container: container));
      await tester.pumpAndSettle();

      expect(find.text('Page 1 of 3'), findsOneWidget);

      // Open Settings via top app bar button
      final settingsButton = find.byTooltip('Settings');
      expect(settingsButton, findsOneWidget);
      await tester.tap(settingsButton);
      await tester.pumpAndSettle();

      expect(find.byType(SettingsModal), findsOneWidget);

      // Close modal with Escape
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      expect(find.byType(SettingsModal), findsNothing);

      // ReaderCanvas state should now have focus restored
      final canvasState = tester.state<ReaderCanvasState>(
        find.byType(ReaderCanvas),
      );
      expect(canvasState.focusNode.hasFocus, isTrue);

      // Keyboard navigation (Right Arrow) should work immediately without clicking
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();

      // Advance to Page 2
      expect(find.text('Page 2 of 3'), findsOneWidget);
    });

    testWidgets('renders 4-segment header cleanly on narrow mobile viewport', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(createTestApp(container: container));
      await tester.pumpAndSettle();

      expect(find.text('Settings'), findsOneWidget);
      expect(find.text('Display'), findsOneWidget);
      expect(find.text('Audio'), findsOneWidget);
      expect(find.text('Data'), findsOneWidget);
      expect(find.text('About'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'Audio Speech Rate and Voice Pitch sliders update state without an active book',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            voiceManagerProvider.overrideWith(_MockVoiceManagerNotifier.new),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          createTestApp(container: container, initialTab: SettingsTab.audio),
        );
        await tester.pumpAndSettle();

        final sliders = find.byType(Slider);
        expect(sliders, findsNWidgets(2));

        // Drag Speech Rate slider (index 0) and Voice Pitch slider (index 1)
        await tester.drag(sliders.at(0), const Offset(80, 0));
        await tester.pumpAndSettle();
        expect(container.read(ttsStateProvider).speechRate, greaterThan(1.0));

        await tester.drag(sliders.at(1), const Offset(80, 0));
        await tester.pumpAndSettle();
        expect(container.read(ttsStateProvider).pitch, greaterThan(1.0));
      },
    );

    testWidgets(
      'About tab shows hero metadata, links, expandable/copyable diagnostics, and license attributions',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        String? copiedClipboard;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              copiedClipboard = (call.arguments as Map)['text'] as String?;
            }
            return null;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          );
        });

        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            voiceManagerProvider.overrideWith(_MockVoiceManagerNotifier.new),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(createTestApp(container: container));
        await tester.pumpAndSettle();

        await tester.tap(find.text('About'));
        await tester.pumpAndSettle();

        // Hero header
        expect(find.text('Kawi'), findsOneWidget);
        expect(
          find.text(KawiAppInfo.fallback().displayVersion),
          findsOneWidget,
        );
        expect(
          find.text('Modern e-book reader with offline, natural TTS.'),
          findsOneWidget,
        );
        expect(
          find.text('Created by Marcelio D. Adivio'),
          findsOneWidget,
        );

        // 2x2 Links grid
        expect(find.text('Website'), findsOneWidget);
        expect(find.text('Source Code'), findsOneWidget);
        expect(find.text('FAQ'), findsOneWidget);
        expect(find.text('Report an Issue'), findsOneWidget);

        // Verify tapping FAQ launches https://kawi.marcelio.web.id/faq externally
        final launchedCalls = <MethodCall>[];
        const urlLauncherChannel = MethodChannel('plugins.flutter.io/url_launcher');
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          urlLauncherChannel,
          (call) async {
            launchedCalls.add(call);
            if (call.method == 'canLaunch') return true;
            if (call.method == 'launch' || call.method == 'launchUrl') {
              return true;
            }
            return null;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            urlLauncherChannel,
            null,
          );
        });

        await tester.tap(find.text('FAQ'));
        await tester.pumpAndSettle();

        expect(
          launchedCalls.any(
            (call) =>
                (call.method == 'launch' || call.method == 'launchUrl') &&
                call.arguments is Map &&
                (call.arguments as Map)['url'] == 'https://kawi.marcelio.web.id/faq',
          ),
          isTrue,
        );

        // Diagnostics expand & copy
        expect(find.textContaining('id.web.marcelio.kawi'), findsNothing);
        await tester.tap(find.byTooltip('Show details'));
        await tester.pumpAndSettle();

        expect(find.textContaining('id.web.marcelio.kawi'), findsOneWidget);
        expect(
          find.textContaining('TTS Installed Voices: Kokoro (1 style)'),
          findsOneWidget,
        );

        await tester.ensureVisible(find.text('Copy Debug Info + Logs'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Copy Debug Info + Logs'));
        await tester.pump();
        expect(copiedClipboard, isNotNull);
        expect(copiedClipboard, contains('App ID: id.web.marcelio.kawi'));
        expect(copiedClipboard, contains('TTS Engine: Kokoro Neural'));
        expect(copiedClipboard, contains('TTS Voice: Default (af)'));
        expect(copiedClipboard, contains('TTS Acceleration Mode: Auto'));
        expect(copiedClipboard, contains('TTS Execution Provider:'));
        expect(copiedClipboard, contains('TTS Blacklisted EPs: None'));
        expect(copiedClipboard, contains('Theme: Paper'));
        expect(copiedClipboard, contains('<summary>Recent Logs (0 lines)</summary>'));
        expect(find.text('Copied'), findsOneWidget);

        // Wait out 2s copy feedback timer cleanly
        await tester.pump(const Duration(seconds: 3));

        // License & Attributions dialog
        await tester.ensureVisible(find.text('License & Attributions'));
        await tester.tap(find.text('License & Attributions'));
        await tester.pumpAndSettle();

        expect(
          find.text('GNU Affero General Public License v3.0'),
          findsOneWidget,
        );
        expect(find.text('ONNX Runtime'), findsOneWidget);
        expect(find.text('Piper TTS'), findsOneWidget);
        expect(find.text('Kokoro'), findsOneWidget);
        expect(
          find.text(
            'Literata, Inter, Atkinson Hyperlegible, Lexend, OpenDyslexic',
          ),
          findsOneWidget,
        );

        // Open Flutter's built-in LicensePage
        await tester.ensureVisible(find.text('View Package Licenses'));
        await tester.tap(find.text('View Package Licenses'));
        await tester.pumpAndSettle();

        expect(find.byType(LicensePage), findsOneWidget);
      },
    );

    testWidgets(
      'Data tab exports backup JSON, rejects invalid JSON, and confirms/applies valid restore',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        await db.insertOrUpdateDocument(
          DocumentsCompanion.insert(
            id: 'hash-1',
            title: 'Meditations',
            author: const Value('Marcus Aurelius'),
            filePath: '/sandbox/meditations.epub',
            format: 'epub',
            pageCount: const Value(150),
            addedAt: DateTime.utc(2026),
          ),
        );

        String? savedFileName;
        Uint8List? savedBytes;
        PickedBackupFile? nextPick;

        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            saveBackupFileProvider.overrideWithValue(({
              required String fileName,
              required Uint8List bytes,
              String? dialogTitle,
            }) async {
              savedFileName = fileName;
              savedBytes = bytes;
              return Uri.parse('content://com.android.externalstorage/document/$fileName');
            }),
            pickBackupFileProvider.overrideWithValue(({String? dialogTitle}) async {
              return nextPick;
            }),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          createTestApp(container: container, initialTab: SettingsTab.data),
        );
        await tester.pumpAndSettle();

        expect(find.text('LIBRARY DATA'), findsOneWidget);
        expect(find.text('BACKUP & RESTORE'), findsOneWidget);

        // 1. Export Backup
        await tester.tap(find.byKey(const Key('export_backup_button')));
        await tester.pumpAndSettle();

        expect(savedFileName, startsWith('kawi-backup-'));
        expect(savedFileName, endsWith('.json'));
        expect(savedBytes, isNotNull);
        expect(
          find.textContaining('Backup exported to $savedFileName'),
          findsOneWidget,
        );

        // 2. Restore invalid JSON -> shows error banner without mutating DB
        nextPick = PickedBackupFile(
          name: 'broken.json',
          bytes: Uint8List.fromList(utf8.encode('{bad json')),
        );
        await tester.tap(find.byKey(const Key('restore_backup_button')));
        await tester.pumpAndSettle();

        expect(find.text('Invalid backup file'), findsOneWidget);

        // 3. Restore valid JSON -> shows confirmation dialog, then applies merge
        final validBackup = jsonEncode({
          'schemaVersion': 1,
          'app': 'kawi',
          'exportedAt': '2026-03-01T10:00:00Z',
          'books': [
            {
              'contentHash': 'hash-1',
              'title': 'Meditations',
              'author': 'Marcus Aurelius',
              'format': 'epub',
              'fileName': 'meditations.epub',
              'pageCount': 150,
              'addedAt': '2026-01-01T00:00:00Z',
              'isCompleted': false,
            },
            {
              'contentHash': 'hash-missing',
              'title': 'Missing Book',
              'format': 'pdf',
              'fileName': 'missing.pdf',
              'pageCount': 20,
              'addedAt': '2026-01-01T00:00:00Z',
              'isCompleted': false,
            },
          ],
          'shelves': [
            {
              'id': 'shelf-stoic',
              'name': 'Stoicism',
              'createdAt': '2026-01-01T00:00:00Z',
            },
          ],
          'bookShelves': [
            {'bookHash': 'hash-1', 'shelfId': 'shelf-stoic'},
          ],
          'readingProgress': [
            {
              'bookHash': 'hash-1',
              'lastPage': 42,
              'lastSentenceIndex': 0,
              'lastScrollOffset': 0.0,
              'progress': 0.28,
              'isCompleted': false,
              'updatedAt': '2026-03-01T10:00:00Z',
            },
          ],
          'bookmarks': [],
          'highlights': [],
          'preferences': {'reader_font_size': '21.0'},
        });
        nextPick = PickedBackupFile(
          name: 'kawi-backup-2026-03-01.json',
          bytes: Uint8List.fromList(utf8.encode(validBackup)),
        );

        await tester.tap(find.byKey(const Key('restore_backup_button')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.text('Restore Backup?'), findsOneWidget);
        expect(find.textContaining('1 shelves'), findsOneWidget);
        expect(find.textContaining('1 reading progress entries'), findsOneWidget);

        await tester.tap(find.text('Restore Backup'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(
          find.text('Backup restored from kawi-backup-2026-03-01.json'),
          findsOneWidget,
        );
        expect(
          find.textContaining('Matched 1 book (1 by hash, 0 by metadata)'),
          findsOneWidget,
        );
        expect(
          find.textContaining('1 unmatched book skipped'),
          findsOneWidget,
        );
        expect((await db.getProgressForDocument('hash-1'))?.lastReadPageIndex, 42);
        expect((await db.getAllShelves()).length, 1);
      },
    );

    testWidgets('shows Left/Justify toggle when showTextAlignment is true and hides it when false', (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final themeData = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: ReaderTheme(
            data: themeData,
            child: const MaterialApp(
              home: Scaffold(body: SettingsModal()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('TEXT ALIGNMENT'), findsOneWidget);
      expect(find.text('Left'), findsOneWidget);
      expect(find.text('Justify'), findsOneWidget);
      expect(
        container.read(readerSettingsProvider).textAlignment,
        ReaderTextAlignment.left,
      );

      await tester.tap(find.text('Justify'));
      await tester.pumpAndSettle();
      expect(
        container.read(readerSettingsProvider).textAlignment,
        ReaderTextAlignment.justify,
      );

      // Re-render with showTextAlignment: false (fixed-layout documents)
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: ReaderTheme(
            data: themeData,
            child: const MaterialApp(
              home: Scaffold(body: SettingsModal(showTextAlignment: false)),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('TEXT ALIGNMENT'), findsNothing);
      expect(find.text('Justify'), findsNothing);
    });

    testWidgets(
      'PDF Text Reflow toggle is removed from SettingsModal on mobile viewport',
      (tester) async {
        tester.view.physicalSize = const Size(360, 780);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        final themeData = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
        final container = ProviderContainer(
          overrides: [databaseProvider.overrideWithValue(db)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: ReaderTheme(
              data: themeData,
              child: const MaterialApp(
                home: Scaffold(
                  body: SettingsModal(
                    showTextAlignment: false,
                    activeFilePath: '/test/sample.pdf',
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('PDF VIEW'), findsNothing);
        expect(find.text('Text Reflow'), findsNothing);
      },
    );

    testWidgets(
      'isolates Display tab viewport with opaque RepaintBoundary, inner Material, and stable ScrollController on scroll + mouse hover',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 620);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        final themeData = ReaderThemeTokens.fromPreset(
          ReaderThemePreset.gruvboxDark,
        );
        final container = ProviderContainer(
          overrides: [databaseProvider.overrideWithValue(db)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: ReaderTheme(
              data: themeData,
              child: const MaterialApp(
                home: Scaffold(body: SettingsModal()),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Standard dark theme uses a single frosted BackdropFilter surface
        expect(find.byType(BackdropFilter), findsOneWidget);

        // Dialog delegates background & clipping to FrostedSurface without saveLayer
        final dialog = tester.widget<Dialog>(find.byType(Dialog));
        expect(dialog.backgroundColor, Colors.transparent);
        expect(dialog.surfaceTintColor, Colors.transparent);
        expect(dialog.clipBehavior, isNot(Clip.antiAliasWithSaveLayer));

        // Scrollable viewport is wrapped in a RepaintBoundary and uses a transparent inner Material
        final scrollFinder = find.byType(SingleChildScrollView);
        expect(scrollFinder, findsOneWidget);
        final scrollView = tester.widget<SingleChildScrollView>(scrollFinder);
        expect(scrollView.clipBehavior, Clip.hardEdge);
        expect(scrollView.controller, isNotNull);
        final initialController = scrollView.controller!;

        expect(
          find.ancestor(
            of: scrollFinder,
            matching: find.byType(RepaintBoundary),
          ),
          findsWidgets,
        );
        final innerMaterials = tester
            .widgetList<Material>(
              find.descendant(of: scrollFinder, matching: find.byType(Material)),
            )
            .where((m) => m.type == MaterialType.transparency);
        expect(innerMaterials, isNotEmpty);

        // Scroll Display tab down and sweep a mouse pointer over controls
        expect(initialController.hasClients, isTrue);
        expect(initialController.position.maxScrollExtent, greaterThan(0));
        initialController.jumpTo(120);
        await tester.pumpAndSettle();
        expect(initialController.offset, closeTo(120, 0.5));

        await tester.ensureVisible(find.text('Font Size'));
        await tester.pumpAndSettle();
        final scrollOffsetAfterEnsure = initialController.offset;

        final gesture = await tester.createGesture(
          kind: PointerDeviceKind.mouse,
        );
        await gesture.addPointer(location: Offset.zero);
        addTearDown(gesture.removePointer);

        await gesture.moveTo(tester.getCenter(find.text('Font Size')));
        await tester.pump();
        await gesture.moveTo(tester.getCenter(find.text('Line Spacing')));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final afterScrollView = tester.widget<SingleChildScrollView>(
          scrollFinder,
        );
        expect(afterScrollView.controller, same(initialController));
        expect(initialController.offset, closeTo(scrollOffsetAfterEnsure, 0.5));
      },
    );

    testWidgets(
      'Audio tab deduplicates Kokoro Neural top dropdown, toggles Speaker Style visibility, preserves last Kokoro style, and ignores same-selection no-ops',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        const kokoroDefault = TtsVoiceModel(
          id: 'kokoro-default',
          name: 'Kokoro - Default (af)',
          engineType: TtsEngineType.kokoro,
          voiceStyle: 'Default',
          isInstalled: true,
        );
        const kokoroBella = TtsVoiceModel(
          id: 'kokoro-bella',
          name: 'Kokoro - Bella (af_bella)',
          engineType: TtsEngineType.kokoro,
          voiceStyle: 'Bella',
          isInstalled: true,
        );
        const piperLessac = TtsVoiceModel(
          id: 'piper-en_US-lessac-medium',
          name: 'Piper - Lessac',
          engineType: TtsEngineType.piper,
          isInstalled: true,
        );
        const piperAlba = TtsVoiceModel(
          id: 'piper-en_GB-alba-medium',
          name: 'Piper - Alba',
          engineType: TtsEngineType.piper,
          locale: 'en-GB',
          isInstalled: true,
        );

        late _TrackingVoiceManagerNotifier trackingNotifier;
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            voiceManagerProvider.overrideWith(() {
              trackingNotifier = _TrackingVoiceManagerNotifier(
                const VoiceManagerState(
                  voices: [kokoroDefault, kokoroBella, piperLessac, piperAlba],
                  activeVoice: kokoroDefault,
                ),
              );
              return trackingNotifier;
            }),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          createTestApp(container: container, initialTab: SettingsTab.audio),
        );
        await tester.pumpAndSettle();

        // Top dropdown shows 'Kokoro Neural' cleanly with NO parenthesized speaker name
        expect(find.text('Kokoro Neural'), findsOneWidget);
        expect(find.textContaining('Kokoro Neural ('), findsNothing);

        // Secondary dropdown ('Speaker Style:') is visible and strips 'Kokoro - ' prefix
        expect(find.text('Speaker Style:'), findsOneWidget);
        expect(find.text('Default (af)'), findsOneWidget);
        expect(find.text('Kokoro - Default (af)'), findsNothing);

        // Re-selecting already-active 'Kokoro Neural' in top dropdown is a no-op
        final dropdowns = find.byType(DropdownButton<String>);
        expect(dropdowns, findsNWidgets(2));
        await tester.tap(dropdowns.at(0));
        await tester.pumpAndSettle();
        // Menu has exactly ONE 'Kokoro Neural' option (plus selected button text = 2 widgets total)
        expect(find.text('Kokoro Neural'), findsNWidgets(2));
        expect(find.text('Piper - Lessac (en-US)'), findsWidgets);
        expect(find.text('Piper - Alba (en-GB)'), findsWidgets);
        await tester.tap(find.text('Kokoro Neural').last);
        await tester.pumpAndSettle();
        expect(trackingNotifier.selectVoiceCalls, 0);

        // Re-selecting already-active 'Default (af)' in Speaker Style dropdown is a no-op
        await tester.tap(find.byType(DropdownButton<String>).at(1));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Default (af)').last);
        await tester.pumpAndSettle();
        expect(trackingNotifier.selectVoiceCalls, 0);

        // Pick 'Bella (af_bella)' in Speaker Style dropdown
        await tester.tap(find.byType(DropdownButton<String>).at(1));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Bella (af_bella)').last);
        await tester.pumpAndSettle();

        expect(trackingNotifier.selectVoiceCalls, 1);
        expect(container.read(voiceManagerProvider).activeVoice?.id, 'kokoro-bella');
        expect(container.read(ttsStateProvider).activeVoice?.id, 'kokoro-bella');
        // Top dropdown still displays clean 'Kokoro Neural' without speaker duplication
        expect(find.text('Kokoro Neural'), findsOneWidget);
        expect(find.textContaining('Kokoro Neural ('), findsNothing);
        expect(find.text('Bella (af_bella)'), findsOneWidget);

        // Switch top dropdown to 'Piper - Lessac (en-US)' -> hides Speaker Style row
        await tester.tap(find.byType(DropdownButton<String>).at(0));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Piper - Lessac (en-US)').last);
        await tester.pumpAndSettle();

        expect(trackingNotifier.selectVoiceCalls, 2);
        expect(
          container.read(voiceManagerProvider).activeVoice?.id,
          'piper-en_US-lessac-medium',
        );
        expect(
          container.read(ttsStateProvider).activeVoice?.id,
          'piper-en_US-lessac-medium',
        );
        expect(find.text('Speaker Style:'), findsNothing);
        expect(find.byType(DropdownButton<String>), findsOneWidget);

        // Re-selecting already-active 'Piper - Lessac (en-US)' is a no-op
        await tester.tap(find.byType(DropdownButton<String>).first);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Piper - Lessac (en-US)').last);
        await tester.pumpAndSettle();
        expect(trackingNotifier.selectVoiceCalls, 2);

        // Switching back to 'Kokoro Neural' restores last-used 'kokoro-bella' style
        await tester.tap(find.byType(DropdownButton<String>).first);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Kokoro Neural').last);
        await tester.pumpAndSettle();

        expect(trackingNotifier.selectVoiceCalls, 3);
        expect(container.read(voiceManagerProvider).activeVoice?.id, 'kokoro-bella');
        expect(find.text('Speaker Style:'), findsOneWidget);
        expect(find.text('Bella (af_bella)'), findsOneWidget);

        // Manage/download models icon button next to top dropdown remains intact
        expect(find.byTooltip('Open Voice Manager'), findsOneWidget);
        await tester.tap(find.byTooltip('Open Voice Manager'));
        await tester.pumpAndSettle();
        expect(find.byType(VoiceManagerScreen), findsOneWidget);
      },
    );

    testWidgets(
      'Audio tab defaults to af (kokoro-default) when switching from Piper to Kokoro Neural with no prior Kokoro speaker selected',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        const kokoroBella = TtsVoiceModel(
          id: 'kokoro-bella',
          name: 'Kokoro - Bella (af_bella)',
          engineType: TtsEngineType.kokoro,
          voiceStyle: 'Bella',
          isInstalled: true,
        );
        const kokoroDefault = TtsVoiceModel(
          id: 'kokoro-default',
          name: 'Kokoro - Default (af)',
          engineType: TtsEngineType.kokoro,
          voiceStyle: 'Default',
          isInstalled: true,
        );
        const piperLessac = TtsVoiceModel(
          id: 'piper-en_US-lessac-medium',
          name: 'Piper - Lessac',
          engineType: TtsEngineType.piper,
          isInstalled: true,
        );

        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            voiceManagerProvider.overrideWith(
              () => _TrackingVoiceManagerNotifier(
                const VoiceManagerState(
                  // Put kokoroBella before kokoroDefault to ensure fallback picks af explicitly
                  voices: [kokoroBella, kokoroDefault, piperLessac],
                  activeVoice: piperLessac,
                ),
              ),
            ),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          createTestApp(container: container, initialTab: SettingsTab.audio),
        );
        await tester.pumpAndSettle();

        expect(find.text('Speaker Style:'), findsNothing);
        expect(find.text('Piper - Lessac (en-US)'), findsOneWidget);

        await tester.tap(find.byType(DropdownButton<String>).first);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Kokoro Neural').last);
        await tester.pumpAndSettle();

        expect(
          container.read(voiceManagerProvider).activeVoice?.id,
          'kokoro-default',
        );
        expect(find.text('Kokoro Neural'), findsOneWidget);
        expect(find.text('Speaker Style:'), findsOneWidget);
        expect(find.text('Default (af)'), findsOneWidget);
      },
    );
  });
}
