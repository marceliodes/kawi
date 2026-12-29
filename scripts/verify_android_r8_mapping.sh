#!/usr/bin/env bash
set -euo pipefail

# Verifies R8 release outputs for Kawi Android builds to guarantee that
# ai.onnxruntime.* classes and members referenced via JNI by
# libonnxruntime4j_jni.so (e.g., convertToTensorInfo in OrtSession.run)
# are neither renamed/obfuscated nor stripped.
#
# Usage:
#   bash ./scripts/verify_android_r8_mapping.sh [mapping_file]
#
# Defaults to build/app/outputs/mapping/release/mapping.txt.
# When sibling R8 diagnostic files (configuration.txt, seeds.txt, usage.txt)
# exist in the same directory, they are verified as well.

MAPPING_FILE="${1:-build/app/outputs/mapping/release/mapping.txt}"

if [[ ! -f "${MAPPING_FILE}" ]]; then
  echo "Error: R8 mapping file not found: ${MAPPING_FILE}" >&2
  exit 1
fi

if [[ ! -s "${MAPPING_FILE}" ]]; then
  echo "Error: R8 mapping file is empty: ${MAPPING_FILE}" >&2
  exit 1
fi

MAPPING_DIR="$(dirname "${MAPPING_FILE}")"
CONFIG_FILE="${MAPPING_DIR}/configuration.txt"
SEEDS_FILE="${MAPPING_DIR}/seeds.txt"
USAGE_FILE="${MAPPING_DIR}/usage.txt"

ERRORS=0

echo "Checking R8 mapping file: ${MAPPING_FILE}"

MAPPING_ISSUES="$(
  awk '
    function trim(s) {
      sub(/^[[:space:]]+/, "", s)
      sub(/[[:space:]]+$/, "", s)
      return s
    }

    function flush_member() {
      if (pending_member_mismatch != "") {
        print pending_member_mismatch
        pending_member_mismatch = ""
      }
    }

    function flush_class() {
      flush_member()
      if (pending_class_mismatch != "") {
        print pending_class_mismatch
        pending_class_mismatch = ""
      }
    }

    {
      sub(/\r$/, "")

      # Blank line ends the current class block while keeping any pending
      # annotation for an upcoming class header.
      if ($0 ~ /^[[:space:]]*$/) {
        flush_class()
        in_class = 0
        skip_class = 0
        saw_member = 0
        class_synthesized_comment_seen = 0
        next_member_synthesized = 0
        next
      }

      # Column-0 comment: class-level R8 metadata (e.g., synthesized helper).
      if ($0 ~ /^#/) {
        if (index($0, "com.android.tools.r8.synthesized") > 0) {
          if (in_class && saw_member == 0 && !class_synthesized_comment_seen) {
            skip_class = 1
            pending_class_mismatch = ""
            class_synthesized_comment_seen = 1
          } else {
            next_class_synthesized = 1
          }
        }
        next
      }

      # Indented comment: member-level R8 metadata.
      if ($0 ~ /^[[:space:]]+#/) {
        if (in_class && !skip_class && index($0, "com.android.tools.r8.synthesized") > 0) {
          if (pending_member_mismatch != "") {
            pending_member_mismatch = ""
          } else if (last_member_seen) {
            # Annotation follows a valid member line; do not bleed into the next member.
          } else {
            next_member_synthesized = 1
          }
        }
        next
      }

      # Class header: "<orig> -> <mapped>:"
      if ($0 ~ /^[^[:space:]#].* -> .*:$/) {
        flush_class()
        idx = index($0, " -> ")
        orig_class = substr($0, 1, idx - 1)
        mapped_class = substr($0, idx + 4)
        sub(/:$/, "", mapped_class)

        if (orig_class ~ /^ai\.onnxruntime\./) {
          in_class = 1
          saw_member = 0
          last_member_seen = 0
          current_class = orig_class
          if (next_class_synthesized) {
            skip_class = 1
            class_synthesized_comment_seen = 1
            pending_class_mismatch = ""
          } else if (index($0, "$$ExternalSynthetic") > 0) {
            skip_class = 1
            class_synthesized_comment_seen = 0
            pending_class_mismatch = ""
          } else {
            skip_class = 0
            class_synthesized_comment_seen = 0
            if (orig_class != mapped_class) {
              pending_class_mismatch = "CLASS RENAMED: " orig_class " -> " mapped_class
            } else {
              pending_class_mismatch = ""
            }
          }
        } else {
          in_class = 0
          skip_class = 0
          saw_member = 0
          last_member_seen = 0
          class_synthesized_comment_seen = 0
        }
        next_class_synthesized = 0
        next_member_synthesized = 0
        next
      }

      # Indented member mapping inside an ai.onnxruntime.* class.
      if (in_class && $0 ~ /^[[:space:]]+[^[:space:]#].* -> .*$/) {
        saw_member = 1
        if (skip_class) {
          next
        }
        flush_member()
        last_member_seen = 1

        if (next_member_synthesized || index($0, "$$ExternalSynthetic") > 0) {
          next_member_synthesized = 0
          next
        }

        idx = index($0, " -> ")
        lhs = trim(substr($0, 1, idx - 1))
        rhs = trim(substr($0, idx + 4))

        # Strip optional line-number range prefix ("start:end:").
        sub(/^[0-9]+:[0-9]+:/, "", lhs)

        paren = index(lhs, "(")
        if (paren > 0) {
          sig_prefix = substr(lhs, 1, paren - 1)
          n = split(sig_prefix, parts, /[[:space:]]+/)
          orig_member = parts[n]
        } else {
          n = split(lhs, parts, /[[:space:]]+/)
          orig_member = parts[n]
        }

        # Ignore inlined call frames from other classes (qualified method/field names).
        if (index(orig_member, ".") > 0) {
          next
        }

        if (orig_member != rhs) {
          pending_member_mismatch = "MEMBER RENAMED in " current_class ": " orig_member " -> " rhs
        }
        next
      }
    }

    END {
      flush_class()
    }
  ' "${MAPPING_FILE}"
)"

if [[ -n "${MAPPING_ISSUES}" ]]; then
  echo "Error: Detected renamed/obfuscated ai.onnxruntime.* symbols in ${MAPPING_FILE}:" >&2
  echo "${MAPPING_ISSUES}" >&2
  ERRORS=1
fi

if [[ -f "${CONFIG_FILE}" ]]; then
  echo "Checking merged R8 configuration: ${CONFIG_FILE}"
  if ! awk '
    {
      sub(/\r$/, "")
      if ($0 ~ /^[[:space:]]*-keep[[:space:]]+class[[:space:]]+ai\.onnxruntime\.\*\*/) {
        found = 1
        exit 0
      }
    }
    END { exit(found ? 0 : 1) }
  ' "${CONFIG_FILE}"; then
    echo "Error: Missing active '-keep class ai.onnxruntime.**' rule in ${CONFIG_FILE}" >&2
    ERRORS=1
  fi
fi

CORE_JNI_CLASSES=(
  "ai.onnxruntime.TensorInfo"
  "ai.onnxruntime.OnnxTensor"
  "ai.onnxruntime.OrtSession"
  "ai.onnxruntime.NodeInfo"
  "ai.onnxruntime.OrtException"
)

if [[ -f "${SEEDS_FILE}" ]]; then
  echo "Checking R8 seeds file: ${SEEDS_FILE}"
  for cls in "${CORE_JNI_CLASSES[@]}"; do
    if ! awk -v target="${cls}" '
      {
        sub(/\r$/, "")
        sub(/^[[:space:]]+/, "")
        sub(/[[:space:]]+$/, "")
        sub(/:$/, "")
        if ($0 == target) {
          found = 1
          exit 0
        }
      }
      END { exit(found ? 0 : 1) }
    ' "${SEEDS_FILE}"; then
      echo "Error: Core JNI class missing from ${SEEDS_FILE}: ${cls}" >&2
      ERRORS=1
    fi
  done
fi

if [[ -f "${USAGE_FILE}" ]]; then
  echo "Checking R8 usage file (stripped symbols): ${USAGE_FILE}"
  STRIPPED_CLASSES="$(
    awk '
      {
        sub(/\r$/, "")
        sub(/[[:space:]]+$/, "")
        if ($0 ~ /^ai\.onnxruntime\.[^[:space:]:]+$/) {
          if (index($0, "$$ExternalSynthetic") > 0 || $0 ~ /-(IA|CC)$/) {
            next
          }
          print $0
        }
      }
    ' "${USAGE_FILE}"
  )"
  if [[ -n "${STRIPPED_CLASSES}" ]]; then
    echo "Error: Detected stripped ai.onnxruntime.* class(es) in ${USAGE_FILE}:" >&2
    echo "${STRIPPED_CLASSES}" >&2
    ERRORS=1
  fi
fi

if [[ "${ERRORS}" -ne 0 ]]; then
  echo "R8 verification failed for ai.onnxruntime.* keep rules." >&2
  exit 1
fi

echo "R8 verification passed: ai.onnxruntime.* classes and members are intact."
