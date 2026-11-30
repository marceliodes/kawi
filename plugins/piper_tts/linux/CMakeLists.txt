# The Flutter tooling requires that developers have CMake 3.10 or later
# installed. You should not increase this version, as doing so will cause
# the plugin to fail to compile for some customers of the plugin.
cmake_minimum_required(VERSION 3.10)

# Project-level configuration.
set(PROJECT_NAME "piper_tts")
project(${PROJECT_NAME} LANGUAGES CXX)

# Invoke the build for native code shared with the other target platforms.
add_subdirectory("${CMAKE_CURRENT_SOURCE_DIR}/../src/piper" "${CMAKE_CURRENT_BINARY_DIR}/shared")

# List of absolute paths to libraries that should be bundled with the plugin.
# When sharing ONNX Runtime with plugins/flutter_onnxruntime (1.18.1),
# flutter_onnxruntime already bundles libonnxruntime.so.1.18.1 into bundle/lib/.
set(_piper_bundled
  $<TARGET_FILE:piper>
)
if(NOT PIPER_USES_SHARED_FLUTTER_ORT AND PIPER_ONNXRUNTIME_BUNDLED_LIB)
  list(APPEND _piper_bundled "${PIPER_ONNXRUNTIME_BUNDLED_LIB}")
endif()

set(piper_tts_bundled_libraries
  ${_piper_bundled}
  PARENT_SCOPE
)

# Install espeak-ng shared libraries and data built at compile time by
# ExternalProject_Add(espeak_ng_external) into Flutter's bundle directory.
install(
  DIRECTORY "${PIPER_ESPEAK_NG_DIR}/lib/"
  DESTINATION "lib"
  COMPONENT Runtime
  FILES_MATCHING
  PATTERN "libespeak-ng.so*"
)

install(
  DIRECTORY "${PIPER_ESPEAK_NG_DIR}/share/espeak-ng-data"
  DESTINATION "share"
  COMPONENT Runtime
)

install(CODE "
  set(BUNDLE_SHARE_DIR \"\${CMAKE_INSTALL_PREFIX}/share\")
  if(EXISTS \"\${BUNDLE_SHARE_DIR}\")
    execute_process(COMMAND \${CMAKE_COMMAND} -E create_symlink \"\${BUNDLE_SHARE_DIR}\" \"${CMAKE_BINARY_DIR}/intermediates_do_not_run/share\")
    execute_process(COMMAND \${CMAKE_COMMAND} -E create_symlink \"\${BUNDLE_SHARE_DIR}\" \"${CMAKE_BINARY_DIR}/share\")
  endif()
" COMPONENT Runtime)
