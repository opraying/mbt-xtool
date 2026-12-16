///|
#derive(Debug)
pub(all) struct MacosPackSpec {
  app_name : String
  exec_name : String
  bundle_id : String
  version : String
  build_number : String
  min_macos_version : String
  binary_path : String
  out_dir : String
  copyright : String
  assets : Array[(String, String)]
  usage_descriptions : Map[String, String]
  extra_plist_keys : Map[String, String]
  plist_overrides : Map[String, @Plist.PlistValue]
  icon_file : String?
  icon_png : String?
  codesign_identity : String?
  entitlements_plist : String?
  hardened_runtime : Bool
  skip_codesign : Bool
}

///|
pub fn MacosPackSpec::new(
  app_name~ : String,
  bundle_id~ : String,
  version~ : String,
  binary_path~ : String,
  out_dir~ : String,
  exec_name~ : String = "",
  build_number~ : String = "1",
  min_macos_version~ : String = "14.0",
  copyright~ : String = "",
  assets~ : Array[(String, String)] = [],
  usage_descriptions~ : Map[String, String] = Map([]),
  extra_plist_keys~ : Map[String, String] = Map([]),
  plist_overrides~ : Map[String, @Plist.PlistValue] = Map([]),
  icon_file~ : String? = None,
  icon_png~ : String? = None,
  codesign_identity~ : String? = None,
  entitlements_plist~ : String? = None,
  hardened_runtime~ : Bool = false,
  skip_codesign~ : Bool = false,
) -> MacosPackSpec {
  let resolved_exec = if exec_name.is_empty() { app_name } else { exec_name }
  {
    app_name,
    exec_name: resolved_exec,
    bundle_id,
    version,
    build_number,
    min_macos_version,
    binary_path,
    out_dir,
    copyright,
    assets,
    usage_descriptions,
    extra_plist_keys,
    plist_overrides,
    icon_file,
    icon_png,
    codesign_identity,
    entitlements_plist,
    hardened_runtime,
    skip_codesign,
  }
}

///|
pub fn build_macos_info_plist_dict(
  spec : MacosPackSpec,
) -> Map[String, @Plist.PlistValue] {
  let exec_name = if spec.exec_name.is_empty() {
    spec.app_name
  } else {
    spec.exec_name
  }
  let build_ver = if spec.build_number.is_empty() {
    "1"
  } else {
    spec.build_number
  }
  let min_ver = if spec.min_macos_version.is_empty() {
    "14.0"
  } else {
    spec.min_macos_version
  }
  let base : Map[String, @Plist.PlistValue] = {
    "CFBundleDevelopmentRegion": PString("en"),
    "CFBundleDisplayName": PString(spec.app_name),
    "CFBundleExecutable": PString(exec_name),
    "CFBundleIdentifier": PString(spec.bundle_id),
    "CFBundleInfoDictionaryVersion": PString("6.0"),
    "CFBundleName": PString(spec.app_name),
    "CFBundlePackageType": PString("APPL"),
    "CFBundleShortVersionString": PString(spec.version),
    "CFBundleVersion": PString(build_ver),
    "LSMinimumSystemVersion": PString(min_ver),
    "NSHighResolutionCapable": PBool(true),
    "NSPrincipalClass": PString("NSApplication"),
    "NSSupportsAutomaticGraphicsSwitching": PBool(true),
  }
  if !spec.copyright.trim().is_empty() {
    base["NSHumanReadableCopyright"] = PString(spec.copyright.trim().to_owned())
  }
  if spec.icon_file is Some(icon) && !icon.is_empty() {
    base["CFBundleIconFile"] = PString(icon)
  }
  for k, v in spec.usage_descriptions {
    base[k] = PString(v)
  }
  for k, v in spec.extra_plist_keys {
    base[k] = PString(v)
  }
  @Plist.merge_plist_dict(base, spec.plist_overrides)
}

///|
pub fn render_macos_info_plist(spec : MacosPackSpec) -> String {
  @Plist.render_plist_dict(build_macos_info_plist_dict(spec))
}

///|
pub fn pack_macos_app(spec : MacosPackSpec) -> PackOutput raise PackError {
  let app_name = validate_filename_segment(spec.app_name, "macOS app_name")
  if spec.bundle_id.is_empty() {
    raise PackError("macOS bundle_id must not be empty")
  }
  let bin_exists = @CoreFfi.fs_is_file(spec.binary_path) catch {
    err => raise PackError("check binary '\{spec.binary_path}': \{err}")
  }
  if !bin_exists {
    raise PackError("macOS binary not found: '\{spec.binary_path}'")
  }
  let raw_exec = if spec.exec_name.is_empty() {
    app_name
  } else {
    spec.exec_name
  }
  let exec_name = validate_filename_segment(raw_exec, "macOS exec_name")
  let app_dir = join_path(spec.out_dir, "\{app_name}.app")
  let contents_dir = join_path(app_dir, "Contents")
  let macos_dir = join_path(contents_dir, "MacOS")
  let resources_dir = join_path(contents_dir, "Resources")

  @CoreFfi.fs_remove_all(app_dir) catch {
    err => raise PackError("clean '\{app_dir}': \{err}")
  }
  @CoreFfi.fs_mkdir_all(macos_dir) catch {
    err => raise PackError("mkdir '\{macos_dir}': \{err}")
  }
  @CoreFfi.fs_mkdir_all(resources_dir) catch {
    err => raise PackError("mkdir '\{resources_dir}': \{err}")
  }

  let exe_dst = join_path(macos_dir, exec_name)
  @CoreFfi.fs_copy_file(spec.binary_path, exe_dst, mode=493) catch {
    err => raise PackError("copy binary to '\{exe_dst}': \{err}")
  }

  let extra_files : Array[String] = []
  let has_explicit_icon = spec.icon_file is Some(f) && !f.is_empty()
  let effective_spec : MacosPackSpec = if !has_explicit_icon &&
    spec.icon_png is Some(png) &&
    !png.is_empty() {
    let slug = sanitize_slug(spec.app_name)
    let icns_name = "\{slug}.icns"
    let icns_dst = join_path(resources_dir, icns_name)
    let mut used_cache = false
    let png_sha = @CoreFfi.sha256_file(png) catch { _ => "" }
    if !png_sha.is_empty() {
      let cache_base = match @env.get_env_var("XDG_CACHE_HOME") {
        Some(v) if !v.is_empty() => join_path(v, "mbt/xtool/icons")
        _ =>
          match @env.get_env_var("HOME") {
            Some(h) if !h.is_empty() => join_path(h, ".cache/mbt/xtool/icons")
            _ => ""
          }
      }
      if !cache_base.is_empty() {
        let cached_icns = join_path(cache_base, "\{png_sha}.icns")
        if (@CoreFfi.fs_is_file(cached_icns) catch { _ => false }) {
          if (Ok(@CoreFfi.fs_copy_file(cached_icns, icns_dst, mode=420)) catch {
              _ => Err(())
            })
            is Ok(_) {
            used_cache = true
          }
        } else {
          let _ = @CoreFfi.fs_mkdir_all(cache_base) catch { _ => () }
          generate_icons(
            IconGenerateSpec::new(src_png=png, icns_path=Some(icns_dst)),
          )
          |> ignore
          let cache_tmp = "\{cached_icns}.tmp.\{@CoreFfi.unique_token()}"
          if (Ok(@CoreFfi.fs_copy_file(icns_dst, cache_tmp, mode=420)) catch {
              _ => Err(())
            })
            is Ok(_) {
            let _ = @CoreFfi.fs_rename(cache_tmp, cached_icns) catch {
              _ => {
                let _ = @CoreFfi.fs_remove_all(cache_tmp) catch { _ => () }
              }
            }
          }
          used_cache = true
        }
      }
    }
    if !used_cache {
      generate_icons(
        IconGenerateSpec::new(src_png=png, icns_path=Some(icns_dst)),
      )
      |> ignore
    }
    extra_files.push(icns_dst)
    { ..spec, icon_file: Some(icns_name), }
  } else {
    spec
  }

  let info_plist_path = join_path(contents_dir, "Info.plist")
  @CoreFfi.fs_write_text(
    info_plist_path,
    render_macos_info_plist(effective_spec),
    mode=420,
  ) catch {
    err => raise PackError("write Info.plist: \{err}")
  }

  let pkg_info_path = join_path(contents_dir, "PkgInfo")
  @CoreFfi.fs_write_text(pkg_info_path, "APPL????", mode=420) catch {
    err => raise PackError("write PkgInfo: \{err}")
  }

  extra_files.push(info_plist_path)
  extra_files.push(pkg_info_path)
  extra_files.push(exe_dst)
  for pair in spec.assets {
    let (src, raw_rel) = pair
    let rel = validate_rel_path(raw_rel)
    let dst = join_path(resources_dir, rel)
    let copied = copy_tree(src, dst)
    for p in copied {
      extra_files.push(p)
    }
  }

  if !spec.skip_codesign {
    sign_macos_bundle(
      app_dir,
      bundle_id=spec.bundle_id,
      codesign_identity=spec.codesign_identity,
      entitlements_plist=spec.entitlements_plist,
      hardened_runtime=spec.hardened_runtime,
    )
  }

  let sha256 = @CoreFfi.sha256_file(exe_dst) catch {
    err => raise PackError("sha256 '\{exe_dst}': \{err}")
  }
  { artifact_path: app_dir, format: "macos-app", sha256, extra_files, }
}

///|
fn is_apple_nested_bundle_name(name : String) -> Bool {
  let low = name.to_lower()
  low.has_suffix(".framework") ||
  low.has_suffix(".app") ||
  low.has_suffix(".appex") ||
  low.has_suffix(".xpc") ||
  low.has_suffix(".bundle") ||
  low.has_suffix(".plugin") ||
  low.has_suffix(".kext") ||
  low.has_suffix(".qlgenerator")
}

///|
fn macos_env_non_empty(key : String) -> String? {
  match @env.get_env_var(key) {
    Some(v) if !v.trim().is_empty() => Some(v.trim().to_owned())
    _ => None
  }
}

///|
fn build_cross_apple_sign_fields(
  target_path : String,
  identity : String,
  identifier~ : String? = None,
  entitlements_plist~ : String? = None,
  hardened_runtime~ : Bool = false,
) -> Map[String, Json]? {
  if identity == "-" || identity == "adhoc" {
    let fields : Map[String, Json] = {
      "path": Json::string(target_path),
      "identity": Json::string("adhoc"),
      "hardened_runtime": Json::boolean(hardened_runtime),
    }
    if identifier is Some(id) && !id.is_empty() {
      fields["identifier"] = Json::string(id)
    }
    if entitlements_plist is Some(ep) && !ep.is_empty() {
      fields["entitlements_path"] = Json::string(ep)
    }
    return Some(fields)
  }
  let can_use_macos_codesign = !is_windows_host() &&
    identity != "p12" &&
    identity != "pem" &&
    (@CoreFfi.fs_is_file("/usr/bin/codesign") catch { _ => false })
  if can_use_macos_codesign {
    return None
  }
  if macos_env_non_empty("MX_APPLE_P12") is Some(p12) {
    let fields : Map[String, Json] = {
      "path": Json::string(target_path),
      "identity": Json::string("p12"),
      "p12_path": Json::string(p12),
      "hardened_runtime": Json::boolean(hardened_runtime),
    }
    if @env.get_env_var("MX_APPLE_P12_PASSWORD") is Some(pw) {
      fields["p12_password"] = Json::string(pw)
    }
    if identifier is Some(id) && !id.is_empty() {
      fields["identifier"] = Json::string(id)
    }
    if entitlements_plist is Some(ep) && !ep.is_empty() {
      fields["entitlements_path"] = Json::string(ep)
    }
    return Some(fields)
  }
  if macos_env_non_empty("MX_APPLE_CERT_PEM") is Some(cpem) &&
    macos_env_non_empty("MX_APPLE_KEY_PEM") is Some(kpem) {
    let fields : Map[String, Json] = {
      "path": Json::string(target_path),
      "identity": Json::string("pem"),
      "cert_pem_path": Json::string(cpem),
      "key_pem_path": Json::string(kpem),
      "hardened_runtime": Json::boolean(hardened_runtime),
    }
    if identifier is Some(id) && !id.is_empty() {
      fields["identifier"] = Json::string(id)
    }
    if entitlements_plist is Some(ep) && !ep.is_empty() {
      fields["entitlements_path"] = Json::string(ep)
    }
    return Some(fields)
  }
  None
}

///|
fn sign_single_apple_item(
  item_path : String,
  identity : String,
  hardened_runtime : Bool,
) -> Unit raise PackError {
  if identity == "-" || identity == "adhoc" {
    let sub_spec = Json::object({
      "path": Json::string(item_path),
      "identity": Json::string("adhoc"),
      "hardened_runtime": Json::boolean(hardened_runtime),
    })
    let _ = @CoreFfi.apple_sign(sub_spec.stringify()) catch { _ => "" }
  } else if build_cross_apple_sign_fields(
      item_path,
      identity,
      hardened_runtime~,
    )
    is Some(fields) {
    let _ = @CoreFfi.apple_sign(Json::object(fields).stringify()) catch {
      err => raise PackError("apple_sign '\{item_path}': \{err}")
    }
  } else if !is_windows_host() &&
    (@CoreFfi.fs_is_file("/usr/bin/codesign") catch { _ => false }) {
    let sub_args : Array[String] = [
      "--force", "--timestamp", "--sign", identity,
    ]
    if hardened_runtime {
      sub_args.push("--options")
      sub_args.push("runtime")
    }
    sub_args.push(item_path)
    run_checked("/usr/bin/codesign", sub_args) |> ignore
  }
}

///|
/// Deepest-first inside-out Apple bundle & Mach-O signing walker.
/// Skips symlinks and non-code assets (e.g. `.DS_Store`, `.plist`, `.png`) so
/// real Keychain Developer ID signing succeeds on nested `.framework`/`.appex` trees.
fn sign_nested_apple_tree(
  dir : String,
  identity : String,
  hardened_runtime : Bool,
  depth : Int32,
) -> Unit raise PackError {
  if depth > 12 ||
    (@CoreFfi.fs_is_symlink(dir) catch { _ => true }) ||
    !(@CoreFfi.fs_is_dir(dir) catch { _ => false }) {
    return
  }
  let items = @CoreFfi.fs_list_dir(dir) catch { _ => return }
  items.sort()
  for item in items {
    let item_path = join_path(dir, item)
    if (@CoreFfi.fs_is_symlink(item_path) catch { _ => true }) {
      continue
    }
    if (@CoreFfi.fs_is_dir(item_path) catch { _ => false }) {
      if is_apple_nested_bundle_name(item) {
        // Sign inner subcomponents first (e.g. Versions/A/Helpers, Contents/Frameworks)
        sign_nested_apple_tree(item_path, identity, hardened_runtime, depth + 1)
        sign_single_apple_item(item_path, identity, hardened_runtime)
      } else {
        sign_nested_apple_tree(item_path, identity, hardened_runtime, depth + 1)
      }
    } else if @CoreFfi.is_macho_file(item_path) {
      sign_single_apple_item(item_path, identity, hardened_runtime)
    }
  }
}

///|
/// Strips extended attributes (`xattr -cr`), performs strict deepest-first inside-out
/// signing of nested `Frameworks`/`PlugIns`/`Helpers`/`XPCServices`/`Library`, and
/// signs the outer macOS `.app` bundle with optional entitlements, hardened runtime,
/// and Keychain/ad-hoc identity.
pub fn sign_macos_bundle(
  app_dir : String,
  bundle_id~ : String,
  codesign_identity~ : String? = None,
  entitlements_plist~ : String? = None,
  hardened_runtime~ : Bool = false,
) -> Unit raise PackError {
  if !is_windows_host() &&
    (@CoreFfi.fs_is_file("/usr/bin/xattr") catch { _ => false }) {
    try run_checked("/usr/bin/xattr", ["-cr", app_dir]) |> ignore catch {
      _ => ()
    }
  }
  let identity = match codesign_identity {
    Some(id) if !id.is_empty() => id
    _ => "-"
  }
  for
    sub_dir_rel in [
      "Contents/Frameworks", "Contents/PlugIns", "Contents/Helpers", "Contents/XPCServices",
      "Contents/Library/LoginItems", "Contents/Library/SystemExtensions",
    ] {
    sign_nested_apple_tree(
      join_path(app_dir, sub_dir_rel),
      identity,
      hardened_runtime,
      0,
    )
  }
  if build_cross_apple_sign_fields(
      app_dir,
      identity,
      identifier=Some(bundle_id),
      entitlements_plist~,
      hardened_runtime~,
    )
    is Some(sign_fields) {
    let sign_spec = Json::object(sign_fields)
    let _ = @CoreFfi.apple_sign(sign_spec.stringify()) catch {
      err => raise PackError("apple_sign '\{app_dir}': \{err}")
    }
  } else if !is_windows_host() &&
    identity != "p12" &&
    identity != "pem" &&
    (@CoreFfi.fs_is_file("/usr/bin/codesign") catch { _ => false }) {
    let cs_args : Array[String] = ["--force", "--timestamp", "--sign", identity]
    if hardened_runtime {
      cs_args.push("--options")
      cs_args.push("runtime")
    }
    if entitlements_plist is Some(ep) && !ep.is_empty() {
      cs_args.push("--entitlements")
      cs_args.push(ep)
    }
    cs_args.push(app_dir)
    run_checked("/usr/bin/codesign", cs_args) |> ignore
  } else {
    raise PackError(
      "macOS signing identity '\{identity}' requires a macOS Keychain host or MX_APPLE_P12 / MX_APPLE_CERT_PEM",
    )
  }
}
