# opraying/xtool — Consumer Guide

## Overview

`opraying/xtool` (CLI binary: **`mx`**) is a cross-platform native build, packaging, signing, and device deployment toolchain for MoonBit (`opraying/ui-native`, `opraying/verx`) and Holt applications. It can be consumed both as a CLI (standalone `mx` release binary or `moon install opraying/xtool`) and as a native MoonBit library (`opraying/xtool/Xtool`, `opraying/xtool/Xml`, `opraying/xtool/Plist`, `opraying/xtool/Axml`, `opraying/xtool/Desktop`).

## Packages

- `opraying/xtool` (`native`): `mx` CLI entrypoint (`moonbitlang/core/argparse` + `stderr` logger) and fast `argv[0]` `cc`/`ar`/`ranlib` shim dispatch.
- `opraying/xtool/Xtool` (`native`): Programmatic MoonBit facade (`version()`, `XtoolContext::load`, `build`, `pack`, `pack_macos_universal`, `check`, `inspect_artifact`, `sign_apple`, `notarize_apple`, `sign_windows`, `inject_holt`, `doctor`, `devices`, `sdks`, `symbolize`, `generate_cap_scope`).
- `opraying/xtool/Xml` (`native`): Standalone pure-MoonBit W3C XML 1.0 parser, typed DOM AST & deterministic serializer.
- `opraying/xtool/Plist` (`native`): Standalone pure-MoonBit Apple XML & Binary (`bplist00`) Property List parser, `.mobileprovision` CMS parser, typed `PlistValue` AST, deep-merge & serializer.
- `opraying/xtool/Axml` (`native`): Standalone pure-MoonBit Android Binary XML (`AXML`) & `resources.arsc` parser, encoder, and APK manifest inspector.
- `opraying/xtool/Desktop` (`native`): Standalone pure-MoonBit freedesktop.org `.desktop` entry parser, AST & deterministic serializer.
- `opraying/xtool/Manifest` (`native`): Strict `mx.jsonc` (+ legacy `mx.toml`) parser, `variant.<name>` overlays, `app.channel`, capability scope mapping, and `cap-gen`.
- `opraying/xtool/Build` & `opraying/xtool/Shim` (`native`): `MOON_WORK` integration, per-triple `_build/xtool/<triple>` isolation, unified `MOON_CC`/`ar` shim, reproducible Release flags, and inner `ccache`.
- `opraying/xtool/Pack` (`native`): Zero-Docker pure-Rust packagers for `.app`/`.dmg` (`apple-dmg`)/`.pkg` (XAR+`BOMStore`+CPIO)/`macos-universal` (`UniversalBinaryBuilder`)/`.ipa`, 16 KiB-aligned `.apk` & zero-Gradle `.aab` (including custom `AndroidManifest.xml` XML AST merging and `android-universal` multi-ABI bundles), `.deb`/`.rpm`/`.AppImage`/`.tar.gz`, `.zip`/Deflate `.msix` (including WinUI 3 `self-contained`, `framework`, and `framework-bootstrap` layouts), `web`/`workerd`/`node`/`bun`/`hermes`/`tsn` via embedded Oxc+Rolldown, and app icon generation.
- `opraying/xtool/Sign` (`native`): Cross-platform Apple inside-out Mach-O/`.app`/`.dmg`/`.pkg` signing (`apple-codesign` / Keychain), pure-Rust Apple Notary v2 + `Stapler` (with `AuthKey_*.p8` discovery & macOS `notarytool` `--keychain-profile` fallback), Windows Authenticode (`signtool`/`osslsigncode`/HSM + `0600` passfile + TSA failover), Linux GPG (`dpkg-sig`/`debsigs`/`rpmsign`/`.asc`), and Android `apksigner`/`jarsigner` (`MX_ANDROID_KEYSTORE`).
- `opraying/xtool/Holt` (`native`): `HOLTHBC1` 16 KiB trailer codec and prebuilt shell injector.
- `opraying/xtool/Sdk`, `opraying/xtool/Devices`, `opraying/xtool/Doctor`, `opraying/xtool/Dev`, `opraying/xtool/Symbolize` (`native`): SDK acquisition (`winappsdk`, `xwin`, `Xcode.xip`, Linux stubs), device discovery, host diagnostics, watch loop, and symbolization.
- `opraying/xtool/CoreFfi` (`native`): Safe C11 FFI bindings over the `xtool_core` static archive.

## Prebuilt Native Core (`scripts/prebuild.mbtx`)

Consumers do **not** need a Rust toolchain. `scripts/prebuild.mbtx` is pure MoonBit and resolves `xtool_core` for `opraying/xtool/CoreFfi` automatically:

1. `MBT_XTOOL_CORE_LIB`: Explicit path to a local `libxtool_core.a` or `xtool_core.lib`.
2. Source checkout fast-path: `rust/xtool_core/target/.../release/` when developing inside the git repository.
3. Cache & release download: Reads `scripts/core-manifest.json`, caches verified archives under `~/.cache/mbt-xtool/core/<core_tag>/<target>/`, and downloads with SHA-256 verification via `curl` when missing.
   - Override download mirror with `MBT_XTOOL_CORE_BASE_URL`.
   - Disable network downloads with `MBT_XTOOL_PREBUILD_OFFLINE=1` (e.g., offline `moon check`).

## Usage Example

```moonbit
let ctx = @Xtool.XtoolContext::load(project_dir=".")
let target = @Shim.TargetTriple::parse("macos-arm64")
let built = ctx.build(target, release=true)
let packed = ctx.pack(target, format="app", release=true)
println(built.binary_path)
println(packed.artifact_path)
```

## Consumer Invariants

- **Native-only module**: Set `preferred_target = "native"` or isolate native build scripts from JS/Wasm targets.
- **Windows MSVC**: MoonBit's native Windows runtime requires MSVC (`cl.exe` + Windows SDK) and `+crt-static` `xtool_core.lib`.
- **Per-target isolation**: Outputs are isolated under `dist/<target>/` and `_build/xtool/<target>/` so multi-target builds never overwrite each other.
