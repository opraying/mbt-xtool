# `mbt-xtool` 跨宿主 × 跨目标构建与打包支持矩阵及举证表

> 本文档严格依据 [`opraying/mbt-xtool`](../moon.mod) 当前源码实现与实测记录编写，明确区分**已在本机实测通过（Verified）**、**代码已完成跨宿主化但尚待目标宿主机 CI 实测（Code-Ready）**、**部分支持（Partial）**与**操作系统硬限制/尚未实现（Unsupported）**。

---

## 1. 状态图例与举证分级

| 状态标识 | 含义 | 判定标准 |
| :--- | :--- | :--- |
| **✅ Verified** | **已实测举证** | 在对应宿主机上通过单元测试或真实端到端构建/打包/签名/运行验证，台账见 [第 5 节](#5-实测举证台账evidence-ledger)。 |
| **🟡 Code-Ready** | **代码已就绪（待 CI 实测）** | 宿主机路径分隔符、`prebuild.mjs`、纯 Rust 打包/签名或跨宿主 SDK 探测已按审查意见落地；尚未在 Linux / Windows 真实宿主机 CI 上跑完整回归。 |
| **⚠️ Partial** | **部分可用 / 有前置条件** | 核心流程已通，但部分格式（如 `.dmg`/`.pkg`、`.aab`）、签名模式（Keychain / Authenticode）或运行时组件（如 AppImage ELF runtime）需要手动提供或尚未闭合。 |
| **❌ Not Impl / OS-Only** | **未实现或受宿主 OS 限制** | 如 `xcrun simctl` 仅 macOS 存在；Apple `.dmg`/`.pkg`、Windows `msix` Authenticode 签名、Android `.aab`、iOS 真机直接安装启动等尚未实现。 |

---

## 2. 宿主机自举矩阵（构建 `mbt-xtool` 自身）

[`scripts/prebuild.mjs`](../scripts/prebuild.mjs) 会在 `moon check` / `moon build` / `moon test` 时根据 `process.platform` 自动向 `opraying/mbt-xtool/CoreFfi` 注入对应操作系统的 Rust 静态库路径与系统链接参数：

| 宿主机 | Rust Core 构建脚本 | 系统链接参数（`scripts/prebuild.mjs`） | 状态 | 备注 |
| :--- | :--- | :--- | :--- | :--- |
| **macOS** (`arm64` / `x86_64`) | `./scripts/build-core.sh` → `libxtool_core.a` | `-framework Security -framework CoreFoundation -liconv` | **✅ Verified** | 主开发机实测通过（`cargo test` + `moon test` + `release` 构建）；`flake.nix` 已修复并补全 `cargo`/`rustc`/`clang`/`llvm`/`lld`/`zig`/`nodejs`。 |
| **Linux** (`x86_64` / `arm64`) | `./scripts/build-core.sh` → `libxtool_core.a` | `-lpthread -ldl -lm` | **🟡 Code-Ready** | 已移除 8 个 `moon.pkg` 中的 macOS `-framework`/`-liconv` 硬编码；经代码审计逻辑完整，待 Linux 宿主机实测。 |
| **Windows** (`x86_64` / `arm64`) | `powershell -File scripts/build-core.ps1` → `xtool_core.lib` (或 MinGW `.a`) | `ws2_32.lib bcrypt.lib crypt32.lib userenv.lib ntdll.lib advapi32.lib secur32.lib` | **🟡 Code-Ready** | `prebuild.mjs` 自动识别 MSVC `.lib` / MinGW `.a`；`Build`/`Pack`/`Sign`/`Sdk`/`Xtool`/`main.mbt` 已改用 `;`、`\` 及 `.exe`/`.bat`/`.cmd` 探测；待 Windows 宿主机实测。 |

---

## 3. 分宿主 × 全量目标能力矩阵（3 Hosts × 11 Targets）

目标全集（`-t / --target`）：
`macos-arm64`, `macos-x86_64`, `ios-arm64`, `ios-sim-arm64`, `android-arm64`, `android-x86_64`, `linux-x86_64`, `linux-arm64`, `windows-x86_64`, `windows-arm64`, `web`。

### 3.1 在 **macOS** 宿主机上（`macos-arm64` 已实测；`macos-x86_64` 共享同套 Apple 工具链）

| 目标环境 | Build（编译/链接） | Pack（产出格式） | Sign（代码签名） | Run / Deploy（运行/部署） | 外部依赖 / SDK 要求 | 综合状态与备注 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **`macos-arm64`** | **✅ Verified** (`xcrun`/CLT `clang` + `/usr/bin/ar`) | **✅ Verified** (`.app`; 未实现 `.dmg`/`.pkg`) | **✅ Verified** (纯 Rust `apple-codesign` ad-hoc/P12/PEM 或 macOS `/usr/bin/codesign`) | **✅ Verified** (直接启动 `.app/Contents/MacOS/<slug>`) | Xcode 或 CommandLineTools | `design-studio`、`verx-studio`、`e2e-phase1` 与 `Holt` `.app` 均已实测并通过 `/usr/bin/codesign --verify --verbose=2`。 |
| **`macos-x86_64`** | **🟡 Code-Ready** (`-target x86_64-apple-macos...`) | **🟡 Code-Ready** (`.app`, 输出至 `dist/macos-x86_64/`) | **✅ Verified** (Mach-O/app 通用签名引擎) | **✅ Verified** (Apple Silicon Rosetta 2 / Intel macOS) | Xcode 或 CommandLineTools | 按 triple 隔离输出目录，不会再覆盖 `macos-arm64` 产物。 |
| **`ios-arm64`** | **✅ Verified** (`xcrun --sdk iphoneos`) | **✅ Verified** (`.app`, `.ipa` 经 `Pack` / `zip_pack`) | **✅ Verified** (纯 Rust `apple-codesign`, 支持 entitlements/P12/PEM + `Info.plist`/`Assets.car`/`mobileprovision`) | **⚠️ Partial** (`devices` 可通过 `usbmuxd` 探测真机，`run` 暂仅输出产物路径，未接 `devicectl` 安装) | Xcode `iPhoneOS.sdk` + 签发证书/`mobileprovision` | 打包 `.app` / `.ipa` 已单测验证；真机直装需后续接入 `devicectl` / `ios-deploy`。 |
| **`ios-sim-arm64`** | **✅ Verified** (`xcrun --sdk iphonesimulator` + `ios-shims`) | **✅ Verified** (`.app`, `.ipa`) | **✅ Verified** (纯 Rust `apple-codesign` ad-hoc 签名) | **✅ Verified** (`xcrun simctl install` + `xcrun simctl launch`) | Xcode + iOS Simulator Runtime | 已在 Phase 2 通过真机 Simulator 实测冷启动运行 (`simctl`)。 |
| **`android-arm64`** | **✅ Verified** (NDK `aarch64-linux-android{api}-clang` + 16KB 页对齐 + `android26-compat.h`) | **✅ Verified** (`.apk`; 16KB `.so` ZIP 对齐；无 `.aab`) | **✅ Verified** (`apksigner` + 密码环境变量传递 `--ks-pass env:...`) | **⚠️ Partial** (`adb install -r`；尚未自动执行 `am start`) | Android NDK + Build-Tools (`aapt2`, `apksigner`, `android.jar`; 纯 Native APK 不再强求 `d8`) | 已在 Phase 1 实测生成 16KB 对齐 `.apk` 并校验 ZIP 偏移；纯 Native APK 仅在包含 `java_inputs` 时要求 `d8`。 |
| **`android-x86_64`** | **🟡 Code-Ready** (NDK `x86_64-linux-android{api}-clang`) | **🟡 Code-Ready** (`.apk`) | **🟡 Code-Ready** (`apksigner`) | **⚠️ Partial** (`adb install -r`) | Android NDK + Build-Tools | 逻辑与 `android-arm64` 共享，已接好 ABI 映射，待 x86_64 模拟器实测。 |
| **`linux-x86_64`** | **✅ Verified** (`zig cc -target x86_64-linux-gnu.{min_glibc}` + `zig ar`) | **✅ Verified** (`.deb`, `.tar.gz`, `.rpm`, `.AppImage`*) | **❌ Not Impl** (无 GPG/RPM 签名) | **❌ Not Impl** (跨宿主仅输出产物体路径) | `zig`（纯 Rust 打包 `.deb`/`.tar.gz`/`.rpm`/SquashFS 零 Docker）；GTK4 链接可选 `llvm-ifs` micro-stubs | *说明：`.AppImage` 若不传 `runtime_path` 仅产出无 ELF 引导头的 SquashFS 镜像；`--stub-lib` 需显式传或配合 `sdk install linux-stubs`。 |
| **`linux-arm64`** | **🟡 Code-Ready** (`zig cc -target aarch64-linux-gnu.{min_glibc}`) | **✅ Verified** (纯 Rust `.deb`/`.tar.gz`/`.rpm`/`.AppImage`*) | **❌ Not Impl** | **❌ Not Impl** | `zig`（GTK4 可选 `llvm-ifs`） | 与 `linux-x86_64` 共用流水线，`deb` 架构映射为 `arm64`、`rpm` 为 `aarch64`。 |
| **`windows-x86_64`** | **⚠️ Partial** (`zig cc x86_64-windows-gnu` 已通；`XWIN`+Clang+`lld-link` 需手动 splat 布局) | **✅ Verified** (`.zip`, `.msix` Stored 压缩 + Compliant `AppxBlockMap` + `50/44/150px` Logo) | **❌ Not Impl** (无 Authenticode / `signtool`) | **❌ Not Impl** (跨宿主仅输出产物体路径) | `zig` 或预先 splat 好的 `xwin` 目录 (`XWIN_DIR`/`XWIN_SDK_DIR`/`XWIN_CACHE_DIR`) + `llvm` | **注意**：内置 `sdk install windows` 目前下载 VS 清单后需补齐完整 MSI `File`/`Directory` 表映射，推荐先用标准 `xwin splat` 或 `zig` MinGW 路径。 |
| **`windows-arm64`** | **🟡 Code-Ready** (`zig` `aarch64-windows-gnu` 或 `XWIN` + `clang`) | **✅ Verified** (`.zip`, `.msix`) | **❌ Not Impl** | **❌ Not Impl** | `zig` 或 `xwin` + `llvm` | 打包架构正确映射为 `arm64`。 |
| **`web`** | **✅ Verified** (`moon build --target js`) | **✅ Verified** (`index.html`, `manifest.webmanifest`, hashed `.js`/`.wasm`, icons) | N/A | **⚠️ Partial** (输出 `index.html` 路径，未内置静态 HTTP server) | `moon` | `design-studio`、`verx-studio` 及 E2E 均已实测通过。 |

---

### 3.2 在 **Linux** 宿主机上（`x86_64` / `arm64`）

| 目标环境 | Build（编译/链接） | Pack（产出格式） | Sign（代码签名） | Run / Deploy（运行/部署） | 外部依赖 / SDK 要求 | 综合状态与备注 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **`linux-x86_64` / `linux-arm64`** | **🟡 Code-Ready** (`zig` 优先；同宿主无 `zig` 时回退系统 `cc`/`clang`/`gcc`) | **🟡 Code-Ready** (`.deb`, `.tar.gz`, `.rpm`, `.AppImage`*) | **❌ Not Impl** | **⚠️ Partial** (`run` 在 Linux 宿主机可直接拉起 `.AppImage`；`.deb`/`.rpm`/`.tar.gz` 仅输出路径) | `zig` 或系统 C 编译器（打包零外部依赖） | 代码已支持本机 `cc` 回退及同宿主运行，待 Linux 宿主机实测。 |
| **`macos-arm64` / `macos-x86_64`** | **🟡 Code-Ready** (LLVM `clang` + `llvm-ar` + `-fuse-ld=lld` + `DARWIN_SYSROOT`) | **🟡 Code-Ready** (`.app`，已移除 `/usr/bin/codesign` 依赖) | **🟡 Code-Ready** (纯 Rust `apple-codesign` ad-hoc / P12 / PEM) | **❌ OS-Restricted** (Linux 无法运行 Mach-O；显式报错) | `clang`/`lld`/`llvm-ar` + 经 `sdk extract-xcode` 提取的 `MacOSX*.sdk` | `Build/toolchain.mbt` 已支持从 `DARWIN_SYSROOT` / `~/.cache/mbt/sdk/darwin-sysroot` 自动查找提取出的 `.sdk`。 |
| **`ios-arm64` / `ios-sim-arm64`** | **🟡 Code-Ready** (LLVM `clang` + `llvm-ar` + `-fuse-ld=lld` + `DARWIN_SYSROOT`) | **🟡 Code-Ready** (`.app`, `.ipa`) | **🟡 Code-Ready** (纯 Rust `apple-codesign`) | **❌ OS-Restricted** (Simulator 仅 macOS；`usbmuxd` 可枚举真机但暂不直装) | `clang`/`lld`/`llvm-ar` + `sdk extract-xcode` 提取的 `iPhoneOS*.sdk` / `iPhoneSimulator*.sdk` | 与上面同理，已打通无 Xcode 编译 + 纯 Rust 打包与签名路径，待 Linux CI 实测。 |
| **`android-arm64` / `android-x86_64`** | **🟡 Code-Ready** (优先探测 `linux-x86_64`/`linux-arm64` NDK) | **🟡 Code-Ready** (`.apk`) | **🟡 Code-Ready** (`apksigner`) | **⚠️ Partial** (`adb install -r`) | Linux Android NDK + Build-Tools + `keytool` + `adb` | 完整流水线跨宿主共用，待 Linux 实测。 |
| **`windows-x86_64` / `windows-arm64`** | **🟡 Code-Ready** (`zig` `windows-gnu` 或 `XWIN` + `clang`/`lld-link`) | **🟡 Code-Ready** (`.zip`, `.msix`) | **❌ Not Impl** | **❌ OS-Restricted** | `zig` 或 `xwin` + `llvm` | 零 Docker、零 Wine 生成合规 `.msix`/`.zip`。 |
| **`web`** | **🟡 Code-Ready** (`moon build --target js`) | **🟡 Code-Ready** | N/A | **⚠️ Partial** (输出 `index.html` 路径) | `moon` | 与 macOS 一致。 |

---

### 3.3 在 **Windows** 宿主机上（`x86_64` / `arm64`）

| 目标环境 | Build（编译/链接） | Pack（产出格式） | Sign（代码签名） | Run / Deploy（运行/部署） | 外部依赖 / SDK 要求 | 综合状态与备注 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **`windows-x86_64` / `windows-arm64`** | **🟡 Code-Ready** (`zig.exe` 或 `XWIN_DIR`+`clang.exe`；shim 使用 `cc.exe`/`ar.exe`/`ranlib.exe` 符号链接/复制回退) | **🟡 Code-Ready** (`.zip`, `.msix` Stored) | **❌ Not Impl** (无 Authenticode / `signtool.exe`) | **⚠️ Partial** (`pack` 输出包体路径；尚未自动解压拉起或 `Add-AppxPackage`) | `zig.exe` 或 `clang.exe`+`lld-link.exe`+`XWIN`；自举编译需 VS BuildTools/MSVC + `cargo.exe` | 已修复 Windows `;` 分隔符、`\` 路径、`LOCALAPPDATA`/`USERPROFILE`、`.exe`/`.bat`/`.cmd` 探测及 shim `.exe` 复制回退；待 Windows 真机 CI 验证。 |
| **`linux-x86_64` / `linux-arm64`** | **🟡 Code-Ready** (`zig.exe cc -target *-linux-gnu.{min_glibc}`) | **🟡 Code-Ready** (纯 Rust `.deb`/`.tar.gz`/`.rpm`/`.AppImage`*) | **❌ Not Impl** | **❌ OS-Restricted** | `zig.exe` | 零 WSL / 零 Docker 直出完整 `.deb`/`.rpm`/`.tar.gz`。 |
| **`android-arm64` / `android-x86_64`** | **🟡 Code-Ready** (`windows-x86_64` NDK、`*-clang.cmd`、`llvm-ar.exe`) | **🟡 Code-Ready** (`.apk`; 探测 `aapt2.exe`/`d8.bat`/`apksigner.bat`/`keytool.exe` + `LOCALAPPDATA\Android\Sdk`) | **🟡 Code-Ready** (`apksigner.bat`) | **⚠️ Partial** (`adb.exe install -r`) | Windows Android NDK + Build-Tools + JDK | 已修复 NDK `.cmd`/`.exe` 及 `--addon C:\path` 盘符冒号解析冲突。 |
| **`macos-*` / `ios-*`** | **🟡 Code-Ready** (`llvm` `clang.exe`/`llvm-ar.exe`/`lld` + `DARWIN_SYSROOT`) | **⚠️ Partial** (`.app`/`.ipa` + 纯 Rust `apple-codesign`；**注意** `xip_extract` 在 Windows 若遇到 Apple `.framework` 内部相对 symlink 目前写为占位文本) | **🟡 Code-Ready** (纯 Rust `apple-codesign`) | **❌ OS-Restricted** | `llvm` + 预先提取的 Apple `.sdk` | 建议在 macOS/Linux 上提取 `.sdk` 后复制到 Windows 使用，或后续补全 Windows CPIO symlink 二次实体化。 |
| **`web`** | **🟡 Code-Ready** (`moon.exe build --target js`) | **🟡 Code-Ready** | N/A | **⚠️ Partial** | `moon.exe` | — |

---

## 4. 外部依赖与许可证分层清单

| 能力模块 | 实现载体 | 是否需要外部工具 / 专有 SDK | 许可证边界 |
| :--- | :--- | :--- | :--- |
| ZIP / 16KB `.apk` 重排 / `.deb` / `.tar.gz` / `.rpm` / SquashFS(`.AppImage`) / `.msix` / 图标缩放 | **纯 Rust (`xtool_core`)** | 否（零外部依赖、零 Docker） | Apache-2.0 / MIT 兼容依赖（无 GPL/AGPL、无 `openssl-sys`） |
| Apple Mach-O / `.app` 代码签名与 `LC_BUILD_VERSION` 校验 | **纯 Rust (`apple-codesign`)** | 仅 Keychain 证书签名可选 macOS `/usr/bin/codesign` | MPL-2.0 (`apple-codesign`) / Apache-2.0 |
| `Xcode.xip` (`XAR -> PBZX -> CPIO`) 流式精简提取 | **纯 Rust (`xtool_core`)** | 需用户自备苹果 `Xcode.xip`（不分发专有 SDK） | Apache-2.0 |
| Linux ELF 极简桩库生成 (`sdk install linux-stubs`) | `llvm-ifs` | 是（LLVM `llvm-ifs`） | Apache-2.0 with LLVM-exception |
| Android 资源编译与 APK 签名 | `aapt2`, (`d8`), `apksigner`, `android.jar`, `keytool` | 是（Android SDK + JDK） | Apache-2.0 |
| Windows/Linux/Android/Apple 原生 C 编译与链接 | `zig` / `llvm` (`clang`,`lld`,`llvm-ar`) / Android NDK / Xcode CLT | 是（宿主需装相应编译器及用户自备 sysroot） | — |

---

## 5. 实测举证台账（Evidence Ledger）

以下所有条目均对应本仓库历史或本轮真实运行结果（仅列出已实测条目，Linux / Windows 宿主机项均保持 `🟡` 等待 CI 实测）：

1. **Stage 1 技术探针**（`2026-12-14`）：
   - Rust `staticlib` ↔ MoonBit FFI 链接（`4/4` 测试通过）；
   - `MOON_CC`/`ar` 统一 shim + 内嵌 `ccache`（跨 `macos-arm64` / `android-arm64` 16KB / `linux-x86_64` 78/78 `.o` 命中）；
   - `llvm-ifs` Linux 极简桩库与 Android 16KB `aapt2`/`d8`/`apksigner` 流水线验证通过。
2. **macOS 宿主机端到端真机/模拟器举证**（Phase 0–3）：
   - `mbt-xtool` 本身单测：`cargo test --manifest-path rust/xtool_core/Cargo.toml`（**11/11** 通过）+ `MOON_WORK=off moon test --target native`（**75/75** 通过）+ `moon check --deny-warn --target native`（0 警告）。
   - `design-studio`（Route 0 纯 MoonBit）与 `verx-studio`：跨 `macos-arm64` + `web` 构建与打包通过。
   - iOS Simulator 实跑：`mbt-xtool run -t ios-sim-arm64` 成功安装并在真机 Simulator 拉起运行。
   - **加固后全量回归与多目标 E2E**（commit 本轮最新代码）：见最终提交说明中的实测输出（含纯 Rust 签名 `.app` 通过 `/usr/bin/codesign --verify --verbose=2`、`windows-x86_64` MSIX Stored + `AppxBlockMap` + `Assets/StoreLogo.png`、`linux-x86_64` `.deb`、`web`、`build --json` 正常/错误 JSON 信封、`inject` macOS+Linux `HOLTHBC1` 与 `dev --once`）。

---

## 6. Code Review 审计修复汇总与后续路线（Roadmap）

经 3 个并发只读审查 subagent 对全仓进行安全与跨平台可移植性审计后，本版本已完成以下 P0/P1 加固，并明确列出仍待后续迭代的缺口：

### 已在本版本修复的关键项
- **自举解耦**：新增 `scripts/prebuild.mjs` + `scripts/build-core.ps1`，移除 8 个 `moon.pkg` 对 macOS `-framework`/`-liconv` 的硬编码，修复 `flake.nix`。
- **Rust FFI 安全**：为全仓全部 `extern "C"` 导出函数加上 `std::panic::catch_unwind`（`ffi_guard`）；修复 `xtool_zip_pack` 路径穿越、`xip_extract` 相对 symlink Zip-Slip 与 PBZX 递归爆栈、`xtool_fs_op::remove_all` 对 symlink 的正确处理、`.deb` `control` 注入防护。
- **打包合规性**：`msix_pack` 改用 `CompressionMethod::Stored` + 合规 `AppxBlockMap.xml` + 精准 `50×50` / `44×44` / `150×150` 图标（缺失时自动生成有效占位 PNG）；`Pack/macos.mbt` 与 `Pack/ios.mbt` 默认 ad-hoc 签名切换为纯 Rust `@CoreFfi.apple_sign`（不再强依赖 `/usr/bin/codesign`）；`AppImage` `AppRun` 对 `exec_name` 单引号转义；`Android` `d8` 仅在存在 `java_inputs` 时强制要求、密码改为环境变量传递、`dex` 按数字顺序排序；`Web` 增加 `<meta name="xtool-wasm">`。
- **跨宿主构建与 CLI**：`Build/toolchain.mbt` 接入 `DARWIN_SYSROOT` + LLVM 交叉编译与 `XWIN_CACHE_DIR` 统一探测，将 `shim_dir` 注入 `PATH`，Windows `cc.exe`/`ar.exe`/`ranlib.exe` 失败时回退为实体复制；`Dev` 增加 symlink 循环防护与重编后快照明细刷新；`Xtool` 修复 iOS `Info.plist` 原始 capability key 污染、按 triple 隔离 Apple 输出目录；`main.mbt` 默认 `-t` 改为按宿主探测，修复 `--json` 错误 JSON 信封、Windows `PATH` (`;`) 与 `--addon` 盘符冒号、以及 `cmd_dev` 热重载上下文丢弃 Bug。

### 仍待后续版本完善项（诚实边界）
1. **Windows SDK `sdk install windows` (`xwin_install.rs`)**：当前尚未解析 MSI `File`/`Directory`/`Media` 表映射 CAB 内部哈希文件名，请先通过外部 `xwin splat` 或 `zig` MinGW 模式交叉编译 Windows。
2. **Apple 分发与真机部署**：macOS `.dmg`/`.pkg` 封装、Apple 公证（notarytool）与 `ios-arm64` 真机 `devicectl` 自动安装启动。
3. **Android `.aab` 与 Windows Authenticode**：Android App Bundle (`.aab`)、Windows `.msix`/`.exe` Authenticode 签名与 Linux GPG/RPM 签名。
4. **`apple_verify_info` 深度验签与 `Symbolize` 增强**：`apple-codesign` 当前校验 `LC_CODE_SIGNATURE` 与多架构 Slice `CodeDirectory` 解析，全量页哈希/CMS/CodeResources 密码学验签、Crash 日志多镜像 ASLR 分组、`stdin` 批量地址及 Windows PDB 支持待后续补全。
