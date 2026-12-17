///|
/// Programmatic MoonBit library facade over `mbt-xtool` manifest, build, pack, sign, doctor, device, and SDK pipelines.

///|
/// Current module version (kept in sync with `moon.mod` and `CHANGELOG.md`).
pub fn version() -> String {
  "0.7.0"
}

///|
/// Errors raised by `XtoolContext` high-level operations.
#derive(Debug)
pub(all) suberror XtoolError {
  XtoolError(String)
}

///|
pub impl Show for XtoolError with fn output(self, logger) {
  let XtoolError(msg) = self
  logger.write_string("XtoolError(\{msg})")
}

///|
/// Summary of a packed target artifact produced by `XtoolContext::pack`.
#derive(Eq, Debug)
pub(all) struct PackSummary {
  target : String
  format : String
  artifact_path : String
  target_dir : String
  sha256 : String
  slug : String
  bundle_id : String
  build_stdout : String
  build_stderr : String
  build_ms : Int64
  pack_ms : Int64
  stage_timings : Array[(String, Int64)]
  build_log_path : String
}

///|
fn pack_summary_to_json_val(s : PackSummary) -> Json {
  Json::object({
    "target": Json::string(s.target),
    "format": Json::string(s.format),
    "artifact_path": Json::string(s.artifact_path),
    "target_dir": Json::string(s.target_dir),
    "sha256": Json::string(s.sha256),
    "slug": Json::string(s.slug),
    "bundle_id": Json::string(s.bundle_id),
  })
}

///|
/// Serializes a single `PackSummary` as indented JSON.
pub fn PackSummary::to_json(self : PackSummary) -> String {
  pack_summary_to_json_val(self).stringify(indent=2)
}

///|
/// Formats a list of `PackSummary` entries as indented JSON.
pub fn format_pack_summaries_json(summaries : Array[PackSummary]) -> String {
  let items = summaries.map(pack_summary_to_json_val)
  Json::object({
    "count": Json::number(summaries.length().to_double()),
    "artifacts": Json::array(items),
  }).stringify(indent=2)
}

///|
/// Formats a list of `BuildResult` entries as indented JSON.
pub fn format_build_results_json(results : Array[@Build.BuildResult]) -> String {
  let items : Array[Json] = []
  for r in results {
    items.push(
      Json::object({
        "target": Json::string(@Shim.target_id(r.target)),
        "ok": Json::boolean(r.ok),
        "exit_code": Json::number(r.exit_code.to_double()),
        "target_dir": Json::string(r.target_dir),
        "artifact_path": Json::string(r.artifact_path),
        "error_msg": Json::string(r.error_msg),
      }),
    )
  }
  Json::object({
    "count": Json::number(results.length().to_double()),
    "results": Json::array(items),
  }).stringify(indent=2)
}

///|
/// Loaded project context for programmatic `mbt-xtool` builds, packaging, and capability generation.
#derive(Eq, Debug)
pub(all) struct XtoolContext {
  project_dir : String
  manifest_path : String
  manifest : @Manifest.AppManifest
  xtool_exe : String
  out_dir : String
  use_ccache : Bool
}

///|
fn is_abs_path(path : String) -> Bool {
  if path.has_prefix("/") || path.has_prefix("\\") {
    return true
  }
  if path.length() >= 3 {
    let c0 = path[0].unsafe_to_char()
    let c1 = path[1].unsafe_to_char()
    let c2 = path[2].unsafe_to_char()
    let is_alpha = (c0 >= 'A' && c0 <= 'Z') || (c0 >= 'a' && c0 <= 'z')
    if is_alpha && c1 == ':' && (c2 == '/' || c2 == '\\') {
      return true
    }
  }
  false
}

///|
fn join_path(a : String, b : String) -> String {
  if a.is_empty() {
    return b
  }
  if b.is_empty() {
    return a
  }
  if is_abs_path(b) {
    return b
  }
  if a.has_suffix("/") {
    "\{a}\{b}"
  } else {
    "\{a}/\{b}"
  }
}

///|
fn sanitize_android_id(raw : String) -> String {
  let buf = StringBuilder()
  for ch in raw {
    if ch == '-' {
      buf.write_char('_')
    } else {
      buf.write_char(ch)
    }
  }
  buf.to_string()
}

///|
fn basename_str(path : String) -> String {
  match path.rev_find("/") {
    Some(i) => path[i + 1:].to_owned()
    None => path
  }
}

///|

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
async fn resolve_exe_in_path(bin_name : String) -> String? noraise {
  match @env.get_env_var("PATH") {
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
      for dir_view in path_env.split(sep) {
        let dir = dir_view.trim().to_owned()
        if dir.is_empty() {
          continue
        }
        for ext in suffixes {
          let cand = join_path(dir, "\{bin_name}\{ext}")
          if (@fs.exists(cand) catch { _ => false }) {
            return Some(@fs.realpath(cand) catch { _ => cand })
          }
        }
      }
      None
    }
    None => None
  }
}

///|
async fn resolve_default_xtool_exe() -> String noraise {
  match @env.get_env_var("MBT_XTOOL_EXE") {
    Some(v) if !v.trim().is_empty() => {
      let p = v.trim().to_owned()
      return @fs.realpath(p) catch { _ => p }
    }
    _ => ()
  }
  let argv = @env.args()
  if argv.length() > 0 && !argv[0].is_empty() {
    let norm = argv[0].replace_all(old="\\", new="/")
    let base = basename_str(norm).to_lower()
    if base == "mx" ||
      base == "mx.exe" ||
      base == "mbt-xtool" ||
      base == "mbt-xtool.exe" ||
      base == "xtool" ||
      base == "xtool.exe" {
      if norm.contains("/") {
        return @fs.realpath(argv[0]) catch { _ => argv[0] }
      }
      if resolve_exe_in_path(argv[0]) is Some(found) {
        return found
      }
    }
  }
  match resolve_exe_in_path("mx") {
    Some(found) => found
    None =>
      match resolve_exe_in_path("mbt-xtool") {
        Some(found) => found
        None => "mx"
      }
  }
}

///|
/// Loads `mx.jsonc` (or legacy `mx.toml`) and initializes an `XtoolContext` for `project_dir`.
pub async fn XtoolContext::load(
  project_dir~ : String,
  manifest_path~ : String = "",
  out_dir~ : String = "",
  xtool_exe~ : String = "",
  use_ccache~ : Bool = true,
  variant~ : String = "",
) -> XtoolContext raise XtoolError {
  let cwd = @env.current_dir().unwrap_or(".")
  let abs_proj = if project_dir.trim().is_empty() {
    cwd
  } else if is_abs_path(project_dir) {
    project_dir
  } else {
    join_path(cwd, project_dir)
  }

  let resolved_manifest = if manifest_path.trim().is_empty() {
    let jsonc_cand = join_path(abs_proj, "mx.jsonc")
    let toml_cand = join_path(abs_proj, "mx.toml")
    if (@fs.exists(jsonc_cand) catch { _ => false }) {
      jsonc_cand
    } else if (@fs.exists(toml_cand) catch { _ => false }) {
      toml_cand
    } else {
      jsonc_cand
    }
  } else if is_abs_path(manifest_path) {
    manifest_path
  } else {
    let cwd_cand = join_path(cwd, manifest_path)
    if (@fs.exists(cwd_cand) catch { _ => false }) {
      cwd_cand
    } else {
      join_path(abs_proj, manifest_path)
    }
  }

  let base_manifest = @Manifest.load_manifest(resolved_manifest) catch {
    err => raise XtoolError("Manifest error: \{err}")
  }
  let manifest = if variant.trim().is_empty() {
    base_manifest
  } else {
    base_manifest.apply_variant(variant) catch {
      err => raise XtoolError("Variant error: \{err}")
    }
  }

  let resolved_out = if out_dir.trim().is_empty() {
    join_path(abs_proj, "dist")
  } else if is_abs_path(out_dir) {
    out_dir
  } else {
    join_path(cwd, out_dir)
  }

  let resolved_exe = if !xtool_exe.trim().is_empty() {
    let p = xtool_exe.trim().to_owned()
    if p.contains("/") || p.contains("\\") {
      @fs.realpath(p) catch {
        _ => p
      }
    } else {
      resolve_exe_in_path(p).unwrap_or(p)
    }
  } else {
    resolve_default_xtool_exe()
  }

  {
    project_dir: abs_proj,
    manifest_path: resolved_manifest,
    manifest,
    xtool_exe: resolved_exe,
    out_dir: resolved_out,
    use_ccache,
  }
}

///|
fn write_sidecar_build_log(
  dir : String,
  stdout : String,
  stderr : String,
) -> String {
  let sb = StringBuilder()
  let e = stderr.trim().to_owned()
  let o = stdout.trim().to_owned()
  if !e.is_empty() {
    sb.write_string(e)
    sb.write_char('\n')
  }
  if !o.is_empty() {
    if !e.is_empty() {
      sb.write_char('\n')
    }
    sb.write_string(o)
    sb.write_char('\n')
  }
  let content = sb.to_string()
  if dir.trim().is_empty() {
    return ""
  }
  let log_path = join_path(dir, "build.log")
  if content.is_empty() {
    let _ = @CoreFfi.fs_remove_all(log_path) catch { _ => () }
    return ""
  }
  let _ = @CoreFfi.fs_mkdir_all(dir) catch { _ => () }
  let ok = try {
    @CoreFfi.fs_write_text(log_path, content, mode=420)
    true
  } catch {
    _ => false
  }
  if ok {
    log_path
  } else {
    ""
  }
}

///|
/// Builds the configured entry package for `target` via `@Build.execute_build`.
pub async fn XtoolContext::build(
  self : XtoolContext,
  target : @Shim.TargetTriple,
  release~ : Bool = false,
  opt_size~ : Bool = false,
  stub_libs~ : Array[String] = [],
  quiet~ : Bool = false,
) -> @Build.BuildResult raise XtoolError {
  let effective_release = release || opt_size
  let family = @Shim.target_family(target)
  let entry_pkg = match @Manifest.resolve_entry_pkg(self.manifest, family) {
    Some(p) => p
    None =>
      raise XtoolError(
        "No [entry] package configured for target family '\{family}'",
      )
  }
  let min_os = match target {
    MacosArm64 | MacosX86_64 => self.manifest.apple.macos.min_os
    IosArm64 | IosSimArm64 => self.manifest.apple.ios.min_os
    _ => ""
  }
  let windows_subsystem = match target {
    WindowsX86_64 | WindowsArm64 => {
      let s = self.manifest.windows.subsystem.trim().to_lower()
      if !s.is_empty() {
        s.to_owned()
      } else if self.manifest.windows.ui_backend.trim().to_lower() == "winui3" {
        "windows"
      } else {
        ""
      }
    }
    _ => ""
  }
  // `android.jni_stubs`: extra static archives / objects linked into the
  // JNI `.so`. moon drops prebuild `link_configs` (e.g. wgpu-native's
  // `-lwgpu_native`) for `foreign_library` entries, so native kits must be
  // named here. Relative paths resolve against the project directory.
  let stub_libs = match target {
    AndroidArm64 | AndroidX86_64 => {
      let all = stub_libs.copy()
      for s in self.manifest.android.jni_stubs {
        let t = s.trim().to_owned()
        if t.is_empty() {
          continue
        }
        let is_abs = t.has_prefix("/") ||
          t.has_prefix("\\") ||
          (t.length() > 1 && t[1] == ':')
        all.push(if is_abs { t } else { join_path(self.project_dir, t) })
      }
      all
    }
    _ => stub_libs
  }
  let plan = @Build.BuildPlan::new(
    project_dir=self.project_dir,
    entry_pkg~,
    target~,
    release=effective_release,
    opt_size~,
    min_os~,
    min_glibc=self.manifest.linux.min_glibc,
    android_min_sdk=self.manifest.android.min_sdk,
    windows_subsystem~,
    stub_libs~,
    use_ccache=self.use_ccache,
  )
  let res = @Build.execute_build(plan, self.xtool_exe, quiet~) catch {
    err =>
      raise XtoolError("Build failed for \{@Shim.target_id(target)}: \{err}")
  }
  let log_path = write_sidecar_build_log(res.target_dir, res.stdout, res.stderr)
  if !res.ok {
    let suffix = if log_path.is_empty() {
      ""
    } else {
      "\nFull build log: \{log_path}"
    }
    raise XtoolError(
      "Build failed for \{@Shim.target_id(target)}: \{res.error_msg}\{suffix}",
    )
  }
  res
}

///|
fn resolve_manifest_assets(
  project_dir : String,
  assets : Array[String],
) -> Array[(String, String)] {
  let out : Array[(String, String)] = []
  for raw in assets {
    let trimmed = raw.trim().to_owned()
    if trimmed.is_empty() {
      continue
    }
    let clean_rel = trimmed
      .replace_all(old="\\", new="/")
      .trim_start(chars="/")
      .trim_end(chars="/")
      .to_owned()
    if clean_rel.is_empty() || clean_rel == "." {
      continue
    }
    let abs = if is_abs_path(trimmed) {
      trimmed
    } else {
      join_path(project_dir, clean_rel)
    }
    let exists = (@CoreFfi.fs_is_dir(abs) catch { _ => false }) ||
      (@CoreFfi.fs_is_file(abs) catch { _ => false })
    if exists {
      let rel = if is_abs_path(trimmed) { basename_str(abs) } else { clean_rel }
      out.push((abs, rel))
    }
  }
  out
}

///|
pub fn render_entitlements_plist(
  cap_entitlements : Map[String, @Plist.PlistValue],
  extra_entitlements : Map[String, @Manifest.TomlValue],
) -> String? {
  let overlay = @Manifest.toml_table_to_plist_dict(extra_entitlements)
  let merged = @Plist.merge_plist_dict(cap_entitlements, overlay)
  if merged.is_empty() {
    return None
  }
  Some(@Plist.render_plist_dict(merged))
}

///|
fn load_plist_overrides(
  project_dir : String,
  merge_path : String,
  inline_toml : Map[String, @Manifest.TomlValue],
) -> Map[String, @Plist.PlistValue] raise XtoolError {
  let mut base : Map[String, @Plist.PlistValue] = Map([])
  let mp = merge_path.trim().to_owned()
  if !mp.is_empty() {
    let abs = if is_abs_path(mp) { mp } else { join_path(project_dir, mp) }
    let raw = @CoreFfi.fs_read_bytes(abs) catch {
      err => raise XtoolError("read info_plist_merge '\{abs}': \{err}")
    }
    base = @Plist.parse_plist_dict_bytes(raw) catch {
      err => raise XtoolError("parse info_plist_merge '\{abs}': \{err}")
    }
  }
  let inline_dict = @Manifest.toml_table_to_plist_dict(inline_toml)
  @Plist.merge_plist_dict(base, inline_dict)
}

///|
fn non_empty_env_str(key : String) -> String? {
  match @env.get_env_var(key) {
    Some(v) if !v.trim().is_empty() => Some(v.trim().to_owned())
    _ => None
  }
}

///|
fn resolve_apple_signing_identity(manifest_signing : String) -> String? {
  match non_empty_env_str("MX_APPLE_SIGN_IDENTITY") {
    Some(v) => Some(v)
    None =>
      if non_empty_env_str("MX_APPLE_P12") is Some(_) {
        Some("p12")
      } else if non_empty_env_str("MX_APPLE_CERT_PEM") is Some(_) &&
        non_empty_env_str("MX_APPLE_KEY_PEM") is Some(_) {
        Some("pem")
      } else if manifest_signing.trim().is_empty() {
        None
      } else {
        Some(manifest_signing.trim().to_owned())
      }
  }
}

///|
fn resolve_android_keystore_from_env() -> (String?, String, String, String) raise XtoolError {
  match non_empty_env_str("MX_ANDROID_KEYSTORE") {
    None => (None, "android", "androiddebugkey", "android")
    Some(ks_path) => {
      let ks_pass = match @env.get_env_var("MX_ANDROID_KEYSTORE_PASS") {
        Some(v) if !v.is_empty() => v
        _ =>
          match @env.get_env_var("MX_KEYSTORE_PASSWORD") {
            Some(v) if !v.is_empty() => v
            _ =>
              raise XtoolError(
                "MX_ANDROID_KEYSTORE is set, but MX_ANDROID_KEYSTORE_PASS (or MX_KEYSTORE_PASSWORD) is missing",
              )
          }
      }
      let key_alias = match non_empty_env_str("MX_ANDROID_KEY_ALIAS") {
        Some(a) => a
        None =>
          raise XtoolError(
            "MX_ANDROID_KEYSTORE is set, but MX_ANDROID_KEY_ALIAS is missing",
          )
      }
      let key_pass = match @env.get_env_var("MX_ANDROID_KEY_PASS") {
        Some(v) if !v.is_empty() => v
        _ => ks_pass
      }
      (Some(ks_path), ks_pass, key_alias, key_pass)
    }
  }
}

///|
fn copy_tree_for_stage_inner(
  src : String,
  dst : String,
  depth : Int32,
) -> Unit raise XtoolError {
  if depth > 32 {
    raise XtoolError("copy_tree_for_stage exceeded max depth at '\{src}'")
  }
  if (@CoreFfi.fs_is_symlink(src) catch { _ => false }) {
    let target = @CoreFfi.fs_read_link(src) catch {
      err => raise XtoolError("read_link '\{src}': \{err}")
    }
    if target.is_empty() || target.has_prefix("/") || target.has_prefix("\\") {
      raise XtoolError("unsafe symlink target '\{target}' in asset '\{src}'")
    }
    @CoreFfi.fs_symlink(target, dst) catch {
      err => raise XtoolError("symlink '\{target}' -> '\{dst}': \{err}")
    }
    return
  }
  let is_dir = @CoreFfi.fs_is_dir(src) catch { _ => false }
  if is_dir {
    @CoreFfi.fs_mkdir_all(dst) catch {
      err => raise XtoolError("mkdir '\{dst}': \{err}")
    }
    let items = @CoreFfi.fs_list_dir(src) catch {
      err => raise XtoolError("list '\{src}': \{err}")
    }
    for item in items {
      copy_tree_for_stage_inner(
        join_path(src, item),
        join_path(dst, item),
        depth + 1,
      )
    }
  } else {
    let is_file = @CoreFfi.fs_is_file(src) catch { _ => false }
    if is_file {
      @CoreFfi.fs_copy_file(src, dst, mode=420) catch {
        err => raise XtoolError("copy asset '\{src}': \{err}")
      }
    }
  }
}

///|
fn copy_tree_for_stage(src : String, dst : String) -> Unit raise XtoolError {
  copy_tree_for_stage_inner(src, dst, 0)
}

///|
fn resolve_holt_prebuilt_binary(raw_path : String, slug : String) -> String {
  let norm = raw_path.replace_all(old="\\", new="/")
  if (@CoreFfi.fs_is_file(norm) catch { _ => false }) {
    return norm
  }
  if (@CoreFfi.fs_is_dir(norm) catch { _ => false }) {
    let macos_exe = join_path(norm, "Contents/MacOS/\{slug}")
    if (@CoreFfi.fs_is_file(macos_exe) catch { _ => false }) {
      return macos_exe
    }
    let macos_dir = join_path(norm, "Contents/MacOS")
    if (@CoreFfi.fs_is_dir(macos_dir) catch { _ => false }) {
      let items = @CoreFfi.fs_list_dir(macos_dir) catch { _ => [] }
      if !items.is_empty() {
        return join_path(macos_dir, items[0])
      }
    }
  }
  norm
}

///|
async fn run_tool_quiet(
  cmd : String,
  args : Array[String],
  cwd? : String,
  extra_env? : Map[String, String],
) -> (Int32, String) noraise {
  let res = match (cwd, extra_env) {
    (Some(c), Some(env)) =>
      @process.run(
        cmd,
        args[:],
        cwd=c,
        extra_env=env,
        stdin=@process.Empty,
        stdout=@process.Collect,
        stderr=@process.Collect,
        accepted_exit_code=_ => true,
      ) catch {
        err => return (-1, "\{err}")
      }
    (Some(c), None) =>
      @process.run(
        cmd,
        args[:],
        cwd=c,
        stdin=@process.Empty,
        stdout=@process.Collect,
        stderr=@process.Collect,
        accepted_exit_code=_ => true,
      ) catch {
        err => return (-1, "\{err}")
      }
    (None, Some(env)) =>
      @process.run(
        cmd,
        args[:],
        extra_env=env,
        stdin=@process.Empty,
        stdout=@process.Collect,
        stderr=@process.Collect,
        accepted_exit_code=_ => true,
      ) catch {
        err => return (-1, "\{err}")
      }
    (None, None) =>
      @process.run(
        cmd,
        args[:],
        stdin=@process.Empty,
        stdout=@process.Collect,
        stderr=@process.Collect,
        accepted_exit_code=_ => true,
      ) catch {
        err => return (-1, "\{err}")
      }
  }
  let stderr = res.stderr_text() catch { _ => "" }
  (res.exit_code, stderr)
}

///|
/// Extracts sidecar debug symbols into `<out_dir>/<tid>/symbols/` and strips a staged copy
/// of `binary_path` when `should_strip` is true, with a content-addressed SHA-256 cache.
/// Never mutates the original `_build` artifact. Returns `(path, cleanup_opt, cache_hit)`.
async fn prepare_pack_binary(
  binary_path : String,
  target : @Shim.TargetTriple,
  slug : String,
  out_dir : String,
  should_strip : Bool,
) -> (String, String?, Bool) noraise {
  if !should_strip || binary_path.is_empty() {
    return (binary_path, None, false)
  }
  if @Shim.is_js_target(target) {
    return (binary_path, None, false)
  }
  match target {
    WindowsX86_64 | WindowsArm64 => return (binary_path, None, false)
    _ => ()
  }
  let tid = @Shim.target_id(target)
  let target_out = join_path(out_dir, tid)
  let symbols_dir = join_path(target_out, "symbols")
  @CoreFfi.fs_mkdir_all(symbols_dir) catch {
    _ => return (binary_path, None, false)
  }
  let cache_sha_path = join_path(symbols_dir, ".strip-\{slug}.sha256")
  let cached_bin = join_path(symbols_dir, "\{slug}.stripped")
  let src_sha = @CoreFfi.sha256_file(binary_path) catch { _ => "" }
  let sidecar_present = match target {
    MacosArm64 | MacosX86_64 | IosArm64 | IosSimArm64 =>
      if resolve_exe_in_path("dsymutil") is Some(_) {
        @CoreFfi.fs_is_dir(join_path(symbols_dir, "\{slug}.dSYM")) catch {
          _ => false
        }
      } else {
        true
      }
    LinuxX86_64 | LinuxArm64 =>
      @CoreFfi.fs_is_file(join_path(symbols_dir, "\{slug}.debug")) catch {
        _ => false
      }
    AndroidArm64 | AndroidX86_64 => {
      let lslug = slug.replace_all(old="-", new="_")
      @CoreFfi.fs_is_file(join_path(symbols_dir, "lib\{lslug}.unstripped.so")) catch {
        _ => false
      }
    }
    _ => true
  }
  if !src_sha.is_empty() &&
    sidecar_present &&
    (@CoreFfi.fs_is_file(cached_bin) catch { _ => false }) {
    let prev_sha = (@CoreFfi.fs_read_text(cache_sha_path) catch { _ => "" })
      .trim()
      .to_owned()
    if prev_sha == src_sha {
      return (cached_bin, None, true)
    }
  }
  let staged = join_path(target_out, ".pack_bin_\{slug}")
  @CoreFfi.fs_remove_all(staged) catch {
    _ => ()
  }
  @CoreFfi.fs_copy_file(binary_path, staged, mode=493) catch {
    _ => return (binary_path, None, false)
  }
  let save_strip_cache = fn() {
    if !src_sha.is_empty() {
      let tok = @CoreFfi.unique_token()
      let tmp_bin = "\{cached_bin}.tmp.\{tok}"
      let tmp_sha = "\{cache_sha_path}.tmp.\{tok}"
      let copied = try {
        @CoreFfi.fs_copy_file(staged, tmp_bin, mode=493)
        @CoreFfi.fs_rename(tmp_bin, cached_bin)
        true
      } catch {
        _ => {
          let _ = @CoreFfi.fs_remove_all(tmp_bin) catch { _ => () }
          false
        }
      }
      if copied {
        let _ = try {
          @CoreFfi.fs_write_text(tmp_sha, src_sha, mode=420)
          @CoreFfi.fs_rename(tmp_sha, cache_sha_path)
        } catch {
          _ => {
            let _ = @CoreFfi.fs_remove_all(tmp_sha) catch { _ => () }
          }
        }
      }
    }
  }
  match target {
    MacosArm64 | MacosX86_64 | IosArm64 | IosSimArm64 => {
      let dsym_out = join_path(symbols_dir, "\{slug}.dSYM")
      @CoreFfi.fs_remove_all(dsym_out) catch {
        _ => ()
      }
      let mut dsym_ok = true
      if resolve_exe_in_path("dsymutil") is Some(dsym_bin) {
        let (drc, _) = run_tool_quiet(dsym_bin, [binary_path, "-o", dsym_out])
        dsym_ok = drc == 0
      }
      let mut strip_ok = false
      if @async.platform is MacOS {
        let strip_bin = resolve_exe_in_path("strip").unwrap_or("/usr/bin/strip")
        let (src, _) = run_tool_quiet(strip_bin, ["-x", staged])
        strip_ok = src == 0
      } else if (@Build.discover_llvm_bin("llvm-strip") catch { _ => None })
        is Some(lstrip) {
        let (src, _) = run_tool_quiet(lstrip, ["--strip-unneeded", staged])
        strip_ok = src == 0
      }
      if strip_ok && dsym_ok {
        save_strip_cache()
      }
      (staged, Some(staged), false)
    }
    LinuxX86_64 | LinuxArm64 => {
      let sym_out = join_path(symbols_dir, "\{slug}.debug")
      let sym_ok = try {
        @CoreFfi.fs_copy_file(binary_path, sym_out, mode=420)
        true
      } catch {
        _ => false
      }
      let mut strip_ok = false
      match (@Build.discover_llvm_bin("llvm-strip") catch { _ => None }) {
        Some(lstrip) => {
          let (src, _) = run_tool_quiet(lstrip, ["--strip-unneeded", staged])
          strip_ok = src == 0
        }
        None =>
          if resolve_exe_in_path("strip") is Some(sbin) {
            let (src, _) = run_tool_quiet(sbin, ["--strip-unneeded", staged])
            strip_ok = src == 0
          }
      }
      if strip_ok && sym_ok {
        save_strip_cache()
      }
      (staged, Some(staged), false)
    }
    AndroidArm64 | AndroidX86_64 => {
      let lib_slug = slug.replace_all(old="-", new="_")
      let sym_out = join_path(symbols_dir, "lib\{lib_slug}.unstripped.so")
      let sym_ok = try {
        @CoreFfi.fs_copy_file(binary_path, sym_out, mode=420)
        true
      } catch {
        _ => false
      }
      let strip_bin : String? = match
        (@Build.discover_android_ndk(26) catch { _ => None }) {
        Some((ndk_cc, _, _)) => {
          let norm = ndk_cc.replace_all(old="\\", new="/")
          let cand = match norm.rev_find("/") {
            Some(i) =>
              join_path(
                norm.clamped_view(start=0, end=i).to_owned(),
                "llvm-strip",
              )
            None => ""
          }
          if !cand.is_empty() && (@fs.exists(cand) catch { _ => false }) {
            Some(cand)
          } else {
            @Build.discover_llvm_bin("llvm-strip") catch {
              _ => None
            }
          }
        }
        None => @Build.discover_llvm_bin("llvm-strip") catch { _ => None }
      }
      let mut strip_ok = false
      if strip_bin is Some(sb) {
        let (src, _) = run_tool_quiet(sb, ["--strip-unneeded", staged])
        strip_ok = src == 0
      }
      if strip_ok && sym_ok {
        save_strip_cache()
      }
      (staged, Some(staged), false)
    }
    _ => (binary_path, None, false)
  }
}

///|
fn collect_files_with_ext(
  dir : String,
  ext : String,
  out : Array[String],
) -> Unit {
  let items = @CoreFfi.fs_list_dir(dir) catch { _ => return }
  items.sort()
  for name in items {
    let full = join_path(dir, name)
    let is_dir = @CoreFfi.fs_is_dir(full) catch { _ => false }
    if is_dir {
      collect_files_with_ext(full, ext, out)
    } else if name.has_suffix(ext) {
      out.push(full)
    }
  }
}

///|
async fn discover_mbt_jni_dir(project_dir : String) -> String? noraise {
  let cands : Array[String] = [
    join_path(project_dir, ".mooncakes/opraying/jni"),
    join_path(project_dir, "../mbt-jni"),
    join_path(project_dir, "../../mbt-jni"),
    join_path(project_dir, "../../../mbt-jni"),
    join_path(project_dir, "../../github/mbt-jni"),
  ]
  if (@Build.resolve_moon_work(project_dir) catch { _ => None }) is Some(mw) {
    let mw_txt = @fs.read_text(mw) catch { _ => "" }
    let mw_dir = {
      let norm = mw.replace_all(old="\\", new="/")
      match norm.rev_find("/") {
        Some(i) => norm.clamped_view(start=0, end=i).to_owned()
        None => "."
      }
    }
    cands.push(join_path(mw_dir, ".mooncakes/opraying/jni"))
    for raw in mw_txt.split("\n") {
      let line = raw.trim().to_owned()
      if line.contains("mbt-jni") && line.contains("\"") {
        match line.find("\"") {
          Some(s) => {
            let rest = line
              .clamped_view(start=s + 1, end=line.length())
              .to_owned()
            if rest.find("\"") is Some(e) {
              let rel = rest.clamped_view(start=0, end=e).to_owned()
              let abs = if is_abs_path(rel) {
                rel
              } else {
                join_path(mw_dir, rel)
              }
              cands.push(abs)
            }
          }
          None => ()
        }
      }
    }
  }
  for cand in cands {
    let has_host_gen = @CoreFfi.fs_is_file(
      join_path(cand, "JniHostGen/main.mbt"),
    ) catch {
      _ => false
    }
    if has_host_gen {
      return Some(@fs.realpath(cand) catch { _ => cand })
    }
  }
  None
}

///|
fn discover_android_jar_path(target_sdk : Int32) -> String? {
  let roots : Array[String] = []
  for env_name in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
    if @env.get_env_var(env_name) is Some(r) && !r.trim().is_empty() {
      roots.push(r.trim().to_owned())
    }
  }
  if @env.get_env_var("HOME") is Some(h) && !h.is_empty() {
    roots.push(join_path(h, "Library/Android/sdk"))
    roots.push(join_path(h, "Android/Sdk"))
  }
  roots.push("/opt/homebrew/share/android-commandlinetools")
  for root in roots {
    let exact = join_path(root, "platforms/android-\{target_sdk}/android.jar")
    if (@CoreFfi.fs_is_file(exact) catch { _ => false }) {
      return Some(exact)
    }
    for api in [35, 34, 33, 36] {
      let cand = join_path(root, "platforms/android-\{api}/android.jar")
      if (@CoreFfi.fs_is_file(cand) catch { _ => false }) {
        return Some(cand)
      }
    }
  }
  None
}

///|
fn read_custom_android_manifest(
  project_dir : String,
  entry_pkg : String,
) -> String? {
  let manifest_file = join_path(
    join_path(project_dir, entry_pkg),
    "AndroidManifest.xml",
  )
  if !(@CoreFfi.fs_is_file(manifest_file) catch { _ => false }) {
    return None
  }
  let raw = @CoreFfi.fs_read_text(manifest_file) catch { _ => "" }
  if raw.trim().is_empty() {
    None
  } else {
    Some(raw)
  }
}

///|
/// Detects `mbt.runtime.MbtActivity` in `<entry_pkg>/AndroidManifest.xml` and compiles
/// `MbtActivity.class`, JNI stubs, and `mbt/runtime/*.java` for `Pack.pack_android_apk`.
async fn prepare_android_mbt_activity(
  project_dir : String,
  entry_pkg : String,
  lib_slug : String,
  target_sdk : Int32,
  stage_root : String,
) -> (String, Array[String]) raise XtoolError {
  let manifest_file = join_path(
    join_path(project_dir, entry_pkg),
    "AndroidManifest.xml",
  )
  let manifest_txt = @fs.read_text(manifest_file) catch { _ => "" }
  if !manifest_txt.contains("mbt.runtime.MbtActivity") {
    return ("android.app.NativeActivity", [])
  }
  guard discover_mbt_jni_dir(project_dir) is Some(jni_dir) else {
    raise XtoolError(
      "Android manifest uses mbt.runtime.MbtActivity, but opraying/jni (JniHostGen) was not found",
    )
  }
  guard discover_android_jar_path(target_sdk) is Some(android_jar) else {
    raise XtoolError(
      "Android manifest uses mbt.runtime.MbtActivity, but android.jar was not found under ANDROID_HOME",
    )
  }
  let host_dir = join_path(stage_root, "host-classes")
  let classes_dir = join_path(stage_root, "java-classes")
  @CoreFfi.fs_remove_all(stage_root) catch {
    _ => ()
  }
  @CoreFfi.fs_mkdir_all(join_path(host_dir, "stubs")) catch {
    err => raise XtoolError("mkdir android host-classes: \{err}")
  }
  @CoreFfi.fs_mkdir_all(classes_dir) catch {
    err => raise XtoolError("mkdir android java-classes: \{err}")
  }
  let stub_paths : Array[String] = []
  let stubs_dir = join_path(jni_dir, "generated/stubs")
  if (@CoreFfi.fs_is_dir(stubs_dir) catch { _ => false }) {
    let items = @CoreFfi.fs_list_dir(stubs_dir) catch { _ => [] }
    items.sort()
    for item in items {
      if item.has_suffix(".stub") &&
        !item.has_prefix("Androidx") &&
        !item.has_prefix("ComGoogle") {
        stub_paths.push(join_path(stubs_dir, item))
      }
    }
  }
  let moon_bin = resolve_exe_in_path("moon").unwrap_or("moon")
  let jni_env : Map[String, String] = {
    "JNI_HOST_DIR": host_dir,
    "JNI_LIB_NAME": lib_slug,
    "JNI_STUB_LOAD_LIB": "0",
    "JNI_STUBS": stub_paths.join(" "),
  }
  let jni_build_dir = join_path(stage_root, "jnihostgen-build")
  let (gen_rc, gen_err) = if @async.platform is Windows {
    run_tool_quiet(
      moon_bin,
      ["run", "--target", "native", "--target-dir", jni_build_dir, "JniHostGen"],
      cwd=jni_dir,
      extra_env=jni_env,
    )
  } else {
    run_tool_quiet(
      "env",
      [
        "-u", "MOON_CC", "-u", "MOON_AR", "-u", "JNI_TARGET", moon_bin, "run", "--target",
        "native", "--target-dir", jni_build_dir, "JniHostGen",
      ],
      cwd=jni_dir,
      extra_env=jni_env,
    )
  }
  if gen_rc != 0 {
    raise XtoolError("JniHostGen failed (exit \{gen_rc}): \{gen_err.trim()}")
  }
  let java_dir = join_path(jni_dir, "JniRuntime/java/mbt/runtime")
  let java_sources : Array[String] = []
  if (@CoreFfi.fs_is_dir(java_dir) catch { _ => false }) {
    collect_files_with_ext(java_dir, ".java", java_sources)
  }
  if !java_sources.is_empty() {
    let javac_bin = resolve_exe_in_path("javac").unwrap_or("javac")
    let javac_args : Array[String] = [
      "--release", "17", "-classpath", android_jar, "-nowarn", "-d", classes_dir,
    ]
    for src in java_sources {
      javac_args.push(src)
    }
    let (jc_rc, jc_err) = run_tool_quiet(javac_bin, javac_args)
    if jc_rc != 0 {
      raise XtoolError(
        "javac failed for MbtActivity helpers (exit \{jc_rc}): \{jc_err.trim()}",
      )
    }
  }
  let class_files : Array[String] = []
  collect_files_with_ext(classes_dir, ".class", class_files)
  collect_files_with_ext(host_dir, ".class", class_files)
  class_files.sort()
  ("mbt.runtime.MbtActivity", class_files)
}

///|
/// Builds and packages the application for `target`, returning a `PackSummary`.
pub async fn XtoolContext::pack(
  self : XtoolContext,
  target : @Shim.TargetTriple,
  format~ : String = "",
  release~ : Bool = false,
  opt_size~ : Bool = false,
  strip_symbols~ : Bool? = None,
  skip_codesign~ : Bool = false,
  stub_libs~ : Array[String] = [],
  quiet~ : Bool = false,
  on_phase~ : ((String) -> Unit)? = None,
  on_stage_done~ : ((String, Int64) -> Unit)? = None,
) -> PackSummary raise XtoolError {
  let stage_timings : Array[(String, Int64)] = []
  let emit_phase = fn(phase : String) { if on_phase is Some(cb) { cb(phase) } }
  let record_stage = fn(name : String, ms : Int64) {
    stage_timings.push((name, ms))
    if on_stage_done is Some(cb) {
      cb(name, ms)
    }
  }
  let effective_release = release || opt_size
  let should_strip = strip_symbols.unwrap_or(effective_release) &&
    !@Shim.is_js_target(target) &&
    !(target is (WindowsX86_64 | WindowsArm64))
  let caps = @Manifest.map_capabilities(
    self.manifest.capabilities.allow,
    self.manifest.capabilities.reasons,
  ) catch {
    err => raise XtoolError("Capability mapping error: \{err}")
  }
  let icon_png : String? = if self.manifest.app.icon.is_empty() {
    None
  } else {
    let abs_icon = join_path(self.project_dir, self.manifest.app.icon)
    if (@fs.exists(abs_icon) catch { _ => false }) {
      Some(abs_icon)
    } else {
      None
    }
  }
  let manifest_assets = resolve_manifest_assets(
    self.project_dir,
    self.manifest.app.assets,
  )
  let tid = @Shim.target_id(target)
  let fmt_override = format.trim().to_owned().to_lower()

  // Route `entry.model == "holt-guest"` to @Holt.inject_shell
  if self.manifest.entry.model == "holt-guest" {
    let family = @Shim.target_family(target)
    let win_arch = if target == WindowsArm64 { "arm64" } else { "x64" }
    let winappsdk_ver = if self.manifest.windows.winappsdk.trim().is_empty() {
      "1.8"
    } else {
      self.manifest.windows.winappsdk.trim().to_owned()
    }
    let winappsdk_mode = if self.manifest.windows.winappsdk_mode
      .trim()
      .is_empty() {
      "self-contained"
    } else {
      self.manifest.windows.winappsdk_mode.trim().to_owned()
    }
    let winappsdk_profile = if self.manifest.windows.winappsdk_profile
      .trim()
      .is_empty() {
      "ui"
    } else {
      self.manifest.windows.winappsdk_profile.trim().to_owned()
    }
    let winappsdk_root : String? = if family == "windows" &&
      self.manifest.windows.ui_backend.trim().to_lower() == "winui3" &&
      winappsdk_mode != "framework-unpackaged" {
      @Sdk.discover_winappsdk_dir(version=winappsdk_ver, arch=win_arch)
    } else {
      None
    }
    let mut built_target_dir = ""
    let shell_binary = match self.manifest.entry.shell_prebuilt {
      Some(pre) if !pre.trim().is_empty() => {
        let p = if is_abs_path(pre) {
          pre
        } else {
          join_path(self.project_dir, pre)
        }
        resolve_holt_prebuilt_binary(p, self.manifest.app.slug)
      }
      _ =>
        match self.manifest.entry.shell_package {
          Some(spkg) if !spkg.trim().is_empty() => {
            let plan = @Build.BuildPlan::new(
              project_dir=self.project_dir,
              entry_pkg=spkg,
              target~,
              release~,
              stub_libs~,
              use_ccache=self.use_ccache,
            )
            let bres = @Build.execute_build(plan, self.xtool_exe, quiet~) catch {
              err => raise XtoolError("Holt shell build failed: \{err}")
            }
            if !bres.ok {
              raise XtoolError("Holt shell build failed: \{bres.error_msg}")
            }
            built_target_dir = bres.target_dir
            bres.artifact_path
          }
          _ =>
            raise XtoolError(
              "holt-guest model requires [entry].shell_prebuilt or [entry].shell_package",
            )
        }
    }
    let guest_path : String? = match self.manifest.entry.guest {
      Some(g) if !g.trim().is_empty() => {
        let gp = if is_abs_path(g) { g } else { join_path(self.project_dir, g) }
        if (@CoreFfi.fs_is_file(gp) catch { _ => false }) {
          Some(gp)
        } else {
          None
        }
      }
      _ => None
    }
    let boot_cand = join_path(self.project_dir, "boot.json")
    let boot_json = if (@CoreFfi.fs_is_file(boot_cand) catch { _ => false }) {
      @CoreFfi.fs_read_text(boot_cand) catch {
        _ => "{}"
      }
    } else {
      "{}"
    }
    let target_out = join_path(self.out_dir, tid)
    let holt_bundle_id = match target {
      AndroidArm64 | AndroidX86_64 =>
        if !self.manifest.android.application_id.trim().is_empty() {
          self.manifest.android.application_id.trim().to_owned()
        } else {
          sanitize_android_id(self.manifest.app.id)
        }
      _ => self.manifest.app.id
    }
    let inject_spec = @Holt.ShellInjectSpec::new(
      shell_binary~,
      target=tid,
      app_name=self.manifest.app.name,
      slug=self.manifest.app.slug,
      bundle_id=holt_bundle_id,
      version=self.manifest.app.version,
      boot_json~,
      jsbundle_path=guest_path,
      out_dir=target_out,
      icon_png~,
      format~,
      skip_codesign~,
      winappsdk_root~,
      winappsdk_mode~,
      winappsdk_profile~,
      windows_min_os=self.manifest.windows.min_os,
    )
    let h_t0 = @CoreFfi.monotonic_ms()
    emit_phase("inject")
    let hres = @Holt.inject_shell(inject_spec) catch {
      err => raise XtoolError("Pack holt-guest failed: \{err}")
    }
    let h_ms = @CoreFfi.monotonic_ms() - h_t0
    record_stage("inject", h_ms)
    return {
      target: tid,
      format: hres.format,
      artifact_path: hres.artifact_path,
      target_dir: built_target_dir,
      sha256: hres.sha256,
      slug: self.manifest.app.slug,
      bundle_id: holt_bundle_id,
      build_stdout: "",
      build_stderr: "",
      build_ms: 0L,
      pack_ms: h_ms,
      stage_timings,
      build_log_path: "",
    }
  }

  // Compile Windows .res (icon + VS_VERSION_INFO) when llvm-rc & icon_png are available
  let win_backend = self.manifest.windows.ui_backend.trim().to_lower()
  let winappsdk_mode = if self.manifest.windows.winappsdk_mode.trim().is_empty() {
    "self-contained"
  } else {
    self.manifest.windows.winappsdk_mode.trim().to_owned()
  }
  let win_res_stage = join_path(self.out_dir, ".win_res_stage_\{tid}")
  let mut effective_stub_libs = stub_libs
  let llvm_rc_path : String? = if target is WindowsX86_64 ||
    target is WindowsArm64 {
    @Build.discover_llvm_bin("llvm-rc") catch {
      _ => None
    }
  } else {
    None
  }
  if (target is WindowsX86_64 || target is WindowsArm64) &&
    icon_png is Some(ipng) &&
    !ipng.is_empty() &&
    llvm_rc_path is Some(_) {
    let rc_win_arch = if target == WindowsArm64 { "arm64" } else { "x64" }
    let rc_spec = @Pack.WindowsPackSpec::new(
      app_name=self.manifest.app.name,
      slug=self.manifest.app.slug,
      identity_name=self.manifest.app.id,
      publisher=self.manifest.app.publisher,
      publisher_display_name=self.manifest.app.publisher,
      version=self.manifest.app.version,
      arch=rc_win_arch,
      binary_path="",
      out_dir=self.out_dir,
      dpi_awareness=self.manifest.windows.dpi_awareness,
      utf8_codepage=self.manifest.windows.utf8_codepage,
      icon_png=Some(ipng),
      llvm_rc_path~,
      min_os=self.manifest.windows.min_os,
    )
    let include_manifest = !(win_backend == "winui3" &&
      winappsdk_mode == "self-contained")
    let compiled_res = @Pack.compile_windows_res(
      rc_spec,
      win_res_stage,
      include_manifest~,
    ) catch {
      _ => None
    }
    if compiled_res is Some(rp) && !rp.is_empty() {
      let combined : Array[String] = []
      for s in stub_libs {
        combined.push(s)
      }
      combined.push(rp)
      effective_stub_libs = combined
    }
  }
  emit_phase("build")
  let bres = self.build(
    target,
    release=effective_release,
    opt_size~,
    stub_libs=effective_stub_libs,
    quiet~,
  )
  record_stage("build", bres.elapsed_ms)
  @CoreFfi.fs_remove_all(win_res_stage) catch {
    _ => ()
  }
  let pack_t0 = @CoreFfi.monotonic_ms()
  let strip_t0 = @CoreFfi.monotonic_ms()
  if should_strip {
    emit_phase("strip")
  }
  let (pack_bin_path, staged_bin_cleanup, strip_cached) = prepare_pack_binary(
    bres.artifact_path,
    target,
    self.manifest.app.slug,
    self.out_dir,
    should_strip,
  )
  if should_strip {
    let strip_label = if strip_cached { "strip (cached)" } else { "strip" }
    record_stage(strip_label, @CoreFfi.monotonic_ms() - strip_t0)
  }
  let bundle_t0 = @CoreFfi.monotonic_ms()
  emit_phase("bundle")

  let pout : @Pack.PackOutput = match target {
    MacosArm64 | MacosX86_64 => {
      let mac_fmt = if !fmt_override.is_empty() {
        fmt_override
      } else if !self.manifest.apple.macos.formats.is_empty() {
        self.manifest.apple.macos.formats[0].trim().to_owned().to_lower()
      } else {
        "app"
      }
      if mac_fmt != "app" &&
        mac_fmt != "macos-app" &&
        mac_fmt != "dmg" &&
        mac_fmt != "macos-dmg" &&
        mac_fmt != "pkg" &&
        mac_fmt != "macos-pkg" {
        raise XtoolError(
          "Unsupported macOS pack format '\{mac_fmt}' (expected 'app', 'dmg', or 'pkg')",
        )
      }
      let extra_plist_keys : Map[String, String] = Map([])
      for k, v in caps.apple_plist_keys {
        extra_plist_keys[k] = v
      }
      if !self.manifest.apple.macos.category.trim().is_empty() {
        extra_plist_keys["LSApplicationCategoryType"] = self.manifest.apple.macos.category
          .trim()
          .to_owned()
      }
      let plist_overrides = load_plist_overrides(
        self.project_dir,
        self.manifest.apple.macos.info_plist_merge,
        self.manifest.apple.macos.info_plist,
      )
      let ent_stage = join_path(self.out_dir, ".entitlements_\{tid}.plist")
      let ent_path : String? = match
        render_entitlements_plist(
          caps.apple_entitlements,
          self.manifest.apple.macos.entitlements,
        ) {
        Some(plist_xml) => {
          @CoreFfi.fs_mkdir_all(self.out_dir) catch {
            _ => ()
          }
          @CoreFfi.fs_write_text(ent_stage, plist_xml, mode=420) catch {
            err => raise XtoolError("write macOS entitlements: \{err}")
          }
          Some(ent_stage)
        }
        None => None
      }
      let signing_id = resolve_apple_signing_identity(
        self.manifest.apple.signing,
      )
      let installer_id = non_empty_env_str("MX_APPLE_INSTALLER_SIGN_IDENTITY")
      let spec = @Pack.MacosPackSpec::new(
        app_name=self.manifest.app.name,
        exec_name=self.manifest.app.slug,
        bundle_id=self.manifest.app.id,
        version=self.manifest.app.version,
        build_number="\{self.manifest.app.build_number}",
        min_macos_version=self.manifest.apple.macos.min_os,
        copyright=self.manifest.app.copyright,
        binary_path=pack_bin_path,
        out_dir=join_path(self.out_dir, tid),
        assets=manifest_assets,
        extra_plist_keys~,
        plist_overrides~,
        icon_png~,
        codesign_identity=signing_id,
        entitlements_plist=ent_path,
        hardened_runtime=self.manifest.apple.macos.hardened_runtime,
        skip_codesign~,
      )
      let res = @Pack.pack_macos_app(spec) catch {
        err => raise XtoolError("Pack macos failed: \{err}")
      }
      if ent_path is Some(ep) {
        @CoreFfi.fs_remove_all(ep) catch {
          _ => ()
        }
      }
      if mac_fmt == "dmg" || mac_fmt == "macos-dmg" {
        record_stage("bundle", @CoreFfi.monotonic_ms() - bundle_t0)
        let dmg_t0 = @CoreFfi.monotonic_ms()
        emit_phase("dmg")
        let d_out = @Pack.pack_macos_dmg(
          res.artifact_path,
          join_path(self.out_dir, tid),
          dmg_name="\{self.manifest.app.slug}-\{self.manifest.app.version}-\{tid}.dmg",
          volume_name=self.manifest.app.name,
          codesign_identity=if skip_codesign { None } else { signing_id },
          fast_compression=!effective_release,
        ) catch {
          err => raise XtoolError("Pack macos dmg failed: \{err}")
        }
        record_stage("dmg", @CoreFfi.monotonic_ms() - dmg_t0)
        d_out
      } else if mac_fmt == "pkg" || mac_fmt == "macos-pkg" {
        record_stage("bundle", @CoreFfi.monotonic_ms() - bundle_t0)
        let pkg_t0 = @CoreFfi.monotonic_ms()
        emit_phase("pkg")
        let p_out = @Pack.pack_macos_pkg(
          res.artifact_path,
          join_path(self.out_dir, tid),
          pkg_name="\{self.manifest.app.slug}-\{self.manifest.app.version}-\{tid}.pkg",
          installer_identity=if skip_codesign { None } else { installer_id },
        ) catch {
          err => raise XtoolError("Pack macos pkg failed: \{err}")
        }
        record_stage("pkg", @CoreFfi.monotonic_ms() - pkg_t0)
        p_out
      } else {
        record_stage("bundle", @CoreFfi.monotonic_ms() - bundle_t0)
        res
      }
    }
    IosArm64 | IosSimArm64 => {
      let assets_car : String? = if self.manifest.apple.prebuilt_assets_car.is_empty() {
        None
      } else {
        let p = join_path(
          self.project_dir,
          self.manifest.apple.prebuilt_assets_car,
        )
        if (@fs.exists(p) catch { _ => false }) {
          Some(p)
        } else {
          None
        }
      }
      let mobileprovision_path : String? = if target == IosArm64 {
        let mp_raw = match non_empty_env_str("MX_APPLE_MOBILEPROVISION") {
          Some(v) => v
          None => self.manifest.apple.ios.mobileprovision.trim().to_owned()
        }
        if !mp_raw.is_empty() {
          let abs = if is_abs_path(mp_raw) {
            mp_raw
          } else {
            join_path(self.project_dir, mp_raw)
          }
          Some(abs)
        } else {
          None
        }
      } else {
        None
      }
      let ios_ent_overrides : Map[String, @Manifest.TomlValue] = Map([])
      for k, v in self.manifest.apple.ios.entitlements {
        ios_ent_overrides[k] = v
      }
      if mobileprovision_path is Some(mp_path) &&
        (@CoreFfi.fs_is_file(mp_path) catch { _ => false }) {
        let mp_bytes = @CoreFfi.fs_read_bytes(mp_path) catch { _ => b"" }
        if !mp_bytes.is_empty() {
          if (Ok(@Plist.parse_mobileprovision(mp_bytes)) catch { e => Err(e) })
            is Ok(prof) {
            if ios_ent_overrides.get("application-identifier") is None {
              let resolved_id = prof.resolved_app_id(self.manifest.app.id)
              if !resolved_id.is_empty() {
                ios_ent_overrides["application-identifier"] = @Manifest.TStr(
                  resolved_id,
                )
              }
            }
            if ios_ent_overrides.get("com.apple.developer.team-identifier")
              is None &&
              !prof.team_ids.is_empty() {
              ios_ent_overrides["com.apple.developer.team-identifier"] = @Manifest.TStr(
                prof.team_ids[0],
              )
            }
          }
        }
      }
      let ent_stage = join_path(self.out_dir, ".entitlements_\{tid}.plist")
      let ent_path : String? = match
        render_entitlements_plist(caps.apple_entitlements, ios_ent_overrides) {
        Some(plist_xml) => {
          @CoreFfi.fs_mkdir_all(self.out_dir) catch {
            _ => ()
          }
          @CoreFfi.fs_write_text(ent_stage, plist_xml, mode=420) catch {
            err => raise XtoolError("write iOS entitlements: \{err}")
          }
          Some(ent_stage)
        }
        None => None
      }
      let plist_overrides = load_plist_overrides(
        self.project_dir,
        self.manifest.apple.ios.info_plist_merge,
        self.manifest.apple.ios.info_plist,
      )
      let ios_signing_id : String? = if target == IosArm64 {
        resolve_apple_signing_identity(self.manifest.apple.signing)
      } else {
        None
      }
      let spec = @Pack.IosPackSpec::new(
        app_name=self.manifest.app.name,
        exec_name=self.manifest.app.slug,
        bundle_id=self.manifest.app.id,
        version=self.manifest.app.version,
        build_number="\{self.manifest.app.build_number}",
        min_ios_version=self.manifest.apple.ios.min_os,
        binary_path=pack_bin_path,
        out_dir=join_path(self.out_dir, tid),
        devices=self.manifest.apple.ios.devices,
        orientations=self.manifest.apple.ios.orientations,
        scene_delegate=self.manifest.apple.ios.scene_delegate,
        multiple_scenes=self.manifest.apple.ios.multiple_scenes,
        is_simulator=target == IosSimArm64,
        extra_plist_keys=caps.apple_plist_keys,
        plist_overrides~,
        icon_png~,
        prebuilt_assets_car=assets_car,
        mobileprovision_path~,
        codesign_identity=ios_signing_id,
        entitlements_plist=ent_path,
        skip_codesign~,
        assets=manifest_assets,
      )
      let res = match fmt_override {
        "ipa" | "ios-ipa" =>
          @Pack.pack_ios_ipa(spec) catch {
            err => raise XtoolError("Pack ios ipa failed: \{err}")
          }
        "" | "app" | "ios-app" =>
          @Pack.pack_ios_app(spec) catch {
            err => raise XtoolError("Pack ios app failed: \{err}")
          }
        _ =>
          raise XtoolError(
            "Unsupported iOS pack format '\{format}' (expected 'app' or 'ipa')",
          )
      }
      if ent_path is Some(ep) {
        @CoreFfi.fs_remove_all(ep) catch {
          _ => ()
        }
      }
      res
    }
    AndroidArm64 | AndroidX86_64 => {
      if !fmt_override.is_empty() &&
        fmt_override != "apk" &&
        fmt_override != "android-apk" &&
        fmt_override != "aab" &&
        fmt_override != "android-aab" {
        raise XtoolError(
          "Unsupported Android pack format '\{format}' (expected 'apk' or 'aab')",
        )
      }
      let abi = if target == AndroidArm64 { "arm64-v8a" } else { "x86_64" }
      let pkg_id = if self.manifest.android.application_id.is_empty() {
        sanitize_android_id(self.manifest.app.id)
      } else {
        sanitize_android_id(self.manifest.android.application_id)
      }
      let android_assets_stage = join_path(
        self.out_dir,
        ".android_assets_\{tid}",
      )
      let assets_dir : String? = if manifest_assets.is_empty() {
        None
      } else {
        @CoreFfi.fs_remove_all(android_assets_stage) catch {
          _ => ()
        }
        @CoreFfi.fs_mkdir_all(android_assets_stage) catch {
          err => raise XtoolError("mkdir android assets stage: \{err}")
        }
        for pair in manifest_assets {
          let (src, rel) = pair
          copy_tree_for_stage(src, join_path(android_assets_stage, rel))
        }
        Some(android_assets_stage)
      }
      let lib_slug = self.manifest.app.slug.replace_all(old="-", new="_")
      let entry_pkg = @Manifest.resolve_entry_pkg(self.manifest, "android").unwrap_or(
        ".",
      )
      let android_host_stage = join_path(self.out_dir, ".android_host_\{tid}")
      let (activity_name, java_inputs) = prepare_android_mbt_activity(
        self.project_dir,
        entry_pkg,
        lib_slug,
        self.manifest.android.target_sdk,
        android_host_stage,
      )
      let (keystore_path, keystore_pass, key_alias, key_pass) = resolve_android_keystore_from_env()
      let spec = @Pack.AndroidPackSpec::new(
        app_name=self.manifest.app.name,
        package_id=pkg_id,
        lib_slug~,
        native_lib_path=pack_bin_path,
        out_dir=join_path(self.out_dir, tid),
        version_code=self.manifest.app.build_number,
        version_name=self.manifest.app.version,
        min_sdk=self.manifest.android.min_sdk,
        target_sdk=self.manifest.android.target_sdk,
        abi~,
        permissions=caps.android_permissions,
        optional_features=caps.android_optional_features,
        activity_name~,
        java_inputs~,
        icon_png~,
        assets_dir~,
        keystore_path~,
        keystore_pass~,
        key_alias~,
        key_pass~,
      )
      let custom_manifest_xml = read_custom_android_manifest(
        self.project_dir,
        entry_pkg,
      )
      let is_aab = fmt_override == "aab" || fmt_override == "android-aab"
      let res = if is_aab {
        @Pack.pack_android_aab_with_options(spec, custom_manifest_xml~) catch {
          err => {
            @CoreFfi.fs_remove_all(android_host_stage) catch {
              _ => ()
            }
            raise XtoolError("Pack android AAB failed: \{err}")
          }
        }
      } else {
        @Pack.pack_android_apk_with_options(spec, custom_manifest_xml~) catch {
          err => {
            @CoreFfi.fs_remove_all(android_host_stage) catch {
              _ => ()
            }
            raise XtoolError("Pack android failed: \{err}")
          }
        }
      }
      @CoreFfi.fs_remove_all(android_host_stage) catch {
        _ => ()
      }
      if assets_dir is Some(ad) {
        @CoreFfi.fs_remove_all(ad) catch {
          _ => ()
        }
      }
      res
    }
    LinuxX86_64 | LinuxArm64 => {
      let arch = if target == LinuxArm64 { "arm64" } else { "amd64" }
      let cats = self.manifest.linux.categories.join(";") + ";"
      let fmt = if fmt_override.is_empty() {
        if self.manifest.linux.formats.length() > 0 {
          self.manifest.linux.formats[0].to_lower()
        } else {
          "deb"
        }
      } else {
        fmt_override
      }
      let depends = if fmt == "rpm" || fmt == "linux-rpm" {
        @Pack.infer_rpm_requires_from_elf(
          pack_bin_path,
          self.manifest.linux.depends,
        )
      } else {
        @Pack.infer_deb_depends_from_elf(
          pack_bin_path,
          self.manifest.linux.depends,
        )
      }
      let appimage_runtime_path = @Sdk.discover_appimage_runtime(
        arch=if target == LinuxArm64 { "aarch64" } else { "x86_64" },
      )
      let spec = @Pack.LinuxPackSpec::new(
        package_name=self.manifest.app.slug,
        app_name=self.manifest.app.name,
        exec_name=self.manifest.app.slug,
        binary_path=pack_bin_path,
        out_dir=join_path(self.out_dir, tid),
        version=self.manifest.app.version,
        arch~,
        depends~,
        desktop_id=self.manifest.app.id,
        categories=cats,
        startup_wm_class=self.manifest.linux.startup_wm_class,
        icon_png~,
        assets=manifest_assets,
        appimage_runtime_path~,
      )
      match fmt {
        "deb" | "linux-deb" =>
          @Pack.pack_linux_deb(spec) catch {
            err => raise XtoolError("Pack linux deb failed: \{err}")
          }
        "targz" | "tar.gz" | "linux-targz" =>
          @Pack.pack_linux_targz(spec) catch {
            err => raise XtoolError("Pack linux targz failed: \{err}")
          }
        "rpm" | "linux-rpm" =>
          @Pack.pack_linux_rpm(spec) catch {
            err => raise XtoolError("Pack linux rpm failed: \{err}")
          }
        "appimage" | "linux-appimage" =>
          @Pack.pack_linux_appimage(spec) catch {
            err => raise XtoolError("Pack linux appimage failed: \{err}")
          }
        _ =>
          raise XtoolError(
            "Unsupported Linux pack format '\{fmt}' (expected 'deb', 'tar.gz', 'rpm', or 'appimage')",
          )
      }
    }
    WindowsX86_64 | WindowsArm64 => {
      let win_arch = if target == WindowsArm64 { "arm64" } else { "x64" }
      let pub_name = if self.manifest.app.publisher.is_empty() {
        "CN=Opraying Labs"
      } else if self.manifest.app.publisher.contains("=") {
        self.manifest.app.publisher
      } else {
        "CN=\{self.manifest.app.publisher}"
      }
      let winappsdk_profile = if self.manifest.windows.winappsdk_profile
        .trim()
        .is_empty() {
        "ui"
      } else {
        self.manifest.windows.winappsdk_profile.trim().to_owned()
      }
      let winappsdk_ver = if self.manifest.windows.winappsdk.trim().is_empty() {
        "1.8"
      } else {
        self.manifest.windows.winappsdk.trim().to_owned()
      }
      let winappsdk_root : String? = if win_backend == "winui3" &&
        winappsdk_mode != "framework-unpackaged" {
        match
          @Sdk.discover_winappsdk_dir(version=winappsdk_ver, arch=win_arch) {
          Some(dir) => Some(dir)
          None =>
            raise XtoolError(
              "Windows App SDK \{winappsdk_ver} (\{win_arch}) runtime not found for ui_backend='winui3' (mode='\{winappsdk_mode}'). Install it via `mx sdk install winappsdk --version \{winappsdk_ver} --arch \{win_arch} --accept-ms-license` or set WINAPPSDK_DIR.",
            )
        }
      } else {
        None
      }
      let spec = @Pack.WindowsPackSpec::new(
        app_name=self.manifest.app.name,
        slug=self.manifest.app.slug,
        identity_name=self.manifest.app.id,
        publisher=pub_name,
        publisher_display_name=self.manifest.app.publisher,
        version=self.manifest.app.version,
        arch=win_arch,
        binary_path=bres.artifact_path,
        out_dir=join_path(self.out_dir, tid),
        capabilities=caps.windows_capabilities,
        dpi_awareness=self.manifest.windows.dpi_awareness,
        utf8_codepage=self.manifest.windows.utf8_codepage,
        icon_png~,
        assets=manifest_assets,
        llvm_rc_path~,
        min_os=self.manifest.windows.min_os,
        winappsdk_root~,
        winappsdk_mode~,
        winappsdk_profile~,
      )
      let fmt = if fmt_override.is_empty() {
        if win_backend == "winui3" && winappsdk_mode == "framework" {
          "msix"
        } else if self.manifest.windows.formats.length() > 0 &&
          self.manifest.windows.formats[0].to_lower() == "msix" {
          "msix"
        } else {
          "zip"
        }
      } else {
        fmt_override
      }
      if fmt != "msix" &&
        fmt != "windows-msix" &&
        fmt != "zip" &&
        fmt != "windows-zip" &&
        fmt != "exe" {
        raise XtoolError(
          "Unsupported Windows pack format '\{fmt}' (expected 'zip' or 'msix')",
        )
      }
      let has_win_sign = !skip_codesign &&
        (
          non_empty_env_str("MX_WINDOWS_CERT_PATH") is Some(_) ||
          non_empty_env_str("MX_WINDOWS_PFX") is Some(_) ||
          non_empty_env_str("MX_WINDOWS_SIGN_COMMAND") is Some(_) ||
          non_empty_env_str("MX_WINDOWS_CERT_SHA1") is Some(_)
        )
      let mut effective_spec = spec
      let mut win_sign_stage : String? = None
      if has_win_sign {
        let sign_stage_dir = join_path(
          self.out_dir,
          ".win_sign_stage_\{tid}_\{@CoreFfi.unique_token()}",
        )
        @CoreFfi.fs_remove_all(sign_stage_dir) catch {
          _ => ()
        }
        @CoreFfi.fs_mkdir_all(sign_stage_dir) catch {
          err => raise XtoolError("mkdir windows sign stage: \{err}")
        }
        win_sign_stage = Some(sign_stage_dir)
        let staged_exe = join_path(
          sign_stage_dir,
          "\{self.manifest.app.slug}.exe",
        )
        let external_manifest_mode = winappsdk_mode == "framework-bootstrap" ||
          (
            (fmt == "msix" || fmt == "windows-msix") &&
            winappsdk_mode == "framework"
          )
        if external_manifest_mode {
          @CoreFfi.fs_copy_file(bres.artifact_path, staged_exe, mode=493) catch {
            err => {
              let _ = @CoreFfi.fs_remove_all(sign_stage_dir) catch { _ => () }
              raise XtoolError("stage windows exe for signing: \{err}")
            }
          }
        } else {
          @Pack.prepare_windows_manifest_exe(
            spec,
            bres.artifact_path,
            staged_exe,
            sign_stage_dir,
          ) catch {
            err => {
              let _ = @CoreFfi.fs_remove_all(sign_stage_dir) catch { _ => () }
              raise XtoolError("prepare windows exe for signing: \{err}")
            }
          }
        }
        let _ = @Sign.sign_windows(@Sign.WindowsSignSpec::new(staged_exe)) catch {
          err => {
            let _ = @CoreFfi.fs_remove_all(sign_stage_dir) catch { _ => () }
            raise XtoolError("sign windows exe failed: \{err}")
          }
        }
        effective_spec = @Pack.WindowsPackSpec::new(
          app_name=spec.app_name,
          slug=spec.slug,
          identity_name=spec.identity_name,
          publisher=spec.publisher,
          publisher_display_name=spec.publisher_display_name,
          version=spec.version,
          arch=spec.arch,
          binary_path=staged_exe,
          out_dir=spec.out_dir,
          capabilities=spec.capabilities,
          dpi_awareness=spec.dpi_awareness,
          utf8_codepage=spec.utf8_codepage,
          icon_png=spec.icon_png,
          assets=spec.assets,
          llvm_rc_path=spec.llvm_rc_path,
          min_os=spec.min_os,
          winappsdk_root=spec.winappsdk_root,
          winappsdk_mode=spec.winappsdk_mode,
          winappsdk_profile=spec.winappsdk_profile,
          skip_manifest_embed=!external_manifest_mode,
        )
      }
      let win_out = match fmt {
        "msix" | "windows-msix" =>
          @Pack.pack_windows_msix(effective_spec) catch {
            err => {
              if win_sign_stage is Some(sd) {
                let _ = @CoreFfi.fs_remove_all(sd) catch { _ => () }
              }
              raise XtoolError("Pack windows msix failed: \{err}")
            }
          }
        _ =>
          @Pack.pack_windows_zip(effective_spec) catch {
            err => {
              if win_sign_stage is Some(sd) {
                let _ = @CoreFfi.fs_remove_all(sd) catch { _ => () }
              }
              raise XtoolError("Pack windows zip failed: \{err}")
            }
          }
      }
      if win_sign_stage is Some(sd) {
        let _ = @CoreFfi.fs_remove_all(sd) catch { _ => () }
      }
      win_out
    }
    Web => {
      let fmt = if !fmt_override.is_empty() {
        fmt_override
      } else if !self.manifest.web.formats.is_empty() {
        self.manifest.web.formats[0].trim().to_owned().to_lower()
      } else {
        "dir"
      }
      if fmt != "web" && fmt != "dir" && fmt != "zip" {
        raise XtoolError(
          "Unsupported Web pack format '\{fmt}' (expected 'dir', 'web', or 'zip')",
        )
      }
      let js_opts = @Pack.JsBuildOptions::new(
        bundler=self.manifest.js.bundler,
        optimize=self.manifest.js.optimize,
        release=effective_release,
        minify=self.manifest.js.minify,
        sourcemap=self.manifest.js.sourcemap,
        blit_checked=self.manifest.js.blit_checked,
        bigint_const_hoist=self.manifest.js.bigint_const_hoist,
        mangle_internal_props=self.manifest.js.mangle_internal_props,
        format=self.manifest.js.format,
        external=self.manifest.js.external,
        aliases=self.manifest.js.aliases,
        defines=self.manifest.js.defines,
        jsx=self.manifest.js.jsx,
        jsx_module=self.manifest.js.jsx_module,
        jsx_generate=self.manifest.js.jsx_generate,
        node_builtins_external=self.manifest.js.node_builtins_external,
        ext_syntax=self.manifest.js.ext_syntax,
        assets=self.manifest.js.assets,
        asset_density=self.manifest.js.asset_density,
      )
      let html_template : String? = if !self.manifest.web.html.trim().is_empty() {
        let p = self.manifest.web.html.trim().to_owned()
        let abs = if is_abs_path(p) {
          p
        } else {
          join_path(self.project_dir, p)
        }
        Some(abs)
      } else {
        match @Manifest.resolve_entry_pkg(self.manifest, "web") {
          Some(entry_dir) => {
            let cand = join_path(
              join_path(self.project_dir, entry_dir),
              "index.html",
            )
            if (@CoreFfi.fs_is_file(cand) catch { _ => false }) {
              Some(cand)
            } else {
              None
            }
          }
          None => None
        }
      }
      let spec = @Pack.WebPackSpec::new(
        app_name=self.manifest.app.name,
        slug=self.manifest.app.slug,
        js_path=bres.artifact_path,
        project_dir=self.project_dir,
        out_dir=join_path(self.out_dir, "web"),
        title=self.manifest.app.name,
        icon_png~,
        assets=manifest_assets,
        html_template~,
        css_files=self.manifest.web.css,
        css_minify=self.manifest.web.css_minify,
        css_targets=self.manifest.web.css_targets,
        coop_coep=self.manifest.web.coop_coep,
        format=fmt,
        js_opts~,
      )
      @Pack.pack_web(spec) catch {
        err => raise XtoolError("Pack web failed: \{err}")
      }
    }
    Workerd | Node | Bun | Hermes | Tsn => {
      let js_opts = @Pack.JsBuildOptions::new(
        bundler=self.manifest.js.bundler,
        optimize=self.manifest.js.optimize,
        release=effective_release,
        minify=self.manifest.js.minify,
        sourcemap=self.manifest.js.sourcemap,
        blit_checked=self.manifest.js.blit_checked,
        bigint_const_hoist=self.manifest.js.bigint_const_hoist,
        mangle_internal_props=self.manifest.js.mangle_internal_props,
        format=self.manifest.js.format,
        external=self.manifest.js.external,
        aliases=self.manifest.js.aliases,
        defines=self.manifest.js.defines,
        jsx=self.manifest.js.jsx,
        jsx_module=self.manifest.js.jsx_module,
        jsx_generate=self.manifest.js.jsx_generate,
        node_builtins_external=self.manifest.js.node_builtins_external,
        ext_syntax=self.manifest.js.ext_syntax,
        assets=self.manifest.js.assets,
        asset_density=self.manifest.js.asset_density,
      )
      let entry_wrapper : String? = if target == Workerd {
        match @Manifest.resolve_entry_pkg(self.manifest, "workerd") {
          Some(entry_dir) => {
            let norm = entry_dir.replace_all(old="\\", new="/")
            let is_js_file = norm.has_suffix(".js") ||
              norm.has_suffix(".mjs") ||
              norm.has_suffix(".cjs") ||
              norm.has_suffix(".ts") ||
              norm.has_suffix(".tsx")
            let already_wrapper = norm == "entry.mjs" ||
              norm.has_suffix("/entry.mjs")
            if already_wrapper {
              None
            } else {
              let search_dir = if is_js_file {
                match norm.rev_find("/") {
                  Some(idx) => norm[:idx].to_owned()
                  None => "."
                }
              } else {
                norm
              }
              let cand = join_path(
                join_path(self.project_dir, search_dir),
                "entry.mjs",
              )
              if (@CoreFfi.fs_is_file(cand) catch { _ => false }) {
                Some(cand)
              } else {
                None
              }
            }
          }
          None => None
        }
      } else {
        None
      }
      let spec = @Pack.JsRuntimePackSpec::new(
        app_name=self.manifest.app.name,
        slug=self.manifest.app.slug,
        entry_path=bres.artifact_path,
        entry_wrapper~,
        project_dir=self.project_dir,
        out_dir=join_path(self.out_dir, tid),
        format=fmt_override,
        js_opts~,
        assets=manifest_assets,
        hermes_bytecode=self.manifest.js.hermes_bytecode,
        hermesc_bin=self.manifest.js.hermesc,
        bun_bytecode=self.manifest.js.bun_bytecode,
        bun_bin=self.manifest.js.bun_bin,
        workerd_compat_date=self.manifest.js.workerd_compat_date,
        workerd_nodejs_compat=self.manifest.js.workerd_nodejs_compat,
      )
      match target {
        Workerd =>
          @Pack.pack_workerd(spec) catch {
            err => raise XtoolError("Pack workerd failed: \{err}")
          }
        Node =>
          @Pack.pack_node(spec) catch {
            err => raise XtoolError("Pack node failed: \{err}")
          }
        Bun =>
          @Pack.pack_bun(spec) catch {
            err => raise XtoolError("Pack bun failed: \{err}")
          }
        Hermes =>
          @Pack.pack_hermes(spec) catch {
            err => raise XtoolError("Pack hermes failed: \{err}")
          }
        Tsn =>
          @Pack.pack_tsn(spec) catch {
            err => raise XtoolError("Pack tsn failed: \{err}")
          }
        _ => raise XtoolError("Unexpected JS target '\{tid}'")
      }
    }
  }
  let mut has_bundle_stage = false
  for st in stage_timings {
    if st.0 == "bundle" {
      has_bundle_stage = true
      break
    }
  }
  if !has_bundle_stage {
    record_stage("bundle", @CoreFfi.monotonic_ms() - bundle_t0)
  }
  if staged_bin_cleanup is Some(sb) {
    @CoreFfi.fs_remove_all(sb) catch {
      _ => ()
    }
  }
  let build_log_path = write_sidecar_build_log(
    join_path(self.out_dir, tid),
    bres.stdout,
    bres.stderr,
  )
  let effective_bundle_id = match target {
    AndroidArm64 | AndroidX86_64 =>
      if self.manifest.android.application_id.is_empty() {
        sanitize_android_id(self.manifest.app.id)
      } else {
        sanitize_android_id(self.manifest.android.application_id)
      }
    _ => self.manifest.app.id
  }
  {
    target: tid,
    format: pout.format,
    artifact_path: pout.artifact_path,
    target_dir: bres.target_dir,
    sha256: pout.sha256,
    slug: self.manifest.app.slug,
    bundle_id: effective_bundle_id,
    build_stdout: bres.stdout,
    build_stderr: bres.stderr,
    build_ms: bres.elapsed_ms,
    pack_ms: @CoreFfi.monotonic_ms() - pack_t0,
    stage_timings,
    build_log_path,
  }
}

///|
/// Generates MoonBit capability scope source code for `self.manifest`.
pub fn XtoolContext::generate_cap_scope(
  self : XtoolContext,
) -> String raise XtoolError {
  @Manifest.render_mbt_cap_scope(self.manifest) catch {
    err => raise XtoolError("cap-gen failed: \{err}")
  }
}

///|
/// Signs an Apple bundle or Mach-O binary ad-hoc and returns its verification report.
pub fn XtoolContext::sign_apple(
  path : String,
  identifier~ : String? = None,
  hardened_runtime~ : Bool = false,
) -> @Sign.AppleVerifyReport raise XtoolError {
  let spec = @Sign.AppleSignSpec::new(
    path,
    identity="adhoc",
    identifier~,
    hardened_runtime~,
  )
  let _ = @Sign.sign_apple(spec) catch {
    err => raise XtoolError("sign failed: \{err}")
  }
  @Sign.verify_apple(path) catch {
    err => raise XtoolError("verify failed: \{err}")
  }
}

///|
/// Runs host toolchain diagnostics, optionally filtered by target name.
pub async fn XtoolContext::doctor(
  target_filter~ : String? = None,
) -> @Doctor.DoctorReport {
  @Doctor.run_doctor(target_filter)
}

///|
fn merge_usbmuxd_devices(
  devs : Array[@Devices.DeviceInfo],
) -> Array[@Devices.DeviceInfo] {
  let raw = @CoreFfi.ios_devices() catch { _ => return devs }
  let parsed = @json.parse(raw) catch { _ => return devs }
  guard parsed is Object(root) else { return devs }
  guard root.get("devices") is Some(Array(items)) else { return devs }
  for item in items {
    guard item is Object(obj) else { continue }
    let udid = match obj.get("udid") {
      Some(String(s)) => s
      _ => ""
    }
    if udid.is_empty() {
      continue
    }
    let mut exists = false
    for d in devs {
      if d.id == udid {
        exists = true
        break
      }
    }
    if exists {
      continue
    }
    let conn = match obj.get("connection") {
      Some(String(s)) => s
      _ => "usb"
    }
    let name = match obj.get("name") {
      Some(String(s)) if !s.is_empty() => s
      _ => "iOS Device (\{conn})"
    }
    devs.push({
      id: udid,
      name,
      platform: "ios",
      kind: "device",
      state: "ready",
      arch: "arm64",
    })
  }
  devs
}

///|
/// Discovers connected physical devices, simulators, emulators, and local desktop/web targets.
pub async fn XtoolContext::devices() -> Array[@Devices.DeviceInfo] {
  merge_usbmuxd_devices(@Devices.list_devices())
}

///|
/// Probes cross-compilation SDKs, sysroots, and stubs installed on the host.
pub async fn XtoolContext::sdks() -> Array[@Sdk.SdkEntry] {
  @Sdk.list_sdks()
}

///|
/// Builds both `macos-arm64` and `macos-x86_64`, merges them into a Universal
/// `.app` bundle via `lipo -create`, re-signs, and optionally wraps as `.dmg`/`.pkg`.
pub async fn XtoolContext::pack_macos_universal(
  self : XtoolContext,
  format~ : String = "",
  release~ : Bool = true,
  opt_size~ : Bool = false,
  strip_symbols~ : Bool? = None,
  skip_codesign~ : Bool = false,
  quiet~ : Bool = false,
  on_phase~ : ((String) -> Unit)? = None,
  on_stage_done~ : ((String, Int64) -> Unit)? = None,
) -> PackSummary raise XtoolError {
  let fmt = if !format.trim().is_empty() {
    format.trim().to_owned().to_lower()
  } else if !self.manifest.apple.macos.formats.is_empty() {
    self.manifest.apple.macos.formats[0].trim().to_owned().to_lower()
  } else {
    "app"
  }
  if fmt != "app" &&
    fmt != "macos-app" &&
    fmt != "dmg" &&
    fmt != "macos-dmg" &&
    fmt != "pkg" &&
    fmt != "macos-pkg" {
    raise XtoolError(
      "Unsupported macOS universal pack format '\{fmt}' (expected 'app', 'dmg', or 'pkg')",
    )
  }
  let stage_timings : Array[(String, Int64)] = []
  let emit_phase = fn(phase : String) { if on_phase is Some(cb) { cb(phase) } }
  let record_stage = fn(name : String, ms : Int64) {
    stage_timings.push((name, ms))
    if on_stage_done is Some(cb) {
      cb(name, ms)
    }
  }
  let stage_dir = join_path(
    self.out_dir,
    ".universal-stage-\{@CoreFfi.unique_token()}",
  )
  @CoreFfi.fs_remove_all(stage_dir) catch {
    _ => ()
  }
  @CoreFfi.fs_mkdir_all(stage_dir) catch {
    err => raise XtoolError("mkdir '\{stage_dir}': \{err}")
  }
  let prev_uni_syms = join_path(
    join_path(self.out_dir, "macos-universal"),
    "symbols",
  )
  for arch_pair in [("macos-arm64", "arm64"), ("macos-x86_64", "x86_64")] {
    let (staged_tid, arch_sub) = arch_pair
    let prev_sym = join_path(prev_uni_syms, arch_sub)
    if (@CoreFfi.fs_is_dir(prev_sym) catch { _ => false }) {
      copy_tree_for_stage(
        prev_sym,
        join_path(join_path(stage_dir, staged_tid), "symbols"),
      ) catch {
        _ => ()
      }
    }
  }
  let stage_xt : XtoolContext = { ..self, out_dir: stage_dir, }
  let par_t0 = @CoreFfi.monotonic_ms()
  emit_phase("build-universal")
  let mut arm_res : Result[PackSummary, XtoolError]? = None
  let mut x64_res : Result[PackSummary, XtoolError]? = None
  @async.with_task_group(group => {
    group.spawn_bg(() => {
      arm_res = Some(
        Ok(
          stage_xt.pack(
            MacosArm64,
            format="app",
            release~,
            opt_size~,
            strip_symbols~,
            skip_codesign=true,
            quiet~,
          ),
        ) catch {
          err => Err(err)
        },
      )
    })
    group.spawn_bg(() => {
      x64_res = Some(
        Ok(
          stage_xt.pack(
            MacosX86_64,
            format="app",
            release~,
            opt_size~,
            strip_symbols~,
            skip_codesign=true,
            quiet~,
          ),
        ) catch {
          err => Err(err)
        },
      )
    })
  }) catch {
    err => {
      @CoreFfi.fs_remove_all(stage_dir) catch {
        _ => ()
      }
      raise XtoolError("macos-universal parallel build failed: \{err}")
    }
  }
  let arm = match arm_res {
    Some(Ok(v)) => v
    Some(Err(e)) => {
      @CoreFfi.fs_remove_all(stage_dir) catch {
        _ => ()
      }
      raise e
    }
    None => {
      @CoreFfi.fs_remove_all(stage_dir) catch {
        _ => ()
      }
      raise XtoolError("macos-arm64 build task did not complete")
    }
  }
  let x64 = match x64_res {
    Some(Ok(v)) => v
    Some(Err(e)) => {
      @CoreFfi.fs_remove_all(stage_dir) catch {
        _ => ()
      }
      raise e
    }
    None => {
      @CoreFfi.fs_remove_all(stage_dir) catch {
        _ => ()
      }
      raise XtoolError("macos-x86_64 build task did not complete")
    }
  }
  let par_ms = @CoreFfi.monotonic_ms() - par_t0
  record_stage("build-universal", par_ms)

  let merge_t0 = @CoreFfi.monotonic_ms()
  emit_phase("merge")
  let uni_dir = join_path(self.out_dir, "macos-universal")
  @CoreFfi.fs_mkdir_all(uni_dir) catch {
    err => {
      @CoreFfi.fs_remove_all(stage_dir) catch {
        _ => ()
      }
      raise XtoolError("mkdir '\{uni_dir}': \{err}")
    }
  }
  let uni_app = join_path(uni_dir, "\{self.manifest.app.name}.app")
  let merged = @Pack.merge_macos_universal(
    arm.artifact_path,
    x64.artifact_path,
    uni_app,
    self.manifest.app.slug,
  ) catch {
    err => {
      @CoreFfi.fs_remove_all(stage_dir) catch {
        _ => ()
      }
      raise XtoolError("merge macos-universal failed: \{err}")
    }
  }
  let uni_syms = join_path(uni_dir, "symbols")
  let _ = @CoreFfi.fs_remove_all(uni_syms) catch { _ => () }
  for arch_pair in [("macos-arm64", "arm64"), ("macos-x86_64", "x86_64")] {
    let (staged_tid, arch_sub) = arch_pair
    let sym_src = join_path(join_path(stage_dir, staged_tid), "symbols")
    if (@CoreFfi.fs_is_dir(sym_src) catch { _ => false }) {
      copy_tree_for_stage(sym_src, join_path(uni_syms, arch_sub)) catch {
        _ => ()
      }
    }
  }
  @CoreFfi.fs_remove_all(stage_dir) catch {
    _ => ()
  }
  record_stage("merge", @CoreFfi.monotonic_ms() - merge_t0)

  let uni_signing_id = resolve_apple_signing_identity(
    self.manifest.apple.signing,
  )
  let uni_installer_id = non_empty_env_str("MX_APPLE_INSTALLER_SIGN_IDENTITY")
  if !skip_codesign {
    let sign_t0 = @CoreFfi.monotonic_ms()
    emit_phase("sign")
    let caps = @Manifest.map_capabilities(
      self.manifest.capabilities.allow,
      self.manifest.capabilities.reasons,
    ) catch {
      err => raise XtoolError("Capability mapping error: \{err}")
    }
    let ent_stage = join_path(uni_dir, ".entitlements_macos-universal.plist")
    let ent_path : String? = match
      render_entitlements_plist(
        caps.apple_entitlements,
        self.manifest.apple.macos.entitlements,
      ) {
      Some(plist_xml) => {
        @CoreFfi.fs_write_text(ent_stage, plist_xml, mode=420) catch {
          err => raise XtoolError("write universal entitlements: \{err}")
        }
        Some(ent_stage)
      }
      None => None
    }
    @Pack.sign_macos_bundle(
      merged,
      bundle_id=self.manifest.app.id,
      codesign_identity=uni_signing_id,
      entitlements_plist=ent_path,
      hardened_runtime=self.manifest.apple.macos.hardened_runtime,
    ) catch {
      err => {
        if ent_path is Some(ep) {
          let _ = @CoreFfi.fs_remove_all(ep) catch { _ => () }
        }
        raise XtoolError("sign macos-universal failed: \{err}")
      }
    }
    if ent_path is Some(ep) {
      let _ = @CoreFfi.fs_remove_all(ep) catch { _ => () }
    }
    record_stage("sign", @CoreFfi.monotonic_ms() - sign_t0)
  }
  let pout : @Pack.PackOutput = if fmt == "dmg" || fmt == "macos-dmg" {
    let dmg_t0 = @CoreFfi.monotonic_ms()
    emit_phase("dmg")
    let out = @Pack.pack_macos_dmg(
      merged,
      uni_dir,
      dmg_name="\{self.manifest.app.slug}-\{self.manifest.app.version}-macos-universal.dmg",
      volume_name=self.manifest.app.name,
      codesign_identity=if skip_codesign { None } else { uni_signing_id },
      fast_compression=!(release || opt_size),
    ) catch {
      err => raise XtoolError("pack macos-universal dmg failed: \{err}")
    }
    record_stage("dmg", @CoreFfi.monotonic_ms() - dmg_t0)
    out
  } else if fmt == "pkg" || fmt == "macos-pkg" {
    let pkg_t0 = @CoreFfi.monotonic_ms()
    emit_phase("pkg")
    let out = @Pack.pack_macos_pkg(
      merged,
      uni_dir,
      pkg_name="\{self.manifest.app.slug}-\{self.manifest.app.version}-macos-universal.pkg",
      installer_identity=if skip_codesign { None } else { uni_installer_id },
    ) catch {
      err => raise XtoolError("pack macos-universal pkg failed: \{err}")
    }
    record_stage("pkg", @CoreFfi.monotonic_ms() - pkg_t0)
    out
  } else {
    let bin = join_path(
      join_path(merged, "Contents/MacOS"),
      self.manifest.app.slug,
    )
    let sha = @CoreFfi.sha256_file(bin) catch { _ => "" }
    {
      artifact_path: merged,
      format: "macos-universal-app",
      sha256: sha,
      extra_files: [],
    }
  }
  let combined_out = arm.build_stdout + "\n" + x64.build_stdout
  let combined_err = arm.build_stderr + "\n" + x64.build_stderr
  let build_log_path = write_sidecar_build_log(
    uni_dir, combined_out, combined_err,
  )
  {
    target: "macos-universal",
    format: pout.format,
    artifact_path: pout.artifact_path,
    target_dir: uni_dir,
    sha256: pout.sha256,
    slug: self.manifest.app.slug,
    bundle_id: self.manifest.app.id,
    build_stdout: combined_out,
    build_stderr: combined_err,
    build_ms: par_ms,
    pack_ms: @CoreFfi.monotonic_ms() - merge_t0,
    stage_timings,
    build_log_path,
  }
}

///|
/// Builds both `android-arm64` (`arm64-v8a`) and `android-x86_64` (`x86_64`) in
/// parallel and packages them into a single multi-ABI `.aab` (default) or Fat `.apk`.
pub async fn XtoolContext::pack_android_universal(
  self : XtoolContext,
  format~ : String = "aab",
  release~ : Bool = true,
  opt_size~ : Bool = false,
  strip_symbols~ : Bool? = None,
  quiet~ : Bool = false,
  on_phase~ : ((String) -> Unit)? = None,
  on_stage_done~ : ((String, Int64) -> Unit)? = None,
) -> PackSummary raise XtoolError {
  let fmt_override = format.trim().to_owned().to_lower()
  let is_aab = match fmt_override {
    "" | "aab" | "android-aab" => true
    "apk" | "android-apk" => false
    _ =>
      raise XtoolError(
        "Unsupported android-universal format '\{format}' (expected 'aab' or 'apk')",
      )
  }
  let stage_timings : Array[(String, Int64)] = []
  let emit_phase = fn(phase : String) { if on_phase is Some(cb) { cb(phase) } }
  let record_stage = fn(name : String, ms : Int64) {
    stage_timings.push((name, ms))
    if on_stage_done is Some(cb) {
      cb(name, ms)
    }
  }
  let effective_release = release || opt_size
  let should_strip = strip_symbols.unwrap_or(effective_release)

  let par_t0 = @CoreFfi.monotonic_ms()
  emit_phase("build-universal")
  let mut arm_res : Result[@Build.BuildResult, XtoolError]? = None
  let mut x64_res : Result[@Build.BuildResult, XtoolError]? = None
  @async.with_task_group(group => {
    group.spawn_bg(() => {
      arm_res = Some(
        Ok(
          self.build(AndroidArm64, release=effective_release, opt_size~, quiet~),
        ) catch {
          err => Err(err)
        },
      )
    })
    group.spawn_bg(() => {
      x64_res = Some(
        Ok(
          self.build(
            AndroidX86_64,
            release=effective_release,
            opt_size~,
            quiet~,
          ),
        ) catch {
          err => Err(err)
        },
      )
    })
  }) catch {
    err => raise XtoolError("android-universal parallel build failed: \{err}")
  }
  let arm_b = match arm_res {
    Some(Ok(v)) => v
    Some(Err(e)) => raise e
    None => raise XtoolError("android-arm64 build task did not complete")
  }
  let x64_b = match x64_res {
    Some(Ok(v)) => v
    Some(Err(e)) => raise e
    None => raise XtoolError("android-x86_64 build task did not complete")
  }
  let par_ms = @CoreFfi.monotonic_ms() - par_t0
  record_stage("build-universal", par_ms)

  let pack_t0 = @CoreFfi.monotonic_ms()
  let strip_t0 = @CoreFfi.monotonic_ms()
  if should_strip {
    emit_phase("strip")
  }
  let (arm_bin, arm_cleanup, _) = prepare_pack_binary(
    arm_b.artifact_path,
    AndroidArm64,
    self.manifest.app.slug,
    self.out_dir,
    should_strip,
  )
  let (x64_bin, x64_cleanup, _) = prepare_pack_binary(
    x64_b.artifact_path,
    AndroidX86_64,
    self.manifest.app.slug,
    self.out_dir,
    should_strip,
  )
  if should_strip {
    record_stage("strip", @CoreFfi.monotonic_ms() - strip_t0)
  }

  let bundle_t0 = @CoreFfi.monotonic_ms()
  emit_phase("bundle")
  let caps = @Manifest.map_capabilities(
    self.manifest.capabilities.allow,
    self.manifest.capabilities.reasons,
  ) catch {
    err => raise XtoolError("Capability mapping error: \{err}")
  }
  let icon_png : String? = if self.manifest.app.icon.is_empty() {
    None
  } else {
    let abs_icon = join_path(self.project_dir, self.manifest.app.icon)
    if (@fs.exists(abs_icon) catch { _ => false }) {
      Some(abs_icon)
    } else {
      None
    }
  }
  let manifest_assets = resolve_manifest_assets(
    self.project_dir,
    self.manifest.app.assets,
  )
  let pkg_id = if self.manifest.android.application_id.is_empty() {
    sanitize_android_id(self.manifest.app.id)
  } else {
    sanitize_android_id(self.manifest.android.application_id)
  }
  let uni_dir = join_path(self.out_dir, "android-universal")
  let android_assets_stage = join_path(
    self.out_dir,
    ".android_assets_android-universal",
  )
  let assets_dir : String? = if manifest_assets.is_empty() {
    None
  } else {
    @CoreFfi.fs_remove_all(android_assets_stage) catch {
      _ => ()
    }
    @CoreFfi.fs_mkdir_all(android_assets_stage) catch {
      err => raise XtoolError("mkdir android assets stage: \{err}")
    }
    for pair in manifest_assets {
      let (src, rel) = pair
      copy_tree_for_stage(src, join_path(android_assets_stage, rel))
    }
    Some(android_assets_stage)
  }
  let lib_slug = self.manifest.app.slug.replace_all(old="-", new="_")
  let entry_pkg = @Manifest.resolve_entry_pkg(self.manifest, "android").unwrap_or(
    ".",
  )
  let android_host_stage = join_path(
    self.out_dir,
    ".android_host_android-universal",
  )
  let (activity_name, java_inputs) = prepare_android_mbt_activity(
    self.project_dir,
    entry_pkg,
    lib_slug,
    self.manifest.android.target_sdk,
    android_host_stage,
  )
  let custom_manifest_xml = read_custom_android_manifest(
    self.project_dir,
    entry_pkg,
  )
  let (keystore_path, keystore_pass, key_alias, key_pass) = resolve_android_keystore_from_env()
  let spec = @Pack.AndroidPackSpec::new(
    app_name=self.manifest.app.name,
    package_id=pkg_id,
    lib_slug~,
    native_lib_path=arm_bin,
    out_dir=uni_dir,
    version_code=self.manifest.app.build_number,
    version_name=self.manifest.app.version,
    min_sdk=self.manifest.android.min_sdk,
    target_sdk=self.manifest.android.target_sdk,
    abi="arm64-v8a",
    permissions=caps.android_permissions,
    optional_features=caps.android_optional_features,
    activity_name~,
    java_inputs~,
    icon_png~,
    assets_dir~,
    keystore_path~,
    keystore_pass~,
    key_alias~,
    key_pass~,
  )
  let x64_slice = @Pack.AndroidAbiSlice::new(
    abi="x86_64",
    native_lib_path=x64_bin,
  )
  let cleanup = fn() {
    @CoreFfi.fs_remove_all(android_host_stage) catch {
      _ => ()
    }
    if assets_dir is Some(ad) {
      @CoreFfi.fs_remove_all(ad) catch {
        _ => ()
      }
    }
    if arm_cleanup is Some(p) {
      @CoreFfi.fs_remove_all(p) catch {
        _ => ()
      }
    }
    if x64_cleanup is Some(p) {
      @CoreFfi.fs_remove_all(p) catch {
        _ => ()
      }
    }
  }
  let pout = if is_aab {
    @Pack.pack_android_aab_with_options(
      spec,
      extra_abi_slices=[x64_slice],
      custom_manifest_xml~,
    ) catch {
      err => {
        cleanup()
        raise XtoolError("Pack android-universal AAB failed: \{err}")
      }
    }
  } else {
    @Pack.pack_android_apk_with_options(
      spec,
      extra_abi_slices=[x64_slice],
      custom_manifest_xml~,
    ) catch {
      err => {
        cleanup()
        raise XtoolError("Pack android-universal APK failed: \{err}")
      }
    }
  }
  cleanup()
  record_stage("bundle", @CoreFfi.monotonic_ms() - bundle_t0)

  let combined_out = arm_b.stdout + "\n" + x64_b.stdout
  let combined_err = arm_b.stderr + "\n" + x64_b.stderr
  let build_log_path = write_sidecar_build_log(
    uni_dir, combined_out, combined_err,
  )
  {
    target: "android-universal",
    format: pout.format,
    artifact_path: pout.artifact_path,
    target_dir: uni_dir,
    sha256: pout.sha256,
    slug: self.manifest.app.slug,
    bundle_id: pkg_id,
    build_stdout: combined_out,
    build_stderr: combined_err,
    build_ms: par_ms,
    pack_ms: @CoreFfi.monotonic_ms() - pack_t0,
    stage_timings,
    build_log_path,
  }
}

///|
/// Signs a Linux package (`.deb`, `.rpm`, `.tar.gz`, `.AppImage`) via GPG.
pub fn XtoolContext::sign_linux(
  spec : @Sign.LinuxSignSpec,
) -> String raise XtoolError {
  @Sign.sign_linux_package(spec) catch {
    err => raise XtoolError("Linux GPG signing failed: \{err}")
  }
}

///|
/// Submits a macOS `.app`, `.dmg`, `.pkg`, or `.zip` to Apple Notary Service and staples.
pub fn XtoolContext::notarize_apple(
  spec : @Sign.AppleNotarizeSpec,
) -> @Sign.AppleNotarizeReport raise XtoolError {
  @Sign.notarize_apple(spec) catch {
    err => raise XtoolError("Apple notarization failed: \{err}")
  }
}

///|
/// Signs a Windows `.exe`, `.dll`, or `.msix` via HSM command, signtool, or osslsigncode.
pub fn XtoolContext::sign_windows(
  spec : @Sign.WindowsSignSpec,
) -> String raise XtoolError {
  @Sign.sign_windows(spec) catch {
    err => raise XtoolError("Windows signing failed: \{err}")
  }
}

///|
/// Parses and symbolizes a crash log against `binary_path`.
pub async fn XtoolContext::symbolize(
  log_path : String,
  binary_path : String,
  symbolizer_bin~ : String? = None,
) -> Array[@Symbolize.CrashFrame] raise XtoolError {
  let raw_log = @CoreFfi.fs_read_text(log_path) catch {
    err => raise XtoolError("Failed to read crash log '\{log_path}': \{err}")
  }
  @Symbolize.symbolize_log(raw_log, binary_path, symbolizer_bin) catch {
    err => raise XtoolError("Symbolize failed: \{err}")
  }
}
