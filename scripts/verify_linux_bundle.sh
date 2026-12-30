#!/usr/bin/env bash
set -euo pipefail

# Verifies Linux release bundle hygiene for Kawi:
#   - Required bundle layout (kawi, data/flutter_assets, data/icudtl.dat,
#     share/espeak-ng-data, and expected libraries under lib/)
#   - Exact $ORIGIN/lib token on kawi and exact $ORIGIN token on Kawi-built
#     shared libraries (libpiper.so, libmupdf.so, lib*_plugin.so)
#   - No hardcoded absolute build-tree RPATH/RUNPATH entries
#     (/home/, /Users/, /github/, /tmp/, /var/, /root/)
#   - No dangling or absolute symlinks inside bundle/lib/ (and data/lib)
#   - No unresolved shared library dependencies ("=> not found") via ldd
#
# Usage:
#   bash ./scripts/verify_linux_bundle.sh [bundle_dir]
#
# Defaults to build/linux/x64/release/bundle.

BUNDLE_DIR="${1:-build/linux/x64/release/bundle}"
LIB_DIR="${BUNDLE_DIR}/lib"

if [[ ! -d "${BUNDLE_DIR}" ]]; then
  echo "Error: Linux bundle directory not found: ${BUNDLE_DIR}" >&2
  exit 1
fi

for tool in readelf ldd; do
  if ! command -v "${tool}" >/dev/null 2>&1; then
    echo "Error: Required tool not found on PATH: ${tool}" >&2
    exit 1
  fi
done

ERRORS=0

fail() {
  echo "Error: $*" >&2
  ERRORS=1
}

echo "Verifying Linux release bundle: ${BUNDLE_DIR}"

# 1. Required layout checks
if [[ ! -f "${BUNDLE_DIR}/kawi" ]]; then
  fail "Missing main executable: ${BUNDLE_DIR}/kawi"
elif [[ ! -x "${BUNDLE_DIR}/kawi" ]]; then
  fail "Main executable is not executable: ${BUNDLE_DIR}/kawi"
fi

for req_dir in "data/flutter_assets" "share/espeak-ng-data" "lib"; do
  if [[ ! -d "${BUNDLE_DIR}/${req_dir}" ]]; then
    fail "Missing required directory: ${BUNDLE_DIR}/${req_dir}"
  fi
done

if [[ ! -f "${BUNDLE_DIR}/data/icudtl.dat" ]]; then
  fail "Missing required ICU data file: ${BUNDLE_DIR}/data/icudtl.dat"
fi

if [[ -d "${LIB_DIR}" ]]; then
  for req_lib in \
    "libflutter_linux_gtk.so" \
    "libmupdf.so" \
    "libpiper.so" \
    "libflutter_onnxruntime_plugin.so"; do
    if [[ ! -e "${LIB_DIR}/${req_lib}" ]]; then
      fail "Missing required library in lib/: ${req_lib}"
    fi
  done

  for soname_group in "libonnxruntime.so" "libespeak-ng.so"; do
    if [[ ! -e "${LIB_DIR}/${soname_group}" ]]; then
      fail "Missing unversioned symlink/library in lib/: ${soname_group}"
    fi
    if [[ ! -e "${LIB_DIR}/${soname_group}.1" ]]; then
      fail "Missing SONAME symlink/library in lib/: ${soname_group}.1"
    fi
    if ! compgen -G "${LIB_DIR}/${soname_group}.1.*" >/dev/null; then
      fail "Missing versioned shared library in lib/: ${soname_group}.1.*"
    fi
  done

  # 2. Symlink hygiene inside lib/ and data/lib
  while IFS= read -r -d '' link_path; do
    link_target="$(readlink "${link_path}")"
    if [[ "${link_target}" == /* ]]; then
      fail "Absolute symlink in bundle: ${link_path} -> ${link_target}"
    fi
    if [[ ! -e "${link_path}" ]]; then
      fail "Dangling symlink in bundle: ${link_path} -> ${link_target}"
    fi
  done < <(find "${LIB_DIR}" -type l -print0)
fi

if [[ -L "${BUNDLE_DIR}/data/lib" ]]; then
  data_lib_target="$(readlink "${BUNDLE_DIR}/data/lib")"
  if [[ "${data_lib_target}" == /* ]]; then
    fail "Absolute symlink in bundle: ${BUNDLE_DIR}/data/lib -> ${data_lib_target}"
  fi
  if [[ ! -e "${BUNDLE_DIR}/data/lib" ]]; then
    fail "Dangling symlink in bundle: ${BUNDLE_DIR}/data/lib -> ${data_lib_target}"
  fi
fi

# Helper to verify RPATH/RUNPATH on a single ELF binary
check_elf_rpath() {
  local binary_path="$1"
  local required_token="$2"
  local dyn_output rpath_lines line bracket_val entry
  local has_required=0
  local found_any_tag=0

  dyn_output="$(LC_ALL=C readelf -d "${binary_path}" 2>&1 || true)"
  rpath_lines="$(printf '%s\n' "${dyn_output}" | grep -E '\((RPATH|RUNPATH)\)' || true)"

  if [[ -n "${rpath_lines}" ]]; then
    while IFS= read -r line; do
      [[ -z "${line}" ]] && continue
      found_any_tag=1
      bracket_val="$(printf '%s\n' "${line}" | sed -n 's/.*\[\(.*\)\].*/\1/p')"
      IFS=':' read -r -a entries <<< "${bracket_val}"
      for entry in "${entries[@]}"; do
        if [[ -n "${required_token}" && "${entry}" == "${required_token}" ]]; then
          has_required=1
        fi
        case "${entry}" in
          /home/*|/Users/*|/github/*|/tmp/*|/var/*|/root/*)
            fail "Forbidden build-tree RPATH/RUNPATH in ${binary_path}: '${entry}'"
            ;;
          *'RIGIN'* )
            # Catch mangled shell/Make escapes like "RIGIN" or "\$ORIGIN"
            if [[ "${entry}" != '$ORIGIN' && "${entry}" != '$ORIGIN/lib' && "${entry}" != '$ORIGIN/'* ]]; then
              fail "Malformed ORIGIN token in ${binary_path}: '${entry}'"
            fi
            ;;
        esac
      done
    done <<< "${rpath_lines}"
  fi

  if [[ -n "${required_token}" && "${has_required}" -ne 1 ]]; then
    if [[ "${found_any_tag}" -eq 0 ]]; then
      fail "Missing RPATH/RUNPATH containing exact token '${required_token}' in ${binary_path} (no RPATH/RUNPATH tag)"
    else
      fail "Missing exact token '${required_token}' in RPATH/RUNPATH of ${binary_path}: $(printf '%s' "${rpath_lines}" | tr '\n' ' ')"
    fi
  fi
}

# Helper to verify ldd resolution on a single ELF binary
check_elf_ldd() {
  local binary_path="$1"
  local ldd_output not_found_lines

  ldd_output="$(LC_ALL=C ldd "${binary_path}" 2>&1 || true)"
  not_found_lines="$(printf '%s\n' "${ldd_output}" | grep -F '=> not found' || true)"
  if [[ -n "${not_found_lines}" ]]; then
    while IFS= read -r line; do
      [[ -z "${line}" ]] && continue
      fail "Unresolved shared library in ${binary_path}: ${line}"
    done <<< "${not_found_lines}"
  fi
}

# 3. Inspect main executable
if [[ -f "${BUNDLE_DIR}/kawi" ]]; then
  check_elf_rpath "${BUNDLE_DIR}/kawi" '$ORIGIN/lib'
  check_elf_ldd "${BUNDLE_DIR}/kawi"
fi

# 4. Inspect every regular .so / .so.* file inside bundle/lib/
if [[ -d "${LIB_DIR}" ]]; then
  while IFS= read -r -d '' so_path; do
    so_name="$(basename "${so_path}")"
    required_token=""
    case "${so_name}" in
      libpiper.so|libmupdf.so|lib*_plugin.so)
        required_token='$ORIGIN'
        ;;
    esac
    check_elf_rpath "${so_path}" "${required_token}"
    check_elf_ldd "${so_path}"
  done < <(find "${LIB_DIR}" -maxdepth 1 -type f \( -name '*.so' -o -name '*.so.*' \) -print0 | sort -z)
fi

if [[ "${ERRORS}" -ne 0 ]]; then
  echo "Linux bundle verification failed for ${BUNDLE_DIR}." >&2
  exit 1
fi

echo "Linux bundle verification passed: ${BUNDLE_DIR}"
