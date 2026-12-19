import 'package:clock/clock.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/theme/reader_theme.dart';
import 'package:kawi/core/theme/reader_theme_preset.dart';
import 'package:kawi/core/theme/reader_theme_tokens.dart';
import 'package:kawi/features/reader/widgets/tts_control_bar.dart';
import 'package:kawi/features/tts/models/tts_models.dart';
import 'package:kawi/features/tts/providers/tts_provider.dart';
import 'package:kawi/features/tts/providers/tts_sleep_timer_provider.dart';
import 'package:kawi/features/tts/providers/voice_manager_provider.dart';
import 'package:kawi/shared/widgets/orbiting_border_spinner.dart';

class MockTtsNotifier extends TtsStateNotifier {
  MockTtsNotifier(this._initial);
  final TtsState _initial;

  bool playCalled = false;
  bool pauseCalled = false;
  bool stopCalled = false;
  bool nextCalled = false;
  bool prevCalled = false;
  double? rateSet;

  @override
  TtsState build() => _initial;

  @override
  void play() {
    playCalled = true;
    state = state.copyWith(playbackState: TtsPlaybackState.playing);
  }

  @override
  void pause() {
    pauseCalled = true;
    state = state.copyWith(playbackState: TtsPlaybackState.paused);
  }

  @override
  void stop() {
    stopCalled = true;
    state = state.copyWith(playbackState: TtsPlaybackState.stopped);
  }

  @override
  void nextSentence() {
    nextCalled = true;
  }

  @override
  void previousSentence() {
    prevCalled = true;
  }

  @override
  void setRate(double rate) {
    rateSet = rate;
    state = state.copyWith(speechRate: rate);
  }

  void setLoadingAudio(bool value) {
    state = state.copyWith(isLoadingAudio: value);
  }
}

void main() {
  group('TtsControlBar Widget Tests', () {
    testWidgets('renders all control buttons and displays sentence count', (tester) async {
      var closed = false;
      final mockNotifier = MockTtsNotifier(
        const TtsState(
          playbackState: TtsPlaybackState.playing,
          currentSentenceIndex: 2,
          totalSentences: 10,
          currentSentenceText: 'This is a test sentence.',
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ttsStateProvider.overrideWith(() => mockNotifier),
            hasInstalledTtsModelsProvider.overrideWithValue(true),
          ],
          child: ReaderTheme(
            data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
            child: MaterialApp(
              home: Scaffold(
                body: TtsControlBar(
                  onClose: () => closed = true,
                ),
              ),
            ),
          ),
        ),
      );

      // Verify progress text
      expect(find.text('3/10'), findsOneWidget);

      // Verify speech rate text
      expect(find.text('1x'), findsOneWidget);

      // Verify buttons exist
      expect(find.byTooltip('Previous Sentence'), findsOneWidget);
      expect(find.byTooltip('Pause'), findsOneWidget);
      expect(find.byTooltip('Next Sentence'), findsOneWidget);
      expect(find.byTooltip('Stop'), findsOneWidget);
      expect(find.byTooltip('Voice Settings'), findsOneWidget);
      expect(find.byTooltip('Close TTS Bar'), findsOneWidget);

      // Tap Pause
      await tester.tap(find.byTooltip('Pause'));
      await tester.pump();
      expect(mockNotifier.pauseCalled, isTrue);

      // Tap Next
      await tester.tap(find.byTooltip('Next Sentence'));
      await tester.pump();
      expect(mockNotifier.nextCalled, isTrue);

      // Tap Previous
      await tester.tap(find.byTooltip('Previous Sentence'));
      await tester.pump();
      expect(mockNotifier.prevCalled, isTrue);

      // Tap Close
      await tester.tap(find.byTooltip('Close TTS Bar'));
      await tester.pump();
      expect(closed, isTrue);
      expect(mockNotifier.stopCalled, isTrue);
    });

    testWidgets('cycles through speeds on tap', (tester) async {
      final mockNotifier = MockTtsNotifier(
        const TtsState(
          playbackState: TtsPlaybackState.playing,
          totalSentences: 5,
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ttsStateProvider.overrideWith(() => mockNotifier),
            hasInstalledTtsModelsProvider.overrideWithValue(true),
          ],
          child: ReaderTheme(
            data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
            child: MaterialApp(
              home: Scaffold(
                body: TtsControlBar(onClose: () {}),
              ),
            ),
          ),
        ),
      );

      // Tap speed toggle (initially 1x)
      await tester.tap(find.text('1x'));
      await tester.pump();
      expect(mockNotifier.rateSet, equals(1.25));
    });

    testWidgets('zero-model state displays informative tooltip and disables play', (tester) async {
      final mockNotifier = MockTtsNotifier(
        const TtsState(
          totalSentences: 5,
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ttsStateProvider.overrideWith(() => mockNotifier),
            hasInstalledTtsModelsProvider.overrideWithValue(false),
          ],
          child: ReaderTheme(
            data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
            child: MaterialApp(
              home: Scaffold(
                body: TtsControlBar(onClose: () {}),
              ),
            ),
          ),
        ),
      );

      // Button has disabled zero-model tooltip
      expect(find.byTooltip('No TTS engine downloaded.'), findsOneWidget);
    });

    testWidgets('calls onPlay when Play tapped with 0 sentences', (tester) async {
      var onPlayCalled = false;
      final mockNotifier = MockTtsNotifier(
        const TtsState(),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ttsStateProvider.overrideWith(() => mockNotifier),
            hasInstalledTtsModelsProvider.overrideWithValue(true),
          ],
          child: ReaderTheme(
            data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
            child: MaterialApp(
              home: Scaffold(
                body: TtsControlBar(
                  onClose: () {},
                  onPlay: () => onPlayCalled = true,
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.byTooltip('Play'));
      await tester.pump();
      expect(onPlayCalled, isTrue);
    });

    testWidgets('calls play on notifier when Play tapped while paused with sentences', (tester) async {
      final mockNotifier = MockTtsNotifier(
        const TtsState(
          playbackState: TtsPlaybackState.paused,
          currentSentenceIndex: 1,
          totalSentences: 5,
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ttsStateProvider.overrideWith(() => mockNotifier),
            hasInstalledTtsModelsProvider.overrideWithValue(true),
          ],
          child: ReaderTheme(
            data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
            child: MaterialApp(
              home: Scaffold(
                body: TtsControlBar(
                  onClose: () {},
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.byTooltip('Play'));
      await tester.pump();
      expect(mockNotifier.playCalled, isTrue);
    });

    testWidgets('collapses to mini capsule after 3.5s inactivity while playing, and expands on hover', (tester) async {
      final mockNotifier = MockTtsNotifier(
        const TtsState(
          playbackState: TtsPlaybackState.playing,
          currentSentenceIndex: 2,
          totalSentences: 10,
          currentSentenceText: 'This is an active sentence being spoken.',
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ttsStateProvider.overrideWith(() => mockNotifier),
            hasInstalledTtsModelsProvider.overrideWithValue(true),
          ],
          child: ReaderTheme(
            data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
            child: MaterialApp(
              home: Scaffold(
                body: Center(
                  child: TtsControlBar(
                    onClose: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      // Initially expanded
      expect(find.byKey(const ValueKey('tts_expanded_pill')), findsOneWidget);
      expect(find.byKey(const ValueKey('tts_mini_capsule')), findsNothing);

      // Inactivity of 2 seconds (not yet collapsed)
      await tester.pump(const Duration(seconds: 2));
      expect(find.byKey(const ValueKey('tts_expanded_pill')), findsOneWidget);
      expect(find.byKey(const ValueKey('tts_mini_capsule')), findsNothing);

      // Complete 3.5s threshold + 250ms animation
      await tester.pump(const Duration(milliseconds: 1600));
      await tester.pumpAndSettle();

      // Now collapsed into mini capsule
      expect(find.byKey(const ValueKey('tts_mini_capsule')), findsOneWidget);
      expect(find.byKey(const ValueKey('tts_expanded_pill')), findsNothing);
      expect(find.text('3/10'), findsOneWidget);

      // Hover over the mini capsule to trigger expansion
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: Offset.zero);
      await gesture.moveTo(tester.getCenter(find.byKey(const ValueKey('tts_mini_capsule'))));
      await tester.pumpAndSettle();

      // Immediately expands back to expanded pill
      expect(find.byKey(const ValueKey('tts_expanded_pill')), findsOneWidget);
      expect(find.byKey(const ValueKey('tts_mini_capsule')), findsNothing);
      expect(find.byTooltip('Previous Sentence'), findsOneWidget);

      await gesture.removePointer();
    });

    testWidgets('does not collapse when playback is paused or stopped', (tester) async {
      final mockNotifier = MockTtsNotifier(
        const TtsState(
          playbackState: TtsPlaybackState.paused,
          currentSentenceIndex: 2,
          totalSentences: 10,
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ttsStateProvider.overrideWith(() => mockNotifier),
            hasInstalledTtsModelsProvider.overrideWithValue(true),
          ],
          child: ReaderTheme(
            data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
            child: MaterialApp(
              home: Scaffold(
                body: Center(
                  child: TtsControlBar(
                    onClose: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      // Initially expanded
      expect(find.byKey(const ValueKey('tts_expanded_pill')), findsOneWidget);
      expect(find.byKey(const ValueKey('tts_mini_capsule')), findsNothing);

      // Wait 5 seconds
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      // Still expanded because playback is paused
      expect(find.byKey(const ValueKey('tts_expanded_pill')), findsOneWidget);
      expect(find.byKey(const ValueKey('tts_mini_capsule')), findsNothing);
    });

    testWidgets('tapping mini capsule play/pause button toggles playback and expands', (tester) async {
      final mockNotifier = MockTtsNotifier(
        const TtsState(
          playbackState: TtsPlaybackState.playing,
          totalSentences: 5,
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ttsStateProvider.overrideWith(() => mockNotifier),
            hasInstalledTtsModelsProvider.overrideWithValue(true),
          ],
          child: ReaderTheme(
            data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
            child: MaterialApp(
              home: Scaffold(
                body: Center(
                  child: TtsControlBar(
                    onClose: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      // Wait for collapse
      await tester.pump(const Duration(milliseconds: 3600));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('tts_mini_capsule')), findsOneWidget);

      // Tap compact pause button
      await tester.tap(find.byKey(const ValueKey('tts_mini_play_pause')));
      await tester.pumpAndSettle();

      expect(mockNotifier.pauseCalled, isTrue);
      // Expands back to full pill
      expect(find.byKey(const ValueKey('tts_expanded_pill')), findsOneWidget);
    });

    testWidgets(
      'renders expanded pill at 360px width without overflow and collapses on scroll trigger',
      (tester) async {
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final collapseTrigger = ValueNotifier<int>(0);
        addTearDown(collapseTrigger.dispose);

        final mockNotifier = MockTtsNotifier(
          const TtsState(
            playbackState: TtsPlaybackState.playing,
            currentSentenceIndex: 11,
            totalSentences: 120,
            speechRate: 1.25,
          ),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              ttsStateProvider.overrideWith(() => mockNotifier),
              hasInstalledTtsModelsProvider.overrideWithValue(true),
            ],
            child: ReaderTheme(
              data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
              child: MaterialApp(
                home: Scaffold(
                  body: Center(
                    child: TtsControlBar(
                      onClose: () {},
                      collapseTrigger: collapseTrigger,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('tts_expanded_pill')), findsOneWidget);
        expect(find.text('12/120'), findsOneWidget);
        expect(find.text('1.25x'), findsOneWidget);

        final pillHeight = tester
            .getSize(find.byType(AnimatedContainer))
            .height;
        expect(pillHeight, greaterThanOrEqualTo(52.0));

        // Trigger collapse as on reader scroll
        collapseTrigger.value++;
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('tts_mini_capsule')), findsOneWidget);

        // Tap mini capsule to expand again
        await tester.tap(find.byKey(const ValueKey('tts_mini_capsule')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('tts_expanded_pill')), findsOneWidget);
      },
    );

    testWidgets(
      'sleep timer button opens desktop popover, selects 15 min, extends +5 min, and turns Off',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final now = DateTime(2026, 12, 8, 22);
        final mockNotifier = MockTtsNotifier(
          const TtsState(
            playbackState: TtsPlaybackState.playing,
            currentSentenceIndex: 2,
            totalSentences: 10,
          ),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              ttsStateProvider.overrideWith(() => mockNotifier),
              hasInstalledTtsModelsProvider.overrideWithValue(true),
              sleepTimerClockProvider.overrideWithValue(Clock(() => now)),
            ],
            child: ReaderTheme(
              data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
              child: MaterialApp(
                home: Scaffold(
                  body: Align(
                    alignment: Alignment.bottomCenter,
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 32),
                      child: TtsControlBar(onClose: () {}),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        expect(
          find.byKey(const ValueKey('tts_sleep_timer_button')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('tts_sleep_timer_badge')),
          findsNothing,
        );

        // Open desktop popover
        await tester.tap(find.byKey(const ValueKey('tts_sleep_timer_button')));
        await tester.pumpAndSettle();

        expect(find.text('Sleep Timer'), findsOneWidget);
        expect(find.text('15 min'), findsOneWidget);
        expect(find.text('30 min'), findsOneWidget);
        expect(find.text('45 min'), findsOneWidget);
        expect(find.text('60 min'), findsOneWidget);
        expect(find.text('End of Chapter'), findsOneWidget);

        // Select 15 min
        await tester.tap(find.byKey(const ValueKey('sleep_timer_option_15m')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('tts_sleep_timer_badge')),
          findsOneWidget,
        );
        expect(find.text('15:00'), findsOneWidget);

        // Re-open popover and tap +5 min
        await tester.tap(find.byKey(const ValueKey('tts_sleep_timer_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('sleep_timer_extend_5m')));
        await tester.pump();
        expect(find.text('20:00'), findsWidgets);

        // Turn Off
        await tester.tap(find.byKey(const ValueKey('sleep_timer_option_off')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('tts_sleep_timer_badge')),
          findsNothing,
        );

        await tester.pump(const Duration(seconds: 4));
      },
    );

    testWidgets(
      'sleep timer bottom sheet on 360x780 mobile viewport renders zero overflow for countdown and End of Pg.',
      (tester) async {
        tester.view.physicalSize = const Size(360, 780);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final now = DateTime(2026, 12, 8, 22);
        final mockNotifier = MockTtsNotifier(
          const TtsState(
            playbackState: TtsPlaybackState.paused,
            currentSentenceIndex: 11,
            totalSentences: 120,
            speechRate: 1.25,
          ),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              ttsStateProvider.overrideWith(() => mockNotifier),
              hasInstalledTtsModelsProvider.overrideWithValue(true),
              sleepTimerClockProvider.overrideWithValue(Clock(() => now)),
            ],
            child: ReaderTheme(
              data: ReaderThemeTokens.fromPreset(ReaderThemePreset.oledBlack),
              child: MaterialApp(
                home: Scaffold(
                  body: Align(
                    alignment: Alignment.bottomCenter,
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 24),
                      child: TtsControlBar(
                        onClose: () {},
                        isReflowable: false,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.pump();
        expect(tester.takeException(), isNull);

        // Open mobile bottom sheet
        await tester.tap(find.byKey(const ValueKey('tts_sleep_timer_button')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('End of Current Page'), findsOneWidget);

        // Select End of Current Page
        await tester.tap(
          find.byKey(const ValueKey('sleep_timer_option_end_of_unit')),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('End of Pg.'), findsOneWidget);

        // Switch to 15 min countdown on 360px viewport
        await tester.tap(find.byKey(const ValueKey('tts_sleep_timer_button')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('sleep_timer_option_15m')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('15:00'), findsOneWidget);
      },
    );

    testWidgets(
      'sleep timer badge renders cleanly across Paper, OLED Black, Cupertino Dark, and Gruvbox Dark themes',
      (tester) async {
        for (final preset in const [
          ReaderThemePreset.paper,
          ReaderThemePreset.oledBlack,
          ReaderThemePreset.cupertinoDark,
          ReaderThemePreset.gruvboxDark,
        ]) {
          final mockNotifier = MockTtsNotifier(
            const TtsState(
              playbackState: TtsPlaybackState.paused,
              totalSentences: 5,
            ),
          );

          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                ttsStateProvider.overrideWith(() => mockNotifier),
                hasInstalledTtsModelsProvider.overrideWithValue(true),
              ],
              child: ReaderTheme(
                data: ReaderThemeTokens.fromPreset(preset),
                child: MaterialApp(
                  home: Scaffold(
                    body: Consumer(
                      builder: (context, ref, _) {
                        return Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            TextButton(
                              onPressed: () {
                                ref
                                    .read(ttsSleepTimerProvider.notifier)
                                    .setEndOfUnit();
                              },
                              child: const Text('Arm'),
                            ),
                            TtsControlBar(onClose: () {}),
                          ],
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
          );

          await tester.tap(find.text('Arm'));
          await tester.pump();
          expect(find.text('End of Ch.'), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
      },
    );

    testWidgets(
      'OrbitingBorderSpinner hides fast loads (<150ms), fades in on slow loads, and disposes cleanly',
      (tester) async {
        final mockNotifier = MockTtsNotifier(
          const TtsState(
            playbackState: TtsPlaybackState.stopped,
            totalSentences: 5,
            isLoadingAudio: false,
          ),
        );
        var closed = false;

        double readSpinnerOpacity() {
          final paint = tester.widget<CustomPaint>(
            find.byKey(const ValueKey('orbiting_border_spinner_paint')),
          );
          final painter = paint.painter! as OrbitingBorderPainter;
          return painter.opacity.value;
        }

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              ttsStateProvider.overrideWith(() => mockNotifier),
              hasInstalledTtsModelsProvider.overrideWithValue(true),
            ],
            child: ReaderTheme(
              data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
              child: MaterialApp(
                home: Scaffold(
                  body: Center(
                    child: TtsControlBar(onClose: () => closed = true),
                  ),
                ),
              ),
            ),
          ),
        );

        expect(readSpinnerOpacity(), equals(0.0));

        // Fast load (<150ms): spinner must NEVER become visible.
        mockNotifier.setLoadingAudio(true);
        await tester.pump(const Duration(milliseconds: 100));
        expect(readSpinnerOpacity(), equals(0.0));
        mockNotifier.setLoadingAudio(false);
        await tester.pump(const Duration(milliseconds: 300));
        expect(readSpinnerOpacity(), equals(0.0));

        // Slow load (>150ms): fades in smoothly and keeps Stop & Close clickable.
        mockNotifier.setLoadingAudio(true);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 150));
        await tester.pump(const Duration(milliseconds: 160));
        expect(readSpinnerOpacity(), closeTo(1.0, 0.01));

        // Stop button stays enabled while loading even when playbackState == stopped.
        await tester.tap(find.byTooltip('Stop'));
        await tester.pump();
        expect(mockNotifier.stopCalled, isTrue);

        // Close button stays clickable while loading.
        await tester.tap(find.byTooltip('Close TTS Bar'));
        await tester.pump();
        expect(closed, isTrue);

        // Clearing isLoadingAudio fades back out cleanly over 200ms.
        mockNotifier.setLoadingAudio(false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(readSpinnerOpacity(), equals(0.0));
      },
    );

    testWidgets(
      'OrbitingBorderSpinner arms delay timer in initState when mounted already loading and adapts to collapse',
      (tester) async {
        final collapseTrigger = ValueNotifier<int>(0);
        addTearDown(collapseTrigger.dispose);

        final mockNotifier = MockTtsNotifier(
          const TtsState(
            playbackState: TtsPlaybackState.playing,
            currentSentenceIndex: 0,
            totalSentences: 5,
            isLoadingAudio: true,
          ),
        );

        double readSpinnerOpacity() {
          final paint = tester.widget<CustomPaint>(
            find.byKey(const ValueKey('orbiting_border_spinner_paint')),
          );
          final painter = paint.painter! as OrbitingBorderPainter;
          return painter.opacity.value;
        }

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              ttsStateProvider.overrideWith(() => mockNotifier),
              hasInstalledTtsModelsProvider.overrideWithValue(true),
            ],
            child: ReaderTheme(
              data: ReaderThemeTokens.fromPreset(ReaderThemePreset.paper),
              child: MaterialApp(
                home: Scaffold(
                  body: Center(
                    child: TtsControlBar(
                      onClose: () {},
                      collapseTrigger: collapseTrigger,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        // Hidden immediately at t=0 during the 150ms grace delay.
        expect(readSpinnerOpacity(), equals(0.0));

        // Appears after 150ms delay + 150ms fade-in.
        await tester.pump(const Duration(milliseconds: 160));
        await tester.pump(const Duration(milliseconds: 160));
        expect(readSpinnerOpacity(), closeTo(1.0, 0.01));

        // Verify OrbitingBorderSpinner hugs the AnimatedContainer directly.
        final spinnerSize = tester.getSize(find.byType(OrbitingBorderSpinner));
        final pillSize = tester.getSize(find.byType(AnimatedContainer));
        expect(spinnerSize, equals(pillSize));

        // Collapse to mini capsule while loading — spinner adapts seamlessly.
        collapseTrigger.value++;
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 50));
        final collapsedSpinnerSize = tester.getSize(
          find.byType(OrbitingBorderSpinner),
        );
        final collapsedPillSize = tester.getSize(find.byType(AnimatedContainer));
        expect(collapsedSpinnerSize, equals(collapsedPillSize));
        expect(collapsedPillSize.height, equals(36.0));
        expect(tester.takeException(), isNull);

        // Unmount while actively animating — must dispose with no timer/ticker leaks.
        await tester.pumpWidget(const SizedBox.shrink());
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'OrbitingBorderSpinner unmounting during 150ms grace timer cancels timer cleanly',
      (tester) async {
        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: OrbitingBorderSpinner(
                isLoading: true,
                borderRadius: 24,
                color: Colors.blue,
                child: SizedBox(width: 200, height: 48),
              ),
            ),
          ),
        );

        await tester.pump(const Duration(milliseconds: 50));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull);
      },
    );
  });
}
