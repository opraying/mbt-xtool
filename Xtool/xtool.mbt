///|
/// Programmatic MoonBit library facade over `mbt-xtool` manifest, build, pack, sign, doctor, device, and SDK pipelines.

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
    if base == "mbt-xtool" || base == "mbt-xtool.exe" {
      if norm.contains("/") {
        return @fs.realpath(argv[0]) catch { _ => argv[0] }
      }
      if resolve_exe_in_path(argv[0]) is Some(found) {
        return found
      }
    }
  }
  match resolve_exe_in_path("mbt-xtool") {
    Some(found) => found
    None => "mbt-xtool"
  }
}

///|
/// Loads `mbt-app.toml` and initializes an `XtoolContext` for `project_dir`.
pub async fn XtoolContext::load(
  project_dir~ : String,
  manifest_path~ : String = "",
  out_dir~ : String = "",
  xtool_exe~ : String = "",
  use_ccache~ : Bool = true,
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
    join_path(abs_proj, "mbt-app.toml")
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

  let manifest = @Manifest.load_manifest(resolved_manifest) catch {
    err => raise XtoolError("Manifest error: \{err}")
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
/// Builds the configured entry package for `target` via `@Build.execute_build`.
pub async fn XtoolContext::build(
  self : XtoolContext,
  target : @Shim.TargetTriple,
  release~ : Bool = false,
  stub_libs~ : Array[String] = [],
  quiet~ : Bool = false,
) -> @Build.BuildResult raise XtoolError {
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
  let plan = @Build.BuildPlan::new(
    project_dir=self.project_dir,
    entry_pkg~,
    target~,
    release~,
    min_os~,
    min_glibc=self.manifest.linux.min_glibc,
    android_min_sdk=self.manifest.android.min_sdk,
    stub_libs~,
    use_ccache=self.use_ccache,
  )
  let res = @Build.execute_build(plan, self.xtool_exe, quiet~) catch {
    err =>
      raise XtoolError("Build failed for \{@Shim.target_id(target)}: \{err}")
  }
  if !res.ok {
    raise XtoolError(
      "Build failed for \{@Shim.target_id(target)}: \{res.error_msg}",
    )
  }
  res
}

///|
/// Builds and packages the application for `target`, returning a `PackSummary`.
pub async fn XtoolContext::pack(
  self : XtoolContext,
  target : @Shim.TargetTriple,
  format~ : String = "",
  release~ : Bool = false,
  skip_codesign~ : Bool = false,
  stub_libs~ : Array[String] = [],
  quiet~ : Bool = false,
) -> PackSummary raise XtoolError {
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
  let bres = self.build(target, release~, stub_libs~, quiet~)
  let tid = @Shim.target_id(target)
  let fmt_override = format.trim().to_owned().to_lower()
  let pout : @Pack.PackOutput = match target {
    MacosArm64 | MacosX86_64 => {
      if !fmt_override.is_empty() &&
        fmt_override != "app" &&
        fmt_override != "macos-app" {
        raise XtoolError(
          "Unsupported macOS pack format '\{format}' (expected 'app')",
        )
      }
      let spec = @Pack.MacosPackSpec::new(
        app_name=self.manifest.app.name,
        exec_name=self.manifest.app.slug,
        bundle_id=self.manifest.app.id,
        version=self.manifest.app.version,
        build_number="\{self.manifest.app.build_number}",
        min_macos_version=self.manifest.apple.macos.min_os,
        binary_path=bres.artifact_path,
        out_dir=join_path(self.out_dir, tid),
        extra_plist_keys=caps.apple_plist_keys,
        icon_png~,
        skip_codesign~,
      )
      @Pack.pack_macos_app(spec) catch {
        err => raise XtoolError("Pack macos failed: \{err}")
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
      let spec = @Pack.IosPackSpec::new(
        app_name=self.manifest.app.name,
        exec_name=self.manifest.app.slug,
        bundle_id=self.manifest.app.id,
        version=self.manifest.app.version,
        build_number="\{self.manifest.app.build_number}",
        min_ios_version=self.manifest.apple.ios.min_os,
        binary_path=bres.artifact_path,
        out_dir=join_path(self.out_dir, tid),
        devices=self.manifest.apple.ios.devices,
        orientations=self.manifest.apple.ios.orientations,
        extra_plist_keys=caps.apple_plist_keys,
        icon_png~,
        prebuilt_assets_car=assets_car,
        skip_codesign~,
      )
      match fmt_override {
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
    }
    AndroidArm64 | AndroidX86_64 => {
      if !fmt_override.is_empty() &&
        fmt_override != "apk" &&
        fmt_override != "android-apk" {
        raise XtoolError(
          "Unsupported Android pack format '\{format}' (expected 'apk')",
        )
      }
      let abi = if target == AndroidArm64 { "arm64-v8a" } else { "x86_64" }
      let pkg_id = if self.manifest.android.application_id.is_empty() {
        sanitize_android_id(self.manifest.app.id)
      } else {
        sanitize_android_id(self.manifest.android.application_id)
      }
      let spec = @Pack.AndroidPackSpec::new(
        app_name=self.manifest.app.name,
        package_id=pkg_id,
        lib_slug=self.manifest.app.slug,
        native_lib_path=bres.artifact_path,
        out_dir=join_path(self.out_dir, tid),
        version_code=self.manifest.app.build_number,
        version_name=self.manifest.app.version,
        min_sdk=self.manifest.android.min_sdk,
        target_sdk=self.manifest.android.target_sdk,
        abi~,
        permissions=caps.android_permissions,
        icon_png~,
      )
      @Pack.pack_android_apk(spec) catch {
        err => raise XtoolError("Pack android failed: \{err}")
      }
    }
    LinuxX86_64 | LinuxArm64 => {
      let arch = if target == LinuxArm64 { "arm64" } else { "amd64" }
      let cats = self.manifest.linux.categories.join(";") + ";"
      let spec = @Pack.LinuxPackSpec::new(
        package_name=self.manifest.app.slug,
        app_name=self.manifest.app.name,
        exec_name=self.manifest.app.slug,
        binary_path=bres.artifact_path,
        out_dir=join_path(self.out_dir, "linux"),
        version=self.manifest.app.version,
        arch~,
        desktop_id=self.manifest.app.id,
        categories=cats,
        icon_png~,
      )
      let fmt = if fmt_override.is_empty() {
        if self.manifest.linux.formats.length() > 0 {
          self.manifest.linux.formats[0].to_lower()
        } else {
          "deb"
        }
      } else {
        fmt_override
      }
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
      let llvm_rc_path = @Build.discover_llvm_bin("llvm-rc") catch { _ => None }
      let win_backend = self.manifest.windows.ui_backend.trim().to_lower()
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
              "Windows App SDK \{winappsdk_ver} (\{win_arch}) runtime not found for ui_backend='winui3' (mode='\{winappsdk_mode}'). Install it via `mbt-xtool sdk install winappsdk --version \{winappsdk_ver} --arch \{win_arch} --accept-ms-license` or set WINAPPSDK_DIR.",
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
        out_dir=join_path(self.out_dir, "windows"),
        capabilities=caps.windows_capabilities,
        dpi_awareness=self.manifest.windows.dpi_awareness,
        utf8_codepage=self.manifest.windows.utf8_codepage,
        icon_png~,
        llvm_rc_path~,
        min_os=self.manifest.windows.min_os,
        winappsdk_root~,
        winappsdk_mode~,
        winappsdk_profile~,
      )
      let fmt = if fmt_override.is_empty() {
        if self.manifest.windows.formats.length() > 0 &&
          self.manifest.windows.formats[0].to_lower() == "msix" {
          "msix"
        } else {
          "zip"
        }
      } else {
        fmt_override
      }
      match fmt {
        "msix" | "windows-msix" =>
          @Pack.pack_windows_msix(spec) catch {
            err => raise XtoolError("Pack windows msix failed: \{err}")
          }
        "zip" | "windows-zip" | "exe" =>
          @Pack.pack_windows_zip(spec) catch {
            err => raise XtoolError("Pack windows zip failed: \{err}")
          }
        _ =>
          raise XtoolError(
            "Unsupported Windows pack format '\{fmt}' (expected 'zip' or 'msix')",
          )
      }
    }
    Web => {
      if !fmt_override.is_empty() &&
        fmt_override != "web" &&
        fmt_override != "dir" {
        raise XtoolError(
          "Unsupported Web pack format '\{format}' (expected 'web' or 'dir')",
        )
      }
      let spec = @Pack.WebPackSpec::new(
        app_name=self.manifest.app.name,
        slug=self.manifest.app.slug,
        js_path=bres.artifact_path,
        out_dir=join_path(self.out_dir, "web"),
        title=self.manifest.app.name,
        icon_png~,
      )
      @Pack.pack_web(spec) catch {
        err => raise XtoolError("Pack web failed: \{err}")
      }
    }
  }
  {
    target: tid,
    format: pout.format,
    artifact_path: pout.artifact_path,
    target_dir: bres.target_dir,
    sha256: pout.sha256,
    slug: self.manifest.app.slug,
    bundle_id: self.manifest.app.id,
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
