#ifndef PIPER_HPP_
#define PIPER_HPP_

#include <cstdint>
#include <filesystem>
#include <fstream>
#include <functional>
#include <map>
#include <optional>
#include <string>
#include <vector>

#include <onnxruntime_cxx_api.h>

#include "phoneme_ids.hpp"
#include "phonemize.hpp"
#include "json.hpp"

using json = nlohmann::json;

namespace piper {

typedef int64_t SpeakerId;

enum PhonemeType { eSpeakPhonemes, TextPhonemes };

struct PhonemizeConfig {
  PhonemeType phonemeType = eSpeakPhonemes;
  std::optional<std::map<Phoneme, std::vector<Phoneme>>> phonemeMap;
  std::map<Phoneme, std::vector<PhonemeId>> phonemeIdMap;

  PhonemeId idPad = 0; // padding (optionally interspersed)
  PhonemeId idBos = 1; // beginning of sentence
  PhonemeId idEos = 2; // end of sentence
  bool interspersePad = true;

  std::string locale = "en-us";
};

struct SynthesisConfig {
  // VITS inference settings
  float noiseScale = 0.667f;
  float lengthScale = 1.0f;
  float noiseW = 0.8f;

  // Audio settings
  int sampleRate = 22050;
  int sampleWidth = 2; // 16-bit
  int channels = 1;    // mono

  // Speaker id from 0 to numSpeakers - 1
  std::optional<SpeakerId> speakerId;

  // Extra silence
  float sentenceSilenceSeconds = 0.2f;
  std::optional<std::map<piper::Phoneme, float>> phonemeSilenceSeconds;
};

struct ModelConfig {
  int numSpeakers = 1;

  // speaker name -> id
  std::optional<std::map<std::string, SpeakerId>> speakerIdMap;
};

struct SessionConfig {
  int intraOpNumThreads = 0;      // 0 = keep ORT default
  int interOpNumThreads = 0;      // 0 = keep ORT default
  int graphOptimizationLevel = 0; // PIPER_ORT_DISABLE_ALL (0) by default
  int executionProvider = 0;      // PIPER_EP_CPU (0) by default
  uint32_t epFlags = 0;           // Provider-specific flags (e.g. NNAPI)

  bool operator==(const SessionConfig &other) const {
    return intraOpNumThreads == other.intraOpNumThreads &&
           interOpNumThreads == other.interOpNumThreads &&
           graphOptimizationLevel == other.graphOptimizationLevel &&
           executionProvider == other.executionProvider &&
           epFlags == other.epFlags;
  }

  bool operator!=(const SessionConfig &other) const {
    return !(*this == other);
  }
};

struct ModelSession {
  Ort::Env env;
  Ort::AllocatorWithDefaultOptions allocator;
  Ort::SessionOptions options;
  Ort::Session onnx;

  ModelSession() : env(nullptr), onnx(nullptr) {}
};

struct SynthesisResult {
  double inferSeconds = 0.0;
  double audioSeconds = 0.0;
  double realTimeFactor = 0.0;
};

struct Voice {
  json configRoot;
  PhonemizeConfig phonemizeConfig;
  SynthesisConfig synthesisConfig;
  ModelConfig modelConfig;
  ModelSession session;
};

// Get the path to the share directory containing espeak-ng-data
std::filesystem::path get_share_path();

// Get the path to the espeak-ng-data directory (custom override if set, else share/espeak-ng-data)
std::filesystem::path get_espeak_data_path();

// Convert a path to a heap-allocated C string
char* get_c_str_path(std::filesystem::path datapath);

// True if the string is a single UTF-8 codepoint
bool isSingleCodepoint(std::string s);

// Get the first UTF-8 codepoint of a string
Phoneme getCodepoint(std::string s);

// Get version of Piper
std::string getVersion();

// Load Onnx model and JSON config file
void loadVoice(std::string modelPath,
               std::string modelConfigPath, Voice &voice,
               std::optional<SpeakerId> &speakerId, bool useCuda,
               const SessionConfig &sessionConfig = SessionConfig{});

// Phonemize text and synthesize audio
void textToAudio(Voice &voice, std::string text,
                 std::vector<int16_t> &audioBuffer, SynthesisResult &result,
                 const std::function<void()> &audioCallback);

// Phonemize text and synthesize audio to WAV file
void textToWavFile(Voice &voice, std::string text,
                   std::ostream &audioFile, SynthesisResult &result);

} // namespace piper

#endif // PIPER_HPP_
