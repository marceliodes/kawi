// Copyright (c) MASIC AI
// All rights reserved.
//
// This source code is licensed under the license found in the
// LICENSE file in the root directory of this source tree.

#include "flutter_onnxruntime_plugin.h"

// This must be included before many other Windows headers.
#include <windows.h>

// For getPlatformVersion; remove unless needed for your plugin implementation.
#include <VersionHelpers.h>

#include <flutter/method_channel.h>
#include <flutter/plugin_registrar.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>

#include <condition_variable>
#include <deque>
#include <exception>
#include <iostream>
#include <memory>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <unordered_map>
#include <utility>
#include <vector>

// Include our implementation headers
#include "src/session_manager.h"
#include "src/tensor_manager.h"
#include "src/value_conversion.h"
#include "src/windows_utils.h"

#include "include/flutter_onnxruntime/export.h"

namespace flutter_onnxruntime {

namespace {

using MethodResultPtr = std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>;

void SendSuccess(MethodResultPtr &result, const flutter::EncodableValue &value) {
  if (result) {
    auto res = std::move(result);
    res->Success(value);
  }
}

void SendSuccessNull(MethodResultPtr &result) {
  if (result) {
    auto res = std::move(result);
    res->Success(nullptr);
  }
}

void SendError(MethodResultPtr &result, const std::string &code, const std::string &message) {
  if (result) {
    auto res = std::move(result);
    res->Error(code, message, nullptr);
  }
}

void SendNotImplemented(MethodResultPtr &result) {
  if (result) {
    auto res = std::move(result);
    res->NotImplemented();
  }
}

bool TryGetIntOption(const flutter::EncodableMap &map, const char *key, int &out_value) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) {
    return false;
  }
  if (std::holds_alternative<int32_t>(it->second)) {
    out_value = static_cast<int>(std::get<int32_t>(it->second));
    return true;
  }
  if (std::holds_alternative<int64_t>(it->second)) {
    out_value = static_cast<int>(std::get<int64_t>(it->second));
    return true;
  }
  return false;
}

struct WorkerTask {
  std::string method_name;
  flutter::EncodableValue arguments;
  MethodResultPtr result;
};

} // namespace

// Private implementation class owning managers and the single serialized background worker thread.
class FlutterOnnxruntimePluginImpl {
public:
  FlutterOnnxruntimePluginImpl()
      : sessionManager_(std::make_unique<SessionManager>()),
        tensorManager_(std::make_unique<TensorManager>()),
        stopping_(false) {
    // Start the dedicated worker thread only after all other members are initialized.
    workerThread_ = std::thread(&FlutterOnnxruntimePluginImpl::WorkerLoop, this);
  }

  ~FlutterOnnxruntimePluginImpl() { Shutdown(); }

  FlutterOnnxruntimePluginImpl(const FlutterOnnxruntimePluginImpl &) = delete;
  FlutterOnnxruntimePluginImpl &operator=(const FlutterOnnxruntimePluginImpl &) = delete;

  void Enqueue(WorkerTask task) {
    {
      std::lock_guard<std::mutex> lock(queueMutex_);
      if (!stopping_) {
        taskQueue_.push_back(std::move(task));
        queueCv_.notify_one();
        return;
      }
    }
    SendError(task.result, "PLUGIN_DISPOSED", "Plugin is shutting down");
  }

  void Shutdown() {
    std::deque<WorkerTask> cancelled_tasks;
    {
      std::lock_guard<std::mutex> lock(queueMutex_);
      stopping_ = true;
      cancelled_tasks.swap(taskQueue_);
    }
    queueCv_.notify_all();

    if (workerThread_.joinable()) {
      workerThread_.join();
    }

    for (auto &task : cancelled_tasks) {
      SendError(task.result, "PLUGIN_DISPOSED", "Plugin disposed before method call executed");
    }

    // Destroy tensors before sessions/env because Ort::Value objects may reference ORT allocators.
    tensorManager_.reset();
    sessionManager_.reset();
  }

private:
  void WorkerLoop() {
    while (true) {
      WorkerTask task;
      {
        std::unique_lock<std::mutex> lock(queueMutex_);
        queueCv_.wait(lock, [this]() { return stopping_ || !taskQueue_.empty(); });
        if (stopping_) {
          break;
        }
        task = std::move(taskQueue_.front());
        taskQueue_.pop_front();
      }

      try {
        ExecuteTask(task);
        if (task.result) {
          SendError(task.result, "INTERNAL_ERROR", "Method handler completed without sending a response");
        }
      } catch (const std::exception &e) {
        SendError(task.result, "INTERNAL_ERROR", e.what());
      } catch (...) {
        SendError(task.result, "INTERNAL_ERROR", "Unknown error occurred");
      }
    }
  }

  void ExecuteTask(WorkerTask &task) {
    const std::string &method_name = task.method_name;

    // OrtValue-related methods
    if (method_name == "createOrtValue") {
      HandleCreateOrtValue(task.arguments, task.result);
      return;
    } else if (method_name == "convertOrtValue") {
      HandleConvertOrtValue(task.arguments, task.result);
      return;
    } else if (method_name == "getOrtValueData") {
      HandleGetOrtValueData(task.arguments, task.result);
      return;
    } else if (method_name == "releaseOrtValue") {
      HandleReleaseOrtValue(task.arguments, task.result);
      return;
    }

    // Session-related methods
    if (method_name == "createSession") {
      HandleCreateSession(task.arguments, task.result);
      return;
    } else if (method_name == "getAvailableProviders") {
      HandleGetAvailableProviders(task.result);
      return;
    } else if (method_name == "runInference") {
      HandleRunInference(task.arguments, task.result);
      return;
    } else if (method_name == "closeSession") {
      HandleCloseSession(task.arguments, task.result);
      return;
    } else if (method_name == "getMetadata") {
      HandleGetMetadata(task.arguments, task.result);
      return;
    } else if (method_name == "getInputInfo") {
      HandleGetInputInfo(task.arguments, task.result);
      return;
    } else if (method_name == "getOutputInfo") {
      HandleGetOutputInfo(task.arguments, task.result);
      return;
    }

    SendNotImplemented(task.result);
  }

  void HandleCreateOrtValue(const flutter::EncodableValue &arguments, MethodResultPtr &result) {
    const auto *args = std::get_if<flutter::EncodableMap>(&arguments);
    if (!args) {
      SendError(result, "INVALID_ARG", "Arguments must be provided as a map");
      return;
    }

    try {
      // Extract source type
      auto source_type_it = args->find(flutter::EncodableValue("sourceType"));
      if (source_type_it == args->end() || !std::holds_alternative<std::string>(source_type_it->second)) {
        SendError(result, "INVALID_ARG", "Source type must be a non-null string");
        return;
      }
      std::string source_type = std::get<std::string>(source_type_it->second);

      // Extract data
      auto data_it = args->find(flutter::EncodableValue("data"));
      if (data_it == args->end()) {
        SendError(result, "INVALID_ARG", "Data must be provided");
        return;
      }
      const flutter::EncodableValue &data_value = data_it->second;

      // Extract shape
      auto shape_it = args->find(flutter::EncodableValue("shape"));
      if (shape_it == args->end() || !std::holds_alternative<flutter::EncodableList>(shape_it->second)) {
        SendError(result, "INVALID_ARG", "Shape must be a non-null list");
        return;
      }

      // Convert shape to vector<int64_t>
      const flutter::EncodableList &shape_list = std::get<flutter::EncodableList>(shape_it->second);
      std::vector<int64_t> shape;
      shape.reserve(shape_list.size());
      for (const auto &dim : shape_list) {
        if (std::holds_alternative<int32_t>(dim)) {
          shape.push_back(std::get<int32_t>(dim));
        } else if (std::holds_alternative<int64_t>(dim)) {
          shape.push_back(std::get<int64_t>(dim));
        } else {
          SendError(result, "INVALID_ARG", "Shape dimensions must be integers");
          return;
        }
      }

      // Create tensor based on source type
      // Note: Typed list in Dart is EncodableValue type
      // List<T> in Dart is EncodableList type
      // Dart always passes typed list except for bool
      std::string tensor_id;
      if (source_type == "float32") {
        if (!std::holds_alternative<std::vector<float>>(data_value)) {
          SendError(result, "INVALID_ARG", "Float32 data must be a list");
          return;
        }
        const auto &float_data = std::get<std::vector<float>>(data_value);
        tensor_id = tensorManager_->createFloat32Tensor(float_data, shape);
      } else if (source_type == "int32") {
        if (!std::holds_alternative<std::vector<int32_t>>(data_value)) {
          SendError(result, "INVALID_ARG", "Int32 data must be a list");
          return;
        }
        const auto &int32_data = std::get<std::vector<int32_t>>(data_value);
        tensor_id = tensorManager_->createInt32Tensor(int32_data, shape);
      } else if (source_type == "int64") {
        if (!std::holds_alternative<std::vector<int64_t>>(data_value)) {
          SendError(result, "INVALID_ARG", "Int64 data must be a list");
          return;
        }
        const auto &int64_data = std::get<std::vector<int64_t>>(data_value);
        tensor_id = tensorManager_->createInt64Tensor(int64_data, shape);
      } else if (source_type == "uint8") {
        if (!std::holds_alternative<std::vector<uint8_t>>(data_value)) {
          SendError(result, "INVALID_ARG", "Uint8 data must be a list");
          return;
        }
        const auto &uint8_data = std::get<std::vector<uint8_t>>(data_value);
        tensor_id = tensorManager_->createUint8Tensor(uint8_data, shape);
      } else if (source_type == "bool") {
        // Note: for bool values, Dart always passes a List<bool>, not a typed list
        if (!std::holds_alternative<flutter::EncodableList>(data_value)) {
          SendError(result, "INVALID_ARG", "Bool data must be a list");
          return;
        }
        const auto &bool_data_list = std::get<flutter::EncodableList>(data_value);
        std::vector<bool> bool_data;
        bool_data.reserve(bool_data_list.size());

        for (const auto &item : bool_data_list) {
          if (std::holds_alternative<bool>(item)) {
            bool_data.push_back(std::get<bool>(item));
          } else if (std::holds_alternative<int32_t>(item)) {
            bool_data.push_back(std::get<int32_t>(item) != 0);
          }
        }
        tensor_id = tensorManager_->createBoolTensor(bool_data, shape);
      } else if (source_type == "string") {
        if (!std::holds_alternative<flutter::EncodableList>(data_value)) {
          SendError(result, "INVALID_ARG", "String data must be a list of strings");
          return;
        }
        const auto &string_data_list = std::get<flutter::EncodableList>(data_value);
        std::vector<std::string> string_data;
        string_data.reserve(string_data_list.size());

        for (const auto &item : string_data_list) {
          if (std::holds_alternative<std::string>(item)) {
            string_data.push_back(std::get<std::string>(item));
          }
        }
        tensor_id = tensorManager_->createStringTensor(string_data, shape);
      } else {
        SendError(result, "INVALID_ARG", "Unsupported data type: " + source_type);
        return;
      }

      // Return success with the tensor ID
      flutter::EncodableMap response;
      response[flutter::EncodableValue("valueId")] = flutter::EncodableValue(tensor_id);
      response[flutter::EncodableValue("dataType")] = flutter::EncodableValue(source_type);

      // Convert shape to Flutter list
      flutter::EncodableList response_shape;
      for (const auto &dim : shape) {
        response_shape.push_back(static_cast<int64_t>(dim));
      }
      response[flutter::EncodableValue("shape")] = flutter::EncodableValue(response_shape);

      SendSuccess(result, flutter::EncodableValue(response));
    } catch (const Ort::Exception &e) {
      SendError(result, "ORT_ERROR", e.what());
    } catch (const std::exception &e) {
      SendError(result, "PLUGIN_ERROR", e.what());
    } catch (...) {
      SendError(result, "INTERNAL_ERROR", "Unknown error occurred");
    }
  }

  void HandleConvertOrtValue(const flutter::EncodableValue &arguments, MethodResultPtr &result) {
    const auto *args = std::get_if<flutter::EncodableMap>(&arguments);
    if (!args) {
      SendError(result, "INVALID_ARG", "Arguments must be provided as a map");
      return;
    }

    try {
      // Extract value ID
      auto value_id_it = args->find(flutter::EncodableValue("valueId"));
      if (value_id_it == args->end() || !std::holds_alternative<std::string>(value_id_it->second)) {
        SendError(result, "INVALID_ARG", "Value ID must be a non-null string");
        return;
      }
      std::string value_id = std::get<std::string>(value_id_it->second);

      // Extract target type
      auto target_type_it = args->find(flutter::EncodableValue("targetType"));
      if (target_type_it == args->end() || !std::holds_alternative<std::string>(target_type_it->second)) {
        SendError(result, "INVALID_ARG", "Target type must be a non-null string");
        return;
      }
      std::string target_type = std::get<std::string>(target_type_it->second);

      std::string new_tensor_id;
      try {
        new_tensor_id = tensorManager_->convertTensor(value_id, target_type);
      } catch (const std::exception &e) {
        SendError(result, "CONVERSION_ERROR", e.what());
        return;
      }

      // Get the tensor shape
      std::vector<int64_t> shape = tensorManager_->getTensorShape(new_tensor_id);

      // Convert shape to Flutter list
      flutter::EncodableList shape_list;
      for (const auto &dim : shape) {
        shape_list.push_back(static_cast<int64_t>(dim));
      }

      // Return success with the new tensor ID
      flutter::EncodableMap response;
      response[flutter::EncodableValue("valueId")] = flutter::EncodableValue(new_tensor_id);
      response[flutter::EncodableValue("dataType")] = flutter::EncodableValue(target_type);
      response[flutter::EncodableValue("shape")] = flutter::EncodableValue(shape_list);

      SendSuccess(result, flutter::EncodableValue(response));
    } catch (const Ort::Exception &e) {
      SendError(result, "ORT_ERROR", e.what());
    } catch (const std::exception &e) {
      SendError(result, "PLUGIN_ERROR", e.what());
    } catch (...) {
      SendError(result, "INTERNAL_ERROR", "Unknown error occurred");
    }
  }

  void HandleGetOrtValueData(const flutter::EncodableValue &arguments, MethodResultPtr &result) {
    const auto *args = std::get_if<flutter::EncodableMap>(&arguments);
    if (!args) {
      SendError(result, "INVALID_ARG", "Arguments must be provided as a map");
      return;
    }

    try {
      // Extract value ID
      auto value_id_it = args->find(flutter::EncodableValue("valueId"));
      if (value_id_it == args->end() || !std::holds_alternative<std::string>(value_id_it->second)) {
        SendError(result, "INVALID_ARG", "Value ID must be a non-null string");
        return;
      }
      std::string value_id = std::get<std::string>(value_id_it->second);

      // Check if the tensor exists
      Ort::Value *tensor = tensorManager_->getTensor(value_id);
      if (!tensor) {
        SendError(result, "INVALID_VALUE", "Tensor not found or already being disposed");
        return;
      }

      // Get the tensor data
      flutter::EncodableValue tensor_data = tensorManager_->getTensorData(value_id);

      // Return success with the tensor data
      SendSuccess(result, tensor_data);
    } catch (const Ort::Exception &e) {
      SendError(result, "ORT_ERROR", e.what());
    } catch (const std::exception &e) {
      SendError(result, "PLUGIN_ERROR", e.what());
    } catch (...) {
      SendError(result, "INTERNAL_ERROR", "Unknown error occurred");
    }
  }

  void HandleReleaseOrtValue(const flutter::EncodableValue &arguments, MethodResultPtr &result) {
    const auto *args = std::get_if<flutter::EncodableMap>(&arguments);
    if (!args) {
      SendError(result, "INVALID_ARG", "Arguments must be provided as a map");
      return;
    }

    try {
      // Extract value ID
      auto value_id_it = args->find(flutter::EncodableValue("valueId"));
      if (value_id_it == args->end() || !std::holds_alternative<std::string>(value_id_it->second)) {
        SendError(result, "INVALID_ARG", "Value ID must be a non-null string");
        return;
      }
      std::string value_id = std::get<std::string>(value_id_it->second);

      // Release the tensor
      bool success = tensorManager_->releaseTensor(value_id);

      // Return success status
      if (success) {
        SendSuccessNull(result);
      } else {
        SendError(result, "INVALID_VALUE", "Tensor not found");
      }
    } catch (const Ort::Exception &e) {
      SendError(result, "ORT_ERROR", e.what());
    } catch (const std::exception &e) {
      SendError(result, "PLUGIN_ERROR", e.what());
    } catch (...) {
      SendError(result, "INTERNAL_ERROR", "Unknown error occurred");
    }
  }

  void HandleCreateSession(const flutter::EncodableValue &arguments, MethodResultPtr &result) {
    const auto *args = std::get_if<flutter::EncodableMap>(&arguments);
    if (!args) {
      SendError(result, "INVALID_ARG", "Arguments must be provided as a map");
      return;
    }

    try {
      // Extract model path
      auto model_path_it = args->find(flutter::EncodableValue("modelPath"));
      if (model_path_it == args->end() || !std::holds_alternative<std::string>(model_path_it->second)) {
        SendError(result, "INVALID_ARG", "Model path must be a non-null string");
        return;
      }
      std::string model_path = std::get<std::string>(model_path_it->second);

      // Create session options
      Ort::SessionOptions session_options;

      // Configure session options if provided
      auto session_options_it = args->find(flutter::EncodableValue("sessionOptions"));
      if (session_options_it != args->end() &&
          std::holds_alternative<flutter::EncodableMap>(session_options_it->second)) {

        const auto &options_map = std::get<flutter::EncodableMap>(session_options_it->second);

        // Set threading options
        int intra_threads = 0;
        if (TryGetIntOption(options_map, "intraOpNumThreads", intra_threads)) {
          session_options.SetIntraOpNumThreads(intra_threads);
        }

        int inter_threads = 0;
        if (TryGetIntOption(options_map, "interOpNumThreads", inter_threads)) {
          session_options.SetInterOpNumThreads(inter_threads);
        }

        // Configure CPU memory arena allocator if explicitly provided (default ORT behavior is enabled)
        auto use_arena_it = options_map.find(flutter::EncodableValue("useArena"));
        if (use_arena_it != options_map.end() && std::holds_alternative<bool>(use_arena_it->second)) {
          if (std::get<bool>(use_arena_it->second)) {
            session_options.EnableCpuMemArena();
          } else {
            session_options.DisableCpuMemArena();
          }
        }

        // Configure memory pattern optimization if explicitly provided (default ORT behavior is enabled)
        auto enable_mem_pattern_it = options_map.find(flutter::EncodableValue("enableMemPattern"));
        if (enable_mem_pattern_it != options_map.end() &&
            std::holds_alternative<bool>(enable_mem_pattern_it->second)) {
          if (std::get<bool>(enable_mem_pattern_it->second)) {
            session_options.EnableMemPattern();
          } else {
            session_options.DisableMemPattern();
          }
        }

        // Apply session config entries prior to appending execution providers
        auto config_entries_it = options_map.find(flutter::EncodableValue("sessionConfigEntries"));
        if (config_entries_it != options_map.end() &&
            std::holds_alternative<flutter::EncodableMap>(config_entries_it->second)) {
          const auto &entries_map = std::get<flutter::EncodableMap>(config_entries_it->second);
          for (const auto &entry : entries_map) {
            if (std::holds_alternative<std::string>(entry.first) &&
                std::holds_alternative<std::string>(entry.second)) {
              const std::string &key_str = std::get<std::string>(entry.first);
              const std::string &val_str = std::get<std::string>(entry.second);
              if (!key_str.empty()) {
                session_options.AddConfigEntry(key_str.c_str(), val_str.c_str());
              }
            }
          }
        }

        // Get the device ID, if not provided, set to 0
        int device_id = 0;
        TryGetIntOption(options_map, "deviceId", device_id);

        // Convert device_id to string for use with provider options
        std::string device_id_str = std::to_string(device_id);

        // Handle providers
        auto providers_it = options_map.find(flutter::EncodableValue("providers"));
        std::vector<std::string> providers;

        if (providers_it != options_map.end() &&
            std::holds_alternative<flutter::EncodableList>(providers_it->second)) {

          const auto &providers_list = std::get<flutter::EncodableList>(providers_it->second);

          for (const auto &provider_value : providers_list) {
            if (std::holds_alternative<std::string>(provider_value)) {
              providers.push_back(std::get<std::string>(provider_value));
            }
          }
        }

        // Default to CPU provider if no providers are specified
        if (providers.empty()) {
          providers.push_back("CPU");
        }

        // Set providers in session options
        try {
          for (const auto &provider : providers) {
            if (provider == "CPU") {
              continue;
            } else if (provider == "CUDA") {
              OrtCUDAProviderOptionsV2 *cuda_options = nullptr;
              OrtStatus *status = Ort::GetApi().CreateCUDAProviderOptions(&cuda_options);
              if (status != nullptr) {
                std::string error_message = "Failed to create CUDA provider options: ";
                error_message += Ort::GetApi().GetErrorMessage(status);
                Ort::GetApi().ReleaseStatus(status);
                SendError(result, "PROVIDER_ERROR", error_message);
                return;
              }

              struct CudaOptionsDeleter {
                void operator()(OrtCUDAProviderOptionsV2 *p) { Ort::GetApi().ReleaseCUDAProviderOptions(p); }
              };
              std::unique_ptr<OrtCUDAProviderOptionsV2, CudaOptionsDeleter> cuda_options_ptr(cuda_options);

              std::vector<const char *> keys{"device_id"};
              std::vector<const char *> values{device_id_str.c_str()};
              status = Ort::GetApi().UpdateCUDAProviderOptions(cuda_options_ptr.get(), keys.data(), values.data(),
                                                               keys.size());

              if (status != nullptr) {
                std::string error_message = "Failed to update CUDA provider options: ";
                error_message += Ort::GetApi().GetErrorMessage(status);
                Ort::GetApi().ReleaseStatus(status);
                SendError(result, "PROVIDER_ERROR", error_message);
                return;
              }

              session_options.AppendExecutionProvider_CUDA_V2(*cuda_options_ptr);
            } else if (provider == "TENSOR_RT") {
              SendError(result, "PROVIDER_ERROR", "TensorRT provider not implemented yet");
              return;
            } else if (provider == "WEBGPU" || provider == "WEB_GPU") {
              SendError(result, "PROVIDER_ERROR", "WebGPU Plugin EP is not enabled on Windows in this build");
              return;
            } else {
              std::string error_message = "Provider is not supported: " + provider;
              SendError(result, "INVALID_PROVIDER", error_message);
              return;
            }
          }
        } catch (const Ort::Exception &e) {
          SendError(result, "PROVIDER_ERROR", e.what());
          return;
        }
      }

      std::string session_id = sessionManager_->createSession(model_path.c_str(), session_options);

      if (session_id.empty()) {
        SendError(result, "SESSION_CREATION_ERROR", "Failed to create ONNX Runtime session");
        return;
      }

      // Get input and output names
      std::vector<std::string> input_names = sessionManager_->getInputNames(session_id);
      std::vector<std::string> output_names = sessionManager_->getOutputNames(session_id);

      // Prepare response
      flutter::EncodableMap response;
      response[flutter::EncodableValue("sessionId")] = flutter::EncodableValue(session_id);

      flutter::EncodableList input_names_list;
      for (const auto &name : input_names) {
        input_names_list.push_back(flutter::EncodableValue(name));
      }
      response[flutter::EncodableValue("inputNames")] = flutter::EncodableValue(input_names_list);

      flutter::EncodableList output_names_list;
      for (const auto &name : output_names) {
        output_names_list.push_back(flutter::EncodableValue(name));
      }
      response[flutter::EncodableValue("outputNames")] = flutter::EncodableValue(output_names_list);

      response[flutter::EncodableValue("status")] = flutter::EncodableValue("success");

      SendSuccess(result, flutter::EncodableValue(response));
    } catch (const Ort::Exception &e) {
      SendError(result, "ORT_ERROR", e.what());
    } catch (const std::exception &e) {
      SendError(result, "PLUGIN_ERROR", e.what());
    } catch (...) {
      SendError(result, "INTERNAL_ERROR", "Unknown error occurred");
    }
  }

  void HandleGetAvailableProviders(MethodResultPtr &result) {
    try {
      std::vector<std::string> providers = Ort::GetAvailableProviders();

      static const std::unordered_map<std::string, std::string> provider_map = {
          {"CPUExecutionProvider", "CPU"},
          {"CUDAExecutionProvider", "CUDA"},
          {"TensorrtExecutionProvider", "TENSOR_RT"},
          {"AzureExecutionProvider", "AZURE"},
          {"MIGraphXExecutionProvider", "MIGRAPHX"},
          {"ROCMExecutionProvider", "ROCM"},
          {"CoreMLExecutionProvider", "CORE_ML"},
          {"DnnlExecutionProvider", "DNNL"},
          {"OpenVINOExecutionProvider", "OPEN_VINO"},
          {"NnapiExecutionProvider", "NNAPI"},
          {"QnnExecutionProvider", "QNN"},
          {"DmlExecutionProvider", "DIRECT_ML"},
          {"ACLExecutionProvider", "ACL"},
          {"ArmNNExecutionProvider", "ARM_NN"},
          {"XnnpackExecutionProvider", "XNNPACK"},
          {"WebGpuExecutionProvider", "WEBGPU"},
          {"WebGPU", "WEBGPU"},
          {"WebNNExecutionProvider", "WEB_NN"}};

      flutter::EncodableList providers_list;
      for (const auto &provider : providers) {
        std::string mapped_name = provider;
        auto it = provider_map.find(provider);
        if (it != provider_map.end()) {
          mapped_name = it->second;
        }
        providers_list.push_back(flutter::EncodableValue(mapped_name));
      }

      SendSuccess(result, flutter::EncodableValue(providers_list));
    } catch (const Ort::Exception &e) {
      SendError(result, "ORT_ERROR", e.what());
    } catch (const std::exception &e) {
      SendError(result, "PLUGIN_ERROR", e.what());
    } catch (...) {
      SendError(result, "INTERNAL_ERROR", "Unknown error occurred");
    }
  }

  void HandleRunInference(const flutter::EncodableValue &arguments, MethodResultPtr &result) {
    const auto *args = std::get_if<flutter::EncodableMap>(&arguments);
    if (!args) {
      SendError(result, "INVALID_ARG", "Arguments must be provided as a map");
      return;
    }

    try {
      // Extract session ID
      auto session_id_it = args->find(flutter::EncodableValue("sessionId"));
      if (session_id_it == args->end() || !std::holds_alternative<std::string>(session_id_it->second)) {
        SendError(result, "INVALID_ARG", "Session ID must be a non-null string");
        return;
      }
      std::string session_id = std::get<std::string>(session_id_it->second);

      // Check if session exists
      if (!sessionManager_->hasSession(session_id)) {
        SendError(result, "INVALID_SESSION", "Session not found");
        return;
      }

      // Extract inputs map
      auto inputs_it = args->find(flutter::EncodableValue("inputs"));
      if (inputs_it == args->end() || !std::holds_alternative<flutter::EncodableMap>(inputs_it->second)) {
        SendError(result, "INVALID_ARG", "Inputs must be a non-null map");
        return;
      }
      const auto &inputs_map = std::get<flutter::EncodableMap>(inputs_it->second);

      // Extract run options if provided
      auto run_options_it = args->find(flutter::EncodableValue("runOptions"));
      Ort::RunOptions run_options;

      if (run_options_it != args->end() && std::holds_alternative<flutter::EncodableMap>(run_options_it->second)) {
        const auto &options_map = std::get<flutter::EncodableMap>(run_options_it->second);

        int log_severity = 0;
        if (TryGetIntOption(options_map, "logSeverityLevel", log_severity)) {
          run_options.SetRunLogSeverityLevel(log_severity);
        }

        int log_verbosity = 0;
        if (TryGetIntOption(options_map, "logVerbosityLevel", log_verbosity)) {
          run_options.SetRunLogVerbosityLevel(log_verbosity);
        }

        auto terminate_it = options_map.find(flutter::EncodableValue("terminate"));
        if (terminate_it != options_map.end() && std::holds_alternative<bool>(terminate_it->second)) {
          if (std::get<bool>(terminate_it->second)) {
            run_options.SetTerminate();
          }
        }
      }

      std::vector<std::string> output_names = sessionManager_->getOutputNames(session_id);

      // Prepare input tensors and input names
      // Use ClonedTensor to keep backing buffers alive during inference
      std::vector<ClonedTensor> cloned_inputs;
      std::vector<std::string> input_names;

      for (const auto &input_pair : inputs_map) {
        if (!std::holds_alternative<std::string>(input_pair.first) ||
            !std::holds_alternative<flutter::EncodableMap>(input_pair.second)) {
          continue;
        }

        std::string input_name = std::get<std::string>(input_pair.first);
        const auto &input_value_map = std::get<flutter::EncodableMap>(input_pair.second);
        auto tensor_id_it = input_value_map.find(flutter::EncodableValue("valueId"));

        if (tensor_id_it == input_value_map.end() || !std::holds_alternative<std::string>(tensor_id_it->second)) {
          continue;
        }

        std::string tensor_id = std::get<std::string>(tensor_id_it->second);

        Ort::Value *tensor_ptr = tensorManager_->getTensor(tensor_id);
        if (tensor_ptr != nullptr) {
          try {
            ClonedTensor cloned = tensorManager_->cloneTensor(tensor_id);
            if (cloned.value) {
              cloned_inputs.push_back(std::move(cloned));
              input_names.push_back(std::move(input_name));
            }
          } catch (const std::exception &e) {
            std::cerr << "Failed to clone tensor " << tensor_id << ": " << e.what() << std::endl;
          }
        }
      }

      // Build a vector of Ort::Value references for Session::Run
      std::vector<Ort::Value> input_tensors;
      input_tensors.reserve(cloned_inputs.size());
      for (auto &ci : cloned_inputs) {
        input_tensors.push_back(std::move(ci.value));
      }

      // Run inference using SessionManager with input names
      // Note: cloned_inputs (with backing buffers) stays alive through this scope
      std::vector<Ort::Value> output_tensors;
      if (!input_tensors.empty()) {
        output_tensors = sessionManager_->runInference(session_id, input_tensors, input_names, &run_options);
      }

      // Process outputs
      flutter::EncodableMap outputs_map;

      for (size_t i = 0; i < output_tensors.size(); i++) {
        std::string value_id = tensorManager_->generateTensorId();
        tensorManager_->storeTensor(value_id, std::move(output_tensors[i]));

        std::string tensor_type = tensorManager_->getTensorType(value_id);
        std::vector<int64_t> shape = tensorManager_->getTensorShape(value_id);

        flutter::EncodableList shape_list;
        for (const auto &dim : shape) {
          shape_list.push_back(static_cast<int64_t>(dim));
        }

        flutter::EncodableList output_info;
        output_info.push_back(flutter::EncodableValue(value_id));
        output_info.push_back(flutter::EncodableValue(tensor_type));
        output_info.push_back(flutter::EncodableValue(shape_list));

        if (i < output_names.size()) {
          outputs_map[flutter::EncodableValue(output_names[i])] = flutter::EncodableValue(output_info);
        }
      }

      SendSuccess(result, flutter::EncodableValue(outputs_map));
    } catch (const Ort::Exception &e) {
      SendError(result, "INFERENCE_ERROR", e.what());
    } catch (const std::exception &e) {
      SendError(result, "PLUGIN_ERROR", e.what());
    } catch (...) {
      SendError(result, "INTERNAL_ERROR", "Unknown error occurred");
    }
  }

  void HandleCloseSession(const flutter::EncodableValue &arguments, MethodResultPtr &result) {
    const auto *args = std::get_if<flutter::EncodableMap>(&arguments);
    if (!args) {
      SendError(result, "INVALID_ARG", "Arguments must be provided as a map");
      return;
    }

    try {
      auto session_id_it = args->find(flutter::EncodableValue("sessionId"));
      if (session_id_it == args->end() || !std::holds_alternative<std::string>(session_id_it->second)) {
        SendError(result, "INVALID_ARG", "Session ID must be a non-null string");
        return;
      }
      std::string session_id = std::get<std::string>(session_id_it->second);

      sessionManager_->closeSession(session_id);

      SendSuccessNull(result);
    } catch (const Ort::Exception &e) {
      SendError(result, "ORT_ERROR", e.what());
    } catch (const std::exception &e) {
      SendError(result, "PLUGIN_ERROR", e.what());
    } catch (...) {
      SendError(result, "INTERNAL_ERROR", "Unknown error occurred");
    }
  }

  void HandleGetMetadata(const flutter::EncodableValue &arguments, MethodResultPtr &result) {
    const auto *args = std::get_if<flutter::EncodableMap>(&arguments);
    if (!args) {
      SendError(result, "INVALID_ARG", "Arguments must be provided as a map");
      return;
    }

    try {
      auto session_id_it = args->find(flutter::EncodableValue("sessionId"));
      if (session_id_it == args->end() || !std::holds_alternative<std::string>(session_id_it->second)) {
        SendError(result, "INVALID_SESSION", "Invalid session ID");
        return;
      }
      std::string session_id = std::get<std::string>(session_id_it->second);

      if (!sessionManager_->hasSession(session_id)) {
        SendError(result, "INVALID_SESSION", "Session not found");
        return;
      }

      ModelMetadata metadata = sessionManager_->getModelMetadata(session_id);

      flutter::EncodableMap response;
      response[flutter::EncodableValue("producerName")] = flutter::EncodableValue(metadata.producer_name);
      response[flutter::EncodableValue("graphName")] = flutter::EncodableValue(metadata.graph_name);
      response[flutter::EncodableValue("domain")] = flutter::EncodableValue(metadata.domain);
      response[flutter::EncodableValue("description")] = flutter::EncodableValue(metadata.description);
      response[flutter::EncodableValue("version")] = flutter::EncodableValue(static_cast<int64_t>(metadata.version));

      flutter::EncodableMap custom_metadata_map;
      for (const auto &pair : metadata.custom_metadata) {
        custom_metadata_map[flutter::EncodableValue(pair.first)] = flutter::EncodableValue(pair.second);
      }
      response[flutter::EncodableValue("customMetadataMap")] = flutter::EncodableValue(custom_metadata_map);

      SendSuccess(result, flutter::EncodableValue(response));
    } catch (const Ort::Exception &e) {
      SendError(result, "ORT_ERROR", e.what());
    } catch (const std::exception &e) {
      SendError(result, "PLUGIN_ERROR", e.what());
    } catch (...) {
      SendError(result, "INTERNAL_ERROR", "Unknown error occurred");
    }
  }

  void HandleGetInputInfo(const flutter::EncodableValue &arguments, MethodResultPtr &result) {
    const auto *args = std::get_if<flutter::EncodableMap>(&arguments);
    if (!args) {
      SendError(result, "INVALID_ARG", "Arguments must be provided as a map");
      return;
    }

    try {
      auto session_id_it = args->find(flutter::EncodableValue("sessionId"));
      if (session_id_it == args->end() || !std::holds_alternative<std::string>(session_id_it->second)) {
        SendError(result, "INVALID_SESSION", "Invalid session ID");
        return;
      }
      std::string session_id = std::get<std::string>(session_id_it->second);

      if (!sessionManager_->hasSession(session_id)) {
        SendError(result, "INVALID_SESSION", "Session not found");
        return;
      }

      std::vector<TensorInfo> input_info = sessionManager_->getInputInfo(session_id);

      flutter::EncodableList response;
      for (const auto &info : input_info) {
        flutter::EncodableMap info_map;
        info_map[flutter::EncodableValue("name")] = flutter::EncodableValue(info.name);
        info_map[flutter::EncodableValue("type")] = flutter::EncodableValue(info.type);

        flutter::EncodableList shape_list;
        for (const auto &dim : info.shape) {
          shape_list.push_back(flutter::EncodableValue(static_cast<int64_t>(dim)));
        }
        info_map[flutter::EncodableValue("shape")] = flutter::EncodableValue(shape_list);

        response.push_back(flutter::EncodableValue(info_map));
      }

      SendSuccess(result, flutter::EncodableValue(response));
    } catch (const Ort::Exception &e) {
      SendError(result, "ORT_ERROR", e.what());
    } catch (const std::exception &e) {
      SendError(result, "PLUGIN_ERROR", e.what());
    } catch (...) {
      SendError(result, "INTERNAL_ERROR", "Unknown error occurred");
    }
  }

  void HandleGetOutputInfo(const flutter::EncodableValue &arguments, MethodResultPtr &result) {
    const auto *args = std::get_if<flutter::EncodableMap>(&arguments);
    if (!args) {
      SendError(result, "INVALID_ARG", "Arguments must be provided as a map");
      return;
    }

    try {
      auto session_id_it = args->find(flutter::EncodableValue("sessionId"));
      if (session_id_it == args->end() || !std::holds_alternative<std::string>(session_id_it->second)) {
        SendError(result, "INVALID_SESSION", "Invalid session ID");
        return;
      }
      std::string session_id = std::get<std::string>(session_id_it->second);

      if (!sessionManager_->hasSession(session_id)) {
        SendError(result, "INVALID_SESSION", "Session not found");
        return;
      }

      std::vector<TensorInfo> output_info = sessionManager_->getOutputInfo(session_id);

      flutter::EncodableList response;
      for (const auto &info : output_info) {
        flutter::EncodableMap info_map;
        info_map[flutter::EncodableValue("name")] = flutter::EncodableValue(info.name);
        info_map[flutter::EncodableValue("type")] = flutter::EncodableValue(info.type);

        flutter::EncodableList shape_list;
        for (const auto &dim : info.shape) {
          shape_list.push_back(flutter::EncodableValue(static_cast<int64_t>(dim)));
        }
        info_map[flutter::EncodableValue("shape")] = flutter::EncodableValue(shape_list);

        response.push_back(flutter::EncodableValue(info_map));
      }

      SendSuccess(result, flutter::EncodableValue(response));
    } catch (const Ort::Exception &e) {
      SendError(result, "ORT_ERROR", e.what());
    } catch (const std::exception &e) {
      SendError(result, "PLUGIN_ERROR", e.what());
    } catch (...) {
      SendError(result, "INTERNAL_ERROR", "Unknown error occurred");
    }
  }

  // Declaration order ensures reverse teardown: workerThread_ -> tensorManager_ -> sessionManager_.
  std::unique_ptr<SessionManager> sessionManager_;
  std::unique_ptr<TensorManager> tensorManager_;
  std::mutex queueMutex_;
  std::condition_variable queueCv_;
  std::deque<WorkerTask> taskQueue_;
  bool stopping_;
  std::thread workerThread_;
};

// static
void FlutterOnnxruntimePlugin::RegisterWithRegistrar(flutter::PluginRegistrarWindows *registrar) {
  auto channel = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      registrar->messenger(), "flutter_onnxruntime", &flutter::StandardMethodCodec::GetInstance());

  auto plugin = std::make_unique<FlutterOnnxruntimePlugin>();

  channel->SetMethodCallHandler([plugin_pointer = plugin.get()](const auto &call, auto result) {
    plugin_pointer->HandleMethodCall(call, std::move(result));
  });

  registrar->AddPlugin(std::move(plugin));
}

FlutterOnnxruntimePlugin::FlutterOnnxruntimePlugin() : impl_(std::make_unique<FlutterOnnxruntimePluginImpl>()) {}

FlutterOnnxruntimePlugin::~FlutterOnnxruntimePlugin() = default;

void FlutterOnnxruntimePlugin::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue> &method_call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const auto &method_name = method_call.method_name();

  if (method_name == "getPlatformVersion") {
    std::ostringstream version_stream;
    if (IsWindows10OrGreater()) {
      version_stream << "Windows 10+";
    } else if (IsWindows8OrGreater()) {
      version_stream << "Windows 8";
    } else if (IsWindows7OrGreater()) {
      version_stream << "Windows 7";
    }
    result->Success(flutter::EncodableValue(version_stream.str()));
    return;
  }

  if (!impl_) {
    result->Error("PLUGIN_DISPOSED", "Plugin has been disposed", nullptr);
    return;
  }

  WorkerTask task;
  task.method_name = method_name;
  task.arguments = method_call.arguments() ? *method_call.arguments() : flutter::EncodableValue();
  task.result = std::move(result);
  impl_->Enqueue(std::move(task));
}

} // namespace flutter_onnxruntime

// C-style function for plugin registration
// This must be implemented for the plugin to be loadable
extern "C" {
FLUTTER_PLUGIN_EXPORT void FlutterOnnxruntimePluginRegisterWithRegistrar(FlutterDesktopPluginRegistrarRef registrar) {
  // Convert the C-style registrar to the C++ one
  flutter::PluginRegistrarWindows *plugin_registrar =
      flutter::PluginRegistrarManager::GetInstance()->GetRegistrar<flutter::PluginRegistrarWindows>(registrar);

  // Call our plugin's static registration method
  flutter_onnxruntime::FlutterOnnxruntimePlugin::RegisterWithRegistrar(plugin_registrar);
}
}
