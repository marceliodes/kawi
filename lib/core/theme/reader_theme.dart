import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'reader_theme_data.dart';
export 'reader_theme_data.dart';

class ReaderTheme extends InheritedWidget {
  const ReaderTheme({required this.data, required super.child, super.key});

  final ReaderThemeData data;

  static ReaderThemeData of(BuildContext context) {
    final widget = context.dependOnInheritedWidgetOfExactType<ReaderTheme>();
    assert(widget != null, 'No ReaderTheme found in context');
    return widget!.data;
  }

  /// System bar overlay style matching this theme's brightness for Android
  /// 15/16 edge-to-edge and HyperOS 3 (disables forced translucent scrims).
  SystemUiOverlayStyle get systemUiOverlayStyle =>
      systemUiOverlayStyleFor(data);

  static SystemUiOverlayStyle systemUiOverlayStyleFor(ReaderThemeData data) {
    final iconBrightness = data.isDark ? Brightness.light : Brightness.dark;
    return SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: iconBrightness,
      statusBarBrightness: data.isDark ? Brightness.dark : Brightness.light,
      systemStatusBarContrastEnforced: false,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarDividerColor: Colors.transparent,
      systemNavigationBarIconBrightness: iconBrightness,
      systemNavigationBarContrastEnforced: false,
    );
  }

  ThemeData toMaterialTheme() {
    final brightness = data.isDark ? Brightness.dark : Brightness.light;
    final overlayStyle = systemUiOverlayStyle;
    return ThemeData(
      brightness: brightness,
      scaffoldBackgroundColor: data.bgCanvas,
      cardColor: data.bgCard,
      dividerColor: data.borderSubtle,
      appBarTheme: AppBarTheme(
        systemOverlayStyle: overlayStyle,
      ),
      colorScheme: ColorScheme(
        brightness: brightness,
        primary: data.accent,
        onPrimary: data.isDark ? Colors.black : Colors.white,
        secondary: data.accent,
        onSecondary: data.isDark ? Colors.black : Colors.white,
        surface: data.bgCard,
        onSurface: data.textPrimary,
        error: const Color(0xFFDC2626),
        onError: Colors.white,
      ),
    );
  }

  @override
  bool updateShouldNotify(ReaderTheme oldWidget) => data != oldWidget.data;
}
