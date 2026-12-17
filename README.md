# mx (`opraying/xtool`)

A unified, cross-platform native build, packaging, signing, and deployment toolchain for MoonBit (`opraying/ui-native`, `opraying/verx`) and Holt applications.

Inspired by [`xtool-org/xtool`](https://github.com/xtool-org/xtool) and extended to cover **macOS, iOS, Android, Linux (GTK4), Windows (WinUI 3), and 6 JS/Web runtimes (`web`, `workerd`, `node`, `bun`, `hermes`, `tsn`)** with embedded **Oxc `0.162.0` + Rolldown `1.5.0`** from any desktop host without generating Xcode, Gradle, or external JS bundler boilerplate.

## Installation

```bash
# macOS / Linux (SHA-256 verified GitHub Release installer)
curl -fsSL https://raw.githubusercontent.com/opraying/mbt-xtool/main/scripts/install.sh | sh

# Windows PowerShell
irm https://raw.githubusercontent.com/opraying/mbt-xtool/main/scripts/install.ps1 | iex
```

## Quick Start

```bash
# 1. Create a cross-platform MoonBit app with mx.jsonc (+ $schema autocomplete)
mx new my-app --name "My App" --id com.example.myapp
cd my-app

# 2. Verify host toolchains & target readiness (10 native triples + 6 JS/Web runtimes)
mx doctor

# 3. Pre-flight check & build/pack (e.g. Web, macOS, Linux, Windows, Android)
mx check
mx pack -t web,linux-x86_64,windows-x86_64 --release

# 4. In-memory artifact inspection (.app/.dmg/.pkg/.ipa/.apk/.aab/.zip/.msix/.deb/.rpm/.AppImage/.tar.gz/PE/Mach-O/ELF)
mx inspect dist/windows-x86_64/*.zip --json
```

> Cross-compiling Windows targets from Linux/macOS? `mx sdk install windows --accept-ms-license` installs the MSVC CRT / Windows SDK (`xwin`) and automatically normalizes header/library casing (`Mswsock.h`, `Bcrypt.lib`, etc.), while `mx sdk install winappsdk --version 1.8 --arch x64 --accept-ms-license` installs WinUI 3 runtime assets. `mx build` and `mx pack` also re-apply `xwin` sysroot normalization automatically.

## Commands

```bash
# Inspect host toolchains, BUILD/PACK/RUN readiness matrix (10 native triples + 6 JS/Web runtimes; 12 native targets incl. universal), Keychain identities, and connected devices
mx doctor [--target <triple|js>] [--json]
mx devices [--json]

# Pre-flight & post-pack audit (incl. store channel compliance), plus in-memory artifact inspection
mx check [--manifest <mx.jsonc>] [--variant <name>] [--out <dist_dir>] [--target <triple>] [--json]
mx inspect <path> [--to-xml <out> | --to-binary <out>] [--json]

# Inspect or install cross-platform SDKs/sysroots
mx sdk list [--json]
mx sdk install linux-stubs --mbt-linux <dir> [--arch x86_64|aarch64]
mx sdk install appimage-runtime [--arch x86_64|aarch64]
mx sdk install windows --accept-ms-license [--arch x86_64]
mx sdk install winappsdk [--version 1.8] [--arch x64|arm64] --accept-ms-license
mx sdk extract-xcode <Xcode.xip> [--slim|--full]

# Scaffold a new cross-platform MoonBit app with mx.jsonc
mx new <dir> [--name <Name>] [--id <com.example.app>]

# Cross-compile, pack (.app/.dmg/.pkg/macos-universal, .ipa, .apk/.aab/android-universal, .deb/.rpm/.AppImage/.tar.gz, .zip/.msix, web/workerd/node/bun/hermes/tsn)
mx build -t <target[,target...]> [--variant <name>] [--release] [--size] [--json]
mx pack -t <target[,target...]> [-f <fmt>] [--variant <name>] [--release] [--size] [--json]
mx pack -t macos-universal [-f app|dmg|pkg] [--release] [--json]
mx pack -t android-universal [-f aab|apk] [--release] [--json]
mx pack -t web,workerd,node,bun,hermes [--release] [--json]

# Sign, notarize (Apple), Authenticode-sign (Windows), GPG-sign (Linux), inject Holt shell, watch, run, symbolize & cap-gen
mx sign <artifact> [--verify] [--p12 <file>] [--entitlements <plist>]
mx sign <artifact> --notarize [--keychain-profile <p> | --notary-key-id <id> --notary-issuer <uuid>]
mx sign <artifact> --win [--p12 <cert.pfx> | --cert-sha1 <thumbprint>] [--tsa <url>]
mx sign <artifact> --gpg [--gpg-key <id>] [--detached]
mx inject --shell <bin> --target <macos|ios|linux-arm64|windows-arm64|android-arm64|...> --name <N> --id <ID> --boot <boot.json> [--jsbundle <file>] [--addon <src:name>] [--embed-trailer] [--winappsdk-dir <dir>] [--winappsdk-mode self-contained|framework|framework-bootstrap] [--winappsdk-profile ui|full] [--json]
mx dev -t <target> [-d <device_id>] [--variant <name>] [--poll-ms <ms>] [--no-run] [--once]
mx run -t <target> [-d <device_id>] [--variant <name>] [--release] [-- <app-args...>]
mx symbolize <crash.log> --binary <path> [--json]
mx cap-gen [--manifest <mx.jsonc>] [--variant <name>] [--out <caps_gen.mbt>]
mx version
```

## Signing & Credentials Environment Variables

Secrets are always preferred via environment variables or system keychains/stores (never leaked to child `argv` or error logs):

- **Apple signing & `.pkg`**: `MX_APPLE_SIGN_IDENTITY`, `MX_APPLE_P12`, `MX_APPLE_P12_PASSWORD`, `MX_APPLE_CERT_PEM`, `MX_APPLE_KEY_PEM`, `MX_APPLE_MOBILEPROVISION`, plus dedicated `.pkg` installer credentials `MX_APPLE_INSTALLER_SIGN_IDENTITY`, `MX_APPLE_INSTALLER_P12`, `MX_APPLE_INSTALLER_P12_PASSWORD`, `MX_APPLE_INSTALLER_CERT_PEM`, `MX_APPLE_INSTALLER_KEY_PEM`
- **Apple notarization**: `MX_NOTARY_PROFILE` or `MX_NOTARY_KEY_ID` + `MX_NOTARY_ISSUER` (+ `MX_NOTARY_KEY`, or auto-discovered `AuthKey_<key_id>.p8` in `~/.appstoreconnect/private_keys/`; also accepts `APP_STORE_CONNECT_*` fallbacks)
- **Android release keystore**: `MX_ANDROID_KEYSTORE`, `MX_ANDROID_KEYSTORE_PASS` (`MX_KEYSTORE_PASSWORD`), `MX_ANDROID_KEY_ALIAS`, `MX_ANDROID_KEY_PASS` (defaults to reusing `~/.android/debug.keystore` for debug builds)
- **Windows Authenticode**: `MX_WINDOWS_SIGN_COMMAND` (HSM `%1`), `MX_WINDOWS_CERT_PATH` (`MX_WINDOWS_PFX`), `MX_WINDOWS_CERT_PASSWORD` (`MX_WINDOWS_PFX_PASSWORD`), `MX_WINDOWS_CERT_SHA1` (Windows Certificate Store)
- **Linux GPG**: `MX_GPG_KEY` (uses system `gpg-agent`)

For the full **3 Hosts × 12 Native Targets** cross-compilation/packaging matrix, credentials specification, and verification ledger, see [`docs/SUPPORT_MATRIX.md`](docs/SUPPORT_MATRIX.md). For the embedded **Oxc + Rolldown** multi-runtime JS/Web pipeline (`web`, `workerd`, `node`, `bun`, `hermes`, `tsn`), MoonBit-JS AST passes, and `[js]` schema, see [`docs/JS_RUNTIMES.md`](docs/JS_RUNTIMES.md).

## GitHub Actions & Automated Releases

`opraying/mbt-xtool` ships composable GitHub Actions primitives for **GitHub Pages Web previews** and **multi-platform GitHub Release artifacts** supporting both **single-Ubuntu cross-build mode** (`ubuntu-24.04` building Web, Linux, Windows, Android, plus macOS/iOS using pure-Rust `.dmg`/`apple-dmg`, `.pkg`/XAR+BOM+CPIO, `macos-universal`, `apple-codesign`, and Notary v2 + `Stapler` with a private `DARWIN_SYSROOT` cache) and **dual-runner fallback** (`ubuntu-24.04` + `macos-15` for zero-secret public demos):

- **`opraying/mbt-xtool/setup`** — Installs MoonBit, `mx` (SHA-256 verified), optional Zig, and cross-compile SDK caches.
- **`opraying/mbt-xtool/changeset`** — Zero-Node Changesets-compatible version & `CHANGELOG.md` release PR automation for `mx.jsonc` (or legacy `mx.toml`) + `moon.mod`.
- **`opraying/mbt-xtool/.github/workflows/release-app.yml`** — Reusable workflow respecting `mx.jsonc` (backed by [`schemas/mx.schema.json`](schemas/mx.schema.json)) as SSOT, running post-pack `mx inspect --json` gates, supporting both zero-secret public demos and Base64/PEM production signing secrets.
- **`templates/darwin-sdk-cache/`** — Ready-to-clone template for creating your own **Private** Darwin SDK cache repository (`.github/workflows/publish-sdk.yml` + `scripts/slim-sdk.sh`): supports zero-Apple-ID extraction from `macos-26`/`macos-15` runners (`source: runner`), optional Apple ID `xcodes` download, or Ubuntu `.xip` slim extraction, enforces a private-repo compliance guard, and pairs with read-only `MX_DARWIN_SDK_TOKEN`.

See [`docs/GITHUB_ACTIONS.md`](docs/GITHUB_ACTIONS.md) for quick-start workflows, full input/secret tables, and troubleshooting.

## Library Usage (`opraying/xtool/*`)

Native MoonBit tools (`mbt-workspace`, custom build drivers) can import `opraying/xtool/Xtool` directly (`XtoolContext::load`, `build`, `pack`, `pack_macos_universal`, `check`, `inspect_artifact`, `generate_cap_scope`, `doctor`, `devices`, `sdks`, `sign_apple`, `notarize_apple`, `sign_windows`, `symbolize`) as well as the standalone config format packages `opraying/xtool/Xml` (W3C XML 1.0), `opraying/xtool/Plist` (XML + Apple binary `bplist00` + `.mobileprovision` CMS), `opraying/xtool/Axml` (Android binary `AndroidManifest.xml` & `resources.arsc`), and `opraying/xtool/Desktop`. Note that `inspect_artifact` inspects `.app`, `.dmg`, `.pkg` (XAR), `.ipa`, `.apk`, `.aab`, `.zip`, `.msix`, `.deb`, `.rpm`, `.AppImage`, `.tar.gz`, PE (`RT_MANIFEST`), ELF, and Mach-O archives in memory without temporary disk extraction. JS-targeted orchestrators (such as `holt/toolchain`) can invoke `mx` via its `--json` CLI flags (diagnostics always write to `stderr`, keeping `stdout` clean for machine output).

## Development

```bash
# macOS / Linux
./scripts/build-core.sh
# Windows PowerShell
# powershell -File scripts/build-core.ps1

MOON_WORK=off moon check --deny-warn --target native
MOON_WORK=off moon test --target native
MOON_WORK=off moon build --release --target native .
```

## License

Apache-2.0
