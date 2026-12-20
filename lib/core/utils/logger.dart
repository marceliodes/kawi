import 'package:flutter/foundation.dart';

import 'rolling_file_logger.dart';

/// Optional callback registered inside background isolates (such as
/// `TtsIsolateWorker`) to forward warnings and errors over an existing
/// `SendPort` to the main isolate's [RollingFileLogger].
typedef IsolateLogForwarder = void Function(
  LogLevel level,
  String message,
  Object? error,
  StackTrace? stackTrace,
  String? tag,
);

/// Centralized structured logger for Kawi.
///
/// Provides standard logging levels ([d], [i], [w], [e], [f]) and ensures:
/// - Debug and info logs are strictly console-only and guarded by [kDebugMode].
/// - Warning, error, and fatal logs route to the main isolate's
///   [RollingFileLogger] (or an attached background-isolate forwarder).
abstract final class AppLogger {
  const AppLogger._();

  static RollingFileLogger? _fileLogger;
  static IsolateLogForwarder? _isolateForwarder;

  /// Currently attached rolling file logger on the main isolate, if initialized.
  static RollingFileLogger? get fileLogger => _fileLogger;

  /// Initializes and attaches the rolling file logger on the main isolate.
  ///
  /// When [bannerInfoLoader] is provided, the startup session banner is chained
  /// synchronously as the very first task in the write queue so early startup
  /// errors always appear after the session banner without blocking `runApp()`.
  static RollingFileLogger initializeFileLogging({
    RollingFileLogger? logger,
    Future<SessionBannerInfo> Function()? bannerInfoLoader,
  }) {
    final instance = logger ?? RollingFileLogger();
    _fileLogger = instance;
    if (bannerInfoLoader != null) {
      instance.enqueueStartupBanner(bannerInfoLoader);
    }
    return instance;
  }

  /// Attaches or detaches a [RollingFileLogger] directly (useful in tests).
  static void attachFileLogger(RollingFileLogger? logger) {
    _fileLogger = logger;
  }

  /// Registers or clears a background-isolate log forwarder.
  static void setIsolateForwarder(IsolateLogForwarder? forwarder) {
    _isolateForwarder = forwarder;
  }

  /// Flushes any pending deduplicated repeat counts and queued log writes.
  static Future<void> flush() {
    return _fileLogger?.flush() ?? Future<void>.value();
  }

  /// Logs a debug message. Strictly console-only and guarded by [kDebugMode].
  static void d(String message) {
    if (kDebugMode) {
      debugPrint('[DEBUG] $message');
    }
  }

  /// Logs an informational message. Strictly console-only and guarded by [kDebugMode].
  static void i(String message) {
    if (kDebugMode) {
      debugPrint('[INFO] $message');
    }
  }

  /// Logs a warning message with optional error and stack trace.
  static void w(String message, [Object? error, StackTrace? stackTrace]) {
    logTagged(
      level: LogLevel.warn,
      message: message,
      error: error,
      stackTrace: stackTrace,
    );
  }

  /// Logs an error message with optional error and stack trace.
  static void e(String message, [Object? error, StackTrace? stackTrace]) {
    logTagged(
      level: LogLevel.error,
      message: message,
      error: error,
      stackTrace: stackTrace,
    );
  }

  /// Logs a fatal error message with optional error and stack trace.
  static void f(String message, [Object? error, StackTrace? stackTrace]) {
    logTagged(
      level: LogLevel.fatal,
      message: message,
      error: error,
      stackTrace: stackTrace,
    );
  }

  /// Logs a warning, error, or fatal entry with an optional explicit [tag].
  ///
  /// Set [echoToConsole] to `false` when the caller (e.g. `FlutterError.onError`
  /// or a forwarded isolate log) has already printed to the console.
  static void logTagged({
    required LogLevel level,
    required String message,
    String? tag,
    Object? error,
    StackTrace? stackTrace,
    bool echoToConsole = true,
  }) {
    if (echoToConsole && (level != LogLevel.warn || kDebugMode)) {
      final buffer = StringBuffer('[${level.label}]');
      if (tag != null && tag.isNotEmpty) {
        buffer.write(' [$tag]');
      }
      buffer.write(' $message');
      if (error != null) {
        buffer.write(' | Error: $error');
      }
      if (stackTrace != null) {
        buffer.write('\n$stackTrace');
      }
      debugPrint(buffer.toString());
    }

    final fileLogger = _fileLogger;
    if (fileLogger != null) {
      fileLogger.log(
        level: level,
        message: message,
        tag: tag,
        error: error,
        stackTrace: stackTrace,
      );
      return;
    }

    final forwarder = _isolateForwarder;
    if (forwarder != null) {
      try {
        forwarder(level, message, error, stackTrace, tag);
      } catch (_) {}
    }
  }
}
