import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../../core/utils/app_data_directory.dart';
import '../../../core/utils/logger.dart';
import '../models/tts_models.dart';
import 'kokoro_model_storage.dart';
import 'tts_engine_bridge.dart';

/// Asynchronous on-disk storage breakdown for installed TTS assets.
@immutable
class TtsStorageSummary {
  const TtsStorageSummary({
    this.kokoroBundleBytes = 0,
    this.sharedPhonemeDataBytes = 0,
    this.piperVoiceBytesById = const {},
    this.totalDiskUsageBytes = 0,
  });

  final int kokoroBundleBytes;
  final int sharedPhonemeDataBytes;
  final Map<String, int> piperVoiceBytesById;
  final int totalDiskUsageBytes;
}

/// Service for managing local TTS voice models (downloading, switching, deleting).
class VoiceManagerService {
  VoiceManagerService({
    this._piperDirProvider,
    this._kokoroBaseDirProvider,
  });

  final Future<String> Function()? _piperDirProvider;
  final Future<String> Function()? _kokoroBaseDirProvider;
  final KokoroModelStorage _kokoroStorage = KokoroModelStorage();
  http.Client? _activePiperClient;
  bool _isPiperCancelled = false;

  /// Cancels any active Kokoro or Piper model download.
  void cancelActiveDownload() {
    _isPiperCancelled = true;
    _activePiperClient?.close();
    _activePiperClient = null;
    _kokoroStorage.cancelDownload();
  }

  // Curated list of downloadable Piper models from huggingface/rhasspy
  static const List<TtsVoiceModel> _catalogPiperVoices = [
    TtsVoiceModel(
      id: 'piper-en_US-lessac-medium',
      name: 'Piper - Lessac',
      engineType: TtsEngineType.piper,
      isDefault: true,
      sizeBytes: 36 * 1024 * 1024,
      downloadUrl: 'https://huggingface.co/rhasspy/piper-voices/resolve/v1.0.0/en/en_US/lessac/medium/en_US-lessac-medium.onnx',
      description:
          'Clear, natural American English female voice (VITS, ~36 MB).',
    ),
    TtsVoiceModel(
      id: 'piper-en_US-amy-medium',
      name: 'Piper - Amy',
      engineType: TtsEngineType.piper,
      sizeBytes: 35 * 1024 * 1024,
      downloadUrl: 'https://huggingface.co/rhasspy/piper-voices/resolve/v1.0.0/en/en_US/amy/medium/en_US-amy-medium.onnx',
      description:
          'Warm, expressive American English female voice (VITS, ~35 MB).',
    ),
    TtsVoiceModel(
      id: 'piper-en_US-ryan-medium',
      name: 'Piper - Ryan',
      engineType: TtsEngineType.piper,
      sizeBytes: 35 * 1024 * 1024,
      downloadUrl: 'https://huggingface.co/rhasspy/piper-voices/resolve/v1.0.0/en/en_US/ryan/medium/en_US-ryan-medium.onnx',
      description: 'Articulate American English male voice (VITS, ~35 MB).',
    ),
    TtsVoiceModel(
      id: 'piper-en_GB-alba-medium',
      name: 'Piper - Alba',
      engineType: TtsEngineType.piper,
      locale: 'en-GB',
      sizeBytes: 34 * 1024 * 1024,
      downloadUrl: 'https://huggingface.co/rhasspy/piper-voices/resolve/v1.0.0/en/en_GB/alba/medium/en_GB-alba-medium.onnx',
      description: 'Crisp British English female voice (VITS, ~34 MB).',
    ),
  ];

  static const List<TtsVoiceModel> _catalogKokoroVoices = [
    TtsVoiceModel(
      id: 'kokoro-default',
      name: 'Kokoro - Default (af)',
      engineType: TtsEngineType.kokoro,
      voiceStyle: 'Default',
      sizeBytes: 86 * 1024 * 1024,
      description:
          'Default Kokoro 82M quantized neural diffusion voice (~86 MB).',
    ),
    TtsVoiceModel(
      id: 'kokoro-bella',
      name: 'Kokoro - Bella (af_bella)',
      engineType: TtsEngineType.kokoro,
      voiceStyle: 'Bella',
      sizeBytes: 86 * 1024 * 1024,
      description: 'Expressive American English female voice (af_bella).',
    ),
    TtsVoiceModel(
      id: 'kokoro-nicole',
      name: 'Kokoro - Nicole (af_nicole)',
      engineType: TtsEngineType.kokoro,
      voiceStyle: 'Nicole',
      sizeBytes: 86 * 1024 * 1024,
      description: 'Warm American English female voice (af_nicole).',
    ),
    TtsVoiceModel(
      id: 'kokoro-sarah',
      name: 'Kokoro - Sarah (af_sarah)',
      engineType: TtsEngineType.kokoro,
      voiceStyle: 'Sarah',
      sizeBytes: 86 * 1024 * 1024,
      description: 'Clear American English female voice (af_sarah).',
    ),
    TtsVoiceModel(
      id: 'kokoro-adam',
      name: 'Kokoro - Adam (am_adam)',
      engineType: TtsEngineType.kokoro,
      voiceStyle: 'Adam',
      sizeBytes: 86 * 1024 * 1024,
      description: 'Articulate American English male voice (am_adam).',
    ),
    TtsVoiceModel(
      id: 'kokoro-michael',
      name: 'Kokoro - Michael (am_michael)',
      engineType: TtsEngineType.kokoro,
      voiceStyle: 'Michael',
      sizeBytes: 86 * 1024 * 1024,
      description: 'Natural American English male voice (am_michael).',
    ),
  ];

  Future<String> _getKokoroBaseDirectoryPath() async {
    final override = _kokoroBaseDirProvider;
    if (override != null) {
      return override();
    }
    if (_kokoroStorage.kokoroBaseDir.isNotEmpty) {
      return _kokoroStorage.kokoroBaseDir;
    }
    final appDir = await getKawiDataDirectory();
    return p.join(appDir.path, 'kokoro');
  }

  Future<String> _getKokoroDirectoryPath() async {
    if (_kokoroBaseDirProvider != null) {
      return p.join(await _kokoroBaseDirProvider(), 'Kokoro-82M-ONNX');
    }
    if (_kokoroStorage.modelDir.isNotEmpty) {
      return _kokoroStorage.modelDir;
    }
    return p.join(await _getKokoroBaseDirectoryPath(), 'Kokoro-82M-ONNX');
  }

  Future<String> _getPiperDirectoryPath() async {
    final override = _piperDirProvider;
    if (override != null) {
      final path = await override();
      final piperDir = Directory(path);
      if (!await piperDir.exists()) {
        await piperDir.create(recursive: true);
      }
      return piperDir.path;
    }
    final appDir = await getApplicationSupportDirectory();
    final piperDir = Directory(p.join(appDir.path, 'piper_models'));
    if (!await piperDir.exists()) {
      await piperDir.create(recursive: true);
    }
    return piperDir.path;
  }

  Future<int> _directorySizeExcludingPartFiles(Directory dir) async {
    if (!await dir.exists()) return 0;
    var total = 0;
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is File && !entity.path.endsWith('.part')) {
        total += await entity.length();
      }
    }
    return total;
  }

  /// Scans local disk asynchronously and returns exact byte sizes for Piper
  /// voices (`.onnx` + `.onnx.json` + sidecars, excluding `.part` files), the
  /// shared Kokoro bundle (`Kokoro-82M-ONNX/` + `espeak-ng-data/`), and the
  /// non-double-counted total disk usage.
  Future<TtsStorageSummary> calculateStorageSummary({
    required bool isKokoroInstalled,
  }) async {
    var allPiperNonPartBytes = 0;
    final piperBytesById = <String, int>{};
    var kokoroModelDirBytes = 0;
    var espeakDataBytes = 0;

    try {
      final piperDir = Directory(await _getPiperDirectoryPath());
      if (await piperDir.exists()) {
        final voiceIds = _catalogPiperVoices.map((v) => v.id).toList();
        await for (final entity in piperDir.list(followLinks: false)) {
          if (entity is! File) continue;
          final name = p.basename(entity.path);
          if (name.endsWith('.part')) continue;
          final len = await entity.length();
          allPiperNonPartBytes += len;
          for (final id in voiceIds) {
            if (name == '$id.onnx' || name.startsWith('$id.onnx.')) {
              piperBytesById[id] = (piperBytesById[id] ?? 0) + len;
              break;
            }
          }
        }
      }

      final kokoroBase = await _getKokoroBaseDirectoryPath();
      kokoroModelDirBytes = await _directorySizeExcludingPartFiles(
        Directory(p.join(kokoroBase, 'Kokoro-82M-ONNX')),
      );
      espeakDataBytes = await _directorySizeExcludingPartFiles(
        Directory(p.join(kokoroBase, 'espeak-ng-data')),
      );
    } catch (e) {
      debugPrint('[VoiceManagerService] Error calculating storage summary: $e');
    }

    final kokoroBundleBytes = isKokoroInstalled
        ? (kokoroModelDirBytes + espeakDataBytes)
        : 0;
    final sharedPhonemeDataBytes = isKokoroInstalled ? 0 : espeakDataBytes;
    final total =
        allPiperNonPartBytes + kokoroModelDirBytes + espeakDataBytes;

    return TtsStorageSummary(
      kokoroBundleBytes: kokoroBundleBytes,
      sharedPhonemeDataBytes: sharedPhonemeDataBytes,
      piperVoiceBytesById: Map<String, int>.unmodifiable(piperBytesById),
      totalDiskUsageBytes: total,
    );
  }

  /// Scans local disk and returns all voices with their installed status and
  /// actual on-disk byte sizes (falling back to catalog estimates only when
  /// a model is not installed).
  Future<List<TtsVoiceModel>> loadAllVoices() async {
    final list = <TtsVoiceModel>[];

    // Non-blocking Kokoro model status check (checks existence & size rather than hashing 85MB on UI thread)
    bool kokoroReady = false;
    String? resolvedKokoroPath;
    if (KokoroEngineBridge.isKokoroSupported) {
      try {
        final kokoroDir = await _getKokoroDirectoryPath();
        final modelFile = File(p.join(kokoroDir, 'model_quantized.onnx'));
        if (await modelFile.exists() &&
            await modelFile.length() > 10 * 1024 * 1024) {
          kokoroReady = true;
          resolvedKokoroPath = modelFile.path;
        }
      } catch (_) {
        kokoroReady = false;
      }
    }

    final summary = await calculateStorageSummary(
      isKokoroInstalled: kokoroReady,
    );

    for (final kv in _catalogKokoroVoices) {
      list.add(
        kv.copyWith(
          isInstalled: kokoroReady,
          sizeBytes: kokoroReady && summary.kokoroBundleBytes > 0
              ? summary.kokoroBundleBytes
              : kv.sizeBytes,
          localPath: kokoroReady ? resolvedKokoroPath : null,
          description: KokoroEngineBridge.isKokoroSupported
              ? kv.description
              : 'Kokoro engine unsupported on this runtime. Piper fallback active.',
        ),
      );
    }

    // Check Piper models on disk (must have BOTH .onnx and .onnx.json config)
    final piperDir = await _getPiperDirectoryPath();
    for (final pv in _catalogPiperVoices) {
      final modelFile = File(p.join(piperDir, '${pv.id}.onnx'));
      final configFile = File(p.join(piperDir, '${pv.id}.onnx.json'));
      final modelExists = await modelFile.exists();
      final configExists = modelExists && await configFile.exists();
      final modelLen = modelExists ? await modelFile.length() : 0;
      final configLen = configExists ? await configFile.length() : 0;
      final isInstalled = modelLen > 0 && configLen > 0;
      final measured = summary.piperVoiceBytesById[pv.id] ?? 0;
      final actualSize = isInstalled
          ? (measured > 0 ? measured : (modelLen + configLen))
          : pv.sizeBytes;

      list.add(
        pv.copyWith(
          isInstalled: isInstalled,
          sizeBytes: actualSize,
          localPath: isInstalled ? modelFile.path : null,
        ),
      );
    }

    return list;
  }

  /// Downloads the Kokoro model assets (INT8 quantized ONNX model + voice vectors).
  Future<void> downloadKokoroModel({
    void Function(double progress, String status)? onProgress,
  }) async {
    onProgress?.call(0.05, 'Downloading Kokoro 82M INT8 (~85 MB)...');
    await _kokoroStorage.download(
      onProgress: (p, status) {
        onProgress?.call(p * 0.9, status);
      },
    );
    onProgress?.call(0.92, 'Configuring phoneme dictionaries...');
    await _kokoroStorage.ensureEspeakData();
    onProgress?.call(1.0, 'Kokoro engine ready');
  }

  /// Downloads a Piper ONNX model and its required JSON config with progress tracking.
  Future<void> downloadPiperModel(
    TtsVoiceModel model, {
    void Function(double progress, String status)? onProgress,
  }) async {
    if (model.downloadUrl == null) {
      throw ArgumentError('Model has no downloadUrl');
    }

    _isPiperCancelled = false;
    final piperDir = await _getPiperDirectoryPath();
    final targetFile = File(p.join(piperDir, '${model.id}.onnx'));
    final partFile = File('${targetFile.path}.part');
    final configFile = File(p.join(piperDir, '${model.id}.onnx.json'));

    if (partFile.existsSync()) {
      partFile.deleteSync();
    }

    onProgress?.call(0.05, 'Starting download...');

    final client = http.Client();
    _activePiperClient = client;
    IOSink? sink;
    try {
      final request = http.Request('GET', Uri.parse(model.downloadUrl!));
      final response = await client.send(request);
      if (_isPiperCancelled) {
        throw const DownloadCancelledException();
      }
      if (response.statusCode != 200) {
        throw StateError('Failed to download model: HTTP ${response.statusCode}');
      }

      final totalBytes = response.contentLength ?? model.sizeBytes;
      var receivedBytes = 0;

      sink = partFile.openWrite();
      await for (final chunk in response.stream) {
        if (_isPiperCancelled) {
          throw const DownloadCancelledException();
        }
        sink.add(chunk);
        receivedBytes += chunk.length;
        if (totalBytes > 0) {
          final progress = (receivedBytes / totalBytes).clamp(0.05, 0.90);
          onProgress?.call(
            progress,
            'Downloading ${(receivedBytes / (1024 * 1024)).toStringAsFixed(1)} MB...',
          );
        }
      }
      await sink.flush();
      await sink.close();
      sink = null;

      if (_isPiperCancelled) {
        throw const DownloadCancelledException();
      }

      // Download the required json config file into the same folder
      final configUrl = '${model.downloadUrl!}.json';
      onProgress?.call(0.92, 'Downloading phoneme config (.json)...');
      final configResp = await client.get(Uri.parse(configUrl));
      if (_isPiperCancelled) {
        throw const DownloadCancelledException();
      }
      if (configResp.statusCode == 200 && configResp.bodyBytes.isNotEmpty) {
        await configFile.writeAsBytes(configResp.bodyBytes, flush: true);
        AppLogger.i(
          '>>> [VOICE MANAGER] Saved Piper config: ${configFile.path} (${configResp.bodyBytes.length} bytes) <<<',
        );
      } else {
        throw StateError(
          'Failed to download Piper phoneme config (.json): HTTP ${configResp.statusCode}',
        );
      }

      if (targetFile.existsSync()) targetFile.deleteSync();
      partFile.renameSync(targetFile.path);

      // Verify BOTH files exist and are non-empty
      if (!targetFile.existsSync() ||
          targetFile.lengthSync() == 0 ||
          !configFile.existsSync() ||
          configFile.lengthSync() == 0) {
        throw StateError('Piper voice files validation failed after download.');
      }

      AppLogger.i(
        '>>> [VOICE MANAGER] Piper model & config successfully verified: ${targetFile.path} (${targetFile.lengthSync()} bytes), ${configFile.path} (${configFile.lengthSync()} bytes) <<<',
      );

      onProgress?.call(1.0, 'Download complete');
    } catch (e) {
      try {
        await sink?.close();
      } catch (_) {}
      if (partFile.existsSync()) {
        try {
          partFile.deleteSync();
        } catch (_) {}
      }
      if (_isPiperCancelled && configFile.existsSync() && !targetFile.existsSync()) {
        try {
          configFile.deleteSync();
        } catch (_) {}
      }
      if (_isPiperCancelled && e is! DownloadCancelledException) {
        throw const DownloadCancelledException();
      }
      rethrow;
    } finally {
      if (identical(_activePiperClient, client)) {
        _activePiperClient = null;
      }
      client.close();
    }
  }

  /// Deletes a voice model from disk to reclaim storage.
  /// Works for both Piper models and the default Kokoro model.
  Future<void> deleteVoiceModel(TtsVoiceModel model) async {
    if (model.engineType == TtsEngineType.kokoro) {
      // Delete Kokoro model directory entirely
      final kokoroDir = Directory(await _getKokoroDirectoryPath());
      if (kokoroDir.existsSync()) {
        kokoroDir.deleteSync(recursive: true);
      }
      // Also delete any ready marker or espeak data if desired
      final kokoroBase = kokoroDir.parent;
      if (kokoroBase.existsSync()) {
        try {
          kokoroBase.deleteSync(recursive: true);
        } catch (_) {}
      }
    } else if (model.engineType == TtsEngineType.piper) {
      final piperDir = Directory(await _getPiperDirectoryPath());
      if (await piperDir.exists()) {
        await for (final entity in piperDir.list(followLinks: false)) {
          if (entity is! File) continue;
          final name = p.basename(entity.path);
          if (name == '${model.id}.onnx' ||
              name.startsWith('${model.id}.onnx.')) {
            if (entity.existsSync()) {
              entity.deleteSync();
            }
          }
        }
      }
    }
  }

  /// Calculates total disk space in bytes used by all installed models.
  Future<int> calculateTotalDiskUsage() async {
    var kokoroReady = false;
    try {
      final kokoroDir = await _getKokoroDirectoryPath();
      final modelFile = File(p.join(kokoroDir, 'model_quantized.onnx'));
      kokoroReady =
          await modelFile.exists() &&
          await modelFile.length() > 10 * 1024 * 1024;
    } catch (_) {
      kokoroReady = false;
    }
    final summary = await calculateStorageSummary(
      isKokoroInstalled: kokoroReady,
    );
    return summary.totalDiskUsageBytes;
  }
}
