import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'bindings.dart';

class Piper {
  static String modelPath = '';
  static piper_tts? _lib;

  static DynamicLibrary _openDynamicLibrary() {
    if (Platform.isWindows) {
      try {
        return DynamicLibrary.open('piper.dll');
      } catch (_) {
        final exeDir = File(Platform.resolvedExecutable).parent.path;
        final candidate = File('$exeDir\\piper.dll');
        if (candidate.existsSync()) {
          return DynamicLibrary.open(candidate.path);
        }
        rethrow;
      }
    } else if (Platform.isLinux || Platform.isAndroid) {
      try {
        return DynamicLibrary.open('libpiper.so');
      } catch (_) {
        if (Platform.isLinux) {
          final exeDir = File(Platform.resolvedExecutable).parent.path;
          for (final rel in ['lib/libpiper.so', 'data/lib/libpiper.so']) {
            final candidate = File('$exeDir/$rel');
            if (candidate.existsSync()) {
              return DynamicLibrary.open(candidate.path);
            }
          }
        }
        rethrow;
      }
    } else {
      throw Exception('Unsupported platform: ${Platform.operatingSystem}');
    }
  }

  static piper_tts get lib {
    _lib ??= piper_tts(_openDynamicLibrary());
    return _lib!;
  }

  /// Configures the filesystem path to the extracted `espeak-ng-data` directory.
  static void setEspeakDataPath(String path) {
    final pathPtr = path.toNativeUtf8().cast<Char>();
    try {
      lib.piper_set_espeak_data_path(pathPtr);
    } finally {
      malloc.free(pathPtr);
    }
  }

  /// Configures a writable temporary directory for generated WAV files.
  static void setTempDir(String path) {
    final pathPtr = path.toNativeUtf8().cast<Char>();
    try {
      lib.piper_set_temp_dir(pathPtr);
    } finally {
      malloc.free(pathPtr);
    }
  }

  /// Returns the last native error message recorded by Piper, if any.
  static String get lastError {
    final ptr = lib.piper_last_error();
    if (ptr == nullptr) return '';
    return ptr.cast<Utf8>().toDartString();
  }

  /// Loads and caches the Piper voice model in native memory so subsequent
  /// [generateSpeech] calls reuse the persistent ONNX session.
  static void initModel(String path) {
    modelPath = path;
    final pathPtr = path.toNativeUtf8().cast<Char>();
    try {
      final result = lib.piper_init_model(pathPtr);
      if (result != 0) {
        final err = lastError;
        throw Exception(
          'Failed to initialize Piper model at $path (code: $result)'
          '${err.isNotEmpty ? ': $err' : ''}',
        );
      }
    } finally {
      malloc.free(pathPtr);
    }
  }

  /// Releases the cached native Piper voice session if loaded.
  static void clearModel() {
    if (_lib != null) {
      _lib!.piper_clear_model();
    }
    modelPath = '';
  }

  static Future<File> generateSpeech(String text) async {
    final prompt = text.toNativeUtf8().cast<Char>();
    final path = modelPath.isEmpty
        ? nullptr.cast<Char>()
        : modelPath.toNativeUtf8().cast<Char>();

    Pointer<Char> wavFilePath = nullptr;
    try {
      wavFilePath = lib.piper_generate_speech(path, prompt);
      if (wavFilePath == nullptr) {
        final err = lastError;
        throw Exception(
          'Failed to generate speech with Piper'
          '${err.isNotEmpty ? ': $err' : ''}',
        );
      }

      final outputPath = wavFilePath.cast<Utf8>().toDartString();
      final file = File(outputPath);

      final timeout = DateTime.now().add(const Duration(seconds: 5));
      while (!file.existsSync()) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        if (DateTime.now().isAfter(timeout)) {
          throw Exception('Failed to generate speech: output WAV missing');
        }
      }

      return file;
    } finally {
      malloc.free(prompt);
      if (path != nullptr) {
        malloc.free(path);
      }
      if (wavFilePath != nullptr) {
        lib.piper_free_string(wavFilePath);
      }
    }
  }
}
