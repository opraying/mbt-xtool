///|
/// Cross-compilation SDK, sysroot, stub, and LLVM tool readiness discovery and installation.

///|
#derive(Debug)
pub(all) suberror SdkError {
  SdkError(String)
}

///|
pub impl Show for SdkError with fn output(self, logger) {
  let SdkError(msg) = self
  logger.write_string("SdkError(\{msg})")
}

///|
#derive(Eq, Debug)
pub(all) struct SdkEntry {
  id : String
  target : String
  installed : Bool
  path : String
  version : String
  detail : String
  install_hint : String
}

///|
fn join_path(a : String, b : String) -> String {
  if a.length() == 0 {
    return b
  }
  if b.length() == 0 {
    return a
  }
  if b.has_prefix("/") {
    return b
  }
  let left = if a.has_suffix("/") {
    a.clamped_view(start=0, end=a.length() - 1).to_owned()
  } else {
    a
  }
  "\{left}/\{b}"
}

///|
fn parent_dir(path : String) -> String? {
  let clean = if path.length() > 1 && path.has_suffix("/") {
    path.clamped_view(start=0, end=path.length() - 1).to_owned()
  } else {
    path
  }
  match clean.rev_find("/") {
    Some(0) => Some("/")
    Some(i) => Some(clean.clamped_view(start=0, end=i).to_owned())
    None => None
  }
}

///|
fn non_empty_env(name : String) -> String? {
  match @env.get_env_var(name) {
    Some(v) => {
      let t = v.trim().to_owned()
      if t.length() > 0 {
        Some(t)
      } else {
        None
      }
    }
    None => None
  }
}

///|
fn home_dir() -> String {
  match non_empty_env("HOME") {
    Some(h) => h
    None => non_empty_env("USERPROFILE").unwrap_or("")
  }
}

///|
fn first_line(s : String) -> String {
  for raw in s.split("\n") {
    let t = raw.trim().to_owned()
    if t.length() > 0 {
      return t
    }
  }
  ""
}

///|
async fn path_exists(path : String) -> Bool {
  if path.length() == 0 {
    return false
  }
  @fs.exists(path) catch {
    _ => false
  }
}

///|
async fn is_dir(path : String) -> Bool {
  if path.length() == 0 {
    return false
  }
  let kind_opt : @fs.FileKind? = Some(@fs.kind(path, follow_symlink=true)) catch {
    _ => None
  }
  match kind_opt {
    Some(Directory) => true
    _ => false
  }
}

///|
async fn is_executable_file(path : String) -> Bool {
  if path.length() == 0 {
    return false
  }
  let kind_opt : @fs.FileKind? = Some(@fs.kind(path, follow_symlink=true)) catch {
    _ => None
  }
  match kind_opt {
    Some(Regular) =>
      match @async.platform {
        Windows => true
        _ => @fs.can_execute(path) catch { _ => false }
      }
    _ => false
  }
}

///|
async fn list_dir_safe(path : String) -> Array[String] {
  @fs.readdir(path, sort=false) catch {
    _ => []
  }
}

///|
async fn run_cmd(cmd : String, args : Array[String]) -> (Int32, String, String) {
  let res = @process.run(
    cmd,
    args,
    stdin=Empty,
    stdout=Collect,
    stderr=Collect,
    accepted_exit_code=_ => true,
  ) catch {
    _ => return (127, "", "")
  }
  (
    res.exit_code,
    @utf8.decode_lossy(res.stdout_binary()),
    @utf8.decode_lossy(res.stderr_binary()),
  )
}

///|
async fn find_in_dir(dir : String, name : String) -> String? {
  if dir.length() == 0 {
    return None
  }
  let cand = join_path(dir, name)
  if is_executable_file(cand) {
    return Some(cand)
  }
  if @async.platform is Windows && !name.has_suffix(".exe") {
    let exe_cand = join_path(dir, "\{name}.exe")
    if is_executable_file(exe_cand) {
      return Some(exe_cand)
    }
  }
  None
}

///|
async fn find_in_path(name : String) -> String? {
  let sep = match @async.platform {
    Windows => ";"
    _ => ":"
  }
  match non_empty_env("PATH") {
    Some(path_env) =>
      for raw in path_env.split(sep) {
        let dir = raw.trim().to_owned()
        if dir.length() > 0 {
          if find_in_dir(dir, name) is Some(found) {
            return Some(found)
          }
        }
      }
    None => ()
  }
  None
}

///|
fn nix_store_name_suffix(entry : String) -> String {
  match entry.find("-") {
    Some(i) => entry.clamped_view(start=i + 1, end=entry.length()).to_owned()
    None => entry
  }
}

///|
async fn latest_nix_store_bin(
  name_fragment : String,
  bin_name : String,
) -> String? {
  if !is_dir("/nix/store") {
    return None
  }
  let entries = list_dir_safe("/nix/store")
  let mut best_suffix = ""
  let mut best_path : String? = None
  for entry in entries {
    if entry.has_suffix(".drv") || !entry.contains(name_fragment) {
      continue
    }
    let cand = "/nix/store/\{entry}/bin/\{bin_name}"
    if is_executable_file(cand) {
      let suffix = nix_store_name_suffix(entry)
      if best_path is None || suffix > best_suffix {
        best_suffix = suffix
        best_path = Some(cand)
      }
    }
  }
  best_path
}

///|
fn parse_dotted_ints(s : String) -> Array[Int32] {
  let nums : Array[Int32] = []
  let mut cur = 0
  let mut in_num = false
  for ch in s {
    if ch >= '0' && ch <= '9' {
      cur = cur * 10 + (ch.to_int() - '0'.to_int())
      in_num = true
    } else if in_num {
      nums.push(cur)
      cur = 0
      in_num = false
    }
  }
  if in_num {
    nums.push(cur)
  }
  nums
}

///|
fn compare_version_names(a : String, b : String) -> Int32 {
  let va = parse_dotted_ints(a)
  let vb = parse_dotted_ints(b)
  let n = if va.length() < vb.length() { va.length() } else { vb.length() }
  for i in 0..<n {
    if va[i] != vb[i] {
      return va[i].compare(vb[i])
    }
  }
  if va.length() != vb.length() {
    return va.length().compare(vb.length())
  }
  a.compare(b)
}

///|
fn pick_highest_version_name(names : Array[String]) -> String? {
  let mut best : String? = None
  for name in names {
    match best {
      None => best = Some(name)
      Some(cur) => if compare_version_names(name, cur) > 0 { best = Some(name) }
    }
  }
  best
}

///|
async fn discover_zig_bin() -> String? {
  match non_empty_env("ZIG") {
    Some(p) if is_executable_file(p) => return Some(p)
    _ => ()
  }
  if find_in_path("zig") is Some(p) {
    return Some(p)
  }
  latest_nix_store_bin("zig", "zig")
}

///|
async fn discover_llvm_bin(tool_name : String) -> String? {
  if non_empty_env("DEV_LLVM_BIN") is Some(dir) {
    if find_in_dir(dir, tool_name) is Some(p) {
      return Some(p)
    }
  }
  if find_in_path(tool_name) is Some(p) {
    return Some(p)
  }
  if latest_nix_store_bin("dev-llvm", tool_name) is Some(p) {
    return Some(p)
  }
  let brew_cand = "/opt/homebrew/opt/llvm/bin/\{tool_name}"
  if is_executable_file(brew_cand) {
    return Some(brew_cand)
  }
  None
}

///|
async fn probe_apple_sdks(home : String) -> Array[SdkEntry] {
  let entries : Array[SdkEntry] = []
  let mac_hint = "Install Xcode or Xcode Command Line Tools (`xcode-select --install`)"
  let ios_hint = "Install Xcode with iOS platform SDK"
  let darwin_hint = "Populate portable Darwin sysroot at ~/.cache/mbt/sdk/darwin-sysroot"

  if @async.platform is MacOS {
    let (mc, mout, _) = run_cmd("xcrun", ["--sdk", "macosx", "--show-sdk-path"])
    let mut mac_path = first_line(mout)
    let (_, mver_out, _) = run_cmd("xcrun", [
      "--sdk", "macosx", "--show-sdk-version",
    ])
    let mut mac_ver = first_line(mver_out)
    let mut mac_detail = "xcrun --sdk macosx"
    let mut mac_ok = mc == 0 && is_dir(mac_path)
    if !mac_ok {
      let clt_sdk = "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"
      if is_dir(clt_sdk) {
        mac_ok = true
        mac_path = clt_sdk
        mac_ver = ""
        mac_detail = "CommandLineTools MacOSX.sdk"
      } else {
        mac_detail = "macOS SDK not found via xcrun or CommandLineTools"
      }
    }
    entries.push({
      id: "apple-macos-sdk",
      target: "macos",
      installed: mac_ok,
      path: mac_path,
      version: mac_ver,
      detail: mac_detail,
      install_hint: mac_hint,
    })

    let (ic, iout, _) = run_cmd("xcrun", [
      "--sdk", "iphoneos", "--show-sdk-path",
    ])
    let ios_path = first_line(iout)
    let (_, iver_out, _) = run_cmd("xcrun", [
      "--sdk", "iphoneos", "--show-sdk-version",
    ])
    let ios_ver = first_line(iver_out)
    let ios_ok = ic == 0 && is_dir(ios_path)
    entries.push({
      id: "apple-ios-sdk",
      target: "ios",
      installed: ios_ok,
      path: ios_path,
      version: ios_ver,
      detail: if ios_ok {
        "xcrun --sdk iphoneos"
      } else {
        "iPhoneOS SDK not found via xcrun"
      },
      install_hint: ios_hint,
    })
  } else {
    entries.push({
      id: "apple-macos-sdk",
      target: "macos",
      installed: false,
      path: "",
      version: "",
      detail: "Xcode SDK requires macOS host (or portable darwin-sysroot)",
      install_hint: mac_hint,
    })
    entries.push({
      id: "apple-ios-sdk",
      target: "ios",
      installed: false,
      path: "",
      version: "",
      detail: "Xcode iPhoneOS SDK requires macOS host",
      install_hint: ios_hint,
    })
  }

  let darwin_candidates : Array[String] = []
  if non_empty_env("DARWIN_SYSROOT") is Some(v) {
    darwin_candidates.push(v)
  }
  if non_empty_env("MACOS_SYSROOT") is Some(v) {
    darwin_candidates.push(v)
  }
  if home.length() > 0 {
    darwin_candidates.push(join_path(home, ".cache/mbt/sdk/darwin-sysroot"))
  }
  let mut darwin_path = ""
  for cand in darwin_candidates {
    if is_dir(cand) {
      darwin_path = cand
      break
    }
  }
  if darwin_path.length() == 0 && darwin_candidates.length() > 0 {
    darwin_path = darwin_candidates[darwin_candidates.length() - 1]
  }
  let darwin_ok = darwin_path.length() > 0 && is_dir(darwin_path)
  entries.push({
    id: "apple-darwin-sysroot",
    target: "macos,ios",
    installed: darwin_ok,
    path: darwin_path,
    version: "",
    detail: if darwin_ok {
      "portable Darwin sysroot cache present"
    } else {
      "optional portable Darwin sysroot cache not populated"
    },
    install_hint: darwin_hint,
  })
  entries
}

///|
async fn discover_android_sdk_root(home : String) -> String {
  let candidates : Array[String] = []
  if non_empty_env("ANDROID_HOME") is Some(v) {
    candidates.push(v)
  }
  if non_empty_env("ANDROID_SDK_ROOT") is Some(v) {
    candidates.push(v)
  }
  candidates.push("/opt/homebrew/share/android-commandlinetools")
  if home.length() > 0 {
    candidates.push(join_path(home, "Library/Android/sdk"))
    candidates.push(join_path(home, "Android/Sdk"))
  }
  for c in candidates {
    if is_dir(c) {
      return c
    }
  }
  ""
}

///|
async fn probe_android_sdks(home : String) -> Array[SdkEntry] {
  let entries : Array[SdkEntry] = []
  let sdk_root = discover_android_sdk_root(home)

  // NDK
  let mut ndk_path = ""
  let mut ndk_ver = ""
  let env_ndk_opt = match non_empty_env("ANDROID_NDK_HOME") {
    Some(v) => Some(v)
    None =>
      match non_empty_env("ANDROID_NDK_ROOT") {
        Some(v) => Some(v)
        None => non_empty_env("NDK_HOME")
      }
  }
  match env_ndk_opt {
    Some(env_ndk) if is_dir(env_ndk) => ndk_path = env_ndk
    _ =>
      if sdk_root.length() > 0 {
        let ndk_parent = join_path(sdk_root, "ndk")
        if pick_highest_version_name(list_dir_safe(ndk_parent)) is Some(ver) {
          let cand = join_path(ndk_parent, ver)
          if is_dir(cand) {
            ndk_path = cand
            ndk_ver = ver
          }
        } else {
          let bundle = join_path(sdk_root, "ndk-bundle")
          if is_dir(bundle) {
            ndk_path = bundle
          }
        }
      }
  }
  let ndk_ok = ndk_path.length() > 0 &&
    is_dir(join_path(ndk_path, "toolchains/llvm/prebuilt"))
  entries.push({
    id: "android-ndk",
    target: "android",
    installed: ndk_ok,
    path: ndk_path,
    version: ndk_ver,
    detail: if ndk_ok {
      "Android LLVM NDK ready"
    } else {
      "Android NDK not found under ANDROID_NDK_HOME or ANDROID_HOME/ndk"
    },
    install_hint: "Install Android NDK via `sdkmanager \"ndk;27.2.12479018\"` or set ANDROID_NDK_HOME",
  })

  // Build tools
  let mut bt_path = ""
  let mut bt_ver = ""
  if sdk_root.length() > 0 {
    let bt_parent = join_path(sdk_root, "build-tools")
    if pick_highest_version_name(list_dir_safe(bt_parent)) is Some(ver) {
      let cand = join_path(bt_parent, ver)
      if is_dir(cand) {
        bt_path = cand
        bt_ver = ver
      }
    }
  }
  let missing_bt : Array[String] = []
  for tool in ["aapt2", "d8", "zipalign", "apksigner"] {
    let in_bt = if bt_path.length() > 0 {
      find_in_dir(bt_path, tool)
    } else {
      None
    }
    let resolved = match in_bt {
      Some(p) => Some(p)
      None => find_in_path(tool)
    }
    if resolved is None {
      missing_bt.push(tool)
    }
  }
  let bt_ok = missing_bt.is_empty()
  entries.push({
    id: "android-build-tools",
    target: "android",
    installed: bt_ok,
    path: bt_path,
    version: bt_ver,
    detail: if bt_ok {
      "aapt2, d8, zipalign, apksigner ready"
    } else {
      "missing build-tools: " + missing_bt.join(", ")
    },
    install_hint: "Install Android build-tools via `sdkmanager \"build-tools;35.0.0\"`",
  })

  // Platform android.jar
  let mut plat_path = ""
  let mut plat_ver = ""
  if sdk_root.length() > 0 {
    let plat_parent = join_path(sdk_root, "platforms")
    if pick_highest_version_name(list_dir_safe(plat_parent)) is Some(ver) {
      let jar = join_path(join_path(plat_parent, ver), "android.jar")
      if path_exists(jar) {
        plat_path = jar
        plat_ver = ver
      }
    }
  }
  let plat_ok = plat_path.length() > 0
  entries.push({
    id: "android-platform",
    target: "android",
    installed: plat_ok,
    path: plat_path,
    version: plat_ver,
    detail: if plat_ok {
      "android.jar available"
    } else {
      "platforms/*/android.jar not found"
    },
    install_hint: "Install Android platform via `sdkmanager \"platforms;android-35\"`",
  })

  entries
}

///|
async fn probe_linux_and_windows_sdks(home : String) -> Array[SdkEntry] {
  let entries : Array[SdkEntry] = []
  let zig_opt = discover_zig_bin()
  let mut zig_ver = ""
  let mut zig_path = ""
  if zig_opt is Some(zp) {
    zig_path = zp
    let (code, out, err) = run_cmd(zp, ["version"])
    if code == 0 {
      let s = first_line(out)
      zig_ver = if s.length() > 0 { s } else { first_line(err) }
    }
  }

  entries.push({
    id: "linux-zig",
    target: "linux-x86_64,linux-arm64",
    installed: zig_opt is Some(_),
    path: zig_path,
    version: zig_ver,
    detail: if zig_opt is Some(_) {
      "zig cc Linux cross-compiler ready"
    } else {
      "zig not found via ZIG, PATH, or /nix/store"
    },
    install_hint: "Install Zig >= 0.14 or set ZIG=/path/to/zig",
  })

  let stubs_path = match non_empty_env("LINUX_STUBS_DIR") {
    Some(p) => p
    None =>
      if home.length() > 0 {
        join_path(home, ".cache/mbt/sdk/linux-stubs")
      } else {
        ""
      }
  }
  let mut stubs_file_count = 0
  let stubs_arches : Array[String] = []
  if is_dir(stubs_path) {
    for entry in list_dir_safe(stubs_path) {
      let child = join_path(stubs_path, entry)
      if !is_dir(child) {
        stubs_file_count += 1
      }
    }
    for arch_name in ["x86_64", "aarch64"] {
      let arch_dir = join_path(stubs_path, arch_name)
      if is_dir(arch_dir) {
        let sub_entries = list_dir_safe(arch_dir)
        if !sub_entries.is_empty() {
          stubs_file_count += sub_entries.length()
          stubs_arches.push(arch_name)
        }
      }
    }
  }
  let stubs_ok = stubs_file_count > 0
  let stubs_detail = if stubs_ok {
    if stubs_arches.is_empty() {
      "ELF micro-stubs cache populated (\{stubs_file_count} entries)"
    } else {
      let arches_str = stubs_arches.join(", ")
      "ELF micro-stubs cache populated (\{stubs_file_count} entries; \{arches_str})"
    }
  } else {
    "ELF micro-stubs cache not populated"
  }
  entries.push({
    id: "linux-stubs",
    target: "linux-x86_64,linux-arm64",
    installed: stubs_ok,
    path: stubs_path,
    version: "",
    detail: stubs_detail,
    install_hint: "Generate via `mx linux-stubs --mbt-linux <dir> --out ~/.cache/mbt/sdk/linux-stubs/<arch>`",
  })

  // Windows xwin
  let xwin_path = match non_empty_env("XWIN_DIR") {
    Some(p) => p
    None =>
      match non_empty_env("XWIN_SDK_DIR") {
        Some(p) => p
        None =>
          match non_empty_env("XWIN_CACHE_DIR") {
            Some(p) => p
            None =>
              if home.length() > 0 {
                join_path(home, ".cache/mbt/sdk/xwin")
              } else {
                ""
              }
          }
      }
  }
  let xwin_ok = is_dir(xwin_path) &&
    (
      is_dir(join_path(xwin_path, "crt/include")) ||
      is_dir(join_path(xwin_path, "sdk/include")) ||
      !list_dir_safe(xwin_path).is_empty()
    )
  entries.push({
    id: "windows-xwin",
    target: "windows-x86_64,windows-arm64",
    installed: xwin_ok,
    path: xwin_path,
    version: "",
    detail: if xwin_ok {
      "MSVC/WinSDK xwin sysroot ready"
    } else {
      "optional xwin MSVC/WinSDK cache not populated (zig MinGW fallback available)"
    },
    install_hint: "Optional: `xwin --accept-license splat --output ~/.cache/mbt/sdk/xwin` and set XWIN_DIR",
  })

  // Windows zig MinGW
  let mut mingw_path = ""
  let mut mingw_ok = false
  if zig_path.length() > 0 {
    let real_zig = @fs.realpath(zig_path) catch { _ => zig_path }
    if parent_dir(real_zig) is Some(bin_dir) {
      if parent_dir(bin_dir) is Some(zig_root) {
        let cand = join_path(zig_root, "lib/zig/libc/mingw")
        if is_dir(cand) {
          mingw_ok = true
          mingw_path = cand
        }
      }
    }
    if !mingw_ok {
      mingw_ok = true
      mingw_path = zig_path
    }
  }
  entries.push({
    id: "windows-zig-mingw",
    target: "windows-x86_64,windows-arm64",
    installed: mingw_ok,
    path: mingw_path,
    version: zig_ver,
    detail: if mingw_ok {
      "zig cc MinGW-w64 (windows-gnu) ready"
    } else {
      "zig not found for Windows MinGW cross-compilation"
    },
    install_hint: "Install Zig >= 0.14 or set ZIG=/path/to/zig",
  })

  // Windows App SDK runtime cache
  let wasdk_path = match discover_winappsdk_dir() {
    Some(p) => p
    None => resolve_out_dir_with_default(None, "winappsdk/1.8/x64")
  }
  let wasdk_ok = match discover_winappsdk_dir() {
    Some(_) => true
    None => false
  }
  entries.push({
    id: "windows-winappsdk",
    target: "windows-x86_64,windows-arm64",
    installed: wasdk_ok,
    path: wasdk_path,
    version: if wasdk_ok {
      "1.8"
    } else {
      ""
    },
    detail: if wasdk_ok {
      "Windows App SDK runtime ready (self-contained & framework MSIX)"
    } else {
      "optional Windows App SDK runtime cache not populated (required for ui_backend = \"winui3\")"
    },
    install_hint: "Run `mx sdk install winappsdk --version 1.8 --arch x64 --accept-ms-license`",
  })

  // Linux AppImage type2-runtime cache
  let ai_x64 = discover_appimage_runtime(arch="x86_64")
  let ai_arm = discover_appimage_runtime(arch="aarch64")
  let (ai_ok, ai_path) = match (ai_x64, ai_arm) {
    (Some(p), _) => (true, p)
    (None, Some(p)) => (true, p)
    (None, None) =>
      (
        false,
        resolve_out_dir_with_default(None, "appimage/runtime-x86_64") catch {
          _ => ""
        },
      )
  }
  entries.push({
    id: "linux-appimage-runtime",
    target: "linux-x86_64,linux-arm64",
    installed: ai_ok,
    path: ai_path,
    version: if ai_ok {
      "type2-runtime"
    } else {
      ""
    },
    detail: if ai_ok {
      "AppImage ELF type2-runtime cached for self-executing AppImages"
    } else {
      "optional AppImage ELF runtime not cached (AppImages will be SquashFS-only until installed)"
    },
    install_hint: "Run `mx sdk install appimage-runtime --arch x86_64` (or `--arch aarch64`)",
  })

  entries
}

///|
async fn probe_llvm_sdks() -> Array[SdkEntry] {
  let entries : Array[SdkEntry] = []
  let specs : Array[(String, String, String, String)] = [
    ("llvm-clang", "clang", "all", "Install LLVM/Clang or set DEV_LLVM_BIN"),
    (
      "llvm-ifs", "llvm-ifs", "linux-x86_64,linux-arm64", "Install LLVM (llvm-ifs) or set DEV_LLVM_BIN for Linux ELF stubs",
    ),
    (
      "llvm-rc", "llvm-rc", "windows-x86_64,windows-arm64", "Install LLVM (llvm-rc) or set DEV_LLVM_BIN for Windows .res resources",
    ),
    (
      "llvm-symbolizer", "llvm-symbolizer", "all", "Install LLVM (llvm-symbolizer) or set DEV_LLVM_BIN",
    ),
  ]
  for spec in specs {
    let (id, bin_name, target, hint) = spec
    match discover_llvm_bin(bin_name) {
      Some(p) => {
        let (_, out, err) = run_cmd(p, ["--version"])
        let ver = {
          let s = first_line(out)
          if s.length() > 0 {
            s
          } else {
            first_line(err)
          }
        }
        entries.push({
          id,
          target,
          installed: true,
          path: p,
          version: ver,
          detail: "\{bin_name} ready",
          install_hint: hint,
        })
      }
      None =>
        entries.push({
          id,
          target,
          installed: false,
          path: "",
          version: "",
          detail: "\{bin_name} not found via DEV_LLVM_BIN, PATH, Nix, or Homebrew",
          install_hint: hint,
        })
    }
  }
  entries
}

///|
/// Probes readiness of Apple, Android, Linux, Windows, and LLVM cross-compilation SDKs/tools.
pub async fn list_sdks() -> Array[SdkEntry] {
  let home = home_dir()
  let mut apple_items : Array[SdkEntry] = []
  let mut android_items : Array[SdkEntry] = []
  let mut lin_win_items : Array[SdkEntry] = []
  let mut llvm_items : Array[SdkEntry] = []
  @async.with_task_group(group => {
    group.spawn_bg(() => apple_items = probe_apple_sdks(home))
    group.spawn_bg(() => android_items = probe_android_sdks(home))
    group.spawn_bg(() => lin_win_items = probe_linux_and_windows_sdks(home))
    group.spawn_bg(() => llvm_items = probe_llvm_sdks())
  })
  let entries : Array[SdkEntry] = []
  for batch in [apple_items, android_items, lin_win_items, llvm_items] {
    for item in batch {
      entries.push(item)
    }
  }
  entries
}

///|
/// Formats SDK readiness entries for human-readable CLI output.
pub fn format_sdks_text(entries : Array[SdkEntry]) -> String {
  let mut installed_count = 0
  for e in entries {
    if e.installed {
      installed_count += 1
    }
  }
  let sb = StringBuilder()
  sb.write_string("mx sdk (\{installed_count}/\{entries.length()} installed)\n")
  for e in entries {
    let badge = if e.installed { "installed" } else { "missing  " }
    sb.write_string("  [\{badge}] \{e.id} (\{e.target})")
    if e.version.length() > 0 {
      sb.write_string(" (\{e.version})")
    }
    if e.path.length() > 0 {
      sb.write_string(" -> \{e.path}")
    }
    if e.detail.length() > 0 {
      sb.write_string(" : \{e.detail}")
    }
    sb.write_char('\n')
    if !e.installed && e.install_hint.length() > 0 {
      sb.write_string("              hint: \{e.install_hint}\n")
    }
  }
  sb.to_string()
}

///|
/// Formats SDK readiness entries as a JSON string.
pub fn format_sdks_json(entries : Array[SdkEntry]) -> String {
  let mut installed_count = 0
  let items : Array[Json] = []
  for e in entries {
    if e.installed {
      installed_count += 1
    }
    items.push(
      Json::object({
        "id": Json::string(e.id),
        "target": Json::string(e.target),
        "installed": Json::boolean(e.installed),
        "path": Json::string(e.path),
        "version": Json::string(e.version),
        "detail": Json::string(e.detail),
        "install_hint": Json::string(e.install_hint),
      }),
    )
  }
  Json::object({
    "count": Json::number(entries.length().to_double()),
    "installed": Json::number(installed_count.to_double()),
    "sdks": Json::array(items),
  }).stringify(indent=2)
}

///|
fn resolve_out_dir_with_default(
  out_dir : String?,
  default_subpath : String,
) -> String raise SdkError {
  match out_dir {
    Some(p) if !p.trim().is_empty() => p.trim().to_owned()
    _ => {
      let home = home_dir()
      if home.is_empty() {
        raise SdkError("HOME is not set; pass explicit out_dir")
      }
      join_path(join_path(home, ".cache/mbt/sdk"), default_subpath)
    }
  }
}

///|
fn parse_sdk_json_object(
  raw : String,
  context : String,
) -> Map[String, Json] raise SdkError {
  let parsed = @json.parse(raw) catch {
    err => raise SdkError("invalid JSON from \{context}: \{err}")
  }
  guard parsed is Object(obj) else {
    raise SdkError("expected JSON object from \{context}")
  }
  guard obj.get("ok") is Some(True) else {
    raise SdkError("\{context} returned ok=false")
  }
  obj
}

///|
fn is_windows_host_sync() -> Bool {
  match @env.get_env_var("OS") {
    Some(os) if os == "Windows_NT" => true
    _ =>
      @env.get_env_var("WINDIR") is Some(_) ||
      @env.get_env_var("SystemRoot") is Some(_)
  }
}

///|
fn find_in_path_sync(bin_name : String) -> String? {
  match non_empty_env("PATH") {
    None => None
    Some(path_env) => {
      let win = is_windows_host_sync()
      let sep = if win { ";" } else { ":" }
      let suffixes : Array[String] = if win &&
        !bin_name.has_suffix(".exe") &&
        !bin_name.has_suffix(".bat") &&
        !bin_name.has_suffix(".cmd") {
        ["", ".exe", ".bat", ".cmd"]
      } else {
        [""]
      }
      for raw in path_env.split(sep) {
        let dir = raw.trim().to_owned()
        if dir.is_empty() {
          continue
        }
        for ext in suffixes {
          let cand = join_path(dir, "\{bin_name}\{ext}")
          let ok = @CoreFfi.fs_is_file(cand) catch { _ => false }
          if ok {
            return Some(cand)
          }
        }
      }
      None
    }
  }
}

///|
fn resolve_llvm_ifs_sync(explicit : String?) -> String raise SdkError {
  if explicit is Some(raw) && !raw.trim().is_empty() {
    let p = raw.trim().to_owned()
    let ok = @CoreFfi.fs_is_file(p) catch { _ => false }
    if ok {
      return p
    }
    raise SdkError("llvm-ifs not found at '\{p}'")
  }
  if non_empty_env("DEV_LLVM_BIN") is Some(dir) {
    let names = if is_windows_host_sync() {
      ["llvm-ifs.exe", "llvm-ifs"]
    } else {
      ["llvm-ifs"]
    }
    for name in names {
      let cand = join_path(dir, name)
      let ok = @CoreFfi.fs_is_file(cand) catch { _ => false }
      if ok {
        return cand
      }
    }
  }
  if find_in_path_sync("llvm-ifs") is Some(p) {
    return p
  }
  if (@CoreFfi.fs_is_dir("/nix/store") catch { _ => false }) {
    let entries = @CoreFfi.fs_list_dir("/nix/store") catch { _ => [] }
    let mut best_suffix = ""
    let mut best_path : String? = None
    for entry in entries {
      if entry.has_suffix(".drv") || !entry.contains("dev-llvm") {
        continue
      }
      let cand = "/nix/store/\{entry}/bin/llvm-ifs"
      let ok = @CoreFfi.fs_is_file(cand) catch { _ => false }
      if ok {
        let suffix = nix_store_name_suffix(entry)
        if best_path is None || suffix > best_suffix {
          best_suffix = suffix
          best_path = Some(cand)
        }
      }
    }
    if best_path is Some(p) {
      return p
    }
  }
  let brew_cand = "/opt/homebrew/opt/llvm/bin/llvm-ifs"
  if (@CoreFfi.fs_is_file(brew_cand) catch { _ => false }) {
    return brew_cand
  }
  raise SdkError(
    "llvm-ifs not found (pass llvm_ifs_bin, set DEV_LLVM_BIN, or install llvm-ifs in PATH / /nix/store)",
  )
}

///|
/// Extracts an Apple `Xcode.xip` (`XAR -> PBZX -> CPIO`) into `out_dir` (default `~/.cache/mbt/sdk/darwin-sysroot`).
pub fn extract_xcode_xip(
  xip_path : String,
  out_dir~ : String? = None,
  slim~ : Bool = true,
) -> String raise SdkError {
  if xip_path.trim().is_empty() {
    raise SdkError("xip_path must not be empty")
  }
  let target_dir = resolve_out_dir_with_default(out_dir, "darwin-sysroot")
  let spec = Json::object({
    "xip_path": Json::string(xip_path),
    "out_dir": Json::string(target_dir),
    "slim": Json::boolean(slim),
  })
  let raw = @CoreFfi.xip_extract(spec.stringify()) catch {
    err => raise SdkError("xip_extract failed: \{err}")
  }
  let obj = parse_sdk_json_object(raw, "xip_extract")
  match obj.get("out_dir") {
    Some(String(s)) => s
    _ => target_dir
  }
}

///|
fn normalize_winappsdk_arch(arch : String) -> String {
  match arch.trim().to_lower() {
    "arm64" | "aarch64" => "arm64"
    _ => "x64"
  }
}

///|
/// Discovers a populated Windows App SDK runtime directory from `WINAPPSDK_DIR`,
/// `MBT_WINAPPSDK_DIR`, or `~/.cache/mbt/sdk/winappsdk/<version>/<arch>`.
pub fn discover_winappsdk_dir(
  version~ : String = "1.8",
  arch~ : String = "x64",
) -> String? {
  let ver = if version.trim().is_empty() {
    "1.8"
  } else {
    version.trim().to_owned()
  }
  let norm_arch = normalize_winappsdk_arch(arch)
  let override_candidates : Array[String] = []
  if non_empty_env("WINAPPSDK_DIR") is Some(p) {
    override_candidates.push(p)
  }
  if non_empty_env("MBT_WINAPPSDK_DIR") is Some(p) {
    override_candidates.push(p)
  }
  for cand in override_candidates {
    let dir_ok = @CoreFfi.fs_is_dir(cand) catch { _ => false }
    if dir_ok {
      let has_meta = @CoreFfi.fs_is_file(join_path(cand, "winappsdk-meta.json")) catch {
        _ => false
      }
      let has_dll = @CoreFfi.fs_is_file(
        join_path(cand, "Microsoft.WindowsAppRuntime.dll"),
      ) catch {
        _ => false
      }
      let has_manifest = @CoreFfi.fs_is_file(
        join_path(cand, "AppxManifest.xml"),
      ) catch {
        _ => false
      }
      if has_meta || has_dll || has_manifest {
        return Some(cand)
      }
    }
  }
  let home = match non_empty_env("HOME") {
    Some(h) => h
    None => non_empty_env("USERPROFILE").unwrap_or("")
  }
  if home.length() > 0 {
    let managed = join_path(
      home,
      ".cache/mbt/sdk/winappsdk/\{ver}/\{norm_arch}",
    )
    let dir_ok = @CoreFfi.fs_is_dir(managed) catch { _ => false }
    if dir_ok {
      // Managed cache requires atomic completion marker winappsdk-meta.json
      let has_meta = @CoreFfi.fs_is_file(
        join_path(managed, "winappsdk-meta.json"),
      ) catch {
        _ => false
      }
      if has_meta {
        return Some(managed)
      }
    }
  }
  None
}

///|
/// Downloads/unpacks Windows App SDK Runtime into `out_dir` (default `~/.cache/mbt/sdk/winappsdk/<version>/<arch>`).
pub fn install_windows_winappsdk(
  version~ : String = "1.8",
  arch~ : String = "x64",
  out_dir~ : String? = None,
  accept_license~ : Bool,
  source_path~ : String? = None,
) -> String raise SdkError {
  if !accept_license {
    raise SdkError(
      "Microsoft Windows App SDK license not accepted: accept_license must be true (--accept-ms-license)",
    )
  }
  let ver = if version.trim().is_empty() {
    "1.8"
  } else {
    version.trim().to_owned()
  }
  let norm_arch = normalize_winappsdk_arch(arch)
  let target_dir = resolve_out_dir_with_default(
    out_dir,
    "winappsdk/\{ver}/\{norm_arch}",
  )
  let obj : Map[String, Json] = {
    "out_dir": Json::string(target_dir),
    "version": Json::string(ver),
    "arch": Json::string(norm_arch),
    "accept_license": Json::boolean(true),
    "mode": Json::string("install"),
  }
  if source_path is Some(sp) && !sp.trim().is_empty() {
    obj["source_path"] = Json::string(sp.trim().to_owned())
  }
  let raw = @CoreFfi.winappsdk_install(Json::object(obj).stringify()) catch {
    err => raise SdkError("winappsdk_install failed: \{err}")
  }
  let resp = parse_sdk_json_object(raw, "winappsdk_install")
  match resp.get("out_dir") {
    Some(String(s)) => s
    _ => target_dir
  }
}

///|
/// Downloads and unpacks MSVC CRT + Windows SDK into `out_dir` (default `~/.cache/mbt/sdk/xwin`).
/// Requires `accept_license=true`.
pub fn install_windows_xwin(
  out_dir~ : String? = None,
  arch~ : Array[String] = ["x86_64"],
  accept_license~ : Bool,
) -> String raise SdkError {
  if !accept_license {
    raise SdkError(
      "Microsoft Windows SDK / MSVC CRT license not accepted: accept_license must be true (see https://aka.ms/vs/17/release/eula)",
    )
  }
  if arch.is_empty() {
    raise SdkError("arch list must not be empty")
  }
  let target_dir = resolve_out_dir_with_default(out_dir, "xwin")
  let spec = Json::object({
    "out_dir": Json::string(target_dir),
    "arch": Json::array(arch.map(fn(a) { Json::string(a) })),
    "accept_license": Json::boolean(true),
  })
  let raw = @CoreFfi.xwin_install(spec.stringify()) catch {
    err => raise SdkError("xwin_install failed: \{err}")
  }
  let obj = parse_sdk_json_object(raw, "xwin_install")
  let resolved_dir = match obj.get("out_dir") {
    Some(String(s)) => s
    _ => target_dir
  }
  if !(@async.platform is Windows) {
    @CoreFfi.normalize_xwin_sysroot(resolved_dir)
  }
  resolved_dir
}

///|
/// Generates ELF micro-stubs from an `mbt-linux` checkout into `out_dir` (default `~/.cache/mbt/sdk/linux-stubs/<arch>`).
pub fn install_linux_stubs(
  mbt_linux_dir : String,
  arch~ : String = "x86_64",
  out_dir~ : String? = None,
  llvm_ifs_bin~ : String? = None,
) -> Array[String] raise SdkError {
  if mbt_linux_dir.trim().is_empty() {
    raise SdkError("mbt_linux_dir must not be empty")
  }
  let clean_arch = if arch.trim().is_empty() {
    "x86_64"
  } else {
    arch.trim().to_owned()
  }
  let target_dir = resolve_out_dir_with_default(
    out_dir,
    "linux-stubs/\{clean_arch}",
  )
  let llvm_ifs = resolve_llvm_ifs_sync(llvm_ifs_bin)
  @Pack.generate_linux_micro_stubs(
    mbt_linux_dir, target_dir, clean_arch, llvm_ifs,
  ) catch {
    @Pack.PackError(msg) => raise SdkError("linux stubs failed: \{msg}")
  }
}

///|
fn normalize_appimage_arch(arch : String) -> String {
  match arch.trim().to_owned().to_lower() {
    "arm64" | "aarch64" => "aarch64"
    _ => "x86_64"
  }
}

///|
/// Discovers a cached AppImage `type2-runtime` ELF binary for `arch` (`x86_64` or `aarch64`),
/// checking `MX_APPIMAGE_RUNTIME` first, then `~/.cache/mbt/sdk/appimage/runtime-<arch>`.
pub fn discover_appimage_runtime(arch~ : String = "x86_64") -> String? {
  if @env.get_env_var("MX_APPIMAGE_RUNTIME") is Some(v) && !v.trim().is_empty() {
    let p = v.trim().to_owned()
    if (@CoreFfi.fs_is_file(p) catch { _ => false }) {
      return Some(p)
    }
  }
  let clean_arch = normalize_appimage_arch(arch)
  let base_dir = resolve_out_dir_with_default(None, "appimage") catch {
    _ => return None
  }
  let cand = join_path(base_dir, "runtime-\{clean_arch}")
  if (@CoreFfi.fs_is_file(cand) catch { _ => false }) {
    Some(cand)
  } else {
    None
  }
}

///|
/// Downloads and verifies the official AppImage `type2-runtime` ELF binary for `arch`
/// into `out_dir` (default `~/.cache/mbt/sdk/appimage/runtime-<arch>`).
pub fn install_appimage_runtime(
  arch~ : String = "x86_64",
  out_dir~ : String? = None,
  url~ : String? = None,
) -> String raise SdkError {
  let clean_arch = normalize_appimage_arch(arch)
  let target_dir = resolve_out_dir_with_default(out_dir, "appimage")
  @CoreFfi.fs_mkdir_all(target_dir) catch {
    err => raise SdkError("mkdir '\{target_dir}': \{err}")
  }
  let dst = join_path(target_dir, "runtime-\{clean_arch}")
  let tmp = "\{dst}.tmp.\{@CoreFfi.unique_token()}"
  let _ = @CoreFfi.fs_remove_all(tmp) catch { _ => () }
  let download_url = match url {
    Some(u) if !u.trim().is_empty() => u.trim().to_owned()
    _ =>
      "https://github.com/AppImage/type2-runtime/releases/download/continuous/runtime-\{clean_arch}"
  }
  let res = @CoreFfi.exec("curl", [
    "-fSL", "--retry", "2", "-o", tmp, download_url,
  ]) catch {
    err => raise SdkError("curl download AppImage runtime failed: \{err}")
  }
  if res.exit_code != 0 {
    let _ = @CoreFfi.fs_remove_all(tmp) catch { _ => () }
    raise SdkError(
      "failed to download AppImage runtime from '\{download_url}': \{(res.stderr + res.stdout).trim().to_owned()}",
    )
  }
  let elf = @CoreFfi.inspect_elf(tmp) catch {
    err => {
      let _ = @CoreFfi.fs_remove_all(tmp) catch { _ => () }
      raise SdkError("inspect downloaded AppImage runtime: \{err}")
    }
  }
  let expected_machine = if clean_arch == "aarch64" { 183 } else { 62 }
  if !elf.is_elf || elf.machine != expected_machine {
    let _ = @CoreFfi.fs_remove_all(tmp) catch { _ => () }
    raise SdkError(
      "downloaded AppImage runtime from '\{download_url}' is not a valid \{clean_arch} ELF binary (is_elf=\{elf.is_elf}, e_machine=\{elf.machine}, expected=\{expected_machine})",
    )
  }
  @CoreFfi.fs_chmod(tmp, 493) catch {
    _ => ()
  }
  @CoreFfi.fs_rename(tmp, dst) catch {
    err => {
      let _ = @CoreFfi.fs_remove_all(tmp) catch { _ => () }
      raise SdkError("install AppImage runtime '\{dst}': \{err}")
    }
  }
  dst
}
