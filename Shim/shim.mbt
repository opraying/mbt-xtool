///|
fn str_in_list(arr : Array[String], needle : String) -> Bool {
  for item in arr {
    if item == needle {
      return true
    }
  }
  false
}

///|
fn should_strip_arg(strip_flags : Array[String], arg : String) -> Bool {
  for pat in strip_flags {
    if arg == pat {
      return true
    }
    if !pat.has_prefix("-") &&
      !pat.contains("/") &&
      !pat.contains("\\") &&
      (arg.has_suffix("/" + pat) || arg.has_suffix("\\" + pat)) {
      return true
    }
  }
  false
}

///|
fn is_runtime_env_c_path(arg : String) -> Bool {
  arg == "lib/runtime/env.c" ||
  arg.has_suffix("/lib/runtime/env.c") ||
  arg.has_suffix("\\lib\\runtime\\env.c")
}

///|
fn is_runtime_c_path(arg : String) -> Bool {
  (
    arg.has_prefix("lib/runtime/") ||
    arg.contains("/lib/runtime/") ||
    arg.has_prefix("lib\\runtime\\") ||
    arg.contains("\\lib\\runtime\\")
  ) &&
  arg.has_suffix(".c")
}

///|
fn is_msvc_cl_path(cc_bin : String) -> Bool {
  let low = cc_bin.to_lower()
  low == "cl" ||
  low == "cl.exe" ||
  low.has_suffix("/cl.exe") ||
  low.has_suffix("\\cl.exe") ||
  low == "clang-cl" ||
  low == "clang-cl.exe" ||
  low.has_suffix("/clang-cl") ||
  low.has_suffix("/clang-cl.exe") ||
  low.has_suffix("\\clang-cl.exe")
}

///|
fn is_windows_gnu_mode(manifest : ShimManifest) -> Bool {
  manifest.dumpmachine.to_lower().contains("windows-gnu") ||
  (
    manifest.target_id.has_prefix("windows-") &&
    str_in_list(manifest.cc_prefix_args, "cc")
  )
}

///|
fn is_windows_msvc_clang_mode(manifest : ShimManifest) -> Bool {
  manifest.target_id.has_prefix("windows-") &&
  manifest.dumpmachine.to_lower().contains("windows-msvc") &&
  !is_msvc_cl_path(manifest.cc_bin) &&
  !str_in_list(manifest.cc_prefix_args, "cc")
}

///|
fn rewrite_windows_gnu_lib_arg(arg : String) -> String {
  if !arg.has_prefix("-") &&
    !arg.contains("/") &&
    !arg.contains("\\") &&
    arg.length() > 4 &&
    arg.to_lower().has_suffix(".lib") {
    let stem = arg.clamped_view(start=0, end=arg.length() - 4).to_owned()
    "-l" + stem.to_lower()
  } else {
    arg
  }
}

///|
let known_windows_sdk_libs : Array[String] = [
  "advapi32", "bcrypt", "comctl32", "comdlg32", "crypt32", "d2d1", "d3d11", "dbghelp",
  "dwmapi", "dwrite", "dxgi", "gdi32", "imm32", "iphlpapi", "kernel32", "mswsock",
  "ncrypt", "netapi32", "ntdll", "ole32", "oleaut32", "powrprof", "psapi", "runtimeobject",
  "secur32", "shcore", "shell32", "shlwapi", "user32", "userenv", "uxtheme", "version",
  "windowsapp", "winhttp", "winmm", "ws2_32", "wtsapi32",
]

///|
fn rewrite_windows_msvc_clang_link_arg(arg : String) -> String {
  if arg.has_prefix("-l") && !arg.contains("/") && !arg.contains("\\") {
    let stem = arg.clamped_view(start=2, end=arg.length()).to_lower().to_owned()
    if str_in_list(known_windows_sdk_libs, stem) {
      "-l" + stem
    } else {
      arg
    }
  } else if !arg.has_prefix("-") &&
    !arg.contains("/") &&
    !arg.contains("\\") &&
    arg.length() > 4 &&
    arg.to_lower().has_suffix(".lib") {
    let stem = arg
      .clamped_view(start=0, end=arg.length() - 4)
      .to_lower()
      .to_owned()
    if str_in_list(known_windows_sdk_libs, stem) {
      "-Wl," + stem + ".lib"
    } else {
      arg
    }
  } else {
    arg
  }
}

///|
/// Builds the target-expanded compiler invocation `(executable, final_argv, is_probe)`.
///
/// Rules:
/// - Single-arg `-dumpmachine`: returns `("", [manifest.dumpmachine], true)` when
///   `manifest.dumpmachine` is non-empty, or forwards to `manifest.cc_bin` with
///   target flags when empty.
/// - Single-arg `--version` / `-v`: forwards with target flags and never wraps `ccache`.
/// - `-c` compiles expand target flags, `runtime_c_flags` (for `*/lib/runtime/*.c`),
///   and `compat_env_c_flags` (for `*/lib/runtime/env.c`) BEFORE wrapping with `ccache_bin`.
/// - Link invocations strip host-only flags, rewrite bare `*.lib` args in `windows-gnu` mode,
///   inject `link_flags`, and append `stub_libs` without `ccache`.
pub fn build_cc_argv(
  manifest : ShimManifest,
  incoming_args : Array[String],
) -> (String, Array[String], Bool) {
  if incoming_args.length() == 1 && incoming_args[0] == "-dumpmachine" {
    if manifest.dumpmachine.length() > 0 {
      return ("", [manifest.dumpmachine], true)
    }
    let probe_args : Array[String] = []
    probe_args.append(manifest.cc_prefix_args[:])
    probe_args.append(manifest.common_flags[:])
    probe_args.push("-dumpmachine")
    return (manifest.cc_bin, probe_args, true)
  }

  if incoming_args.length() == 1 &&
    (incoming_args[0] == "--version" || incoming_args[0] == "-v") {
    let probe_args : Array[String] = []
    probe_args.append(manifest.cc_prefix_args[:])
    probe_args.append(manifest.common_flags[:])
    probe_args.push(incoming_args[0])
    return (manifest.cc_bin, probe_args, true)
  }

  let mut is_compile_only = false
  let mut is_compile_obj = false
  let mut is_runtime_env_c = false
  let mut is_runtime_c = false
  for arg in incoming_args {
    if arg == "-c" {
      is_compile_only = true
      is_compile_obj = true
    } else if arg == "-S" ||
      arg == "-E" ||
      arg == "-M" ||
      arg == "-MM" ||
      arg == "-fsyntax-only" {
      is_compile_only = true
    }
    if is_runtime_env_c_path(arg) {
      is_runtime_env_c = true
    }
    if is_runtime_c_path(arg) {
      is_runtime_c = true
    }
  }

  let windows_gnu = is_windows_gnu_mode(manifest)
  let windows_msvc_clang = is_windows_msvc_clang_mode(manifest)
  let strip_runtime_stacktrace = is_compile_only &&
    is_runtime_c &&
    manifest.runtime_c_flags.length() > 0 &&
    manifest.target_id.has_prefix("windows-")

  let filtered : Array[String] = []
  let mut i = 0
  while i < incoming_args.length() {
    let arg = incoming_args[i]
    if str_in_list(manifest.strip_flag_pairs, arg) {
      i += 2
      continue
    }
    if should_strip_arg(manifest.strip_flags, arg) {
      i += 1
      continue
    }
    if strip_runtime_stacktrace && arg == "-DMOONBIT_ALLOW_STACKTRACE" {
      i += 1
      continue
    }
    let out_arg = if !is_compile_only && windows_gnu {
      rewrite_windows_gnu_lib_arg(arg)
    } else if !is_compile_only && windows_msvc_clang {
      rewrite_windows_msvc_clang_link_arg(arg)
    } else {
      arg
    }
    filtered.push(out_arg)
    i += 1
  }

  let expanded : Array[String] = []
  expanded.append(manifest.cc_prefix_args[:])
  expanded.append(manifest.common_flags[:])
  if is_compile_only {
    for f in manifest.compile_flags {
      // Omit project-specific -ffile-prefix-map when compiling MoonBit stdlib runtime
      // sources so ccache hits 100% across all projects sharing the same target triple.
      if is_runtime_c && f.has_prefix("-ffile-prefix-map=") {
        continue
      }
      expanded.push(f)
    }
    if is_runtime_c {
      expanded.append(manifest.runtime_c_flags[:])
    }
    if is_runtime_env_c {
      expanded.append(manifest.compat_env_c_flags[:])
    }
    expanded.append(filtered[:])
  } else {
    expanded.append(manifest.link_flags[:])
    expanded.append(filtered[:])
    expanded.append(manifest.stub_libs[:])
  }

  if manifest.ccache_bin.length() > 0 && is_compile_obj {
    let ccache_args : Array[String] = [manifest.cc_bin]
    ccache_args.append(expanded[:])
    return (manifest.ccache_bin, ccache_args, false)
  }
  (manifest.cc_bin, expanded, false)
}

///|
fn path_basename(path : String) -> String {
  let clean = if path.length() > 1 &&
    (path.has_suffix("/") || path.has_suffix("\\")) {
    path.clamped_view(start=0, end=path.length() - 1).to_owned()
  } else {
    path
  }
  let slash_idx = clean.rev_find("/")
  let bslash_idx = clean.rev_find("\\")
  let sep_idx = match (slash_idx, bslash_idx) {
    (Some(a), Some(b)) => Some(if a > b { a } else { b })
    (Some(a), None) => Some(a)
    (None, Some(b)) => Some(b)
    (None, None) => None
  }
  match sep_idx {
    Some(i) => clean.clamped_view(start=i + 1, end=clean.length()).to_owned()
    None => clean
  }
}

///|
fn path_parent_dir(path : String) -> String? {
  let last_slash = path.rev_find("/")
  let last_back = path.rev_find("\\")
  let sep_idx = match (last_slash, last_back) {
    (Some(a), Some(b)) => Some(if a > b { a } else { b })
    (Some(a), None) => Some(a)
    (None, Some(b)) => Some(b)
    (None, None) => None
  }
  match sep_idx {
    Some(0) => Some(path.clamped_view(start=0, end=1).to_owned())
    Some(i) => Some(path.clamped_view(start=0, end=i).to_owned())
    None => None
  }
}

///|
fn normalize_shim_tool(basename : String) -> String? {
  match basename.to_lower() {
    "cc" | "cc.exe" => Some("cc")
    "ar" | "ar.exe" => Some("ar")
    "ranlib" | "ranlib.exe" => Some("ranlib")
    _ => None
  }
}

///|
fn is_zig_bin(bin : String) -> Bool {
  let name = path_basename(bin).to_lower()
  name == "zig" || name == "zig.exe"
}

///|
fn derive_ranlib_cmd(
  ar_bin : String,
  raw_args : Array[String],
) -> (String, Array[String]) {
  if is_zig_bin(ar_bin) {
    let args : Array[String] = ["ranlib"]
    args.append(raw_args[:])
    return (ar_bin, args)
  }
  let base = path_basename(ar_bin)
  let ranlib_bin = if base == "llvm-ar" {
    match path_parent_dir(ar_bin) {
      Some(dir) => "\{dir}/llvm-ranlib"
      None => "llvm-ranlib"
    }
  } else if base == "llvm-ar.exe" {
    match path_parent_dir(ar_bin) {
      Some(dir) => "\{dir}/llvm-ranlib.exe"
      None => "llvm-ranlib.exe"
    }
  } else if base == "ar" {
    match path_parent_dir(ar_bin) {
      Some(dir) => "\{dir}/ranlib"
      None => "ranlib"
    }
  } else if base == "ar.exe" {
    match path_parent_dir(ar_bin) {
      Some(dir) => "\{dir}/ranlib.exe"
      None => "ranlib.exe"
    }
  } else {
    "ranlib"
  }
  (ranlib_bin, raw_args)
}

///|
async fn resolve_lcolon_args(args : Array[String]) -> Array[String] {
  let lib_dirs : Array[String] = []
  let mut prev_L = false
  for arg in args {
    if prev_L {
      lib_dirs.push(arg)
      prev_L = false
      continue
    }
    if arg == "-L" {
      prev_L = true
    } else if arg.has_prefix("-L") && arg.length() > 2 {
      lib_dirs.push(arg.clamped_view(start=2, end=arg.length()).to_owned())
    }
  }
  let resolved : Array[String] = []
  for arg in args {
    if arg.has_prefix("-l:") && arg.length() > 3 {
      let fname = arg.clamped_view(start=3, end=arg.length()).to_owned()
      let mut found : String? = None
      for dir in lib_dirs {
        let cand = "\{dir}/\{fname}"
        if @fs.exists(cand) {
          found = Some(cand)
          break
        }
      }
      match found {
        Some(p) => resolved.push(p)
        None => resolved.push(arg)
      }
    } else {
      resolved.push(arg)
    }
  }
  resolved
}

///|
async fn write_stderr_line(msg : String) -> Unit {
  @stdio.stderr.write(@utf8.encode("xtool-shim: \{msg}\n")) catch {
    _ => ()
  }
}

///|
async fn append_shim_log(
  manifest : ShimManifest,
  tool : String,
  raw_argv0 : String,
  raw_args : Array[String],
  program : String,
  final_args : Array[String],
) -> Unit {
  let log_path = match @env.get_env_var("MBT_XTOOL_SHIM_LOG") {
    Some(p) if p.length() > 0 => p
    _ => manifest.log_file
  }
  if log_path.length() == 0 {
    return
  }
  if path_parent_dir(log_path) is Some(dir) {
    @fs.mkdir(dir, recursive=true, allow_existing=true) catch {
      _ => ()
    }
  }
  let entry : Map[String, Json] = {
    "target_id": Json::string(manifest.target_id),
    "tool": Json::string(tool),
    "raw_argv0": Json::string(raw_argv0),
    "raw_args": Json::array(raw_args.map(Json::string)),
    "program": Json::string(program),
    "final_args": Json::array(final_args.map(Json::string)),
  }
  let line = Json::object(entry).stringify() + "\n"
  @fs.write_binary(
    log_path,
    @utf8.encode(line),
    append=true,
    create_mode=OpenOrCreate,
  ) catch {
    _ => ()
  }
}

///|
async fn exec_shim_tool(program : String, args : Array[String]) -> Int32 {
  let res = @process.run(
    program,
    args[:],
    stdin=Inherit,
    stdout=Inherit,
    stderr=Inherit,
    accepted_exit_code=_ => true,
  ) catch {
    err => {
      write_stderr_line("failed to run '\{program}': \{err}")
      return 127
    }
  }
  res.exit_code
}

///|
/// Checks whether `argv[0]` was invoked as `cc`, `ar`, or `ranlib` (or `.exe` variants).
/// If not a shim name, returns `None` immediately so normal CLI dispatch proceeds.
pub async fn run_shim_if_invoked(argv : Array[String]) -> Int32? {
  if argv.length() == 0 {
    return None
  }
  let raw_argv0 = argv[0]
  guard normalize_shim_tool(path_basename(raw_argv0)) is Some(tool) else {
    return None
  }

  let manifest_path = match @env.get_env_var("MBT_XTOOL_SHIM_MANIFEST") {
    Some(p) if p.length() > 0 => p
    _ => {
      write_stderr_line("MBT_XTOOL_SHIM_MANIFEST env var is not set")
      return Some(2)
    }
  }

  let manifest_text = @fs.read_text(manifest_path) catch {
    err => {
      write_stderr_line("failed to read manifest '\{manifest_path}': \{err}")
      return Some(2)
    }
  }

  guard shim_manifest_from_json(manifest_text) is Some(manifest) else {
    write_stderr_line("failed to parse manifest '\{manifest_path}'")
    return Some(2)
  }

  let incoming_args : Array[String] = []
  for i in 1..<argv.length() {
    incoming_args.push(argv[i])
  }

  let exit_code = match tool {
    "ar" => {
      let final_args : Array[String] = []
      if is_zig_bin(manifest.ar_bin) {
        final_args.push("ar")
      }
      final_args.append(incoming_args[:])
      append_shim_log(
        manifest,
        tool,
        raw_argv0,
        incoming_args,
        manifest.ar_bin,
        final_args,
      )
      exec_shim_tool(manifest.ar_bin, final_args)
    }
    "ranlib" => {
      let (ranlib_bin, final_args) = derive_ranlib_cmd(
        manifest.ar_bin,
        incoming_args,
      )
      append_shim_log(
        manifest, tool, raw_argv0, incoming_args, ranlib_bin, final_args,
      )
      exec_shim_tool(ranlib_bin, final_args)
    }
    _ => {
      let prepared_args = if manifest.target_id.has_prefix("linux-") {
        resolve_lcolon_args(incoming_args)
      } else {
        incoming_args
      }
      let (exe, final_args, is_probe) = build_cc_argv(manifest, prepared_args)
      if is_probe && exe.length() == 0 {
        let out = final_args[0]
        append_shim_log(
          manifest,
          tool,
          raw_argv0,
          incoming_args,
          "(builtin-dumpmachine)",
          [out],
        )
        @stdio.stdout.write(@utf8.encode("\{out}\n")) catch {
          _ => ()
        }
        0
      } else {
        append_shim_log(
          manifest, tool, raw_argv0, incoming_args, exe, final_args,
        )
        exec_shim_tool(exe, final_args)
      }
    }
  }
  Some(exit_code)
}
