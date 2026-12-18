///|
/// Host, `MOON_WORK`, Apple/Android/Linux/Windows/LLVM toolchain & SDK diagnostics.

///|
#derive(Debug, Eq)
pub(all) struct ProbeItem {
  name : String
  category : String
  ok : Bool
  path : String
  version : String
  detail : String
}

///|
#derive(Debug, Eq)
pub(all) struct DoctorReport {
  host_os : String
  host_arch : String
  moon_work : String
  probes : Array[ProbeItem]
  summary_ok : Int32
  summary_warn : Int32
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
fn first_line(s : String) -> String {
  for raw in s.split("\n") {
    let trimmed = raw.trim().to_owned()
    if trimmed.length() > 0 {
      return trimmed
    }
  }
  ""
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
async fn run_cmd(cmd : String, args : Array[String]) -> (Int32, String, String) {
  let res = @process.run(
    cmd,
    args,
    stdout=@process.Collect,
    stderr=@process.Collect,
    accepted_exit_code=_ => true,
  ) catch {
    _ => return (-1, "", "")
  }
  let out = @utf8.decode_lossy(res.stdout_binary())
  let err = @utf8.decode_lossy(res.stderr_binary())
  (res.exit_code, out, err)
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
pub async fn find_in_path(name : String) -> String? {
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
async fn list_dir_safe(path : String) -> Array[String] {
  @fs.readdir(path) catch {
    _ => []
  }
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
pub fn compare_version_names(a : String, b : String) -> Int32 {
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
pub fn pick_highest_version_name(names : Array[String]) -> String? {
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
pub fn should_probe_category(
  target_filter : String?,
  category : String,
) -> Bool {
  match target_filter {
    None => true
    Some(raw) => {
      let f = raw.trim().to_owned().to_lower()
      if f.length() == 0 || f == "all" {
        return true
      }
      if category == "core" {
        return true
      }
      if f == "apple" ||
        f.contains("macos") ||
        f.contains("darwin") ||
        f.contains("ios") ||
        f.contains("tvos") ||
        f.contains("visionos") ||
        f.contains("watchos") {
        return category == "apple"
      }
      if f.contains("android") {
        return category == "android"
      }
      if f.contains("linux") {
        return category == "linux" || category == "llvm"
      }
      if f.contains("windows") || f.contains("win32") || f.contains("msvc") {
        return category == "windows" ||
          category == "llvm" ||
          category == "linux"
      }
      if f == "llvm" {
        return category == "llvm"
      }
      if f == "web" ||
        f == "wasm" ||
        f == "js" ||
        f == "workerd" ||
        f == "cloudflare" ||
        f == "cf-worker" ||
        f == "node" ||
        f == "nodejs" ||
        f == "bun" ||
        f == "hermes" ||
        f == "hbc" ||
        f == "tsn" {
        return category == "js"
      }
      true
    }
  }
}

///|
pub fn summarize_probes(probes : Array[ProbeItem]) -> (Int32, Int32) {
  let mut ok_count = 0
  let mut warn_count = 0
  for p in probes {
    if p.ok {
      ok_count += 1
    } else {
      warn_count += 1
    }
  }
  (ok_count, warn_count)
}

///|
fn detect_host_os() -> String {
  if @async.platform is MacOS {
    "macos"
  } else if @async.platform is Linux {
    "linux"
  } else if @async.platform is Windows {
    "windows"
  } else {
    "unknown"
  }
}

///|
async fn detect_host_arch() -> String {
  if @async.platform is Windows {
    for env_key in ["PROCESSOR_ARCHITEW6432", "PROCESSOR_ARCHITECTURE"] {
      if non_empty_env(env_key) is Some(arch) {
        let low = arch.to_lower()
        if low.contains("arm64") || low.contains("aarch64") {
          return "arm64"
        }
        if low == "amd64" || low == "x86_64" || low == "x64" {
          return "x86_64"
        }
        return low
      }
    }
    return "unknown"
  }
  let (code, out, _) = run_cmd("uname", ["-m"])
  if code == 0 {
    let arch = first_line(out)
    if arch.length() > 0 {
      return if arch == "aarch64" { "arm64" } else { arch }
    }
  }
  "unknown"
}

///|
async fn find_nix_store_bin(
  name_fragment : String,
  bin_name : String,
) -> String? {
  if !is_dir("/nix/store") {
    return None
  }
  let entries = list_dir_safe("/nix/store")
  for entry in entries {
    if entry.contains(name_fragment) && !entry.has_suffix(".drv") {
      let cand = "/nix/store/\{entry}/bin/\{bin_name}"
      if is_executable_file(cand) {
        return Some(cand)
      }
    }
  }
  None
}

///|
async fn probe_simple_tool(
  name : String,
  category : String,
  bin_name : String,
  version_args : Array[String],
  extra_dirs : Array[String],
  use_stderr_for_version~ : Bool = false,
) -> ProbeItem {
  let mut found : String? = None
  for d in extra_dirs {
    if d.length() > 0 {
      if find_in_dir(d, bin_name) is Some(p) {
        found = Some(p)
        break
      }
    }
  }
  if found is None {
    found = find_in_path(bin_name)
  }
  match found {
    None =>
      {
        name,
        category,
        ok: false,
        path: "",
        version: "",
        detail: "\{bin_name} not found in PATH",
      }
    Some(bin_path) => {
      let (code, out, err) = run_cmd(bin_path, version_args)
      let ver_raw = if use_stderr_for_version {
        let s = first_line(err)
        if s.length() > 0 {
          s
        } else {
          first_line(out)
        }
      } else {
        let s = first_line(out)
        if s.length() > 0 {
          s
        } else {
          first_line(err)
        }
      }
      if code == 0 {
        {
          name,
          category,
          ok: true,
          path: bin_path,
          version: ver_raw,
          detail: "",
        }
      } else {
        {
          name,
          category,
          ok: true,
          path: bin_path,
          version: ver_raw,
          detail: "located executable (version probe returned \{code})",
        }
      }
    }
  }
}

///|
async fn probe_core_tools(home : String) -> (String, Array[ProbeItem]) {
  let items : Array[ProbeItem] = []
  let moon_extra = if home.length() > 0 {
    [join_path(home, ".moon/bin")]
  } else {
    []
  }
  items.push(probe_simple_tool("moon", "core", "moon", ["version"], moon_extra))

  let default_mw = if home.length() > 0 {
    join_path(home, ".cache/mbt/workspaces/core/moon.work")
  } else {
    ""
  }
  let (resolved_mw, mw_item) = match non_empty_env("MOON_WORK") {
    Some(mw) =>
      if mw == "off" {
        (
          "off",
          {
            name: "MOON_WORK",
            category: "core",
            ok: true,
            path: "off",
            version: "",
            detail: "MOON_WORK=off (standalone module mode)",
          },
        )
      } else if path_exists(mw) {
        (
          mw,
          {
            name: "MOON_WORK",
            category: "core",
            ok: true,
            path: mw,
            version: "",
            detail: "active MOON_WORK from environment",
          },
        )
      } else {
        (
          mw,
          {
            name: "MOON_WORK",
            category: "core",
            ok: false,
            path: mw,
            version: "",
            detail: "MOON_WORK points to missing path",
          },
        )
      }
    None =>
      if path_exists(default_mw) {
        (
          default_mw,
          {
            name: "MOON_WORK",
            category: "core",
            ok: true,
            path: default_mw,
            version: "",
            detail: "discovered default cache moon.work",
          },
        )
      } else {
        (
          "",
          {
            name: "MOON_WORK",
            category: "core",
            ok: false,
            path: default_mw,
            version: "",
            detail: "MOON_WORK unset and default cache workspace not found",
          },
        )
      }
  }
  items.push(mw_item)

  items.push(probe_simple_tool("ccache", "core", "ccache", ["--version"], []))
  items.push(probe_simple_tool("sccache", "core", "sccache", ["--version"], []))
  let cargo_extra = if home.length() > 0 {
    [join_path(home, ".cargo/bin")]
  } else {
    []
  }
  items.push(
    probe_simple_tool("cargo", "core", "cargo", ["--version"], cargo_extra),
  )
  items.push(
    probe_simple_tool("rustc", "core", "rustc", ["--version"], cargo_extra),
  )
  (resolved_mw, items)
}

///|
async fn find_extracted_apple_sdk_root(
  root : String,
  sdk_name : String,
) -> String? {
  if root.length() == 0 || !is_dir(root) {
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
    if !is_dir(dir) {
      continue
    }
    let has_sdk_marker = is_dir(join_path(dir, "System/Library/Frameworks")) ||
      path_exists(join_path(dir, "SDKSettings.json"))
    if dir.contains(sdk_prefix) && has_sdk_marker {
      return Some(dir)
    }
    let entries = list_dir_safe(dir)
    entries.sort()
    for entry in entries {
      if entry.has_prefix(sdk_prefix) && entry.has_suffix(".sdk") {
        let cand = join_path(dir, entry)
        if is_dir(join_path(cand, "System/Library/Frameworks")) ||
          path_exists(join_path(cand, "SDKSettings.json")) {
          return Some(cand)
        }
      }
    }
  }
  None
}

///|
async fn find_darwin_cross_sdk(home : String, sdk_name : String) -> String? {
  let roots : Array[String] = []
  for env_name in ["DARWIN_SYSROOT", "MACOS_SYSROOT", "XTOOL_HOME"] {
    match non_empty_env(env_name) {
      Some(v) =>
        if env_name == "XTOOL_HOME" {
          roots.push(join_path(v, "sdks/darwin"))
        } else {
          roots.push(v)
        }
      None => ()
    }
  }
  if home.length() > 0 {
    roots.push(join_path(home, ".cache/mbt/sdk/darwin-sysroot"))
    roots.push(join_path(home, ".cache/mbt-xtool/sdks/darwin"))
  }
  for root in roots {
    if find_extracted_apple_sdk_root(root, sdk_name) is Some(found) {
      return Some(found)
    }
  }
  None
}

///|
async fn find_llvm_tool_in_env(tool : String) -> String? {
  if non_empty_env("DEV_LLVM_BIN") is Some(dir) {
    if find_in_dir(dir, tool) is Some(p) {
      return Some(p)
    }
  }
  if find_in_path(tool) is Some(p) {
    return Some(p)
  }
  if find_nix_store_bin("dev-llvm", tool) is Some(p) {
    return Some(p)
  }
  None
}

///|
async fn probe_apple_tools(host_os : String, home : String) -> Array[ProbeItem] {
  let items : Array[ProbeItem] = []
  if host_os != "macos" {
    let clang_path = find_llvm_tool_in_env("clang")
    let lld_path = match find_llvm_tool_in_env("ld64.lld") {
      Some(p) => Some(p)
      None => find_llvm_tool_in_env("lld")
    }
    let llvm_ar_path = find_llvm_tool_in_env("llvm-ar")
    let cross_cc_ok = clang_path is Some(_) &&
      lld_path is Some(_) &&
      llvm_ar_path is Some(_)
    items.push({
      name: "darwin-cross-clang",
      category: "apple",
      ok: cross_cc_ok,
      path: clang_path.unwrap_or(""),
      version: "",
      detail: if cross_cc_ok {
        "LLVM clang + lld (\{lld_path.unwrap_or("")}) + llvm-ar (\{llvm_ar_path.unwrap_or("")})"
      } else {
        "Cross-host Darwin builds require LLVM clang, lld/ld64.lld, and llvm-ar"
      },
    })
    for
      pair in [
        ("macosx-sdk", "macosx", "MacOSX.sdk"),
        ("iphoneos-sdk", "iphoneos", "iPhoneOS.sdk"),
        ("iphonesimulator-sdk", "iphonesimulator", "iPhoneSimulator.sdk"),
      ] {
      let (probe_name, sdk_name, label) = pair
      match find_darwin_cross_sdk(home, sdk_name) {
        Some(sdk_path) =>
          items.push({
            name: probe_name,
            category: "apple",
            ok: true,
            path: sdk_path,
            version: "",
            detail: "Cross-host \{label} (DARWIN_SYSROOT)",
          })
        None =>
          items.push({
            name: probe_name,
            category: "apple",
            ok: false,
            path: "",
            version: "",
            detail: "Set DARWIN_SYSROOT or run `mx sdk extract-xcode <Xcode.xip>` for \{label}",
          })
      }
    }
    return items
  }
  let (xs_code, xs_out, _) = run_cmd("xcode-select", ["-p"])
  let xs_path = first_line(xs_out)
  let xs_ok = xs_code == 0 && is_dir(xs_path)
  items.push({
    name: "xcode-select",
    category: "apple",
    ok: xs_ok,
    path: xs_path,
    version: "",
    detail: if xs_ok {
      "active developer dir"
    } else {
      "xcode-select -p failed or directory missing"
    },
  })

  let (sdk_code, sdk_out, _) = run_cmd("xcrun", [
    "--sdk", "macosx", "--show-sdk-path",
  ])
  let sdk_path = first_line(sdk_out)
  let (_, sdk_ver_out, _) = run_cmd("xcrun", [
    "--sdk", "macosx", "--show-sdk-version",
  ])
  let sdk_ver = first_line(sdk_ver_out)
  if sdk_code == 0 && is_dir(sdk_path) {
    items.push({
      name: "macosx-sdk",
      category: "apple",
      ok: true,
      path: sdk_path,
      version: sdk_ver,
      detail: "xcrun --sdk macosx",
    })
  } else {
    let clt_sdk = "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"
    let clt_clang = "/Library/Developer/CommandLineTools/usr/bin/clang"
    if is_dir(clt_sdk) && is_executable_file(clt_clang) {
      items.push({
        name: "macosx-sdk",
        category: "apple",
        ok: true,
        path: clt_sdk,
        version: "",
        detail: "CommandLineTools fallback (active xcode-select lacks MacOSX.sdk)",
      })
    } else {
      items.push({
        name: "macosx-sdk",
        category: "apple",
        ok: false,
        path: sdk_path,
        version: "",
        detail: "Neither xcrun macosx SDK nor CommandLineTools MacOSX.sdk found",
      })
    }
  }
  for
    ios_pair in [
      ("iphoneos-sdk", "iphoneos", "iPhoneOS.sdk"),
      ("iphonesimulator-sdk", "iphonesimulator", "iPhoneSimulator.sdk"),
    ] {
    let (probe_name, sdk_name, label) = ios_pair
    let (ic, i_out, _) = run_cmd("xcrun", ["--sdk", sdk_name, "--show-sdk-path"])
    let i_path = first_line(i_out)
    let (_, i_ver_out, _) = run_cmd("xcrun", [
      "--sdk", sdk_name, "--show-sdk-version",
    ])
    let i_ver = first_line(i_ver_out)
    if ic == 0 && is_dir(i_path) {
      items.push({
        name: probe_name,
        category: "apple",
        ok: true,
        path: i_path,
        version: i_ver,
        detail: "xcrun --sdk \{sdk_name}",
      })
    } else if find_darwin_cross_sdk(home, sdk_name) is Some(cross_ios) {
      items.push({
        name: probe_name,
        category: "apple",
        ok: true,
        path: cross_ios,
        version: "",
        detail: "Cross \{label} (DARWIN_SYSROOT)",
      })
    } else {
      items.push({
        name: probe_name,
        category: "apple",
        ok: false,
        path: "",
        version: "",
        detail: "Install Xcode (for \{label}) or set DARWIN_SYSROOT",
      })
    }
  }

  let codesign_path = match find_in_path("codesign") {
    Some(p) => Some(p)
    None => find_in_dir("/usr/bin", "codesign")
  }
  match codesign_path {
    Some(p) =>
      items.push({
        name: "codesign",
        category: "apple",
        ok: true,
        path: p,
        version: "",
        detail: "Apple code signing tool",
      })
    None =>
      items.push({
        name: "codesign",
        category: "apple",
        ok: false,
        path: "",
        version: "",
        detail: "codesign not found in PATH",
      })
  }
  if host_os == "macos" && is_executable_file("/usr/bin/security") {
    let (code, out, _) = run_cmd("/usr/bin/security", [
      "find-identity", "-v", "-p", "codesigning",
    ])
    if code == 0 {
      let mut valid_count = 0
      for raw in out.split("\n") {
        let line = raw.trim().to_owned()
        if line.contains(") ") && line.contains("\"") {
          valid_count += 1
        }
      }
      let env_hint = if non_empty_env("MX_APPLE_SIGN_IDENTITY") is Some(_) {
        " (MX_APPLE_SIGN_IDENTITY set)"
      } else {
        ""
      }
      items.push({
        name: "apple-keychain-identities",
        category: "apple",
        ok: valid_count > 0,
        path: "/usr/bin/security",
        version: "\{valid_count} valid",
        detail: if valid_count > 0 {
          "Keychain codesigning identities available\{env_hint}"
        } else {
          "No valid codesigning identity in Keychain (ad-hoc signing still works; set MX_APPLE_P12 or install Apple cert for distribution)"
        },
      })
    }
  }
  items
}

///|
async fn discover_android_sdk(home : String) -> String {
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
async fn probe_android_tools(home : String) -> Array[ProbeItem] {
  let items : Array[ProbeItem] = []
  let sdk_root = discover_android_sdk(home)
  items.push({
    name: "android-sdk",
    category: "android",
    ok: sdk_root.length() > 0,
    path: sdk_root,
    version: "",
    detail: if sdk_root.length() > 0 {
      "Android SDK root discovered"
    } else {
      "ANDROID_HOME/ANDROID_SDK_ROOT not set and standard SDK dirs missing"
    },
  })

  // NDK
  let mut ndk_path = ""
  let mut ndk_ver = ""
  let env_ndk_opt = match non_empty_env("ANDROID_NDK_HOME") {
    Some(v) => Some(v)
    None => non_empty_env("NDK_HOME")
  }
  match env_ndk_opt {
    Some(env_ndk) if is_dir(env_ndk) => ndk_path = env_ndk
    _ =>
      if sdk_root.length() > 0 {
        let ndk_parent = join_path(sdk_root, "ndk")
        let dirs = list_dir_safe(ndk_parent)
        if pick_highest_version_name(dirs) is Some(ver) {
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
  items.push({
    name: "android-ndk",
    category: "android",
    ok: ndk_ok,
    path: ndk_path,
    version: ndk_ver,
    detail: if ndk_ok {
      "LLVM NDK toolchain ready"
    } else {
      "Android NDK not found"
    },
  })

  // Build tools: aapt2, d8, zipalign, apksigner
  let required_bt = ["aapt2", "d8", "zipalign", "apksigner"]
  let mut bt_dir = ""
  let mut bt_ver = ""
  if sdk_root.length() > 0 {
    let bt_parent = join_path(sdk_root, "build-tools")
    let dirs = list_dir_safe(bt_parent)
    if pick_highest_version_name(dirs) is Some(ver) {
      let cand = join_path(bt_parent, ver)
      if is_dir(cand) {
        bt_dir = cand
        bt_ver = ver
      }
    }
  }
  let found_bt : Array[String] = []
  let missing_bt : Array[String] = []
  for tool in required_bt {
    let in_bt = if bt_dir.length() > 0 {
      find_in_dir(bt_dir, tool)
    } else {
      None
    }
    let resolved = match in_bt {
      Some(p) => Some(p)
      None => find_in_path(tool)
    }
    if resolved is Some(_) {
      found_bt.push(tool)
    } else {
      missing_bt.push(tool)
    }
  }
  let bt_ok = missing_bt.is_empty()
  items.push({
    name: "android-build-tools",
    category: "android",
    ok: bt_ok,
    path: bt_dir,
    version: bt_ver,
    detail: if bt_ok {
      "all present (" + found_bt.join(", ") + ")"
    } else {
      "missing: " + missing_bt.join(", ")
    },
  })

  // Platform android.jar
  let mut plat_jar = ""
  let mut plat_ver = ""
  if sdk_root.length() > 0 {
    let plat_parent = join_path(sdk_root, "platforms")
    let dirs = list_dir_safe(plat_parent)
    if pick_highest_version_name(dirs) is Some(ver) {
      let jar = join_path(join_path(plat_parent, ver), "android.jar")
      if path_exists(jar) {
        plat_jar = jar
        plat_ver = ver
      }
    }
  }
  items.push({
    name: "android-platform",
    category: "android",
    ok: plat_jar.length() > 0,
    path: plat_jar,
    version: plat_ver,
    detail: if plat_jar.length() > 0 {
      "android.jar found"
    } else {
      "platforms/*/android.jar not found"
    },
  })

  let adb_extra = if sdk_root.length() > 0 {
    [join_path(sdk_root, "platform-tools")]
  } else {
    []
  }
  items.push(probe_simple_tool("adb", "android", "adb", ["version"], adb_extra))
  items.push(
    probe_simple_tool(
      "java",
      "android",
      "java",
      ["-version"],
      [],
      use_stderr_for_version=true,
    ),
  )
  items
}

///|
async fn probe_linux_cross_tools() -> Array[ProbeItem] {
  let items : Array[ProbeItem] = []
  let zig_path = match non_empty_env("ZIG") {
    Some(z) if is_executable_file(z) => Some(z)
    _ =>
      match find_in_path("zig") {
        Some(z) => Some(z)
        None => find_nix_store_bin("zig", "zig")
      }
  }
  match zig_path {
    Some(p) => {
      let (code, out, err) = run_cmd(p, ["version"])
      let ver = {
        let s = first_line(out)
        if s.length() > 0 {
          s
        } else {
          first_line(err)
        }
      }
      items.push({
        name: "zig",
        category: "linux",
        ok: code == 0,
        path: p,
        version: ver,
        detail: "zig cc cross-compiler",
      })
    }
    None =>
      items.push({
        name: "zig",
        category: "linux",
        ok: false,
        path: "",
        version: "",
        detail: "zig not found via ZIG, PATH, or /nix/store/*zig*/bin/zig",
      })
  }
  items
}

///|
async fn probe_llvm_tools() -> Array[ProbeItem] {
  let items : Array[ProbeItem] = []
  let dev_llvm_env = non_empty_env("DEV_LLVM_BIN")
  let mut nix_llvm_bin : String? = None
  let mut nix_llvm_checked = false
  let tools = ["clang", "llvm-ar", "llvm-ifs", "llvm-rc", "llvm-symbolizer"]
  for tool in tools {
    let mut found : String? = None
    match dev_llvm_env {
      Some(dir) => found = find_in_dir(dir, tool)
      None => ()
    }
    if found is None {
      found = find_in_path(tool)
    }
    if found is None {
      if !nix_llvm_checked {
        nix_llvm_checked = true
        if find_nix_store_bin("dev-llvm", "llvm-ifs") is Some(p) {
          // Extract .../bin directory
          match p.rev_find("/") {
            Some(idx) =>
              nix_llvm_bin = Some(p.clamped_view(start=0, end=idx).to_owned())
            None => ()
          }
        }
      }
      if nix_llvm_bin is Some(bin_dir) {
        found = find_in_dir(bin_dir, tool)
      }
    }
    match found {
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
        items.push({
          name: tool,
          category: "llvm",
          ok: true,
          path: p,
          version: ver,
          detail: "LLVM toolchain binary",
        })
      }
      None =>
        items.push({
          name: tool,
          category: "llvm",
          ok: false,
          path: "",
          version: "",
          detail: "\{tool} not found via DEV_LLVM_BIN, PATH, or /nix/store/*dev-llvm/bin",
        })
    }
  }
  items
}

///|
async fn probe_windows_tools(home : String) -> Array[ProbeItem] {
  let items : Array[ProbeItem] = []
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
  let xwin_ok = xwin_path.length() > 0 && is_dir(xwin_path)
  items.push({
    name: "xwin-sysroot",
    category: "windows",
    ok: xwin_ok,
    path: xwin_path,
    version: "",
    detail: if xwin_ok {
      "MSVC/WinSDK sysroot cache present"
    } else {
      "optional MSVC/WinSDK cache not populated (zig cc windows-gnu still available)"
    },
  })
  let wasdk_path = match non_empty_env("WINAPPSDK_DIR") {
    Some(p) => p
    None =>
      if home.length() > 0 {
        join_path(home, ".cache/mbt/sdk/winappsdk/1.8/x64")
      } else {
        ""
      }
  }
  let wasdk_ok = wasdk_path.length() > 0 &&
    (@fs.exists(join_path(wasdk_path, "Microsoft.WindowsAppRuntime.dll")) catch {
      _ => false
    }) &&
    (@fs.exists(join_path(wasdk_path, "resources.pri")) catch { _ => false })
  items.push({
    name: "winappsdk",
    category: "windows",
    ok: wasdk_ok,
    path: wasdk_path,
    version: if wasdk_ok {
      "1.8"
    } else {
      ""
    },
    detail: if wasdk_ok {
      "WinUI 3 self-contained runtime + resources.pri ready"
    } else {
      "run `mx sdk install winappsdk --version 1.8 --arch x64 --accept-ms-license` for WinUI 3 packaging"
    },
  })
  items
}

///|
/// Per-target capability row (`✓` ready, `–` not applicable on this host, `✗` missing prerequisite).
#derive(Debug, Eq)
pub(all) struct TargetCapability {
  target : String
  build_state : String
  pack_state : String
  run_state : String
  fix : String
}

///|
fn probe_ok(probes : Array[ProbeItem], name : String) -> Bool {
  for p in probes {
    if p.name == name && p.ok {
      return true
    }
  }
  false
}

///|
fn pad_right(s : String, width : Int32) -> String {
  let sb = StringBuilder()
  sb.write_string(s)
  for _ in s.length()..<width {
    sb.write_char(' ')
  }
  sb.to_string()
}

///|
async fn probe_js_tools() -> Array[ProbeItem] {
  let items : Array[ProbeItem] = []
  let caps_item : ProbeItem = try {
    let caps = @CoreFfi.js_capabilities()
    if caps.js_bundler {
      let css_tag = if caps.css_bundler {
        " + lightningcss \{caps.lightningcss_version}"
      } else {
        ""
      }
      {
        name: "oxc-rolldown",
        category: "js",
        ok: true,
        path: "built-in (xtool_core)",
        version: "oxc \{caps.oxc_version} + rolldown \{caps.rolldown_version}\{css_tag}",
        detail: "runtimes: " + caps.runtimes.join(", "),
      }
    } else {
      {
        name: "oxc-rolldown",
        category: "js",
        ok: false,
        path: "",
        version: "",
        detail: "xtool_core compiled without js-bundler feature",
      }
    }
  } catch {
    err =>
      {
        name: "oxc-rolldown",
        category: "js",
        ok: false,
        path: "",
        version: "",
        detail: "probe failed: \{err}",
      }
  }
  items.push(caps_item)

  items.push(probe_simple_tool("node", "js", "node", ["--version"], []))
  items.push(probe_simple_tool("bun", "js", "bun", ["--version"], []))
  items.push(probe_simple_tool("workerd", "js", "workerd", ["--version"], []))
  items.push(probe_simple_tool("wrangler", "js", "wrangler", ["--version"], []))

  let hermesc_env = match non_empty_env("MX_HERMESC") {
    Some(p) => Some(p)
    None => non_empty_env("HERMESC")
  }
  let hermesc_item = match hermesc_env {
    Some(p) if is_executable_file(p) => {
      let (_, out, err) = run_cmd(p, ["--version"])
      let ver = first_line(if out.length() > 0 { out } else { err })
      {
        name: "hermesc",
        category: "js",
        ok: true,
        path: p,
        version: ver,
        detail: "via MX_HERMESC/HERMESC",
      }
    }
    _ => probe_simple_tool("hermesc", "js", "hermesc", ["--version"], [])
  }
  items.push(hermesc_item)

  let hermes_env = match non_empty_env("MX_HERMES") {
    Some(p) => Some(p)
    None => non_empty_env("HERMES")
  }
  let hermes_item = match hermes_env {
    Some(p) if is_executable_file(p) => {
      let (_, out, err) = run_cmd(p, ["--version"])
      let ver = first_line(if out.length() > 0 { out } else { err })
      {
        name: "hermes",
        category: "js",
        ok: true,
        path: p,
        version: ver,
        detail: "via MX_HERMES/HERMES",
      }
    }
    _ => probe_simple_tool("hermes", "js", "hermes", ["--version"], [])
  }
  items.push(hermes_item)

  let tsn_env = match non_empty_env("MX_TSN") {
    Some(p) => Some(p)
    None => non_empty_env("TSN")
  }
  let tsn_item = match tsn_env {
    Some(p) if is_executable_file(p) => {
      let (_, out, err) = run_cmd(p, ["--version"])
      let ver = first_line(if out.length() > 0 { out } else { err })
      {
        name: "tsn",
        category: "js",
        ok: true,
        path: p,
        version: ver,
        detail: "via MX_TSN/TSN (optional)",
      }
    }
    _ => probe_simple_tool("tsn", "js", "tsn", ["--version"], [])
  }
  items.push(tsn_item)
  items
}

///|
/// Computes the `<target> build | pack | run` readiness matrix from `DoctorReport`.
pub fn compute_target_matrix(report : DoctorReport) -> Array[TargetCapability] {
  let has_moon = probe_ok(report.probes, "moon")
  let has_zig = probe_ok(report.probes, "zig")
  let has_macosx_sdk = probe_ok(report.probes, "macosx-sdk")
  let has_iphoneos_sdk = probe_ok(report.probes, "iphoneos-sdk")
  let has_iossim_sdk = probe_ok(report.probes, "iphonesimulator-sdk")
  let has_darwin_clang = probe_ok(report.probes, "darwin-cross-clang")
  let has_ndk = probe_ok(report.probes, "android-ndk")
  let has_bt = probe_ok(report.probes, "android-build-tools") &&
    probe_ok(report.probes, "android-platform")
  let has_wasdk = probe_ok(report.probes, "winappsdk")
  let has_xwin = probe_ok(report.probes, "xwin-sysroot")
  let is_mac = report.host_os == "macos"
  let is_lin = report.host_os == "linux"
  let is_win = report.host_os == "windows"

  let rows : Array[TargetCapability] = []
  let mac_build = if has_moon &&
    (
      (is_mac && has_macosx_sdk) ||
      (!is_mac && has_darwin_clang && has_macosx_sdk)
    ) {
    "ok"
  } else {
    "missing"
  }
  let ios_sim_build = if has_moon &&
    (
      (is_mac && has_iossim_sdk) ||
      (!is_mac && has_darwin_clang && has_iossim_sdk)
    ) {
    "ok"
  } else {
    "missing"
  }
  let ios_build = if has_moon &&
    (
      (is_mac && has_iphoneos_sdk) ||
      (!is_mac && has_darwin_clang && has_iphoneos_sdk)
    ) {
    "ok"
  } else {
    "missing"
  }
  rows.push({
    target: "macos-arm64",
    build_state: mac_build,
    pack_state: mac_build,
    run_state: if is_mac && report.host_arch == "arm64" && mac_build == "ok" {
      "ok"
    } else {
      "na"
    },
    fix: if mac_build == "ok" {
      ""
    } else if is_mac {
      "xcode-select --install"
    } else {
      "mx sdk extract-xcode <Xcode.xip> (or set DARWIN_SYSROOT)"
    },
  })
  rows.push({
    target: "macos-x86_64",
    build_state: mac_build,
    pack_state: mac_build,
    run_state: if is_mac && mac_build == "ok" {
      "ok"
    } else {
      "na"
    },
    fix: if mac_build == "ok" {
      ""
    } else if is_mac {
      "xcode-select --install"
    } else {
      "mx sdk extract-xcode <Xcode.xip> (or set DARWIN_SYSROOT)"
    },
  })
  rows.push({
    target: "ios-sim-arm64",
    build_state: ios_sim_build,
    pack_state: ios_sim_build,
    run_state: if is_mac && ios_sim_build == "ok" {
      "ok"
    } else {
      "na"
    },
    fix: if ios_sim_build == "ok" {
      ""
    } else if is_mac {
      "Requires Xcode iOS Simulator SDK"
    } else {
      "mx sdk extract-xcode <Xcode.xip> (or set DARWIN_SYSROOT with iPhoneSimulator.sdk)"
    },
  })
  rows.push({
    target: "ios-arm64",
    build_state: ios_build,
    pack_state: ios_build,
    run_state: if is_mac && ios_build == "ok" {
      "ok"
    } else {
      "na"
    },
    fix: if ios_build == "ok" {
      ""
    } else if is_mac {
      "Requires Xcode iOS SDK"
    } else {
      "mx sdk extract-xcode <Xcode.xip> (or set DARWIN_SYSROOT with iPhoneOS.sdk)"
    },
  })
  let and_build = if has_moon && has_ndk { "ok" } else { "missing" }
  let and_pack = if and_build == "ok" && has_bt { "ok" } else { "missing" }
  rows.push({
    target: "android-arm64",
    build_state: and_build,
    pack_state: and_pack,
    run_state: if and_pack == "ok" {
      "ok"
    } else {
      "missing"
    },
    fix: if and_pack == "ok" {
      ""
    } else {
      "Install Android NDK + build-tools + android-35 (set ANDROID_HOME)"
    },
  })
  rows.push({
    target: "android-x86_64",
    build_state: and_build,
    pack_state: and_pack,
    run_state: if and_pack == "ok" {
      "ok"
    } else {
      "missing"
    },
    fix: if and_pack == "ok" {
      ""
    } else {
      "Install Android NDK + build-tools + android-35 (set ANDROID_HOME)"
    },
  })
  let lin_build = if has_moon && (is_lin || has_zig) { "ok" } else { "missing" }
  rows.push({
    target: "linux-x86_64",
    build_state: lin_build,
    pack_state: lin_build,
    run_state: if is_lin && report.host_arch == "x86_64" && lin_build == "ok" {
      "ok"
    } else {
      "na"
    },
    fix: if lin_build == "ok" {
      ""
    } else {
      "Install zig for cross-compiling Linux targets"
    },
  })
  rows.push({
    target: "linux-arm64",
    build_state: lin_build,
    pack_state: lin_build,
    run_state: if is_lin && report.host_arch == "arm64" && lin_build == "ok" {
      "ok"
    } else {
      "na"
    },
    fix: if lin_build == "ok" {
      ""
    } else {
      "Install zig for cross-compiling Linux targets"
    },
  })
  let win_build = if has_moon && (is_win || has_zig || has_xwin) {
    "ok"
  } else {
    "missing"
  }
  let win_pack = win_build
  rows.push({
    target: "windows-x86_64",
    build_state: win_build,
    pack_state: win_pack,
    run_state: if is_win && win_pack == "ok" {
      "ok"
    } else {
      "na"
    },
    fix: if win_build != "ok" {
      "mx sdk install windows --accept-ms-license"
    } else if !has_wasdk {
      "For WinUI 3 self-contained: mx sdk install winappsdk --version 1.8 --arch x64 --accept-ms-license"
    } else {
      ""
    },
  })
  rows.push({
    target: "windows-arm64",
    build_state: win_build,
    pack_state: win_pack,
    run_state: if is_win && report.host_arch == "arm64" && win_pack == "ok" {
      "ok"
    } else {
      "na"
    },
    fix: if win_build != "ok" {
      "mx sdk install windows --arch arm64 --accept-ms-license"
    } else if !has_wasdk {
      "For WinUI 3 self-contained: mx sdk install winappsdk --version 1.8 --arch arm64 --accept-ms-license"
    } else {
      ""
    },
  })
  let has_oxc = probe_ok(report.probes, "oxc-rolldown")
  let has_node = probe_ok(report.probes, "node")
  let has_bun = probe_ok(report.probes, "bun")
  let has_workerd = probe_ok(report.probes, "workerd") ||
    probe_ok(report.probes, "wrangler")
  let has_hermesc = probe_ok(report.probes, "hermesc")
  let has_hermes = probe_ok(report.probes, "hermes")
  let has_tsn = probe_ok(report.probes, "tsn")
  let js_build = if has_moon && has_oxc { "ok" } else { "missing" }
  rows.push({
    target: "web",
    build_state: js_build,
    pack_state: js_build,
    run_state: if js_build == "ok" {
      "ok"
    } else {
      "missing"
    },
    fix: if js_build == "ok" {
      ""
    } else {
      "Install MoonBit CLI (`moon`) with js-bundler xtool_core"
    },
  })
  rows.push({
    target: "workerd",
    build_state: js_build,
    pack_state: js_build,
    run_state: if js_build == "ok" && has_workerd {
      "ok"
    } else {
      "missing"
    },
    fix: if has_workerd {
      ""
    } else {
      "Install wrangler or workerd for local `mx run --target workerd`"
    },
  })
  rows.push({
    target: "node",
    build_state: js_build,
    pack_state: js_build,
    run_state: if js_build == "ok" && has_node {
      "ok"
    } else {
      "missing"
    },
    fix: if has_node {
      ""
    } else {
      "Install Node.js for `mx run --target node`"
    },
  })
  rows.push({
    target: "bun",
    build_state: js_build,
    pack_state: js_build,
    run_state: if js_build == "ok" && has_bun {
      "ok"
    } else {
      "missing"
    },
    fix: if has_bun {
      ""
    } else {
      "Install Bun for `mx run --target bun`"
    },
  })
  rows.push({
    target: "hermes",
    build_state: js_build,
    pack_state: js_build,
    run_state: if js_build == "ok" && has_hermes {
      "ok"
    } else {
      "missing"
    },
    fix: if has_hermes && has_hermesc {
      ""
    } else {
      "Set MX_HERMESC / MX_HERMES (or install hermesc/hermes on PATH) for .hbc & `mx run`"
    },
  })
  rows.push({
    target: "tsn",
    build_state: if has_tsn {
      "ok"
    } else {
      "missing"
    },
    pack_state: if has_tsn {
      "ok"
    } else {
      "missing"
    },
    run_state: if has_tsn {
      "ok"
    } else {
      "missing"
    },
    fix: if has_tsn {
      ""
    } else {
      "Optional: set MX_TSN or install tsn on PATH for TS AOT"
    },
  })
  rows
}

///|
fn cap_glyph(state : String) -> String {
  match state {
    "ok" => "✓"
    "na" => "–"
    _ => "✗"
  }
}

///|
pub async fn run_doctor(target_filter : String?) -> DoctorReport {
  let host_os = detect_host_os()
  let host_arch = detect_host_arch()
  let home = home_dir()
  let mut moon_work = ""
  let mut core_items : Array[ProbeItem] = []
  let mut apple_items : Array[ProbeItem] = []
  let mut android_items : Array[ProbeItem] = []
  let mut linux_items : Array[ProbeItem] = []
  let mut llvm_items : Array[ProbeItem] = []
  let mut win_items : Array[ProbeItem] = []
  let mut js_items : Array[ProbeItem] = []

  let has_darwin_env = non_empty_env("DARWIN_SYSROOT") is Some(_) ||
    non_empty_env("MACOS_SYSROOT") is Some(_) ||
    non_empty_env("XTOOL_HOME") is Some(_) ||
    is_dir(join_path(home, ".cache/mbt/sdk/darwin-sysroot")) ||
    is_dir(join_path(home, ".cache/mbt-xtool/sdks/darwin"))
  let do_apple = should_probe_category(target_filter, "apple") &&
    (host_os == "macos" || target_filter is Some(_) || has_darwin_env)
  let do_android = should_probe_category(target_filter, "android")
  let do_linux = should_probe_category(target_filter, "linux")
  let do_llvm = should_probe_category(target_filter, "llvm")
  let do_win = should_probe_category(target_filter, "windows")
  let do_js = should_probe_category(target_filter, "js")

  @async.with_task_group(group => {
    group.spawn_bg(() => {
      let (mw, items) = probe_core_tools(home)
      moon_work = mw
      core_items = items
    })
    if do_apple {
      group.spawn_bg(() => apple_items = probe_apple_tools(host_os, home))
    }
    if do_android {
      group.spawn_bg(() => android_items = probe_android_tools(home))
    }
    if do_linux {
      group.spawn_bg(() => linux_items = probe_linux_cross_tools())
    }
    if do_llvm {
      group.spawn_bg(() => llvm_items = probe_llvm_tools())
    }
    if do_win {
      group.spawn_bg(() => win_items = probe_windows_tools(home))
    }
    if do_js {
      group.spawn_bg(() => js_items = probe_js_tools())
    }
  })

  let probes : Array[ProbeItem] = []
  for
    batch in [
      core_items, apple_items, android_items, linux_items, llvm_items, win_items,
      js_items,
    ] {
    for item in batch {
      probes.push(item)
    }
  }

  let (summary_ok, summary_warn) = summarize_probes(probes)
  { host_os, host_arch, moon_work, probes, summary_ok, summary_warn, }
}

///|
pub fn format_doctor_text(report : DoctorReport) -> String {
  let sb = StringBuilder()
  sb.write_string("mx doctor\n")
  sb.write_string("  host: \{report.host_os}/\{report.host_arch}\n")
  let mw_display = if report.moon_work.length() > 0 {
    report.moon_work
  } else {
    "(unset)"
  }
  sb.write_string("  moon_work: \{mw_display}\n\n")
  let mut last_cat = ""
  for p in report.probes {
    if p.category != last_cat {
      last_cat = p.category
      sb.write_string("[\{p.category}]\n")
    }
    let badge = if p.ok { "ok" } else { "warn" }
    sb.write_string("  [\{badge}] \{p.name}")
    if p.version.length() > 0 {
      sb.write_string(" (\{p.version})")
    }
    if p.path.length() > 0 {
      sb.write_string(" -> \{p.path}")
    }
    if p.detail.length() > 0 {
      sb.write_string(" : \{p.detail}")
    }
    sb.write_char('\n')
  }
  let matrix = compute_target_matrix(report)
  sb.write_string("\n[targets]\n")
  sb.write_string("  TARGET          BUILD  PACK   RUN    NOTE\n")
  for row in matrix {
    let t = pad_right(row.target, 16)
    let b = pad_right(cap_glyph(row.build_state), 7)
    let pk = pad_right(cap_glyph(row.pack_state), 7)
    let rn = pad_right(cap_glyph(row.run_state), 7)
    sb.write_string("  \{t}\{b}\{pk}\{rn}\{row.fix}\n")
  }
  sb.write_string(
    "\nSummary: \{report.summary_ok} ok, \{report.summary_warn} warnings\n",
  )
  sb.to_string()
}

///|
pub fn format_doctor_json(report : DoctorReport) -> String {
  let probe_jsons : Array[Json] = []
  for p in report.probes {
    probe_jsons.push(
      Json::object({
        "name": Json::string(p.name),
        "category": Json::string(p.category),
        "ok": Json::boolean(p.ok),
        "path": Json::string(p.path),
        "version": Json::string(p.version),
        "detail": Json::string(p.detail),
      }),
    )
  }
  let matrix_jsons : Array[Json] = []
  for row in compute_target_matrix(report) {
    matrix_jsons.push(
      Json::object({
        "target": Json::string(row.target),
        "build": Json::string(row.build_state),
        "pack": Json::string(row.pack_state),
        "run": Json::string(row.run_state),
        "fix": Json::string(row.fix),
      }),
    )
  }
  let doc = Json::object({
    "host_os": Json::string(report.host_os),
    "host_arch": Json::string(report.host_arch),
    "moon_work": Json::string(report.moon_work),
    "summary_ok": Json::number(report.summary_ok.to_double()),
    "summary_warn": Json::number(report.summary_warn.to_double()),
    "probes": Json::array(probe_jsons),
    "matrix": Json::array(matrix_jsons),
  })
  doc.stringify(indent=2)
}
