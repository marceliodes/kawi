# The Flutter tooling requires that developers have a version of Visual Studio
# installed that includes CMake 3.14 or later. You should not increase this
# version, as doing so will cause the plugin to fail to compile for some
# customers of the plugin.
cmake_minimum_required(VERSION 3.14)

# Project-level configuration.
set(PROJECT_NAME "piper_tts")
project(${PROJECT_NAME} LANGUAGES CXX)

# Invoke the build for native code shared with the other target platforms.
add_subdirectory("${CMAKE_CURRENT_SOURCE_DIR}/../src/piper" "${CMAKE_CURRENT_BINARY_DIR}/shared")

# List of absolute paths to libraries that should be bundled with the plugin.
set(piper_tts_bundled_libraries
  $<TARGET_FILE:piper>
  "${PIPER_ONNXRUNTIME_DIR}/lib/onnxruntime.dll"
  PARENT_SCOPE
)

install(CODE "
  set(_espeak_dlls)
  if(EXISTS \"${PIPER_ESPEAK_NG_DIR}/bin\")
    file(GLOB _espeak_bin_dlls \"${PIPER_ESPEAK_NG_DIR}/bin/*.dll\")
    list(APPEND _espeak_dlls \${_espeak_bin_dlls})
  endif()
  if(EXISTS \"${PIPER_ESPEAK_NG_DIR}/lib\")
    file(GLOB _espeak_lib_dlls \"${PIPER_ESPEAK_NG_DIR}/lib/*.dll\")
    list(APPEND _espeak_dlls \${_espeak_lib_dlls})
  endif()
  if(NOT _espeak_dlls AND EXISTS \"${CMAKE_CURRENT_BINARY_DIR}/shared/e/src/espeak_ng_external-build/src/libespeak-ng/Release\")
    file(GLOB _espeak_rel_dlls \"${CMAKE_CURRENT_BINARY_DIR}/shared/e/src/espeak_ng_external-build/src/libespeak-ng/Release/*.dll\")
    list(APPEND _espeak_dlls \${_espeak_rel_dlls})
  endif()
  if(_espeak_dlls)
    file(INSTALL DESTINATION \"\${CMAKE_INSTALL_PREFIX}\" TYPE FILE FILES \${_espeak_dlls})
  else()
    message(WARNING \"piper_tts: no espeak-ng DLLs found under ${PIPER_ESPEAK_NG_DIR}\")
  endif()

  if(EXISTS \"${PIPER_ESPEAK_NG_DIR}/share/espeak-ng-data\")
    file(INSTALL DESTINATION \"\${CMAKE_INSTALL_PREFIX}/share\" TYPE DIRECTORY FILES \"${PIPER_ESPEAK_NG_DIR}/share/espeak-ng-data\")
  elseif(EXISTS \"${CMAKE_CURRENT_BINARY_DIR}/shared/e/src/espeak_ng_external-build/espeak-ng-data\")
    file(INSTALL DESTINATION \"\${CMAKE_INSTALL_PREFIX}/share\" TYPE DIRECTORY FILES \"${CMAKE_CURRENT_BINARY_DIR}/shared/e/src/espeak_ng_external-build/espeak-ng-data\")
  elseif(EXISTS \"${CMAKE_CURRENT_BINARY_DIR}/shared/e/src/espeak_ng_external/espeak-ng-data\")
    file(INSTALL DESTINATION \"\${CMAKE_INSTALL_PREFIX}/share\" TYPE DIRECTORY FILES \"${CMAKE_CURRENT_BINARY_DIR}/shared/e/src/espeak_ng_external/espeak-ng-data\")
  else()
    message(WARNING \"piper_tts: espeak-ng-data not found under ${PIPER_ESPEAK_NG_DIR}\")
  endif()
" COMPONENT Runtime)
