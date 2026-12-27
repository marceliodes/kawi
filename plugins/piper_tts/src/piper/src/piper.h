#ifndef PIPER_H_
#define PIPER_H_

#ifdef __cplusplus
extern "C" {
#endif

#ifdef WIN32
   #define EXPORT __declspec(dllexport)
#else
   #define EXPORT __attribute__((visibility("default"))) __attribute__((used))
#endif

// Explicit FFI constants for ONNX Runtime graph optimization levels.
// Mapped via switch in piper.cpp so callers never rely on raw ORT enum values.
enum PiperGraphOptLevel {
  PIPER_ORT_DISABLE_ALL = 0,
  PIPER_ORT_ENABLE_BASIC = 1,
  PIPER_ORT_ENABLE_EXTENDED = 2,
  PIPER_ORT_ENABLE_ALL = 99
};

// Explicit FFI constants for ONNX Runtime execution providers.
enum PiperExecutionProvider {
  PIPER_EP_CPU = 0,
  PIPER_EP_NNAPI = 1,
  PIPER_EP_XNNPACK = 2
};

// Explicit FFI bitflags for Android NNAPI Execution Provider.
enum PiperNnapiFlagBits {
  PIPER_NNAPI_USE_NONE = 0x000,
  PIPER_NNAPI_USE_FP16 = 0x001,
  PIPER_NNAPI_USE_NCHW = 0x002,
  PIPER_NNAPI_CPU_DISABLED = 0x004
};

// Loads and caches the Piper voice model into native memory using default
// ONNX Runtime options (ORT default threads, PIPER_ORT_DISABLE_ALL).
// Returns 0 on success, non-zero on error.
EXPORT int piper_init_model(const char* modelPath);

// Loads and caches the Piper voice model with explicit ONNX Runtime options.
// intraOpThreads / interOpThreads: 0 keeps ORT default; > 0 sets explicit count.
// graphOptimizationLevel: one of PiperGraphOptLevel (0, 1, 2, 99).
// Returns 0 on success, non-zero on error (inspectable via piper_last_error()).
EXPORT int piper_init_model_with_options(const char* modelPath,
                                         int intraOpThreads,
                                         int interOpThreads,
                                         int graphOptimizationLevel);

// Loads and caches the Piper voice model with explicit ONNX Runtime options
// and an explicit execution provider (CPU, NNAPI, or XNNPACK).
// Returns 0 on success, non-zero on error (inspectable via piper_last_error()).
EXPORT int piper_init_model_with_ep(const char* modelPath,
                                    int intraOpThreads,
                                    int interOpThreads,
                                    int graphOptimizationLevel,
                                    int executionProvider,
                                    unsigned int epFlags);

// Writes the timing metrics from the most recent piper_generate_speech() call.
// Returns 0 on success, non-zero if no synthesis has completed yet.
EXPORT int piper_get_last_rtf(double* inferSeconds,
                              double* audioSeconds,
                              double* rtf);

// Releases the cached Piper voice model from native memory.
EXPORT void piper_clear_model(void);

// Generates speech from text.
// Reuses the initialized persistent model when loaded; otherwise loads modelPath.
// Returns a heap-allocated string with the path to the generated WAV file, or NULL on error.
// Caller must free the returned string with piper_free_string().
EXPORT char* piper_generate_speech(const char* modelPath, const char* prompt);

// Frees a string allocated by piper_generate_speech().
EXPORT void piper_free_string(char* str);

// Configures an explicit filesystem path to the espeak-ng-data directory.
// Useful on Android/mobile where espeak-ng-data is extracted at runtime.
EXPORT void piper_set_espeak_data_path(const char* path);

// Configures an explicit writable temporary directory for generated WAV files.
// Useful on Android where std::filesystem::temp_directory_path() may not be writable.
EXPORT void piper_set_temp_dir(const char* path);

// Returns a pointer to the last error message recorded by Piper (or empty string).
// The returned pointer is owned by Piper and valid until the next Piper call.
EXPORT const char* piper_last_error(void);

#ifdef __cplusplus
}
#endif

#endif // PIPER_H_
