# mx (`opraying/xtool`)

A unified, cross-platform native build, packaging, signing, and deployment toolchain for MoonBit (`opraying/ui-native`, `opraying/verx`) and Holt applications.

Inspired by [`xtool-org/xtool`](https://github.com/xtool-org/xtool) and extended to cover **macOS, iOS, Android, Linux (GTK4), Windows (WinUI 3), and Web/Wasm** from any desktop host without generating Xcode or Gradle project boilerplate.

## Commands

```bash
# Inspect host toolchains, SDK readiness, and connected devices
mx doctor [--target <triple>] [--json]
mx devices [--json]

# Pre-flight & post-pack audit, plus universal artifact/config inspection & plist conversion
mx check [--manifest <mbt-app.toml>] [--out <dist_dir>] [--target <triple>] [--json]
mx inspect <path> [--to-xml <out> | --to-binary <out>] [--json]

# Inspect or install cross-platform SDKs/sysroots
mx sdk list [--json]
mx sdk install linux-stubs --mbt-linux <dir> [--arch x86_64|aarch64]
mx sdk install windows --accept-ms-license [--arch x86_64]
mx sdk install winappsdk [--version 1.8] [--arch x64|arm64] --accept-ms-license
mx sdk extract-xcode <Xcode.xip> [--slim|--full]

# Scaffold a new cross-platform MoonBit app with mbt-app.toml
mx new <dir> [--name <Name>] [--id <com.example.app>]

# Cross-compile, pack, sign, inject, watch, symbolize & generate capability scopes
mx build -t <target[,target...]> [--release] [--size] [--json]
mx pack -t <target[,target...]> [--format <fmt>] [--release] [--size] [--json]
mx inject --shell <bin> --target <macos|ios|linux|windows|android> --name <N> --id <ID> --boot <boot.json> [--jsbundle <file>] [--addon <src:name>] [--embed-trailer] [--winappsdk-dir <dir>] [--winappsdk-mode self-contained|framework|framework-bootstrap] [--winappsdk-profile ui|full] [--json]
mx dev -t <target> [--poll-ms <ms>] [--once]
mx sign <artifact> [--verify] [--p12 <file>] [--entitlements <plist>]
mx run -t <target> [-d <device_id>] [--release] [-- <app-args...>]
mx symbolize <crash.log> --binary <path> [--json]
mx cap-gen [--manifest <mbt-app.toml>] [--out <caps_gen.mbt>]
mx version
```

For full per-host × per-target build, pack, sign, and deploy support details and verification evidence, see [`docs/SUPPORT_MATRIX.md`](docs/SUPPORT_MATRIX.md).

## Library Usage (`opraying/xtool/*`)

Native MoonBit tools (`mbt-workspace`, custom build drivers) can import `opraying/xtool/Xtool` directly (`XtoolContext::load`, `build`, `pack`, `check`, `generate_cap_scope`, `doctor`, `devices`, `sdks`, `sign_apple`, `symbolize`) as well as the standalone config format packages `opraying/xtool/Xml` (W3C XML 1.0), `opraying/xtool/Plist` (XML + Apple binary `bplist00`), `opraying/xtool/Axml` (Android binary `AndroidManifest.xml` & `resources.arsc`), and `opraying/xtool/Desktop`. JS-targeted orchestrators (such as `holt/toolchain`) can invoke `mx` via its `--json` CLI flags.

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
