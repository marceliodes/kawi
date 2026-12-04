# The Flutter tooling requires that developers have a version of Visual Studio
# installed that includes CMake 3.14 or later. You should not increase this
# version, as doing so will cause the plugin to fail to compile for some
# customers of the plugin.
cmake_minimum_required(VERSION 3.14)

# Project-level configuration.
set(PROJECT_NAME "piper_tts")
project(${PROJECT_NAME} LANGUAGES CXX)

# Invoke the build for native code shared with the other target platforms.
# EXCLUDE_FROM_ALL prevents subproject install() rules from running during INSTALL.vcxproj.
add_subdirectory(
  "${CMAKE_CURRENT_SOURCE_DIR}/../src/piper"
  "${CMAKE_CURRENT_BINARY_DIR}/shared"
  EXCLUDE_FROM_ALL
)

# Ensure ALL_BUILD still builds piper and espeak_ng_external despite EXCLUDE_FROM_ALL.
add_custom_target(piper_tts_build ALL DEPENDS piper)

# Copy espeak-ng DLL(s) and espeak-ng-data into the runner output directory without
# using plugin-level install() rules that reference $<TARGET_FILE_DIR:kawi>.
add_custom_command(
  TARGET piper
  POST_BUILD
  COMMAND ${CMAKE_COMMAND}
    "-DSRC_DIR=${PIPER_ESPEAK_NG_DIR}"
    "-DBUILD_SRC_DIR=${CMAKE_CURRENT_BINARY_DIR}/shared/e"
    "-DDST_DIR=${CMAKE_BINARY_DIR}/runner/$<CONFIG>"
    -P "${CMAKE_CURRENT_SOURCE_DIR}/stage_espeak.cmake"
  COMMENT "Staging espeak-ng runtime DLLs and data into runner output directory"
)

# List of absolute paths to libraries that should be bundled by root windows/CMakeLists.txt.
set(piper_tts_bundled_libraries
  $<TARGET_FILE:piper>
  "${PIPER_ONNXRUNTIME_DIR}/lib/onnxruntime.dll"
  PARENT_SCOPE
)
