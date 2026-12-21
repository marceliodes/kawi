// Copyright (c) MASIC AI
// All rights reserved.
//
// This source code is licensed under the license found in the
// LICENSE file in the root directory of this source tree.

#ifndef SESSION_MANAGER_H
#define SESSION_MANAGER_H

#include <map>
#include <memory>
#include <mutex>
#include <onnxruntime_cxx_api.h>
#include <string>
#include <unordered_map>
#include <vector>

// Forward declaration
class TensorManager;

// Session information structure
struct SessionInfo {
  std::unique_ptr<Ort::Session> session;
  std::vector<std::string> input_names;
  std::vector<std::string> output_names;
};

// Model metadata structure
struct ModelMetadata {
  std::string producer_name;
  std::string graph_name;
  std::string domain;
  std::string description;
  int64_t version;
  std::map<std::string, std::string> custom_metadata;
};

// Input/Output tensor info structure
struct TensorInfo {
  std::string name;
  std::string type;
  std::vector<int64_t> shape;
};

// Session Manager Class
class SessionManager {
public:
  SessionManager();
  ~SessionManager();

  // Create a new session from a model file path
  std::string createSession(const char *model_path, const Ort::SessionOptions &session_options);

  // Close and remove a session
  bool closeSession(const std::string &session_id);

  // Get session info
  bool hasSession(const std::string &session_id);

  // Get input names for a session
  std::vector<std::string> getInputNames(const std::string &session_id);

  // Get output names for a session
  std::vector<std::string> getOutputNames(const std::string &session_id);

  // Get model metadata for a session
  ModelMetadata getModelMetadata(const std::string &session_id);

  // Get input tensor info for a session
  std::vector<TensorInfo> getInputInfo(const std::string &session_id);

  // Get output tensor info for a session
  std::vector<TensorInfo> getOutputInfo(const std::string &session_id);

  // Run inference with a session using provided input names
  std::vector<Ort::Value> runInference(const std::string &session_id, const std::vector<Ort::Value> &input_tensors,
                                       const std::vector<std::string> &input_names,
                                       Ort::RunOptions *run_options = nullptr);

  // Discover execution provider names exposed by opt-in dynamically registered plugin EPs
  std::vector<std::string> getRegisteredPluginProviders();

  // Register (if needed) and append the opt-in WebGPU plugin EP device to session_options
  void appendWebGpuExecutionProvider(Ort::SessionOptions &session_options, int device_id,
                                     const std::unordered_map<std::string, std::string> &ep_options);

  // Helper method to get element type string
  static const char *getElementTypeString(ONNXTensorElementDataType element_type);

private:
  // Generate a unique session ID
  std::string generateSessionId();

  // Resolve opt-in WebGPU plugin library path (empty if disabled/absent)
  std::string resolveWebGpuPluginPathLocked(std::string *missing_error_out) const;

  // Lazily register WebGPU plugin library with env_ (caller must hold mutex_)
  bool tryEnsureWebGpuPluginRegisteredLocked();

  // Map of session IDs to session info
  std::map<std::string, SessionInfo> sessions_;

  // Counter for generating unique session IDs
  int next_session_id_;

  // Mutex for thread safety
  std::mutex mutex_;

  // ONNX Runtime environment
  Ort::Env env_;

  // Opt-in WebGPU plugin registration state (guarded by mutex_)
  bool webgpu_plugin_attempted_ = false;
  bool webgpu_plugin_registered_ = false;
  bool webgpu_device_logged_ = false;
  std::string webgpu_attempted_path_;
  std::string webgpu_registration_error_;
};

#endif // SESSION_MANAGER_H