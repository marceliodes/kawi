# Copies built espeak-ng DLL(s) and espeak-ng-data into the Windows runner output directory.
if(NOT DEFINED DST_DIR OR "${DST_DIR}" STREQUAL "")
  return()
endif()

set(_dlls)
foreach(_dir "${SRC_DIR}/bin" "${SRC_DIR}/lib")
  if(EXISTS "${_dir}")
    file(GLOB _found "${_dir}/*.dll")
    list(APPEND _dlls ${_found})
  endif()
endforeach()

if(NOT _dlls AND EXISTS "${BUILD_SRC_DIR}")
  file(GLOB_RECURSE _found_rec "${BUILD_SRC_DIR}/*.dll")
  list(APPEND _dlls ${_found_rec})
endif()

if(_dlls)
  file(MAKE_DIRECTORY "${DST_DIR}")
  foreach(_dll ${_dlls})
    file(COPY "${_dll}" DESTINATION "${DST_DIR}")
  endforeach()
endif()

foreach(_data_dir
  "${SRC_DIR}/share/espeak-ng-data"
  "${BUILD_SRC_DIR}/src/espeak_ng_external-build/espeak-ng-data"
  "${BUILD_SRC_DIR}/src/espeak_ng_external/espeak-ng-data"
)
  if(EXISTS "${_data_dir}")
    file(MAKE_DIRECTORY "${DST_DIR}/share")
    file(COPY "${_data_dir}" DESTINATION "${DST_DIR}/share")
    break()
  endif()
endforeach()
