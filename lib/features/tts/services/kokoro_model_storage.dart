import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../../../core/utils/app_data_directory.dart';
import '../../../core/utils/logger.dart';

/// Thrown when a user cancels an active model download.
class DownloadCancelledException implements Exception {
  const DownloadCancelledException([this.message = 'Download cancelled']);

  final String message;

  @override
  String toString() => message;
}

/// Kawi-managed storage and downloader for Kokoro-82M-ONNX assets.
///
/// Mirrors `flutter_kokoro_tts`'s `KokoroModelManager` layout and SHA-256
/// verification while resolving the base directory via [getKawiDataDirectory]
/// instead of calling `getApplicationDocumentsDirectory()` directly.
class KokoroModelStorage {
  static const _revision = 'f46687f7e41512228ae953af24a11b2640ea0f22';
  static const _hfBase =
      'https://huggingface.co/onnx-community/Kokoro-82M-ONNX/resolve/$_revision';
  static const _modelSha256 =
      '0d55b15d4b735d61a21b0105136bc81b8768c4db94753193c19354fa863cd556';

  static const Map<String, String> _voiceHashes = {
    'af.bin':
        'a4f11d9d055a12bfa0db2668a3e4f0ef8fd1f1ccca69494479718e44dbf9e41a',
    'af_bella.bin':
        '38e12d4b9b31a751282ab9154fb083dad3df3a749772687cde7873da107160fa',
    'af_nicole.bin':
        'f27666996f2d227711e97ff27374099df6f619f3bfb60cd67fc0d114f5384d13',
    'af_sarah.bin':
        'fe4f8b49c272dc5e484ae31a39004fd4ee2b1afc28cbed75da44fc3510b9f984',
    'am_adam.bin':
        '6d5255a4b4803f594bfa0c0d7539c4d8bb0829c7f190f0f6a8fa0afa0023b6e4',
    'am_michael.bin':
        '9c3be118019ddb41b6b529a7f75c7a3dc92613f573ca03b037748b9383b0d9d0',
  };

  static const _modelDirName = 'Kokoro-82M-ONNX';
  static const _readyMarker = '.ready';
  static const _espeakDataAssetKey =
      'packages/flutter_kokoro_tts/assets/espeak_ng_data.zip';

  String? _modelDir;
  http.Client? _activeClient;
  bool _isCancelled = false;

  /// Cancels any active download and aborts the in-flight HTTP client.
  void cancelDownload() {
    _isCancelled = true;
    _activeClient?.close();
    _activeClient = null;
  }

  String get modelDir => _modelDir ?? '';
  String get modelPath => p.join(modelDir, 'model_quantized.onnx');

  String get kokoroBaseDir {
    if (_modelDir == null || _modelDir!.isEmpty) return '';
    return Directory(_modelDir!).parent.path;
  }

  Future<Directory> resolveModelDirectory() async {
    if (_modelDir != null && _modelDir!.isNotEmpty) {
      final cached = Directory(_modelDir!);
      if (!cached.existsSync()) {
        await cached.create(recursive: true);
      }
      return cached;
    }

    final appDir = await getKawiDataDirectory();
    final dir = Directory(p.join(appDir.path, 'kokoro', _modelDirName));
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    _modelDir = dir.path;
    return dir;
  }

  Future<void> download({
    void Function(double progress, String status)? onProgress,
  }) async {
    _isCancelled = false;
    final dir = await resolveModelDirectory();
    final marker = File(p.join(dir.path, _readyMarker));
    if (marker.existsSync()) {
      onProgress?.call(1.0, 'Ready');
      return;
    }

    await _downloadFile(
      url: '$_hfBase/onnx/model_quantized.onnx',
      destination: p.join(dir.path, 'model_quantized.onnx'),
      onProgress: (prog) =>
          onProgress?.call(prog * 0.6, 'Downloading model...'),
    );

    final voices = _voiceHashes.keys.toList(growable: false);
    final voiceDir = Directory(p.join(dir.path, 'voices'));
    if (!voiceDir.existsSync()) {
      await voiceDir.create(recursive: true);
    }

    for (var i = 0; i < voices.length; i++) {
      final voice = voices[i];
      await _downloadFile(
        url: '$_hfBase/voices/$voice',
        destination: p.join(voiceDir.path, voice),
        onProgress: (prog) {
          final overall = 0.6 + ((i + prog) / voices.length) * 0.4;
          onProgress?.call(overall, 'Downloading voice $voice...');
        },
      );
    }

    await marker.create();
    onProgress?.call(1.0, 'Ready');
  }

  Future<void> ensureEspeakData({bool throwOnError = false}) async {
    if (_modelDir == null || _modelDir!.isEmpty) {
      await resolveModelDirectory();
    }
    final base = kokoroBaseDir;
    if (base.isEmpty) {
      if (throwOnError) {
        throw StateError(
          'Unable to resolve Kokoro base directory for espeak-ng-data extraction.',
        );
      }
      return;
    }

    final phontabPath = p.join(base, 'espeak-ng-data', 'phontab');
    if (File(phontabPath).existsSync()) return;

    try {
      final data = await rootBundle.load(_espeakDataAssetKey);
      final bytes = data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );
      final archive = ZipDecoder().decodeBytes(bytes);
      final targetDir = Directory(base);
      if (!targetDir.existsSync()) {
        targetDir.createSync(recursive: true);
      }
      for (final file in archive) {
        final name = file.name.replaceAll('\\', '/').trim();
        if (name.isEmpty) continue;
        final outPath = p.join(base, name);
        if (file.isFile) {
          final out = File(outPath);
          out.parent.createSync(recursive: true);
          out.writeAsBytesSync(file.content as List<int>);
        } else {
          Directory(outPath).createSync(recursive: true);
        }
      }
      if (throwOnError && !File(phontabPath).existsSync()) {
        throw StateError(
          'Extracted $_espeakDataAssetKey into $base, but $phontabPath is still missing.',
        );
      }
    } catch (e, st) {
      AppLogger.w(
        '[KokoroModelStorage] Failed to extract espeak_ng_data.zip: $e',
        e,
        st,
      );
      if (throwOnError) {
        rethrow;
      }
    }
  }

  Future<void> _downloadFile({
    required String url,
    required String destination,
    required void Function(double progress)? onProgress,
  }) async {
    if (_isCancelled) {
      throw const DownloadCancelledException();
    }
    final finalFile = File(destination);
    if (finalFile.existsSync()) return;

    final tempFile = File('$destination.part');
    if (tempFile.existsSync()) {
      await tempFile.delete();
    }
    final client = http.Client();
    _activeClient = client;

    IOSink? sink;
    try {
      final response = await client.send(http.Request('GET', Uri.parse(url)));
      if (_isCancelled) {
        throw const DownloadCancelledException();
      }
      if (response.statusCode != 200) {
        throw Exception('HTTP ${response.statusCode}');
      }

      final total = response.contentLength ?? 0;
      sink = tempFile.openWrite();
      var received = 0;

      await for (final chunk in response.stream) {
        if (_isCancelled) {
          throw const DownloadCancelledException();
        }
        sink.add(chunk);
        received += chunk.length;
        if (total > 0) {
          onProgress?.call(received / total);
        }
      }

      await sink.flush();
      await sink.close();
      sink = null;

      if (_isCancelled) {
        throw const DownloadCancelledException();
      }

      if (total > 0 && received != total) {
        throw Exception('Incomplete download');
      }

      await tempFile.rename(destination);
      await _verifyHash(destination);
    } catch (e) {
      try {
        await sink?.close();
      } catch (_) {}
      if (tempFile.existsSync()) {
        try {
          await tempFile.delete();
        } catch (_) {}
      }
      if (_isCancelled && e is! DownloadCancelledException) {
        throw const DownloadCancelledException();
      }
      rethrow;
    } finally {
      if (identical(_activeClient, client)) {
        _activeClient = null;
      }
      client.close();
    }
  }

  Future<void> _verifyHash(String filePath) async {
    final fileName = p.basename(filePath);
    final expectedSha256 = fileName == 'model_quantized.onnx'
        ? _modelSha256
        : _voiceHashes[fileName];
    if (expectedSha256 == null) return;

    final file = File(filePath);
    if (!await file.exists()) {
      throw Exception('File not found: $filePath');
    }

    final digest = await sha256.bind(file.openRead()).first;
    final actual = digest.toString();
    if (actual != expectedSha256) {
      await file.delete();
      throw Exception(
        'SHA256 mismatch for $filePath\nExpected: $expectedSha256\nActual:   $actual',
      );
    }
  }
}
