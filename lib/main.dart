import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/theme/reader_theme.dart';
import 'core/theme/reader_theme_tokens.dart';
import 'core/theme/theme_provider.dart';
import 'features/library/screens/kawi_shell.dart';
import 'features/reader/screens/reader_screen.dart';
import 'features/tts/providers/tts_provider.dart';
import 'features/tts/providers/tts_session_provider.dart';

/// Global navigator key used to deep-link from Android media notifications
/// back into the active [ReaderScreen].
final GlobalKey<NavigatorState> kawiNavigatorKey = GlobalKey<NavigatorState>();

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  _configureImageCacheForDevice();
  runApp(const ProviderScope(child: KawiApp()));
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

class _KawiAppState extends ConsumerState<KawiApp> {
  StreamSubscription<void>? _notificationClickSub;

  @override
  void initState() {
    super.initState();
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
      home: const KawiShell(),
    );
  }
}
