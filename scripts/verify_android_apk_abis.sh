#!/usr/bin/env bash
set -euo pipefail

# Verifies Android release APK native library ABI hygiene for Kawi:
#   - Only lib/arm64-v8a/* native libraries are packaged (no leaked
#     armeabi-v7a, x86, x86_64, or other ABIs).
#   - Unused lib/arm64-v8a/libc++_shared.so is not packaged.
#   - All 9 expected arm64-v8a runtime libraries are present.
#
# Usage:
#   bash ./scripts/verify_android_apk_abis.sh [apk_path]
#
# Defaults to build/app/outputs/flutter-apk/app-release.apk.

APK_PATH="${1:-build/app/outputs/flutter-apk/app-release.apk}"

if [[ ! -f "${APK_PATH}" ]]; then
  echo "Error: APK file not found: ${APK_PATH}" >&2
  exit 1
fi

if [[ ! -s "${APK_PATH}" ]]; then
  echo "Error: APK file is empty: ${APK_PATH}" >&2
  exit 1
fi

if ! command -v unzip >/dev/null 2>&1; then
  echo "Error: Required tool not found on PATH: unzip" >&2
  exit 1
fi

REQUIRED_ARM64_LIBS=(
  "libapp.so"
  "libflutter.so"
  "libmupdf.so"
  "libonnxruntime.so"
  "libonnxruntime4j_jni.so"
  "libpiper.so"
  "libespeak-ng.so"
  "libsqlite3.so"
  "libdartjni.so"
)

ERRORS=0
ARM64_COUNT=0
FOUND_LIB_PATHS=()

echo "Checking Android APK native libraries: ${APK_PATH}"

# Read zip entries via process substitution so non-matching lines never fail
# under `set -euo pipefail`.
while IFS= read -r entry; do
  entry="${entry%$'\r'}"
  [[ "${entry}" == lib/* ]] || continue
  # Skip directory entries if any.
  [[ "${entry}" == */ ]] && continue

  FOUND_LIB_PATHS+=("${entry}")

  if [[ "${entry}" != lib/arm64-v8a/* ]]; then
    echo "Error: Forbidden non-arm64-v8a native library found: ${entry}" >&2
    ERRORS=1
    continue
  fi

  lib_name="${entry#lib/arm64-v8a/}"
  if [[ "${lib_name}" == "libc++_shared.so" ]]; then
    echo "Error: Forbidden unused libc++_shared.so found: ${entry}" >&2
    ERRORS=1
    continue
  fi

  ARM64_COUNT=$((ARM64_COUNT + 1))
done < <(unzip -Z1 "${APK_PATH}")

if [[ "${#FOUND_LIB_PATHS[@]}" -eq 0 ]]; then
  echo "Error: No native libraries found under lib/ in ${APK_PATH}" >&2
  ERRORS=1
fi

for req_lib in "${REQUIRED_ARM64_LIBS[@]}"; do
  expected="lib/arm64-v8a/${req_lib}"
  found=0
  for entry in "${FOUND_LIB_PATHS[@]}"; do
    if [[ "${entry}" == "${expected}" ]]; then
      found=1
      break
    fi
  done
  if [[ "${found}" -ne 1 ]]; then
    echo "Error: Missing required arm64-v8a library: ${expected}" >&2
    ERRORS=1
  fi
done

if [[ "${ERRORS}" -ne 0 ]]; then
  echo "Android APK ABI hygiene verification failed for ${APK_PATH}." >&2
  exit 1
fi

APK_BYTES="$(wc -c < "${APK_PATH}" | tr -d '[:space:]')"
APK_MB="$(awk -v b="${APK_BYTES}" 'BEGIN { printf "%.2f", b / 1000000 }')"

echo "Android APK ABI hygiene passed: ${ARM64_COUNT} arm64-v8a libraries verified, APK size ${APK_BYTES} bytes (${APK_MB} MB)."
