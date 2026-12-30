import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/database/database_provider.dart';
import '../models/tts_models.dart';
import '../services/kokoro_model_storage.dart';
import '../services/tts_engine_bridge.dart';
import '../services/voice_manager_service.dart';
import 'tts_provider.dart';
import 'voice_preview_provider.dart';

/// State of voice model management.
class VoiceManagerState {
  const VoiceManagerState({
    this.voices = const [],
    this.activeVoice,
    this.lastKokoroVoiceId,
    this.isLoading = false,
    this.downloadingModelId,
    this.downloadProgress = 0.0,
    this.downloadStatus = '',
    this.totalDiskUsageBytes = 0,
    this.kokoroBundleBytes = 0,
    this.sharedPhonemeDataBytes = 0,
    this.errorMessage,
  });

  final List<TtsVoiceModel> voices;
  final TtsVoiceModel? activeVoice;
  final String? lastKokoroVoiceId;
  final bool isLoading;
  final String? downloadingModelId;
  final double downloadProgress;
  final String downloadStatus;
  final int totalDiskUsageBytes;
  final int kokoroBundleBytes;
  final int sharedPhonemeDataBytes;
  final String? errorMessage;

  bool get hasInstalledModels => voices.any((v) => v.isInstalled);
  List<TtsVoiceModel> get installedVoices =>
      voices.where((v) => v.isInstalled).toList();
  List<TtsVoiceModel> get availableVoices =>
      voices.where((v) => !v.isInstalled).toList();

  bool get isKokoroInstalled =>
      voices.any((v) => v.engineType == TtsEngineType.kokoro && v.isInstalled);
  bool get isKokoroDownloading =>
      downloadingModelId == 'kokoro-engine' ||
      downloadingModelId?.startsWith('kokoro') == true;
  List<TtsVoiceModel> get kokoroVoices =>
      voices.where((v) => v.engineType == TtsEngineType.kokoro).toList();
  List<TtsVoiceModel> get installedKokoroVoices => voices
      .where((v) => v.engineType == TtsEngineType.kokoro && v.isInstalled)
      .toList();
  List<TtsVoiceModel> get installedNonKokoroVoices => voices
      .where((v) => v.engineType != TtsEngineType.kokoro && v.isInstalled)
      .toList();
  List<TtsVoiceModel> get piperVoices =>
      voices.where((v) => v.engineType == TtsEngineType.piper).toList();
  List<TtsVoiceModel> get installedPiperVoices => voices
      .where((v) => v.engineType == TtsEngineType.piper && v.isInstalled)
      .toList();

  /// Installed model count treating the shared Kokoro bundle as 1 engine unit
  /// rather than 6 separate downloadable models.
  int get installedEngineAndVoiceCount =>
      installedPiperVoices.length + (isKokoroInstalled ? 1 : 0);

  /// Measured on-disk size for the shared Kokoro bundle (falls back to the
  /// first installed Kokoro entry size for static test states).
  int get effectiveKokoroBundleBytes => kokoroBundleBytes > 0
      ? kokoroBundleBytes
      : (installedKokoroVoices.firstOrNull?.sizeBytes ?? 0);

  /// Unambiguous summary of installed TTS engines/voices (e.g.
  /// `Kokoro (6 styles) + 2 Piper` or `1 Piper voice`).
  String get installedSummaryLabel {
    final kokoroInstalled = isKokoroInstalled;
    final kokoroStyles = installedKokoroVoices.length;
    final piperCount = installedPiperVoices.length;
    final otherCount = voices
        .where(
          (v) =>
              v.isInstalled &&
              v.engineType != TtsEngineType.kokoro &&
              v.engineType != TtsEngineType.piper,
        )
        .length;

    final parts = <String>[
      if (kokoroInstalled)
        kokoroStyles > 0
            ? 'Kokoro ($kokoroStyles ${kokoroStyles == 1 ? 'style' : 'styles'})'
            : 'Kokoro',
      if (piperCount > 0)
        '$piperCount Piper ${piperCount == 1 ? 'voice' : 'voices'}',
      if (otherCount > 0)
        '$otherCount other',
    ];
    return parts.isEmpty ? 'None' : parts.join(' + ');
  }

  /// Resolves the installed Kokoro speaker to activate when switching to the
  /// Kokoro engine: active Kokoro voice -> last-used Kokoro speaker -> default
  /// `af` voice -> first installed Kokoro voice.
  TtsVoiceModel? get preferredKokoroVoice {
    final installedKokoro = installedKokoroVoices;
    if (installedKokoro.isEmpty) return null;

    final current = activeVoice;
    if (current != null &&
        current.engineType == TtsEngineType.kokoro &&
        installedKokoro.any((v) => v.id == current.id)) {
      return installedKokoro.firstWhere((v) => v.id == current.id);
    }

    final rememberedId = lastKokoroVoiceId;
    if (rememberedId != null) {
      final remembered = installedKokoro
          .where((v) => v.id == rememberedId)
          .firstOrNull;
      if (remembered != null) return remembered;
    }

    return installedKokoro
            .where(
              (v) =>
                  v.id == 'kokoro-default' ||
                  v.voiceStyle == 'Default' ||
                  v.name.contains('(af)'),
            )
            .firstOrNull ??
        installedKokoro.first;
  }

  String get downloadPercentage =>
      '${(downloadProgress * 100).clamp(0, 100).toInt()}%';

  VoiceManagerState copyWith({
    List<TtsVoiceModel>? voices,
    TtsVoiceModel? activeVoice,
    bool clearActiveVoice = false,
    String? lastKokoroVoiceId,
    bool clearLastKokoroVoiceId = false,
    bool? isLoading,
    String? downloadingModelId,
    bool clearDownloading = false,
    double? downloadProgress,
    String? downloadStatus,
    int? totalDiskUsageBytes,
    int? kokoroBundleBytes,
    int? sharedPhonemeDataBytes,
    String? errorMessage,
  }) {
    return VoiceManagerState(
      voices: voices ?? this.voices,
      activeVoice: clearActiveVoice ? null : (activeVoice ?? this.activeVoice),
      lastKokoroVoiceId: clearLastKokoroVoiceId
          ? null
          : (lastKokoroVoiceId ?? this.lastKokoroVoiceId),
      isLoading: isLoading ?? this.isLoading,
      downloadingModelId: clearDownloading
          ? null
          : (downloadingModelId ?? this.downloadingModelId),
      downloadProgress: downloadProgress ?? this.downloadProgress,
      downloadStatus: downloadStatus ?? this.downloadStatus,
      totalDiskUsageBytes: totalDiskUsageBytes ?? this.totalDiskUsageBytes,
      kokoroBundleBytes: kokoroBundleBytes ?? this.kokoroBundleBytes,
      sharedPhonemeDataBytes:
          sharedPhonemeDataBytes ?? this.sharedPhonemeDataBytes,
      errorMessage: errorMessage,
    );
  }
}

/// Service provider.
final voiceManagerServiceProvider = Provider<VoiceManagerService>((ref) {
  return VoiceManagerService();
});

/// Voice manager notifier.
class VoiceManagerNotifier extends Notifier<VoiceManagerState> {
  @override
  VoiceManagerState build() {
    // Initial scan triggered asynchronously
    Future.microtask(refresh);
    return const VoiceManagerState(isLoading: true);
  }

  VoiceManagerService get _service => ref.read(voiceManagerServiceProvider);

  Future<void> refresh({bool showLoading = true}) async {
    if (showLoading) {
      state = state.copyWith(isLoading: true);
    }
    try {
      final voices = await _service.loadAllVoices();
      final isKokoroInstalled = voices.any(
        (v) => v.engineType == TtsEngineType.kokoro && v.isInstalled,
      );
      final storageSummary = await _service.calculateStorageSummary(
        isKokoroInstalled: isKokoroInstalled,
      );
      if (!ref.mounted) return;

      String? savedVoiceId;
      String? savedLastKokoroId;
      try {
        final db = ref.read(databaseProvider);
        savedVoiceId = await db.getSetting('active_voice_id');
        savedLastKokoroId = await db.getSetting('last_kokoro_voice_id');
      } catch (e) {
        debugPrint('Failed to read active voice setting: $e');
      }
      if (!ref.mounted) return;

      TtsVoiceModel? active;
      if (savedVoiceId != null) {
        active = voices
            .where((v) => v.id == savedVoiceId && v.isInstalled)
            .firstOrNull;
      }

      if (active == null) {
        final currentActiveId = state.activeVoice?.id;
        if (currentActiveId != null &&
            voices.any((v) => v.id == currentActiveId && v.isInstalled)) {
          active = voices.firstWhere((v) => v.id == currentActiveId);
        }
      }

      // If active voice is Kokoro but Kokoro is unsupported, fall back to installed Piper
      if (active != null &&
          active.engineType == TtsEngineType.kokoro &&
          !KokoroEngineBridge.isKokoroSupported) {
        final installed = voices.where((v) => v.isInstalled).toList();
        final piperVoice = installed
            .where((v) => v.engineType == TtsEngineType.piper)
            .firstOrNull;
        if (piperVoice != null) {
          active = piperVoice;
          try {
            final db = ref.read(databaseProvider);
            db.setSetting('active_voice_id', active.id);
            db.setSetting('active_voice_engine', active.engineType.name);
          } catch (_) {}
        }
      }

      if (active == null) {
        // Fallback: Piper ('piper-en_US-lessac-medium') if installed, or any installed Piper, or null
        final installed = voices.where((v) => v.isInstalled).toList();
        active = installed
            .where((v) => v.id == 'piper-en_US-lessac-medium')
            .firstOrNull;
        active ??= installed
            .where((v) => v.engineType == TtsEngineType.piper)
            .firstOrNull;
      }

      String? effectiveLastKokoroId =
          savedLastKokoroId ?? state.lastKokoroVoiceId;
      if (state.activeVoice?.engineType == TtsEngineType.kokoro) {
        effectiveLastKokoroId ??= state.activeVoice!.id;
      }
      if (active != null && active.engineType == TtsEngineType.kokoro) {
        effectiveLastKokoroId = active.id;
      } else if (effectiveLastKokoroId == null &&
          savedVoiceId != null &&
          voices.any(
            (v) => v.id == savedVoiceId && v.engineType == TtsEngineType.kokoro,
          )) {
        effectiveLastKokoroId = savedVoiceId;
      }

      state = state.copyWith(
        voices: voices,
        activeVoice: active,
        clearActiveVoice: active == null,
        lastKokoroVoiceId: effectiveLastKokoroId,
        totalDiskUsageBytes: storageSummary.totalDiskUsageBytes,
        kokoroBundleBytes: storageSummary.kokoroBundleBytes,
        sharedPhonemeDataBytes: storageSummary.sharedPhonemeDataBytes,
        isLoading: false,
      );
    } catch (e) {
      if (ref.mounted) {
        state = state.copyWith(
          isLoading: false,
          errorMessage: 'Failed to scan voice models: $e',
        );
      }
    }
  }

  void selectVoice(TtsVoiceModel voice, {bool initializeImmediately = false}) {
    if (!voice.isInstalled) return;
    final previousKokoroId =
        state.activeVoice?.engineType == TtsEngineType.kokoro
        ? state.activeVoice!.id
        : state.lastKokoroVoiceId;
    final nextLastKokoroId = voice.engineType == TtsEngineType.kokoro
        ? voice.id
        : previousKokoroId;
    state = state.copyWith(
      activeVoice: voice,
      lastKokoroVoiceId: nextLastKokoroId,
    );
    ref
        .read(ttsServiceProvider)
        .setActiveVoice(voice, initializeImmediately: initializeImmediately);
    try {
      final db = ref.read(databaseProvider);
      db.setSetting('active_voice_id', voice.id);
      db.setSetting('active_voice_engine', voice.engineType.name);
      if (nextLastKokoroId != null) {
        db.setSetting('last_kokoro_voice_id', nextLastKokoroId);
      }
    } catch (e) {
      debugPrint('Failed to persist active voice setting: $e');
    }
  }

  /// Selects the Kokoro engine using the user's last-used Kokoro speaker style
  /// (or defaulting to `af` / `kokoro-default`). No-op if Kokoro is already
  /// active unless [initializeImmediately] is true.
  void selectKokoroEngine({bool initializeImmediately = false}) {
    if (!initializeImmediately &&
        state.activeVoice?.engineType == TtsEngineType.kokoro) {
      return;
    }
    final target = state.preferredKokoroVoice;
    if (target != null) {
      selectVoice(target, initializeImmediately: initializeImmediately);
    }
  }

  void cancelDownload() {
    if (state.downloadingModelId == null) return;
    _service.cancelActiveDownload();
    state = state.copyWith(
      clearDownloading: true,
      downloadProgress: 0.0,
      downloadStatus: '',
    );
  }

  Future<void> downloadVoice(TtsVoiceModel voice) async {
    if (state.downloadingModelId != null) return;

    state = state.copyWith(
      downloadingModelId: voice.id,
      downloadProgress: 0.05,
      downloadStatus: 'Starting download...',
    );

    try {
      if (voice.engineType == TtsEngineType.kokoro) {
        await _service.downloadKokoroModel(
          onProgress: (progress, status) {
            if (!ref.mounted || state.downloadingModelId != voice.id) return;
            state = state.copyWith(
              downloadProgress: progress,
              downloadStatus: status,
            );
          },
        );
      } else {
        await _service.downloadPiperModel(
          voice,
          onProgress: (progress, status) {
            if (!ref.mounted || state.downloadingModelId != voice.id) return;
            state = state.copyWith(
              downloadProgress: progress,
              downloadStatus: status,
            );
          },
        );
      }

      if (!ref.mounted) return;
      state = state.copyWith(
        clearDownloading: true,
        downloadProgress: 0.0,
        downloadStatus: '',
      );
      await refresh(showLoading: false);

      // Auto-select downloaded voice if no active voice
      if (state.activeVoice == null) {
        final updatedVoice = state.voices
            .where((v) => v.id == voice.id)
            .firstOrNull;
        if (updatedVoice != null && updatedVoice.isInstalled) {
          selectVoice(updatedVoice);
        }
      }
    } on DownloadCancelledException {
      if (!ref.mounted) return;
      state = state.copyWith(
        clearDownloading: true,
        downloadProgress: 0.0,
        downloadStatus: '',
      );
    } catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(
        clearDownloading: true,
        downloadProgress: 0.0,
        downloadStatus: '',
        errorMessage: 'Download failed: $e',
      );
    }
  }

  Future<void> deleteVoice(TtsVoiceModel voice) async {
    try {
      if (ref.exists(voicePreviewProvider)) {
        ref
            .read(voicePreviewProvider.notifier)
            .stopPreview(unloadNonActivePreviewEngine: true);
      }
      if (ref.exists(ttsServiceProvider)) {
        final service = ref.read(ttsServiceProvider);
        final active = state.activeVoice;
        if (active?.id == voice.id ||
            (voice.engineType == TtsEngineType.kokoro &&
                active?.engineType == TtsEngineType.kokoro)) {
          service.unloadIdleEngine();
        }
      }
      await _service.deleteVoiceModel(voice);
      await refresh(showLoading: false);
    } catch (e) {
      state = state.copyWith(errorMessage: 'Failed to delete voice: $e');
    }
  }

  Future<void> downloadKokoroEngine() async {
    final kokoroVoice =
        state.kokoroVoices.firstOrNull ??
        const TtsVoiceModel(
          id: 'kokoro-default',
          name: 'Kokoro - Default (af)',
          engineType: TtsEngineType.kokoro,
        );
    await downloadVoice(kokoroVoice);
  }
}

final voiceManagerProvider =
    NotifierProvider<VoiceManagerNotifier, VoiceManagerState>(
      VoiceManagerNotifier.new,
    );

final hasInstalledTtsModelsProvider = Provider<bool>((ref) {
  return ref.watch(voiceManagerProvider).hasInstalledModels;
});
