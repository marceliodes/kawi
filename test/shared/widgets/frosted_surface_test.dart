import 'dart:ui' show ImageFilter;

import 'package:drift/native.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/database/database_provider.dart';
import 'package:kawi/core/theme/reader_theme.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';
import 'package:kawi/features/reader/models/document_models.dart';
import 'package:kawi/features/reader/models/reader_settings.dart';
import 'package:kawi/features/reader/providers/document_content_provider.dart';
import 'package:kawi/features/reader/providers/reader_settings_provider.dart';
import 'package:kawi/features/reader/screens/reader_screen.dart';
import 'package:kawi/shared/widgets/frosted_surface.dart';

class _FixedSettingsNotifier extends ReaderSettingsNotifier {
  _FixedSettingsNotifier(this._initial);
  final ReaderSettings _initial;

  @override
  ReaderSettings build() => _initial;
}

void main() {
  Widget wrapWithTheme({
    required ReaderThemeData theme,
    required Widget child,
    MediaQueryData? mediaQuery,
    ReaderSettings settings = const ReaderSettings(),
  }) {
    final app = ReaderTheme(
      data: theme,
      child: MaterialApp(
        home: Scaffold(body: Center(child: child)),
      ),
    );
    return ProviderScope(
      overrides: [
        readerSettingsProvider.overrideWith(
          () => _FixedSettingsNotifier(settings),
        ),
      ],
      child: mediaQuery != null ? MediaQuery(data: mediaQuery, child: app) : app,
    );
  }

  group('FrostedSurface', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    testWidgets('renders clipped BackdropFilter with cached filter on standard theme', (
      tester,
    ) async {
      final paper = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
      await tester.pumpWidget(
        wrapWithTheme(
          theme: paper,
          child: FrostedSurface(
            borderRadius: BorderRadius.circular(16),
            child: const Text('Frosted'),
          ),
        ),
      );

      final backdropFinder = find.byType(BackdropFilter);
      expect(backdropFinder, findsOneWidget);
      expect(find.byType(ClipRRect), findsOneWidget);

      final firstFilter = tester.widget<BackdropFilter>(backdropFinder).filter;
      expect(firstFilter, isA<ImageFilter>());

      // Rebuild and verify cached ImageFilter instance is reused
      await tester.pumpWidget(
        wrapWithTheme(
          theme: paper,
          child: FrostedSurface(
            borderRadius: BorderRadius.circular(16),
            child: const Text('Frosted 2'),
          ),
        ),
      );
      final secondFilter = tester.widget<BackdropFilter>(backdropFinder).filter;
      expect(identical(firstFilter, secondFilter), isTrue);
    });

    testWidgets('bypasses BackdropFilter on High Contrast theme presets', (
      tester,
    ) async {
      for (final preset in [
        ReaderThemePreset.highContrastLight,
        ReaderThemePreset.highContrastDark,
      ]) {
        final theme = ReaderThemeTokens.fromPreset(preset);
        await tester.pumpWidget(
          wrapWithTheme(
            theme: theme,
            child: FrostedSurface(
              borderRadius: BorderRadius.circular(12),
              child: const Text('Solid'),
            ),
          ),
        );
        expect(find.byType(BackdropFilter), findsNothing);
        final box = tester.widget<DecoratedBox>(
          find
              .descendant(
                of: find.byType(FrostedSurface),
                matching: find.byType(DecoratedBox),
              )
              .first,
        );
        final decoration = box.decoration as BoxDecoration;
        expect(decoration.color?.a, equals(1.0));
      }
    });

    testWidgets('bypasses BackdropFilter when MediaQuery.highContrast is true', (
      tester,
    ) async {
      final paper = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
      await tester.pumpWidget(
        wrapWithTheme(
          theme: paper,
          mediaQuery: const MediaQueryData(highContrast: true),
          child: const FrostedSurface(child: Text('OS High Contrast')),
        ),
      );
      expect(find.byType(BackdropFilter), findsNothing);
    });

    testWidgets('bypasses BackdropFilter when reduceTransparency is enabled', (
      tester,
    ) async {
      final dark = ReaderThemeTokens.fromPreset(ReaderThemePreset.cupertinoDark);
      await tester.pumpWidget(
        wrapWithTheme(
          theme: dark,
          settings: const ReaderSettings(reduceTransparency: true),
          child: const FrostedSurface(child: Text('Opaque')),
        ),
      );
      expect(find.byType(BackdropFilter), findsNothing);
    });

    testWidgets('bypasses BackdropFilter when suspendBlur is true', (
      tester,
    ) async {
      final dark = ReaderThemeTokens.fromPreset(ReaderThemePreset.cupertinoDark);
      await tester.pumpWidget(
        wrapWithTheme(
          theme: dark,
          child: const FrostedSurface(
            suspendBlur: true,
            child: Text('Suspended'),
          ),
        ),
      );
      expect(find.byType(BackdropFilter), findsNothing);
    });

    testWidgets('ReaderScreen unmounts BackdropFilter after chrome fade-out', (
      tester,
    ) async {
      final doc = DocumentEntry(
        id: 'frost-doc-1',
        filePath: '/test/frost.epub',
        title: 'Frosted Test Book',
        author: 'Tester',
        format: 'epub',
        pageCount: 1,
        addedAt: DateTime(2026),
        isCompleted: false,
        fileSizeBytes: 1024,
      );

      final theme = ReaderThemeTokens.fromPreset(ReaderThemePreset.paper);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            documentTocProvider.overrideWith((ref, path) async => const []),
            documentChapterNodesProvider.overrideWith(
              (ref, params) async => const [
                ParagraphNode([TextSegment('Chapter body text for frost test.')]),
              ],
            ),
            epubChapterCountProvider.overrideWith((ref, path) async => 1),
            epubChapterWeightsProvider.overrideWith((ref, path) async => [100]),
            documentChapterTitleProvider.overrideWith(
              (ref, params) async => 'Chapter 1',
            ),
          ],
          child: ReaderTheme(
            data: theme,
            child: MaterialApp(home: ReaderScreen(document: doc)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Chrome visible initially -> BackdropFilter mounted
      expect(find.byType(BackdropFilter), findsWidgets);

      // Tap center of canvas to hide reader chrome
      await tester.tapAt(const Offset(400, 300));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pumpAndSettle(const Duration(milliseconds: 300));

      // After fade-out completes, BackdropFilter is completely unmounted
      expect(find.byType(BackdropFilter), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 10));
    });
  });
}
