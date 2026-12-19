import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/database/database_provider.dart';
import 'package:kawi/features/reader/providers/document_content_provider.dart';
import 'package:kawi/features/reader/services/document_extractor.dart';
import 'package:kawi/features/reader/services/pdf_text_sanitizer.dart';
import 'package:kawi/features/tts/providers/tts_provider.dart';
import 'package:kawi/features/tts/providers/tts_session_provider.dart';
import 'package:kawi/features/tts/services/audio_playback_service.dart';
import 'package:kawi/features/tts/services/tts_text_normalizer.dart';

class _StubAudioPlayer extends Fake implements AudioPlayer {
  final StreamController<void> _completeController =
      StreamController<void>.broadcast();

  @override
  Stream<void> get onPlayerComplete => _completeController.stream;

  @override
  Future<void> play(
    Source source, {
    double? volume,
    double? balance,
    AudioContext? ctx,
    Duration? position,
    PlayerMode? mode,
  }) async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> resume() async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> release() async {}

  @override
  Future<void> dispose() async {
    await _completeController.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('PdfTextSanitizer.sanitizeText', () {
    test('normalizes typographic ligatures and strips control/PUA/zero-width chars while preserving whitespace', () {
      const raw =
          'The \uFB01rst \uFB02ow of o\uFB03ce ba\uFB04e\u00AD was e\uFB00ective.\u0007\u200B\uFEFF\uFFFD\n\nSecond\u00A0line\uE001\u{F0001} ok.';
      final cleaned = PdfTextSanitizer.sanitizeText(raw);
      expect(
        cleaned,
        equals('The first flow of office baffle was effective.\n\nSecond line ok.'),
      );
    });

    test('passes normal English prose through untouched', () {
      const text =
          'It was a bright cold day in April, and the clocks were striking thirteen.\n\nWinston Smith slipped quickly through the glass doors.';
      final result = PdfTextSanitizer.sanitizeForTts(text);
      expect(result.isEntirelyUnreadable, isFalse);
      expect(result.hadGarbledContent, isFalse);
      expect(result.skippedSegmentCount, equals(0));
      expect(result.sanitizedText, equals(text));
    });
  });

  group('PdfTextSanitizer Unicode safety', () {
    test('does not falsely flag accented European languages or Vietnamese', () {
      const samples = [
        'Les élèves étudient à l’école près de la rivière après le déjeuner.',
        'Über die Straße führte eine schöne Brücke für Fußgänger und Kinder.',
        '¿Dónde está la estación? Mañana viajaremos a Córdoba con José.',
        'Zażółć gęślą jaźń i przeczytaj tę książkę przed wieczorem.',
        'Tôi đang đọc một cuốn sách rất hay về lịch sử và văn hóa Việt Nam.',
      ];

      for (final sample in samples) {
        final result = PdfTextSanitizer.sanitizeForTts(sample);
        expect(
          result.isEntirelyUnreadable,
          isFalse,
          reason: 'Should not flag legitimate European/Vietnamese text: $sample',
        );
        expect(result.hadGarbledContent, isFalse);
        expect(result.sanitizedText, equals(sample));
      }
    });

    test('does not falsely flag Japanese, Chinese, Korean, Arabic, or Cyrillic text', () {
      const samples = [
        '吾輩は猫である。名前はまだ無い。どこで生れたかとんと見当がつかぬ。',
        '今天天气很好，我们一起去公园散步吧。',
        '오늘 날씨가 정말 좋습니다. 함께 책을 읽어 봅시다.',
        'كان يا ما كان في قديم الزمان مدينة جميلة على ضفاف النهر.',
        'Однажды в студеную зимнюю пору я из лесу вышел был сильный мороз.',
      ];

      for (final sample in samples) {
        final result = PdfTextSanitizer.sanitizeForTts(sample);
        expect(
          result.isEntirelyUnreadable,
          isFalse,
          reason: 'Should not flag legitimate non-Latin text: $sample',
        );
        expect(result.hadGarbledContent, isFalse);
        expect(result.sanitizedText, equals(sample));
        expect(TtsTextNormalizer.hasAlphanumeric(sample), isTrue);
      }
    });
  });

  group('PdfTextSanitizer garbled/corrupted detection', () {
    test('catches real-world broken-CMap sample mixing Extended Latin with daggers/bullets/symbols', () {
      const brokenCMap = 'ƒ •™‡‹ ‰Š‡‡•‹‘ ǡ•Š‡•ƒ‹†ǡǲ Šƒ†ƒ…Š‹Ž†Š‘‘†ˆ‹‡ †ǡ‘‘Ǥǳ';
      expect(PdfTextSanitizer.isGarbledSegment(brokenCMap), isTrue);

      final result = PdfTextSanitizer.sanitizeForTts(brokenCMap);
      expect(result.isEntirelyUnreadable, isTrue);
      expect(result.hadGarbledContent, isTrue);
      expect(result.sanitizedText, isEmpty);
    });

    test('catches shifted ASCII symbol soup and Windows-1252 extended Latin gibberish', () {
      const shiftedAscii = r'Khoor#zruog$ Wklv#lv#d#eurNHq#SGI#whvw$';
      const win1252Soup = 'ÀÁÂÃÄÅÆÇ ÈÉÊËÌÍÎÏ þÿûü÷øõö ¡¢£¤¥¦§¨©ª';
      const puaControlSoup = '\uE001\uE002\uE003\u0003\u0007\uFFFD\uE010\uE011\uE012\u0004';

      for (final sample in [shiftedAscii, win1252Soup, puaControlSoup]) {
        expect(
          PdfTextSanitizer.isGarbledSegment(sample),
          isTrue,
          reason: 'Should detect garbled sample: $sample',
        );
        final res = PdfTextSanitizer.sanitizeForTts(sample);
        expect(res.isEntirelyUnreadable, isTrue);
        expect(res.sanitizedText, isEmpty);
      }
    });

    test('skips corrupted paragraph while preserving readable English prose', () {
      const mixed =
          'ƒ •™‡‹ ‰Š‡‡•‹‘ ǡ•Š‡•ƒ‹†ǡǲ\n\nThis is a perfectly readable paragraph that should be spoken aloud cleanly.';
      final result = PdfTextSanitizer.sanitizeForTts(mixed);
      expect(result.isEntirelyUnreadable, isFalse);
      expect(result.hadGarbledContent, isTrue);
      expect(result.skippedSegmentCount, equals(1));
      expect(
        result.sanitizedText,
        equals(
          'This is a perfectly readable paragraph that should be spoken aloud cleanly.',
        ),
      );
    });
  });

  group('TtsSessionNotifier consecutive unreadable PDF pages', () {
    test('caps consecutive unreadable pages and stops gracefully without looping', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);

      var extractCalls = 0;
      const brokenCMap = 'ƒ •™‡‹ ‰Š‡‡•‹‘ ǡ•Š‡•ƒ‹†ǡǲ Šƒ†ƒ…Š‹Ž†Š‘‘†ˆ‹‡ †ǡ‘‘Ǥǳ';
      final pdfDoc = DocumentEntry(
        id: 'corrupt-pdf',
        title: 'Corrupt PDF',
        author: 'Test',
        filePath: '/virtual/corrupt.pdf',
        format: 'pdf',
        pageCount: 40,
        addedAt: DateTime(2026),
        isCompleted: false,
        fileSizeBytes: 2048,
      );
      await db.insertOrUpdateDocument(pdfDoc.toCompanion(true));

      final fakeService = AudioPlaybackService(audioPlayer: _StubAudioPlayer());
      addTearDown(fakeService.dispose);

      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          ttsServiceProvider.overrideWithValue(fakeService),
          documentPageContentProvider.overrideWith((ref, arg) async {
            extractCalls++;
            return PageContent(
              pageIndex: arg.pageIndex,
              plainText: brokenCMap,
              words: const [],
            );
          }),
        ],
      );
      addTearDown(container.dispose);

      final notifier = container.read(ttsSessionProvider.notifier);
      final started = await notifier.startSession(
        document: pdfDoc,
        chapterIndex: 0,
        totalChapters: 40,
        preExtractedText: 'Readable opening page.',
      );
      expect(started, isTrue);
      expect(container.read(ttsSessionProvider).isActive, isTrue);

      // Advance past page 0 into 39 consecutive corrupted pages.
      await notifier.advanceToNextChapter();

      expect(
        extractCalls,
        equals(TtsSessionNotifier.maxConsecutiveUnreadableUnits),
      );
      expect(container.read(ttsSessionProvider).isActive, isFalse);
      expect(notifier.isAdvancingChapter, isFalse);
    });
  });
}
