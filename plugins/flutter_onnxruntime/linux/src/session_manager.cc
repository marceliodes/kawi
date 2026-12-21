// Copyright (c) MASIC AI
// All rights reserved.
//
// This source code is licensed under the license found in the
// LICENSE file in the root directory of this source tree.

#include "session_manager.h"
#include <algorithm>
#include <cctype>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <iostream>
#include <locale.h>
#include <unistd.h>
#include <unordered_set>

namespace {

// onnx <= 1.22 parses operator function bodies (e.g. HardSwish) from their text form with
// locale-dependent std::stof. GTK sets the process locale from the user's environment, so under
// comma-decimal locales (de_DE, fr_FR, ...) fractional constants such as HardSwish's alpha = 1/6
// silently parse as 0 and the operator returns all zeros (issue #73, onnx/onnx#8111). Switch
// LC_NUMERIC to "C" around the two calls that trigger that parsing: creation of the process's first
// Ort::Env, which registers the operator schemas, and session construction, where context-dependent
// bodies (LayerNormalization, Gelu, ...) are parsed. uselocale is thread-local, so the host app's
// global locale is untouched.
//
// Only schemas this plugin registers are protected: native code that creates an Ort::Env first must
// be locale-safe on its own. Keep the guard even once onnx ships the upstream fix —
// USE_SYSTEM_ONNXRUNTIME defaults to ON, so the onnx version behind the plugin is not pinned here.
class ScopedCLocale {
public:
  ScopedCLocale() : c_locale_(newlocale(LC_NUMERIC_MASK, "C", (locale_t)0)) {
    if (c_locale_ != (locale_t)0) {
      previous_ = uselocale(c_locale_);
    } else {
      // A silently degraded guard is indistinguishable from the unfixed build, so leave a trace.
      std::cerr << "flutter_onnxruntime: newlocale(\"C\") failed; ONNX operator constants may parse "
                   "incorrectly under the current locale (issue #73)"
                << std::endl;
    }
  }
  ~ScopedCLocale() {
    if (previous_ != (locale_t)0) {
      uselocale(previous_);
    }
    if (c_locale_ != (locale_t)0) {
      freelocale(c_locale_);
    }
  }

  // Owns a locale_t; a copy would double-freelocale it.
  ScopedCLocale(const ScopedCLocale &) = delete;
  ScopedCLocale &operator=(const ScopedCLocale &) = delete;

private:
  locale_t c_locale_;
  locale_t previous_ = (locale_t)0;
};

Ort::Env createOrtEnv() {
  ScopedCLocale locale_guard;
  return Ort::Env(ORT_LOGGING_LEVEL_WARNING, "FlutterOnnxRuntime");
}

constexpr const char *kWebGpuRegistrationName = "webgpu_ep";
constexpr const char *kWebGpuLibraryFileName = "libonnxruntime_providers_webgpu.so";

void SessionManagerAnchor() {}

std::string toLowerAscii(const char *s) {
  std::string out = s ? s : "";
  std::transform(out.begin(), out.end(), out.begin(),
                 [](unsigned char ch) { return static_cast<char>(std::tolower(ch)); });
  return out;
}

std::string dirNameOf(const std::string &path) {
  const size_t pos = path.rfind('/');
  if (pos == std::string::npos) {
    return ".";
  }
  if (pos == 0) {
    return "/";
  }
  return path.substr(0, pos);
}

bool isWebGpuEpName(const char *ep_name) {
  if (ep_name == nullptr) {
    return false;
  }
  return std::strcmp(ep_name, "WebGpuExecutionProvider") == 0 || std::strcmp(ep_name, "WebGPU") == 0;
}

bool isVirtualHardwareDevice(const Ort::ConstHardwareDevice &hw) {
  const char *is_virtual = hw.Metadata().GetValue("is_virtual");
  return is_virtual != nullptr && std::strcmp(is_virtual, "1") == 0;
}

} // namespace

SessionManager::SessionManager() : next_session_id_(1), env_(createOrtEnv()) {
  // Initialize ONNX Runtime environment in constructor
}

SessionManager::~SessionManager() {
  // Clear all sessions first so no live OrtSession holds references to plugin EP factories.
  std::lock_guard<std::mutex> lock(mutex_);
  sessions_.clear();
  if (webgpu_plugin_registered_) {
    try {
      env_.UnregisterExecutionProviderLibrary(kWebGpuRegistrationName);
    } catch (const Ort::Exception &e) {
      std::cerr << "flutter_onnxruntime: Failed to unregister WebGPU EP library: " << e.what() << std::endl;
    } catch (...) {
      std::cerr << "flutter_onnxruntime: Unknown error unregistering WebGPU EP library" << std::endl;
    }
    webgpu_plugin_registered_ = false;
  }
}

std::string SessionManager::resolveWebGpuPluginPathLocked(std::string *missing_error_out) const {
  if (missing_error_out != nullptr) {
    missing_error_out->clear();
  }

  const char *env_path = std::getenv("ORT_WEBGPU_EP_PATH");
  if (env_path != nullptr && env_path[0] != '\0') {
    const std::string lower = toLowerAscii(env_path);
    if (lower == "0" || lower == "off" || lower == "false" || lower == "none") {
      return {};
    }
    if (::access(env_path, R_OK) == 0) {
      return std::string(env_path);
    }
    if (missing_error_out != nullptr) {
      *missing_error_out =
          std::string("ORT_WEBGPU_EP_PATH points to a missing or unreadable file: ") + env_path;
    }
    return {};
  }

  Dl_info dl_info{};
  if (::dladdr(reinterpret_cast<const void *>(&SessionManagerAnchor), &dl_info) != 0 &&
      dl_info.dli_fname != nullptr) {
    const std::string candidate = dirNameOf(dl_info.dli_fname) + "/" + kWebGpuLibraryFileName;
    if (::access(candidate.c_str(), R_OK) == 0) {
      return candidate;
    }
  }

  char exe_buf[4096];
  const ssize_t exe_len = ::readlink("/proc/self/exe", exe_buf, sizeof(exe_buf) - 1);
  if (exe_len > 0 && static_cast<size_t>(exe_len) < sizeof(exe_buf)) {
    exe_buf[exe_len] = '\0';
    const std::string candidate = dirNameOf(exe_buf) + "/lib/" + kWebGpuLibraryFileName;
    if (::access(candidate.c_str(), R_OK) == 0) {
      return candidate;
    }
  }

  if (missing_error_out != nullptr) {
    *missing_error_out =
        "WebGPU Plugin EP library (libonnxruntime_providers_webgpu.so) is not bundled or configured. "
        "Set ORT_WEBGPU_EP_PATH=/path/to/libonnxruntime_providers_webgpu.so or build with ORT_ENABLE_WEBGPU_EP=ON.";
  }
  return {};
}

bool SessionManager::tryEnsureWebGpuPluginRegisteredLocked() {
  std::string missing_error;
  const std::string plugin_path = resolveWebGpuPluginPathLocked(&missing_error);
  if (plugin_path.empty()) {
    webgpu_registration_error_ = missing_error;
    return webgpu_plugin_registered_;
  }

  if (webgpu_plugin_attempted_ && webgpu_attempted_path_ == plugin_path) {
    return webgpu_plugin_registered_;
  }

  if (webgpu_plugin_registered_) {
    try {
      env_.UnregisterExecutionProviderLibrary(kWebGpuRegistrationName);
    } catch (const std::exception &e) {
      std::cerr << "flutter_onnxruntime: Failed to unregister previous WebGPU EP library: " << e.what() << std::endl;
    }
    webgpu_plugin_registered_ = false;
    webgpu_device_logged_ = false;
  }

  webgpu_plugin_attempted_ = true;
  webgpu_attempted_path_ = plugin_path;
  webgpu_registration_error_.clear();

  try {
    ScopedCLocale locale_guard;
    env_.RegisterExecutionProviderLibrary(kWebGpuRegistrationName, plugin_path);
    webgpu_plugin_registered_ = true;
    return true;
  } catch (const Ort::Exception &e) {
    webgpu_registration_error_ =
        "Failed to register WebGPU Plugin EP (" + plugin_path + "): " + e.what() +
        " (ensure libvulkan.so.1 and a Vulkan ICD are available)";
    std::cerr << "flutter_onnxruntime: " << webgpu_registration_error_ << std::endl;
    return false;
  } catch (const std::exception &e) {
    webgpu_registration_error_ = "Failed to register WebGPU Plugin EP (" + plugin_path + "): " + e.what();
    std::cerr << "flutter_onnxruntime: " << webgpu_registration_error_ << std::endl;
    return false;
  }
}

std::vector<std::string> SessionManager::getRegisteredPluginProviders() {
  std::lock_guard<std::mutex> lock(mutex_);
  if (!tryEnsureWebGpuPluginRegisteredLocked()) {
    return {};
  }

  std::vector<std::string> names;
  std::unordered_set<std::string> seen;
  try {
    const std::vector<Ort::ConstEpDevice> devices = env_.GetEpDevices();
    for (const auto &device : devices) {
      const char *ep_name = device.EpName();
      if (isWebGpuEpName(ep_name) && seen.insert(ep_name).second) {
        names.emplace_back(ep_name);
      }
    }
  } catch (const std::exception &e) {
    std::cerr << "flutter_onnxruntime: Failed to query registered plugin EP devices: " << e.what() << std::endl;
  }
  return names;
}

void SessionManager::appendWebGpuExecutionProvider(Ort::SessionOptions &session_options, int device_id,
                                                   const std::unordered_map<std::string, std::string> &ep_options) {
  std::lock_guard<std::mutex> lock(mutex_);
  if (!tryEnsureWebGpuPluginRegisteredLocked()) {
    const std::string err = webgpu_registration_error_.empty()
                                ? "WebGPU Plugin EP is not available on this system."
                                : webgpu_registration_error_;
    throw Ort::Exception(err, ORT_FAIL);
  }

  const std::vector<Ort::ConstEpDevice> all_devices = env_.GetEpDevices();
  std::vector<Ort::ConstEpDevice> webgpu_devices;
  for (const auto &device : all_devices) {
    if (isWebGpuEpName(device.EpName())) {
      webgpu_devices.push_back(device);
    }
  }

  if (webgpu_devices.empty()) {
    throw Ort::Exception(
        "WebGPU Plugin EP registered, but no WebGPU/Vulkan EP devices were discovered. "
        "Verify libvulkan.so.1 and a supported GPU Vulkan driver are installed.",
        ORT_FAIL);
  }

  Ort::ConstEpDevice selected_device = webgpu_devices.front();
  if (device_id < 0) {
    throw Ort::Exception("Invalid WebGPU deviceId: " + std::to_string(device_id), ORT_INVALID_ARGUMENT);
  } else if (device_id > 0) {
    const size_t idx = static_cast<size_t>(device_id);
    if (idx >= webgpu_devices.size()) {
      throw Ort::Exception("Requested WebGPU deviceId " + std::to_string(device_id) + " out of range (discovered " +
                               std::to_string(webgpu_devices.size()) + " WebGPU device(s))",
                           ORT_INVALID_ARGUMENT);
    }
    selected_device = webgpu_devices[idx];
  } else {
    // Prefer a physical GPU adapter over a virtual/software Vulkan adapter when deviceId == 0.
    bool picked_hardware_gpu = false;
    for (const auto &candidate : webgpu_devices) {
      const Ort::ConstHardwareDevice hw = candidate.Device();
      if (hw.Type() == OrtHardwareDeviceType_GPU && !isVirtualHardwareDevice(hw)) {
        selected_device = candidate;
        picked_hardware_gpu = true;
        break;
      }
    }
    if (!picked_hardware_gpu) {
      for (const auto &candidate : webgpu_devices) {
        if (candidate.Device().Type() == OrtHardwareDeviceType_GPU) {
          selected_device = candidate;
          break;
        }
      }
    }
  }

  if (!webgpu_device_logged_) {
    const Ort::ConstHardwareDevice hw = selected_device.Device();
    std::cerr << "flutter_onnxruntime: Using WebGPU EP device ep="
              << (selected_device.EpName() ? selected_device.EpName() : "")
              << " ep_vendor=" << (selected_device.EpVendor() ? selected_device.EpVendor() : "")
              << " hw_vendor=" << (hw.Vendor() ? hw.Vendor() : "")
              << " vendor_id=0x" << std::hex << hw.VendorId()
              << " device_id=0x" << hw.DeviceId() << std::dec
              << " hw_type=" << static_cast<int>(hw.Type()) << std::endl;
    webgpu_device_logged_ = true;
  }

  std::vector<Ort::ConstEpDevice> target_devices{selected_device};
  session_options.AppendExecutionProvider_V2(env_, target_devices, ep_options);
}

std::string SessionManager::createSession(const char *model_path, const Ort::SessionOptions &session_options) {
  std::lock_guard<std::mutex> lock(mutex_);

  ScopedCLocale locale_guard;

  // Generate a session ID
  std::string session_id = generateSessionId();

  try {
    // Create a new session with the provided options
    std::unique_ptr<Ort::Session> ort_session = std::make_unique<Ort::Session>(env_, model_path, session_options);

    // Create session info
    SessionInfo session_info;
    session_info.session = std::move(ort_session);

    // Get input names
    Ort::AllocatorWithDefaultOptions allocator;
    size_t num_inputs = session_info.session->GetInputCount();
    session_info.input_names.clear();

    for (size_t i = 0; i < num_inputs; i++) {
      auto input_name = session_info.session->GetInputNameAllocated(i, allocator);
      session_info.input_names.push_back(std::string(input_name.get()));
    }

    // Get output names
    size_t num_outputs = session_info.session->GetOutputCount();
    session_info.output_names.clear();

    for (size_t i = 0; i < num_outputs; i++) {
      auto output_name = session_info.session->GetOutputNameAllocated(i, allocator);
      session_info.output_names.push_back(std::string(output_name.get()));
    }

    // Store the session info
    sessions_[session_id] = std::move(session_info);

    return session_id;
  } catch (const Ort::Exception &e) {
    std::cerr << "ONNX Runtime Error: " << e.what() << std::endl;
    throw;
  } catch (const std::exception &e) {
    std::cerr << "Error: " << e.what() << std::endl;
    throw;
  }
}

bool SessionManager::closeSession(const std::string &session_id) {
  std::lock_guard<std::mutex> lock(mutex_);

  auto it = sessions_.find(session_id);
  if (it != sessions_.end()) {
    sessions_.erase(it);
    return true;
  }

  return false;
}

bool SessionManager::hasSession(const std::string &session_id) {
  std::lock_guard<std::mutex> lock(mutex_);
  return sessions_.find(session_id) != sessions_.end();
}

std::vector<std::string> SessionManager::getInputNames(const std::string &session_id) {
  std::lock_guard<std::mutex> lock(mutex_);

  auto it = sessions_.find(session_id);
  if (it != sessions_.end()) {
    return it->second.input_names;
  }

  return {};
}

std::vector<std::string> SessionManager::getOutputNames(const std::string &session_id) {
  std::lock_guard<std::mutex> lock(mutex_);

  auto it = sessions_.find(session_id);
  if (it != sessions_.end()) {
    return it->second.output_names;
  }

  return {};
}

std::string SessionManager::generateSessionId() { return "session_" + std::to_string(next_session_id_++); }

// Get element type string helper
const char *SessionManager::getElementTypeString(ONNXTensorElementDataType element_type) {
  switch (element_type) {
  case ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT:
    return "float32";
  case ONNX_TENSOR_ELEMENT_DATA_TYPE_UINT8:
    return "uint8";
  case ONNX_TENSOR_ELEMENT_DATA_TYPE_INT8:
    return "int8";
  case ONNX_TENSOR_ELEMENT_DATA_TYPE_UINT16:
    return "uint16";
  case ONNX_TENSOR_ELEMENT_DATA_TYPE_INT16:
    return "int16";
  case ONNX_TENSOR_ELEMENT_DATA_TYPE_INT32:
    return "int32";
  case ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64:
    return "int64";
  case ONNX_TENSOR_ELEMENT_DATA_TYPE_STRING:
    return "string";
  case ONNX_TENSOR_ELEMENT_DATA_TYPE_BOOL:
    return "bool";
  case ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT16:
    return "float16";
  case ONNX_TENSOR_ELEMENT_DATA_TYPE_DOUBLE:
    return "float64";
  case ONNX_TENSOR_ELEMENT_DATA_TYPE_UINT32:
    return "uint32";
  case ONNX_TENSOR_ELEMENT_DATA_TYPE_UINT64:
    return "uint64";
  case ONNX_TENSOR_ELEMENT_DATA_TYPE_COMPLEX64:
    return "complex64";
  case ONNX_TENSOR_ELEMENT_DATA_TYPE_COMPLEX128:
    return "complex128";
  case ONNX_TENSOR_ELEMENT_DATA_TYPE_BFLOAT16:
    return "bfloat16";
  default:
    return "unknown";
  }
}

// Get model metadata
ModelMetadata SessionManager::getModelMetadata(const std::string &session_id) {
  std::lock_guard<std::mutex> lock(mutex_);
  ModelMetadata metadata{};

  auto it = sessions_.find(session_id);
  if (it != sessions_.end()) {
    try {
      Ort::Session *session = it->second.session.get();
      if (session) {
        // Get model metadata
        Ort::ModelMetadata model_metadata = session->GetModelMetadata();
        Ort::AllocatorWithDefaultOptions allocator;

        // Extract metadata details
        auto producer_name = model_metadata.GetProducerNameAllocated(allocator);
        auto graph_name = model_metadata.GetGraphNameAllocated(allocator);
        auto domain = model_metadata.GetDomainAllocated(allocator);
        auto description = model_metadata.GetDescriptionAllocated(allocator);

        metadata.producer_name = producer_name.get();
        metadata.graph_name = graph_name.get();
        metadata.domain = domain.get();
        metadata.description = description.get();
        metadata.version = model_metadata.GetVersion();

        // Add custom metadata if needed
        // Currently returning an empty map as in the original implementation
      }
    } catch (const Ort::Exception &e) {
      std::cerr << "ONNX Runtime Error: " << e.what() << std::endl;
    } catch (const std::exception &e) {
      std::cerr << "Error: " << e.what() << std::endl;
    }
  }

  return metadata;
}

// Get input info
std::vector<TensorInfo> SessionManager::getInputInfo(const std::string &session_id) {
  std::lock_guard<std::mutex> lock(mutex_);
  std::vector<TensorInfo> info_list;

  auto it = sessions_.find(session_id);
  if (it != sessions_.end()) {
    try {
      Ort::Session *session = it->second.session.get();
      if (session) {
        size_t num_inputs = session->GetInputCount();
        Ort::AllocatorWithDefaultOptions allocator;

        for (size_t i = 0; i < num_inputs; i++) {
          TensorInfo info{};

          // Get input name
          auto input_name = session->GetInputNameAllocated(i, allocator);
          info.name = input_name.get();

          // Get type and shape
          auto type_info = session->GetInputTypeInfo(i);
          ONNXType onnx_type = type_info.GetONNXType();

          if (onnx_type == ONNX_TYPE_TENSOR) {
            auto tensor_info = type_info.GetTensorTypeAndShapeInfo();
            info.shape = tensor_info.GetShape();

            // Get element type
            ONNXTensorElementDataType element_type = tensor_info.GetElementType();
            info.type = getElementTypeString(element_type);
          } else {
            // Non-tensor type
            info.type = "non-tensor";
          }

          info_list.push_back(info);
        }
      }
    } catch (const Ort::Exception &e) {
      std::cerr << "ONNX Runtime Error: " << e.what() << std::endl;
    } catch (const std::exception &e) {
      std::cerr << "Error: " << e.what() << std::endl;
    }
  }

  return info_list;
}

// Get output info
std::vector<TensorInfo> SessionManager::getOutputInfo(const std::string &session_id) {
  std::lock_guard<std::mutex> lock(mutex_);
  std::vector<TensorInfo> info_list;

  auto it = sessions_.find(session_id);
  if (it != sessions_.end()) {
    try {
      Ort::Session *session = it->second.session.get();
      if (session) {
        size_t num_outputs = session->GetOutputCount();
        Ort::AllocatorWithDefaultOptions allocator;

        for (size_t i = 0; i < num_outputs; i++) {
          TensorInfo info{};

          // Get output name
          auto output_name = session->GetOutputNameAllocated(i, allocator);
          info.name = output_name.get();

          // Get type and shape
          auto type_info = session->GetOutputTypeInfo(i);
          ONNXType onnx_type = type_info.GetONNXType();

          if (onnx_type == ONNX_TYPE_TENSOR) {
            auto tensor_info = type_info.GetTensorTypeAndShapeInfo();
            info.shape = tensor_info.GetShape();

            // Get element type
            ONNXTensorElementDataType element_type = tensor_info.GetElementType();
            info.type = getElementTypeString(element_type);
          } else {
            // Non-tensor type
            info.type = "non-tensor";
          }

          info_list.push_back(info);
        }
      }
    } catch (const Ort::Exception &e) {
      std::cerr << "ONNX Runtime Error: " << e.what() << std::endl;
    } catch (const std::exception &e) {
      std::cerr << "Error: " << e.what() << std::endl;
    }
  }

  return info_list;
}

// Run inference with provided input names
std::vector<Ort::Value> SessionManager::runInference(const std::string &session_id,
                                                     const std::vector<Ort::Value> &input_tensors,
                                                     const std::vector<std::string> &input_names,
                                                     Ort::RunOptions *run_options) {

  std::lock_guard<std::mutex> lock(mutex_);
  std::vector<Ort::Value> output_tensors;

  auto it = sessions_.find(session_id);
  if (it == sessions_.end()) {
    throw Ort::Exception("Session not found", ORT_INVALID_ARGUMENT);
  }

  Ort::Session *session = it->second.session.get();
  if (!session) {
    throw Ort::Exception("Session is invalid", ORT_INVALID_ARGUMENT);
  }

  if (input_tensors.empty()) {
    throw Ort::Exception("No input tensors provided", ORT_INVALID_ARGUMENT);
  }

  if (input_names.size() != input_tensors.size()) {
    throw Ort::Exception("Number of input names must match number of input tensors", ORT_INVALID_ARGUMENT);
  }

  // Prepare input names
  std::vector<const char *> input_names_char;
  for (const auto &name : input_names) {
    input_names_char.push_back(name.c_str());
  }

  // Prepare output names
  std::vector<const char *> output_names_char;
  for (const auto &name : it->second.output_names) {
    output_names_char.push_back(name.c_str());
  }

  // Create default run options if none provided
  Ort::RunOptions default_run_options;
  Ort::RunOptions *run_opts = run_options ? run_options : &default_run_options;

  // Run inference - let exceptions propagate out
  output_tensors = session->Run(*run_opts, input_names_char.data(), input_tensors.data(), input_tensors.size(),
                                output_names_char.data(), output_names_char.size());

  return output_tensors;
}