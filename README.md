# mbt-xtool (`mx`)

A unified, cross-platform native build, packaging, and deployment toolchain for MoonBit (`opraying/ui-native`, `opraying/verx`) and Holt applications.

Inspired by [`xtool-org/xtool`](https://github.com/xtool-org/xtool) and extended to cover **macOS, iOS, Android, Linux (GTK4), Windows (Win32/WinUI3), and Web/Wasm** from any desktop host without generating Xcode or Gradle project boilerplate.

## Commands

```bash
# Inspect host toolchains, SDK readiness, and connected devices
mbt-xtool doctor [--target <triple>] [--json]
mbt-xtool devices [--json]

# Inspect or install cross-platform SDKs/sysroots
mbt-xtool sdk list [--json]
mbt-xtool sdk install linux-stubs --mbt-linux <dir> [--arch x86_64|aarch64]
mbt-xtool sdk install windows --accept-ms-license [--arch x86_64]
mbt-xtool sdk install winappsdk [--version 1.8] [--arch x64|arm64] --accept-ms-license
mbt-xtool sdk extract-xcode <Xcode.xip> [--slim|--full]

# Scaffold a new cross-platform MoonBit app with mbt-app.toml
mbt-xtool new <dir> [--name <Name>] [--id <com.example.app>]

# Cross-compile, pack, sign, inject, watch, symbolize & generate capability scopes
mbt-xtool build -t <target[,target...]> [--release] [--json]
mbt-xtool pack -t <target[,target...]> [--format <fmt>] [--release] [--json]
mbt-xtool inject --shell <bin> --target <macos|ios|linux|windows|android> --name <N> --id <ID> --boot <boot.json> [--jsbundle <file>] [--addon <src:name>] [--embed-trailer] [--winappsdk-dir <dir>] [--winappsdk-mode self-contained|framework|framework-bootstrap] [--winappsdk-profile ui|full] [--json]
mbt-xtool dev -t <target> [--poll-ms <ms>] [--once]
mbt-xtool sign <artifact> [--verify] [--p12 <file>] [--entitlements <plist>]
mbt-xtool run -t <target> [-d <device_id>] [--release]
mbt-xtool symbolize <crash.log> --binary <path> [--json]
mbt-xtool cap-gen [--manifest <mbt-app.toml>] [--out <caps_gen.mbt>]
```

For full per-host × per-target build, pack, sign, and deploy support details and verification evidence, see [`docs/SUPPORT_MATRIX.md`](docs/SUPPORT_MATRIX.md).

## Library Usage (`opraying/mbt-xtool/Xtool`)

Native MoonBit tools (`mbt-workspace`, custom build drivers) can import `opraying/mbt-xtool/Xtool` directly and call `XtoolContext::load`, `ctx.build(...)`, `ctx.pack(...)`, `ctx.generate_cap_scope()`, `XtoolContext::doctor()`, `XtoolContext::devices()`, `XtoolContext::sdks()`, `XtoolContext::sign_apple(...)`, and `XtoolContext::symbolize(...)`. JS-targeted orchestrators (such as `holt/toolchain`) can invoke `mbt-xtool` via its `--json` CLI flags.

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
