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
  assets : Array[(String, String)]
  usage_descriptions : Map[String, String]
  extra_plist_keys : Map[String, String]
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
  assets~ : Array[(String, String)] = [],
  usage_descriptions~ : Map[String, String] = Map([]),
  extra_plist_keys~ : Map[String, String] = Map([]),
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
    assets,
    usage_descriptions,
    extra_plist_keys,
    icon_file,
    icon_png,
    codesign_identity,
    entitlements_plist,
    hardened_runtime,
    skip_codesign,
  }
}

///|
fn write_plist_kv(buf : StringBuilder, key : String, val : String) -> Unit {
  buf.write_string("  <key>")
  buf.write_string(xml_escape(key))
  buf.write_string("</key>\n  <string>")
  buf.write_string(xml_escape(val))
  buf.write_string("</string>\n")
}

///|
pub fn render_macos_info_plist(spec : MacosPackSpec) -> String {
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
  let buf = StringBuilder()
  buf.write_string(
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\">\n<dict>\n",
  )
  write_plist_kv(buf, "CFBundleDevelopmentRegion", "en")
  write_plist_kv(buf, "CFBundleExecutable", exec_name)
  write_plist_kv(buf, "CFBundleIdentifier", spec.bundle_id)
  write_plist_kv(buf, "CFBundleInfoDictionaryVersion", "6.0")
  write_plist_kv(buf, "CFBundleName", spec.app_name)
  write_plist_kv(buf, "CFBundlePackageType", "APPL")
  write_plist_kv(buf, "CFBundleShortVersionString", spec.version)
  write_plist_kv(buf, "CFBundleVersion", build_ver)
  write_plist_kv(buf, "LSMinimumSystemVersion", min_ver)
  buf.write_string("  <key>NSHighResolutionCapable</key>\n  <true/>\n")
  if spec.icon_file is Some(icon) && !icon.is_empty() {
    write_plist_kv(buf, "CFBundleIconFile", icon)
  }
  let usage_keys = sort_strings(spec.usage_descriptions.keys().collect())
  for k in usage_keys {
    if spec.usage_descriptions.get(k) is Some(v) {
      write_plist_kv(buf, k, v)
    }
  }
  let extra_keys = sort_strings(spec.extra_plist_keys.keys().collect())
  for k in extra_keys {
    if spec.extra_plist_keys.get(k) is Some(v) {
      write_plist_kv(buf, k, v)
    }
  }
  buf.write_string("</dict>\n</plist>\n")
  buf.to_string()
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
    generate_icons(IconGenerateSpec::new(src_png=png, icns_path=Some(icns_dst)))
    |> ignore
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
    let identity = match spec.codesign_identity {
      Some(id) if !id.is_empty() => id
      _ => "-"
    }
    if identity == "-" || identity == "adhoc" {
      let sign_fields : Map[String, Json] = {
        "path": Json::string(app_dir),
        "identity": Json::string("adhoc"),
        "identifier": Json::string(spec.bundle_id),
        "hardened_runtime": Json::boolean(spec.hardened_runtime),
      }
      if spec.entitlements_plist is Some(ep) && !ep.is_empty() {
        sign_fields["entitlements_path"] = Json::string(ep)
      }
      let sign_spec = Json::object(sign_fields)
      let _ = @CoreFfi.apple_sign(sign_spec.stringify()) catch {
        err => raise PackError("apple_sign '\{app_dir}': \{err}")
      }
    } else if !is_windows_host() &&
      (@CoreFfi.fs_is_file("/usr/bin/codesign") catch { _ => false }) {
      let cs_args : Array[String] = ["--force", "--sign", identity]
      if spec.hardened_runtime {
        cs_args.push("--options")
        cs_args.push("runtime")
      }
      if spec.entitlements_plist is Some(ep) && !ep.is_empty() {
        cs_args.push("--entitlements")
        cs_args.push(ep)
      }
      cs_args.push(app_dir)
      run_checked("/usr/bin/codesign", cs_args) |> ignore
    } else {
      raise PackError(
        "macOS Keychain signing identity '\{identity}' requires a macOS host; pass ad-hoc identity '-' or use `mbt-xtool sign --p12/--cert-pem`",
      )
    }
  }

  let sha256 = @CoreFfi.sha256_file(exe_dst) catch {
    err => raise PackError("sha256 '\{exe_dst}': \{err}")
  }
  { artifact_path: app_dir, format: "macos-app", sha256, extra_files, }
}
