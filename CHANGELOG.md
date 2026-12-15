# Changelog

## [0.1.0] - 2026-12-15

_Milestone xtool-v010: unpublished._

## [0.1.0] - 2026-12-14

- Initial public-source release of `opraying/xtool` (`mbt-xtool` / `mx`) and programmatic library `opraying/xtool/Xtool`.
- Cross-platform `MOON_CC`/`ar`/`ranlib` shim, inner `ccache` integration, and `_build/xtool/<triple>` isolation.
- Zero-Docker packagers for Apple (`.app`/`.ipa` + cross-platform `apple-codesign`), Android (16 KiB page-aligned `.apk`), Linux (`.deb`/`.rpm`/`.AppImage`/`.tar.gz` + `llvm-ifs` stubs), Windows (`.zip`/Deflate `.msix`, pure-Rust PE `.rsrc` manifest merge, WinUI 3 `self-contained`/`framework`/`framework-bootstrap` via `sdk install winappsdk`), and `web`.
- Holt `HOLTHBC1` shell injector (`xtool inject`), watch-classify dev loop (`xtool dev`), crash symbolizer, capability codegen (`xtool cap-gen`), device discovery, and host toolchain diagnostics.
- Pure-MoonBit `scripts/prebuild.mbtx` resolving prebuilt `xtool_core` static archives (`core-v0.1.0`) with SHA-256 verification so registry consumers do not require Rust.

