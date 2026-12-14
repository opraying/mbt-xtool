#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
RUST_DIR="$REPO_ROOT/rust/xtool_core"

TAG="core-v0.1.0"
UPLOAD=0
SKIP_LINUX=0
EXTRA_WIN_LIB=""

usage() {
  cat <<'EOF'
Usage: scripts/local-release-core.sh [--tag core-v0.1.0] [--win-lib path] [--skip-linux] [--upload]

Builds release static archives for macos-arm64, macos-x86_64, linux-x86_64,
and linux-arm64 into scratchpad/core-release/<tag>/ plus SHA256SUMS.txt.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --tag)
      TAG="$2"
      shift 2
      ;;
    --win-lib)
      EXTRA_WIN_LIB="$2"
      shift 2
      ;;
    --skip-linux)
      SKIP_LINUX=1
      shift
      ;;
    --upload)
      UPLOAD=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

OUT_DIR="$REPO_ROOT/scratchpad/core-release/$TAG"
mkdir -p "$OUT_DIR"

echo "==> Building xtool_core archives for $TAG -> $OUT_DIR"

cd "$RUST_DIR"

for pair in \
  "aarch64-apple-darwin:libxtool_core-macos-arm64.a" \
  "x86_64-apple-darwin:libxtool_core-macos-x86_64.a"; do
  triple="${pair%%:*}"
  asset="${pair##*:}"
  if command -v rustup >/dev/null 2>&1; then
    rustup target add "$triple" >/dev/null 2>&1 || true
  fi
  echo "--> cargo build --release --target $triple"
  cargo build --release --target "$triple"
  cp "target/$triple/release/libxtool_core.a" "$OUT_DIR/$asset"
done

if [ "$SKIP_LINUX" -eq 0 ] && command -v cargo-zigbuild >/dev/null 2>&1; then
  for pair in \
    "x86_64-unknown-linux-gnu.2.28:libxtool_core-linux-x86_64.a" \
    "aarch64-unknown-linux-gnu.2.28:libxtool_core-linux-arm64.a"; do
    zig_triple="${pair%%:*}"
    asset="${pair##*:}"
    base_triple="${zig_triple%%.*}"
    if command -v rustup >/dev/null 2>&1; then
      rustup target add "$base_triple" >/dev/null 2>&1 || true
    fi
    echo "--> cargo zigbuild --release --target $zig_triple"
    cargo zigbuild --release --target "$zig_triple"
    cp "target/$base_triple/release/libxtool_core.a" "$OUT_DIR/$asset"
  done
elif [ "$SKIP_LINUX" -eq 0 ]; then
  echo "note: cargo-zigbuild not found; skipped Linux targets" >&2
fi

if [ -n "$EXTRA_WIN_LIB" ]; then
  cp "$EXTRA_WIN_LIB" "$OUT_DIR/xtool_core-windows-x86_64.lib"
fi

cd "$OUT_DIR"
rm -f SHA256SUMS.txt
if command -v shasum >/dev/null 2>&1; then
  shasum -a 256 libxtool_core-*.a $( [ -f xtool_core-windows-x86_64.lib ] && echo xtool_core-windows-x86_64.lib ) > SHA256SUMS.txt
else
  sha256sum libxtool_core-*.a $( [ -f xtool_core-windows-x86_64.lib ] && echo xtool_core-windows-x86_64.lib ) > SHA256SUMS.txt
fi

echo "==> Checksums ($OUT_DIR/SHA256SUMS.txt):"
cat SHA256SUMS.txt

if [ "$UPLOAD" -eq 1 ]; then
  if gh release view "$TAG" >/dev/null 2>&1; then
    gh release upload "$TAG" libxtool_core-*.a $( [ -f xtool_core-windows-x86_64.lib ] && echo xtool_core-windows-x86_64.lib ) SHA256SUMS.txt --clobber
  else
    gh release create "$TAG" libxtool_core-*.a $( [ -f xtool_core-windows-x86_64.lib ] && echo xtool_core-windows-x86_64.lib ) SHA256SUMS.txt \
      --title "xtool_core $TAG" \
      --notes "Prebuilt xtool_core static archives for $TAG."
  fi
else
  echo ""
  echo "To upload:"
  echo "  cd \"$OUT_DIR\" && gh release create \"$TAG\" libxtool_core-*.a SHA256SUMS.txt --title \"xtool_core $TAG\" --notes \"Prebuilt xtool_core static archives for $TAG.\""
fi
