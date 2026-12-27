#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <limits>
#include <memory>
#include <mutex>
#include <sstream>
#include <stdexcept>
#include <string>
#include <unordered_map>

#ifdef _WIN32
#include <windows.h>
#else
#include <dlfcn.h>
#if defined(__ANDROID__)
#include <nnapi_provider_factory.h>
#include <sys/system_properties.h>
#elif defined(__linux__)
#include <locale.h>
#endif
#endif

#include <onnxruntime_cxx_api.h>

#include "json.hpp"
#include "piper.h"
#include "piper.hpp"
#include "utf8.h"
#include "wavfile.hpp"

using json = nlohmann::json;
using namespace std;

namespace {

std::mutex g_session_mutex;
std::unique_ptr<piper::Voice> g_voice;
std::string g_loaded_model_path;
piper::SessionConfig g_loaded_session_config;
piper::SessionConfig g_active_session_config;
std::string g_espeak_data_path;
std::string g_temp_dir;
std::string g_last_error;
std::atomic<uint64_t> g_wav_counter{0};
double g_last_infer_seconds = 0.0;
double g_last_audio_seconds = 0.0;
double g_last_real_time_factor = 0.0;
bool g_has_last_rtf = false;

#if defined(__linux__) && !defined(__ANDROID__)
// Thread-local POSIX C numeric locale guard for desktop Linux.
// GTK initializes LC_NUMERIC from the user's locale, which can break ORT
// schema/constant parsing when Ort::Env or graph optimization runs.
class ScopedThreadCLocale {
 public:
  ScopedThreadCLocale()
      : c_locale_(newlocale(LC_NUMERIC_MASK, "C", static_cast<locale_t>(0))),
        prev_locale_(static_cast<locale_t>(0)) {
    if (c_locale_ != static_cast<locale_t>(0)) {
      prev_locale_ = uselocale(c_locale_);
    }
  }

  ~ScopedThreadCLocale() {
    if (c_locale_ != static_cast<locale_t>(0)) {
      if (prev_locale_ != static_cast<locale_t>(0)) {
        uselocale(prev_locale_);
      }
      freelocale(c_locale_);
    }
  }

  ScopedThreadCLocale(const ScopedThreadCLocale&) = delete;
  ScopedThreadCLocale& operator=(const ScopedThreadCLocale&) = delete;

 private:
  locale_t c_locale_;
  locale_t prev_locale_;
};
#endif

GraphOptimizationLevel map_graph_optimization_level(int level) {
  switch (level) {
    case PIPER_ORT_DISABLE_ALL:
      return GraphOptimizationLevel::ORT_DISABLE_ALL;
    case PIPER_ORT_ENABLE_BASIC:
      return GraphOptimizationLevel::ORT_ENABLE_BASIC;
    case PIPER_ORT_ENABLE_EXTENDED:
      return GraphOptimizationLevel::ORT_ENABLE_EXTENDED;
    case PIPER_ORT_ENABLE_ALL:
      return GraphOptimizationLevel::ORT_ENABLE_ALL;
    default:
      throw std::invalid_argument(
          "Unsupported Piper graphOptimizationLevel: " + std::to_string(level));
  }
}

#ifdef __ANDROID__
int get_android_api_level() {
  char sdk_str[PROP_VALUE_MAX] = {0};
  if (__system_property_get("ro.build.version.sdk", sdk_str) > 0) {
    char* endptr = nullptr;
    const long val = std::strtol(sdk_str, &endptr, 10);
    if (endptr != sdk_str && val > 0) {
      return static_cast<int>(val);
    }
  }
  return 0;
}
#endif

void validate_session_config(const piper::SessionConfig& config) {
  if (config.intraOpNumThreads < 0) {
    throw std::invalid_argument(
        "intraOpThreads must be >= 0 (got " +
        std::to_string(config.intraOpNumThreads) + ")");
  }
  if (config.interOpNumThreads < 0) {
    throw std::invalid_argument(
        "interOpThreads must be >= 0 (got " +
        std::to_string(config.interOpNumThreads) + ")");
  }
  switch (config.executionProvider) {
    case PIPER_EP_CPU:
    case PIPER_EP_NNAPI:
    case PIPER_EP_XNNPACK:
      break;
    default:
      throw std::invalid_argument(
          "Unsupported Piper executionProvider: " +
          std::to_string(config.executionProvider));
  }
  (void)map_graph_optimization_level(config.graphOptimizationLevel);
}

std::string resolve_model_path(const char* modelPath) {
  if (modelPath != nullptr && modelPath[0] != '\0') {
    return std::string(modelPath);
  }
  if (!g_loaded_model_path.empty()) {
    return g_loaded_model_path;
  }
  return (piper::get_share_path() / "piper" / "en_US-curie-medium-V1.4.onnx")
      .string();
}

void ensure_voice_loaded_locked(const std::string& model_path,
                                const piper::SessionConfig& session_config) {
  validate_session_config(session_config);

  if (g_voice && g_loaded_model_path == model_path &&
      g_loaded_session_config == session_config) {
    return;
  }

  g_voice.reset();
  g_loaded_model_path.clear();
  g_loaded_session_config = piper::SessionConfig{};

  if (!std::filesystem::exists(model_path)) {
    throw std::runtime_error("Model file does not exist: " + model_path);
  }

  const std::string config_path = model_path + ".json";
  if (!std::filesystem::exists(config_path)) {
    throw std::runtime_error("Model config does not exist: " + config_path);
  }

  auto voice = std::make_unique<piper::Voice>();
  std::optional<piper::SpeakerId> speakerId;
  piper::loadVoice(model_path, config_path, *voice, speakerId, false,
                   session_config);

  g_voice = std::move(voice);
  g_loaded_model_path = model_path;
  g_loaded_session_config = session_config;
}

char* dup_c_string(const std::string& s) {
#ifdef _WIN32
  return _strdup(s.c_str());
#else
  return strdup(s.c_str());
#endif
}

} // namespace

extern "C" {

EXPORT int piper_init_model_with_ep(const char* modelPath,
                                    int intraOpThreads,
                                    int interOpThreads,
                                    int graphOptimizationLevel,
                                    int executionProvider,
                                    unsigned int epFlags) {
  try {
    std::lock_guard<std::mutex> lock(g_session_mutex);
    if (modelPath == nullptr || modelPath[0] == '\0') {
      g_last_error = "Model path is null or empty";
      return -1;
    }
    const piper::SessionConfig requested{
        intraOpThreads,
        interOpThreads,
        graphOptimizationLevel,
        executionProvider,
        static_cast<uint32_t>(epFlags),
    };
    try {
      g_last_error.clear();
      validate_session_config(requested);
      ensure_voice_loaded_locked(std::string(modelPath), requested);
      g_active_session_config = requested;
      return 0;
    } catch (const Ort::Exception& e) {
      g_voice.reset();
      g_loaded_model_path.clear();
      g_loaded_session_config = piper::SessionConfig{};
      g_last_error = e.what();
      fprintf(stderr, "piper_init_model_with_ep ORT error: %s\n", e.what());
      return -1;
    } catch (const std::exception& e) {
      g_voice.reset();
      g_loaded_model_path.clear();
      g_loaded_session_config = piper::SessionConfig{};
      g_last_error = e.what();
      fprintf(stderr, "piper_init_model_with_ep failed: %s\n", e.what());
      return -1;
    } catch (...) {
      g_voice.reset();
      g_loaded_model_path.clear();
      g_loaded_session_config = piper::SessionConfig{};
      g_last_error = "Unknown native error in piper_init_model_with_ep";
      fprintf(stderr, "piper_init_model_with_ep failed with unknown error\n");
      return -1;
    }
  } catch (...) {
    return -1;
  }
}

EXPORT int piper_init_model_with_options(const char* modelPath,
                                         int intraOpThreads,
                                         int interOpThreads,
                                         int graphOptimizationLevel) {
  return piper_init_model_with_ep(modelPath, intraOpThreads, interOpThreads,
                                  graphOptimizationLevel, PIPER_EP_CPU, 0);
}

EXPORT int piper_init_model(const char* modelPath) {
  return piper_init_model_with_ep(modelPath, 0, 0, PIPER_ORT_DISABLE_ALL,
                                  PIPER_EP_CPU, 0);
}

EXPORT void piper_clear_model(void) {
  try {
    std::lock_guard<std::mutex> lock(g_session_mutex);
    g_voice.reset();
    g_loaded_model_path.clear();
    g_loaded_session_config = piper::SessionConfig{};
    g_active_session_config = piper::SessionConfig{};
    g_last_infer_seconds = 0.0;
    g_last_audio_seconds = 0.0;
    g_last_real_time_factor = 0.0;
    g_has_last_rtf = false;
  } catch (...) {
  }
}

EXPORT char* piper_generate_speech(const char* modelPath, const char* prompt) {
  if (prompt == nullptr) {
    std::lock_guard<std::mutex> lock(g_session_mutex);
    g_last_error = "Prompt is null";
    return nullptr;
  }

  try {
    std::lock_guard<std::mutex> lock(g_session_mutex);
    g_last_error.clear();
    const std::string model_path = resolve_model_path(modelPath);
    ensure_voice_loaded_locked(model_path, g_active_session_config);

    const std::string text_prompt(prompt);

    const auto now = std::chrono::system_clock::now();
    const auto millis = std::chrono::duration_cast<std::chrono::milliseconds>(
                            now.time_since_epoch())
                            .count();
    const uint64_t seq =
        g_wav_counter.fetch_add(1, std::memory_order_relaxed);

    const std::filesystem::path temp_base =
        !g_temp_dir.empty() ? std::filesystem::path(g_temp_dir)
                            : std::filesystem::temp_directory_path();
    std::error_code dir_ec;
    std::filesystem::create_directories(temp_base, dir_ec);
    const std::filesystem::path output_path =
        temp_base /
        ("piper_output_" + std::to_string(millis) + "_" + std::to_string(seq) +
         ".wav");

    std::ofstream audio_file(output_path, std::ios::binary);
    if (!audio_file.is_open()) {
      throw std::runtime_error("Failed to open WAV output file: " +
                               output_path.string());
    }

    piper::SynthesisResult result;
    piper::textToWavFile(*g_voice, text_prompt, audio_file, result);
    audio_file.flush();
    audio_file.close();
    g_last_infer_seconds = result.inferSeconds;
    g_last_audio_seconds = result.audioSeconds;
    g_last_real_time_factor = result.realTimeFactor;
    g_has_last_rtf = true;

    return dup_c_string(output_path.string());
  } catch (const std::exception& e) {
    g_last_error = e.what();
    fprintf(stderr, "piper_generate_speech failed: %s\n", e.what());
    return nullptr;
  } catch (...) {
    g_last_error = "Unknown native error in piper_generate_speech";
    fprintf(stderr, "piper_generate_speech failed with unknown error\n");
    return nullptr;
  }
}

EXPORT void piper_free_string(char* str) {
  std::free(str);
}

EXPORT void piper_set_espeak_data_path(const char* path) {
  std::lock_guard<std::mutex> lock(g_session_mutex);
  g_espeak_data_path = (path != nullptr) ? std::string(path) : std::string();
}

EXPORT void piper_set_temp_dir(const char* path) {
  std::lock_guard<std::mutex> lock(g_session_mutex);
  g_temp_dir = (path != nullptr) ? std::string(path) : std::string();
}

EXPORT const char* piper_last_error(void) {
  return g_last_error.c_str();
}

EXPORT int piper_get_last_rtf(double* inferSeconds,
                              double* audioSeconds,
                              double* rtf) {
  try {
    std::lock_guard<std::mutex> lock(g_session_mutex);
    if (!g_has_last_rtf) {
      return -1;
    }
    if (inferSeconds != nullptr) {
      *inferSeconds = g_last_infer_seconds;
    }
    if (audioSeconds != nullptr) {
      *audioSeconds = g_last_audio_seconds;
    }
    if (rtf != nullptr) {
      *rtf = g_last_real_time_factor;
    }
    return 0;
  } catch (...) {
    return -1;
  }
}

} // extern "C"

namespace piper {

#ifdef _PIPER_VERSION
#define _STR(x) #x
#define STR(x) _STR(x)
const std::string VERSION = STR(_PIPER_VERSION);
#else
const std::string VERSION = "";
#endif

const float MAX_WAV_VALUE = 32767.0f;
const std::string instanceName{"piper"};

std::string getVersion() { return VERSION; }

std::filesystem::path get_share_path() {
  std::vector<std::filesystem::path> candidates;

#ifdef _WIN32
  wchar_t exeBuf[MAX_PATH] = {0};
  DWORD len = GetModuleFileNameW(nullptr, exeBuf, MAX_PATH);
  if (len > 0) {
    auto exeDir = std::filesystem::path(exeBuf).parent_path();
    candidates.push_back(exeDir / "share");
    candidates.push_back(exeDir.parent_path() / "share");
    candidates.push_back(exeDir / "data" / "share");
  }
#else
  Dl_info dl_info{};
  if (dladdr(reinterpret_cast<const void*>(&piper_init_model), &dl_info) != 0 &&
      dl_info.dli_fname != nullptr) {
    std::error_code ec;
    auto libDir =
        std::filesystem::weakly_canonical(dl_info.dli_fname, ec).parent_path();
    if (!ec) {
      candidates.push_back(libDir / "share");
      candidates.push_back(libDir.parent_path() / "share");
    }
  }

  std::error_code exe_ec;
  auto exePath = std::filesystem::canonical("/proc/self/exe", exe_ec);
  if (!exe_ec) {
    auto exeDir = exePath.parent_path();
    candidates.push_back(exeDir / "share");
    candidates.push_back(exeDir.parent_path() / "share");
    candidates.push_back(exeDir / "data" / "share");
  }

  candidates.emplace_back("/usr/share");
  candidates.emplace_back("/usr/local/share");
#endif

  for (const auto& candidate : candidates) {
    std::error_code ec;
    if (std::filesystem::exists(candidate / "espeak-ng-data", ec)) {
      return candidate;
    }
  }

  throw std::runtime_error("Failed to find espeak-ng-data directory");
}

std::filesystem::path get_espeak_data_path() {
  if (!g_espeak_data_path.empty()) {
    std::error_code ec;
    std::filesystem::path custom(g_espeak_data_path);
    if (std::filesystem::exists(custom, ec)) {
      return custom;
    }
  }
  return get_share_path() / "espeak-ng-data";
}

char* get_c_str_path(std::filesystem::path datapath) {
  return dup_c_string(datapath.string());
}

bool isSingleCodepoint(std::string s) {
  return utf8::distance(s.begin(), s.end()) == 1;
}

Phoneme getCodepoint(std::string s) {
  utf8::iterator character_iter(s.begin(), s.begin(), s.end());
  return *character_iter;
}

void parsePhonemizeConfig(json &configRoot, PhonemizeConfig &phonemizeConfig) {
  if (configRoot.contains("espeak")) {
    auto espeakValue = configRoot["espeak"];
    if (espeakValue.contains("voice")) {
      phonemizeConfig.locale = espeakValue["voice"].get<std::string>();
    }
  }

  if (configRoot.contains("phoneme_type")) {
    auto phonemeTypeStr = configRoot["phoneme_type"].get<std::string>();
    if (phonemeTypeStr == "text") {
      phonemizeConfig.phonemeType = TextPhonemes;
    }
  }

  if (configRoot.contains("phoneme_id_map")) {
    auto phonemeIdMapValue = configRoot["phoneme_id_map"];
    for (auto &fromPhonemeItem : phonemeIdMapValue.items()) {
      std::string fromPhoneme = fromPhonemeItem.key();
      if (!isSingleCodepoint(fromPhoneme)) {
        std::stringstream idsStr;
        for (auto &toIdValue : fromPhonemeItem.value()) {
          PhonemeId toId = toIdValue.get<PhonemeId>();
          idsStr << toId << ",";
        }

        fprintf(stderr, "\"%s\" is not a single codepoint (ids=%s)\n",
                fromPhoneme.c_str(), idsStr.str().c_str());
        throw std::runtime_error(
            "Phonemes must be one codepoint (phoneme id map)");
      }

      auto fromCodepoint = getCodepoint(fromPhoneme);
      for (auto &toIdValue : fromPhonemeItem.value()) {
        PhonemeId toId = toIdValue.get<PhonemeId>();
        phonemizeConfig.phonemeIdMap[fromCodepoint].push_back(toId);
      }
    }
  }

  if (configRoot.contains("phoneme_map")) {
    if (!phonemizeConfig.phonemeMap) {
      phonemizeConfig.phonemeMap.emplace();
    }

    auto phonemeMapValue = configRoot["phoneme_map"];
    for (auto &fromPhonemeItem : phonemeMapValue.items()) {
      std::string fromPhoneme = fromPhonemeItem.key();
      if (!isSingleCodepoint(fromPhoneme)) {
        fprintf(stderr, "\"%s\" is not a single codepoint\n",
                fromPhoneme.c_str());
        throw std::runtime_error(
            "Phonemes must be one codepoint (phoneme map)");
      }

      auto fromCodepoint = getCodepoint(fromPhoneme);
      for (auto &toPhonemeValue : fromPhonemeItem.value()) {
        std::string toPhoneme = toPhonemeValue.get<std::string>();
        if (!isSingleCodepoint(toPhoneme)) {
          throw std::runtime_error(
              "Phonemes must be one codepoint (phoneme map)");
        }

        auto toCodepoint = getCodepoint(toPhoneme);
        (*phonemizeConfig.phonemeMap)[fromCodepoint].push_back(toCodepoint);
      }
    }
  }
}

void parseSynthesisConfig(json &configRoot, SynthesisConfig &synthesisConfig) {
  if (configRoot.contains("audio")) {
    auto audioValue = configRoot["audio"];
    if (audioValue.contains("sample_rate")) {
      synthesisConfig.sampleRate = audioValue.value("sample_rate", 22050);
    }
  }

  if (configRoot.contains("inference")) {
    auto inferenceValue = configRoot["inference"];
    if (inferenceValue.contains("noise_scale")) {
      synthesisConfig.noiseScale = inferenceValue.value("noise_scale", 0.667f);
    }

    if (inferenceValue.contains("length_scale")) {
      synthesisConfig.lengthScale = inferenceValue.value("length_scale", 1.0f);
    }

    if (inferenceValue.contains("noise_w")) {
      synthesisConfig.noiseW = inferenceValue.value("noise_w", 0.8f);
    }

    if (inferenceValue.contains("phoneme_silence")) {
      synthesisConfig.phonemeSilenceSeconds.emplace();
      auto phonemeSilenceValue = inferenceValue["phoneme_silence"];
      for (auto &phonemeItem : phonemeSilenceValue.items()) {
        std::string phonemeStr = phonemeItem.key();
        if (!isSingleCodepoint(phonemeStr)) {
          fprintf(stderr, "\"%s\" is not a single codepoint\n",
                  phonemeStr.c_str());
          throw std::runtime_error(
              "Phonemes must be one codepoint (phoneme silence)");
        }

        auto phoneme = getCodepoint(phonemeStr);
        (*synthesisConfig.phonemeSilenceSeconds)[phoneme] =
            phonemeItem.value().get<float>();
      }
    }
  }
}

void parseModelConfig(json &configRoot, ModelConfig &modelConfig) {
  modelConfig.numSpeakers = configRoot["num_speakers"].get<SpeakerId>();

  if (configRoot.contains("speaker_id_map")) {
    if (!modelConfig.speakerIdMap) {
      modelConfig.speakerIdMap.emplace();
    }

    auto speakerIdMapValue = configRoot["speaker_id_map"];
    for (auto &speakerItem : speakerIdMapValue.items()) {
      std::string speakerName = speakerItem.key();
      (*modelConfig.speakerIdMap)[speakerName] =
          speakerItem.value().get<SpeakerId>();
    }
  }
}

void loadModel(std::string modelPath, ModelSession &session, bool useCuda,
               const SessionConfig &sessionConfig) {
  validate_session_config(sessionConfig);
  const GraphOptimizationLevel ortOptLevel =
      map_graph_optimization_level(sessionConfig.graphOptimizationLevel);

#if defined(__linux__) && !defined(__ANDROID__)
  ScopedThreadCLocale c_locale_guard;
#endif

  printf(
      "Loading onnx model from %s (ep=%d, flags=0x%x, intraOp=%d, interOp=%d, graphOpt=%d)\n",
      modelPath.c_str(), sessionConfig.executionProvider, sessionConfig.epFlags,
      sessionConfig.intraOpNumThreads, sessionConfig.interOpNumThreads,
      sessionConfig.graphOptimizationLevel);
  session.env = Ort::Env(OrtLoggingLevel::ORT_LOGGING_LEVEL_WARNING,
                         instanceName.c_str());
  session.env.DisableTelemetryEvents();
  session.options.SetExecutionMode(ExecutionMode::ORT_SEQUENTIAL);

  if (useCuda) {
    OrtCUDAProviderOptions cuda_options{};
    cuda_options.cudnn_conv_algo_search = OrtCudnnConvAlgoSearchHeuristic;
    session.options.AppendExecutionProvider_CUDA(cuda_options);
  }

  if (sessionConfig.executionProvider == PIPER_EP_XNNPACK) {
    const int xnnThreads =
        sessionConfig.intraOpNumThreads > 0 ? sessionConfig.intraOpNumThreads : 2;
    session.options.SetIntraOpNumThreads(1);
    session.options.SetInterOpNumThreads(1);
    session.options.AddConfigEntry("session.intra_op.allow_spinning", "0");
    std::unordered_map<std::string, std::string> xnnpackOpts{
        {"intra_op_num_threads", std::to_string(xnnThreads)},
    };
    session.options.AppendExecutionProvider("XNNPACK", xnnpackOpts);
  } else if (sessionConfig.executionProvider == PIPER_EP_NNAPI) {
#ifdef __ANDROID__
    const int apiLevel = get_android_api_level();
    if (apiLevel > 0 && apiLevel < 29) {
      throw std::runtime_error(
          "NNAPI execution provider requires Android API >= 29 (current: " +
          std::to_string(apiLevel) + ")");
    }
    if (sessionConfig.intraOpNumThreads > 0) {
      session.options.SetIntraOpNumThreads(sessionConfig.intraOpNumThreads);
    }
    if (sessionConfig.interOpNumThreads > 0) {
      session.options.SetInterOpNumThreads(sessionConfig.interOpNumThreads);
    }
    uint32_t nnapiFlags = static_cast<uint32_t>(NNAPI_FLAG_CPU_DISABLED);
    if ((sessionConfig.epFlags & PIPER_NNAPI_USE_FP16) != 0) {
      nnapiFlags |= static_cast<uint32_t>(NNAPI_FLAG_USE_FP16);
    }
    if ((sessionConfig.epFlags & PIPER_NNAPI_USE_NCHW) != 0) {
      nnapiFlags |= static_cast<uint32_t>(NNAPI_FLAG_USE_NCHW);
    }
    Ort::ThrowOnError(OrtSessionOptionsAppendExecutionProvider_Nnapi(
        session.options, nnapiFlags));
#else
    throw std::runtime_error(
        "NNAPI execution provider is only supported on Android");
#endif
  } else {
    if (sessionConfig.intraOpNumThreads > 0) {
      session.options.SetIntraOpNumThreads(sessionConfig.intraOpNumThreads);
    }
    if (sessionConfig.interOpNumThreads > 0) {
      session.options.SetInterOpNumThreads(sessionConfig.interOpNumThreads);
    }
  }

  session.options.SetGraphOptimizationLevel(ortOptLevel);

  session.options.DisableCpuMemArena();
  session.options.DisableMemPattern();
  session.options.DisableProfiling();

  auto startTime = std::chrono::steady_clock::now();

#ifdef _WIN32
  auto modelPathW = std::wstring(modelPath.begin(), modelPath.end());
  auto modelPathStr = modelPathW.c_str();
#else
  auto modelPathStr = modelPath.c_str();
#endif

  session.onnx = Ort::Session(session.env, modelPathStr, session.options);

  auto endTime = std::chrono::steady_clock::now();
  printf("Loaded onnx model in %f second(s)\n",
         std::chrono::duration<double>(endTime - startTime).count());
}

void loadVoice(std::string modelPath,
               std::string modelConfigPath, Voice &voice,
               std::optional<SpeakerId> &speakerId, bool useCuda,
               const SessionConfig &sessionConfig) {
  printf("Parsing voice config at %s\n", modelConfigPath.c_str());
  std::ifstream modelConfigFile(modelConfigPath);
  voice.configRoot = json::parse(modelConfigFile);

  parsePhonemizeConfig(voice.configRoot, voice.phonemizeConfig);
  parseSynthesisConfig(voice.configRoot, voice.synthesisConfig);
  parseModelConfig(voice.configRoot, voice.modelConfig);

  if (voice.modelConfig.numSpeakers > 1) {
    if (speakerId) {
      voice.synthesisConfig.speakerId = speakerId;
    } else {
      voice.synthesisConfig.speakerId = 0;
    }
  }

  printf("Voice contains %d speaker(s)\n", voice.modelConfig.numSpeakers);

  loadModel(modelPath, voice.session, useCuda, sessionConfig);
}

void synthesize(std::vector<PhonemeId> &phonemeIds,
                SynthesisConfig &synthesisConfig, ModelSession &session,
                std::vector<int16_t> &audioBuffer, SynthesisResult &result) {
  printf("Synthesizing audio for %d phoneme id(s)\n", (int)phonemeIds.size());

  auto memoryInfo = Ort::MemoryInfo::CreateCpu(
      OrtAllocatorType::OrtArenaAllocator, OrtMemType::OrtMemTypeDefault);

  std::vector<int64_t> phonemeIdLengths{(int64_t)phonemeIds.size()};
  std::vector<float> scales{synthesisConfig.noiseScale,
                            synthesisConfig.lengthScale,
                            synthesisConfig.noiseW};

  std::vector<Ort::Value> inputTensors;
  std::vector<int64_t> phonemeIdsShape{1, (int64_t)phonemeIds.size()};
  inputTensors.push_back(Ort::Value::CreateTensor<int64_t>(
      memoryInfo, phonemeIds.data(), phonemeIds.size(), phonemeIdsShape.data(),
      phonemeIdsShape.size()));

  std::vector<int64_t> phomemeIdLengthsShape{(int64_t)phonemeIdLengths.size()};
  inputTensors.push_back(Ort::Value::CreateTensor<int64_t>(
      memoryInfo, phonemeIdLengths.data(), phonemeIdLengths.size(),
      phomemeIdLengthsShape.data(), phomemeIdLengthsShape.size()));

  std::vector<int64_t> scalesShape{(int64_t)scales.size()};
  inputTensors.push_back(
      Ort::Value::CreateTensor<float>(memoryInfo, scales.data(), scales.size(),
                                      scalesShape.data(), scalesShape.size()));

  std::vector<int64_t> speakerId{
      (int64_t)synthesisConfig.speakerId.value_or(0)};
  std::vector<int64_t> speakerIdShape{(int64_t)speakerId.size()};

  if (synthesisConfig.speakerId) {
    inputTensors.push_back(Ort::Value::CreateTensor<int64_t>(
        memoryInfo, speakerId.data(), speakerId.size(), speakerIdShape.data(),
        speakerIdShape.size()));
  }

  std::array<const char *, 4> inputNames = {"input", "input_lengths", "scales",
                                            "sid"};
  std::array<const char *, 1> outputNames = {"output"};

  auto startTime = std::chrono::steady_clock::now();
  auto outputTensors = session.onnx.Run(
      Ort::RunOptions{nullptr}, inputNames.data(), inputTensors.data(),
      inputTensors.size(), outputNames.data(), outputNames.size());
  auto endTime = std::chrono::steady_clock::now();

  if ((outputTensors.size() != 1) || (!outputTensors.front().IsTensor())) {
    throw std::runtime_error("Invalid output tensors");
  }
  auto inferDuration = std::chrono::duration<double>(endTime - startTime);
  result.inferSeconds = inferDuration.count();

  const float *audio = outputTensors.front().GetTensorData<float>();
  auto audioShape =
      outputTensors.front().GetTensorTypeAndShapeInfo().GetShape();
  int64_t audioCount = audioShape[audioShape.size() - 1];

  result.audioSeconds = (double)audioCount / (double)synthesisConfig.sampleRate;
  result.realTimeFactor = 0.0;
  if (result.audioSeconds > 0) {
    result.realTimeFactor = result.inferSeconds / result.audioSeconds;
  }
  printf("Synthesized %f second(s) of audio in %f second(s)\n",
         result.audioSeconds, result.inferSeconds);

  float maxAudioValue = 0.01f;
  for (int64_t i = 0; i < audioCount; i++) {
    float audioValue = std::fabs(audio[i]);
    if (audioValue > maxAudioValue) {
      maxAudioValue = audioValue;
    }
  }

  audioBuffer.reserve(
      static_cast<std::size_t>(std::max<int64_t>(0, audioCount)));

  float audioScale = (MAX_WAV_VALUE / std::max(0.01f, maxAudioValue));
  for (int64_t i = 0; i < audioCount; i++) {
    int16_t intAudioValue = static_cast<int16_t>(
        std::clamp(audio[i] * audioScale,
                   static_cast<float>(std::numeric_limits<int16_t>::min()),
                   static_cast<float>(std::numeric_limits<int16_t>::max())));

    audioBuffer.push_back(intAudioValue);
  }

  for (std::size_t i = 0; i < outputTensors.size(); i++) {
    Ort::detail::OrtRelease(outputTensors[i].release());
  }

  for (std::size_t i = 0; i < inputTensors.size(); i++) {
    Ort::detail::OrtRelease(inputTensors[i].release());
  }
}

void textToAudio(Voice &voice, std::string text, std::vector<int16_t> &audioBuffer, SynthesisResult &result, const std::function<void()> &audioCallback) {
  std::size_t sentenceSilenceSamples = 0;
  if (voice.synthesisConfig.sentenceSilenceSeconds > 0) {
    sentenceSilenceSamples = (std::size_t)(
        voice.synthesisConfig.sentenceSilenceSeconds *
        voice.synthesisConfig.sampleRate * voice.synthesisConfig.channels);
  }

  printf("Phonemizing text: %s\n", text.c_str());
  std::vector<std::vector<Phoneme>> phonemes;

  if (voice.phonemizeConfig.phonemeType == eSpeakPhonemes) {
    eSpeakPhonemeConfig eSpeakConfig;
    eSpeakConfig.locale = voice.phonemizeConfig.locale;
    phonemize_eSpeak(text, eSpeakConfig, phonemes);
  } else {
    CodepointsPhonemeConfig codepointsConfig;
    phonemize_codepoints(text, codepointsConfig, phonemes);
  }

  std::vector<PhonemeId> phonemeIds;
  std::map<Phoneme, std::size_t> missingPhonemes;
  for (auto phonemesIter = phonemes.begin(); phonemesIter != phonemes.end();
       ++phonemesIter) {
    std::vector<Phoneme> &sentencePhonemes = *phonemesIter;

    std::vector<std::shared_ptr<std::vector<Phoneme>>> phrasePhonemes;
    std::vector<SynthesisResult> phraseResults;
    std::vector<size_t> phraseSilenceSamples;

    PhonemeIdConfig idConfig;
    idConfig.phonemeIdMap =
        std::make_shared<PhonemeIdMap>(voice.phonemizeConfig.phonemeIdMap);

    if (voice.synthesisConfig.phonemeSilenceSeconds) {
      std::map<Phoneme, float> &phonemeSilenceSeconds =
          *voice.synthesisConfig.phonemeSilenceSeconds;

      auto currentPhrasePhonemes = std::make_shared<std::vector<Phoneme>>();
      phrasePhonemes.push_back(currentPhrasePhonemes);

      for (auto sentencePhonemesIter = sentencePhonemes.begin();
           sentencePhonemesIter != sentencePhonemes.end();
           sentencePhonemesIter++) {
        Phoneme &currentPhoneme = *sentencePhonemesIter;
        currentPhrasePhonemes->push_back(currentPhoneme);

        if (phonemeSilenceSeconds.count(currentPhoneme) > 0) {
          phraseSilenceSamples.push_back(
              (std::size_t)(phonemeSilenceSeconds[currentPhoneme] *
                            voice.synthesisConfig.sampleRate *
                            voice.synthesisConfig.channels));

          currentPhrasePhonemes = std::make_shared<std::vector<Phoneme>>();
          phrasePhonemes.push_back(currentPhrasePhonemes);
        }
      }
    } else {
      phrasePhonemes.push_back(
          std::make_shared<std::vector<Phoneme>>(sentencePhonemes));
    }

    while (phraseResults.size() < phrasePhonemes.size()) {
      phraseResults.emplace_back();
    }

    while (phraseSilenceSamples.size() < phrasePhonemes.size()) {
      phraseSilenceSamples.push_back(0);
    }

    for (size_t phraseIdx = 0; phraseIdx < phrasePhonemes.size(); phraseIdx++) {
      if (phrasePhonemes[phraseIdx]->empty()) {
        continue;
      }

      phonemes_to_ids(*(phrasePhonemes[phraseIdx]), idConfig, phonemeIds,
                      missingPhonemes);

      synthesize(phonemeIds, voice.synthesisConfig, voice.session, audioBuffer,
                 phraseResults[phraseIdx]);

      for (std::size_t i = 0; i < phraseSilenceSamples[phraseIdx]; i++) {
        audioBuffer.push_back(0);
      }

      result.audioSeconds += phraseResults[phraseIdx].audioSeconds;
      result.inferSeconds += phraseResults[phraseIdx].inferSeconds;

      phonemeIds.clear();
    }

    if (sentenceSilenceSamples > 0) {
      for (std::size_t i = 0; i < sentenceSilenceSamples; i++) {
        audioBuffer.push_back(0);
      }
    }

    if (audioCallback) {
      audioCallback();
      audioBuffer.clear();
    }

    phonemeIds.clear();
  }

  if (!missingPhonemes.empty()) {
    printf("Missing %zu phoneme(s) from phoneme/id map!\n",
           missingPhonemes.size());

    for (auto phonemeCount : missingPhonemes) {
      std::string phonemeStr;
      utf8::append(phonemeCount.first, std::back_inserter(phonemeStr));
      printf("Missing \"%s\" (\\u%04X): %zu time(s)\n", phonemeStr.c_str(),
             (uint32_t)phonemeCount.first, phonemeCount.second);
    }
  }

  if (result.audioSeconds > 0) {
    result.realTimeFactor = result.inferSeconds / result.audioSeconds;
  }
}

void textToWavFile(Voice &voice, std::string text,
                   std::ostream &audioFile, SynthesisResult &result) {
  std::vector<int16_t> audioBuffer;
  textToAudio(voice, text, audioBuffer, result, nullptr);

  auto synthesisConfig = voice.synthesisConfig;
  writeWavHeader(synthesisConfig.sampleRate, synthesisConfig.sampleWidth,
                 synthesisConfig.channels, (int32_t)audioBuffer.size(),
                 audioFile);

  audioFile.write((const char *)audioBuffer.data(),
                  sizeof(int16_t) * audioBuffer.size());
}

} // namespace piper
