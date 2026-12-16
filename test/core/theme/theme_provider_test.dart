import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/database/database_provider.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/theme_provider.dart';

void main() {
  group('ThemePresetNotifier persistence', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    test('setPreset persists theme and hydrates on restart', () async {
      final container1 = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container1.dispose);

      expect(container1.read(themePresetProvider), ReaderThemePreset.paper);

      container1
          .read(themePresetProvider.notifier)
          .setPreset(ReaderThemePreset.gruvboxDark);

      final stored = await db
          .watchSetting(themePresetSettingKey)
          .firstWhere((v) => v == ReaderThemePreset.gruvboxDark.name)
          .timeout(const Duration(seconds: 5));
      expect(stored, ReaderThemePreset.gruvboxDark.name);

      // Simulate fresh app startup with the same persisted database.
      final container2 = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container2.dispose);

      container2.read(themePresetProvider);
      await container2.read(themePresetProvider.notifier).loadFromDatabase();

      expect(
        container2.read(themePresetProvider),
        ReaderThemePreset.gruvboxDark,
      );
    });

    test('cycleNext persists each cycled theme preset', () async {
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);

      container.read(themePresetProvider.notifier).cycleNext();
      final stored = await db
          .watchSetting(themePresetSettingKey)
          .firstWhere((v) => v == ReaderThemePreset.cupertinoLight.name)
          .timeout(const Duration(seconds: 5));

      expect(
        container.read(themePresetProvider),
        ReaderThemePreset.cupertinoLight,
      );
      expect(stored, ReaderThemePreset.cupertinoLight.name);
    });
  });
}
