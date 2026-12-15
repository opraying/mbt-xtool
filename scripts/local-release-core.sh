#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
RUST_DIR="$REPO_ROOT/rust/xtool_core"

TAG="core-v0.2.0"
UPLOAD=0
SKIP_LINUX=0
UPDATE_MANIFEST=0
VERIFY_MANIFEST=0
SYNC_FROM_RELEASE=""
EXTRA_WIN_LIB=""
MANIFEST_PATH="$REPO_ROOT/scripts/core-manifest.json"

usage() {
  cat <<'EOF'
Usage: scripts/local-release-core.sh [options]

Options:
  --tag <tag>                 Core release tag (default: core-v0.2.0)
  --win-lib <path>            Include prebuilt Windows xtool_core.lib
  --skip-linux                Skip Linux zigbuild targets
  --upload                    Upload built archives + SHA256SUMS.txt to GitHub Release
  --update-manifest           Merge built archive SHA-256s into scripts/core-manifest.json
  --sync-from-release <tag>   Download core-manifest.json / SHA256SUMS.txt from GitHub Release and update scripts/core-manifest.json
  --verify-manifest           Validate scripts/core-manifest.json schema and SHA-256 digests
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
    --update-manifest)
      UPDATE_MANIFEST=1
      shift
      ;;
    --sync-from-release)
      SYNC_FROM_RELEASE="$2"
      shift 2
      ;;
    --verify-manifest)
      VERIFY_MANIFEST=1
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

verify_manifest_file() {
  python3 - "$MANIFEST_PATH" <<'PY'
import json, re, sys
path = sys.argv[1]
with open(path, "r", encoding="utf-8") as fh:
    data = json.load(fh)
tag = data.get("core_tag", "")
base_url = data.get("base_url", "")
targets = data.get("targets", {})
if not tag or not base_url.endswith(f"/{tag}"):
    sys.exit(f"invalid core_tag/base_url: {tag!r} vs {base_url!r}")
required = ["macos-arm64", "macos-x86_64", "linux-x86_64", "linux-arm64", "windows-x86_64"]
for t in required:
    entry = targets.get(t)
    if not isinstance(entry, dict):
        sys.exit(f"missing target entry: {t}")
    sha = entry.get("sha256", "")
    if not re.fullmatch(r"[0-9a-f]{64}", sha):
        sys.exit(f"invalid sha256 for {t}: {sha!r}")
print(f"OK: {path} ({tag}, {len(targets)} targets verified)")
PY
}

if [ "$VERIFY_MANIFEST" -eq 1 ]; then
  verify_manifest_file
  exit 0
fi

if [ -n "$SYNC_FROM_RELEASE" ]; then
  sync_dir="$REPO_ROOT/scratchpad/core-sync-$SYNC_FROM_RELEASE"
  rm -rf "$sync_dir"
  mkdir -p "$sync_dir"
  if gh release download "$SYNC_FROM_RELEASE" -p "core-manifest.json" -D "$sync_dir" >/dev/null 2>&1; then
    cp "$sync_dir/core-manifest.json" "$MANIFEST_PATH"
  else
    gh release download "$SYNC_FROM_RELEASE" -p "SHA256SUMS.txt" -D "$sync_dir"
    python3 - "$SYNC_FROM_RELEASE" "$sync_dir/SHA256SUMS.txt" "$MANIFEST_PATH" <<'PY'
import json, sys
tag, sums_path, out_path = sys.argv[1], sys.argv[2], sys.argv[3]
hashes = {}
with open(sums_path, "r", encoding="utf-8") as fh:
    for line in fh:
        parts = line.strip().split()
        if len(parts) == 2:
            hashes[parts[1]] = parts[0]
order = [
    ("macos-arm64", "xtool_core-macos-arm64.tar.gz", "libxtool_core.a"),
    ("macos-x86_64", "xtool_core-macos-x86_64.tar.gz", "libxtool_core.a"),
    ("linux-x86_64", "xtool_core-linux-x86_64.tar.gz", "libxtool_core.a"),
    ("linux-arm64", "xtool_core-linux-arm64.tar.gz", "libxtool_core.a"),
    ("windows-x86_64", "xtool_core-windows-x86_64.tar.gz", "xtool_core.lib"),
]
targets = {}
for triple, archive, libfile in order:
    sha = hashes.get(archive, "")
    if len(sha) != 64:
        sys.exit(f"missing sha256 for {archive} in {sums_path}")
    targets[triple] = {"archive": archive, "file": libfile, "sha256": sha}
manifest = {
    "core_tag": tag,
    "base_url": f"https://github.com/opraying/mbt-xtool/releases/download/{tag}",
    "targets": targets,
}
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump(manifest, fh, indent=2)
    fh.write("\n")
PY
  fi
  rm -rf "$sync_dir"
  verify_manifest_file
  exit 0
fi

OUT_DIR="$REPO_ROOT/scratchpad/core-release/$TAG"
mkdir -p "$OUT_DIR"

echo "==> Building xtool_core archives for $TAG -> $OUT_DIR"

cd "$RUST_DIR"

for pair in \
  "aarch64-apple-darwin:xtool_core-macos-arm64.tar.gz" \
  "x86_64-apple-darwin:xtool_core-macos-x86_64.tar.gz"; do
  triple="${pair%%:*}"
  asset="${pair##*:}"
  if command -v rustup >/dev/null 2>&1; then
    rustup target add "$triple" >/dev/null 2>&1 || true
  fi
  echo "--> cargo build --release --target $triple"
  cargo build --release --target "$triple"
  tar -C "target/$triple/release" -czf "$OUT_DIR/$asset" libxtool_core.a
done

if [ "$SKIP_LINUX" -eq 0 ] && command -v cargo-zigbuild >/dev/null 2>&1; then
  for pair in \
    "x86_64-unknown-linux-gnu.2.28:xtool_core-linux-x86_64.tar.gz" \
    "aarch64-unknown-linux-gnu.2.28:xtool_core-linux-arm64.tar.gz"; do
    zig_triple="${pair%%:*}"
    asset="${pair##*:}"
    base_triple="${zig_triple%%.*}"
    if command -v rustup >/dev/null 2>&1; then
      rustup target add "$base_triple" >/dev/null 2>&1 || true
    fi
    echo "--> cargo zigbuild --release --target $zig_triple"
    cargo zigbuild --release --target "$zig_triple"
    tar -C "target/$base_triple/release" -czf "$OUT_DIR/$asset" libxtool_core.a
  done
elif [ "$SKIP_LINUX" -eq 0 ]; then
  echo "note: cargo-zigbuild not found; skipped Linux targets" >&2
fi

if [ -n "$EXTRA_WIN_LIB" ]; then
  win_stage="$OUT_DIR/.win-stage"
  mkdir -p "$win_stage"
  cp "$EXTRA_WIN_LIB" "$win_stage/xtool_core.lib"
  tar -C "$win_stage" -czf "$OUT_DIR/xtool_core-windows-x86_64.tar.gz" xtool_core.lib
  rm -rf "$win_stage"
fi

cd "$OUT_DIR"
rm -f SHA256SUMS.txt
if command -v shasum >/dev/null 2>&1; then
  shasum -a 256 xtool_core-*.tar.gz > SHA256SUMS.txt
else
  sha256sum xtool_core-*.tar.gz > SHA256SUMS.txt
fi

echo "==> Checksums ($OUT_DIR/SHA256SUMS.txt):"
cat SHA256SUMS.txt

if [ "$UPDATE_MANIFEST" -eq 1 ]; then
  python3 - "$TAG" "$OUT_DIR/SHA256SUMS.txt" "$MANIFEST_PATH" <<'PY'
import json, os, sys
tag, sums_path, manifest_path = sys.argv[1], sys.argv[2], sys.argv[3]
existing = {}
if os.path.exists(manifest_path):
    with open(manifest_path, "r", encoding="utf-8") as fh:
        existing = json.load(fh)
targets = existing.get("targets", {})
hashes = {}
with open(sums_path, "r", encoding="utf-8") as fh:
    for line in fh:
        parts = line.strip().split()
        if len(parts) == 2:
            hashes[parts[1]] = parts[0]
mapping = [
    ("macos-arm64", "xtool_core-macos-arm64.tar.gz", "libxtool_core.a"),
    ("macos-x86_64", "xtool_core-macos-x86_64.tar.gz", "libxtool_core.a"),
    ("linux-x86_64", "xtool_core-linux-x86_64.tar.gz", "libxtool_core.a"),
    ("linux-arm64", "xtool_core-linux-arm64.tar.gz", "libxtool_core.a"),
    ("windows-x86_64", "xtool_core-windows-x86_64.tar.gz", "xtool_core.lib"),
]
for triple, archive, libfile in mapping:
    if archive in hashes:
        targets[triple] = {"archive": archive, "file": libfile, "sha256": hashes[archive]}
manifest = {
    "core_tag": tag,
    "base_url": f"https://github.com/opraying/mbt-xtool/releases/download/{tag}",
    "targets": targets,
}
with open(manifest_path, "w", encoding="utf-8") as fh:
    json.dump(manifest, fh, indent=2)
    fh.write("\n")
PY
  verify_manifest_file
fi

if [ "$UPLOAD" -eq 1 ]; then
  if ! gh release view "$TAG" >/dev/null 2>&1; then
    gh release create "$TAG" SHA256SUMS.txt \
      --title "xtool_core $TAG" \
      --notes "Prebuilt xtool_core static archives (.tar.gz) for $TAG."
  fi
  for f in xtool_core-*.tar.gz SHA256SUMS.txt; do
    echo "--> uploading $f"
    gh release upload "$TAG" "$f" --clobber
  done
else
  echo ""
  echo "To upload:"
  echo "  cd \"$OUT_DIR\" && gh release create \"$TAG\" SHA256SUMS.txt --title \"xtool_core $TAG\" && for f in xtool_core-*.tar.gz; do gh release upload \"$TAG\" \"\$f\" --clobber; done"
fi
