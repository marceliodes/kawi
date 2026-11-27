import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/theme_provider.dart';
import 'package:kawi/features/library/providers/library_provider.dart';
import 'package:kawi/main.dart';
import 'package:kawi/shared/widgets/settings_modal.dart';

void main() {
  testWidgets('KawiApp renders library empty state', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          documentsStreamProvider.overrideWith(
            (ref) => Stream.value(<DocumentEntry>[]),
          ),
          shelvesStreamProvider.overrideWith((ref) => Stream.value(<Shelf>[])),
        ],
        child: const KawiApp(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Your library is empty'), findsOneWidget);
    expect(find.text('Import Document'), findsOneWidget);
  });

  testWidgets(
    'Library Settings button opens unified Settings dialog and updates theme preset',
    (tester) async {
      final container = ProviderContainer(
        overrides: [
          documentsStreamProvider.overrideWith(
            (ref) => Stream.value(<DocumentEntry>[]),
          ),
          shelvesStreamProvider.overrideWith((ref) => Stream.value(<Shelf>[])),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(container: container, child: const KawiApp()),
      );
      await tester.pumpAndSettle();

      // Find and tap the unified Settings button on the Library app bar
      final settingsButton = find.byTooltip('Settings');
      expect(settingsButton, findsOneWidget);
      await tester.tap(settingsButton);
      await tester.pumpAndSettle();

      expect(find.byType(SettingsModal), findsOneWidget);
      expect(find.text('Settings'), findsOneWidget);
      expect(find.text('Display'), findsOneWidget);
      expect(find.text('Audio'), findsOneWidget);
      expect(find.text('About'), findsOneWidget);

      // Verify all 6 curated themes are listed in the Display tab
      expect(find.text('Paper'), findsOneWidget);
      expect(find.text('Cupertino Light'), findsOneWidget);
      expect(find.text('Gruvbox Light'), findsOneWidget);
      expect(find.text('Gruvbox Dark'), findsOneWidget);
      expect(find.text('Cupertino Dark'), findsOneWidget);
      expect(find.text('OLED Black'), findsOneWidget);

      // Select OLED Black
      await tester.tap(find.text('OLED Black'));
      await tester.pumpAndSettle();

      expect(container.read(themePresetProvider), ReaderThemePreset.oledBlack);
    },
  );
}
