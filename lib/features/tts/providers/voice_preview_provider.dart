import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/tts_models.dart';
import '../services/audio_playback_service.dart';
import 'tts_provider.dart';

/// Lazy Riverpod notifier exposing [VoicePreviewState] for auditioning
/// installed TTS voices without eagerly instantiating [AudioPlayer].
class VoicePreviewNotifier extends Notifier<VoicePreviewState> {
  ValueNotifier<VoicePreviewState>? _boundNotifier;
  VoidCallback? _boundListener;
  AudioPlaybackService? _service;
  bool _isDisposed = false;

  @override
  VoicePreviewState build() {
    _isDisposed = false;
    ref.onDispose(() {
      _isDisposed = true;
      _detach();
    });
    return const VoicePreviewState.idle();
  }

  /// Toggles live preview for [voice]: stops if currently loading/playing that
  /// voice, otherwise cancels any prior preview and starts auditioning [voice].
  Future<void> togglePreview(TtsVoiceModel voice) async {
    if (state.isActiveForVoice(voice.id)) {
      stopPreview();
      return;
    }
    await startPreview(voice);
  }

  /// Synthesizes and plays the short preview sample for an installed [voice].
  ///
  /// Lazily attaches to [ttsServiceProvider] only on user action so read-only
  /// screens and widget tests never construct [AudioPlayer] eagerly.
  Future<void> startPreview(TtsVoiceModel voice) async {
    if (!voice.isInstalled || _isDisposed) return;

    final service = ref.read(ttsServiceProvider);
    _attach(service);
    final rate = service.currentState.speechRate;
    final pitch = service.currentState.pitch;
    await service.previewVoice(voice, rate: rate, pitch: pitch);
  }

  /// Cancels any active or loading preview safely.
  ///
  /// Never instantiates [ttsServiceProvider] if no preview has been started.
  void stopPreview({bool unloadNonActivePreviewEngine = false}) {
    final service = _service;
    if (service != null) {
      service.stopPreview(
        unloadNonActivePreviewEngine: unloadNonActivePreviewEngine,
      );
      return;
    }
    if (!_isDisposed && state.status != VoicePreviewStatus.idle) {
      state = const VoicePreviewState.idle();
    }
  }

  /// Clears a transient preview error banner back to idle.
  void clearError() {
    if (!_isDisposed && state.status == VoicePreviewStatus.error) {
      final service = _service;
      if (service != null) {
        service.stopPreview();
      } else {
        state = const VoicePreviewState.idle();
      }
    }
  }

  void _attach(AudioPlaybackService service) {
    final notifier = service.previewStateNotifier;
    if (identical(_boundNotifier, notifier) && identical(_service, service)) {
      return;
    }
    _detach();
    _service = service;
    _boundNotifier = notifier;
    _boundListener = () {
      if (!_isDisposed) {
        state = notifier.value;
      }
    };
    notifier.addListener(_boundListener!);
    state = notifier.value;
  }

  void _detach() {
    if (_boundNotifier != null && _boundListener != null) {
      _boundNotifier!.removeListener(_boundListener!);
    }
    _boundNotifier = null;
    _boundListener = null;
    _service = null;
  }
}

final voicePreviewProvider =
    NotifierProvider<VoicePreviewNotifier, VoicePreviewState>(
      VoicePreviewNotifier.new,
    );
