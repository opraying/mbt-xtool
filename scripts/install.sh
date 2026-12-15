#!/usr/bin/env bash
set -euo pipefail

# Standalone mx CLI installer for macOS and Linux.
# Resolves latest release via HTTP redirect (zero GitHub API quota),
# verifies SHA-256 against SHA256SUMS, smoke-tests `mx version`, and installs atomically.

REPO="${MX_REPO:-opraying/mbt-xtool}"
INSTALL_DIR="${MX_INSTALL_DIR:-$HOME/.local/bin}"
TAG="${MX_VERSION:-}"

info() { printf '• %s\n' "$*" >&2; }
ok()   { printf '✓ %s\n' "$*" >&2; }
die()  { printf '✗ error: %s\n' "$*" >&2; exit 1; }

detect_triple() {
  local os arch
  os="$(uname -s)"
  arch="$(uname -m)"
  case "$os" in
    Darwin)
      # Detect Apple Silicon running under Rosetta 2
      if [ "$arch" = "x86_64" ] && [ "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" = "1" ]; then
        arch="arm64"
      fi
      case "$arch" in
        arm64|aarch64) echo "macos-arm64" ;;
        x86_64)        echo "macos-x86_64" ;;
        *) die "Unsupported macOS arch: $arch" ;;
      esac
      ;;
    Linux)
      case "$arch" in
        x86_64|amd64)  echo "linux-x86_64" ;;
        aarch64|arm64) echo "linux-arm64" ;;
        *) die "Unsupported Linux arch: $arch" ;;
      esac
      ;;
    *) die "Unsupported OS: $os (use scripts/install.ps1 on Windows)" ;;
  esac
}

resolve_latest_tag() {
  local loc
  loc="$(curl -fsSI "https://github.com/${REPO}/releases/latest" \
    | awk 'BEGIN{IGNORECASE=1} /^location:/ {print $2}' | tr -d '\r\n')"
  [ -n "$loc" ] || die "Failed to resolve latest release redirect for ${REPO}"
  echo "${loc##*/}"
}

verify_sha256() {
  local file="$1" expected="$2" actual=""
  if command -v sha256sum >/dev/null 2>&1; then
    actual="$(sha256sum "$file" | awk '{print $1}')"
  elif command -v shasum >/dev/null 2>&1; then
    actual="$(shasum -a 256 "$file" | awk '{print $1}')"
  else
    die "Neither sha256sum nor shasum found"
  fi
  [ "$actual" = "$expected" ] || die "SHA-256 mismatch for $(basename "$file"): expected $expected, got $actual"
}

TRIPLE="$(detect_triple)"
if [ -z "$TAG" ]; then
  info "Resolving latest release for ${REPO}..."
  TAG="$(resolve_latest_tag)"
fi
ARCHIVE="mx-${TAG}-${TRIPLE}.tar.gz"
SUMS="SHA256SUMS-cli-${TAG}.txt"
BASE_URL="https://github.com/${REPO}/releases/download/${TAG}"

TMPDIR_WORK="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_WORK"' EXIT

info "Downloading ${ARCHIVE} (${TAG})..."
curl -fsSL "${BASE_URL}/${ARCHIVE}" -o "${TMPDIR_WORK}/${ARCHIVE}"
curl -fsSL "${BASE_URL}/${SUMS}" -o "${TMPDIR_WORK}/${SUMS}"

EXPECTED_SHA="$(awk -v f="$ARCHIVE" '$2 == f || $2 == ("*" f) {print $1; exit}' "${TMPDIR_WORK}/${SUMS}")"
[ -n "$EXPECTED_SHA" ] || die "Checksum entry for ${ARCHIVE} not found in ${SUMS}"
verify_sha256 "${TMPDIR_WORK}/${ARCHIVE}" "$EXPECTED_SHA"
ok "SHA-256 verified (${EXPECTED_SHA:0:16}...)"

tar -xzf "${TMPDIR_WORK}/${ARCHIVE}" -C "${TMPDIR_WORK}"
NEW_BIN="${TMPDIR_WORK}/mx-${TAG}-${TRIPLE}/mx"
[ -x "$NEW_BIN" ] || chmod +x "$NEW_BIN"

VER_OUT="$("$NEW_BIN" version)" || die "Smoke test failed for downloaded mx binary"
mkdir -p "$INSTALL_DIR"
mv -f "$NEW_BIN" "${INSTALL_DIR}/mx.new"
mv -f "${INSTALL_DIR}/mx.new" "${INSTALL_DIR}/mx"
ok "Installed ${VER_OUT} -> ${INSTALL_DIR}/mx"

case ":${PATH}:" in
  *":${INSTALL_DIR}:"*) ;;
  *) info "Add ${INSTALL_DIR} to your PATH: export PATH=\"${INSTALL_DIR}:\$PATH\"" ;;
esac
