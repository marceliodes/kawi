/// Result of sanitizing extracted PDF text before sending it to TTS.
class PdfSanitizationResult {
  const PdfSanitizationResult({
    required this.sanitizedText,
    required this.hadGarbledContent,
    required this.isEntirelyUnreadable,
    required this.skippedSegmentCount,
  });

  /// Cleaned text containing only readable paragraphs/sentences ready for TTS.
  final String sanitizedText;

  /// Whether at least one garbled/corrupted segment was detected and skipped.
  final bool hadGarbledContent;

  /// Whether non-empty input contained no readable text (entire page corrupted).
  final bool isEntirelyUnreadable;

  /// Number of paragraphs or sentences skipped due to corrupted encoding.
  final int skippedSegmentCount;
}

/// Cleans MuPDF-extracted PDF text layers and detects broken ToUnicode CMap /
/// shifted-glyph gibberish before it reaches Kokoro or Piper TTS.
///
/// All heuristics are Unicode-safe so legitimate accented European prose and
/// non-Latin scripts (Japanese, Chinese, Korean, Arabic, Cyrillic, etc.) pass
/// through untouched.
abstract final class PdfTextSanitizer {
  static const Map<int, String> _ligatures = {
    0xFB00: 'ff', // ﬀ
    0xFB01: 'fi', // ﬁ
    0xFB02: 'fl', // ﬂ
    0xFB03: 'ffi', // ﬃ
    0xFB04: 'ffl', // ﬄ
    0xFB05: 'st', // ﬅ
    0xFB06: 'st', // ﬆ
  };

  /// Rare symbols/punctuation commonly produced by shifted Windows-1252 /
  /// broken ToUnicode CMaps (daggers, bullets, trademark, angle quotes, etc.).
  static const Set<int> _shiftedWin1252Artifacts = {
    0x00A1, // ¡
    0x00A2, // ¢
    0x00A3, // £
    0x00A4, // ¤
    0x00A5, // ¥
    0x00A6, // ¦
    0x00A7, // §
    0x00A8, // ¨
    0x00AC, // ¬
    0x00B1, // ±
    0x00B6, // ¶
    0x00B8, // ¸
    0x00D7, // ×
    0x00F7, // ÷
    0x0192, // ƒ (Latin small f with hook — very common in shifted CMaps)
    0x02C6, // ˆ (modifier circumflex)
    0x02DC, // ˜ (small tilde)
    0x2020, // † (dagger)
    0x2021, // ‡ (double dagger)
    0x2022, // • (bullet)
    0x2030, // ‰ (per mille)
    0x2039, // ‹ (single left angle quote)
    0x203A, // › (single right angle quote)
    0x2122, // ™ (trademark)
  };

  static final RegExp _unicodeLetterRegex = RegExp(r'\p{L}', unicode: true);
  static final RegExp _unicodeNumberRegex = RegExp(r'\p{N}', unicode: true);
  static final RegExp _unicodeSymbolRegex = RegExp(r'\p{S}', unicode: true);
  static final RegExp _latinLetterRegex = RegExp(
    r'\p{Script=Latin}',
    unicode: true,
  );
  static final RegExp _combiningMarkRegex = RegExp(r'\p{Mn}', unicode: true);
  static final RegExp _embeddedSymbolInWordRegex = RegExp(
    r'[A-Za-z][#$%&*+<=>@^_`|~]|[#$%&*+<=>@^_`|~][A-Za-z]',
  );
  static final RegExp _paragraphBreakRegex = RegExp(r'(?:\r?\n){2,}');
  static final RegExp _sentenceBoundaryRegex = RegExp(
    r'''(?<!\b(?:Mr|Mrs|Ms|Dr|Prof|Sr|Jr|vs|etc|e\.g|i\.e)\.["'”’]?)(?<=[.!?]["'”’]?)\s+''',
  );
  static final RegExp _horizontalWhitespaceRegex = RegExp(r'[ \t]+');

  static bool _isControlOrCorruptedRune(int r) {
    // Preserve normal whitespace: tab (0x09), LF (0x0A), CR (0x0D)
    if (r == 0x09 || r == 0x0A || r == 0x0D) return false;
    // C0 controls, DEL, C1 controls
    if (r <= 0x1F || (r >= 0x7F && r <= 0x9F)) return true;
    // Replacement character
    if (r == 0xFFFD) return true;
    // BMP PUA and Supplementary PUA-A / PUA-B
    if ((r >= 0xE000 && r <= 0xF8FF) || (r >= 0xF0000 && r <= 0x10FFFD)) {
      return true;
    }
    return false;
  }

  static bool _isInvisibleFormattingRune(int r) {
    if (r == 0x00AD) return true; // soft hyphen
    if (r >= 0x200B && r <= 0x200F) return true; // zero-width / bidi marks
    if (r >= 0x202A && r <= 0x202E) return true; // bidi embedding/override
    if (r >= 0x2060 && r <= 0x206F) return true; // word joiner / invisible ops
    if (r == 0xFEFF) return true; // BOM / ZWNBSP
    return false;
  }

  static bool _isWhitespaceRune(int r) {
    return r == 0x20 ||
        r == 0x09 ||
        r == 0x0A ||
        r == 0x0D ||
        r == 0x00A0 ||
        r == 0x3000;
  }

  static bool _isExtendedLatinLetter(int r) {
    return (r >= 0x00C0 && r <= 0x024F) || (r >= 0x1E00 && r <= 0x1EFF);
  }

  /// Strips non-printable control characters, zero-width formatting chars,
  /// soft hyphens, `U+FFFD` replacement characters, and Unicode PUA glyphs,
  /// while normalizing typographic ligatures and preserving normal whitespace.
  static String sanitizeText(String raw) {
    if (raw.isEmpty) return raw;
    final out = StringBuffer();
    for (final rune in raw.runes) {
      final ligature = _ligatures[rune];
      if (ligature != null) {
        out.write(ligature);
        continue;
      }
      if (rune == 0x00A0) {
        out.write(' ');
        continue;
      }
      if (_isControlOrCorruptedRune(rune) || _isInvisibleFormattingRune(rune)) {
        continue;
      }
      out.writeCharCode(rune);
    }
    return out
        .toString()
        .replaceAll(_horizontalWhitespaceRegex, ' ');
  }

  /// Returns `true` if [raw] (or its cleaned form [cleaned]) looks severely
  /// garbled or corrupted (e.g., broken ToUnicode CMap, shifted glyphs, control/
  /// PUA soup, or excessive symbol soup).
  ///
  /// Legitimate accented European text and non-Latin scripts return `false`.
  static bool isGarbledSegment(String raw, [String? cleaned]) {
    if (raw.trim().isEmpty) return false;

    // 1. Check raw text for high ratio of control, PUA, or replacement chars.
    var rawNonWs = 0;
    var corruptedCount = 0;
    for (final r in raw.runes) {
      if (_isWhitespaceRune(r)) continue;
      rawNonWs++;
      if (_isControlOrCorruptedRune(r)) {
        corruptedCount++;
      }
    }
    if (rawNonWs >= 6 && corruptedCount / rawNonWs >= 0.20) {
      return true;
    }

    final text = (cleaned ?? sanitizeText(raw)).trim();
    if (text.isEmpty) {
      return corruptedCount > 0;
    }

    var cleanNonWs = 0;
    var letterOrNumCount = 0;
    var symbolCount = 0;
    var latinCount = 0;
    var extendedLatinCount = 0;
    var win1252ArtifactCount = 0;
    var combiningCount = 0;
    var maxCombiningStreak = 0;
    var currentCombiningStreak = 0;

    for (final r in text.runes) {
      if (_isWhitespaceRune(r)) {
        currentCombiningStreak = 0;
        continue;
      }
      cleanNonWs++;

      final ch = String.fromCharCode(r);
      if (_shiftedWin1252Artifacts.contains(r)) {
        win1252ArtifactCount++;
      }

      if (_combiningMarkRegex.hasMatch(ch)) {
        combiningCount++;
        currentCombiningStreak++;
        if (currentCombiningStreak > maxCombiningStreak) {
          maxCombiningStreak = currentCombiningStreak;
        }
        continue;
      }
      currentCombiningStreak = 0;

      final isLetter = _unicodeLetterRegex.hasMatch(ch);
      final isNumber = !isLetter && _unicodeNumberRegex.hasMatch(ch);
      if (isLetter || isNumber) {
        letterOrNumCount++;
        if (isLetter && _latinLetterRegex.hasMatch(ch)) {
          latinCount++;
          if (_isExtendedLatinLetter(r)) {
            extendedLatinCount++;
          }
        }
      } else if (_unicodeSymbolRegex.hasMatch(ch)) {
        symbolCount++;
      }
    }

    if (cleanNonWs == 0) {
      return corruptedCount > 0;
    }

    // 2. Symbol / non-letter soup (Unicode-safe: CJK, Kana, Hangul, Arabic,
    // Cyrillic, etc. all match \p{L} and naturally pass).
    if (cleanNonWs >= 8) {
      if (letterOrNumCount / cleanNonWs < 0.45) {
        return true;
      }
      if (symbolCount / cleanNonWs >= 0.25) {
        return true;
      }
    }

    // 3. Embedded symbol soup inside words (small-offset shifted ASCII such as
    // "Khoor#zruog$" or "Wklv#lv#d#whvw").
    final tokens = text
        .split(RegExp(r'\s+'))
        .where((t) => t.isNotEmpty)
        .toList(growable: false);
    if (tokens.length >= 2) {
      var embeddedSymbolTokens = 0;
      for (final token in tokens) {
        if (_embeddedSymbolInWordRegex.hasMatch(token)) {
          embeddedSymbolTokens++;
        }
      }
      if (embeddedSymbolTokens / tokens.length >= 0.30) {
        return true;
      }
    }

    // 4. Shifted Windows-1252 / Latin-Extended + dagger/bullet/symbol gibberish.
    // Guarded to predominantly Latin/artifact text so non-Latin scripts are
    // never falsely flagged.
    final totalLetters = letterOrNumCount;
    final isPredominantlyLatin =
        totalLetters == 0 || (latinCount / totalLetters) >= 0.80;

    if (isPredominantlyLatin) {
      if (latinCount >= 8 && (extendedLatinCount / latinCount) >= 0.60) {
        return true;
      }
      if (win1252ArtifactCount >= 2 &&
          cleanNonWs >= 6 &&
          (win1252ArtifactCount / cleanNonWs) >= 0.10) {
        return true;
      }
    }

    // 5. Extreme stacked combining diacritics (broken glyph layering).
    if (maxCombiningStreak >= 3) {
      return true;
    }
    final baseCount = cleanNonWs - combiningCount;
    if (baseCount >= 6 && combiningCount / baseCount > 0.35) {
      return true;
    }

    return false;
  }

  /// Cleans an extracted PDF page and skips any corrupted paragraphs/sentences
  /// so TTS never stalls or speaks gibberish.
  static PdfSanitizationResult sanitizeForTts(String rawPageText) {
    final trimmedRaw = rawPageText.trim();
    if (trimmedRaw.isEmpty) {
      return const PdfSanitizationResult(
        sanitizedText: '',
        hadGarbledContent: false,
        isEntirelyUnreadable: false,
        skippedSegmentCount: 0,
      );
    }

    // Process paragraph-by-paragraph and sentence-by-sentence so isolated
    // corrupted headers/equations are skipped while readable prose is kept.
    // If every segment is corrupted, returns isEntirelyUnreadable = true.
    final rawParagraphs = trimmedRaw.split(_paragraphBreakRegex);
    final keptParagraphs = <String>[];
    var skippedCount = 0;

    for (final rawPara in rawParagraphs) {
      final pTrim = rawPara.trim();
      if (pTrim.isEmpty) continue;

      final cleanedPara = sanitizeText(pTrim).trim();
      if (!isGarbledSegment(pTrim, cleanedPara)) {
        if (cleanedPara.isNotEmpty) {
          keptParagraphs.add(cleanedPara);
        }
        continue;
      }

      // Paragraph failed as a whole — try salvaging clean sentences inside it.
      final sentences = pTrim.split(_sentenceBoundaryRegex);
      if (sentences.length <= 1) {
        skippedCount++;
        continue;
      }

      final keptSentences = <String>[];
      for (final rawSent in sentences) {
        final sTrim = rawSent.trim();
        if (sTrim.isEmpty) continue;
        final cleanedSent = sanitizeText(sTrim).trim();
        if (cleanedSent.isEmpty || isGarbledSegment(sTrim, cleanedSent)) {
          skippedCount++;
          continue;
        }
        keptSentences.add(cleanedSent);
      }

      if (keptSentences.isNotEmpty) {
        keptParagraphs.add(keptSentences.join(' '));
      }
    }

    final resultText = keptParagraphs.join('\n\n').trim();
    final entirelyUnreadable = resultText.isEmpty && skippedCount > 0;
    return PdfSanitizationResult(
      sanitizedText: resultText,
      hadGarbledContent: skippedCount > 0,
      isEntirelyUnreadable: entirelyUnreadable,
      skippedSegmentCount: skippedCount,
    );
  }
}
