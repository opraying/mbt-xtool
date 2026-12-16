# `mx` (`opraying/xtool`) 跨宿主 × 跨目标编译打包支持矩阵与签名凭据规范

> 本文档严格依据 [`opraying/xtool`](../moon.mod) 当前实现与多平台真实环境实测结果编写，明确区分**已实测举证（Verified）**、**代码就绪待扩展实测（Code-Ready）**、**部分可用（Partial）**与**操作系统硬限制（OS-Only）**。

---

## 1. 状态图例与举证分级

| 状态标识 | 含义 | 判定标准 |
| :--- | :--- | :--- |
| **✅ Verified** | **已实测举证** | 在对应宿主机或目标运行环境通过单元测试、编译打包、签名校验及真实执行验证，台账见 [第 6 节](#6-实测举证台账evidence-ledger)。 |
| **🟡 Code-Ready** | **代码已就绪（待扩展实测）** | 跨平台路径、编译器 shim、纯 Rust 打包/签名与 SDK 探测逻辑均已落地并过单测；同管线部分架构或外置 sysroot 组合待补充真机实测。 |
| **⚠️ Partial** | **部分可用 / 有前置条件** | 核心流程已通，但部分部署或宿主工具存在外部前提条件（如 Web 本地静态托管、`devicectl` 真机证书）。 |
| **❌ OS-Only** | **受宿主 OS 硬限制** | 仅目标 OS 提供对应工具链或运行环境（如 macOS 独占 `hdiutil`/`productbuild`/`xcrun notarytool`/`xcrun simctl`）。 |

---

## 2. 宿主机自举矩阵（构建与测试 `mx` 自身）

[`scripts/prebuild.mbtx`](../scripts/prebuild.mbtx) 根据宿主 OS/架构、`MBT_XTOOL_CORE_LIB` 与 `scripts/core-manifest.json` 自动向 `opraying/xtool/CoreFfi` 注入 Rust `xtool_core` 静态库与系统链接参数（消费方无需安装 Rust）：

| 宿主机 | Rust Core 构建/获取载体 | 系统链接参数（`scripts/prebuild.mbtx`） | 状态 | 实测结论与注意事项 |
| :--- | :--- | :--- | :--- | :--- |
| **macOS** (`arm64` / `x86_64`) | `./scripts/build-core.sh` → `libxtool_core.a`（或 Release 预编包） | `-framework Security -framework CoreFoundation -liconv` | **✅ Verified** | 主开发机实测：`cargo test` **20/20**、`moon check --deny-warn` 0 警告、`moon test --target native` **111/111**、release stripped `mx`（**15 MB**）与全 CLI E2E 通过。 |
| **Linux** (`aarch64` / `x86_64`) | `./scripts/build-core.sh`（或 Release 预编包 / `zig cc` 交叉编译） | `-lpthread -ldl -lm` | **✅ Verified** | `mbt-linux-ci:latest`（`linux/aarch64` Docker）实测：`moon check --deny-warn` 0 警告、`moon test --target native`、`moon build --release`、CLI E2E 与产物运行通过。 |
| **Windows** (`x86_64` / `arm64`) | `powershell -File scripts/build-core.ps1`（`+crt-static` → `xtool_core.lib`） | `ws2_32.lib bcrypt.lib crypt32.lib ncrypt.lib ole32.lib shell32.lib userenv.lib ntdll.lib advapi32.lib secur32.lib` | **✅ Verified** | Windows 11 x64（VS 2022 BuildTools `vcvars64.bat` MSVC）实测：`moon check --deny-warn` 0 警告、`moon build --release`、`moon test --target native` 与 CLI E2E 通过；WOW64 下优先读取 `PROCESSOR_ARCHITEW6432`。注：MoonBit Windows 原生 runtime 需 MSVC（`cl.exe`）。 |

---

## 3. 分宿主 × 全量目标能力矩阵（3 Hosts × 13 Targets）

目标全集（`-t / --target`，支持逗号多目标并行构建/打包）：
`macos-arm64`, `macos-x86_64`, `macos-universal`, `ios-arm64`, `ios-sim-arm64`, `android-arm64`, `android-x86_64`, `android-universal`, `linux-x86_64`, `linux-arm64`, `windows-x86_64`, `windows-arm64`, `web`。

### 3.1 在 **macOS** 宿主机上（`macos-arm64` 主力实测；`macos-x86_64` 同源工具链）

| 目标环境 | Build（编译/链接） | Pack（产出格式） | Sign / Notarize（签名与公证） | Run / Deploy（运行/部署） | 外部依赖 / SDK 要求 | 综合状态与备注 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **`macos-arm64`** | **✅ Verified** (`xcrun`/CLT `clang` + `ar` + inner `ccache` + Release `-ffile-prefix-map`) | **✅ Verified** (`.app` 保留 `.framework` symlink、LZFSE `.dmg` 3× 重试、`.pkg` `productbuild`、strip+dSYM & `.icns` 原子缓存) | **✅ Verified** (`xattr -cr` + 深层后序由内而外签名 + `--timestamp` + `apple-codesign`/`codesign` + `notarytool`/`stapler` + `.pkg` installer 签名) | **✅ Verified** (直接启动 `.app/Contents/MacOS/<slug>`) | Xcode 或 CommandLineTools | 多款应用、`design-studio` `.app`/`.dmg`/`.pkg` 与 `Holt` `.app` 均通过 `codesign --verify --strict` / `hdiutil verify` / `xar -tf`。 |
| **`macos-x86_64`** | **🟡 Code-Ready** (`-target x86_64-apple-macos...`) | **🟡 Code-Ready** (`.app`, `.dmg`, `.pkg`) | **✅ Verified** (同上，支持 `MX_APPLE_SIGN_IDENTITY` / `MX_APPLE_INSTALLER_SIGN_IDENTITY`) | **✅ Verified** (Rosetta 2 / Intel Mac) | Xcode 或 CommandLineTools | 与 `macos-arm64` 并行构建并可一键合成为 `macos-universal`。 |
| **`macos-universal`** | **✅ Verified** (`with_task_group` 并行构建 `arm64` + `x86_64`) | **✅ Verified** (`lipo` 递归合并主程序与 `Contents/{MacOS,Frameworks,PlugIns,Helpers,XPCServices,Library}` 嵌套 Mach-O，输出 `.app`/`.dmg`/`.pkg`) | **✅ Verified** (合并后重跑 `sign_macos_bundle` 全量由内而外重签 + entitlements + Hardened Runtime；`mx check` 验证双架构 slice) | **✅ Verified** (原生 Apple Silicon / Intel 双架构运行) | Xcode 或 CommandLineTools (`lipo`) | 支持 `-t macos-universal -f app\|dmg\|pkg` 及 `--notarize`。 |
| **`ios-arm64`** | **✅ Verified** (`xcrun --sdk iphoneos`, 默认 `min_os = "16.0"`) | **✅ Verified** (`.app`, `.ipa` 保留 symlink 与嵌套 Mach-O `0755` + `UIApplicationSceneManifest` + `.mobileprovision` CMS 解析与通配符 `application-identifier` 自动展开) | **✅ Verified** (透传 `MX_APPLE_SIGN_IDENTITY` / `[apple].signing`，深层由内而外签名 + `apple-codesign` / `codesign --timestamp`) | **🟡 Code-Ready** (`usbmuxd` 探测真机，`run -t ios-arm64` 调用 `xcrun devicectl` 安装并启动) | Xcode `iPhoneOS.sdk` + 签名证书 + `.mobileprovision` | `.mobileprovision` 纯 MoonBit CMS 解析、`mx check` 校验与 `devicectl` 启动链路均已闭合。 |
| **`ios-sim-arm64`** | **✅ Verified** (`xcrun --sdk iphonesimulator` + `ios-shims`) | **✅ Verified** (`.app`, `.ipa`) | **✅ Verified** (纯 Rust `apple-codesign` ad-hoc) | **✅ Verified** (`xcrun simctl install` + `xcrun simctl launch`) | Xcode + iOS Simulator Runtime | 已通过 Simulator 实测安装并冷启动运行。 |
| **`android-arm64`** | **✅ Verified** (NDK `aarch64-linux-android{api}-clang` + 16KB 页对齐 + `android26-compat.h` + 隔离 `JniHostGen` `--target-dir`) | **✅ Verified** (16KB `.apk` + 零 Gradle `.aab`：支持 `<entry_pkg>/AndroidManifest.xml` XML AST 智能合并保留 `<service>`/`<provider>`/`<queries>`/Deep Link + `BundleConfig.pb` `PAGE_ALIGNMENT_16K` + 媒体免压缩 + `base/native.pb` + 严格 ELF 校验) | **✅ Verified** (`apksigner` v2+v3 / `jarsigner` 自动兼容 RSA & ECDSA；支持 `MX_ANDROID_KEYSTORE` 正式签名与 `~/.android/debug.keystore` 复用) | **✅ Verified** (`adb install -r` + `monkey` + `mx dev` 自动重启；遇到 `.aab` 自动拦截并提示切回 APK) | Android NDK + Build-Tools + JDK (`keytool`, `jarsigner`) | Android 15 模拟器端到端实测通过；`.aab` 打包、`jarsigner -verify` 与 `mx inspect`/`mx check` 全部通过。 |
| **`android-x86_64`** | **🟡 Code-Ready** (NDK `x86_64-linux-android{api}-clang`) | **🟡 Code-Ready** (`.apk`, `.aab` + 自定义 `AndroidManifest.xml` AST 合并) | **🟡 Code-Ready** (`apksigner`, `jarsigner`, Release Keystore env) | **🟡 Code-Ready** (`adb install -r` + `monkey` + `mx dev` 自动重启) | Android NDK + Build-Tools + JDK | 与 `android-arm64` 共用构建/打包/校验流水线，待 x86_64 AVD 补充实测。 |
| **`android-universal`** | **✅ Verified** (`with_task_group` 并行构建 `android-arm64` + `android-x86_64`) | **✅ Verified** (单包多 ABI 零 Gradle `.aab` 默认 / Fat 16KB `.apk` `-f apk`：`base/lib/{arm64-v8a,x86_64}/` + 双 ABI `base/native.pb` + 自定义 Manifest AST 合并) | **✅ Verified** (`jarsigner` / `apksigner` + Release Keystore env；`mx check` 验证双 ABI slice) | **✅ Verified** (`-f apk` 支持 `adb install -r` + `monkey`) | Android NDK + Build-Tools + JDK | 实测通过双 ABI `.aab` 生成、`native.pb` 双架构编码与 `jarsigner -verify`。 |
| **`linux-x86_64`** | **✅ Verified** (`zig cc -target x86_64-linux-gnu.{min_glibc}` + `zig ar`) | **✅ Verified** (`.deb` 自动推导 Debian `Depends`、`.rpm` 自动推导 `<soname>()(64bit)` `Requires`、`.tar.gz`、`.AppImage` 经 `sdk install appimage-runtime` 自动注入 ELF runtime；`GLIBC_*` 上限预检) | **🟡 Code-Ready** (`mx sign --gpg`：`dpkg-sig`/`debsigs`/`rpmsign`/`.asc`，工具缺失才回退 `.asc`，真实报错直接失败) | **❌ OS-Only** (跨宿主仅输出产物路径) | `zig`（零 Docker）；GTK4 链接可选 `llvm-ifs` micro-stubs；GPG 签名需 `gpg` | `mx sdk install appimage-runtime` 实测校验 ELF `e_machine` 并原子落盘。 |
| **`linux-arm64`** | **✅ Verified** (`zig cc -target aarch64-linux-gnu.{min_glibc}`) | **✅ Verified** (`.deb`, `.rpm`, `.tar.gz`, `.AppImage`) | **🟡 Code-Ready** (`mx sign --gpg`) | **✅ Verified** (交叉产物已在 Linux `aarch64` 容器通过 `dpkg -i` 安装并直接运行) | `zig`（GTK4 可选 `llvm-ifs`） | Holt `linux-arm64` triple 亦正确产出 `_arm64.deb` / `.aarch64.rpm`。 |
| **`windows-x86_64`** | **✅ Verified** (`zig cc x86_64-windows-gnu` 与 `xwin`+`clang`+`lld-link` 均支持 + Release `-fdebug-compilation-dir` & `-ffile-prefix-map`) | **✅ Verified** (`.zip`, `.msix` 64 KiB Deflate + XSD `<Capabilities>` + `PackageDependency`；`winui3` 支持 `self-contained`/`framework`/`framework-bootstrap`) | **🟡 Code-Ready** (`mx sign --win`：`MX_WINDOWS_SIGN_COMMAND` HSM / `osslsigncode` `0600` 原子密码文件 + 3 节点 RFC 3161 TSA 容灾) | **✅ Verified** (WinUI 3 自包含与合并 `.rsrc` 产物已在 Win11 & 干净 Win10 VM 验证通过) | `zig` 或 `xwin` + `llvm`；WinUI 3 需 `mx sdk install winappsdk --accept-ms-license` | 跨宿主 Range 下载单架构 WinAppSDK MSIX；纯 Rust `.rsrc` 树合并与 `HOLTHBC1` 尾块顺序闭环。 |
| **`windows-arm64`** | **🟡 Code-Ready** (`zig` `aarch64-windows-gnu` 或 `xwin` + `clang`) | **✅ Verified** (`.zip`, `.msix`) | **🟡 Code-Ready** (`osslsigncode` / HSM) | **🟡 Code-Ready** | `zig` 或 `xwin` + `llvm` | 打包架构正确映射为 `arm64`（含 `Holt` `windows-arm64`）。 |
| **`web`** | **✅ Verified** (`moon build --target js`) | **✅ Verified** (`index.html`, `manifest.webmanifest`, hashed `.js`/`.wasm`, icons) | N/A | **⚠️ Partial** (输出 `index.html` 路径) | `moon` | 多项目实测与 CLI 回归通过。 |

---

### 3.2 在 **Linux** 宿主机上（Docker `linux/aarch64` 已实测；`linux/x86_64` 同构）

| 目标环境 | Build（编译/链接） | Pack（产出格式） | Sign（代码签名） | Run / Deploy（运行/部署） | 外部依赖 / SDK 要求 | 综合状态与备注 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **`linux-arm64` / `linux-x86_64`** | **✅ Verified**（同架构可回退系统 `gcc`/`cc`；跨架构严格要求 `zig`，fail-closed） | **✅ Verified** (`.deb`, `.rpm`, `.tar.gz`, `.AppImage`) | **🟡 Code-Ready** (`mx sign --gpg`：`dpkg-sig`/`debsigs`/`rpmsign`/`.asc`) | **✅ Verified** (`dpkg -i` 安装运行及二进制/`.AppImage` 直接拉起) | `zig`（跨架构必需）或同架构 C 编译器（打包零 Docker） | `.rpm` 自动推导 `<soname>()(64bit)` 依赖；`extra_libs` 自动生成 `LD_LIBRARY_PATH` 包装。 |
| **`macos-arm64` / `macos-x86_64`** | **🟡 Code-Ready** (`clang` + `llvm-ar` + `-fuse-ld=lld` + `DARWIN_SYSROOT`) | **✅ Verified** (`.app` 经 `mx inject --target macos` 实测；`.dmg`/`.pkg`/`macos-universal` 需 macOS 宿主工具) | **✅ Verified** (纯 Rust `apple-codesign` 支持 ad-hoc / `MX_APPLE_P12` / PEM；已于 macOS `codesign --verify --strict` 复验通过) | **❌ OS-Only** | `clang`/`lld`/`llvm-ar` + 用户自备 `DARWIN_SYSROOT` | Linux 宿主机产出的签名 `.app` 在 macOS 通过 `/usr/bin/codesign --verify --strict --verbose=2`。 |
| **`macos-universal`** | **🟡 Code-Ready** (双架构并行编译) | **❌ OS-Only** (`lipo` / `ditto` / `hdiutil` / `productbuild` 仅 macOS) | **🟡 Code-Ready** (`apple-codesign`) | **❌ OS-Only** | macOS 宿主机 | 需在 macOS 宿主机合并 Fat Mach-O 与公证。 |
| **`ios-arm64` / `ios-sim-arm64`** | **🟡 Code-Ready** (`clang` + `llvm-ar` + `-fuse-ld=lld` + `iPhoneOS*.sdk`) | **🟡 Code-Ready** (`.app`, `.ipa` 保留 symlink 与 `0755`) | **✅ Verified** (纯 Rust `apple-codesign` P12/PEM/ad-hoc) | **❌ OS-Only** (`simctl`/`devicectl` 仅 macOS) | `clang`/`lld`/`llvm-ar` + `iPhoneOS*.sdk` | `Pack` 与 `Sign` 脱离 `/usr/bin/codesign`，待配齐 Linux 上外置 Apple `.sdk` 实测编译。 |
| **`android-arm64` / `android-x86_64`** | **🟡 Code-Ready** (`linux-x86_64`/`linux-arm64` NDK) | **🟡 Code-Ready** (16KB `.apk`, 16KB `.aab`) | **🟡 Code-Ready** (`apksigner` / `jarsigner` + `MX_ANDROID_KEYSTORE`) | **🟡 Code-Ready** (`adb install -r` + `monkey`) | Linux Android NDK + Build-Tools + JDK | 全流程共享代码，待 Linux Android SDK runner 补充实测。 |
| **`windows-x86_64` / `windows-arm64`** | **✅ Verified**（`windows-x86_64` 已在 Ubuntu 24.04 + `xwin` + `clang-19`/`lld-link` 实测；自动执行纯 MoonBit `normalize_xwin_sysroot` 与 `-idirafter`） | **✅ Verified** (`.zip` 自包含 WinUI 3 已在真实 Windows 11 宿主冷启动出窗；`.msix` 与 Linux 共享纯 Rust 打包逻辑) | **🟡 Code-Ready** (`osslsigncode` `0600` 密码文件 / `MX_WINDOWS_SIGN_COMMAND` HSM) | **❌ OS-Only** | `zig` 或 `xwin` + `llvm` (`clang-19`+) | 与 macOS 同源纯 Rust 打包与 `.rsrc` 嵌入；WinAppSDK DLL 按 `AppxManifest.xml` `<Path>` 大小写无关匹配并嵌入 `RT_MANIFEST`。 |
| **`web`** | **✅ Verified** (`moon build --target js`) | **✅ Verified** (`index.html` 等完整产出) | N/A | **⚠️ Partial** | `moon` | 已在 Linux Docker 中实测 `pack -t web --release` 通过。 |

---

### 3.3 在 **Windows** 宿主机上（Windows 11 `x86_64` + VS 2022 MSVC 已实测）

| 目标环境 | Build（编译/链接） | Pack（产出格式） | Sign（代码签名） | Run / Deploy（运行/部署） | 外部依赖 / SDK 要求 | 综合状态与备注 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **`windows-x86_64` / `windows-arm64`** | **✅ Verified**（同架构 MSVC `cl.exe`+`lib.exe`；跨架构需 `zig.exe` 或 `xwin`+`clang`） | **✅ Verified** (`.zip`, `.msix` 64 KiB Deflate + WinUI 3) | **✅ Verified** (`mx sign --win`：`signtool.exe` 10.0.26100 + DigiCert RFC 3161 TSA 已在 Win11 实签通过；支持 `MX_WINDOWS_CERT_SHA1` 证书存储 / `.pfx` / HSM) | **✅ Verified** (`run -t windows-*` 直接启动 `.exe` 或自动解压 `.zip` 启动并继承退出码) | VS 2022 MSVC（同架构）或 `zig.exe`/`xwin` | Windows 11 实测 `new` → `build` → `pack -f zip\|msix` → `run` → Authenticode 实签全链路通过；支持 Win11/Win10 WinUI 3 自包含与 Bootstrap。 |
| **`linux-x86_64` / `linux-arm64`** | **✅ Verified**（Win11 `zig.exe cc` 交叉编译 `linux-x86_64` 已在 Ubuntu 24.04 Docker 实测通过；`mbt-linux` stub 路径支持 `/` 归一与空格引号） | **✅ Verified** (`.deb`/`.rpm`/`.tar.gz`/`.AppImage`, 实测 Win11 产 `.deb`/`.tar.gz`/`.rpm`/`.AppImage` 并在 Docker 完成 `rpm` 与 `--appimage-extract` 验证) | **🟡 Code-Ready** (`mx sign --gpg` 若安装 Gpg4win) | **❌ OS-Only** | `zig.exe`（打包与 `inject` 零外部依赖） | 纯 Rust `.tar.gz`/`.deb`/`.rpm`/`.AppImage` 与 `HOLTHBC1` 尾块注入已在 Windows 11 实测通过。 |
| **`android-arm64` / `android-x86_64`** | **🟡 Code-Ready** (`windows-x86_64` NDK `*-clang.cmd` + `llvm-ar.exe`) | **🟡 Code-Ready** (`.apk`, `.aab`; 自动探测 `aapt2.exe`/`apksigner.bat`) | **🟡 Code-Ready** (`apksigner.bat` / `jarsigner.exe` + `MX_ANDROID_KEYSTORE`) | **🟡 Code-Ready** (`adb.exe install -r` + `monkey`) | Windows Android NDK + Build-Tools + JDK | 已兼容 `.cmd`/`.exe` 及盘符冒号路径，待 Windows Android SDK 节点实测。 |
| **`macos-arm64` / `macos-x86_64` / `ios-*`** | **🟡 Code-Ready** (`clang.exe`/`llvm-ar.exe`/`lld` + `-platform_version` + `DARWIN_SYSROOT`) | **✅ Verified** (`inject --target macos` 已在 Win11 实测输出 `.app`；`xip_extract` 非 Unix 自动二次软链实体化) | **✅ Verified** (纯 Rust `apple-codesign`；已在 Win11 实测签出 `WinSignedMac.app`) | **❌ OS-Only** | `llvm` + 用户自备 Apple `.sdk` | `macos-universal` / `.dmg` / `.pkg` / 公证仅限 macOS 宿主机。 |
| **`web`** | **✅ Verified** (`moon.exe build --target js`) | **✅ Verified** (`index.html` 等完整产出) | N/A | **⚠️ Partial** | `moon.exe` | 已在 Windows 11 实测 `pack -t web --release` 通过。 |

---

## 4. 证书、密钥与系统密钥链读取规范（Credentials, Env & Keychain）

`mx` 遵循「**CLI 参数 > 环境变量 > 系统密钥链/标准目录 > 开发默认回退**」四级优先级；所有密码/私钥均避免进入进程 `argv` 或错误日志（自动脱敏 `[REDACTED]`），并在需要文件传参时以 `open(O_CREAT, 0600)` 原子写入系统临时目录后 `defer` 清除。

| 平台 / 场景 | CLI 参数 / Manifest | 环境变量（自动回退/覆盖） | 系统密钥链 / 标准目录探测 | 安全与防呆保证 |
| :--- | :--- | :--- | :--- | :--- |
| **Apple 代码签名（Keychain / P12 / PEM）** | `[apple].signing`<br>`mx sign --p12/--password/--cert-pem/--key-pem` | `MX_APPLE_SIGN_IDENTITY`（覆盖 `[apple].signing`）<br>`MX_APPLE_P12`、`MX_APPLE_P12_PASSWORD`<br>`MX_APPLE_CERT_PEM`、`MX_APPLE_KEY_PEM` | macOS Keychain（`codesign` 直接读取，`mx doctor` 经 `security find-identity -v -p codesigning` 统计可用身份数，不打印私钥） | 跨平台 Linux/Windows 支持纯 Rust `apple-codesign` 读取 `.p12`/PEM；macOS Keychain 模式自动由内而外递归签名并附 `--timestamp` |
| **Apple `.pkg` 安装包签名** | `Pack.pack_macos_pkg(installer_identity~)` | `MX_APPLE_INSTALLER_SIGN_IDENTITY`（如 `"Developer ID Installer: ..."` 或 `"3rd Party Mac Developer Installer: ..."`） | macOS Keychain | 自动透传至单架构与 `macos-universal` 的 `productbuild --sign` |
| **Apple iOS Provisioning Profile** | `[apple.ios].mobileprovision` | `MX_APPLE_MOBILEPROVISION`（覆盖 manifest） | — | 纯 MoonBit CMS 解析 + Bundle ID 匹配校验 + 通配符 `TEAMID.*` 自动展开为 `TEAMID.<bundle_id>` 写入 entitlements |
| **Apple 公证（`mx sign --notarize`）** | `--keychain-profile`<br>`--notary-key` / `--notary-key-id` / `--notary-issuer` | `MX_NOTARY_PROFILE`<br>`MX_NOTARY_KEY`（回退 `APP_STORE_CONNECT_PRIVATE_KEY`）<br>`MX_NOTARY_KEY_ID`（回退 `APP_STORE_CONNECT_KEY_ID`）<br>`MX_NOTARY_ISSUER`（回退 `APP_STORE_CONNECT_ISSUER_ID`） | 省略 `--notary-key` 时自动按 Apple 官方顺序发现 `AuthKey_<key_id>.p8`：<br>`./private_keys/` → `~/.appstoreconnect/private_keys/` → `~/.private_keys/` → `~/private_keys/` | 自动剥离末尾斜杠防止污染 `.app/`；支持 `.app`/`.dmg`/`.pkg`/`.zip`；拒绝日志自动脱敏 `key_path`/`key_id`/`issuer_id`/`keychain_profile` |
| **Android Release / Debug Keystore** | `Pack.AndroidPackSpec` | `MX_ANDROID_KEYSTORE`<br>`MX_ANDROID_KEYSTORE_PASS`（回退 `MX_KEYSTORE_PASSWORD`）<br>`MX_ANDROID_KEY_ALIAS`<br>`MX_ANDROID_KEY_PASS`（默认同 keystore 密码） | 未设 release keystore 时优先复用 `~/.android/debug.keystore`，否则原子生成 `~/.cache/mbt/xtool/debug.keystore` | 设了 `MX_ANDROID_KEYSTORE` 但缺 alias/密码时 fail-closed 报错；`apksigner`/`jarsigner` 全程 `-storepass:env` / `env:` 传密（零 argv 暴露） |
| **Windows Authenticode（`mx sign --win`）** | `--p12` / `--password` / `--cert-sha1` / `--sign-command` / `--tsa` | `MX_WINDOWS_SIGN_COMMAND`（HSM/Azure Trusted Signing `%1` 模板）<br>`MX_WINDOWS_CERT_PATH`（回退 `MX_WINDOWS_PFX`）<br>`MX_WINDOWS_CERT_PASSWORD`（回退 `MX_WINDOWS_PFX_PASSWORD`）<br>`MX_WINDOWS_CERT_SHA1`（Windows 证书存储指纹） | Windows 证书存储（`signtool /sha1`）+ 自动探测 Windows Kits `signtool.exe` | Unix 位置参数 `$1`、Windows `cmd.exe /D /V:OFF` + `%MX_SIGN_ARTIFACT%` 防命令注入；`osslsigncode` `open(0600)` 临时 `-readpass` 文件 + `defer` 必删；3 节点 RFC 3161 TSA 自动容灾 |
| **Linux 包签名（`mx sign --gpg`）** | `--gpg-key` / `--detached` | `MX_GPG_KEY` | 系统 `gpg-agent` 密钥环 | 已安装 `dpkg-sig`/`debsigs`/`rpmsign` 失败时直接报错不静默降级；仅工具缺失时回退 `.asc` |

---

## 5. 外部依赖与许可证分层清单

| 能力模块 | 实现载体 | 是否需要外部工具 / 专有 SDK | 许可证边界 |
| :--- | :--- | :--- | :--- |
| ZIP / 16KB `.apk` 重排 / Symlink ZIP / `.deb` / `.tar.gz` / `.rpm` / SquashFS(`.AppImage`) / `.msix` / PE `.rsrc` 合并 / 图标缩放 | **纯 Rust (`xtool_core`)** | 否（零外部依赖、零 Docker） | Apache-2.0 / MIT 兼容依赖（无 GPL/AGPL、无 `openssl-sys`） |
| XML 1.0 / Apple XML+Binary `bplist00` / `.mobileprovision` CMS / Android `AXML`+`resources.arsc` / `.desktop` / `BundleConfig.pb` | **纯 MoonBit** | 否（零外部依赖） | Apache-2.0 |
| Apple Mach-O / `.app` 代码签名与 `LC_BUILD_VERSION` 校验 | **纯 Rust (`apple-codesign`)** | 仅 Keychain 证书签名使用 macOS `/usr/bin/codesign` | MPL-2.0 (`apple-codesign`) / Apache-2.0 |
| `Xcode.xip` (`XAR -> PBZX -> CPIO`) 流式精简提取 | **纯 Rust (`xtool_core`)** | 需用户自备苹果 `Xcode.xip`（不分发专有 SDK） | Apache-2.0 |
| Windows MSVC/WinSDK 拉取 (`mx sdk install windows`) | **委托 `xwin` CLI** (`XWIN_BIN` 或 `PATH`) + **纯 MoonBit 归一化** (`CoreFfi.normalize_xwin_sysroot`) | 需安装 `xwin` 并明确传 `--accept-ms-license` | MIT / Apache-2.0 |
| Windows App SDK 运行时拉取与 PE `RT_MANIFEST` 嵌入 | **纯 Rust (`xtool_core`)** | 需访问 NuGet（或传 `--source` 本地 MSIX/Nupkg）并明确传 `--accept-ms-license` | Microsoft Windows App SDK License |
| Linux ELF 极简桩库生成 (`mx sdk install linux-stubs`) | `llvm-ifs` | 是（LLVM `llvm-ifs`） | Apache-2.0 with LLVM-exception |
| Android 资源编译与 APK/AAB 签名 | `aapt2`, (`d8`), `apksigner`, `android.jar`, `keytool`, `jarsigner` | 是（Android SDK + JDK） | Apache-2.0 |
| 原生 C 编译与链接 | `zig` / `llvm` / MSVC (`cl.exe`) / Android NDK / Xcode CLT | 是（宿主需装对应编译器及用户自备 sysroot） | — |

---

## 6. 实测举证台账（Evidence Ledger）

以下均对应本仓库实际运行观测到的验证记录：

1. **macOS (`arm64`) 宿主机与跨平台验证**：
   - Rust `xtool_core` 单测：**20/20** 通过（含 `zip` 16KB 对齐 + symlink `0o120777`、`pe_manifest` `.rsrc` 树合并 / PE32 / Authenticode 清理、`winappsdk` HTTP Range HEAD 405 降级与 CRC-32 / EOCD 校验、`msix` 64 KiB Deflate、`xip_extract` 软链实体化、`apple_sign` `arches` 切片解析）。
   - MoonBit 套件：`MOON_WORK=off moon check --deny-warn --target native`（0 警告）、`moon test --target native`（**128/128** 通过）、`package-audit` 通过、`api-diff` 零破坏性变更；`mx inspect` 内存级覆盖全部 12 种产物格式（`.app`/`.dmg`/`.pkg`/`.ipa`/`.apk`/`.aab`/`.deb`/`.rpm`/`.AppImage`/`.tar.gz`/`.zip`/`.msix`，零 `/tmp` 解压）并经 `geminidock` 两轮只读审计清零 `P0/P1`；`mx doctor` 并行探测耗时从 `1970ms` 优化至 `~292ms`（6.7×）。
   - **Round-1 & Round-2 外部 Gemini App 对抗性审计**：完成两轮全仓代码审计并全部闭环修复（架构评分 `8.7 → 9.0/10`，生产就绪度 `7.1 → 8.1+ → 0.6.5+` 加固）。
   - **macOS `.app`/`.dmg`/`.pkg`/`.ipa` 与 `macos-universal` 实测**：通过 `codesign --verify --strict`、`hdiutil verify`、`xar -tf`、`lipo` 合并、`.framework` 软链保留回归测试，以及真实 `.dmg` UDIF `koly` 与 `.ipa`/`.pkg` `mx inspect --json` 校验。
   - **WinUI 3 自包含（Win11 + 干净 Win10 VM）与 Framework/Bootstrap 实测**：通过 `mx sdk install winappsdk --version 1.8 --arch x64 --accept-ms-license` 单架构 Range 拉取 `Microsoft.WindowsAppSDK.Runtime`（`24` DLL / `946` 类 + `resources.pri` + `Bootstrap.dll`），交叉产出 `self-contained` (`ui`, `~21 MB` zip) 与 `framework` `.msix`，在 Windows 11 与干净 Windows 10（build 19044，无运行时/无 VC++）均实测正常启动。
   - **iOS Simulator & Android 15 Emulator 端到端实跑**：
     - iOS Simulator（`ios-sim-arm64`）安装冷启动运行通过。
     - Android 15（`android-35`, `arm64-v8a`）模拟器：`mx devices --json` 识别 `emulator-5554`；`mx pack -t android-arm64 --release` 产出 16KB 对齐 `.apk`（`zipalign -c -P 16 4`、`apksigner verify` 通过）与零 Gradle `.aab`（`BundleConfig.pb` `PAGE_ALIGNMENT_16K`、`jarsigner -verify`、`mx inspect` 通过）；`mx run -t android-arm64 --release` 自动安装并拉起应用。
   - **Linux `AppImage` Runtime 实测**：`mx sdk install appimage-runtime` 下载官方 `type2-runtime` 并校验 ELF `e_machine` 后原子落盘。
2. **Linux (`aarch64` & `ubuntu:24.04 x86_64`) 宿主机、CI 与目标实测**：
   - 2-Runner GitHub Actions 流水线实跑（参见 [`docs/GITHUB_ACTIONS.md`](GITHUB_ACTIONS.md)）：`ubuntu-24.04`（`web` Pages + `linux-x86_64` `.deb`/`.tar.gz` + `windows-x86_64` `xwin` WinUI 3 `.zip`）与 `macos-15`（`macos-arm64` `.dmg`）4 端全量发布通过；产出的 `.deb` 在 `ubuntu:24.04` Docker `xvfb` 下 GTK4 真实出窗，交叉产出的 `.zip` 在真实 Windows 11 宿主验证 15 个 WinRT DLL 注入完整并正常运行无崩溃。
   - 宿主机自举与 CLI E2E：`moon check --deny-warn`、`moon test --target native`、`moon build --release`、`.deb`/`.rpm`/`.tar.gz`/`web` 打包、以及 Linux 上用纯 Rust `apple-codesign` 签出的 `LinuxSignedMac.app` 拷回 macOS 通过 `/usr/bin/codesign --verify --strict --verbose=2`。
3. **Windows 11 (`x86_64`) 宿主机与目标实测**：
   - 宿主机自举与全端交叉发布：VS 2022 MSVC + `xtool_core.lib`（`+crt-static`）全量构建与单测通过；`mx pack -t windows-x86_64 --release -f zip|msix`（`.msix` 通过 `mx inspect` 215 文件 + 15 WinRT DLL 校验，`.zip` 在交互式桌面出窗 0 崩溃）、`mx sign --win`（`signtool.exe` 10.0.26100 + DigiCert RFC 3161 TSA）、`mx pack -t web --release` 与 `mx pack -t linux-x86_64 --release`（`.deb`/`.tar.gz`/`.rpm`/`.AppImage` 全部打包通过并在 `ubuntu:24.04` Docker 通过 `rpm -qip` 与 `--appimage-extract` 验证）；`inject --target linux --embed-trailer` 与 `inject --target macos`（纯 Rust 签名 `WinSignedMac.app`）实测通过。

---

## 7. 后续演进路线（诚实边界）

1. **单包多 ABI Android 产物**：支持将 `[android].abis = ["arm64-v8a", "x86_64"]` 合并输出至单一 Fat APK / Multi-ABI AAB（`v0.7.0`）。
2. **Web `[web].coop_coep` 静态托管头与旧哈希清理**：生成 `_headers` 并在重打包前清理旧 `<slug>.*.js`。
3. **真机/真实证书扩展实测**：iOS 真机 Developer 证书下实跑 `mx run -t ios-arm64`（`devicectl`）、Linux/Windows 外置 `DARWIN_SYSROOT` 全链编译、以及真实 GPG 密钥的 `.deb`/`.rpm` 仓库签名验证。
4. **`apple_verify_info` 深度密码学验签**：全量页哈希 / CMS / CodeResources 深度校验。
