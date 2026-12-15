///|
/// Holt Model-B prebuilt shell injection pipeline across macOS, iOS, Linux, Windows, and Android.

///|
#derive(Debug)
pub(all) suberror HoltError {
  HoltError(String)
}

///|
pub impl Show for HoltError with fn output(self, logger) {
  let HoltError(msg) = self
  logger.write_string("HoltError(\{msg})")
}

///|
#derive(Eq, Debug)
pub(all) struct ShellInjectSpec {
  shell_binary : String
  target : String
  app_name : String
  slug : String
  bundle_id : String
  version : String
  boot_json : String
  jsbundle_path : String?
  hbc_map_path : String?
  embed_trailer : Bool
  addon_files : Array[(String, String)]
  out_dir : String
  icon_png : String?
  format : String
  skip_codesign : Bool
  winappsdk_root : String?
  winappsdk_mode : String
  winappsdk_profile : String
  windows_min_os : String
}

///|
pub fn ShellInjectSpec::new(
  shell_binary~ : String,
  target~ : String,
  app_name~ : String,
  bundle_id~ : String,
  boot_json~ : String,
  out_dir~ : String,
  slug~ : String = "",
  version~ : String = "0.1.0",
  jsbundle_path~ : String? = None,
  hbc_map_path~ : String? = None,
  embed_trailer~ : Bool = false,
  addon_files~ : Array[(String, String)] = [],
  icon_png~ : String? = None,
  format~ : String = "",
  skip_codesign~ : Bool = false,
  winappsdk_root~ : String? = None,
  winappsdk_mode~ : String = "self-contained",
  winappsdk_profile~ : String = "ui",
  windows_min_os~ : String = "10.0.19041",
) -> ShellInjectSpec {
  let resolved_slug = if slug.trim().is_empty() {
    sanitize_slug(app_name)
  } else {
    sanitize_slug(slug)
  }
  {
    shell_binary,
    target,
    app_name,
    slug: resolved_slug,
    bundle_id,
    version,
    boot_json,
    jsbundle_path,
    hbc_map_path,
    embed_trailer,
    addon_files,
    out_dir,
    icon_png,
    format,
    skip_codesign,
    winappsdk_root,
    winappsdk_mode,
    winappsdk_profile,
    windows_min_os,
  }
}

///|
#derive(Eq, Debug)
pub(all) struct ShellInjectResult {
  artifact_path : String
  format : String
  sha256 : String
  addon_sha256s : Map[String, String]
  trailer_embedded : Bool
}

///|
pub fn ShellInjectResult::to_json(self : ShellInjectResult) -> String {
  let addon_obj : Map[String, Json] = Map([])
  let keys = sort_strings(self.addon_sha256s.keys().collect())
  for k in keys {
    if self.addon_sha256s.get(k) is Some(v) {
      addon_obj[k] = Json::string(v)
    }
  }
  Json::object({
    "artifact_path": Json::string(self.artifact_path),
    "format": Json::string(self.format),
    "sha256": Json::string(self.sha256),
    "addon_sha256s": Json::object(addon_obj),
    "trailer_embedded": Json::boolean(self.trailer_embedded),
  }).stringify(indent=2)
}

///|
fn join_path(a : String, b : String) -> String {
  if a.is_empty() {
    b
  } else if b.is_empty() {
    a
  } else if a.has_suffix("/") {
    let clean_b = if b.has_prefix("/") { b[1:].to_owned() } else { b }
    a + clean_b
  } else if b.has_prefix("/") {
    a + b
  } else {
    a + "/" + b
  }
}

///|
fn parent_dir(path : String) -> String {
  let chars : Array[Char] = path.to_array()
  let mut last_slash = -1
  for i in 0..<chars.length() {
    if chars[i] == '/' {
      last_slash = i
    }
  }
  if last_slash <= 0 {
    if last_slash == 0 {
      "/"
    } else {
      ""
    }
  } else {
    let buf = StringBuilder()
    for i in 0..<last_slash {
      buf.write_char(chars[i])
    }
    buf.to_string()
  }
}

///|
fn sanitize_slug(raw : String) -> String {
  let buf = StringBuilder()
  for ch in raw {
    if (ch >= 'a' && ch <= 'z') ||
      (ch >= '0' && ch <= '9') ||
      ch == '-' ||
      ch == '_' {
      buf.write_char(ch)
    } else if ch >= 'A' && ch <= 'Z' {
      buf.write_char(Int32::unsafe_to_char(ch.to_int() + 32))
    } else if ch == ' ' || ch == '.' {
      buf.write_char('-')
    }
  }
  let res = buf.to_string()
  if res.is_empty() {
    "app"
  } else {
    res
  }
}

///|
fn lex_compare(a : String, b : String) -> Int32 {
  let na = a.length()
  let nb = b.length()
  let n = if na < nb { na } else { nb }
  for i in 0..<n {
    let ca = a[i].to_int()
    let cb = b[i].to_int()
    if ca != cb {
      return ca - cb
    }
  }
  na - nb
}

///|
fn sort_strings(arr : Array[String]) -> Array[String] {
  let out = arr.copy()
  out.sort_by(lex_compare)
  out
}

///|
fn validate_rel_path(rel : String) -> String raise HoltError {
  if rel.contains("\\") || rel.contains("\u{0000}") {
    raise HoltError("invalid path character in '\{rel}'")
  }
  let trimmed = rel.trim().to_owned()
  if trimmed.has_prefix("/") {
    raise HoltError("absolute path not allowed: '\{rel}'")
  }
  let mut s = trimmed
  while s.has_prefix("./") {
    s = s[2:].to_owned()
  }
  if s.is_empty() {
    raise HoltError("relative path must not be empty")
  }
  for part in s.split("/") {
    let seg = part.to_owned()
    if seg.is_empty() || seg == "." || seg == ".." {
      raise HoltError("invalid relative path segment in '\{rel}'")
    }
  }
  s
}

///|
fn opt_non_empty(s : String?) -> String? {
  match s {
    Some(v) if !v.trim().is_empty() => Some(v)
    _ => None
  }
}

///|
fn ensure_file_exists(path : String, label : String) -> Unit raise HoltError {
  let ok = @CoreFfi.fs_is_file(path) catch {
    err => raise HoltError("check \{label} '\{path}': \{err}")
  }
  if !ok {
    raise HoltError("\{label} not found: '\{path}'")
  }
}

///|
fn merge_boot_json_addons(
  raw_boot_json : String,
  addon_sha256s : Map[String, String],
) -> String raise HoltError {
  let parsed = @json.parse(raw_boot_json) catch {
    err => raise HoltError("invalid boot_json: \{err}")
  }
  guard parsed is Object(boot_obj) else {
    raise HoltError("boot_json must be a JSON object")
  }
  let merged_addons : Map[String, Json] = match boot_obj.get("addon_sha256s") {
    Some(Object(existing)) => {
      let m : Map[String, Json] = Map([])
      for k, v in existing {
        m[k] = v
      }
      m
    }
    _ => Map([])
  }
  let sorted_keys = sort_strings(addon_sha256s.keys().collect())
  for k in sorted_keys {
    if addon_sha256s.get(k) is Some(digest) {
      merged_addons[k] = Json::string(digest)
    }
  }
  boot_obj["addon_sha256s"] = Json::object(merged_addons)
  Json::object(boot_obj).stringify(indent=2)
}

///|
fn parse_holt_target_triple(raw : String) -> (String, String)? {
  match raw.trim().to_owned().to_lower() {
    "macos" | "macos-arm64" => Some(("macos", "arm64"))
    "macos-x86_64" => Some(("macos", "x86_64"))
    "ios" | "ios-arm64" => Some(("ios", "arm64"))
    "ios-sim-arm64" => Some(("ios", "sim-arm64"))
    "linux" | "linux-x86_64" | "linux-amd64" => Some(("linux", "amd64"))
    "linux-arm64" | "linux-aarch64" => Some(("linux", "arm64"))
    "windows" | "windows-x86_64" | "windows-x64" => Some(("windows", "x64"))
    "windows-arm64" => Some(("windows", "arm64"))
    "android" | "android-arm64" => Some(("android", "arm64-v8a"))
    "android-x86_64" => Some(("android", "x86_64"))
    _ => None
  }
}

///|
fn inject_shell_inner(
  spec : ShellInjectSpec,
  stage_dir : String,
) -> ShellInjectResult raise HoltError {
  let (target, target_arch) = match parse_holt_target_triple(spec.target) {
    Some(pair) => pair
    None => raise HoltError("unsupported Holt target '\{spec.target}'")
  }
  if spec.app_name.trim().is_empty() {
    raise HoltError("app_name must not be empty")
  }
  if spec.bundle_id.trim().is_empty() {
    raise HoltError("bundle_id must not be empty")
  }
  if spec.out_dir.trim().is_empty() {
    raise HoltError("out_dir must not be empty")
  }
  ensure_file_exists(spec.shell_binary, "shell_binary")

  let jb_opt = opt_non_empty(spec.jsbundle_path)
  if jb_opt is Some(jb) {
    ensure_file_exists(jb, "jsbundle_path")
  }
  if (target == "macos" || target == "ios") &&
    spec.embed_trailer &&
    !spec.skip_codesign {
    raise HoltError(
      "cannot embed HOLTHBC1 EOF trailer on Mach-O target '\{target}' when skip_codesign=false (Apple codesigning strips/rejects unmapped trailing bytes; set skip_codesign=true or embed_trailer=false)",
    )
  }
  if spec.embed_trailer && jb_opt is None {
    raise HoltError("embed_trailer=true requires jsbundle_path")
  }
  ignore(
    @Pack.validate_filename_segment(spec.app_name, "app_name") catch {
      err => raise HoltError("\{err}")
    },
  )
  let fmt = spec.format.trim().to_owned().to_lower()
  if spec.embed_trailer &&
    (
      target == "android" ||
      (target == "windows" && (fmt == "msix" || fmt == "windows-msix"))
    ) {
    raise HoltError(
      "embed_trailer=true is not supported on target '\{target}' format '\{spec.format}'",
    )
  }
  let hbc_map_opt = opt_non_empty(spec.hbc_map_path)
  if hbc_map_opt is Some(mp) {
    ensure_file_exists(mp, "hbc_map_path")
  }
  let icon_opt = opt_non_empty(spec.icon_png)
  if icon_opt is Some(ic) {
    ensure_file_exists(ic, "icon_png")
  }

  let slug = if spec.slug.trim().is_empty() {
    sanitize_slug(spec.app_name)
  } else {
    sanitize_slug(spec.slug)
  }
  let version = if spec.version.trim().is_empty() {
    "0.1.0"
  } else {
    spec.version
  }

  let addon_sha256s : Map[String, String] = Map([])
  let validated_addons : Array[(String, String)] = []
  for pair in spec.addon_files {
    let (src_path, raw_name) = pair
    let addon_name = validate_rel_path(raw_name)
    if addon_sha256s.get(addon_name) is Some(_) {
      raise HoltError("duplicate addon name '\{addon_name}'")
    }
    ensure_file_exists(src_path, "addon file '\{addon_name}'")
    let digest = @CoreFfi.sha256_file(src_path) catch {
      err => raise HoltError("sha256 addon '\{src_path}': \{err}")
    }
    addon_sha256s[addon_name] = digest
    validated_addons.push((src_path, addon_name))
  }

  let merged_boot_json = merge_boot_json_addons(spec.boot_json, addon_sha256s)

  @CoreFfi.fs_mkdir_all(spec.out_dir) catch {
    err => raise HoltError("mkdir out_dir '\{spec.out_dir}': \{err}")
  }
  @CoreFfi.fs_remove_all(stage_dir) catch {
    err => raise HoltError("clean stage_dir '\{stage_dir}': \{err}")
  }
  let assets_dir = join_path(stage_dir, "assets")
  @CoreFfi.fs_mkdir_all(assets_dir) catch {
    err => raise HoltError("mkdir assets stage '\{assets_dir}': \{err}")
  }

  let pack_assets : Array[(String, String)] = []
  if !spec.embed_trailer {
    let staged_boot = join_path(assets_dir, "boot.json")
    @CoreFfi.fs_write_text(staged_boot, merged_boot_json, mode=420) catch {
      err => raise HoltError("stage boot.json: \{err}")
    }
    pack_assets.push((staged_boot, "boot.json"))

    if jb_opt is Some(jb) {
      let staged_jb = join_path(assets_dir, "app.jsbundle")
      @CoreFfi.fs_copy_file(jb, staged_jb, mode=420) catch {
        err => raise HoltError("stage app.jsbundle: \{err}")
      }
      pack_assets.push((staged_jb, "app.jsbundle"))
    }
  }

  if hbc_map_opt is Some(mp) {
    let staged_map = join_path(assets_dir, "app.hbc.map")
    @CoreFfi.fs_copy_file(mp, staged_map, mode=420) catch {
      err => raise HoltError("stage app.hbc.map: \{err}")
    }
    pack_assets.push((staged_map, "app.hbc.map"))
  }

  for item in validated_addons {
    let (src_path, addon_name) = item
    let rel_dst = "addons/\{addon_name}"
    let staged_addon = join_path(assets_dir, rel_dst)
    let addon_parent = parent_dir(staged_addon)
    if !addon_parent.is_empty() {
      @CoreFfi.fs_mkdir_all(addon_parent) catch {
        err => raise HoltError("mkdir addon parent '\{addon_parent}': \{err}")
      }
    }
    @CoreFfi.fs_copy_file(src_path, staged_addon, mode=420) catch {
      err => raise HoltError("stage addon '\{addon_name}': \{err}")
    }
    pack_assets.push((staged_addon, rel_dst))
  }

  let mut trailer_embedded = false
  let effective_binary = if spec.embed_trailer && jb_opt is Some(jb) {
    let staged_bin = join_path(stage_dir, slug)
    let runner_for_trailer = if target == "windows" &&
      spec.winappsdk_root is Some(rt_dir) &&
      !rt_dir.trim().is_empty() &&
      (
        spec.winappsdk_mode.trim().is_empty() ||
        spec.winappsdk_mode.trim().to_lower() == "self-contained"
      ) {
      let pre_bin = join_path(stage_dir, "\{slug}_manifest.exe")
      let pre_spec = @Pack.WindowsPackSpec::new(
        app_name=spec.app_name,
        slug~,
        identity_name=spec.bundle_id,
        version~,
        arch=target_arch,
        binary_path=spec.shell_binary,
        out_dir=spec.out_dir,
        icon_png=icon_opt,
        min_os=spec.windows_min_os,
        winappsdk_root=Some(rt_dir),
        winappsdk_mode=spec.winappsdk_mode,
        winappsdk_profile=spec.winappsdk_profile,
      )
      @Pack.prepare_windows_manifest_exe(
        pre_spec,
        spec.shell_binary,
        pre_bin,
        stage_dir,
      ) catch {
        err =>
          raise HoltError("prepare Windows RT_MANIFEST before trailer: \{err}")
      }
      pre_bin
    } else {
      spec.shell_binary
    }
    ignore(
      pack_trailer_file(
        runner_path=runner_for_trailer,
        manifest_json=merged_boot_json,
        hbc_path=jb,
        out_path=staged_bin,
      ),
    )
    ignore(inspect_trailer_file(staged_bin, require_page_aligned=true))
    trailer_embedded = true
    staged_bin
  } else {
    spec.shell_binary
  }

  match target {
    "macos" => {
      if !fmt.is_empty() && fmt != "app" && fmt != "macos-app" {
        raise HoltError("unsupported macOS format '\{spec.format}'")
      }
      let mac_spec = @Pack.MacosPackSpec::new(
        app_name=spec.app_name,
        exec_name=slug,
        bundle_id=spec.bundle_id,
        version~,
        binary_path=effective_binary,
        out_dir=spec.out_dir,
        assets=pack_assets,
        icon_png=icon_opt,
        skip_codesign=true,
      )
      let pack_out = @Pack.pack_macos_app(mac_spec) catch {
        err => raise HoltError("pack macOS app: \{err}")
      }
      if !spec.skip_codesign {
        ignore(
          @Sign.sign_apple(
            @Sign.AppleSignSpec::new(
              pack_out.artifact_path,
              identifier=Some(spec.bundle_id),
            ),
          ) catch {
            err => raise HoltError("sign macOS app: \{err}")
          },
        )
      }
      let exe_dst = join_path(pack_out.artifact_path, "Contents/MacOS/\{slug}")
      let sha256 = @CoreFfi.sha256_file(exe_dst) catch {
        err => raise HoltError("sha256 '\{exe_dst}': \{err}")
      }
      {
        artifact_path: pack_out.artifact_path,
        format: pack_out.format,
        sha256,
        addon_sha256s,
        trailer_embedded,
      }
    }
    "ios" =>
      match fmt {
        "ipa" | "ios-ipa" => {
          let ios_spec = @Pack.IosPackSpec::new(
            app_name=spec.app_name,
            exec_name=slug,
            bundle_id=spec.bundle_id,
            version~,
            binary_path=effective_binary,
            out_dir=spec.out_dir,
            icon_png=icon_opt,
            skip_codesign=spec.skip_codesign,
            assets=pack_assets,
          )
          let pack_out = @Pack.pack_ios_ipa(ios_spec) catch {
            err => raise HoltError("pack iOS ipa: \{err}")
          }
          {
            artifact_path: pack_out.artifact_path,
            format: pack_out.format,
            sha256: pack_out.sha256,
            addon_sha256s,
            trailer_embedded,
          }
        }
        "" | "app" | "ios-app" => {
          let ios_spec = @Pack.IosPackSpec::new(
            app_name=spec.app_name,
            exec_name=slug,
            bundle_id=spec.bundle_id,
            version~,
            binary_path=effective_binary,
            out_dir=spec.out_dir,
            icon_png=icon_opt,
            skip_codesign=true,
            assets=pack_assets,
          )
          let pack_out = @Pack.pack_ios_app(ios_spec) catch {
            err => raise HoltError("pack iOS app: \{err}")
          }
          if !spec.skip_codesign {
            ignore(
              @Sign.sign_apple(
                @Sign.AppleSignSpec::new(
                  pack_out.artifact_path,
                  identifier=Some(spec.bundle_id),
                ),
              ) catch {
                err => raise HoltError("sign iOS app: \{err}")
              },
            )
          }
          let exe_dst = join_path(pack_out.artifact_path, slug)
          let sha256 = @CoreFfi.sha256_file(exe_dst) catch {
            err => raise HoltError("sha256 '\{exe_dst}': \{err}")
          }
          {
            artifact_path: pack_out.artifact_path,
            format: pack_out.format,
            sha256,
            addon_sha256s,
            trailer_embedded,
          }
        }
        _ => raise HoltError("unsupported iOS format '\{spec.format}'")
      }
    "linux" => {
      let linux_spec = @Pack.LinuxPackSpec::new(
        package_name=slug,
        app_name=spec.app_name,
        exec_name=slug,
        binary_path=effective_binary,
        out_dir=spec.out_dir,
        version~,
        arch=target_arch,
        desktop_id=spec.bundle_id,
        icon_png=icon_opt,
        assets=pack_assets,
      )
      let pack_out = match fmt {
        "" | "deb" | "linux-deb" =>
          @Pack.pack_linux_deb(linux_spec) catch {
            err => raise HoltError("pack Linux deb: \{err}")
          }
        "rpm" | "linux-rpm" =>
          @Pack.pack_linux_rpm(linux_spec) catch {
            err => raise HoltError("pack Linux rpm: \{err}")
          }
        "appimage" | "linux-appimage" =>
          @Pack.pack_linux_appimage(linux_spec) catch {
            err => raise HoltError("pack Linux appimage: \{err}")
          }
        "tar.gz" | "targz" | "linux-targz" =>
          @Pack.pack_linux_targz(linux_spec) catch {
            err => raise HoltError("pack Linux targz: \{err}")
          }
        _ => raise HoltError("unsupported Linux format '\{spec.format}'")
      }
      {
        artifact_path: pack_out.artifact_path,
        format: pack_out.format,
        sha256: pack_out.sha256,
        addon_sha256s,
        trailer_embedded,
      }
    }
    "windows" => {
      let win_spec = @Pack.WindowsPackSpec::new(
        app_name=spec.app_name,
        slug~,
        identity_name=spec.bundle_id,
        version~,
        arch=target_arch,
        binary_path=effective_binary,
        out_dir=spec.out_dir,
        icon_png=icon_opt,
        assets=pack_assets,
        min_os=spec.windows_min_os,
        winappsdk_root=spec.winappsdk_root,
        winappsdk_mode=spec.winappsdk_mode,
        winappsdk_profile=spec.winappsdk_profile,
        skip_manifest_embed=trailer_embedded,
      )
      let pack_out = match fmt {
        "" | "zip" | "windows-zip" =>
          @Pack.pack_windows_zip(win_spec) catch {
            err => raise HoltError("pack Windows zip: \{err}")
          }
        "msix" | "windows-msix" =>
          @Pack.pack_windows_msix(win_spec) catch {
            err => raise HoltError("pack Windows msix: \{err}")
          }
        _ => raise HoltError("unsupported Windows format '\{spec.format}'")
      }
      {
        artifact_path: pack_out.artifact_path,
        format: pack_out.format,
        sha256: pack_out.sha256,
        addon_sha256s,
        trailer_embedded,
      }
    }
    "android" => {
      if !fmt.is_empty() && fmt != "apk" && fmt != "android-apk" {
        raise HoltError("unsupported Android format '\{spec.format}'")
      }
      let android_spec = @Pack.AndroidPackSpec::new(
        app_name=spec.app_name,
        package_id=spec.bundle_id,
        lib_slug=slug,
        native_lib_path=effective_binary,
        out_dir=spec.out_dir,
        version_name=version,
        abi=target_arch,
        icon_png=icon_opt,
        assets_dir=Some(assets_dir),
      )
      let pack_out = @Pack.pack_android_apk(android_spec) catch {
        err => raise HoltError("pack Android apk: \{err}")
      }
      {
        artifact_path: pack_out.artifact_path,
        format: pack_out.format,
        sha256: pack_out.sha256,
        addon_sha256s,
        trailer_embedded,
      }
    }
    _ => raise HoltError("unsupported Holt target '\{spec.target}'")
  }
}

///|
/// Stage Holt payload (`boot.json` with `addon_sha256s`, `.jsbundle`, `.hbc.map`, `addons/*`),
/// optionally embed the 16 KiB-aligned `HOLTHBC1` trailer, package for `spec.target`,
/// and cross-platform sign Apple bundles via `@Sign.sign_apple`.
pub fn inject_shell(
  spec : ShellInjectSpec,
) -> ShellInjectResult raise HoltError {
  let slug = if spec.slug.trim().is_empty() {
    sanitize_slug(spec.app_name)
  } else {
    sanitize_slug(spec.slug)
  }
  let stage_dir = join_path(spec.out_dir, ".holt_inject_stage_\{slug}")
  defer (@CoreFfi.fs_remove_all(stage_dir) catch { _ => () })
  inject_shell_inner(spec, stage_dir)
}
