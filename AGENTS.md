# mbt-xtool (`mx`)

Cross-platform native build, packaging, signing, and deployment CLI (`opraying/xtool`) for MoonBit (`ui-native`, `verx`) and Holt applications.

## Layout

| Path | Role |
| :--- | :--- |
| `main.mbt`, `Cli/`, `moon.pkg` | `mx` CLI entrypoint & public programmatic `opraying/xtool/Cli` dispatcher (`dispatch`, `run_argv`, `run_main`, `known_subcommands`), `stderr`-only structured logger, and fast `argv[0]` `cc`/`ar`/`ranlib` shim dispatcher |
| `Xml/` | Standalone pure-MoonBit W3C XML 1.0 parser, typed DOM AST, character/name validator & deterministic serializer |
| `Plist/` | Standalone pure-MoonBit Apple XML & Binary (`bplist00`) Property List parser, `.mobileprovision` CMS inspector, typed `PlistValue` AST, deep-merge, Base64/CFDate & bounded decoder |
| `Axml/` | Standalone pure-MoonBit Android Binary XML (`AXML`) & `resources.arsc` parser, encoder, and compiled APK manifest inspector |
| `Desktop/` | Standalone pure-MoonBit freedesktop.org `.desktop` entry parser, AST & deterministic serializer |
| `Manifest/` | Strict `mx.jsonc` (+ legacy `mx.toml`) parser, JSON Schema (`schemas/mx.schema.json`), unknown-key rejection, `variant.<name>` overlays, `app.channel` (`direct`/`store`), `web`/`js` runtime config, `capabilities` OS mapper & `cap-gen` |
| `Doctor/` | Host, `MOON_WORK`, Apple (incl. cross-host `DARWIN_SYSROOT` + `clang`/`lld`), Android/Linux/Windows/JS (`oxc-rolldown`, `node`, `bun`, `workerd`, `wrangler`, `hermes`, `hermesc`, `tsn`) toolchain probes & 16-target `BUILD`/`PACK`/`RUN` readiness matrix (`--json`) |
| `Devices/` | Unified target discovery (`adb devices`, `xcrun simctl`/`devicectl`, `usbmuxd`, desktop, web) |
| `Sdk/` | Cross-platform SDK probes & installers (`Xcode.xip` extractor, `xwin`, `winappsdk`, `linux-stubs`) |
| `Shim/` | Unified `MOON_CC`/`ar` shim driver, target triple table, inner `ccache` wrapper, reproducible Release flags & flag sanitizer |
| `Build/` | `MOON_WORK` discovery, `_build/xtool/<triple>` isolation, cross-arch host guards, `OBJC2_SDKROOT`/iOS/Android shims, and `moon` build orchestration |
| `Pack/` | AST-backed zero-Docker pure-Rust packagers (`.app`/`.dmg` (`apple-dmg`)/`.pkg` (XAR+`BOMStore`+CPIO)/`macos-universal` (`UniversalBinaryBuilder`)/`.ipa` with `UIApplicationSceneManifest`, 16KB `.apk` & zero-Gradle `.aab` with custom `AndroidManifest.xml` AST merge & `android-universal` multi-ABI, `.deb`/`.rpm`/`.AppImage`/`.tar.gz` with ELF `DT_NEEDED`/`GLIBC_*` checks, `.zip`/Deflate `.msix` + WinUI 3, `web`/`workerd`/`node`/`bun`/`hermes`/`tsn` via embedded Oxc+Rolldown, PNG→icons) |
| `Sign/` | Cross-platform Apple inside-out Mach-O/`.app`/`.dmg`/`.pkg` signing (`apple-codesign` + `xattr -cr`), pure-Rust Apple Notary v2 ES256 JWT + AWS SigV4 S3 + `Stapler` (with `AuthKey_*.p8` discovery & macOS `notarytool` fallback), Windows Authenticode (`signtool`/`osslsigncode`/HSM + `0600` passfile + TSA failover), Linux GPG (`dpkg-sig`/`debsigs`/`rpmsign`/`.asc`), Android `apksigner`/`jarsigner` |
| `Symbolize/` | Crash log parser (Android/Linux/Apple/Windows PE+PDB) & batch `llvm-symbolizer`/`atos` multi-module stem & relative-address resolution |
| `Xtool/` | Programmatic MoonBit library facade (`XtoolContext`, `check`, `inspect_artifact`, token-isolated `.universal-stage-*` `pack_macos_universal` w/ symbol preservation, `pack_android_universal`, `notarize_apple`, `sign_windows`, `PackSummary`, JSON formatters) for source consumers |
| `Holt/` | Model-B `HOLTHBC1` 16 KiB trailer codec (`trailer.mbt`) & prebuilt shell injector (`inject_shell`) |
| `Dev/` | Incremental directory watch snapshot, diff & `GuestOnly`/`NativeRebuild`/`ManifestChanged` classifier (paired with `mx dev` live auto-restart) |
| `CoreFfi/` | Safe `#borrow` C11 glue and typed MoonBit bindings over `libxtool_core.a` |
| `rust/xtool_core/` | Rust `staticlib` (`libxtool_core.a`) for embedded Oxc `0.162.0` + Rolldown `1.5.0` JS optimizer/bundler (`src/js/`), pure-Rust Apple `.dmg`/`.pkg`/`lipo`/Notary v2/`Stapler` (`apple_pack.rs`, `apple_sign.rs`), ZIP/16KB, `.deb`, `.rpm`, `.AppImage`, Deflate `.msix`, PE `.rsrc` (`pe_manifest.rs`), `winappsdk` (`winappsdk.rs`), icons, `xip` (with Xcode 27+ `.tbd` normalization), `xwin`, `usbmuxd` |
| `scripts/build-core.sh` | Builds `rust/xtool_core/target/release/libxtool_core.a` |

## Invariants

- **Self-build & test**: Build Rust core first via `./scripts/build-core.sh`, then run `MOON_WORK=off moon check --deny-warn --target native` and `MOON_WORK=off moon test --target native`.
- **Single-process checking**: Always run whole-module `moon check --deny-warn --target native` (never per-package loops).
- **C FFI safety**: Every `extern "C"` GC parameter uses `#borrow(...)` or `#owned(...)`; `CoreFfi/ffi.c` validates `NULL` and `Moonbit_array_length(...)` before calling Rust and frees Rust heap buffers immediately. Never leak raw pointers into public `.mbti`.
- **No machine-local paths or SDK redistribution**: Never commit `/Users/...` paths or proprietary Apple/Microsoft/Google SDK binaries.
- **Inner `ccache` rule**: Never wrap the `cc` shim externally with `ccache`; expand `--target` and `--sysroot` inside `Shim` before invoking `ccache` on `-c` calls only.

## Forced Recipes

| # | Situation | Command (from repo root) | Forbidden substitutes |
| --- | --- | --- | --- |
| R1 | Rebuild Rust core after `rust/xtool_core` edit | `./scripts/build-core.sh` then `MOON_WORK=off moon check --deny-warn --target native` | leaving stale `target/<triple>/release/libxtool_core.a` |
| R3 | Whole-module 0-warning check | `MOON_WORK=off moon check --deny-warn --target native` | per-package `moon check` loop |
| R4 | Full unit & integration test suite | `MOON_WORK=off moon test --target native` | skipping `cargo test` after Rust edits |
| R6 | Release CLI binary | `MOON_WORK=off moon build --release --target native .` | shipping unstripped debug binary |

## Guardrails

- **Write-if-changed & `.mbti` sync**: Run `MOON_WORK=off moon info` and `MOON_WORK=off moon fmt --check` before committing; keep public `.mbti` additive unless a breaking change is intentional.
- **Core manifest sync**: After cutting a `core-v*` release, run `./scripts/local-release-core.sh --sync-from-release <tag>` and `--verify-manifest`.

## Workspace & Temporary Files

- **Shared workspace**: Use `MOON_WORK=off` when developing/testing `mbt-xtool` itself; `mbt-xtool` discovers active `MOON_WORK` for target apps and isolates per-triple outputs under `<workspace>/_build/xtool/<triple>` without unsetting `MOON_REGISTRY_API`.
- **Temp files (`scratchpad/`)**: Put all agent temporary files, logs, and e2e test outputs in `scratchpad/` (gitignored & `.moonignore`d) — never `/tmp`, `$TMPDIR`, or `$HOME`.
- **Ephemeral workspaces (exception, must expire)**: A non-core workspace is allowed ONLY for an isolated branch override, a custom member subset absent from core, or parallel-session isolation. It MUST be named with task + date (`$HOME/.cache/mbt/workspaces/<task>-<MMDD>` or `scratchpad/<task>-ws-<MMDD>`) and MUST be deleted at task end. Backstop collector: `mbt-workspace ws gc --clean` (default expiry 48h; `core` and `proofs/` are never collected). Unnamed or undated workspaces are garbage by definition.
- **Task-end cleanup contract (proof-only retention)**: A task is NOT done until cleanup runs. Delete every build workspace/directory you created (cache workspaces, trial `*-ws` dirs, in-repo `_build/`, introduced `node_modules/`/`target/`), then run `mbt-workspace ws hygiene --clean`. Retain ONLY acceptance/handoff proof under `scratchpad/proofs/<MMDD>-<task>/`: screenshots of finished pages, trimmed logs for failures/blockers, and a short report — enough for a human to verify the result and continue the work. Limits per proof dir: at most 20 files and 100 MB total (one representative screenshot per page; tail logs and redact secrets). Everything else left in `scratchpad/` becomes garbage. The final reply MUST carry a cleanup line — `Cleanup: deleted <dirs>; proofs retained at <path> (<n> files, <size>)` — no cleanup line means the task is incomplete.

## Development & Release Workflow

- **Daily loop**: `./scripts/build-core.sh` → `MOON_WORK=off moon check --deny-warn --target native` → `MOON_WORK=off moon test --target native` → `MOON_WORK=off moon build --release --target native .` → `moon info` → `moon fmt --check`.
- **No manual versioning**: Follow Conventional Commits (`feat:`, `fix:`, `feat!:`/`BREAKING CHANGE:`, `docs:`/`test:`/`chore:`); releases follow `mbt-workspace` conventions.
