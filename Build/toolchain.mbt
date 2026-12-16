///|
fn parent_dir(path : String) -> String? {
  let clean = if path.length() > 1 &&
    (path.has_suffix("/") || path.has_suffix("\\")) {
    path.clamped_view(start=0, end=path.length() - 1).to_owned()
  } else {
    path
  }
  let s1 = clean.rev_find("/")
  let s2 = clean.rev_find("\\")
  let idx = match (s1, s2) {
    (Some(a), Some(b)) => Some(if a > b { a } else { b })
    (Some(a), None) => Some(a)
    (None, Some(b)) => Some(b)
    (None, None) => None
  }
  match idx {
    Some(0) => Some(clean.clamped_view(start=0, end=1).to_owned())
    Some(i) => Some(clean.clamped_view(start=0, end=i).to_owned())
    None => None
  }
}

///|
fn join_path(a : String, b : String) -> String {
  if a.length() == 0 {
    return b
  }
  if b.length() == 0 {
    return a
  }
  if a == "/" || a == "\\" {
    return a + b
  }
  if a.has_suffix("/") || a.has_suffix("\\") {
    a + b
  } else {
    a + "/" + b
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
async fn find_exec_in_dir(dir : String, tool_name : String) -> String? {
  let suffixes : Array[String] = match @async.platform {
    Windows =>
      if tool_name.has_suffix(".exe") ||
        tool_name.has_suffix(".cmd") ||
        tool_name.has_suffix(".bat") {
        [""]
      } else {
        ["", ".exe", ".cmd", ".bat"]
      }
    _ => [""]
  }
  for ext in suffixes {
    let cand = join_path(dir, "\{tool_name}\{ext}")
    if is_executable_file(cand) {
      return Some(cand)
    }
  }
  None
}

///|
async fn find_in_path(tool_name : String) -> String? {
  guard @env.get_env_var("PATH") is Some(path_env) && path_env.length() > 0 else {
    return None
  }
  let sep = if @async.platform is Windows { ";" } else { ":" }
  for dir_view in path_env.split(sep) {
    let dir = dir_view.trim().to_owned()
    if dir.length() == 0 {
      continue
    }
    if find_exec_in_dir(dir, tool_name) is Some(cand) {
      return Some(cand)
    }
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
  name_needle : String,
  bin_name : String,
) -> String? {
  let store_exists = @fs.exists("/nix/store") catch { _ => false }
  if !store_exists {
    return None
  }
  let entries = @fs.readdir("/nix/store", sort=false) catch { _ => return None }
  let mut best_suffix = ""
  let mut best_path : String? = None
  for entry in entries {
    if entry.has_suffix(".drv") || !entry.contains(name_needle) {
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
async fn run_capture(program : String, args : Array[String]) -> (Int32, String) {
  let res = @process.run(
    program,
    args[:],
    stdin=Empty,
    stdout=Collect,
    stderr=Discard,
    accepted_exit_code=_ => true,
  ) catch {
    _ => return (127, "")
  }
  let text = res.stdout_text() catch { _ => "" }
  (res.exit_code, text.trim().to_owned())
}

///|
/// Resolves active `moon.work` file for `project_dir`.
/// Checks `MOON_WORK` env var (`"off"` disables), then walks up from `project_dir`,
/// then falls back to `$HOME/.cache/mbt/workspaces/core/moon.work`.
pub async fn resolve_moon_work(project_dir : String) -> String? {
  match @env.get_env_var("MOON_WORK") {
    Some(v) => {
      let trimmed = v.trim().to_owned()
      if trimmed.to_lower() == "off" {
        return None
      }
      if trimmed.length() > 0 {
        return Some(trimmed)
      }
    }
    None => ()
  }

  let mut cur = if project_dir.length() > 0 { project_dir } else { "." }
  for _ in 0..<32 {
    let cand = join_path(cur, "moon.work")
    let exists = @fs.exists(cand) catch { _ => false }
    if exists {
      return Some(cand)
    }
    match parent_dir(cur) {
      Some(p) if p != cur => cur = p
      _ => break
    }
  }

  let home_opt = match @env.get_env_var("HOME") {
    Some(h) if h.length() > 0 => Some(h)
    _ => @env.get_env_var("USERPROFILE")
  }
  match home_opt {
    Some(home) if home.length() > 0 => {
      let fallback = join_path(home, ".cache/mbt/workspaces/core/moon.work")
      let exists = @fs.exists(fallback) catch { _ => false }
      if exists {
        return Some(fallback)
      }
    }
    _ => ()
  }
  None
}

///|
async fn find_extracted_apple_sdk(root : String, sdk_name : String) -> String? {
  if root.length() == 0 || !(@fs.exists(root) catch { _ => false }) {
    return None
  }
  let sdk_prefix = match sdk_name {
    "iphoneos" => "iPhoneOS"
    "iphonesimulator" => "iPhoneSimulator"
    _ => "MacOSX"
  }
  let plat_subdir = match sdk_name {
    "iphoneos" => "iPhoneOS.platform/Developer/SDKs"
    "iphonesimulator" => "iPhoneSimulator.platform/Developer/SDKs"
    _ => "MacOSX.platform/Developer/SDKs"
  }
  let direct_dirs : Array[String] = [
    root,
    join_path(root, "Xcode.app/Contents/Developer/Platforms/\{plat_subdir}"),
    join_path(root, "Contents/Developer/Platforms/\{plat_subdir}"),
    join_path(root, "Platforms/\{plat_subdir}"),
    join_path(root, "SDKs"),
  ]
  for dir in direct_dirs {
    if !(@fs.exists(dir) catch { _ => false }) {
      continue
    }
    let direct_fw = join_path(dir, "System/Library/Frameworks")
    let direct_settings = join_path(dir, "SDKSettings.json")
    if dir.contains(sdk_prefix) &&
      (
        (@fs.exists(direct_fw) catch { _ => false }) ||
        (@fs.exists(direct_settings) catch { _ => false })
      ) {
      return Some(dir)
    }
    let entries = @fs.readdir(dir, sort=true) catch { _ => [] }
    for entry in entries {
      if entry.has_prefix(sdk_prefix) && entry.has_suffix(".sdk") {
        let cand = join_path(dir, entry)
        if (@fs.exists(join_path(cand, "System/Library/Frameworks")) catch {
            _ => false
          }) ||
          (@fs.exists(join_path(cand, "SDKSettings.json")) catch { _ => false }) {
          return Some(cand)
        }
      }
    }
  }
  None
}

///|
/// Discovers an Apple SDK `(clang_path, sdk_path)` for the given `xcrun` SDK name.
/// On non-macOS hosts (or when `DARWIN_SYSROOT` is set), checks `DARWIN_SYSROOT`,
/// `MACOS_SYSROOT`, and `~/.cache/mbt/sdk/darwin-sysroot` paired with LLVM `clang`.
pub async fn discover_apple_sdk(sdk_name : String) -> (String, String)? {
  let explicit_darwin = match @env.get_env_var("DARWIN_SYSROOT") {
    Some(v) if v.trim().length() > 0 => Some(v.trim().to_owned())
    _ =>
      match @env.get_env_var("MACOS_SYSROOT") {
        Some(v) if v.trim().length() > 0 => Some(v.trim().to_owned())
        _ => None
      }
  }

  if @async.platform is MacOS && explicit_darwin is None {
    let (cc_code, cc_path) = run_capture("xcrun", [
      "--sdk", sdk_name, "--find", "clang",
    ])
    let (sdk_code, sdk_path) = run_capture("xcrun", [
      "--sdk", sdk_name, "--show-sdk-path",
    ])
    if cc_code == 0 &&
      sdk_code == 0 &&
      cc_path.length() > 0 &&
      sdk_path.length() > 0 {
      let fw_dir = join_path(sdk_path, "System/Library/Frameworks")
      let sdk_ok = (@fs.exists(sdk_path) catch { _ => false }) &&
        (@fs.exists(fw_dir) catch { _ => false })
      if is_executable_file(cc_path) && sdk_ok {
        return Some((cc_path, sdk_path))
      }
    }
    if sdk_name == "macosx" {
      let clt_cc = "/Library/Developer/CommandLineTools/usr/bin/clang"
      let clt_sdk = "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"
      let clt_fw = join_path(clt_sdk, "System/Library/Frameworks")
      let sdk_ok = (@fs.exists(clt_sdk) catch { _ => false }) &&
        (@fs.exists(clt_fw) catch { _ => false })
      if is_executable_file(clt_cc) && sdk_ok {
        return Some((clt_cc, clt_sdk))
      }
    }
  }

  let darwin_roots : Array[String] = []
  if explicit_darwin is Some(d) {
    darwin_roots.push(d)
  }
  match @env.get_env_var("XTOOL_HOME") {
    Some(v) if v.trim().length() > 0 =>
      darwin_roots.push(join_path(v.trim().to_owned(), "sdks/darwin"))
    _ => ()
  }
  let home_opt = match @env.get_env_var("HOME") {
    Some(h) if h.trim().length() > 0 => Some(h.trim().to_owned())
    _ => @env.get_env_var("USERPROFILE")
  }
  if home_opt is Some(h) && h.length() > 0 {
    darwin_roots.push(join_path(h, ".cache/mbt/sdk/darwin-sysroot"))
    darwin_roots.push(join_path(h, ".cache/mbt-xtool/sdks/darwin"))
  }
  for root in darwin_roots {
    if find_extracted_apple_sdk(root, sdk_name) is Some(sdk_path) {
      if discover_llvm_bin("clang") is Some(llvm_cc) {
        return Some((llvm_cc, sdk_path))
      }
    }
  }
  None
}

///|
fn is_system_apple_clang(cc_path : String) -> Bool {
  @async.platform is MacOS &&
  (
    cc_path.has_prefix("/Applications/") ||
    cc_path.has_prefix("/Library/") ||
    cc_path.has_prefix("/usr/bin/")
  )
}

///|
/// Discovers `ar` for Apple targets (`llvm-ar` for cross-host LLVM builds, or `/usr/bin/ar` on macOS).
pub async fn discover_apple_ar(cc_path : String) -> String {
  if is_system_apple_clang(cc_path) {
    return "/usr/bin/ar"
  }
  if discover_llvm_bin("llvm-ar") is Some(ar) {
    return ar
  }
  if @async.platform is MacOS {
    return "/usr/bin/ar"
  }
  find_in_path("ar").unwrap_or("llvm-ar")
}

///|
/// Discovers cached Windows MSVC/WinSDK sysroot (`XWIN_DIR`, `XWIN_SDK_DIR`, `XWIN_CACHE_DIR`, or `~/.cache/mbt/sdk/xwin`).
pub async fn discover_xwin_dir() -> String? {
  for env_name in ["XWIN_DIR", "XWIN_SDK_DIR", "XWIN_CACHE_DIR"] {
    match @env.get_env_var(env_name) {
      Some(v) if v.trim().length() > 0 => {
        let p = v.trim().to_owned()
        if (@fs.exists(p) catch { _ => false }) {
          return Some(p)
        }
      }
      _ => ()
    }
  }
  let home_opt = match @env.get_env_var("HOME") {
    Some(h) if h.trim().length() > 0 => Some(h.trim().to_owned())
    _ => @env.get_env_var("USERPROFILE")
  }
  if home_opt is Some(h) && h.length() > 0 {
    let default_xwin = join_path(h, ".cache/mbt/sdk/xwin")
    if (@fs.exists(default_xwin) catch { _ => false }) {
      return Some(default_xwin)
    }
  }
  None
}

///|
/// Discovers macOS Apple Clang and SDK path `(clang_path, sdk_path)`.
/// Falls back to CommandLineTools if active Xcode beta lacks `MacOSX.sdk`.
pub async fn discover_apple_cc() -> (String, String)? {
  discover_apple_sdk("macosx")
}

///|
async fn probe_ndk_root(
  ndk_root : String,
  min_api : Int32,
  arch : String,
) -> (String, String, String)? {
  let prebuilt_base = join_path(ndk_root, "toolchains/llvm/prebuilt")
  let base_exists = @fs.exists(prebuilt_base) catch { _ => false }
  if !base_exists {
    return None
  }
  let host_candidates : Array[String] = match @async.platform {
    Windows => ["windows-x86_64", "windows"]
    Linux => ["linux-x86_64", "linux-arm64"]
    _ => ["darwin-arm64", "darwin-x86_64", "linux-x86_64", "linux-arm64"]
  }
  let dirs = @fs.readdir(prebuilt_base, sort=true) catch { _ => [] }
  for d in dirs {
    if !host_candidates.contains(d) {
      host_candidates.push(d)
    }
  }
  let clang_name = if arch == "x86_64" {
    "x86_64-linux-android\{min_api}-clang"
  } else {
    "aarch64-linux-android\{min_api}-clang"
  }
  for host in host_candidates {
    let bin_dir = join_path(join_path(prebuilt_base, host), "bin")
    let clang_opt = find_exec_in_dir(bin_dir, clang_name)
    let llvm_ar_opt = find_exec_in_dir(bin_dir, "llvm-ar")
    if clang_opt is Some(clang_path) && llvm_ar_opt is Some(llvm_ar_path) {
      return Some((clang_path, llvm_ar_path, ndk_root))
    }
  }
  None
}

///|
async fn probe_sdk_ndk_dir(
  sdk_root : String,
  min_api : Int32,
  arch : String,
) -> (String, String, String)? {
  let ndk_parent = join_path(sdk_root, "ndk")
  let exists = @fs.exists(ndk_parent) catch { _ => false }
  if !exists {
    return None
  }
  let versions = @fs.readdir(ndk_parent, sort=true) catch { _ => return None }
  let mut i = versions.length() - 1
  while i >= 0 {
    let cand = join_path(ndk_parent, versions[i])
    if probe_ndk_root(cand, min_api, arch) is Some(found) {
      return Some(found)
    }
    i -= 1
  }
  None
}

///|
/// Discovers Android NDK `(clang_path, llvm_ar_path, ndk_root)` for `min_api` and `arch`.
pub async fn discover_android_ndk_for_arch(
  min_api : Int32,
  arch : String,
) -> (String, String, String)? {
  for env_name in ["ANDROID_NDK_HOME", "ANDROID_NDK_ROOT"] {
    match @env.get_env_var(env_name) {
      Some(p) if p.length() > 0 =>
        if probe_ndk_root(p, min_api, arch) is Some(found) {
          return Some(found)
        }
      _ => ()
    }
  }

  for env_name in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
    match @env.get_env_var(env_name) {
      Some(p) if p.length() > 0 =>
        if probe_sdk_ndk_dir(p, min_api, arch) is Some(found) {
          return Some(found)
        }
      _ => ()
    }
  }

  let sdk_candidates : Array[String] = [
    "/opt/homebrew/share/android-commandlinetools",
  ]
  if @env.get_env_var("LOCALAPPDATA") is Some(lad) && lad.length() > 0 {
    sdk_candidates.push(join_path(lad, "Android/Sdk"))
  }
  if @env.get_env_var("USERPROFILE") is Some(up) && up.length() > 0 {
    sdk_candidates.push(join_path(up, "Android/Sdk"))
  }
  match @env.get_env_var("HOME") {
    Some(home) if home.length() > 0 => {
      sdk_candidates.push(join_path(home, "Library/Android/sdk"))
      sdk_candidates.push(join_path(home, "Android/Sdk"))
    }
    _ => ()
  }
  for sdk_root in sdk_candidates {
    if probe_sdk_ndk_dir(sdk_root, min_api, arch) is Some(found) {
      return Some(found)
    }
  }
  None
}

///|
/// Discovers Android NDK `(clang_path, llvm_ar_path, ndk_root)` for `min_api` (arm64).
pub async fn discover_android_ndk(min_api : Int32) -> (String, String, String)? {
  discover_android_ndk_for_arch(min_api, "arm64")
}

///|
/// Discovers `zig` binary via `ZIG`, `PATH`, or `/nix/store/*zig*/bin/zig`.
pub async fn discover_zig() -> String? {
  match @env.get_env_var("ZIG") {
    Some(p) if is_executable_file(p) => return Some(p)
    _ => ()
  }
  if find_in_path("zig") is Some(p) {
    return Some(p)
  }
  latest_nix_store_bin("zig", "zig")
}

///|
/// Discovers an LLVM binary via `DEV_LLVM_BIN`, `PATH`, `/nix/store/*dev-llvm/bin`, or Homebrew LLVM.
pub async fn discover_llvm_bin(tool_name : String) -> String? {
  match @env.get_env_var("DEV_LLVM_BIN") {
    Some(dir) if dir.length() > 0 =>
      if find_exec_in_dir(dir, tool_name) is Some(cand) {
        return Some(cand)
      }
    _ => ()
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
/// Detects normalized host CPU architecture (`"arm64"` or `"x86_64"`).
pub async fn detect_host_arch() -> String {
  if @async.platform is Windows {
    for env_key in ["PROCESSOR_ARCHITEW6432", "PROCESSOR_ARCHITECTURE"] {
      if @env.get_env_var(env_key) is Some(raw) && !raw.trim().is_empty() {
        let low = raw.trim().to_lower()
        if low.contains("arm64") || low.contains("aarch64") {
          return "arm64"
        }
        if low.contains("amd64") ||
          low.contains("x86_64") ||
          low.contains("x64") {
          return "x86_64"
        }
      }
    }
    return "x86_64"
  }
  let (code, out) = run_capture("uname", ["-m"])
  if code == 0 {
    let low = out.trim().to_lower()
    if low == "arm64" || low == "aarch64" {
      return "arm64"
    }
    if low == "x86_64" || low == "amd64" {
      return "x86_64"
    }
  }
  "x86_64"
}

///|
/// Discovers `cc` / `gcc` / `clang` binary on native Linux hosts when `zig` is not installed.
pub async fn discover_host_linux_cc() -> String? {
  for candidate in ["cc", "clang", "gcc"] {
    if find_in_path(candidate) is Some(p) {
      return Some(p)
    }
  }
  None
}

///|
/// Discovers native `(cc_bin, ar_bin)` on a Windows host (`cl`+`lib` MSVC first, then `clang`/`gcc`).
pub async fn discover_host_windows_cc() -> (String, String)? {
  if find_in_path("cl") is Some(cl) {
    let lib_bin = find_in_path("lib").unwrap_or("lib.exe")
    return Some((cl, lib_bin))
  }
  if find_in_path("clang") is Some(clang) {
    let ar_bin = match find_in_path("llvm-ar") {
      Some(a) => a
      None => find_in_path("ar").unwrap_or("llvm-ar.exe")
    }
    return Some((clang, ar_bin))
  }
  if find_in_path("gcc") is Some(gcc) {
    let ar_bin = find_in_path("ar").unwrap_or("ar.exe")
    return Some((gcc, ar_bin))
  }
  None
}

///|
/// Discovers `ccache` binary via `CCACHE`, `PATH`, or standard install prefixes.
pub async fn discover_ccache() -> String? {
  match @env.get_env_var("CCACHE") {
    Some(p) if is_executable_file(p) => return Some(p)
    _ => ()
  }
  if find_in_path("ccache") is Some(p) {
    return Some(p)
  }
  for
    cand in [
      "/opt/homebrew/bin/ccache", "/usr/local/bin/ccache", "/usr/bin/ccache",
    ] {
    if is_executable_file(cand) {
      return Some(cand)
    }
  }
  None
}
