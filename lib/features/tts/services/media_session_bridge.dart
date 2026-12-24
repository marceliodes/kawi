import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../../core/utils/logger.dart';
import '../models/tts_models.dart';

/// Callbacks invoked by OS media controls, hardware buttons, or audio focus events.
class MediaSessionCallbacks {
  const MediaSessionCallbacks({
    required this.isPlaying,
    required this.onPlay,
    required this.onPause,
    this.onTransientPause,
    required this.onStop,
    required this.onNext,
    required this.onPrevious,
  });

  final bool Function() isPlaying;
  final VoidCallback onPlay;
  final VoidCallback onPause;
  final VoidCallback? onTransientPause;
  final VoidCallback onStop;
  final VoidCallback onNext;
  final VoidCallback onPrevious;
}

/// Platform-agnostic bridge between [AudioPlaybackService] and OS media/focus APIs.
///
/// Desktop platforms (Linux, Windows, macOS) and `flutter test` use
/// [NoopMediaSessionBridge] so no Android-only platform channels are invoked.
abstract interface class MediaSessionBridge {
  Future<void> initialize();

  void bindCallbacks(MediaSessionCallbacks callbacks);

  Future<void> prepareForPlayback();

  Future<void> releaseAudioSession();

  void updateMetadata({
    required String id,
    required String title,
    required String album,
    String? artist,
    Uri? artUri,
  });

  void updatePlaybackState({
    required TtsPlaybackState playbackState,
    required int sentenceIndex,
    required int totalSentences,
    bool isLoadingAudio = false,
  });

  /// Emits when the user taps the persistent media notification.
  Stream<void> get onNotificationClicked;

  void clearTransientInterruption();

  Future<void> dispose();
}

/// Factory returning [AndroidMediaSessionBridge] on Android runtime, and
/// [NoopMediaSessionBridge] on desktop, web, and `flutter test`.
MediaSessionBridge createPlatformMediaSessionBridge() {
  final isFlutterTest = Platform.environment.containsKey('FLUTTER_TEST');
  if (!kIsWeb && Platform.isAndroid && !isFlutterTest) {
    return AndroidMediaSessionBridge();
  }
  return NoopMediaSessionBridge();
}

/// Safe no-op implementation used on Linux, Windows, macOS, Web, and unit tests.
class NoopMediaSessionBridge implements MediaSessionBridge {
  final StreamController<void> _notificationClickController =
      StreamController<void>.broadcast();

  @override
  Future<void> initialize() async {}

  @override
  void bindCallbacks(MediaSessionCallbacks callbacks) {}

  @override
  Future<void> prepareForPlayback() async {}

  @override
  Future<void> releaseAudioSession() async {}

  @override
  void updateMetadata({
    required String id,
    required String title,
    required String album,
    String? artist,
    Uri? artUri,
  }) {}

  @override
  void updatePlaybackState({
    required TtsPlaybackState playbackState,
    required int sentenceIndex,
    required int totalSentences,
    bool isLoadingAudio = false,
  }) {}

  @override
  Stream<void> get onNotificationClicked => _notificationClickController.stream;

  @override
  void clearTransientInterruption() {}

  @override
  Future<void> dispose() async {
    await _notificationClickController.close();
  }
}

/// Handles hardware/Bluetooth media button clicks including single, double,
/// and triple taps on single-button headsets (`MediaButton.media`).
class MediaButtonClickHandler {
  MediaButtonClickHandler({
    required this.getCallbacks,
    this.multiTapWindow = const Duration(milliseconds: 350),
  });

  final MediaSessionCallbacks? Function() getCallbacks;
  final Duration multiTapWindow;

  Timer? _tapTimer;
  int _tapCount = 0;

  void handleClick(MediaButton button) {
    final cb = getCallbacks();
    if (cb == null) return;

    switch (button) {
      case MediaButton.next:
        _resetPendingTaps();
        cb.onNext();
      case MediaButton.previous:
        _resetPendingTaps();
        cb.onPrevious();
      case MediaButton.media:
        _tapCount++;
        if (_tapCount >= 3) {
          _resetPendingTaps();
          cb.onPrevious();
          return;
        }
        _tapTimer?.cancel();
        _tapTimer = Timer(multiTapWindow, () {
          final count = _tapCount;
          _tapCount = 0;
          _tapTimer = null;
          final currentCb = getCallbacks();
          if (currentCb == null) return;
          if (count == 1) {
            if (currentCb.isPlaying()) {
              currentCb.onPause();
            } else {
              currentCb.onPlay();
            }
          } else if (count == 2) {
            currentCb.onNext();
          }
        });
    }
  }

  void _resetPendingTaps() {
    _tapTimer?.cancel();
    _tapTimer = null;
    _tapCount = 0;
  }

  void dispose() {
    _resetPendingTaps();
  }
}

/// Encapsulates Android audio-focus interruption and becoming-noisy policies.
class AudioFocusPolicyHandler {
  AudioFocusPolicyHandler({
    required this.getCallbacks,
  });

  final MediaSessionCallbacks? Function() getCallbacks;
  bool _pausedByTransientInterruption = false;

  @visibleForTesting
  bool get pausedByTransientInterruption => _pausedByTransientInterruption;

  void handleBecomingNoisy() {
    _pausedByTransientInterruption = false;
    final cb = getCallbacks();
    if (cb != null && cb.isPlaying()) {
      cb.onPause();
    }
  }

  void handleInterruption(AudioInterruptionEvent event) {
    final cb = getCallbacks();
    if (cb == null) return;

    if (event.begin) {
      final wasPlaying = cb.isPlaying();
      switch (event.type) {
        case AudioInterruptionType.duck:
        case AudioInterruptionType.pause:
          if (wasPlaying) {
            _pausedByTransientInterruption = true;
            final transientPause = cb.onTransientPause;
            if (transientPause != null) {
              transientPause();
            } else {
              cb.onPause();
            }
          }
        case AudioInterruptionType.unknown:
          _pausedByTransientInterruption = false;
          if (wasPlaying) {
            cb.onPause();
          }
      }
    } else {
      if (_pausedByTransientInterruption &&
          (event.type == AudioInterruptionType.duck ||
              event.type == AudioInterruptionType.pause)) {
        _pausedByTransientInterruption = false;
        cb.onPlay();
      }
    }
  }

  void clearTransientInterruption() {
    _pausedByTransientInterruption = false;
  }
}

/// Android implementation backed by `audio_service` (`MediaSessionCompat` +
/// foreground media playback service) and `audio_session` (`AudioManager` focus
/// + `ACTION_AUDIO_BECOMING_NOISY`).
class AndroidMediaSessionBridge implements MediaSessionBridge {
  static const MethodChannel _permissionsChannel = MethodChannel(
    'id.web.marcelio.kawi/permissions',
  );

  KawiAudioHandler? _handler;
  AudioSession? _audioSession;
  MediaSessionCallbacks? _callbacks;
  late final MediaButtonClickHandler _buttonClickHandler =
      MediaButtonClickHandler(getCallbacks: () => _callbacks);
  late final AudioFocusPolicyHandler _focusPolicyHandler =
      AudioFocusPolicyHandler(getCallbacks: () => _callbacks);

  MediaItem? _pendingMediaItem;
  PlaybackState? _pendingPlaybackState;

  Future<void>? _initFuture;
  bool _initialized = false;
  bool _requestedNotificationPermission = false;

  StreamSubscription<AudioInterruptionEvent>? _interruptionSub;
  StreamSubscription<void>? _becomingNoisySub;
  StreamSubscription<bool>? _notificationClickSub;

  final StreamController<void> _notificationClickController =
      StreamController<void>.broadcast();

  @override
  Stream<void> get onNotificationClicked => _notificationClickController.stream;

  @override
  void bindCallbacks(MediaSessionCallbacks callbacks) {
    _callbacks = callbacks;
    _handler?.callbacks = callbacks;
  }

  @override
  Future<void> initialize() {
    if (_initialized) return Future.value();
    _initFuture ??= _doInitialize();
    return _initFuture!;
  }

  Future<void> _doInitialize() async {
    try {
      _handler = await AudioService.init(
        builder: () => KawiAudioHandler(
          callbacks: _callbacks,
          buttonClickHandler: _buttonClickHandler,
        ),
        config: const AudioServiceConfig(
          androidNotificationChannelId: 'id.web.marcelio.kawi.channel.tts',
          androidNotificationChannelName: 'Audiobook & TTS Playback',
          androidNotificationChannelDescription:
              'Controls for offline text-to-speech playback',
          androidNotificationIcon: 'drawable/ic_notification',
          androidNotificationOngoing: true,
          artDownscaleWidth: 512,
          artDownscaleHeight: 512,
        ),
      );

      if (_pendingMediaItem != null) {
        _handler!.mediaItem.add(_pendingMediaItem!);
        _pendingMediaItem = null;
      }
      if (_pendingPlaybackState != null) {
        _handler!.playbackState.add(_pendingPlaybackState!);
        _pendingPlaybackState = null;
      }

      _notificationClickSub = AudioService.notificationClicked.listen((
        clicked,
      ) {
        if (clicked && !_notificationClickController.isClosed) {
          _notificationClickController.add(null);
        }
      });

      final session = await AudioSession.instance;
      await session.configure(const AudioSessionConfiguration.speech());
      _audioSession = session;

      _becomingNoisySub = session.becomingNoisyEventStream.listen((_) {
        AppLogger.d(
          '[AndroidMediaSessionBridge] Audio becoming noisy -> pausing TTS',
        );
        _focusPolicyHandler.handleBecomingNoisy();
      });

      _interruptionSub = session.interruptionEventStream.listen(
        _focusPolicyHandler.handleInterruption,
      );

      _initialized = true;
    } catch (e, st) {
      AppLogger.w(
        '[AndroidMediaSessionBridge] Initialization failed: $e',
        e,
        st,
      );
      _initFuture = null;
    }
  }

  @override
  Future<void> prepareForPlayback() async {
    await initialize();
    _focusPolicyHandler.clearTransientInterruption();

    if (!_requestedNotificationPermission) {
      _requestedNotificationPermission = true;
      try {
        await _permissionsChannel.invokeMethod<bool>(
          'requestNotificationPermission',
        );
      } catch (e) {
        AppLogger.d(
          '[AndroidMediaSessionBridge] Notification permission prompt skipped: $e',
        );
      }
    }

    try {
      final activated = await _audioSession?.setActive(true);
      if (activated == false) {
        AppLogger.w(
          '[AndroidMediaSessionBridge] Audio focus activation denied by system',
        );
      }
    } catch (e) {
      AppLogger.w('[AndroidMediaSessionBridge] Failed to activate session: $e');
    }
  }

  @override
  Future<void> releaseAudioSession() async {
    _focusPolicyHandler.clearTransientInterruption();
    try {
      await _audioSession?.setActive(false);
    } catch (e) {
      AppLogger.w(
        '[AndroidMediaSessionBridge] Failed to deactivate session: $e',
      );
    }
  }

  @override
  void updateMetadata({
    required String id,
    required String title,
    required String album,
    String? artist,
    Uri? artUri,
  }) {
    final item = MediaItem(
      id: id,
      title: title,
      album: album,
      artist: artist,
      artUri: artUri,
      displayTitle: title,
      displaySubtitle: artist,
    );
    final handler = _handler;
    if (handler == null) {
      _pendingMediaItem = item;
      return;
    }

    _pendingMediaItem = null;
    handler.mediaItem.add(item);
  }

  @override
  void updatePlaybackState({
    required TtsPlaybackState playbackState,
    required int sentenceIndex,
    required int totalSentences,
    bool isLoadingAudio = false,
  }) {
    final isPlaying = playbackState == TtsPlaybackState.playing;
    final processingState = switch (playbackState) {
      TtsPlaybackState.stopped => AudioProcessingState.idle,
      TtsPlaybackState.playing =>
        isLoadingAudio
            ? AudioProcessingState.buffering
            : AudioProcessingState.ready,
      TtsPlaybackState.paused => AudioProcessingState.ready,
      TtsPlaybackState.completed => AudioProcessingState.completed,
    };

    final controls = playbackState == TtsPlaybackState.stopped
        ? const <MediaControl>[]
        : <MediaControl>[
            MediaControl.skipToPrevious,
            isPlaying ? MediaControl.pause : MediaControl.play,
            MediaControl.skipToNext,
            MediaControl.stop,
          ];

    final nextState = PlaybackState(
      controls: controls,
      systemActions: const {
        MediaAction.playPause,
        MediaAction.play,
        MediaAction.pause,
        MediaAction.stop,
        MediaAction.skipToPrevious,
        MediaAction.skipToNext,
      },
      androidCompactActionIndices: controls.length >= 3 ? const [0, 1, 2] : null,
      processingState: processingState,
      playing: isPlaying,
      queueIndex: totalSentences > 0 ? sentenceIndex : null,
    );

    final handler = _handler;
    if (handler == null) {
      _pendingPlaybackState = nextState;
      return;
    }

    _pendingPlaybackState = null;
    handler.playbackState.add(nextState);
  }

  @override
  void clearTransientInterruption() {
    _focusPolicyHandler.clearTransientInterruption();
  }

  @override
  Future<void> dispose() async {
    _buttonClickHandler.dispose();
    await _interruptionSub?.cancel();
    await _becomingNoisySub?.cancel();
    await _notificationClickSub?.cancel();
    await _notificationClickController.close();
  }
}

@visibleForTesting
class KawiAudioHandler extends BaseAudioHandler {
  KawiAudioHandler({this.callbacks, this.buttonClickHandler});

  MediaSessionCallbacks? callbacks;
  final MediaButtonClickHandler? buttonClickHandler;

  @override
  Future<void> play() async {
    callbacks?.onPlay();
  }

  @override
  Future<void> pause() async {
    callbacks?.onPause();
  }

  @override
  Future<void> stop() async {
    callbacks?.onStop();
    await super.stop();
  }

  @override
  Future<void> skipToNext() async {
    callbacks?.onNext();
  }

  @override
  Future<void> skipToPrevious() async {
    callbacks?.onPrevious();
  }

  @override
  Future<void> click([MediaButton button = MediaButton.media]) async {
    final handler = buttonClickHandler;
    if (handler != null) {
      handler.handleClick(button);
      return;
    }
    await super.click(button);
  }

  @override
  Future<void> onNotificationDeleted() async {
    await stop();
  }

  @override
  Future<void> onTaskRemoved() async {
    if (callbacks?.isPlaying() != true) {
      await stop();
    }
    await super.onTaskRemoved();
  }
}
