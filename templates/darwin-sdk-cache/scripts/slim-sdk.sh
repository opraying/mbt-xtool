#!/usr/bin/env bash
set -euo pipefail

XCODE_APP=""
SDK_DIR=""
PLATFORMS="MacOSX,iPhoneOS,iPhoneSimulator,WatchOS,WatchSimulator,AppleTVOS,AppleTVSimulator,XROS,XRSimulator"
BUNDLE_MODE="both"
OUT_DIR="dist-sdk"
TAG=""

usage() {
  cat <<'EOF'
Usage: scripts/slim-sdk.sh [options]

Package slimmed Apple platform SDKs (.sdk) for cross-compilation with `mx`
without Xcode IDE bloat, Simulator runtimes, manpages, DriverKit, or Kernel headers.

Options:
  --xcode <Xcode.app>                  Path to Xcode.app bundle (mutually exclusive with --sdk-dir)
  --sdk-dir <dir>                      Directory containing *.sdk folders (mutually exclusive with --xcode)
  --platforms <csv>                    Comma-separated platform prefixes or "all"
                                       [default: MacOSX,iPhoneOS,iPhoneSimulator,WatchOS,WatchSimulator,AppleTVOS,AppleTVSimulator,XROS,XRSimulator]
  --bundle-mode <both|per-platform|combined>
                                       Output archive layout [default: both]
  --out <dir>                          Output directory [default: dist-sdk]
  --tag <tag>                          Optional release tag included in combined archive name & manifest
  -h, --help                           Show this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --xcode)
      XCODE_APP="$2"
      shift 2
      ;;
    --sdk-dir)
      SDK_DIR="$2"
      shift 2
      ;;
    --platforms)
      PLATFORMS="$2"
      shift 2
      ;;
    --bundle-mode)
      BUNDLE_MODE="$2"
      shift 2
      ;;
    --out)
      OUT_DIR="$2"
      shift 2
      ;;
    --tag)
      TAG="$2"
      shift 2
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

if { [ -n "$XCODE_APP" ] && [ -n "$SDK_DIR" ]; } || { [ -z "$XCODE_APP" ] && [ -z "$SDK_DIR" ]; }; then
  echo "Error: specify exactly one of --xcode <Xcode.app> or --sdk-dir <dir>" >&2
  exit 1
fi

case "$BUNDLE_MODE" in
  both|per-platform|combined) ;;
  *)
    echo "Error: invalid --bundle-mode '$BUNDLE_MODE' (expected both, per-platform, or combined)" >&2
    exit 1
    ;;
esac

if [ -n "$XCODE_APP" ] && [ ! -d "$XCODE_APP" ]; then
  echo "Error: Xcode bundle not found: $XCODE_APP" >&2
  exit 1
fi
if [ -n "$SDK_DIR" ] && [ ! -d "$SDK_DIR" ]; then
  echo "Error: SDK directory not found: $SDK_DIR" >&2
  exit 1
fi

WORK_BASE="${RUNNER_TEMP:-${PWD}/.sdk-tmp}"
STAGE="$WORK_BASE/slim-sdk-stage-$$"
cleanup() {
  rm -rf "$STAGE"
}
trap cleanup EXIT
mkdir -p "$STAGE" "$OUT_DIR"

resolve_realpath() {
  python3 - "$1" <<'PY'
import os, sys
print(os.path.realpath(sys.argv[1]))
PY
}

STAGED_SDKS=()

if [ -n "$XCODE_APP" ]; then
  PLAT_BASE="$XCODE_APP/Contents/Developer/Platforms"
  if [ "$PLATFORMS" = "all" ]; then
    PLAT_LIST=()
    for pdir in "$PLAT_BASE"/*.platform; do
      [ -d "$pdir" ] || continue
      pname="$(basename "$pdir" .platform)"
      [ "$pname" = "DriverKit" ] && continue
      PLAT_LIST+=("$pname")
    done
  else
    IFS=',' read -ra PLAT_LIST <<< "$PLATFORMS"
  fi

  for raw_plat in "${PLAT_LIST[@]}"; do
    plat="$(printf '%s' "$raw_plat" | xargs)"
    [ -n "$plat" ] || continue
    sdk_link="$PLAT_BASE/${plat}.platform/Developer/SDKs/${plat}.sdk"
    if [ ! -e "$sdk_link" ]; then
      echo "Skipping missing platform SDK: $sdk_link" >&2
      continue
    fi
    real_sdk="$(resolve_realpath "$sdk_link")"
    sdk_name="$(basename "$real_sdk")"
    echo "Staging $plat from $real_sdk -> $STAGE/$sdk_name"
    cp -R "$real_sdk" "$STAGE/$sdk_name"
    STAGED_SDKS+=("$sdk_name")
  done
else
  IFS=',' read -ra PLAT_LIST <<< "$PLATFORMS"
  while IFS= read -r -d '' found_sdk; do
    real_sdk="$(resolve_realpath "$found_sdk")"
    sdk_name="$(basename "$real_sdk")"
    if [ "$PLATFORMS" != "all" ]; then
      matched=0
      for raw_plat in "${PLAT_LIST[@]}"; do
        plat="$(printf '%s' "$raw_plat" | xargs)"
        [ -n "$plat" ] || continue
        case "$sdk_name" in
          "${plat}"*.sdk) matched=1; break ;;
        esac
      done
      [ "$matched" -eq 1 ] || continue
    fi
    if [ -e "$STAGE/$sdk_name" ]; then
      continue
    fi
    echo "Staging $sdk_name from $real_sdk -> $STAGE/$sdk_name"
    cp -R "$real_sdk" "$STAGE/$sdk_name"
    STAGED_SDKS+=("$sdk_name")
  done < <(find "$SDK_DIR" -maxdepth 4 -type d -name '*.sdk' -print0 | sort -z)
fi

if [ "${#STAGED_SDKS[@]}" -eq 0 ]; then
  echo "Error: no matching .sdk directories found for platforms='$PLATFORMS'" >&2
  exit 1
fi

# Strip bulk non-cross-link assets & AppleDouble files, then verify each staged SDK
for sdk_name in "${STAGED_SDKS[@]}"; do
  sdir="$STAGE/$sdk_name"
  rm -rf \
    "$sdir/usr/share/man" \
    "$sdir/usr/share/doc" \
    "$sdir/System/Library/Frameworks/Kernel.framework" \
    "$sdir"/System/Library/Frameworks/DriverKit* \
    "$sdir/System/Library/Kernels" \
    "$sdir/usr/local/share/man"
  find "$sdir" -name '._*' -delete 2>/dev/null || true

  if [ ! -f "$sdir/SDKSettings.json" ] && [ ! -f "$sdir/SDKSettings.plist" ]; then
    echo "Error: $sdk_name missing SDKSettings.json / SDKSettings.plist" >&2
    exit 1
  fi
  if [ ! -d "$sdir/usr/include" ]; then
    echo "Error: $sdk_name missing usr/include" >&2
    exit 1
  fi
  tbd_count="$(find "$sdir" -type f -name '*.tbd' | wc -l | tr -d ' ')"
  if [ "${tbd_count:-0}" -eq 0 ]; then
    echo "Error: $sdk_name contains 0 .tbd stub files" >&2
    exit 1
  fi
  echo "Verified $sdk_name ($tbd_count .tbd files)"
done

# Normalize Xcode 27+ Beta arm64e.x1-* TBD target triples for LLVM ld64.lld compatibility
python3 - "$STAGE" <<'PY'
import json, os, re, sys

stage = sys.argv[1]
replacements = {
    "arm64e.x1-macos": "arm64-macos",
    "arm64e.x1-maccatalyst": "arm64-maccatalyst",
    "arm64e.x1-ios-simulator": "arm64-ios-simulator",
    "arm64e.x1-ios": "arm64-ios",
    "arm64e.x1-tvos-simulator": "arm64-tvos-simulator",
    "arm64e.x1-tvos": "arm64-tvos",
    "arm64e.x1-watchos-simulator": "arm64-watchos-simulator",
    "arm64e.x1-watchos": "arm64-watchos",
    "arm64e.x1-xros-simulator": "arm64-xros-simulator",
    "arm64e.x1-xros": "arm64-xros",
}

def replace_x1(text: str) -> str:
    for old, new in replacements.items():
        text = text.replace(old, new)
    return text

def dedup_tokens(tokens):
    seen = []
    for tok in tokens:
        if tok and tok not in seen:
            seen.append(tok)
    return seen

normalized_files = 0
for root, _, files in os.walk(stage):
    for fn in files:
        if not fn.endswith(".tbd"):
            continue
        path = os.path.join(root, fn)
        if os.path.islink(path):
            continue
        with open(path, "rb") as fh:
            raw = fh.read()
        if b"\x00" in raw or b"arm64e.x1" not in raw:
            continue
        orig = raw.decode("utf-8", errors="ignore")
        updated = replace_x1(orig)

        stripped = updated.lstrip()
        if stripped.startswith("{"):
            try:
                doc = json.loads(updated)
                if isinstance(doc, dict) and isinstance(doc.get("tapi_tbd_version"), int):
                    def dedup_json(obj):
                        if isinstance(obj, dict):
                            ti = obj.get("target_info")
                            if isinstance(ti, list):
                                seen_ti = set()
                                out_ti = []
                                for item in ti:
                                    if isinstance(item, dict):
                                        key = (item.get("target"), item.get("min_deployment"))
                                    else:
                                        key = repr(item)
                                    if key not in seen_ti:
                                        seen_ti.add(key)
                                        out_ti.append(item)
                                obj["target_info"] = out_ti
                            for v in obj.values():
                                dedup_json(v)
                        elif isinstance(obj, list):
                            for v in obj:
                                dedup_json(v)
                    dedup_json(doc)
                    updated = json.dumps(doc, indent=2) + "\n"
            except Exception:
                pass
        else:
            def dedup_inline_bracket(m):
                pre, body, post = m.group(1), m.group(2), m.group(3)
                toks = dedup_tokens([t.strip() for t in body.split(",")])
                return f"{pre}[ {', '.join(toks)} ]{post}"

            updated = re.sub(
                r"(targets\s*:\s*)\[([^\]]*)\](\s*)",
                dedup_inline_bracket,
                updated,
            )

        if updated != orig:
            with open(path, "w", encoding="utf-8") as fh:
                fh.write(updated)
            normalized_files += 1

print(f"TBD normalization complete ({normalized_files} file(s) updated)")
PY

CREATED_ARCHIVES=()

if [ "$BUNDLE_MODE" = "per-platform" ] || [ "$BUNDLE_MODE" = "both" ]; then
  for sdk_name in "${STAGED_SDKS[@]}"; do
    out_tar="$OUT_DIR/${sdk_name}.tar.gz"
    echo "Packing $out_tar ..."
    COPYFILE_DISABLE=1 tar -C "$STAGE" -czf "$out_tar" "$sdk_name"
    CREATED_ARCHIVES+=("${sdk_name}.tar.gz")
  done
fi

if [ "$BUNDLE_MODE" = "combined" ] || [ "$BUNDLE_MODE" = "both" ]; then
  if [ -n "$TAG" ]; then
    combined_name="apple-sdks-${TAG}-slim.tar.gz"
  else
    combined_name="apple-sdks-slim.tar.gz"
  fi
  out_tar="$OUT_DIR/$combined_name"
  echo "Packing combined archive $out_tar (${STAGED_SDKS[*]}) ..."
  COPYFILE_DISABLE=1 tar -C "$STAGE" -czf "$out_tar" "${STAGED_SDKS[@]}"
  CREATED_ARCHIVES+=("$combined_name")
fi

# Read Xcode metadata if available
XCODE_VERSION=""
XCODE_BUILD=""
if [ -n "$XCODE_APP" ] && [ -x /usr/libexec/PlistBuddy ]; then
  XCODE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$XCODE_APP/Contents/Info.plist" 2>/dev/null || true)"
  XCODE_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :ProductBuildVersion' "$XCODE_APP/Contents/version.plist" 2>/dev/null || true)"
fi

# Generate SHA256SUMS.txt & sdk-manifest.json
(
  cd "$OUT_DIR"
  rm -f SHA256SUMS.txt sdk-manifest.json
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${CREATED_ARCHIVES[@]}" > SHA256SUMS.txt
  else
    sha256sum "${CREATED_ARCHIVES[@]}" > SHA256SUMS.txt
  fi
)

python3 - "$OUT_DIR" "$TAG" "$XCODE_VERSION" "$XCODE_BUILD" "${RUNNER_OS:-$(uname -s)}" "${STAGED_SDKS[*]}" "${CREATED_ARCHIVES[*]}" <<'PY'
import json, os, sys

out_dir, tag, xcode_ver, xcode_build, runner_os, sdks_str, archives_str = sys.argv[1:8]
sdks = [s for s in sdks_str.split() if s]
archives = [a for a in archives_str.split() if a]

sums = {}
with open(os.path.join(out_dir, "SHA256SUMS.txt"), "r", encoding="utf-8") as fh:
    for line in fh:
        parts = line.strip().split()
        if len(parts) >= 2:
            sums[parts[1].lstrip("*")] = parts[0]

items = []
for arch in archives:
    full = os.path.join(out_dir, arch)
    included = sdks if arch.startswith("apple-sdks-") else [arch[:-len(".tar.gz")]]
    items.append({
        "file": arch,
        "size_bytes": os.path.getsize(full),
        "sha256": sums.get(arch, ""),
        "sdks": included,
    })

manifest = {
    "tag": tag,
    "xcode_version": xcode_ver,
    "xcode_build": xcode_build,
    "runner_os": runner_os,
    "sdks": sdks,
    "archives": items,
}
with open(os.path.join(out_dir, "sdk-manifest.json"), "w", encoding="utf-8") as fh:
    json.dump(manifest, fh, indent=2)
    fh.write("\n")

print("Generated sdk-manifest.json:")
print(json.dumps(manifest, indent=2))
PY
