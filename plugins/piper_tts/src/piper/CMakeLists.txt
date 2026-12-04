cmake_minimum_required(VERSION 3.13)

project(
  piper
  VERSION 1.0.0
  DESCRIPTION "Piper neural text to speech system"
  HOMEPAGE_URL "https://github.com/danemadsen/piper.cpp"
  LANGUAGES CXX
)

set(IS_STANDALONE_PIPER FALSE)
if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
  set(IS_STANDALONE_PIPER TRUE)
  set(CMAKE_INSTALL_PREFIX "${CMAKE_CURRENT_SOURCE_DIR}/install")
endif()

# Set C++ standard to C++17
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

option(BUILD_SHARED_LIBS "Build using shared libraries" ON)

if(BUILD_SHARED_LIBS)
  set(LIB_TYPE SHARED)
else()
  set(LIB_TYPE STATIC)
endif()

add_library(
  piper
  ${LIB_TYPE}
  src/piper.cpp
  src/phonemize.cpp
  src/phoneme_ids.cpp
)

if(MSVC)
  target_compile_options(piper PRIVATE /utf-8)
  target_compile_definitions(piper PRIVATE NOMINMAX)
else()
  target_compile_options(piper PRIVATE -Wall -Wextra)
endif()

if(UNIX AND NOT APPLE AND NOT ANDROID)
  set_target_properties(piper PROPERTIES
    BUILD_RPATH "$ORIGIN:$ORIGIN/lib"
    INSTALL_RPATH "$ORIGIN:$ORIGIN/lib"
  )
endif()

include(ExternalProject)

# ---- onnxruntime ---

set(PIPER_USES_SHARED_FLUTTER_ORT FALSE)
set(PIPER_ONNXRUNTIME_BUNDLED_LIB "")
set(PIPER_ONNXRUNTIME_LIB_DIR "")

if(DEFINED ONNXRUNTIME_DIR AND EXISTS "${ONNXRUNTIME_DIR}/include/onnxruntime_cxx_api.h")
  set(PIPER_ONNXRUNTIME_INCLUDE_DIRS "${ONNXRUNTIME_DIR}/include")
  set(PIPER_ONNXRUNTIME_LIB_DIR "${ONNXRUNTIME_DIR}/lib")
  if(WIN32)
    set(PIPER_ONNXRUNTIME_LIBRARIES "${ONNXRUNTIME_DIR}/lib/onnxruntime.lib")
    set(PIPER_ONNXRUNTIME_BUNDLED_LIB "${ONNXRUNTIME_DIR}/lib/onnxruntime.dll")
  else()
    set(PIPER_ONNXRUNTIME_LIBRARIES "${ONNXRUNTIME_DIR}/lib/libonnxruntime.so")
    set(PIPER_ONNXRUNTIME_BUNDLED_LIB "${ONNXRUNTIME_DIR}/lib/libonnxruntime.so")
  endif()
elseif(ANDROID)
  if(NOT DEFINED ONNXRUNTIME_ANDROID_DIR
     OR NOT EXISTS "${ONNXRUNTIME_ANDROID_DIR}/headers/onnxruntime_cxx_api.h"
     OR NOT EXISTS "${ONNXRUNTIME_ANDROID_DIR}/jni/${ANDROID_ABI}/libonnxruntime.so")
    message(FATAL_ERROR
      "Android ONNX Runtime not found for piper_tts. "
      "Expected headers/ and jni/${ANDROID_ABI}/libonnxruntime.so inside ONNXRUNTIME_ANDROID_DIR (${ONNXRUNTIME_ANDROID_DIR}).")
  endif()
  message(STATUS "piper_tts: using Android ONNX Runtime from ${ONNXRUNTIME_ANDROID_DIR} (${ANDROID_ABI})")
  set(ONNXRUNTIME_DIR "${ONNXRUNTIME_ANDROID_DIR}")
  set(PIPER_ONNXRUNTIME_INCLUDE_DIRS "${ONNXRUNTIME_ANDROID_DIR}/headers")
  set(PIPER_ONNXRUNTIME_LIB_DIR "${ONNXRUNTIME_ANDROID_DIR}/jni/${ANDROID_ABI}")
  set(PIPER_ONNXRUNTIME_LIBRARIES "${ONNXRUNTIME_ANDROID_DIR}/jni/${ANDROID_ABI}/libonnxruntime.so")
elseif(UNIX AND NOT APPLE)
  # Resolve real path because Flutter builds plugins via ephemeral/.plugin_symlinks/
  get_filename_component(_PIPER_REAL_DIR "${CMAKE_CURRENT_LIST_DIR}" REALPATH)
  set(_FLUTTER_ORT_VENDORED_DIR "${_PIPER_REAL_DIR}/../../../flutter_onnxruntime/linux/onnxruntime")

  if(EXISTS "${_FLUTTER_ORT_VENDORED_DIR}/include/onnxruntime_cxx_api.h"
     AND EXISTS "${_FLUTTER_ORT_VENDORED_DIR}/lib/libonnxruntime.so")
    message(STATUS "piper_tts: using vendored ONNX Runtime from ${_FLUTTER_ORT_VENDORED_DIR}")
    set(ONNXRUNTIME_DIR "${_FLUTTER_ORT_VENDORED_DIR}")
    set(PIPER_ONNXRUNTIME_INCLUDE_DIRS "${_FLUTTER_ORT_VENDORED_DIR}/include")
    set(PIPER_ONNXRUNTIME_LIB_DIR "${_FLUTTER_ORT_VENDORED_DIR}/lib")
    set(PIPER_ONNXRUNTIME_LIBRARIES "${_FLUTTER_ORT_VENDORED_DIR}/lib/libonnxruntime.so")
    set(PIPER_USES_SHARED_FLUTTER_ORT TRUE)
  else()
    # Fallback 1: check flutter_onnxruntime build-time extracted directory
    file(GLOB _FLUTTER_ORT_BUILD_CANDIDATES "${CMAKE_BINARY_DIR}/plugins/flutter_onnxruntime/onnxruntime/onnxruntime-linux-*")
    foreach(_CANDIDATE ${_FLUTTER_ORT_BUILD_CANDIDATES})
      if(EXISTS "${_CANDIDATE}/include/onnxruntime_cxx_api.h"
         AND EXISTS "${_CANDIDATE}/lib/libonnxruntime.so")
        message(STATUS "piper_tts: using flutter_onnxruntime build ONNX Runtime from ${_CANDIDATE}")
        set(ONNXRUNTIME_DIR "${_CANDIDATE}")
        set(PIPER_ONNXRUNTIME_INCLUDE_DIRS "${_CANDIDATE}/include")
        set(PIPER_ONNXRUNTIME_LIB_DIR "${_CANDIDATE}/lib")
        set(PIPER_ONNXRUNTIME_LIBRARIES "${_CANDIDATE}/lib/libonnxruntime.so")
        set(PIPER_USES_SHARED_FLUTTER_ORT TRUE)
        break()
      endif()
    endforeach()

    # Fallback 2: system-installed ONNX Runtime (e.g. Arch Linux onnxruntime package)
    if(NOT PIPER_USES_SHARED_FLUTTER_ORT)
      find_package(PkgConfig QUIET)
      if(PkgConfig_FOUND)
        pkg_check_modules(SYSTEM_ONNXRUNTIME QUIET onnxruntime)
      endif()

      find_path(SYSTEM_ORT_INCLUDE_DIR
        NAMES onnxruntime_cxx_api.h
        PATHS
          /usr/include
          /usr/include/onnxruntime
          /usr/local/include
          /usr/local/include/onnxruntime
          ${SYSTEM_ONNXRUNTIME_INCLUDE_DIRS}
      )
      find_library(SYSTEM_ORT_LIBRARY
        NAMES onnxruntime
        PATHS
          /usr/lib
          /usr/lib64
          /usr/local/lib
          ${SYSTEM_ONNXRUNTIME_LIBRARY_DIRS}
      )

      if(SYSTEM_ORT_INCLUDE_DIR AND SYSTEM_ORT_LIBRARY)
        message(STATUS "piper_tts: using system ONNX Runtime (${SYSTEM_ORT_LIBRARY})")
        set(PIPER_ONNXRUNTIME_INCLUDE_DIRS "${SYSTEM_ORT_INCLUDE_DIR}")
        set(PIPER_ONNXRUNTIME_LIBRARIES "${SYSTEM_ORT_LIBRARY}")
        get_filename_component(PIPER_ONNXRUNTIME_LIB_DIR "${SYSTEM_ORT_LIBRARY}" DIRECTORY)
      else()
        message(FATAL_ERROR
          "ONNX Runtime not found for piper_tts. "
          "Provide plugins/flutter_onnxruntime/linux/onnxruntime/, install system onnxruntime, "
          "or pass -DONNXRUNTIME_DIR=/path/to/onnxruntime.")
      endif()
    endif()
  endif()
else()
  if(NOT DEFINED ONNXRUNTIME_VERSION)
    set(ONNXRUNTIME_VERSION "1.18.1")
  endif()

  if(WIN32)
    set(ONNXRUNTIME_PREFIX "onnxruntime-win-x64-${ONNXRUNTIME_VERSION}")
    set(ONNXRUNTIME_EXT "zip")
  elseif(APPLE)
    if(CMAKE_SYSTEM_PROCESSOR STREQUAL x86_64)
      set(ONNXRUNTIME_PREFIX "onnxruntime-osx-x86_64-${ONNXRUNTIME_VERSION}")
    elseif(CMAKE_SYSTEM_PROCESSOR STREQUAL arm64)
      set(ONNXRUNTIME_PREFIX "onnxruntime-osx-arm64-${ONNXRUNTIME_VERSION}")
    else()
      message(FATAL_ERROR "Unsupported architecture for onnxruntime")
    endif()
    set(ONNXRUNTIME_EXT "tgz")
  endif()

  if(NOT DEFINED ONNXRUNTIME_URL)
    set(ONNXRUNTIME_URL "https://github.com/microsoft/onnxruntime/releases/download/v${ONNXRUNTIME_VERSION}/${ONNXRUNTIME_PREFIX}.${ONNXRUNTIME_EXT}")
  endif()

  set(ONNXRUNTIME_FILENAME "${ONNXRUNTIME_PREFIX}.${ONNXRUNTIME_EXT}")
  set(ONNXRUNTIME_DIR "${CMAKE_CURRENT_BINARY_DIR}/lib/${ONNXRUNTIME_PREFIX}")
  set(ONNXRUNTIME_ARCHIVE "${CMAKE_CURRENT_BINARY_DIR}/download/${ONNXRUNTIME_FILENAME}")

  if(NOT EXISTS "${ONNXRUNTIME_DIR}")
    if(NOT EXISTS "${ONNXRUNTIME_ARCHIVE}")
      file(MAKE_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/download")
      message(STATUS "Downloading ${ONNXRUNTIME_URL}")
      file(DOWNLOAD "${ONNXRUNTIME_URL}" "${ONNXRUNTIME_ARCHIVE}" STATUS DOWNLOAD_STATUS)
      list(GET DOWNLOAD_STATUS 0 DOWNLOAD_ERR)
      if(NOT DOWNLOAD_ERR EQUAL 0)
        file(REMOVE "${ONNXRUNTIME_ARCHIVE}")
        message(FATAL_ERROR "Failed to download ONNX Runtime: ${DOWNLOAD_STATUS}")
      endif()
    endif()

    file(MAKE_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/lib")
    file(ARCHIVE_EXTRACT INPUT "${ONNXRUNTIME_ARCHIVE}" DESTINATION "${CMAKE_CURRENT_BINARY_DIR}/lib")
  endif()

  set(PIPER_ONNXRUNTIME_INCLUDE_DIRS "${ONNXRUNTIME_DIR}/include")
  set(PIPER_ONNXRUNTIME_LIB_DIR "${ONNXRUNTIME_DIR}/lib")
  if(WIN32)
    set(PIPER_ONNXRUNTIME_LIBRARIES "${ONNXRUNTIME_DIR}/lib/onnxruntime.lib")
    set(PIPER_ONNXRUNTIME_BUNDLED_LIB "${ONNXRUNTIME_DIR}/lib/onnxruntime.dll")
  else()
    set(PIPER_ONNXRUNTIME_LIBRARIES "${ONNXRUNTIME_DIR}/lib/libonnxruntime.dylib")
    set(PIPER_ONNXRUNTIME_BUNDLED_LIB "${ONNXRUNTIME_DIR}/lib/libonnxruntime.dylib")
  endif()
endif()

# ---- Header-only deps (json.hpp, uni_algo.h) if not copied into src/ ---

set(PIPER_GENERATED_INCLUDE_DIR "${CMAKE_CURRENT_BINARY_DIR}/generated_include")
file(MAKE_DIRECTORY "${PIPER_GENERATED_INCLUDE_DIR}")

if(NOT EXISTS "${CMAKE_CURRENT_LIST_DIR}/src/json.hpp" AND NOT EXISTS "${PIPER_GENERATED_INCLUDE_DIR}/json.hpp")
  message(STATUS "Downloading nlohmann/json v3.11.2 single-header json.hpp")
  file(
    DOWNLOAD
    "https://github.com/nlohmann/json/releases/download/v3.11.2/json.hpp"
    "${PIPER_GENERATED_INCLUDE_DIR}/json.hpp"
    STATUS JSON_DL_STATUS
  )
  list(GET JSON_DL_STATUS 0 JSON_DL_ERR)
  if(NOT JSON_DL_ERR EQUAL 0)
    file(REMOVE "${PIPER_GENERATED_INCLUDE_DIR}/json.hpp")
    message(FATAL_ERROR "Failed to download json.hpp: ${JSON_DL_STATUS}")
  endif()
endif()

if(NOT EXISTS "${CMAKE_CURRENT_LIST_DIR}/src/uni_algo.h" AND NOT EXISTS "${PIPER_GENERATED_INCLUDE_DIR}/uni_algo.h")
  message(STATUS "Downloading rhasspy/piper-phonemize uni_algo.h")
  file(
    DOWNLOAD
    "https://raw.githubusercontent.com/rhasspy/piper-phonemize/master/src/uni_algo.h"
    "${PIPER_GENERATED_INCLUDE_DIR}/uni_algo.h"
    STATUS UNI_DL_STATUS
  )
  list(GET UNI_DL_STATUS 0 UNI_DL_ERR)
  if(NOT UNI_DL_ERR EQUAL 0)
    file(REMOVE "${PIPER_GENERATED_INCLUDE_DIR}/uni_algo.h")
    message(FATAL_ERROR "Failed to download uni_algo.h: ${UNI_DL_STATUS}")
  endif()
endif()

# ---- espeak-ng ---

if(NOT DEFINED ESPEAK_NG_DIR)
  set(ESPEAK_NG_DIR "${CMAKE_CURRENT_BINARY_DIR}/ei")

  if(ANDROID)
    set(PIPER_ESPEAK_LIB "${ESPEAK_NG_DIR}/lib/libespeak-ng.a")
    set(PIPER_UCD_LIB "${ESPEAK_NG_DIR}/lib/libucd.a")
    ExternalProject_Add(
      espeak_ng_external
      PREFIX "${CMAKE_CURRENT_BINARY_DIR}/e"
      URL "https://github.com/rhasspy/espeak-ng/archive/0f65aa301e0d6bae5e172cc74197d32a6182200f.zip"
      CMAKE_ARGS
        -DCMAKE_POLICY_VERSION_MINIMUM=3.5
        -DCMAKE_TOOLCHAIN_FILE:FILEPATH=${CMAKE_TOOLCHAIN_FILE}
        -DANDROID_ABI=${ANDROID_ABI}
        -DANDROID_PLATFORM=${ANDROID_PLATFORM}
        -DANDROID_STL=${ANDROID_STL}
        -DCMAKE_MAKE_PROGRAM:FILEPATH=${CMAKE_MAKE_PROGRAM}
        -DCMAKE_INSTALL_PREFIX:PATH=${ESPEAK_NG_DIR}
        -DBUILD_SHARED_LIBS:BOOL=OFF
        -DCOMPILE_INTONATIONS:BOOL=OFF
        -DUSE_ASYNC:BOOL=OFF
        -DUSE_MBROLA:BOOL=OFF
        -DUSE_LIBSONIC:BOOL=OFF
        -DUSE_LIBPCAUDIO:BOOL=OFF
        -DUSE_KLATT:BOOL=OFF
        -DUSE_SPEECHPLAYER:BOOL=OFF
        -DEXTRA_cmn:BOOL=ON
        -DEXTRA_ru:BOOL=ON
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON
      BUILD_COMMAND ${CMAKE_COMMAND} --build <BINARY_DIR> --target espeak-ng
      INSTALL_COMMAND
        ${CMAKE_COMMAND} -E make_directory ${ESPEAK_NG_DIR}/include
        && ${CMAKE_COMMAND} -E make_directory ${ESPEAK_NG_DIR}/lib
        && ${CMAKE_COMMAND} -E copy_directory <SOURCE_DIR>/src/include/espeak ${ESPEAK_NG_DIR}/include/espeak
        && ${CMAKE_COMMAND} -E copy_directory <SOURCE_DIR>/src/include/espeak-ng ${ESPEAK_NG_DIR}/include/espeak-ng
        && ${CMAKE_COMMAND} -E copy_if_different <BINARY_DIR>/src/libespeak-ng/libespeak-ng.a ${PIPER_ESPEAK_LIB}
        && ${CMAKE_COMMAND} -E copy_if_different <BINARY_DIR>/src/ucd-tools/libucd.a ${PIPER_UCD_LIB}
      BUILD_BYPRODUCTS
        ${PIPER_ESPEAK_LIB}
        ${PIPER_UCD_LIB}
    )
    set(PIPER_ESPEAK_LIBRARIES ${PIPER_ESPEAK_LIB} ${PIPER_UCD_LIB})
  else()
    if(MSVC)
      set(_ESPEAK_MSVC_COMPAT_H "${CMAKE_CURRENT_BINARY_DIR}/espeak_msvc_compat.h")
      file(WRITE "${_ESPEAK_MSVC_COMPAT_H}"
        "#ifndef __has_include_next\n#define __has_include_next(header) 0\n#endif\n")
      set(_ESPEAK_C_FLAGS "/FI${_ESPEAK_MSVC_COMPAT_H}")
      set(_ESPEAK_CXX_FLAGS "/FI${_ESPEAK_MSVC_COMPAT_H}")
    else()
      set(_ESPEAK_C_FLAGS "-D_FILE_OFFSET_BITS=64 -fPIC -std=gnu17")
      set(_ESPEAK_CXX_FLAGS "-fPIC")
    endif()
    ExternalProject_Add(
      espeak_ng_external
      PREFIX "${CMAKE_CURRENT_BINARY_DIR}/e"
      URL "https://github.com/rhasspy/espeak-ng/archive/0f65aa301e0d6bae5e172cc74197d32a6182200f.zip"
      CMAKE_ARGS
        -DCMAKE_POLICY_VERSION_MINIMUM=3.5
        -DCMAKE_INSTALL_PREFIX:PATH=${ESPEAK_NG_DIR}
        -DUSE_ASYNC:BOOL=OFF
        -DBUILD_SHARED_LIBS:BOOL=ON
        -DUSE_MBROLA:BOOL=OFF
        -DUSE_LIBSONIC:BOOL=OFF
        -DUSE_LIBPCAUDIO:BOOL=OFF
        -DUSE_KLATT:BOOL=OFF
        -DUSE_SPEECHPLAYER:BOOL=OFF
        -DEXTRA_cmn:BOOL=ON
        -DEXTRA_ru:BOOL=ON
        "-DCMAKE_C_FLAGS=${_ESPEAK_C_FLAGS}"
        "-DCMAKE_CXX_FLAGS=${_ESPEAK_CXX_FLAGS}"
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON
    )
    set(PIPER_ESPEAK_LIBRARIES espeak-ng)
  endif()
  add_dependencies(piper espeak_ng_external)
else()
  set(PIPER_ESPEAK_LIBRARIES espeak-ng)
endif()

# ---- Link dependencies ----

target_link_libraries(piper
  ${PIPER_ESPEAK_LIBRARIES}
  ${PIPER_ONNXRUNTIME_LIBRARIES}
  ${CMAKE_DL_LIBS}
)

target_link_directories(piper PUBLIC
  ${ESPEAK_NG_DIR}/lib
  ${PIPER_ONNXRUNTIME_LIB_DIR}
)

if(UNIX AND NOT APPLE AND NOT ANDROID AND PIPER_ONNXRUNTIME_LIB_DIR)
  set_property(TARGET piper APPEND PROPERTY BUILD_RPATH "${PIPER_ONNXRUNTIME_LIB_DIR}")
endif()

target_include_directories(piper PUBLIC
  ${ESPEAK_NG_DIR}/include
  ${PIPER_ONNXRUNTIME_INCLUDE_DIRS}
)
target_include_directories(piper PRIVATE
  ${CMAKE_CURRENT_LIST_DIR}/src
  ${PIPER_GENERATED_INCLUDE_DIR}
)

if(NOT IS_STANDALONE_PIPER)
  set(PIPER_ESPEAK_NG_DIR "${ESPEAK_NG_DIR}" PARENT_SCOPE)
  set(PIPER_ONNXRUNTIME_DIR "${ONNXRUNTIME_DIR}" PARENT_SCOPE)
  set(PIPER_USES_SHARED_FLUTTER_ORT "${PIPER_USES_SHARED_FLUTTER_ORT}" PARENT_SCOPE)
  set(PIPER_ONNXRUNTIME_BUNDLED_LIB "${PIPER_ONNXRUNTIME_BUNDLED_LIB}" PARENT_SCOPE)
endif()

# ---- Standalone install targets ----

if(IS_STANDALONE_PIPER)
  include(GNUInstallDirs)

  install(
    TARGETS piper
    LIBRARY DESTINATION ${CMAKE_INSTALL_LIBDIR}
    ARCHIVE DESTINATION ${CMAKE_INSTALL_LIBDIR}
    RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR}
  )

  if(WIN32)
    install(
      DIRECTORY ${ESPEAK_NG_DIR}/bin/
      DESTINATION ${CMAKE_INSTALL_BINDIR}
      FILES_MATCHING
      PATTERN "*.dll"
    )
    install(
      DIRECTORY ${ONNXRUNTIME_DIR}/lib/
      DESTINATION ${CMAKE_INSTALL_BINDIR}
      FILES_MATCHING
      PATTERN "*.dll"
    )
  else()
    install(
      DIRECTORY ${ESPEAK_NG_DIR}/lib/
      DESTINATION ${CMAKE_INSTALL_LIBDIR}
      FILES_MATCHING
      PATTERN "*.so*"
    )
    install(
      DIRECTORY ${ONNXRUNTIME_DIR}/lib/
      DESTINATION ${CMAKE_INSTALL_LIBDIR}
      FILES_MATCHING
      PATTERN "*.so*"
    )
  endif()

  install(
    DIRECTORY ${ESPEAK_NG_DIR}/include/
    DESTINATION ${CMAKE_INSTALL_INCLUDEDIR}
  )

  install(
    DIRECTORY ${ONNXRUNTIME_DIR}/include/
    DESTINATION ${CMAKE_INSTALL_INCLUDEDIR}
  )

  install(
    DIRECTORY ${ESPEAK_NG_DIR}/share/
    DESTINATION ${CMAKE_INSTALL_LIBDIR}/../share/
  )

  if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/model/")
    install(
      DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}/model/
      DESTINATION ${CMAKE_INSTALL_LIBDIR}/../share/piper/
    )
  endif()
endif()
