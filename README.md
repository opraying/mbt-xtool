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
mbt-xtool sdk extract-xcode <Xcode.xip> [--slim|--full]

# Scaffold a new cross-platform MoonBit app with mbt-app.toml
mbt-xtool new <dir> [--name <Name>] [--id <com.example.app>]

# Cross-compile, pack, sign, run, symbolize & generate capability scopes
mbt-xtool build -t <target[,target...]> [--release]
mbt-xtool pack -t <target[,target...]> [--format <fmt>] [--release]
mbt-xtool sign <artifact> [--verify] [--p12 <file>] [--entitlements <plist>]
mbt-xtool run -t <target> [-d <device_id>] [--release]
mbt-xtool symbolize <crash.log> --binary <path> [--json]
mbt-xtool cap-gen [--manifest <mbt-app.toml>] [--out <caps_gen.mbt>]
```

## Development

```bash
./scripts/build-core.sh
MOON_WORK=off moon check --deny-warn --target native
MOON_WORK=off moon test --target native
MOON_WORK=off moon build --release --target native .
```

## License

Apache-2.0
