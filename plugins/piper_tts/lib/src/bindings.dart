// AUTO GENERATED STYLE BINDINGS FOR piper.h
// ignore_for_file: type=lint
import 'dart:ffi' as ffi;

/// piper.cpp binding
class piper_tts {
  /// Holds the symbol lookup function.
  final ffi.Pointer<T> Function<T extends ffi.NativeType>(String symbolName)
      _lookup;

  /// The symbols are looked up in [dynamicLibrary].
  piper_tts(ffi.DynamicLibrary dynamicLibrary)
      : _lookup = dynamicLibrary.lookup;

  /// The symbols are looked up with [lookup].
  piper_tts.fromLookup(
      ffi.Pointer<T> Function<T extends ffi.NativeType>(String symbolName)
          lookup)
      : _lookup = lookup;

  int piper_init_model(
    ffi.Pointer<ffi.Char> modelPath,
  ) {
    return _piper_init_model(modelPath);
  }

  late final _piper_init_modelPtr =
      _lookup<ffi.NativeFunction<ffi.Int Function(ffi.Pointer<ffi.Char>)>>(
          'piper_init_model');
  late final _piper_init_model =
      _piper_init_modelPtr.asFunction<int Function(ffi.Pointer<ffi.Char>)>();

  int piper_init_model_with_options(
    ffi.Pointer<ffi.Char> modelPath,
    int intraOpThreads,
    int interOpThreads,
    int graphOptimizationLevel,
  ) {
    return _piper_init_model_with_options(
      modelPath,
      intraOpThreads,
      interOpThreads,
      graphOptimizationLevel,
    );
  }

  late final _piper_init_model_with_optionsPtr = _lookup<
      ffi.NativeFunction<
          ffi.Int Function(ffi.Pointer<ffi.Char>, ffi.Int, ffi.Int,
              ffi.Int)>>('piper_init_model_with_options');
  late final _piper_init_model_with_options =
      _piper_init_model_with_optionsPtr.asFunction<
          int Function(ffi.Pointer<ffi.Char>, int, int, int)>();

  int piper_init_model_with_ep(
    ffi.Pointer<ffi.Char> modelPath,
    int intraOpThreads,
    int interOpThreads,
    int graphOptimizationLevel,
    int executionProvider,
    int epFlags,
  ) {
    return _piper_init_model_with_ep(
      modelPath,
      intraOpThreads,
      interOpThreads,
      graphOptimizationLevel,
      executionProvider,
      epFlags,
    );
  }

  late final _piper_init_model_with_epPtr = _lookup<
      ffi.NativeFunction<
          ffi.Int Function(ffi.Pointer<ffi.Char>, ffi.Int, ffi.Int, ffi.Int,
              ffi.Int, ffi.Uint32)>>('piper_init_model_with_ep');
  late final _piper_init_model_with_ep = _piper_init_model_with_epPtr
      .asFunction<int Function(ffi.Pointer<ffi.Char>, int, int, int, int, int)>();

  int piper_get_last_rtf(
    ffi.Pointer<ffi.Double> inferSeconds,
    ffi.Pointer<ffi.Double> audioSeconds,
    ffi.Pointer<ffi.Double> rtf,
  ) {
    return _piper_get_last_rtf(inferSeconds, audioSeconds, rtf);
  }

  late final _piper_get_last_rtfPtr = _lookup<
      ffi.NativeFunction<
          ffi.Int Function(ffi.Pointer<ffi.Double>, ffi.Pointer<ffi.Double>,
              ffi.Pointer<ffi.Double>)>>('piper_get_last_rtf');
  late final _piper_get_last_rtf = _piper_get_last_rtfPtr.asFunction<
      int Function(ffi.Pointer<ffi.Double>, ffi.Pointer<ffi.Double>,
          ffi.Pointer<ffi.Double>)>();

  void piper_clear_model() {
    _piper_clear_model();
  }

  late final _piper_clear_modelPtr =
      _lookup<ffi.NativeFunction<ffi.Void Function()>>('piper_clear_model');
  late final _piper_clear_model =
      _piper_clear_modelPtr.asFunction<void Function()>();

  ffi.Pointer<ffi.Char> piper_generate_speech(
    ffi.Pointer<ffi.Char> modelPath,
    ffi.Pointer<ffi.Char> prompt,
  ) {
    return _piper_generate_speech(
      modelPath,
      prompt,
    );
  }

  late final _piper_generate_speechPtr = _lookup<
      ffi.NativeFunction<
          ffi.Pointer<ffi.Char> Function(ffi.Pointer<ffi.Char>,
              ffi.Pointer<ffi.Char>)>>('piper_generate_speech');
  late final _piper_generate_speech = _piper_generate_speechPtr.asFunction<
      ffi.Pointer<ffi.Char> Function(
          ffi.Pointer<ffi.Char>, ffi.Pointer<ffi.Char>)>();

  void piper_free_string(
    ffi.Pointer<ffi.Char> str,
  ) {
    _piper_free_string(str);
  }

  late final _piper_free_stringPtr =
      _lookup<ffi.NativeFunction<ffi.Void Function(ffi.Pointer<ffi.Char>)>>(
          'piper_free_string');
  late final _piper_free_string =
      _piper_free_stringPtr.asFunction<void Function(ffi.Pointer<ffi.Char>)>();

  void piper_set_espeak_data_path(
    ffi.Pointer<ffi.Char> path,
  ) {
    _piper_set_espeak_data_path(path);
  }

  late final _piper_set_espeak_data_pathPtr =
      _lookup<ffi.NativeFunction<ffi.Void Function(ffi.Pointer<ffi.Char>)>>(
          'piper_set_espeak_data_path');
  late final _piper_set_espeak_data_path = _piper_set_espeak_data_pathPtr
      .asFunction<void Function(ffi.Pointer<ffi.Char>)>();

  void piper_set_temp_dir(
    ffi.Pointer<ffi.Char> path,
  ) {
    _piper_set_temp_dir(path);
  }

  late final _piper_set_temp_dirPtr =
      _lookup<ffi.NativeFunction<ffi.Void Function(ffi.Pointer<ffi.Char>)>>(
          'piper_set_temp_dir');
  late final _piper_set_temp_dir = _piper_set_temp_dirPtr
      .asFunction<void Function(ffi.Pointer<ffi.Char>)>();

  ffi.Pointer<ffi.Char> piper_last_error() {
    return _piper_last_error();
  }

  late final _piper_last_errorPtr =
      _lookup<ffi.NativeFunction<ffi.Pointer<ffi.Char> Function()>>(
          'piper_last_error');
  late final _piper_last_error =
      _piper_last_errorPtr.asFunction<ffi.Pointer<ffi.Char> Function()>();
}
