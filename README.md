# mx (`opraying/xtool`)

A unified, cross-platform native build, packaging, signing, and deployment toolchain for MoonBit (`opraying/ui-native`, `opraying/verx`) and Holt applications.

Inspired by [`xtool-org/xtool`](https://github.com/xtool-org/xtool) and extended to cover **macOS, iOS, Android, Linux (GTK4), Windows (WinUI 3), and Web/Wasm** from any desktop host without generating Xcode or Gradle project boilerplate.

## Installation

```bash
# macOS / Linux (SHA-256 verified GitHub Release installer)
curl -fsSL https://raw.githubusercontent.com/opraying/mbt-xtool/main/scripts/install.sh | sh

# Windows PowerShell
irm https://raw.githubusercontent.com/opraying/mbt-xtool/main/scripts/install.ps1 | iex
```

## Commands

```bash
# Inspect host toolchains, 9-target BUILD/PACK/RUN readiness matrix, and connected devices
mx doctor [--target <triple>] [--json]
mx devices [--json]

# Pre-flight & post-pack audit (incl. store channel compliance), plus universal artifact inspection
mx check [--manifest <mbt-app.toml>] [--variant <name>] [--out <dist_dir>] [--target <triple>] [--json]
mx inspect <path> [--to-xml <out> | --to-binary <out>] [--json]

# Inspect or install cross-platform SDKs/sysroots
mx sdk list [--json]
mx sdk install linux-stubs --mbt-linux <dir> [--arch x86_64|aarch64]
mx sdk install appimage-runtime [--arch x86_64|aarch64]
mx sdk install windows --accept-ms-license [--arch x86_64]
mx sdk install winappsdk [--version 1.8] [--arch x64|arm64] --accept-ms-license
mx sdk extract-xcode <Xcode.xip> [--slim|--full]

# Scaffold a new cross-platform MoonBit app with mbt-app.toml
mx new <dir> [--name <Name>] [--id <com.example.app>]

# Cross-compile, pack (.app/.dmg/.pkg/macos-universal, .ipa, .apk/.aab, .deb/.rpm/.AppImage/.tar.gz, .zip/.msix, web)
mx build -t <target[,target...]> [--variant <name>] [--release] [--size] [--json]
mx pack -t <target[,target...]> [-f <fmt>] [--variant <name>] [--release] [--size] [--json]
mx pack -t macos-universal [-f app|dmg|pkg] [--release] [--json]

# Sign, notarize (Apple), Authenticode-sign (Windows), inject Holt shell, watch, run, symbolize & cap-gen
mx sign <artifact> [--verify] [--p12 <file>] [--entitlements <plist>]
mx sign <artifact> --notarize [--keychain-profile <p> | --apple-id <id> --team-id <t>]
mx sign <artifact> --win [--p12 <cert.pfx>] [--tsa <url>]
mx sign <artifact> --gpg [--gpg-key <id>] [--detached]
mx inject --shell <bin> --target <macos|ios|linux|windows|android> --name <N> --id <ID> --boot <boot.json> [--jsbundle <file>] [--addon <src:name>] [--embed-trailer] [--winappsdk-dir <dir>] [--winappsdk-mode self-contained|framework|framework-bootstrap] [--winappsdk-profile ui|full] [--json]
mx dev -t <target> [--poll-ms <ms>] [--once]
mx run -t <target> [-d <device_id>] [--variant <name>] [--release] [-- <app-args...>]
mx symbolize <crash.log> --binary <path> [--json]
mx cap-gen [--manifest <mbt-app.toml>] [--variant <name>] [--out <caps_gen.mbt>]
mx version
```

For full per-host × per-target build, pack, sign, and deploy support details and verification evidence, see [`docs/SUPPORT_MATRIX.md`](docs/SUPPORT_MATRIX.md).

## Library Usage (`opraying/xtool/*`)

Native MoonBit tools (`mbt-workspace`, custom build drivers) can import `opraying/xtool/Xtool` directly (`XtoolContext::load`, `build`, `pack`, `pack_macos_universal`, `check`, `inspect_artifact`, `generate_cap_scope`, `doctor`, `devices`, `sdks`, `sign_apple`, `notarize_apple`, `sign_windows`, `symbolize`) as well as the standalone config format packages `opraying/xtool/Xml` (W3C XML 1.0), `opraying/xtool/Plist` (XML + Apple binary `bplist00` + `.mobileprovision` CMS), `opraying/xtool/Axml` (Android binary `AndroidManifest.xml` & `resources.arsc`), and `opraying/xtool/Desktop`. JS-targeted orchestrators (such as `holt/toolchain`) can invoke `mx` via its `--json` CLI flags (diagnostics always write to `stderr`, keeping `stdout` clean for machine output).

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
