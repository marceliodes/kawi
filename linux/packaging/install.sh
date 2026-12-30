#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="/opt/kawi"
BIN_LINK="/usr/local/bin/kawi"
APP_ID="id.web.marcelio.kawi"
DESKTOP_DST="/usr/local/share/applications/${APP_ID}.desktop"
ICON_DST="/usr/local/share/icons/hicolor/512x512/apps/${APP_ID}.png"
LEGACY_DESKTOP_DST="/usr/local/share/applications/kawi.desktop"
LEGACY_ICON_DST="/usr/local/share/icons/hicolor/512x512/apps/kawi.png"
DESKTOP_SRC="${SCRIPT_DIR}/share/applications/${APP_ID}.desktop"
ICON_SRC="${SCRIPT_DIR}/share/icons/hicolor/512x512/apps/${APP_ID}.png"

usage() {
  cat <<'EOF'
Usage: ./install.sh [--install | --uninstall | --help]

Options:
  --install     Install Kawi to /opt/kawi and register desktop integration (default)
  --uninstall   Remove Kawi from /opt/kawi and clean up desktop integration
  -h, --help    Show this help message
EOF
}

as_root() {
  if [[ "${EUID}" -eq 0 ]]; then
    "$@"
  elif command -v sudo >/dev/null 2>&1; then
    sudo "$@"
  else
    echo "Error: root privileges are required (run as root or install sudo)." >&2
    exit 1
  fi
}

refresh_caches() {
  if command -v update-desktop-database >/dev/null 2>&1; then
    as_root update-desktop-database /usr/local/share/applications >/dev/null 2>&1 || true
  fi
  if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    as_root gtk-update-icon-cache -f -t /usr/local/share/icons/hicolor >/dev/null 2>&1 || true
  fi
}

install_kawi() {
  if [[ ! -f "${SCRIPT_DIR}/kawi" ]]; then
    echo "Error: ${SCRIPT_DIR}/kawi not found. Run this script from the extracted Kawi directory." >&2
    exit 1
  fi

  local src_real dst_real=""
  src_real="$(readlink -f "${SCRIPT_DIR}")"
  if [[ -e "${INSTALL_DIR}" ]]; then
    dst_real="$(readlink -f "${INSTALL_DIR}")"
  fi

  if [[ "${src_real}" != "${dst_real}" ]]; then
    as_root rm -rf "${INSTALL_DIR}"
    as_root mkdir -p "${INSTALL_DIR}"
    as_root cp -a "${SCRIPT_DIR}/." "${INSTALL_DIR}/"
  fi

  as_root mkdir -p "$(dirname "${BIN_LINK}")"
  as_root ln -sfn "${INSTALL_DIR}/kawi" "${BIN_LINK}"

  # Remove legacy desktop entry/icon basenames from pre-v1.6 installs
  as_root rm -f "${LEGACY_DESKTOP_DST}" "${LEGACY_ICON_DST}"

  if [[ -f "${DESKTOP_SRC}" ]]; then
    as_root install -Dm644 "${DESKTOP_SRC}" "${DESKTOP_DST}"
  fi
  if [[ -f "${ICON_SRC}" ]]; then
    as_root install -Dm644 "${ICON_SRC}" "${ICON_DST}"
  fi

  refresh_caches
  echo "Kawi installed to ${INSTALL_DIR} (binary: ${BIN_LINK})."
}

uninstall_kawi() {
  as_root rm -f "${BIN_LINK}" "${DESKTOP_DST}" "${ICON_DST}" "${LEGACY_DESKTOP_DST}" "${LEGACY_ICON_DST}"
  as_root rm -rf "${INSTALL_DIR}"
  refresh_caches
  echo "Kawi uninstalled."
}

case "${1:-}" in
  ""|--install)
    install_kawi
    ;;
  --uninstall)
    uninstall_kawi
    ;;
  -h|--help)
    usage
    ;;
  *)
    echo "Unknown option: $1" >&2
    usage >&2
    exit 1
    ;;
esac
