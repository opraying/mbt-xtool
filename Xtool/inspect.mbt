///|
/// Unified cross-platform artifact and configuration inspector (`mx inspect`).
/// Inspects `.app` bundles, `.apk` archives (via pure-MoonBit AXML), XML and
/// binary `bplist00` property lists, `.desktop` files, XML manifests, and
/// native ELF / Mach-O binaries.

///|
/// Structured inspection summary returned by `inspect_artifact`.
#derive(Eq, Debug)
pub(all) struct InspectReport {
  path : String
  kind : String
  ok : Bool
  fields : Array[(String, String)]
  warnings : Array[String]
}

///|
/// Renders `InspectReport` in human-readable terminal format.
pub fn InspectReport::to_text(self : InspectReport) -> String {
  let sb = StringBuilder()
  let status = if self.ok { "ok" } else { "error" }
  sb.write_string("mx inspect [\{self.kind}] (\{status}): \{self.path}\n")
  for pair in self.fields {
    sb.write_string("  \{pair.0}: \{pair.1}\n")
  }
  for w in self.warnings {
    sb.write_string("  [WARN] \{w}\n")
  }
  sb.to_string()
}

///|
/// Serializes `InspectReport` as indented JSON.
pub fn InspectReport::to_json(self : InspectReport) -> String {
  let field_obj : Map[String, Json] = Map([])
  for pair in self.fields {
    field_obj[pair.0] = Json::string(pair.1)
  }
  let warns : Array[Json] = []
  for w in self.warnings {
    warns.push(Json::string(w))
  }
  Json::object({
    "path": Json::string(self.path),
    "kind": Json::string(self.kind),
    "ok": Json::boolean(self.ok),
    "fields": Json::object(field_obj),
    "warnings": Json::array(warns),
  }).stringify(indent=2)
}

///|
fn trim_trailing_slash(p : String) -> String {
  let mut s = p.trim().to_owned()
  while s.length() > 1 && (s.has_suffix("/") || s.has_suffix("\\")) {
    s = s.clamped_view(start=0, end=s.length() - 1).to_owned()
  }
  s
}

///|
fn make_unique_inspect_tmp(prefix : String) -> String {
  let base = match @env.get_env_var("TMPDIR") {
    Some(v) if !v.trim().is_empty() => v.trim().to_owned()
    _ =>
      match @env.get_env_var("TEMP") {
        Some(v) if !v.trim().is_empty() => v.trim().to_owned()
        _ =>
          match @env.get_env_var("TMP") {
            Some(v) if !v.trim().is_empty() => v.trim().to_owned()
            _ => "/tmp"
          }
      }
  }
  join_path(base, "\{prefix}-\{@CoreFfi.monotonic_ms()}")
}

///|
fn is_axml_bytes(data : Bytes) -> Bool {
  data.length() >= 8 &&
  data[0] == b'\x03' &&
  data[1] == b'\x00' &&
  data[2] == b'\x08' &&
  data[3] == b'\x00'
}

///|
fn plist_str_field(
  dict : Map[String, @Plist.PlistValue],
  key : String,
) -> String {
  match dict.get(key) {
    Some(PString(s)) => s
    Some(PInt(n)) => "\{n}"
    Some(PBool(b)) => if b { "true" } else { "false" }
    _ => ""
  }
}

///|
fn inspect_apple_bundle(path : String) -> InspectReport raise XtoolError {
  let mac_plist = join_path(path, "Contents/Info.plist")
  let ios_plist = join_path(path, "Info.plist")
  let is_macos = @CoreFfi.fs_is_file(mac_plist) catch { _ => false }
  let plist_path = if is_macos { mac_plist } else { ios_plist }
  if !(@CoreFfi.fs_is_file(plist_path) catch { _ => false }) {
    raise XtoolError("No Info.plist found inside bundle '\{path}'")
  }
  let raw = @CoreFfi.fs_read_bytes(plist_path) catch {
    err => raise XtoolError("read Info.plist '\{plist_path}': \{err}")
  }
  let fmt = match @Plist.detect_plist_format(raw) {
    Binary => "bplist00"
    Xml => "XML"
  }
  let dict = @Plist.parse_plist_dict_bytes(raw) catch {
    err => raise XtoolError("parse Info.plist '\{plist_path}': \{err}")
  }
  let fields : Array[(String, String)] = []
  let warnings : Array[String] = []
  fields.push(("layout", if is_macos { "macOS (.app)" } else { "iOS (.app)" }))
  fields.push(("plist_format", fmt))
  let bid = plist_str_field(dict, "CFBundleIdentifier")
  if !bid.is_empty() {
    fields.push(("bundle_id", bid))
  }
  let ver = plist_str_field(dict, "CFBundleShortVersionString")
  let build = plist_str_field(dict, "CFBundleVersion")
  if !ver.is_empty() {
    fields.push(
      ("version", if build.is_empty() { ver } else { "\{ver} (\{build})" }),
    )
  }
  let exec_name = plist_str_field(dict, "CFBundleExecutable")
  if !exec_name.is_empty() {
    fields.push(("executable", exec_name))
  } else {
    warnings.push("Info.plist is missing CFBundleExecutable")
  }
  let min_os = if is_macos {
    plist_str_field(dict, "LSMinimumSystemVersion")
  } else {
    plist_str_field(dict, "MinimumOSVersion")
  }
  if !min_os.is_empty() {
    fields.push(("min_os", min_os))
  }
  if !is_macos {
    if dict.contains("UIApplicationSceneManifest") {
      fields.push(("scene_manifest", "present"))
    } else {
      warnings.push("iOS Info.plist has no UIApplicationSceneManifest")
    }
  }
  if !exec_name.is_empty() {
    let bin_path = if is_macos {
      join_path(join_path(path, "Contents/MacOS"), exec_name)
    } else {
      join_path(path, exec_name)
    }
    if (@CoreFfi.fs_is_file(bin_path) catch { _ => false }) {
      match (Ok(@Sign.verify_apple(bin_path)) catch { _ => Err(()) }) {
        Ok(sig) => {
          if !sig.platform.is_empty() {
            fields.push(("macho_platform", sig.platform))
          }
          if !sig.minos.is_empty() {
            fields.push(("macho_minos", sig.minos))
          }
          fields.push(("signed", if sig.signed { "true" } else { "false" }))
          if !sig.identifier.is_empty() {
            fields.push(("signature_id", sig.identifier))
          }
        }
        Err(_) => ()
      }
    } else {
      warnings.push("Declared executable '\{bin_path}' does not exist")
    }
  }
  { path, kind: "apple-bundle", ok: true, fields, warnings, }
}

///|
fn inspect_apk_file(path : String) -> InspectReport raise XtoolError {
  let tmp_dir = make_unique_inspect_tmp("mx-inspect-apk")
  let _ = @CoreFfi.fs_remove_all(tmp_dir) catch { _ => () }
  @CoreFfi.fs_extract_zip(path, tmp_dir) catch {
    err => raise XtoolError("extract APK '\{path}': \{err}")
  }
  let manifest_path = join_path(tmp_dir, "AndroidManifest.xml")
  let arsc_path = join_path(tmp_dir, "resources.arsc")
  let axml_bytes = @CoreFfi.fs_read_bytes(manifest_path) catch {
    err => {
      let _ = @CoreFfi.fs_remove_all(tmp_dir) catch { _ => () }
      raise XtoolError("read AndroidManifest.xml from APK '\{path}': \{err}")
    }
  }
  let arsc_bytes : Bytes? = if (@CoreFfi.fs_is_file(arsc_path) catch {
      _ => false
    }) {
    Some(@CoreFfi.fs_read_bytes(arsc_path)) catch {
      _ => None
    }
  } else {
    None
  }
  let abis : Array[String] = []
  let lib_dir = join_path(tmp_dir, "lib")
  if (@CoreFfi.fs_is_dir(lib_dir) catch { _ => false }) {
    let entries = @CoreFfi.fs_list_dir(lib_dir) catch { _ => [] }
    entries.sort()
    for e in entries {
      if (@CoreFfi.fs_is_dir(join_path(lib_dir, e)) catch { _ => false }) {
        abis.push(e)
      }
    }
  }
  let _ = @CoreFfi.fs_remove_all(tmp_dir) catch { _ => () }

  let sum = @Axml.inspect_android_manifest(axml_bytes, arsc_bytes~) catch {
    err => raise XtoolError("decode binary AndroidManifest.xml: \{err}")
  }
  let fields : Array[(String, String)] = []
  let warnings : Array[String] = []
  fields.push(("package_id", sum.package_id))
  if !sum.version_name.is_empty() {
    let vc = match sum.version_code {
      Some(v) => " (\{v})"
      None => ""
    }
    fields.push(("version", "\{sum.version_name}\{vc}"))
  }
  if sum.min_sdk is Some(v) {
    fields.push(("min_sdk", "\{v}"))
  }
  if sum.target_sdk is Some(v) {
    fields.push(("target_sdk", "\{v}"))
  }
  fields.push(
    ("has_main_launcher", if sum.has_main_launcher { "true" } else { "false" }),
  )
  if !sum.has_main_launcher {
    warnings.push("No MAIN+LAUNCHER activity found in AndroidManifest.xml")
  }
  if sum.supports_rtl is Some(rtl) {
    fields.push(("supports_rtl", if rtl { "true" } else { "false" }))
  }
  if !sum.activities.is_empty() {
    fields.push(("activities", sum.activities.join(", ")))
  }
  if !sum.permissions.is_empty() {
    fields.push(("permissions", sum.permissions.join(", ")))
  }
  if !abis.is_empty() {
    fields.push(("native_abis", abis.join(", ")))
  }
  { path, kind: "apk", ok: true, fields, warnings, }
}

///|
fn inspect_plist_file(
  path : String,
  raw : Bytes,
) -> InspectReport raise XtoolError {
  let fmt = match @Plist.detect_plist_format(raw) {
    Binary => "bplist00"
    Xml => "XML"
  }
  let val = @Plist.parse_plist_bytes(raw) catch {
    err => raise XtoolError("parse \{fmt} plist '\{path}': \{err}")
  }
  let fields : Array[(String, String)] = []
  fields.push(("format", fmt))
  fields.push(("bytes", "\{raw.length()}"))
  match val {
    PDict(m) => {
      let keys : Array[String] = m.keys().collect()
      keys.sort()
      fields.push(("root", "dict (\{keys.length()} keys)"))
      if !keys.is_empty() {
        fields.push(("keys", keys.join(", ")))
      }
      let bid = plist_str_field(m, "CFBundleIdentifier")
      if !bid.is_empty() {
        fields.push(("CFBundleIdentifier", bid))
      }
      let exec = plist_str_field(m, "CFBundleExecutable")
      if !exec.is_empty() {
        fields.push(("CFBundleExecutable", exec))
      }
    }
    PArray(items) => fields.push(("root", "array (\{items.length()} items)"))
    PString(s) => fields.push(("root", "string ('\{s}')"))
    PInt(n) => fields.push(("root", "integer (\{n})"))
    PReal(r) => fields.push(("root", "real (\{r})"))
    PBool(b) => fields.push(("root", "bool (\{b})"))
    PDate(d) => fields.push(("root", "date (\{d})"))
    PData(d) => fields.push(("root", "data (\{d.length()} base64 chars)"))
  }
  { path, kind: "plist", ok: true, fields, warnings: [], }
}

///|
/// Inspects any supported bundle, package, config file, or native binary and
/// returns a structured `InspectReport`.
pub fn inspect_artifact(path : String) -> InspectReport raise XtoolError {
  let clean = trim_trailing_slash(path)
  if clean.is_empty() {
    raise XtoolError("inspect_artifact requires a non-empty path")
  }
  let is_dir = @CoreFfi.fs_is_dir(clean) catch { _ => false }
  if is_dir {
    if clean.has_suffix(".app") {
      return inspect_apple_bundle(clean)
    }
    raise XtoolError(
      "Directory '\{clean}' is not a recognized bundle (.app); pass a file or .app bundle",
    )
  }
  if !(@CoreFfi.fs_is_file(clean) catch { _ => false }) {
    raise XtoolError("Path not found: '\{clean}'")
  }
  let lower = clean.to_lower()
  if lower.has_suffix(".apk") {
    return inspect_apk_file(clean)
  }
  if lower.has_suffix(".aab") {
    let tmp_dir = make_unique_inspect_tmp("mx-inspect-aab")
    let _ = @CoreFfi.fs_remove_all(tmp_dir) catch { _ => () }
    @CoreFfi.fs_extract_zip(clean, tmp_dir) catch {
      err => raise XtoolError("extract AAB '\{clean}': \{err}")
    }
    let has_cfg = @CoreFfi.fs_is_file(join_path(tmp_dir, "BundleConfig.pb")) catch {
      _ => false
    }
    let has_native_pb = @CoreFfi.fs_is_file(
      join_path(tmp_dir, "base/native.pb"),
    ) catch {
      _ => false
    }
    let has_manifest = @CoreFfi.fs_is_file(
      join_path(tmp_dir, "base/manifest/AndroidManifest.xml"),
    ) catch {
      _ => false
    }
    let has_res_pb = @CoreFfi.fs_is_file(
      join_path(tmp_dir, "base/resources.pb"),
    ) catch {
      _ => false
    }
    let has_dex = @CoreFfi.fs_is_file(
      join_path(tmp_dir, "base/dex/classes.dex"),
    ) catch {
      _ => false
    }
    let abis : Array[String] = []
    let lib_dir = join_path(tmp_dir, "base/lib")
    if (@CoreFfi.fs_is_dir(lib_dir) catch { _ => false }) {
      let entries = @CoreFfi.fs_list_dir(lib_dir) catch { _ => [] }
      entries.sort()
      for e in entries {
        if (@CoreFfi.fs_is_dir(join_path(lib_dir, e)) catch { _ => false }) {
          abis.push(e)
        }
      }
    }
    let mut jar_signed = false
    let meta_inf = join_path(tmp_dir, "META-INF")
    if (@CoreFfi.fs_is_dir(meta_inf) catch { _ => false }) {
      let entries = @CoreFfi.fs_list_dir(meta_inf) catch { _ => [] }
      for e in entries {
        let u = e.to_upper()
        if u.has_suffix(".RSA") || u.has_suffix(".EC") || u.has_suffix(".DSA") {
          jar_signed = true
          break
        }
      }
    }
    let _ = @CoreFfi.fs_remove_all(tmp_dir) catch { _ => () }
    let warnings : Array[String] = []
    if !has_cfg {
      warnings.push("Missing BundleConfig.pb")
    }
    if !has_manifest {
      warnings.push("Missing base/manifest/AndroidManifest.xml")
    }
    if !jar_signed {
      warnings.push("AAB is unsigned (Google Play requires JAR signing)")
    }
    let fields : Array[(String, String)] = [
      ("bundle_config_pb", if has_cfg { "present" } else { "missing" }),
      ("native_pb", if has_native_pb { "present" } else { "missing" }),
      ("manifest_proto", if has_manifest { "present" } else { "missing" }),
      ("resources_pb", if has_res_pb { "present" } else { "missing" }),
      ("classes_dex", if has_dex { "present" } else { "missing" }),
      ("native_abis", abis.join(", ")),
      ("jar_signed", if jar_signed { "true" } else { "false" }),
    ]
    return {
      path: clean,
      kind: "aab",
      ok: has_cfg && has_manifest,
      fields,
      warnings,
    }
  }
  let raw = @CoreFfi.fs_read_bytes(clean) catch {
    err => raise XtoolError("read '\{clean}': \{err}")
  }
  if lower.has_suffix(".mobileprovision") ||
    lower.has_suffix(".provisionprofile") {
    let prof = @Plist.parse_mobileprovision(raw) catch {
      err => raise XtoolError("parse provisioning profile '\{clean}': \{err}")
    }
    let kind_label = if prof.is_app_store() {
      "App Store / TestFlight"
    } else if prof.provisions_all_devices {
      "Enterprise (In-House)"
    } else {
      "Development / Ad-Hoc (\{prof.provisioned_devices.length()} devices)"
    }
    let fields : Array[(String, String)] = [
      ("name", prof.name),
      ("uuid", prof.uuid),
      ("team", prof.team_name),
      ("team_ids", prof.team_ids.join(", ")),
      ("app_id_pattern", prof.app_id_pattern),
      ("distribution", kind_label),
      ("expiration", prof.expiration_date),
      ("entitlements_count", "\{prof.entitlements.length()}"),
    ]
    return {
      path: clean,
      kind: "mobileprovision",
      ok: true,
      fields,
      warnings: [],
    }
  }
  if lower.has_suffix(".plist") ||
    lower.has_suffix(".entitlements") ||
    @Plist.detect_plist_format(raw) == Binary {
    return inspect_plist_file(clean, raw)
  }
  if is_axml_bytes(raw) {
    let sum = @Axml.inspect_android_manifest(raw) catch {
      err => raise XtoolError("decode binary AXML '\{clean}': \{err}")
    }
    let fields : Array[(String, String)] = [
      ("package_id", sum.package_id),
      (
        "has_main_launcher",
        if sum.has_main_launcher {
          "true"
        } else {
          "false"
        },
      ),
      ("permissions", sum.permissions.join(", ")),
    ]
    if sum.min_sdk is Some(v) {
      fields.push(("min_sdk", "\{v}"))
    }
    if sum.target_sdk is Some(v) {
      fields.push(("target_sdk", "\{v}"))
    }
    return { path: clean, kind: "axml", ok: true, fields, warnings: [], }
  }
  if lower.has_suffix(".desktop") {
    let txt = @CoreFfi.fs_read_text(clean) catch {
      err => raise XtoolError("read desktop file '\{clean}': \{err}")
    }
    let df = @Desktop.parse_desktop(txt) catch {
      err => raise XtoolError("parse desktop file '\{clean}': \{err}")
    }
    let fields : Array[(String, String)] = []
    let sec_names : Array[String] = []
    for s in df.sections {
      sec_names.push(s.name)
    }
    fields.push(("sections", sec_names.join(", ")))
    for key in ["Name", "Exec", "Categories", "StartupWMClass"] {
      if df.get("Desktop Entry", key) is Some(v) {
        fields.push((key, v))
      }
    }
    return { path: clean, kind: "desktop", ok: true, fields, warnings: [], }
  }
  if lower.has_suffix(".xml") || lower.has_suffix(".manifest") {
    let txt = @CoreFfi.fs_read_text(clean) catch {
      err => raise XtoolError("read XML '\{clean}': \{err}")
    }
    let doc = @Xml.parse_xml(txt) catch {
      err => raise XtoolError("parse XML '\{clean}': \{err}")
    }
    let fields : Array[(String, String)] = [
      ("root", doc.root.name),
      ("attributes", "\{doc.root.attrs.length()}"),
      ("child_elements", "\{doc.root.child_elements().length()}"),
    ]
    return { path: clean, kind: "xml", ok: true, fields, warnings: [], }
  }
  match (Ok(@CoreFfi.inspect_elf(clean)) catch { _ => Err(()) }) {
    Ok(elf) if elf.is_elf => {
      let needed = @Pack.inspect_elf_needed_libs(clean)
      let deps = @Pack.infer_deb_depends_from_elf(clean, [])
      let fields : Array[(String, String)] = [
        ("e_machine", "\{elf.machine}"),
        ("type", if elf.is_shared { "ET_DYN (shared)" } else { "ET_EXEC" }),
        ("dt_needed_count", "\{needed.length()}"),
      ]
      if !needed.is_empty() {
        fields.push(("dt_needed", needed.join(", ")))
      }
      if @Pack.inspect_elf_max_glibc(clean) is Some(g) {
        fields.push(("max_glibc", "GLIBC_\{g}"))
      }
      if !deps.is_empty() {
        fields.push(("inferred_deb_depends", deps))
      }
      return { path: clean, kind: "elf", ok: true, fields, warnings: [], }
    }
    _ => ()
  }
  match (Ok(@Sign.verify_apple(clean)) catch { _ => Err(()) }) {
    Ok(sig) if !sig.platform.is_empty() || sig.signed => {
      let fields : Array[(String, String)] = [
        ("platform", sig.platform),
        ("min_os", sig.minos),
        ("signed", if sig.signed { "true" } else { "false" }),
      ]
      if !sig.identifier.is_empty() {
        fields.push(("identifier", sig.identifier))
      }
      return { path: clean, kind: "macho", ok: true, fields, warnings: [], }
    }
    _ => ()
  }
  raise XtoolError(
    "Unrecognized artifact format for '\{clean}' (supported: .app, .apk, .aab, .mobileprovision, .plist/.entitlements, .desktop, .xml/.manifest, AXML, ELF, Mach-O)",
  )
}

///|
/// Converts an Apple property list file between XML and binary `bplist00` format
/// across all desktop hosts (no macOS `plutil` required).
pub fn convert_plist_file(
  src_path : String,
  dst_path : String,
  to_binary : Bool,
) -> Unit raise XtoolError {
  let raw = @CoreFfi.fs_read_bytes(src_path) catch {
    err => raise XtoolError("read plist '\{src_path}': \{err}")
  }
  let val = @Plist.parse_plist_bytes(raw) catch {
    err => raise XtoolError("parse plist '\{src_path}': \{err}")
  }
  if to_binary {
    let out = @Plist.encode_binary_plist(val) catch {
      err => raise XtoolError("encode bplist00: \{err}")
    }
    @CoreFfi.fs_write_bytes(dst_path, out) catch {
      err => raise XtoolError("write '\{dst_path}': \{err}")
    }
  } else {
    let xml = @Plist.render_plist(val)
    @CoreFfi.fs_write_text(dst_path, xml) catch {
      err => raise XtoolError("write '\{dst_path}': \{err}")
    }
  }
}
