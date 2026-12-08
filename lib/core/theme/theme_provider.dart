import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../database/database_provider.dart';
import 'reader_theme_preset.dart';

const String themePresetSettingKey = 'reader_theme_preset';

final themePresetProvider =
    NotifierProvider<ThemePresetNotifier, ReaderThemePreset>(
      ThemePresetNotifier.new,
    );

class ThemePresetNotifier extends Notifier<ReaderThemePreset> {
  bool _userModified = false;

  @override
  ReaderThemePreset build() {
    _userModified = false;
    loadFromDatabase();
    return ReaderThemePreset.paper;
  }

  /// Hydrates the persisted [ReaderThemePreset] from `app_settings`.
  Future<void> loadFromDatabase({bool force = false}) async {
    try {
      final db = ref.read(databaseProvider);
      final saved = await db.getSetting(themePresetSettingKey);
      if (!ref.mounted || (!force && _userModified) || saved == null) return;
      final parsed = ReaderThemePreset.values
          .where((preset) => preset.name == saved)
          .firstOrNull;
      if (parsed != null) {
        if (force) _userModified = false;
        state = parsed;
      }
    } catch (_) {
      // Fallback to default if loading fails or during in-memory tests.
    }
  }

  void setPreset(ReaderThemePreset preset) {
    _userModified = true;
    state = preset;
    _persist(preset);
  }

  void cycleNext() {
    _userModified = true;
    const values = ReaderThemePreset.values;
    final nextIndex = (state.index + 1) % values.length;
    final nextPreset = values[nextIndex];
    state = nextPreset;
    _persist(nextPreset);
  }

  Future<void> _persist(ReaderThemePreset preset) async {
    try {
      final db = ref.read(databaseProvider);
      await db.setSetting(themePresetSettingKey, preset.name);
    } catch (e) {
      debugPrint('Failed to persist theme preset: $e');
    }
  }
}
