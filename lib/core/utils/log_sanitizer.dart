import 'dart:io';

/// Privacy-first text sanitization and stack-trace formatting helpers for local
/// diagnostic logs.
abstract final class LogSanitizer {
  const LogSanitizer._();

  /// Maximum character length for a single log message or error string so a
  /// pathological exception payload cannot exceed the 512 KB rolling file cap.
  static const int defaultMaxMessageLength = 8192;

  /// Default maximum number of stack trace frames retained per log entry.
  static const int defaultMaxStackFrames = 25;

  // Exclude whitespace, quotes, path delimiters, and closing brackets/parens so
  // paths embedded in messages like `(dir: /home/alice)` preserve delimiters.
  static final RegExp _linuxHomeRegex = RegExp(
    r'''(?<![A-Za-z0-9_])/(?:var/)?home/[^/\s"':<>|)\]}]+''',
  );

  static final RegExp _macHomeRegex = RegExp(
    r'''(?<![A-Za-z0-9_])/Users/[^/\s"':<>|)\]}]+''',
  );

  static final RegExp _windowsBackslashHomeRegex = RegExp(
    r'''[A-Za-z]:\\Users\\[^\\\s"':<>|)\]}]+''',
    caseSensitive: false,
  );

  static final RegExp _windowsForwardSlashHomeRegex = RegExp(
    r'''[A-Za-z]:/Users/[^/\s"':<>|)\]}]+''',
    caseSensitive: false,
  );

  /// Scrubs OS home directory prefixes (`/home/<user>`, `/var/home/<user>`,
  /// `/Users/<user>`, `C:\Users\<user>`, `C:/Users/<user>`, plus active `HOME`
  /// and `USERPROFILE` environment values) to `~`.
  ///
  /// Literal `HOME` / `USERPROFILE` replacement runs before regex fallbacks so
  /// Windows usernames containing spaces (e.g. `C:\Users\John Doe\...`) are
  /// fully redacted.
  static String scrubHomePaths(
    String input, {
    Map<String, String>? environment,
  }) {
    if (input.isEmpty) return input;

    var result = input;
    final env = environment ?? _safePlatformEnvironment();

    for (final key in const ['USERPROFILE', 'HOME']) {
      final rawHome = env[key]?.trim();
      if (rawHome == null || rawHome.length <= 3) continue;
      final normalizedHome = _stripTrailingSeparators(rawHome);
      if (normalizedHome.length <= 3) continue;

      final isWindowsDrivePath =
          normalizedHome.length >= 2 && normalizedHome[1] == ':';

      final candidates = <String>{
        normalizedHome,
        if (normalizedHome.contains(r'\'))
          normalizedHome.replaceAll(r'\', '/'),
        if (normalizedHome.contains('/'))
          normalizedHome.replaceAll('/', r'\'),
      };

      for (final candidate in candidates) {
        if (isWindowsDrivePath) {
          result = result.replaceAll(
            RegExp(RegExp.escape(candidate), caseSensitive: false),
            '~',
          );
        } else {
          result = result.replaceAll(candidate, '~');
        }
      }
    }

    result = result.replaceAll(_windowsBackslashHomeRegex, '~');
    result = result.replaceAll(_windowsForwardSlashHomeRegex, '~');
    result = result.replaceAll(_linuxHomeRegex, '~');
    result = result.replaceAll(_macHomeRegex, '~');
    return result;
  }

  /// Truncates overly long single-entry messages to keep individual entries
  /// bounded well below the rolling file size limit.
  static String truncateMessage(
    String input, {
    int maxLength = defaultMaxMessageLength,
  }) {
    if (input.length <= maxLength) return input;
    return '${input.substring(0, maxLength)}... [truncated]';
  }

  /// Extracts the scrubbed first non-empty stack frame for consecutive
  /// duplicate suppression signatures.
  static String extractTopFrame(
    StackTrace? stackTrace, {
    Map<String, String>? environment,
  }) {
    if (stackTrace == null) return '';
    for (final rawLine in stackTrace.toString().split(RegExp(r'\r?\n'))) {
      final trimmed = rawLine.trim();
      if (trimmed.isNotEmpty) {
        return scrubHomePaths(trimmed, environment: environment);
      }
    }
    return '';
  }

  /// Scrubs and caps [stackTrace] to at most [maxFrames] non-empty frames,
  /// indenting each frame for plain-text readability.
  static String formatAndTruncateStackTrace(
    StackTrace stackTrace, {
    int maxFrames = defaultMaxStackFrames,
    Map<String, String>? environment,
  }) {
    final frames = stackTrace
        .toString()
        .split(RegExp(r'\r?\n'))
        .map((line) => line.trimRight())
        .where((line) => line.trim().isNotEmpty)
        .toList(growable: false);

    if (frames.isEmpty) return '';

    final limit = frames.length < maxFrames ? frames.length : maxFrames;
    final buffer = StringBuffer();
    for (var i = 0; i < limit; i++) {
      if (i > 0) buffer.write('\n');
      final scrubbed = scrubHomePaths(frames[i], environment: environment);
      buffer.write('  $scrubbed');
    }

    if (frames.length > maxFrames) {
      final remaining = frames.length - maxFrames;
      buffer.write('\n  ... ($remaining more frames truncated)');
    }

    return buffer.toString();
  }

  static String _stripTrailingSeparators(String path) {
    var end = path.length;
    while (end > 1 && (path[end - 1] == '/' || path[end - 1] == r'\')) {
      end--;
    }
    return path.substring(0, end);
  }

  static Map<String, String> _safePlatformEnvironment() {
    try {
      return Platform.environment;
    } catch (_) {
      return const {};
    }
  }
}
