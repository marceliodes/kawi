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

// Loads and caches the Piper voice model into native memory.
// Returns 0 on success, non-zero on error.
EXPORT int piper_init_model(const char* modelPath);

// Releases the cached Piper voice model from native memory.
EXPORT void piper_clear_model(void);

// Generates speech from text.
// Reuses the initialized persistent model when loaded; otherwise loads modelPath.
// Returns a heap-allocated string with the path to the generated WAV file, or NULL on error.
// Caller must free the returned string with piper_free_string().
EXPORT char* piper_generate_speech(const char* modelPath, const char* prompt);

// Frees a string allocated by piper_generate_speech().
EXPORT void piper_free_string(char* str);

#ifdef __cplusplus
}
#endif

#endif // PIPER_H_
