import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/database/database_provider.dart';
import 'package:kawi/core/theme/typography.dart';
import 'package:kawi/features/reader/models/reader_settings.dart';
import 'package:kawi/features/reader/providers/reader_settings_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late ProviderContainer container;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
  });

  tearDown(() async {
    container.dispose();
    await db.close();
  });

  group('ReaderSettings Model', () {
    test('default values are literary serif Literata and continuous mode', () {
      const settings = ReaderSettings();
      expect(settings.fontFamily, AppTypography.readerSerif);
      expect(settings.fontSize, 18.0);
      expect(settings.lineHeight, 1.6);
      expect(settings.contentMaxWidth, 680.0);
      expect(settings.horizontalPadding, 24.0);
      expect(settings.mode, ReadingMode.continuous);
      expect(settings.textAlignment, ReaderTextAlignment.left);
      expect(settings.isPaginated, isFalse);
      expect(settings.letterSpacing, 0.0);
      expect(settings.wordSpacing, 0.0);
      expect(settings.boldBodyText, isFalse);
      expect(settings.readingFocusMode, isFalse);
      expect(settings.colorblindSafePalette, isFalse);
      expect(settings.reduceTransparency, isFalse);
      expect(settings.ttsHighlightStyle, TtsHighlightStyle.background);
      expect(settings.ttsHighlightStyle.displayName, 'Fill');
    });

    test('toSettingsMap and fromSettingsMap roundtrip correctly', () {
      const original = ReaderSettings(
        fontFamily: AppTypography.readerOpenDyslexic,
        fontSize: 48.0,
        lineHeight: 1.8,
        contentMaxWidth: 720.0,
        horizontalPadding: 32.0,
        letterSpacing: 1.5,
        wordSpacing: 4.0,
        boldBodyText: true,
        readingFocusMode: true,
        colorblindSafePalette: true,
        reduceTransparency: true,
        mode: ReadingMode.paginated,
        textAlignment: ReaderTextAlignment.justify,
        ttsHighlightStyle: TtsHighlightStyle.fillAndUnderline,
      );

      final map = original.toSettingsMap();
      expect(map['reader_text_alignment'], 'justify');
      final restored = ReaderSettings.fromSettingsMap(map);
      expect(restored.textAlignment, ReaderTextAlignment.justify);

      final fallback = ReaderSettings.fromSettingsMap(const {
        'reader_text_alignment': 'unknown_value',
        'reader_tts_highlight_style': 'background',
        'reader_font_size': '120.0',
        'reader_letter_spacing': '9.0',
        'reader_word_spacing': '99.0',
      });
      expect(fallback.textAlignment, ReaderTextAlignment.left);
      expect(fallback.ttsHighlightStyle, TtsHighlightStyle.background);
      expect(fallback.fontSize, ReaderSettings.maxFontSize);
      expect(fallback.letterSpacing, ReaderSettings.maxLetterSpacing);
      expect(fallback.wordSpacing, ReaderSettings.maxWordSpacing);

      expect(restored.fontFamily, AppTypography.readerOpenDyslexic);
      expect(restored.fontSize, 48.0);
      expect(restored.lineHeight, 1.8);
      expect(restored.contentMaxWidth, 720.0);
      expect(restored.horizontalPadding, 32.0);
      expect(restored.letterSpacing, 1.5);
      expect(restored.wordSpacing, 4.0);
      expect(restored.boldBodyText, isTrue);
      expect(restored.readingFocusMode, isTrue);
      expect(restored.colorblindSafePalette, isTrue);
      expect(restored.reduceTransparency, isTrue);
      expect(restored.mode, ReadingMode.paginated);
      expect(restored.isPaginated, isTrue);
      expect(restored.ttsHighlightStyle, TtsHighlightStyle.fillAndUnderline);
    });
  });

  group('ReaderSettingsNotifier Provider', () {
    test('updates state and persists to database', () async {
      final notifier = container.read(readerSettingsProvider.notifier);

      await notifier.setFontFamily(AppTypography.readerLexend);
      await notifier.setFontSize(48.0);
      await notifier.setLineHeight(2.0);
      await notifier.setContentMaxWidth(800.0);
      await notifier.setLetterSpacing(1.2);
      await notifier.setWordSpacing(3.5);
      await notifier.setBoldBodyText(true);
      await notifier.setReadingFocusMode(true);
      await notifier.setColorblindSafePalette(true);
      await notifier.setReduceTransparency(true);
      await notifier.setTtsHighlightStyle(TtsHighlightStyle.fillAndUnderline);
      await notifier.setReadingMode(ReadingMode.paginated);
      await notifier.setTextAlignment(ReaderTextAlignment.justify);

      final current = container.read(readerSettingsProvider);
      expect(current.fontFamily, AppTypography.readerLexend);
      expect(current.fontSize, 48.0);
      expect(current.lineHeight, 2.0);
      expect(current.contentMaxWidth, 800.0);
      expect(current.letterSpacing, 1.2);
      expect(current.wordSpacing, 3.5);
      expect(current.boldBodyText, isTrue);
      expect(current.readingFocusMode, isTrue);
      expect(current.colorblindSafePalette, isTrue);
      expect(current.reduceTransparency, isTrue);
      expect(current.ttsHighlightStyle, TtsHighlightStyle.fillAndUnderline);
      expect(current.mode, ReadingMode.paginated);
      expect(current.textAlignment, ReaderTextAlignment.justify);

      // Verify persistence in SQLite database
      final savedFamily = await db.getSetting('reader_font_family');
      final savedSize = await db.getSetting('reader_font_size');
      final savedMode = await db.getSetting('reader_mode');
      final savedAlign = await db.getSetting('reader_text_alignment');
      final savedLetter = await db.getSetting('reader_letter_spacing');
      final savedWord = await db.getSetting('reader_word_spacing');
      final savedBold = await db.getSetting('reader_bold_body_text');
      final savedFocus = await db.getSetting('reader_focus_mode');
      final savedCb = await db.getSetting('reader_colorblind_safe_palette');
      final savedRt = await db.getSetting('reader_reduce_transparency');
      final savedStyle = await db.getSetting('reader_tts_highlight_style');

      expect(savedFamily, AppTypography.readerLexend);
      expect(savedSize, '48.0');
      expect(savedMode, 'paginated');
      expect(savedAlign, 'justify');
      expect(savedLetter, '1.2');
      expect(savedWord, '3.5');
      expect(savedBold, 'true');
      expect(savedFocus, 'true');
      expect(savedCb, 'true');
      expect(savedRt, 'true');
      expect(savedStyle, 'fillAndUnderline');

      await notifier.reloadFromDatabase();
      final reloaded = container.read(readerSettingsProvider);
      expect(reloaded.textAlignment, ReaderTextAlignment.justify);
      expect(reloaded.boldBodyText, isTrue);
      expect(reloaded.readingFocusMode, isTrue);
      expect(reloaded.colorblindSafePalette, isTrue);
      expect(reloaded.reduceTransparency, isTrue);
      expect(reloaded.ttsHighlightStyle, TtsHighlightStyle.fillAndUnderline);
    });
  });
}
