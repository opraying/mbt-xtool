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
fn join_path(a : String, b : String) -> String {
  if a.length() == 0 {
    return b
  }
  if a == "/" {
    return "/" + b
  }
  if a.has_suffix("/") {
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
  let exists = @fs.exists(path) catch { _ => false }
  if !exists {
    return false
  }
  @fs.can_execute(path) catch {
    _ => false
  }
}

///|
async fn find_in_path(tool_name : String) -> String? {
  guard @env.get_env_var("PATH") is Some(path_env) && path_env.length() > 0 else {
    return None
  }
  for dir_view in path_env.split(":") {
    let dir = dir_view.to_owned()
    if dir.length() == 0 {
      continue
    }
    let cand = join_path(dir, tool_name)
    if is_executable_file(cand) {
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

  match @env.get_env_var("HOME") {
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
/// Discovers an Apple SDK `(clang_path, sdk_path)` for the given `xcrun` SDK name.
pub async fn discover_apple_sdk(sdk_name : String) -> (String, String)? {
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
  let host_candidates : Array[String] = [
    "darwin-arm64", "darwin-x86_64", "linux-x86_64", "linux-arm64", "windows-x86_64",
  ]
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
    let clang_path = join_path(bin_dir, clang_name)
    let llvm_ar_path = join_path(bin_dir, "llvm-ar")
    if is_executable_file(clang_path) && is_executable_file(llvm_ar_path) {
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
    Some(dir) if dir.length() > 0 => {
      let cand = join_path(dir, tool_name)
      if is_executable_file(cand) {
        return Some(cand)
      }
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
