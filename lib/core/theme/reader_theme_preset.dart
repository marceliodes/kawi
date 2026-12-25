enum ReaderThemePreset {
  paper,
  cupertinoLight,
  gruvboxLight,
  gruvboxDark,
  cupertinoDark,
  oledBlack,
  highContrastLight,
  highContrastDark;

  bool get isDark => switch (this) {
    paper || cupertinoLight || gruvboxLight || highContrastLight => false,
    gruvboxDark || cupertinoDark || oledBlack || highContrastDark => true,
  };

  bool get isHighContrast => switch (this) {
    highContrastLight || highContrastDark => true,
    _ => false,
  };

  String get displayName => switch (this) {
    paper => 'Paper',
    cupertinoLight => 'Cupertino Light',
    gruvboxLight => 'Gruvbox Light',
    gruvboxDark => 'Gruvbox Dark',
    cupertinoDark => 'Cupertino Dark',
    oledBlack => 'OLED Black',
    highContrastLight => 'High Contrast Light',
    highContrastDark => 'High Contrast Dark',
  };
}
