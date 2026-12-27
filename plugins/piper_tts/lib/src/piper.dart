import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'bindings.dart';

/// ONNX Runtime graph optimization levels supported by `piper_tts`.
enum PiperGraphOptimizationLevel {
  disableAll(0, 'ORT_DISABLE_ALL', 'Disable All'),
  basic(1, 'ORT_ENABLE_BASIC', 'Basic'),
  extended(2, 'ORT_ENABLE_EXTENDED', 'Extended'),
  all(99, 'ORT_ENABLE_ALL', 'Enable All');

  const PiperGraphOptimizationLevel(
    this.ffiValue,
    this.ortName,
    this.shortLabel,
  );

  /// Explicit integer constant passed across the C FFI boundary (`piper.h`).
  final int ffiValue;

  /// Canonical ONNX Runtime C++ enum name for logs and benchmark reports.
  final String ortName;

  /// Compact human-readable label for UI dropdowns.
  final String shortLabel;
}

/// ONNX Runtime execution providers supported by `piper_tts`.
enum PiperExecutionProvider {
  cpu(0, 'CPU'),
  nnapi(1, 'NNAPI'),
  xnnpack(2, 'XNNPACK');

  const PiperExecutionProvider(this.ffiValue, this.ortName);

  /// Explicit integer constant passed across the C FFI boundary (`piper.h`).
  final int ffiValue;

  /// Canonical ONNX Runtime provider name for logs and telemetry.
  final String ortName;
}

/// Explicit NNAPI flag bits matching `enum PiperNnapiFlagBits` in `piper.h`.
abstract final class PiperNnapiFlags {
  static const int none = 0x000;
  static const int useFp16 = 0x001;
  static const int useNchw = 0x002;
  static const int cpuDisabled = 0x004;
}

/// ONNX Runtime session options for loading a Piper voice model.
class PiperSessionOptions {
  const PiperSessionOptions({
    this.intraOpNumThreads = 0,
    this.interOpNumThreads = 0,
    this.graphOptimizationLevel = PiperGraphOptimizationLevel.disableAll,
    this.executionProvider = PiperExecutionProvider.cpu,
    this.epFlags = PiperNnapiFlags.none,
  }) : assert(intraOpNumThreads >= 0, 'intraOpNumThreads must be >= 0'),
       assert(interOpNumThreads >= 0, 'interOpNumThreads must be >= 0');

  /// Number of intra-op threads (`0` keeps ORT default).
  final int intraOpNumThreads;

  /// Number of inter-op threads (`0` keeps ORT default; `1` is standard for VITS).
  final int interOpNumThreads;

  /// ONNX Runtime graph optimization level.
  final PiperGraphOptimizationLevel graphOptimizationLevel;

  /// ONNX Runtime execution provider.
  final PiperExecutionProvider executionProvider;

  /// Bitmask of provider-specific flags (such as [PiperNnapiFlags]).
  final int epFlags;

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        (other is PiperSessionOptions &&
            other.intraOpNumThreads == intraOpNumThreads &&
            other.interOpNumThreads == interOpNumThreads &&
            other.graphOptimizationLevel == graphOptimizationLevel &&
            other.executionProvider == executionProvider &&
            other.epFlags == epFlags);
  }

  @override
  int get hashCode => Object.hash(
    intraOpNumThreads,
    interOpNumThreads,
    graphOptimizationLevel,
    executionProvider,
    epFlags,
  );

  @override
  String toString() =>
      'PiperSessionOptions(ep=${executionProvider.ortName}, '
      'epFlags=0x${epFlags.toRadixString(16)}, '
      'intraOp=$intraOpNumThreads, '
      'interOp=$interOpNumThreads, '
      'graphOpt=${graphOptimizationLevel.ortName})';
}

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

  /// Returns the synthesis timing metrics from the most recent [generateSpeech]
  /// call, or `null` if unavailable.
  static ({double inferSeconds, double audioSeconds, double realTimeFactor})?
  getLastSynthesisMetrics() {
    if (_lib == null) return null;
    final inferPtr = calloc<Double>();
    final audioPtr = calloc<Double>();
    final rtfPtr = calloc<Double>();
    try {
      final rc = lib.piper_get_last_rtf(inferPtr, audioPtr, rtfPtr);
      if (rc != 0) return null;
      return (
        inferSeconds: inferPtr.value,
        audioSeconds: audioPtr.value,
        realTimeFactor: rtfPtr.value,
      );
    } catch (_) {
      return null;
    } finally {
      calloc.free(inferPtr);
      calloc.free(audioPtr);
      calloc.free(rtfPtr);
    }
  }

  /// Loads and caches the Piper voice model in native memory so subsequent
  /// [generateSpeech] calls reuse the persistent ONNX session.
  ///
  /// [intraOpNumThreads] and [interOpNumThreads] default to `0` (keep ORT
  /// default thread counts). [graphOptimizationLevel] defaults to
  /// [PiperGraphOptimizationLevel.disableAll] (`ORT_DISABLE_ALL`).
  static void initModel(
    String path, {
    int intraOpNumThreads = 0,
    int interOpNumThreads = 0,
    PiperGraphOptimizationLevel graphOptimizationLevel =
        PiperGraphOptimizationLevel.disableAll,
    PiperExecutionProvider executionProvider = PiperExecutionProvider.cpu,
    int epFlags = PiperNnapiFlags.none,
  }) {
    if (intraOpNumThreads < 0) {
      throw ArgumentError.value(
        intraOpNumThreads,
        'intraOpNumThreads',
        'Must be >= 0',
      );
    }
    if (interOpNumThreads < 0) {
      throw ArgumentError.value(
        interOpNumThreads,
        'interOpNumThreads',
        'Must be >= 0',
      );
    }
    modelPath = path;
    final pathPtr = path.toNativeUtf8().cast<Char>();
    try {
      final result =
          (executionProvider == PiperExecutionProvider.cpu &&
                  epFlags == PiperNnapiFlags.none)
              ? lib.piper_init_model_with_options(
                  pathPtr,
                  intraOpNumThreads,
                  interOpNumThreads,
                  graphOptimizationLevel.ffiValue,
                )
              : lib.piper_init_model_with_ep(
                  pathPtr,
                  intraOpNumThreads,
                  interOpNumThreads,
                  graphOptimizationLevel.ffiValue,
                  executionProvider.ffiValue,
                  epFlags,
                );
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
