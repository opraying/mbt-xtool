# mbt-xtool (`mx`)

A unified, cross-platform native build, packaging, and deployment toolchain for MoonBit (`opraying/ui-native`, `opraying/verx`) and Holt applications.

Inspired by [`xtool-org/xtool`](https://github.com/xtool-org/xtool) and extended to cover **macOS, iOS, Android, Linux (GTK4), Windows (Win32/WinUI3), and Web/Wasm** from any desktop host without generating Xcode or Gradle project boilerplate.

## Commands

```bash
# Inspect host toolchains and SDK readiness
mbt-xtool doctor [--target <triple>] [--json]

# List connected devices, simulators, and local targets
mbt-xtool devices [--json]

# List installed & cached cross-platform SDKs/sysroots
mbt-xtool sdk list [--json]

# Scaffold a new cross-platform MoonBit app with mbt-app.toml
mbt-xtool new <dir> [--name <Name>] [--id <com.example.app>]

# Cross-compile for one or more targets (comma-separated)
mbt-xtool build -t <target[,target...]> [--release]

# Build and assemble distributable packages (.app/.ipa, .apk, .deb/.rpm/.AppImage, .zip/.msix, web)
mbt-xtool pack -t <target[,target...]> [--format <fmt>] [--release]

# Build, pack, and launch on the target host/device
mbt-xtool run -t <target> [--release]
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
