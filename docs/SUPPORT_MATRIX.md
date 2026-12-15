# `mbt-xtool` 跨宿主 × 跨目标构建与打包支持矩阵及举证表

> 本文档严格依据 [`opraying/xtool`](../moon.mod) 当前源码实现与多平台真实环境实测结果编写，明确区分**已实测通过（Verified）**、**代码已就绪待目标环境扩展实测（Code-Ready）**、**部分可用（Partial）**与**操作系统硬限制/尚未实现（Unsupported）**。

---

## 1. 状态图例与举证分级

| 状态标识 | 含义 | 判定标准 |
| :--- | :--- | :--- |
| **✅ Verified** | **已实测举证** | 在对应宿主机或目标运行环境通过单元测试、编译打包、签名校验及真实执行验证，台账见 [第 5 节](#5-实测举证台账evidence-ledger)。 |
| **🟡 Code-Ready** | **代码已就绪（待扩展实测）** | 路径分隔符、`prebuild.mbtx`、纯 Rust 打包/签名或跨宿主 SDK 探测已就位；同管线部分架构或外置 sysroot 组合待补充实测。 |
| **⚠️ Partial** | **部分可用 / 有前置条件** | 核心流程已通，但部分签名模式（如 Linux GPG/RPM 签名）或运行时组件（如 AppImage ELF runtime）需外部提供或尚未闭合。 |
| **❌ Not Impl / OS-Only** | **未实现或受宿主 OS 限制** | 如 `xcrun simctl` / `hdiutil` / `productbuild` / `notarytool` 仅 macOS 存在；Linux GPG/RPM 签名、iOS 真机 `devicectl` 自动安装启动及 Windows PDB 符号化尚未实现。 |

---

## 2. 宿主机自举矩阵（构建与测试 `mbt-xtool` 自身）

[`scripts/prebuild.mbtx`](../scripts/prebuild.mbtx) 会根据 `process.platform` 与 `MBT_XTOOL_CORE_LIB` / `MOON_CC` 自动向 `opraying/xtool/CoreFfi` 注入对应操作系统的 Rust 静态库路径与系统链接参数：

| 宿主机 | Rust Core 构建载体 | 系统链接参数（`scripts/prebuild.mbtx`） | 状态 | 实测结论与注意事项 |
| :--- | :--- | :--- | :--- | :--- |
| **macOS** (`arm64` / `x86_64`) | `./scripts/build-core.sh` → `libxtool_core.a` | `-framework Security -framework CoreFoundation -liconv` | **✅ Verified** | 主开发机实测：`cargo test` **20/20**、`moon check --deny-warn` 0 警告、`moon test --target native` **82/82**、release 构建与全 CLI E2E 通过。 |
| **Linux** (`aarch64` / `x86_64`) | `./scripts/build-core.sh`（或 `zig cc` 交叉生成 `libxtool_core.a`） | `-lpthread -ldl -lm` | **✅ Verified** | `mbt-linux-ci:latest`（`linux/aarch64` Docker）实测：`moon check --deny-warn` 0 警告、`moon test --target native` **82/82**、`moon build --release`、CLI E2E 与产物运行通过。 |
| **Windows** (`x86_64`) | `powershell -File scripts/build-core.ps1`（或 `+crt-static` 交叉生成 `xtool_core.lib`） | `ws2_32.lib bcrypt.lib crypt32.lib ncrypt.lib ole32.lib shell32.lib userenv.lib ntdll.lib advapi32.lib secur32.lib` | **✅ Verified** | Windows 11 x64（VS 2022 BuildTools `vcvars64.bat` MSVC）实测：`moon check --deny-warn` 0 警告、`moon build --release`、`moon test --target native`（缺失外部 tool 的测试按环境安全跳过）与 CLI E2E 通过。说明：MoonBit Windows 原生 runtime 强制要求 MSVC 工具链（`cl.exe`），暂不支持 MinGW C 编译。 |

---

## 3. 分宿主 × 全量目标能力矩阵（3 Hosts × 11 Targets）

目标全集（`-t / --target`）：
`macos-arm64`, `macos-x86_64`, `ios-arm64`, `ios-sim-arm64`, `android-arm64`, `android-x86_64`, `linux-x86_64`, `linux-arm64`, `windows-x86_64`, `windows-arm64`, `web`。

### 3.1 在 **macOS** 宿主机上（`macos-arm64` 已实测；`macos-x86_64` 共享 Apple 工具链）

| 目标环境 | Build（编译/链接） | Pack（产出格式） | Sign（代码签名） | Run / Deploy（运行/部署） | 外部依赖 / SDK 要求 | 综合状态与备注 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **`macos-arm64`** | **✅ Verified** (`xcrun`/CLT `clang` + `ar` + Release `-ffile-prefix-map`) | **✅ Verified** (`.app`, LZFSE `.dmg` 3× 重试, `.pkg` `productbuild`, `-t macos-universal` `lipo`) | **✅ Verified** (inside-out 签名 + `xattr -cr` + `apple-codesign`/`codesign` + `notarytool`/`stapler`) | **✅ Verified** (直接启动 `.app/Contents/MacOS/<slug>`) | Xcode 或 CommandLineTools | 多款测试应用、`design-studio` `.app`/`.dmg`/`.pkg` 与 `Holt` `.app` 均已实测并通过 `codesign --verify` / `hdiutil verify` / `xar -tf`。 |
| **`macos-x86_64`** | **🟡 Code-Ready** (`-target x86_64-apple-macos...`) | **🟡 Code-Ready** (`.app`, `.dmg`, `.pkg`, `macos-universal`) | **✅ Verified** (inside-out + `notarytool`) | **✅ Verified** (Rosetta 2 / Intel macOS) | Xcode 或 CommandLineTools | 支持通过 `-t macos-universal` 自动合并 `arm64` + `x86_64` 胖二进制并封装 `.app`/`.dmg`/`.pkg`。 |
| **`ios-arm64`** | **✅ Verified** (`xcrun --sdk iphoneos`, 默认 `min_os = "16.0"`) | **✅ Verified** (`.app`, `.ipa` + `UIApplicationSceneManifest` + `[apple.ios].mobileprovision` 自动嵌入与 CMS Bundle ID 预检) | **✅ Verified** (inside-out 签名 + `apple-codesign`, `--entitlements` / `--p12` / `--cert-pem`) | **🟡 Code-Ready** (`devices` 经 `usbmuxd` 探测真机，`run -t ios-arm64` 接入 `xcrun devicectl` 安装与启动) | Xcode `iPhoneOS.sdk` + 签发证书/`mobileprovision` | `.mobileprovision` 纯 MoonBit CMS 解析、`mx check` 校验与 `devicectl` 启动链路均已接入。 |
| **`ios-sim-arm64`** | **✅ Verified** (`xcrun --sdk iphonesimulator` + `ios-shims`) | **✅ Verified** (`.app`, `.ipa`) | **✅ Verified** (纯 Rust `apple-codesign`) | **✅ Verified** (`xcrun simctl install` + `xcrun simctl launch`) | Xcode + iOS Simulator Runtime | 已通过真机 Simulator 实测安装并冷启动运行。 |
| **`android-arm64`** | **✅ Verified** (NDK `aarch64-linux-android{api}-clang` + 16KB 页对齐 + `android26-compat.h` + Release `-ffile-prefix-map`) | **✅ Verified** (16KB `.apk` + 零 Gradle `.aab` `aapt2 --proto-format` + 纯 MoonBit `BundleConfig.pb`/`base/native.pb`) | **✅ Verified** (`apksigner` v2+v3 / `jarsigner` `-storepass:env`) | **✅ Verified** (`adb install -r` + `monkey` 自动拉起 `NativeActivity`/`MbtActivity`) | Android NDK + Build-Tools (`aapt2`, `apksigner`, `android.jar`) + JDK (`keytool`, `jarsigner`) | 已在 Android 15 模拟器完成 `.apk` 端到端实测；`.aab` 打包、`jarsigner -verify` 与 `mx inspect` 均已实测通过。 |
| **`android-x86_64`** | **🟡 Code-Ready** (NDK `x86_64-linux-android{api}-clang`) | **🟡 Code-Ready** (`.apk`, `.aab`) | **🟡 Code-Ready** (`apksigner`, `jarsigner`) | **🟡 Code-Ready** (`adb install -r` + `monkey`) | Android NDK + Build-Tools + JDK | 与 `android-arm64` 共用流水线与 `cmd_run` 启动逻辑，待 x86_64 AVD 补充实测。 |
| **`linux-x86_64`** | **✅ Verified** (`zig cc -target x86_64-linux-gnu.{min_glibc}` + `zig ar` + Release `-ffile-prefix-map`) | **✅ Verified** (`.deb`, `.tar.gz`, `.rpm`, `.AppImage` + `sdk install appimage-runtime` 自动注入 ELF runtime；ELF `DT_NEEDED` 自动推导 `Depends` 与 `GLIBC_*` 预检) | **🟡 Code-Ready** (`mx sign --gpg`：`dpkg-sig`/`debsigs`/`rpmsign`/`.asc`) | **❌ OS-Restricted** (跨宿主仅输出路径) | `zig`（纯 Rust `.deb`/`.tar.gz`/`.rpm`/SquashFS 零 Docker）；GTK4 链接可选 `llvm-ifs` micro-stubs | 已实测 `mx sdk install appimage-runtime` 拉取官方 923 KB 静态 PIE `type2-runtime` 并自动接入 `-f appimage`。 |
| **`linux-arm64`** | **✅ Verified** (`zig cc -target aarch64-linux-gnu.{min_glibc}`) | **✅ Verified** (`.deb`, `.tar.gz`, `.rpm`, `.AppImage`*) | **❌ Not Impl** | **✅ Verified** (交叉产物在 Linux `aarch64` 容器通过 `dpkg -i` 与二进制直接运行) | `zig`（GTK4 可选 `llvm-ifs`） | 已在 Linux `aarch64` 容器中实测 `.deb` 安装与 `.tar.gz` 二进制执行成功。 |
| **`windows-x86_64`** | **✅ Verified** (`zig cc x86_64-windows-gnu` 与 `XWIN`+`clang`+`lld-link` 均可用；`sdk install windows` 受检委托 `xwin` CLI；GUI 目标默认 `/subsystem:windows`) | **✅ Verified** (`.zip`, `.msix` 64 KiB Deflate + XSD `<Capabilities>` + `PackageDependency` + `min_os` + `longPathAware`；`winui3` 支持 `self-contained`、`framework` MSIX 与 `framework-bootstrap` 0.4 MB `Bootstrap.dll`) | **🟡 Code-Ready** (Authenticode：`mx sign --win` 支持 `MX_WINDOWS_SIGN_COMMAND` HSM / `osslsigncode` + 3 节点 RFC 3161 TSA 容灾) | **✅ Verified** (自包含 `ui` 裁剪产物与合并 `.rsrc` 均在 Windows 11/10 验证通过) | `zig` / `xwin` sysroot；`ui_backend="winui3"` 另需 `mx sdk install winappsdk --accept-ms-license` | `sdk install winappsdk` 跨宿主仅 Range 下载目标架构 MSIX（自带 `resources.pri` 与 `Bootstrap.dll`）；纯 Rust `.rsrc` 树合并与 `Holt` `HOLTHBC1` 注入顺序闭环；全目标按 `dist/<triple>` 隔离。 |
| **`windows-arm64`** | **🟡 Code-Ready** (`zig` `aarch64-windows-gnu` 或 `XWIN` + `clang`) | **✅ Verified** (`.zip`, `.msix`) | **🟡 Code-Ready** (`osslsigncode` / HSM) | **🟡 Code-Ready** | `zig` 或 `xwin` + `llvm` | 打包架构正确映射为 `arm64`。 |
| **`web`** | **✅ Verified** (`moon build --target js`) | **✅ Verified** (`index.html`, `manifest.webmanifest`, hashed `.js`/`.wasm`, icons) | N/A | **⚠️ Partial** (输出 `index.html` 路径) | `moon` | 多项目实测与 CLI 回归通过。 |

---

### 3.2 在 **Linux** 宿主机上（Docker `linux/aarch64` 已实测；`linux/x86_64` 同构）

| 目标环境 | Build（编译/链接） | Pack（产出格式） | Sign（代码签名） | Run / Deploy（运行/部署） | 外部依赖 / SDK 要求 | 综合状态与备注 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **`linux-arm64` / `linux-x86_64`** | **✅ Verified**（同架构回退 `✅`：无 `zig` 时仅当宿主架构匹配才回退系统 `gcc`/`cc`；跨架构需 `zig`） | **✅ Verified** (`.deb`, `.tar.gz`, `.rpm`, `.AppImage`*) | **❌ Not Impl** | **✅ Verified** (`dpkg -i` 安装后运行及 `.AppImage`/二进制拉起) | `zig`（跨架构必需）或同架构系统 C 编译器（打包零外部依赖） | 跨架构无 `zig` 时 fail-closed 报错拒绝误编；Linux 与全平台均隔离至 `dist/<triple>`；`.deb`/`.rpm` `extra_libs` 自动生成 `LD_LIBRARY_PATH` 包装与 256×256 图标。 |
| **`macos-arm64` / `macos-x86_64`** | **🟡 Code-Ready** (`clang` + `llvm-ar` + `-fuse-ld=lld` + `DARWIN_SYSROOT`) | **✅ Verified** (`.app` 经 `inject --target macos` 实测) | **✅ Verified** (纯 Rust `apple-codesign`；已于 macOS `codesign --verify --strict` 复验通过) | **❌ OS-Restricted** (Linux 无法运行 Mach-O) | `clang`/`lld`/`llvm-ar` + `DARWIN_SYSROOT` | Linux 宿主机生成的签名 `.app` 在 macOS 上通过 `/usr/bin/codesign --verify --strict --verbose=2`（`valid on disk` + `satisfies its Designated Requirement`）。 |
| **`ios-arm64` / `ios-sim-arm64`** | **🟡 Code-Ready** (`clang` + `llvm-ar` + `-fuse-ld=lld` + `DARWIN_SYSROOT`) | **🟡 Code-Ready** (`.app`, `.ipa`) | **✅ Verified** (同套纯 Rust `apple-codesign` 引擎) | **❌ OS-Restricted** | `clang`/`lld`/`llvm-ar` + `iPhoneOS*.sdk` | `Pack` 与 `Sign` 已脱离 `/usr/bin/codesign`；编译链路待配齐 Linux 上的 Apple `.sdk` 补充实测。 |
| **`android-arm64` / `android-x86_64`** | **🟡 Code-Ready** (`linux-x86_64`/`linux-arm64` NDK 探测) | **🟡 Code-Ready** (`.apk`) | **🟡 Code-Ready** (`apksigner`) | **🟡 Code-Ready** (`adb install -r` + `monkey`) | Linux Android NDK + Build-Tools + JDK | 核心逻辑共享，待 Linux 上接入 Android SDK 容器/Runner 实测。 |
| **`windows-x86_64` / `windows-arm64`** | **🟡 Code-Ready** (`zig` `windows-gnu` 或 `XWIN` + `clang`/`lld-link`) | **🟡 Code-Ready** (`.zip`, `.msix`) | **❌ Not Impl** | **❌ OS-Restricted** | `zig` 或 `xwin` + `llvm` | 与 macOS 同源纯 Rust 打包，待 Linux+Zig 实测。 |
| **`web`** | **✅ Verified** (`moon build --target js`) | **✅ Verified** (`index.html` 等完整产出) | N/A | **⚠️ Partial** | `moon` | 已在 Linux Docker 中实测 `pack -t web --release` 通过。 |

---

### 3.3 在 **Windows** 宿主机上（Windows 11 `x86_64` + VS 2022 MSVC 已实测）

| 目标环境 | Build（编译/链接） | Pack（产出格式） | Sign（代码签名） | Run / Deploy（运行/部署） | 外部依赖 / SDK 要求 | 综合状态与备注 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **`windows-x86_64` / `windows-arm64`** | **✅ Verified**（同架构回退 `✅`：MSVC `cl.exe`+`lib.exe` 与本机工具链仅限匹配架构；跨架构需 `zig.exe` 或 `xwin`+`clang`） | **✅ Verified** (`.zip`, `.msix` 64 KiB Deflate) | **✅ Verified** (`mx sign --win`：`signtool.exe` 10.0.26100 + DigiCert RFC 3161 TSA 已在 Win11 实签通过；另支持 `MX_WINDOWS_SIGN_COMMAND` HSM 与 `osslsigncode`) | **✅ Verified** (`run -t windows-*` 直接执行原生 `.exe` 或自动解压 `.zip` 启动 `<slug>.exe` 并继承退出码) | VS 2022 MSVC（同架构回退）或 `zig.exe`/`xwin` | Windows 11 上实测 `new` → `build -t windows-x86_64` → `pack -f zip` / `-f msix` → `run -t windows-x86_64` 与 Authenticode 实签通过。 |
| **`linux-x86_64` / `linux-arm64`** | **🟡 Code-Ready** (`zig.exe cc -target *-linux-gnu.{min_glibc}`) | **✅ Verified** (`.deb`/`.rpm`/`.tar.gz`/`.AppImage`*, 实测 `inject --target linux --embed-trailer --format targz`) | **❌ Not Impl** | **❌ OS-Restricted** | `zig.exe`（打包与 `inject` 无需 `zig`） | 纯 Rust `.tar.gz`/`.deb`/`.rpm` 与 `HOLTHBC1` 尾块注入已在 Windows 11 实测通过。 |
| **`android-arm64` / `android-x86_64`** | **🟡 Code-Ready** (`windows-x86_64` NDK、`*-clang.cmd`、`llvm-ar.exe`) | **🟡 Code-Ready** (`.apk`; 探测 `aapt2.exe`/`apksigner.bat` 等) | **🟡 Code-Ready** (`apksigner.bat`) | **🟡 Code-Ready** (`adb.exe install -r` + `monkey`) | Windows Android NDK + Build-Tools + JDK | 已处理 `.cmd`/`.exe` 及盘符冒号解析问题，待装有 Android SDK 的 Windows 节点实测。 |
| **`macos-*` / `ios-*`** | **🟡 Code-Ready** (`llvm` `clang.exe`/`llvm-ar.exe`/`lld` + `-platform_version` + `DARWIN_SYSROOT`) | **✅ Verified** (`inject --target macos` 已在 Windows 11 实测输出 `.app`；`xip_extract` 非 Unix 宿主机自动执行二次软链实体化) | **✅ Verified** (纯 Rust `apple-codesign`；已在 Windows 11 实测签名生成 `WinSignedMac.app`) | **❌ OS-Restricted** | `llvm` + `Xcode.xip` 或预先提取的 Apple `.sdk` | 跨宿主 Apple `-fuse-ld=lld` 自动从 `SDKSettings.json` 注入 `-platform_version`。 |
| **`web`** | **✅ Verified** (`moon.exe build --target js`) | **✅ Verified** (`index.html` 等完整产出) | N/A | **⚠️ Partial** | `moon.exe` | 已在 Windows 11 上实测 `pack -t web --release` 通过。 |

---

## 4. 外部依赖与许可证分层清单

| 能力模块 | 实现载体 | 是否需要外部工具 / 专有 SDK | 许可证边界 |
| :--- | :--- | :--- | :--- |
| ZIP / 16KB `.apk` 重排 / `.deb` / `.tar.gz` / `.rpm` / SquashFS(`.AppImage`) / `.msix` / 图标缩放 | **纯 Rust (`xtool_core`)** | 否（零外部依赖、零 Docker） | Apache-2.0 / MIT 兼容依赖（无 GPL/AGPL、无 `openssl-sys`） |
| Apple Mach-O / `.app` 代码签名与 `LC_BUILD_VERSION` 校验 | **纯 Rust (`apple-codesign`)** | 仅 Keychain 证书签名可选 macOS `/usr/bin/codesign` | MPL-2.0 (`apple-codesign`) / Apache-2.0 |
| `Xcode.xip` (`XAR -> PBZX -> CPIO`) 流式精简提取 | **纯 Rust (`xtool_core`)** | 需用户自备苹果 `Xcode.xip`（不分发专有 SDK） | Apache-2.0 |
| Windows MSVC/WinSDK 拉取 (`sdk install windows`) | **委托 `xwin` CLI** (`XWIN_BIN` 或 `PATH`) | 需安装 `xwin`（`cargo install --locked xwin`）并明确传 `--accept-ms-license` | MIT / Apache-2.0 |
| Windows App SDK 运行时拉取与 PE `RT_MANIFEST` 嵌入 | **纯 Rust (`xtool_core`)** | 需网络访问 NuGet（或传 `--source` 本地 MSIX/Nupkg）并明确传 `--accept-ms-license` | Microsoft Windows App SDK License |
| Linux ELF 极简桩库生成 (`sdk install linux-stubs`) | `llvm-ifs` | 是（LLVM `llvm-ifs`） | Apache-2.0 with LLVM-exception |
| Android 资源编译与 APK 签名 | `aapt2`, (`d8`), `apksigner`, `android.jar`, `keytool` | 是（Android SDK + JDK） | Apache-2.0 |
| Windows/Linux/Android/Apple 原生 C 编译与链接 | `zig` / `llvm` / MSVC (`cl.exe`) / Android NDK / Xcode CLT | 是（宿主需装相应编译器及用户自备 sysroot） | — |

---

## 5. 实测举证台账（Evidence Ledger）

以下均对应本仓库当前代码实际运行观测到的结果：

1. **macOS (`arm64`) 宿主机与跨平台验证**：
   - Rust `xtool_core` 单测：**20/20** 通过（含 `pe_manifest` `.rsrc` 树合并 / PE32 / Authenticode 清理 / Bound Import 清理 / Overlay 拒绝 / 低对齐 `/ALIGN:512`、`winappsdk` HTTP Range HEAD 405 降级与 CRC-32 / EOCD 校验、`msix` 64 KiB Deflate 与 XSD `<Capabilities>` 序列、`xip_extract` 软链实体化单测）。
   - MoonBit 套件：`MOON_WORK=off moon check --deny-warn --target native`（0 警告）、`moon test --target native`（**82/82** 通过）及 `release` 构建通过。
   - **WinUI 3 自包含与 Framework MSIX 实测**：通过 `mbt-xtool sdk install winappsdk --version 1.8 --arch x64 --accept-ms-license` 从 NuGet 真实 Range 拉取 `Microsoft.WindowsAppSDK.Runtime` `1.8.260921001`（`8000.994.2142.0`、`24` 个服务器 DLL / `946` 个类）；交叉打包 `winui3` + `self-contained` (`ui`) `.zip`（209 文件 / `~21MB`，与 `ui-only-files.txt + resources.pri` 完全对齐）及 `framework` `.msix`，在 Windows 11 实测经 Windows SDK `mt.exe -inputresource:<exe>;#1` 提取出 910 个 `<activatableClass>` 且无 AI/ML 引用，运行 `winuiselfdemo.exe` 退出码 `0`。
   - **iOS Simulator & Android 15 Emulator 端到端实跑**：
     - iOS Simulator（`ios-sim-arm64`）安装冷启动运行通过。
     - Android 15（`android-35`, `arm64-v8a`）模拟器：`mbt-xtool devices --json` 识别 `emulator-5554`；`mbt-xtool pack -t android-arm64 --release` 产出 `dist/android-arm64/androiddemo.apk`（`llvm-nm -D` 验证导出 `ANativeActivity_onCreate`，`llvm-readelf -lW` 与 `zipalign -c -P 16 4` 通过 16KB 对齐检查，`apksigner verify --verbose` 验证 v2+v3 签名）；`mbt-xtool run -t android-arm64 --release` 成功安装并拉起 `dev.opraying.androiddemo`，`adb logcat -d -s MbtXtoolDemo` 捕获 `MBT_XTOOL_ANDROID_DEMO_STARTED`。
   - **Windows Sysroot 实测**：通过 `mbt-xtool sdk install windows --accept-ms-license --arch x86_64` 成功 splat 出完整 `crt/include`、`crt/lib/x86_64`、`sdk/include/{ucrt,um,shared}`、`sdk/lib/{ucrt,um}/x86_64` 并用于交叉编译 `x86_64-pc-windows-msvc` `xtool_core.lib`（`+crt-static`）。
2. **Linux (`aarch64` Docker: `mbt-linux-ci:latest`) 宿主机与目标实测**：
   - 目标产物实跑：macOS `zig cc` 交叉打包产出的 `linux-arm64` `.deb` 与 `.tar.gz` 在容器内通过 `dpkg -i` 安装并运行输出 `"Hello from mbt-xtool cross-platform app!"`。
   - 宿主机自举与测试：以 `aarch64-unknown-linux-gnu` `libxtool_core.a` 自举，容器内 `moon check --deny-warn --target native`（0 警告）、`moon test --target native`（**82/82** 通过；无 Android SDK/`llvm-ifs`/`llvm-symbolizer` 的用例按环境探测安全跳过）、`moon build --release` 通过。
   - Linux 宿主机 CLI E2E：`version`、`doctor --json`、`devices --json`、`sdk list --json`、`new`、`build -t linux-arm64 --release`（系统 `gcc` 回退）、`pack -t linux-arm64 -f deb|rpm|targz`、`pack -t web`、`dpkg -i` 安装运行、`inject --target linux --embed-trailer --format deb`（`trailer_embedded: true`），以及 `inject --target macos`（Linux 生成纯 Rust 签名 `LinuxSignedMac.app`，拷回 macOS 经 `/usr/bin/codesign --verify --strict --verbose=2` 校验 `valid on disk`、`satisfies its Designated Requirement`）全部通过。
3. **Windows 11 (`x86_64`) 宿主机与目标实测**：
   - 目标产物实跑：macOS 交叉打包产出的 `winverify-0.1.0-x64.zip` 解压后执行 `winverify.exe` 输出 `"Hello from mbt-xtool cross-platform app!"`（退出码 `0`）；`winverify-0.1.0-x64.msix` 通过 ZIP 清单检查完整包含 `AppxBlockMap.xml`、`AppxManifest.xml`、`Assets/*.png`、`[Content_Types].xml`。
   - 宿主机自举与测试：VS 2022 BuildTools `vcvars64.bat` MSVC 环境下搭配 `xtool_core.lib`（`+crt-static`）完成 `moon check --deny-warn --target native`（0 警告）、`moon build --release` 与 `moon test --target native`（**82/82** 通过；缺失外部 tool 的测试按环境安全处理）。
   - Windows 宿主机 CLI E2E：`version`、`doctor --json`、`devices --json`、`sdk list --json`、`new`、`build -t windows-x86_64 --release`（MSVC `cl.exe` 直编）、`pack -t windows-x86_64 -f zip` / `msix`、`pack -t web`、直接运行生成的 `winhostdemo.exe`、以及 `inject --target linux --embed-trailer --format targz` 和 `inject --target macos`（Windows 上纯 Rust `apple-codesign` 生成 `WinSignedMac.app`）全部通过。

---

## 6. 后续完善路线（诚实边界）

1. **生态消费端迁移与 Holt 协同**：持续将各 `mbt-*` 应用仓库内剩余临时脚本切至 `mx pack`/`mx check`/`mx inject`，并在 Holt 侧消费 `mx pack --json` 实现发布与热更新。
2. **真机/真实证书扩展实测**：iOS 真机签名证书下实跑 `mx run -t ios-arm64`（`devicectl`）、Linux/Windows 外置 `DARWIN_SYSROOT` 全链编译实测、以及真实 GPG 密钥下 `.deb`/`.rpm` 仓库签名验证。
3. **`apple_verify_info` 深度密码学验签**：全量页哈希 / CMS / CodeResources 深度校验。
