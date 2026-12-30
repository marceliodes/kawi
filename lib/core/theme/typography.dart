import 'package:material_ui/material_ui.dart';

typedef ReaderFontOption = ({
  String family,
  String displayName,
  String subtitle,
});

abstract final class AppTypography {
  static const String readerSerif = 'Literata';
  static const String readerSans = 'Inter';
  static const String readerHighDistinction = 'AtkinsonHyperlegible';
  static const String readerLexend = 'Lexend';
  static const String readerOpenDyslexic = 'OpenDyslexic';

  static const List<ReaderFontOption> readerFontOptions = [
    (family: readerSerif, displayName: 'Literata', subtitle: 'Serif'),
    (family: readerSans, displayName: 'Inter', subtitle: 'Sans'),
    (
      family: readerHighDistinction,
      displayName: 'Atkinson',
      subtitle: 'High legibility',
    ),
    (family: readerLexend, displayName: 'Lexend', subtitle: 'Fluency'),
    (
      family: readerOpenDyslexic,
      displayName: 'OpenDyslexic',
      subtitle: 'Dyslexia-friendly',
    ),
  ];

  static const largeTitle = TextStyle(
    fontSize: 22,
    fontWeight: FontWeight.w700,
    letterSpacing: -0.2,
  );

  static const headline = TextStyle(
    fontSize: 15,
    fontWeight: FontWeight.w600,
    letterSpacing: -0.1,
  );

  static const body = TextStyle(
    fontSize: 13,
    fontWeight: FontWeight.w400,
    letterSpacing: 0,
  );

  static const sectionHeader = TextStyle(
    fontSize: 11,
    fontWeight: FontWeight.w600,
    letterSpacing: 0.4,
  );

  static const micro = TextStyle(fontSize: 11, fontWeight: FontWeight.w500);
}
