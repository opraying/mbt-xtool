# Changelog

## [0.6.4] - 2026-12-15

_Changes since `5385fbc817d695039a3a3ee2f6272ba0bb839bb0`_

### Features

- feat: Android manifest AST merge, multi-ABI android-universal, mx dev live auto-restart, and core-v0.2.0 release automation (`d764702`)
- feat(ios): emit zero-config UIApplicationSceneManifest by default (`ce01400`)

### Other Changes

- chore: sync scripts/core-manifest.json to core-v0.2.0 (`15337ac`)

## [0.6.3] - 2026-12-15

_Changes since `8aa19b95df257eb0491b99407e0e33a90434110d`_

### Features

- feat: complete env/keychain cert & key discovery (Apple/Android/Windows) and update cross-compile matrix docs (`0137872`)

## [0.6.2] - 2026-12-15

_Changes since `85f8030a48c226fe1133c38451c87f476f9d46d6`_

### Bug Fixes

- fix: complete R2 audit hardening (Apple signing/symlinks/notarize, symbolize, unique tokens, Holt arch, Android ELF, RPM requires) (`36cd571`)

## [0.6.1] - 2026-12-15

_Changes since `be9a6859b2996a4d6bdbc13d0dd9f4ba8c8a2f89`_

### Bug Fixes

- fix: harden signing, universal lipo/codesign, AAB 16KB config, concurrency, symbolizer, and CLI JSON (`0d940e3`)

## [0.6.0] - 2026-12-15

_Changes since `0875eb900cf7b341e12fd454ed6a456922362ee2`_

### Features

- feat!: add sidecar build.log, full SHA-256, per-stage timings, strip/icon/ccache caching, and parallel execution (`794eb35`)

## [0.5.0] - 2026-12-15

_Changes since `a3214a628ef84d3fa6b0b1fe6a5085cc537217d7`_

### Features

- feat!: unified CLI UX with progress/colors/child-capture, iOS devicectl + mobileprovision, Linux AppImage runtime + GPG sign, and Windows PDB symbolize (`f70e34c`)

## [0.4.1] - 2026-12-15

_Changes since `7b3c024fcb034c22f116ba4ad6172efbc7472bf6`_

### Features

- feat: add zero-Gradle Android AAB packager, macOS PKG & universal support, and updated docs (`f806837`)

## [0.4.0] - 2026-12-15

_Changes since `056906f24ffdd6bc487c89921db1cf06f84f004c`_

### Features

- feat!: add Apple notarize/dmg/universal/inside-out signing, Windows Authenticode, build variants, store compliance, and full repro flags (`9bcc908`)

## [0.3.4] - 2026-12-15

_Changes since `bd8342b888129e95c90fdf15911b6a47e264024d`_

### Features

- feat: add stderr/TTY CLI logger, mx doctor target matrix, mobileprovision parser, repro flags, xattr clear, and install scripts (`9ff5301`)

## [0.3.3] - 2026-12-15

_Changes since `0bd12e8d7ee8e686751455f17327d04d85eb6536`_

### Features

- feat(cli): migrate mx CLI to official moonbitlang/core/argparse and structured CliLogger (`ad68f64`)

## [0.3.2] - 2026-12-15

_Changes since `0b7aa49a2efe1e1bb5fe6bad62e57c57aecac82c`_

### Features

- feat: add mx inspect, unify mx CLI output, restore Axml English docs, harden tolerance, and strip release binaries (`a213868`)

## [0.3.1] - 2026-12-15

_Changes since `a1a6c1f2b2ae27dacf14219981208c9b64d124bf`_

### Features

- feat: integrate bplist00 binary Plist, Android Axml/ARSC, W3C XML 1.0 checks, and unify min OS defaults (`bcdf71a`)

## [0.3.0] - 2026-12-15

_Changes since `394fbd1165220ae9f9d0fb9147891b2677c62d0e`_

### Features

- feat!: rename CLI to mx, add Xml/Plist/Desktop AST packages, mx check, and 5-platform hardening (`04fb1ee`)

## [0.2.0] - 2026-12-15

_Changes since `ba7710e42aa78fc0da2b790bed9012282e04e237`_

### Features

- feat!: add --size/strip/dSYM profiles, Android foreign_library/MbtActivity linking, Linux -lunwind, and run -- args (`47674c1`)

### Other Changes

- ci(release): cross-compile macos-x86_64 on macos-15 runner (`3d78bf5`)

## [0.1.0] - 2026-12-15

_Milestone xtool-v010: unpublished._

## [0.1.0] - 2026-12-14

- Initial public-source release of `opraying/xtool` (`mbt-xtool` / `mx`) and programmatic library `opraying/xtool/Xtool`.
- Cross-platform `MOON_CC`/`ar`/`ranlib` shim, inner `ccache` integration, and `_build/xtool/<triple>` isolation.
- Zero-Docker packagers for Apple (`.app`/`.ipa` + cross-platform `apple-codesign`), Android (16 KiB page-aligned `.apk`), Linux (`.deb`/`.rpm`/`.AppImage`/`.tar.gz` + `llvm-ifs` stubs), Windows (`.zip`/Deflate `.msix`, pure-Rust PE `.rsrc` manifest merge, WinUI 3 `self-contained`/`framework`/`framework-bootstrap` via `sdk install winappsdk`), and `web`.
- Holt `HOLTHBC1` shell injector (`xtool inject`), watch-classify dev loop (`xtool dev`), crash symbolizer, capability codegen (`xtool cap-gen`), device discovery, and host toolchain diagnostics.
- Pure-MoonBit `scripts/prebuild.mbtx` resolving prebuilt `xtool_core` static archives (`core-v0.1.0`) with SHA-256 verification so registry consumers do not require Rust.















