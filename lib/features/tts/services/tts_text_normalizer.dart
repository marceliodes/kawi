import '../../reader/models/reading_anchor.dart';
import '../models/tts_models.dart';

/// Preprocessing and sentence tokenization utility for TTS.
///
/// Normalizes paragraph whitespace, eliminates mid-sentence splits from EPUB line wraps,
/// preserves dialog quotes and attribution tags, and resolves all-caps acronym confusion
/// (e.g. converting chapter opener "IT WAS THE MORNING" or words like "IT", "US" to phonetic casing).
class TtsTextNormalizer {
  const TtsTextNormalizer._();

  /// Common English pronouns, prepositions, articles, and chapter keywords that
  /// TTS phonemizers commonly misinterpret as acronyms (e.g. spelling out "I. T." or "U. S.").
  static const Set<String> commonWordsToNormalize = {
    // English pronouns, prepositions, articles:
    'IT',
    'US',
    'IN',
    'ON',
    'AT',
    'THE',
    'A',
    'AN',
    'HE',
    'SHE',
    'WE',
    'ME',
    'MY',
    // Additional common pronouns, prepositions, articles, verbs:
    'HIM',
    'HER',
    'HIS',
    'THEY',
    'THEM',
    'THEIR',
    'THEIRS',
    'ITS',
    "IT'S",
    'IT’S',
    'OUR',
    'OURS',
    'YOU', 'YOUR', 'YOURS', 'WHO', 'WHOM', 'WHOSE', 'WHICH', 'WHAT',
    'OF',
    'TO',
    'FOR',
    'WITH',
    'FROM',
    'BY',
    'AS',
    'INTO',
    'ONTO',
    'UPON',
    'ABOUT',
    'IS', 'AM', 'ARE', 'WAS', 'WERE', 'BE', 'BEEN', 'BEING',
    'HAVE',
    'HAS',
    'HAD',
    'DO',
    'DOES',
    'DID',
    'WILL',
    'WOULD',
    'SHALL',
    'SHOULD',
    'CAN', 'COULD', 'MAY', 'MIGHT', 'MUST',
    'AND', 'BUT', 'OR', 'NOR', 'SO', 'YET', 'IF', 'THEN', 'THAN',
    'THIS', 'THAT', 'THESE', 'THOSE', 'THERE', 'HERE',
    'ONCE', 'NOW', 'ONE', 'TWO', 'ALL', 'ANY', 'SOME', 'EVERY',
    'WHEN', 'WHERE', 'WHY', 'HOW', 'NOT', 'NO', 'YES',
    'CHAPTER',
    'PROLOGUE',
    'EPILOGUE',
    'INTERLUDE',
    'ACT',
    'SCENE',
    'PART',
    'BOOK',
  };

  /// Well-known all-caps acronyms and initialisms that SHOULD be preserved as-is.
  static const Set<String> recognizedAbbreviations = {
    'USA',
    'USAF',
    'UK',
    'EU',
    'UN',
    'NATO',
    'NASA',
    'FBI',
    'CIA',
    'NSA',
    'IRS',
    'ID',
    'AI',
    'UI',
    'UX',
    'CPU',
    'GPU',
    'RAM',
    'ROM',
    'OS',
    'PDF',
    'HTML',
    'XML',
    'API',
    'SDK',
    'URL',
    'URI',
    'HTTP',
    'HTTPS',
    'FTP',
    'SSH',
    'SQL',
    'VIP',
    'TV',
    'DVD',
    'CD',
    'PC',
    'DJ',
    'MC',
    'OK',
    'KO',
    'CEO',
    'CTO',
    'CFO',
    'COO',
    'CIO',
    'VP',
    'PR',
    'HR',
    'AM',
    'PM',
    'BC',
    'AD',
    'BCE',
    'CE',
    'DNA',
    'RNA',
    'COVID',
    'AIDS',
    'HIV',
    'RPG',
    'NPC',
    'XP',
    'HP',
    'MP',
    'I',
    'II',
    'III',
    'IV',
    'V',
    'VI',
    'VII',
    'VIII',
    'IX',
    'X',
    'XI',
    'XII',
  };

  /// Filters out image placeholder tags and raw HTML tags:
  /// - Strips image placeholders like [image] or [image:1] or [image:cover.jpg]
  /// - Strips raw HTML tags like <p>, </span>, etc.
  /// - Strips residual orphan brackets like [] or [ ]
  static String filterPlaceholdersAndTags(String text) {
    if (text.isEmpty) return text;
    var result = text.replaceAll(
      RegExp(r'\[image[^\]]*\]', caseSensitive: false),
      '',
    );
    result = result.replaceAll(RegExp(r'<[^>]*>'), '');
    result = result.replaceAll(RegExp(r'\[\s*\]'), '');
    return result;
  }

  static final RegExp _unicodeAlphanumericRegex = RegExp(
    r'[\p{L}\p{N}]',
    unicode: true,
  );

  /// Checks if a string contains any Unicode letter or number character.
  static bool hasAlphanumeric(String text) {
    return _unicodeAlphanumericRegex.hasMatch(text);
  }

  /// Normalizes whitespace in an individual sentence or chunk:
  /// - Strips image placeholders, HTML tags, orphan brackets
  /// - Collapses any sequence of whitespace to a single space
  /// - Trims leading and trailing whitespace
  static String normalizeSentenceWhitespace(String text) {
    var result = filterPlaceholdersAndTags(text);
    result = result.replaceAll(RegExp(r'\s+'), ' ').trim();
    return result;
  }

  /// Completely flattens soft line wraps within paragraphs and removes image/HTML artifacts:
  /// - Step A: Removes image placeholders and HTML artifacts
  /// - Step B: Replaces soft line breaks (single \n surrounded by text) with a single space.
  ///   Does NOT touch double newlines (\n\n) which represent paragraph breaks.
  /// - Step C: Collapses consecutive whitespace/tabs into a single space and trims.
  static String flattenSoftLineBreaks(String rawText) {
    if (rawText.isEmpty) return rawText;

    // A. Strip image tokens and tags
    String cleaned = rawText
        .replaceAll(RegExp(r'\[image[^\]]*\]', caseSensitive: false), '')
        .replaceAll(RegExp(r'<[^>]*>'), '')
        .replaceAll(RegExp(r'\[\s*\]'), '');

    // Reattach closing quotes/brackets wrapped onto a new line to preceding terminal punctuation
    cleaned = cleaned.replaceAllMapped(
      RegExp(
        r"""([.!?…])[ \t]*(?:\r?\n(?!\r?\n)[ \t]*|[ \t]+)(["'”’»\)\]]+)""",
      ),
      (m) => '${m[1]}${m[2]}',
    );

    // B. Normalize Windows/Mac line endings to \n
    cleaned = cleaned.replaceAll('\r\n', '\n').replaceAll('\r', '\n');

    // C. Split into paragraphs by double-newlines
    final paragraphs = cleaned.split(RegExp(r'\n{2,}'));

    // D. In each paragraph, replace every single \n with a space and collapse whitespace
    final flattenedParagraphs = paragraphs
        .map((p) {
          return p
              .replaceAll('\n', ' ')
              .replaceAll(RegExp(r'[ \t]+'), ' ')
              .trim();
        })
        .where((p) => p.isNotEmpty);

    // E. Rejoin paragraphs with double newlines
    return flattenedParagraphs.join('\n\n');
  }

  /// Splits text into sanitized sentence strings according to literary typography rules:
  /// 1. Flattens soft line wraps within paragraphs while preserving double newlines (\n\n).
  /// 2. Splits ONLY on true terminal punctuation (. ! ?) followed by whitespace/quotes,
  ///    OR on true paragraph breaks (\n\n).
  /// 3. Discards orphan punctuation tokens without alphanumeric characters.
  static List<String> extractSanitizedSentenceList(String rawText) {
    final text = flattenSoftLineBreaks(rawText);
    if (text.isEmpty) return const [];

    final sentenceRegex = RegExp(
      r'''(?<!\b(?:Mr|Mrs|Ms|Dr|Prof|Sr|Jr|vs|etc|e\.g|i\.e)\.["'”’]?)(?<=[.!?]["'”’]?)\s+(?=[A-Z0-9“"‘'])|(?:\r?\n){2,}''',
    );

    return text
        .split(sentenceRegex)
        .map((s) => s.replaceFirst(RegExp(r'''^[”’»\)\]]+\s*'''), '').trim())
        .where((s) => s.isNotEmpty && hasAlphanumeric(s))
        .toList();
  }

  /// Normalizes whitespace inside paragraphs before sentence tokenization:
  /// - Strips image markers and HTML tags.
  /// - Standardizes CRLF and CR to LF.
  /// - Standardizes paragraph breaks (\n\n+) to clean '\n\n'.
  /// - Replaces isolated single newlines surrounded by text with a single space ' ',
  ///   preventing hard line breaks in EPUBs from breaking sentences mid-clause.
  /// - Preserves double newlines (\n\n) as paragraph boundaries.
  static String normalizeParagraphWhitespace(String text) {
    return flattenSoftLineBreaks(text);
  }

  /// Normalizes all-caps words to avoid TTS acronym confusion (e.g. "IT" pronounced "I. T."):
  /// - Detects all-caps leading words common in chapter openers (e.g. "IT WAS THE MORNING", "CHAPTER 1", "THE", "HE", "SHE", "IT").
  /// - Converts all-caps common English pronouns/prepositions/articles (IT, US, IN, ON, AT, THE, A, AN, HE, SHE, WE, ME, MY)
  ///   to sentence-case (at start of sentence) or lowercase (elsewhere), unless recognized as abbreviations (e.g. USA, FBI, ID).
  static String normalizeAllCaps(String text) {
    if (text.isEmpty) return text;

    // Fast check: if string contains no uppercase ASCII characters, return as-is
    if (!text.contains(RegExp(r'[A-Z]'))) return text;

    // Extract word tokens matching non-whitespace runs
    final matches = RegExp(r'\S+').allMatches(text).toList();
    if (matches.isEmpty) return text;

    final tokens = <_TokenMatch>[];
    for (final m in matches) {
      final tokenStr = m.group(0)!;
      final parsed = _parseToken(tokenStr, m.start, m.end);
      tokens.add(parsed);
    }

    // Identify run of all-caps leading words (chapter openers like "IT WAS THE MORNING", "CHAPTER 1")
    var leadingRunEnd = 0;
    while (leadingRunEnd < tokens.length) {
      final t = tokens[leadingRunEnd];
      if (t.isAllCaps || (leadingRunEnd > 0 && t.isDigit)) {
        leadingRunEnd++;
      } else {
        break;
      }
    }

    final buffer = StringBuffer();
    var lastIdx = 0;

    for (var i = 0; i < tokens.length; i++) {
      final t = tokens[i];
      // Append non-word text (whitespace) between previous token and current
      buffer.write(text.substring(lastIdx, t.start));

      String newCore = t.core;
      if (!t.isDigit &&
          t.core.isNotEmpty &&
          !recognizedAbbreviations.contains(t.core)) {
        if (leadingRunEnd >= 2 && i < leadingRunEnd) {
          // Multi-token leading all-caps run (e.g. "IT WAS THE MORNING", "CHAPTER 1")
          if (i == 0) {
            newCore = _toTitleCase(t.core);
          } else {
            newCore = t.core.toLowerCase();
          }
        } else if (i == 0 &&
            leadingRunEnd == 1 &&
            commonWordsToNormalize.contains(t.core)) {
          // Single leading all-caps word from common set (e.g. "IT was cold", "SHE smiled")
          newCore = _toTitleCase(t.core);
        } else if (commonWordsToNormalize.contains(t.core)) {
          // All-caps word in common set appearing elsewhere in the sentence
          newCore = (i == 0) ? _toTitleCase(t.core) : t.core.toLowerCase();
        }
      }

      buffer.write(t.prefix);
      buffer.write(newCore);
      buffer.write(t.suffix);
      lastIdx = t.end;
    }

    if (lastIdx < text.length) {
      buffer.write(text.substring(lastIdx));
    }

    return buffer.toString();
  }

  /// Splits [text] into sentences according to literary typography rules:
  /// 1. Normalizes paragraph whitespace (single newlines become spaces).
  /// 2. Treats double newlines (\n\n) or terminal punctuation followed by whitespace
  ///    as boundaries.
  /// 3. Preserves dialog quotes (e.g. “Consult Nanahoshi,”) so they don't prematurely
  ///    split on internal quotation punctuation or dialog tags.
  /// 4. Discards any resulting token that has no alphanumeric characters.
  /// 5. Normalizes all-caps chapter openers and words in each sentence chunk.
  static List<SentenceChunk> splitIntoSentences(String text) {
    final rawSentences = extractSanitizedSentenceList(text);
    if (rawSentences.isEmpty) return const [];

    final sentences = <SentenceChunk>[];
    for (var i = 0; i < rawSentences.length; i++) {
      final rawSentence = rawSentences[i];
      final processedText = normalizeAllCaps(rawSentence).trim();
      var cleanSentence = filterPlaceholdersAndTags(processedText);
      cleanSentence = cleanSentence.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (cleanSentence.isNotEmpty && hasAlphanumeric(cleanSentence)) {
        final words = cleanSentence
            .split(RegExp(r'\s+'))
            .where((w) => w.isNotEmpty && hasAlphanumeric(w))
            .toList();

        sentences.add(
          SentenceChunk(
            index: sentences.length,
            text: cleanSentence,
            charStart: 0,
            charEnd: cleanSentence.length,
            words: words,
          ),
        );
      }
    }

    return sentences;
  }

  static final RegExp _sentenceBoundaryRegex = RegExp(
    r'''(?<!\b(?:Mr|Mrs|Ms|Dr|Prof|Sr|Jr|vs|etc|e\.g|i\.e)\.["'”’]?)(?<=[.!?]["'”’]?)\s+(?=[A-Z0-9“"‘'])|(?:\r?\n){2,}''',
  );

  static final RegExp _clauseBoundaryRegex = RegExp(r'(?<=[,;:—–])\s+');

  /// Splits structured [paragraphs] into [SentenceChunk]s with exact [ReadingAnchor]s
  /// and word-level [WordOffsetSpan]s mapped back to each paragraph's original `plainText`.
  ///
  /// Long sentences exceeding [maxClauseChars] are split at clause boundaries
  /// (`,`, `;`, `:`, `—`) to keep time-to-first-audio low for neural synthesis.
  static List<SentenceChunk> splitParagraphsWithAnchors(
    List<TtsParagraphInput> paragraphs, {
    int maxClauseChars = 180,
  }) {
    final chunks = <SentenceChunk>[];

    for (final para in paragraphs) {
      final raw = para.text;
      if (raw.isEmpty || !hasAlphanumeric(raw)) continue;

      final mapped = _flattenWithOrigOffsets(raw);
      if (mapped.text.isEmpty || !hasAlphanumeric(mapped.text)) continue;

      final sentenceSpans = _splitWithSpans(
        mapped.text,
        _sentenceBoundaryRegex,
      );
      for (final sSpan in sentenceSpans) {
        var sStart = sSpan.start;
        final sEnd = sSpan.end;
        // Strip leading orphan closing quotes/brackets
        final leadingOrphan = RegExp(r'''^[”’»\)\]]+\s*''')
            .firstMatch(mapped.text.substring(sStart, sEnd));
        if (leadingOrphan != null) {
          sStart += leadingOrphan.end;
        }
        if (sStart >= sEnd) continue;

        final subSpans = (sEnd - sStart) > maxClauseChars
            ? _splitLongClauseWithSpans(
                mapped.text,
                sStart,
                sEnd,
                maxClauseChars: maxClauseChars,
              )
            : [(start: sStart, end: sEnd)];

        for (final span in subSpans) {
          final rawSlice = mapped.text.substring(span.start, span.end).trim();
          if (rawSlice.isEmpty || !hasAlphanumeric(rawSlice)) continue;

          // Adjust span.start / span.end for any trimmed whitespace
          var trimStart = span.start;
          while (trimStart < span.end &&
              mapped.text[trimStart].trim().isEmpty) {
            trimStart++;
          }
          var trimEnd = span.end;
          while (trimEnd > trimStart &&
              mapped.text[trimEnd - 1].trim().isEmpty) {
            trimEnd--;
          }
          if (trimStart >= trimEnd) continue;

          final origStart = mapped.origIndices[trimStart];
          final origEnd = (mapped.origIndices[trimEnd - 1] + 1).clamp(
            origStart,
            raw.length,
          );

          final rawWords = RegExp(r'\S+')
              .allMatches(mapped.text.substring(trimStart, trimEnd))
              .toList();
          final normalizedText = normalizeAllCaps(rawSlice);
          final normWords = RegExp(r'\S+').allMatches(normalizedText).toList();

          final wordSpans = <WordOffsetSpan>[];
          final wordStrings = <String>[];
          final pairCount = rawWords.length < normWords.length
              ? rawWords.length
              : normWords.length;

          for (var i = 0; i < normWords.length; i++) {
            final nw = normWords[i];
            final wStr = nw.group(0)!;
            if (hasAlphanumeric(wStr)) {
              wordStrings.add(wStr);
            }
            if (i < pairCount) {
              final rw = rawWords[i];
              final wOrigStart = mapped.origIndices[trimStart + rw.start];
              final wOrigEnd = (mapped.origIndices[trimStart + rw.end - 1] + 1)
                  .clamp(wOrigStart, raw.length);
              wordSpans.add(
                WordOffsetSpan(
                  origStart: wOrigStart,
                  origEnd: wOrigEnd,
                  normStart: nw.start,
                  normEnd: nw.end,
                ),
              );
            }
          }

          if (wordStrings.isEmpty) continue;

          chunks.add(
            SentenceChunk(
              index: chunks.length,
              text: normalizedText,
              charStart: origStart,
              charEnd: origEnd,
              words: wordStrings,
              startAnchor: ReadingAnchor(
                chapterIndex: para.chapterIndex,
                paragraphIndex: para.paragraphIndex,
                charOffset: origStart,
              ),
              endAnchor: ReadingAnchor(
                chapterIndex: para.chapterIndex,
                paragraphIndex: para.paragraphIndex,
                charOffset: origEnd,
              ),
              wordSpans: wordSpans,
            ),
          );
        }
      }
    }

    return chunks;
  }

  /// Finds the index of the [SentenceChunk] containing or immediately following [anchor].
  static int findChunkIndexForAnchor(
    List<SentenceChunk> chunks,
    ReadingAnchor anchor,
  ) {
    if (chunks.isEmpty) return 0;
    for (var i = 0; i < chunks.length; i++) {
      final c = chunks[i];
      final start = c.startAnchor;
      final end = c.endAnchor;
      if (start == null || end == null) continue;
      if (anchor >= start && anchor < end) {
        return i;
      }
      if (start > anchor) {
        return i;
      }
    }
    return 0;
  }

  static ({String text, List<int> origIndices}) _flattenWithOrigOffsets(
    String raw,
  ) {
    final skipRanges = <({int start, int end})>[];
    for (final re in [
      RegExp(r'\[image[^\]]*\]', caseSensitive: false),
      RegExp(r'<[^>]*>'),
      RegExp(r'\[\s*\]'),
    ]) {
      for (final m in re.allMatches(raw)) {
        skipRanges.add((start: m.start, end: m.end));
      }
    }
    skipRanges.sort((a, b) => a.start.compareTo(b.start));

    final buf = StringBuffer();
    final origIndices = <int>[];
    var skipIdx = 0;
    var i = 0;
    var pendingSpaceOrig = -1;

    while (i < raw.length) {
      while (skipIdx < skipRanges.length && skipRanges[skipIdx].end <= i) {
        skipIdx++;
      }
      if (skipIdx < skipRanges.length &&
          i >= skipRanges[skipIdx].start &&
          i < skipRanges[skipIdx].end) {
        i = skipRanges[skipIdx].end;
        continue;
      }

      final ch = raw[i];
      if (ch.trim().isEmpty) {
        if (buf.isNotEmpty && pendingSpaceOrig == -1) {
          pendingSpaceOrig = i;
        }
        i++;
        continue;
      }

      if (pendingSpaceOrig != -1) {
        buf.write(' ');
        origIndices.add(pendingSpaceOrig);
        pendingSpaceOrig = -1;
      }

      buf.write(ch);
      origIndices.add(i);
      i++;
    }

    return (text: buf.toString(), origIndices: origIndices);
  }

  static List<({int start, int end})> _splitWithSpans(
    String text,
    RegExp separator, {
    int rangeStart = 0,
    int? rangeEnd,
  }) {
    final end = rangeEnd ?? text.length;
    final slice = text.substring(rangeStart, end);
    final spans = <({int start, int end})>[];
    var cursor = 0;
    for (final m in separator.allMatches(slice)) {
      if (m.start > cursor) {
        spans.add((start: rangeStart + cursor, end: rangeStart + m.start));
      }
      cursor = m.end;
    }
    if (cursor < slice.length) {
      spans.add((start: rangeStart + cursor, end: end));
    }
    return spans;
  }

  static List<({int start, int end})> _splitLongClauseWithSpans(
    String text,
    int start,
    int end, {
    required int maxClauseChars,
  }) {
    final clauseSpans = _splitWithSpans(
      text,
      _clauseBoundaryRegex,
      rangeStart: start,
      rangeEnd: end,
    );
    if (clauseSpans.length <= 1) {
      return [(start: start, end: end)];
    }

    final merged = <({int start, int end})>[];
    var curStart = clauseSpans.first.start;
    var curEnd = clauseSpans.first.end;

    for (var i = 1; i < clauseSpans.length; i++) {
      final next = clauseSpans[i];
      final combinedLen = next.end - curStart;
      final currentLen = curEnd - curStart;
      if (combinedLen <= maxClauseChars || currentLen < 25) {
        curEnd = next.end;
      } else {
        merged.add((start: curStart, end: curEnd));
        curStart = next.start;
        curEnd = next.end;
      }
    }
    merged.add((start: curStart, end: curEnd));
    return merged;
  }

  static _TokenMatch _parseToken(String token, int start, int end) {
    final match = RegExp(
      r"^([^a-zA-Z0-9]*)([a-zA-Z0-9]+(?:['’][a-zA-Z0-9]+)*)([^a-zA-Z0-9]*)$",
    ).firstMatch(token);
    if (match == null) {
      return _TokenMatch(
        start: start,
        end: end,
        original: token,
        prefix: '',
        core: token,
        suffix: '',
        isAllCaps: false,
        isDigit: false,
      );
    }

    final prefix = match.group(1)!;
    final core = match.group(2)!;
    final suffix = match.group(3)!;
    final isDigit = RegExp(r'^\d+$').hasMatch(core);
    final isAllCaps =
        !isDigit && core == core.toUpperCase() && core != core.toLowerCase();

    return _TokenMatch(
      start: start,
      end: end,
      original: token,
      prefix: prefix,
      core: core,
      suffix: suffix,
      isAllCaps: isAllCaps,
      isDigit: isDigit,
    );
  }

  static String _toTitleCase(String text) {
    if (text.isEmpty) return text;
    if (text.length == 1) return text.toUpperCase();
    return text[0].toUpperCase() + text.substring(1).toLowerCase();
  }
}

class _TokenMatch {
  final int start;
  final int end;
  final String original;
  final String prefix;
  final String core;
  final String suffix;
  final bool isAllCaps;
  final bool isDigit;

  const _TokenMatch({
    required this.start,
    required this.end,
    required this.original,
    required this.prefix,
    required this.core,
    required this.suffix,
    required this.isAllCaps,
    required this.isDigit,
  });
}
