#!/usr/bin/env bash
set -euo pipefail

# Cross-compiles MuPDF 1.24.10 + native/src/mupdf_bridge.c into
# android/app/src/main/jniLibs/arm64-v8a/libmupdf.so for Android arm64-v8a.

MUPDF_VERSION="1.24.10"
MUPDF_URL="https://mupdf.com/downloads/archive/mupdf-${MUPDF_VERSION}-source.tar.gz"
JOBS="${JOBS:-2}"
ANDROID_API="${ANDROID_API:-23}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK_DIR="${REPO_ROOT}/build/mupdf-android"
SRC_DIR="${WORK_DIR}/mupdf-${MUPDF_VERSION}-source"
OUT_DIR="${REPO_ROOT}/android/app/src/main/jniLibs/arm64-v8a"
OUT_SO="${OUT_DIR}/libmupdf.so"

# Locate Android NDK
NDK_DIR="${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}"
if [[ -z "${NDK_DIR}" ]]; then
  SDK_ROOT="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-/opt/android-sdk}}"
  if [[ -d "${SDK_ROOT}/ndk" ]]; then
    NDK_DIR="$(find "${SDK_ROOT}/ndk" -mindepth 1 -maxdepth 1 -type d | sort -V | tail -n 1)"
  fi
fi

if [[ -z "${NDK_DIR}" || ! -d "${NDK_DIR}" ]]; then
  echo "Error: Android NDK not found. Set ANDROID_NDK_HOME or install NDK under ANDROID_HOME/ndk." >&2
  exit 1
fi

HOST_TAG="linux-x86_64"
TARGET_TRIPLE="aarch64-linux-android"
TOOLCHAIN="${NDK_DIR}/toolchains/llvm/prebuilt/${HOST_TAG}"
CC="${TOOLCHAIN}/bin/${TARGET_TRIPLE}${ANDROID_API}-clang"
CXX="${TOOLCHAIN}/bin/${TARGET_TRIPLE}${ANDROID_API}-clang++"
AR="${TOOLCHAIN}/bin/llvm-ar"
RANLIB="${TOOLCHAIN}/bin/llvm-ranlib"
STRIP="${TOOLCHAIN}/bin/llvm-strip"

if [[ ! -x "${CC}" ]]; then
  echo "Error: NDK clang not found at ${CC}" >&2
  exit 1
fi
if [[ ! -x "${CXX}" ]]; then
  echo "Error: NDK clang++ not found at ${CXX}" >&2
  exit 1
fi

mkdir -p "${WORK_DIR}" "${OUT_DIR}"

if [[ ! -d "${SRC_DIR}" ]]; then
  TARBALL="${WORK_DIR}/mupdf-${MUPDF_VERSION}-source.tar.gz"
  if [[ ! -f "${TARBALL}" ]]; then
    echo "Downloading MuPDF ${MUPDF_VERSION}..."
    curl -fSL "${MUPDF_URL}" -o "${TARBALL}"
  fi
  echo "Extracting MuPDF ${MUPDF_VERSION}..."
  tar -xzf "${TARBALL}" -C "${WORK_DIR}"
fi

MUPDF_BUILD_DIR="${SRC_DIR}/build/release"
echo "Cleaning previous MuPDF release build directory (${MUPDF_BUILD_DIR})..."
rm -rf "${MUPDF_BUILD_DIR}"

echo "Building MuPDF ${MUPDF_VERSION} static libs for Android arm64-v8a (JOBS=${JOBS})..."
make -C "${SRC_DIR}" -j"${JOBS}" \
  OS=android \
  ARCH=arm64-v8a \
  build=release \
  HAVE_X11=no \
  HAVE_GLUT=no \
  USE_SYSTEM_CURL=no \
  CC="${CC}" \
  CXX="${CXX}" \
  AR="${AR}" \
  RANLIB="${RANLIB}" \
  XCFLAGS="-fPIC -O2" \
  XCXXFLAGS="-fPIC -O2" \
  libs

echo "Linking ${OUT_SO}..."
"${CXX}" -shared -static-libstdc++ -fPIC -O2 \
  -I"${REPO_ROOT}/native/include" \
  -I"${SRC_DIR}/include" \
  -x c "${REPO_ROOT}/native/src/mupdf_bridge.c" \
  -x none \
  "${MUPDF_BUILD_DIR}/libmupdf.a" \
  "${MUPDF_BUILD_DIR}/libmupdf-third.a" \
  -Wl,-soname,libmupdf.so \
  -llog -lm -landroid \
  -o "${OUT_SO}"

"${STRIP}" --strip-unneeded "${OUT_SO}"
echo "Built and stripped ${OUT_SO} ($(du -h "${OUT_SO}" | cut -f1))"
