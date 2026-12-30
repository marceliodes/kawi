import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/theme/reader_theme.dart';
import 'core/theme/reader_theme_tokens.dart';
import 'core/theme/theme_provider.dart';
import 'core/utils/app_info_service.dart';
import 'core/utils/logger.dart';
import 'core/utils/rolling_file_logger.dart';
import 'features/library/screens/kawi_shell.dart';
import 'features/reader/screens/reader_screen.dart';
import 'features/tts/providers/tts_provider.dart';
import 'features/tts/providers/tts_session_provider.dart';

/// Global navigator key used to deep-link from Android media notifications
/// back into the active [ReaderScreen].
final GlobalKey<NavigatorState> kawiNavigatorKey = GlobalKey<NavigatorState>();

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final isFlutterTest =
      !kIsWeb && Platform.environment.containsKey('FLUTTER_TEST');
  if (!kIsWeb && Platform.isAndroid && !isFlutterTest) {
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
  }
  _configureImageCacheForDevice();
  _initializeErrorLogging();
  runApp(const ProviderScope(child: KawiApp()));
}

void _initializeErrorLogging() {
  final isFlutterTest =
      !kIsWeb && Platform.environment.containsKey('FLUTTER_TEST');

  if (!kIsWeb && !isFlutterTest) {
    // Synchronously chain the async init + session banner write as the very
    // first task in the rolling log queue so early startup errors always queue
    // after the banner without blocking runApp().
    AppLogger.initializeFileLogging(
      bannerInfoLoader: () async {
        final info = await KawiAppInfo.load();
        return (
          versionWithBuild: info.versionWithBuild,
          platformSummary: info.osSummary,
        );
      },
    );
  }

  final previousFlutterError = FlutterError.onError;
  FlutterError.onError = (FlutterErrorDetails details) {
    if (previousFlutterError != null) {
      previousFlutterError(details);
    } else {
      FlutterError.presentError(details);
    }
    AppLogger.logTagged(
      level: LogLevel.error,
      tag: details.library ?? 'FlutterError',
      message: details.exceptionAsString(),
      error: details.exception,
      stackTrace: details.stack,
      echoToConsole: false,
    );
  };

  final previousPlatformError = PlatformDispatcher.instance.onError;
  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    AppLogger.logTagged(
      level: LogLevel.fatal,
      tag: 'PlatformDispatcher',
      message: 'Uncaught platform/async error: $error',
      error: error,
      stackTrace: stack,
    );
    if (previousPlatformError != null) {
      return previousPlatformError(error, stack);
    }
    return !kDebugMode;
  };
}

void _configureImageCacheForDevice() {
  try {
    final isLowEnd =
        !kIsWeb &&
        (Platform.isAndroid ||
            Platform.isIOS ||
            Platform.numberOfProcessors <= 2);
    if (isLowEnd) {
      PaintingBinding.instance.imageCache
        ..maximumSize = 80
        ..maximumSizeBytes = 36 << 20; // 36 MB
    }
  } catch (_) {}
}

class KawiApp extends ConsumerStatefulWidget {
  const KawiApp({super.key});

  @override
  ConsumerState<KawiApp> createState() => _KawiAppState();
}

class _KawiAppState extends ConsumerState<KawiApp>
    with WidgetsBindingObserver {
  StreamSubscription<void>? _notificationClickSub;
  AppLifecycleListener? _lifecycleListener;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _lifecycleListener = AppLifecycleListener(
      onPause: () => unawaited(AppLogger.flush()),
      onDetach: () => unawaited(AppLogger.flush()),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final bridge = ref.read(ttsServiceProvider).mediaSessionBridge;
      final isFlutterTest = Platform.environment.containsKey('FLUTTER_TEST');
      if (!kIsWeb && Platform.isAndroid && !isFlutterTest) {
        unawaited(bridge.initialize());
      }
      _notificationClickSub = bridge.onNotificationClicked.listen((_) {
        _handleNotificationTap();
      });
    });
  }

  @override
  void didHaveMemoryPressure() {
    if (!mounted) return;
    AppLogger.w(
      '[KawiApp] OS memory pressure signal received; trimming TTS buffers/session.',
    );
    ref.read(ttsServiceProvider).handleMemoryPressure();
  }

  void _handleNotificationTap() {
    final session = ref.read(ttsSessionProvider);
    final doc = session.activeDocument;
    if (doc == null || session.isReaderMountedForActive) return;

    kawiNavigatorKey.currentState?.push(
      MaterialPageRoute(builder: (_) => ReaderScreen(document: doc)),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _lifecycleListener?.dispose();
    _notificationClickSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final preset = ref.watch(themePresetProvider);
    final themeData = ReaderThemeTokens.fromPreset(preset);
    return ReaderTheme(
      data: themeData,
      child: const _MaterialShell(),
    );
  }
}

class _MaterialShell extends StatelessWidget {
  const _MaterialShell();

  @override
  Widget build(BuildContext context) {
    final readerTheme = context
        .dependOnInheritedWidgetOfExactType<ReaderTheme>()!;
    return MaterialApp(
      navigatorKey: kawiNavigatorKey,
      title: 'Kawi',
      debugShowCheckedModeBanner: false,
      theme: readerTheme.toMaterialTheme(),
      builder: (context, child) => AnnotatedRegion<SystemUiOverlayStyle>(
        value: readerTheme.systemUiOverlayStyle,
        child: child ?? const SizedBox.shrink(),
      ),
      home: const KawiShell(),
    );
  }
}
