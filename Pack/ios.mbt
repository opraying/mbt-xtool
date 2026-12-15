///|
#derive(Debug)
pub(all) struct IosPackSpec {
  app_name : String
  exec_name : String
  bundle_id : String
  version : String
  build_number : String
  min_ios_version : String
  binary_path : String
  out_dir : String
  devices : Array[String]
  orientations : Array[String]
  scene_delegate : String
  multiple_scenes : Bool
  is_simulator : Bool
  usage_descriptions : Map[String, String]
  extra_plist_keys : Map[String, String]
  plist_overrides : Map[String, @Plist.PlistValue]
  icon_png : String?
  prebuilt_assets_car : String?
  mobileprovision_path : String?
  codesign_identity : String?
  entitlements_plist : String?
  hardened_runtime : Bool
  skip_codesign : Bool
  assets : Array[(String, String)]
}

///|
pub fn IosPackSpec::new(
  app_name~ : String,
  bundle_id~ : String,
  version~ : String,
  binary_path~ : String,
  out_dir~ : String,
  exec_name~ : String = "",
  build_number~ : String = "1",
  min_ios_version~ : String = "16.0",
  devices~ : Array[String] = ["iphone", "ipad"],
  orientations~ : Array[String] = [
    "portrait", "landscape_left", "landscape_right",
  ],
  scene_delegate~ : String = "",
  multiple_scenes~ : Bool = false,
  is_simulator~ : Bool = false,
  usage_descriptions~ : Map[String, String] = Map([]),
  extra_plist_keys~ : Map[String, String] = Map([]),
  plist_overrides~ : Map[String, @Plist.PlistValue] = Map([]),
  icon_png~ : String? = None,
  prebuilt_assets_car~ : String? = None,
  mobileprovision_path~ : String? = None,
  codesign_identity~ : String? = None,
  entitlements_plist~ : String? = None,
  hardened_runtime~ : Bool = false,
  skip_codesign~ : Bool = false,
  assets~ : Array[(String, String)] = [],
) -> IosPackSpec {
  let resolved_exec = if exec_name.is_empty() { app_name } else { exec_name }
  {
    app_name,
    exec_name: resolved_exec,
    bundle_id,
    version,
    build_number,
    min_ios_version,
    binary_path,
    out_dir,
    devices,
    orientations,
    scene_delegate,
    multiple_scenes,
    is_simulator,
    usage_descriptions,
    extra_plist_keys,
    plist_overrides,
    icon_png,
    prebuilt_assets_car,
    mobileprovision_path,
    codesign_identity,
    entitlements_plist,
    hardened_runtime,
    skip_codesign,
    assets,
  }
}

///|
fn ios_path_basename(path : String) -> String {
  let mut last = path
  for part in path.split("/") {
    let seg = part.to_owned()
    if !seg.is_empty() {
      last = seg
    }
  }
  last
}

///|
fn resolve_ios_device_families(devices : Array[String]) -> Array[Int32] {
  let out : Array[Int32] = []
  for raw in devices {
    let d = raw.trim().to_owned().to_lower()
    let code : Int32? = match d {
      "iphone" | "phone" | "1" => Some(1)
      "ipad" | "tablet" | "2" => Some(2)
      _ => None
    }
    if code is Some(c) && !out.contains(c) {
      out.push(c)
    }
  }
  if out.is_empty() {
    [1, 2]
  } else {
    out
  }
}

///|
fn resolve_ios_orientations(orientations : Array[String]) -> Array[String] {
  let out : Array[String] = []
  for raw in orientations {
    let o = raw.trim().to_owned()
    if o.is_empty() {
      continue
    }
    let mapped = match o.to_lower().replace_all(old="-", new="_") {
      "portrait" => "UIInterfaceOrientationPortrait"
      "portrait_upside_down" | "upside_down" =>
        "UIInterfaceOrientationPortraitUpsideDown"
      "landscape_left" => "UIInterfaceOrientationLandscapeLeft"
      "landscape_right" => "UIInterfaceOrientationLandscapeRight"
      _ => o
    }
    if !out.contains(mapped) {
      out.push(mapped)
    }
  }
  if out.is_empty() {
    [
      "UIInterfaceOrientationPortrait", "UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight",
    ]
  } else {
    out
  }
}

///|
pub fn build_ios_info_plist_dict(
  spec : IosPackSpec,
  icon_files : Array[String],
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
  let min_ver = if spec.min_ios_version.is_empty() {
    "16.0"
  } else {
    spec.min_ios_version
  }
  let families = resolve_ios_device_families(spec.devices)
  let fam_vals : Array[@Plist.PlistValue] = families.map(fn(f) {
    @Plist.PlistValue::PInt(f.to_int64())
  })
  let orient_vals : Array[@Plist.PlistValue] = resolve_ios_orientations(
    spec.orientations,
  ).map(fn(o) { @Plist.PlistValue::PString(o) })
  let supported_platform = if spec.is_simulator {
    "iPhoneSimulator"
  } else {
    "iPhoneOS"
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
    "CFBundleSupportedPlatforms": PArray([PString(supported_platform)]),
    "CFBundleVersion": PString(build_ver),
    "ITSAppUsesNonExemptEncryption": PBool(false),
    "LSRequiresIPhoneOS": PBool(true),
    "MinimumOSVersion": PString(min_ver),
    "UIDeviceFamily": PArray(fam_vals),
    "UILaunchScreen": PDict(Map([])),
    "UIRequiredDeviceCapabilities": PArray([PString("arm64")]),
    "UISupportedInterfaceOrientations": PArray(orient_vals),
  }
  if families.contains(2) {
    base["UISupportedInterfaceOrientations~ipad"] = PArray([
      PString("UIInterfaceOrientationPortrait"),
      PString("UIInterfaceOrientationPortraitUpsideDown"),
      PString("UIInterfaceOrientationLandscapeLeft"),
      PString("UIInterfaceOrientationLandscapeRight"),
    ])
  }
  let sd = spec.scene_delegate.trim().to_owned()
  if !sd.is_empty() {
    base["UIApplicationSceneManifest"] = PDict({
      "UIApplicationSupportsMultipleScenes": PBool(spec.multiple_scenes),
      "UISceneConfigurations": PDict({
        "UIWindowSceneSessionRoleApplication": PArray([
          PDict({
            "UISceneConfigurationName": PString("Default Configuration"),
            "UISceneDelegateClassName": PString(sd),
          }),
        ]),
      }),
    })
  }
  if !icon_files.is_empty() {
    let icon_names : Array[@Plist.PlistValue] = []
    for f in icon_files {
      let base_name = ios_path_basename(f)
      if !base_name.is_empty() {
        icon_names.push(PString(base_name))
      }
    }
    if !icon_names.is_empty() {
      base["CFBundleIcons"] = PDict({
        "CFBundlePrimaryIcon": PDict({ "CFBundleIconFiles": PArray(icon_names) }),
      })
    }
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
pub fn render_ios_info_plist(
  spec : IosPackSpec,
  icon_files : Array[String],
) -> String {
  @Plist.render_plist_dict(build_ios_info_plist_dict(spec, icon_files))
}

///|
pub fn pack_ios_app(spec : IosPackSpec) -> PackOutput raise PackError {
  if spec.app_name.is_empty() {
    raise PackError("iOS app_name must not be empty")
  }
  if spec.bundle_id.is_empty() {
    raise PackError("iOS bundle_id must not be empty")
  }
  if spec.out_dir.is_empty() {
    raise PackError("iOS out_dir must not be empty")
  }
  let bin_exists = @CoreFfi.fs_is_file(spec.binary_path) catch {
    err => raise PackError("check binary '\{spec.binary_path}': \{err}")
  }
  let app_name = validate_filename_segment(spec.app_name, "iOS app_name")
  if !bin_exists {
    raise PackError("iOS binary not found: '\{spec.binary_path}'")
  }

  let raw_exec = if spec.exec_name.is_empty() {
    app_name
  } else {
    spec.exec_name
  }
  let exec_name = validate_filename_segment(raw_exec, "iOS exec_name")
  let app_dir = join_path(spec.out_dir, "\{app_name}.app")
  @CoreFfi.fs_remove_all(app_dir) catch {
    err => raise PackError("clean '\{app_dir}': \{err}")
  }
  @CoreFfi.fs_mkdir_all(app_dir) catch {
    err => raise PackError("mkdir '\{app_dir}': \{err}")
  }

  let exe_dst = join_path(app_dir, exec_name)
  @CoreFfi.fs_copy_file(spec.binary_path, exe_dst, mode=493) catch {
    err => raise PackError("copy binary to '\{exe_dst}': \{err}")
  }

  let pkg_info_path = join_path(app_dir, "PkgInfo")
  @CoreFfi.fs_write_text(pkg_info_path, "APPL????", mode=420) catch {
    err => raise PackError("write PkgInfo: \{err}")
  }

  let extra_files : Array[String] = [exe_dst, pkg_info_path]

  if spec.mobileprovision_path is Some(mp) && !mp.is_empty() {
    let mp_exists = @CoreFfi.fs_is_file(mp) catch { _ => false }
    if !mp_exists {
      raise PackError("iOS mobileprovision not found: '\{mp}'")
    }
    let mp_bytes = @CoreFfi.fs_read_bytes(mp) catch {
      err => raise PackError("read iOS mobileprovision '\{mp}': \{err}")
    }
    let prof = @Plist.parse_mobileprovision(mp_bytes) catch {
      err => raise PackError("invalid iOS mobileprovision '\{mp}': \{err}")
    }
    if !prof.matches_bundle_id(spec.bundle_id) {
      raise PackError(
        "iOS provisioning profile '\{prof.name}' (pattern '\{prof.app_id_pattern}') does not match bundle_id '\{spec.bundle_id}'",
      )
    }
    let mp_dst = join_path(app_dir, "embedded.mobileprovision")
    @CoreFfi.fs_copy_file(mp, mp_dst, mode=420) catch {
      err => raise PackError("copy mobileprovision: \{err}")
    }
    extra_files.push(mp_dst)
  }

  if spec.prebuilt_assets_car is Some(ac) && !ac.is_empty() {
    let ac_exists = @CoreFfi.fs_is_file(ac) catch { _ => false }
    if !ac_exists {
      raise PackError("iOS Assets.car not found: '\{ac}'")
    }
    let ac_dst = join_path(app_dir, "Assets.car")
    @CoreFfi.fs_copy_file(ac, ac_dst, mode=420) catch {
      err => raise PackError("copy Assets.car: \{err}")
    }
    extra_files.push(ac_dst)
  }

  let icon_basenames : Array[String] = []
  if spec.icon_png is Some(png) && !png.is_empty() {
    let generated = generate_icons(
      IconGenerateSpec::new(src_png=png, ios_icon_dir=Some(app_dir)),
    )
    for f in generated {
      extra_files.push(f)
      icon_basenames.push(ios_path_basename(f))
    }
  }

  let info_plist_path = join_path(app_dir, "Info.plist")
  @CoreFfi.fs_write_text(
    info_plist_path,
    render_ios_info_plist(spec, icon_basenames),
    mode=420,
  ) catch {
    err => raise PackError("write Info.plist: \{err}")
  }
  extra_files.push(info_plist_path)

  for pair in spec.assets {
    let (src, raw_rel) = pair
    let rel = validate_rel_path(raw_rel)
    let dst = join_path(app_dir, rel)
    let copied = copy_tree(src, dst)
    for p in copied {
      extra_files.push(p)
    }
  }

  if !spec.skip_codesign {
    if !is_windows_host() &&
      (@CoreFfi.fs_is_file("/usr/bin/xattr") catch { _ => false }) {
      try run_checked("/usr/bin/xattr", ["-cr", app_dir]) |> ignore catch {
        _ => ()
      }
    }
    let identity = match spec.codesign_identity {
      Some(id) if !id.is_empty() => id
      _ => "-"
    }
    // Inside-out signing: sign nested Frameworks/PlugIns before outer iOS .app
    for sub_dir_rel in ["Frameworks", "PlugIns"] {
      let sub_dir = join_path(app_dir, sub_dir_rel)
      if (@CoreFfi.fs_is_dir(sub_dir) catch { _ => false }) {
        let items = @CoreFfi.fs_list_dir(sub_dir) catch { _ => [] }
        items.sort()
        for item in items {
          let item_path = join_path(sub_dir, item)
          if identity == "-" || identity == "adhoc" {
            let sub_spec = Json::object({
              "path": Json::string(item_path),
              "identity": Json::string("adhoc"),
            })
            let _ = @CoreFfi.apple_sign(sub_spec.stringify()) catch { _ => "" }
          } else if !is_windows_host() &&
            (@CoreFfi.fs_is_file("/usr/bin/codesign") catch { _ => false }) {
            run_checked("/usr/bin/codesign", [
              "--force", "--sign", identity, item_path,
            ])
            |> ignore
          }
        }
      }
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
        "iOS Keychain signing identity '\{identity}' requires a macOS host; pass ad-hoc identity '-' or use `mx sign --p12/--cert-pem`",
      )
    }
  }

  let sha256 = @CoreFfi.sha256_file(exe_dst) catch {
    err => raise PackError("sha256 '\{exe_dst}': \{err}")
  }
  { artifact_path: app_dir, format: "ios-app", sha256, extra_files, }
}

///|
pub fn pack_ios_ipa(spec : IosPackSpec) -> PackOutput raise PackError {
  if spec.out_dir.is_empty() {
    raise PackError("iOS out_dir must not be empty")
  }
  let slug = sanitize_slug(spec.app_name)
  let stage_dir = join_path(spec.out_dir, ".ipa_stage_\{slug}")
  @CoreFfi.fs_remove_all(stage_dir) catch {
    err => raise PackError("clean '\{stage_dir}': \{err}")
  }
  let staged_spec : IosPackSpec = { ..spec, out_dir: stage_dir, }
  let app_out = pack_ios_app(staged_spec)

  let exec_name = if spec.exec_name.is_empty() {
    spec.app_name
  } else {
    spec.exec_name
  }
  let payload_prefix = "Payload/\{spec.app_name}.app"
  let exec_archive_path = join_path(payload_prefix, exec_name)
  let collected : Array[(String, String)] = []
  collect_dir_files(app_out.artifact_path, payload_prefix, collected)
  collected.sort_by(fn(a, b) { lex_compare(a.1, b.1) })

  let entries : Array[Json] = []
  for item in collected {
    let (src_path, archive_path) = item
    let mode = if archive_path == exec_archive_path { 493.0 } else { 420.0 }
    entries.push(
      Json::object({
        "archive_path": Json::string(archive_path),
        "src_path": Json::string(src_path),
        "mode": Json::number(mode),
      }),
    )
  }

  let ipa_path = join_path(spec.out_dir, "\{slug}.ipa")
  let zip_spec = Json::object({
    "out_path": Json::string(ipa_path),
    "entries": Json::array(entries),
  })
  let out_path = @CoreFfi.zip_pack(zip_spec.stringify()) catch {
    err => raise PackError("zip_pack IPA: \{err}")
  }
  @CoreFfi.fs_remove_all(stage_dir) catch {
    _ => ()
  }
  let sha256 = @CoreFfi.sha256_file(out_path) catch {
    err => raise PackError("sha256 '\{out_path}': \{err}")
  }
  { artifact_path: out_path, format: "ios-ipa", sha256, extra_files: [], }
}
