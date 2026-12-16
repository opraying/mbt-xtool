///|
/// `mx.jsonc` / `mx.toml` v1 schema data model, strict validator, and helpers.

///|
#derive(Debug, Eq)
pub(all) struct AppSection {
  name : String
  slug : String
  id : String
  version : String
  build_number : Int32
  publisher : String
  copyright : String
  icon : String
  assets : Array[String]
  channel : String
}

///|
#derive(Debug, Eq)
pub(all) struct EntrySection {
  model : String
  default_pkg : String?
  macos : String?
  ios : String?
  android : String?
  linux : String?
  windows : String?
  web : String?
  js : String?
  workerd : String?
  node : String?
  bun : String?
  hermes : String?
  tsn : String?
  guest : String?
  shell_prebuilt : String?
  shell_package : String?
}

///|
#derive(Debug, Eq)
pub(all) struct CapabilitiesSection {
  allow : Array[String]
  reasons : Map[String, String]
}

///|
#derive(Debug, Eq)
pub(all) struct AppleMacosSection {
  min_os : String
  category : String
  formats : Array[String]
  hardened_runtime : Bool
  notarize : Bool
  entitlements : Map[String, TomlValue]
  info_plist : Map[String, TomlValue]
  info_plist_merge : String
}

///|
#derive(Debug, Eq)
pub(all) struct AppleIosSection {
  min_os : String
  devices : Array[String]
  orientations : Array[String]
  scene_delegate : String
  multiple_scenes : Bool
  entitlements : Map[String, TomlValue]
  info_plist : Map[String, TomlValue]
  info_plist_merge : String
  mobileprovision : String
}

///|
#derive(Debug, Eq)
pub(all) struct AppleSection {
  team_id : String
  signing : String
  prebuilt_assets_car : String
  macos : AppleMacosSection
  ios : AppleIosSection
}

///|
#derive(Debug, Eq)
pub(all) struct AndroidSection {
  application_id : String
  min_sdk : Int32
  target_sdk : Int32
  abis : Array[String]
  page_size_16kb : Bool
  formats : Array[String]
  androidx_lockfile : String
  jni_stubs : Array[String]
}

///|
#derive(Debug, Eq)
pub(all) struct LinuxSection {
  min_glibc : String
  formats : Array[String]
  categories : Array[String]
  startup_wm_class : String
  depends : Array[String]
}

///|
#derive(Debug, Eq)
pub(all) struct WindowsSection {
  ui_backend : String
  arch : String
  min_os : String
  dpi_awareness : String
  utf8_codepage : Bool
  formats : Array[String]
  subsystem : String
  winappsdk : String
  winappsdk_mode : String
  winappsdk_profile : String
}

///|
#derive(Debug, Eq)
pub(all) struct WebSection {
  formats : Array[String]
  coop_coep : Bool
  dev_port : Int32
  html : String
  css : Array[String]
  css_minify : Bool?
  css_targets : Array[String]
}

///|
#derive(Debug, Eq)
pub(all) struct JsSection {
  bundler : Bool
  optimize : Bool
  minify : Bool?
  sourcemap : Bool
  blit_checked : Bool
  bigint_const_hoist : Bool?
  mangle_internal_props : Bool?
  format : String
  external : Array[String]
  aliases : Map[String, String]
  defines : Map[String, String]
  jsx : String
  jsx_module : String
  jsx_generate : String
  node_builtins_external : Bool?
  ext_syntax : Bool?
  assets : Bool
  asset_density : Int32
  hermes_bytecode : Bool
  hermesc : String
  hermes_bin : String
  bun_bytecode : Bool
  bun_bin : String
  workerd_compat_date : String
  workerd_nodejs_compat : Bool
  workerd_port : Int32
}

///|

///|
/// Build variant overrides declared under `variant.<name>` in `mx.jsonc` (or `[variant.<name>]` in `mx.toml`).
#derive(Debug, Eq)
pub(all) struct VariantConfig {
  id_suffix : String
  name_suffix : String
  version_suffix : String
  channel : String
}

///|
#derive(Debug, Eq)
pub(all) struct AppManifest {
  schema_version : Int32
  app : AppSection
  entry : EntrySection
  capabilities : CapabilitiesSection
  apple : AppleSection
  android : AndroidSection
  linux : LinuxSection
  windows : WindowsSection
  web : WebSection
  js : JsSection
  variants : Map[String, VariantConfig]
}

///|
fn check_allowed_keys(
  section : String,
  tbl : Map[String, TomlValue],
  allowed : Array[String],
) -> Unit raise ManifestError {
  for k, _ in tbl {
    let mut found = false
    for a in allowed {
      if a == k {
        found = true
        break
      }
    }
    if !found {
      raise unknown_key_error(section, k, allowed)
    }
  }
}

///|
fn expect_table(
  section : String,
  val : TomlValue,
) -> Map[String, TomlValue] raise ManifestError {
  match val {
    TTable(m) => m
    _ => raise ManifestError("Expected [\{section}] to be a table")
  }
}

///|
fn expect_str(
  section : String,
  key : String,
  val : TomlValue,
) -> String raise ManifestError {
  match val {
    TStr(s) => s
    _ => raise ManifestError("Expected '\{section}.\{key}' to be a string")
  }
}

///|
fn expect_int(
  section : String,
  key : String,
  val : TomlValue,
) -> Int32 raise ManifestError {
  match val {
    TInt(n) => n
    _ => raise ManifestError("Expected '\{section}.\{key}' to be an integer")
  }
}

///|
fn expect_bool(
  section : String,
  key : String,
  val : TomlValue,
) -> Bool raise ManifestError {
  match val {
    TBool(b) => b
    _ => raise ManifestError("Expected '\{section}.\{key}' to be a boolean")
  }
}

///|
fn expect_str_array(
  section : String,
  key : String,
  val : TomlValue,
) -> Array[String] raise ManifestError {
  match val {
    TArray(items) => {
      let out : Array[String] = []
      for i, item in items {
        match item {
          TStr(s) => out.push(s)
          _ =>
            raise ManifestError(
              "Expected '\{section}.\{key}[\{i}]' to be a string",
            )
        }
      }
      out
    }
    _ =>
      raise ManifestError(
        "Expected '\{section}.\{key}' to be an array of strings",
      )
  }
}

///|
fn get_opt_str(
  section : String,
  tbl : Map[String, TomlValue],
  key : String,
  default : String,
) -> String raise ManifestError {
  match tbl.get(key) {
    Some(v) => expect_str(section, key, v)
    None => default
  }
}

///|
fn get_opt_str_option(
  section : String,
  tbl : Map[String, TomlValue],
  key : String,
) -> String? raise ManifestError {
  match tbl.get(key) {
    Some(v) => {
      let s = expect_str(section, key, v)
      if s.trim().to_owned().length() == 0 {
        None
      } else {
        Some(s)
      }
    }
    None => None
  }
}

///|
fn get_opt_bool_option(
  section : String,
  tbl : Map[String, TomlValue],
  key : String,
) -> Bool? raise ManifestError {
  match tbl.get(key) {
    Some(v) => Some(expect_bool(section, key, v))
    None => None
  }
}

///|
fn get_opt_int(
  section : String,
  tbl : Map[String, TomlValue],
  key : String,
  default : Int32,
) -> Int32 raise ManifestError {
  match tbl.get(key) {
    Some(v) => expect_int(section, key, v)
    None => default
  }
}

///|
fn get_opt_bool(
  section : String,
  tbl : Map[String, TomlValue],
  key : String,
  default : Bool,
) -> Bool raise ManifestError {
  match tbl.get(key) {
    Some(v) => expect_bool(section, key, v)
    None => default
  }
}

///|
fn get_opt_str_array(
  section : String,
  tbl : Map[String, TomlValue],
  key : String,
  default : Array[String],
) -> Array[String] raise ManifestError {
  match tbl.get(key) {
    Some(v) => expect_str_array(section, key, v)
    None => default
  }
}

///|
fn get_opt_table(
  section : String,
  parent : Map[String, TomlValue],
  key : String,
) -> Map[String, TomlValue] raise ManifestError {
  match parent.get(key) {
    Some(v) => expect_table(section, v)
    None => Map([])
  }
}

///|
fn check_safe_segment(
  value : String,
  label : String,
) -> Unit raise ManifestError {
  if value.is_empty() || value == "." || value == ".." {
    raise ManifestError("Invalid \{label} '\{value}'")
  }
  for ch in value {
    if ch == '/' || ch == '\\' || ch.to_int() < 0x20 || ch.to_int() == 0x7F {
      raise ManifestError(
        "\{label} contains unsafe path or control character: '\{value}'",
      )
    }
  }
}

///|
fn check_safe_rel_target(
  value : String,
  label : String,
) -> Unit raise ManifestError {
  if value.has_prefix("-") {
    raise ManifestError("\{label} must not start with '-': '\{value}'")
  }
  if value.contains("..") || value.contains("\u{0000}") {
    raise ManifestError("\{label} must not contain '..' or NUL: '\{value}'")
  }
}

///|
fn parse_app_section(
  tbl : Map[String, TomlValue],
) -> AppSection raise ManifestError {
  check_allowed_keys("app", tbl, [
    "name", "slug", "id", "version", "build_number", "publisher", "copyright", "icon",
    "assets", "channel",
  ])
  let name = match tbl.get("name") {
    Some(v) => expect_str("app", "name", v)
    None => raise ManifestError("Missing required key 'app.name'")
  }
  let trimmed_name = name.trim().to_owned()
  if trimmed_name.length() == 0 {
    raise ManifestError("'app.name' must not be empty")
  }
  check_safe_segment(trimmed_name, "'app.name'")
  let id = match tbl.get("id") {
    Some(v) => expect_str("app", "id", v)
    None => raise ManifestError("Missing required key 'app.id'")
  }
  if id.trim().to_owned().length() == 0 {
    raise ManifestError("'app.id' must not be empty")
  }
  let raw_slug = get_opt_str("app", tbl, "slug", "")
  let slug = if raw_slug.trim().is_empty() {
    derive_slug_from_name(trimmed_name)
  } else {
    let ts = raw_slug.trim().to_owned()
    check_safe_segment(ts, "'app.slug'")
    ts
  }
  let version = get_opt_str("app", tbl, "version", "0.1.0")
  if version.trim().is_empty() {
    raise ManifestError("'app.version' must not be empty")
  }
  let build_number = get_opt_int("app", tbl, "build_number", 1)
  if build_number <= 0 {
    raise ManifestError("'app.build_number' must be >= 1")
  }
  let publisher = get_opt_str("app", tbl, "publisher", "")
  let copyright = get_opt_str("app", tbl, "copyright", "")
  let icon = get_opt_str("app", tbl, "icon", "")
  if !icon.is_empty() {
    check_safe_rel_target(icon, "'app.icon'")
  }
  let assets = get_opt_str_array("app", tbl, "assets", [])
  for a in assets {
    check_safe_rel_target(a, "'app.assets'")
  }
  let channel = get_opt_str("app", tbl, "channel", "direct")
    .trim()
    .to_owned()
    .to_lower()
  if channel != "direct" && channel != "store" {
    raise ManifestError(
      "Invalid 'app.channel' '\{channel}'; expected \"direct\" or \"store\"",
    )
  }
  {
    name: trimmed_name,
    slug,
    id,
    version,
    build_number,
    publisher,
    copyright,
    icon,
    assets,
    channel,
  }
}

///|
fn derive_slug_from_name(raw : String) -> String {
  let buf = StringBuilder()
  let mut last_dash = false
  for ch in raw {
    if (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') {
      buf.write_char(ch)
      last_dash = false
    } else if ch >= 'A' && ch <= 'Z' {
      buf.write_char(Int32::unsafe_to_char(ch.to_int() + 32))
      last_dash = false
    } else if (ch == '-' || ch == '_' || ch == ' ') && !last_dash {
      buf.write_char('-')
      last_dash = true
    }
  }
  let s = buf.to_string().trim(chars="-").to_owned()
  if s.is_empty() {
    "mbt-app"
  } else {
    s
  }
}

///|
fn parse_entry_section(
  tbl : Map[String, TomlValue],
) -> EntrySection raise ManifestError {
  check_allowed_keys("entry", tbl, [
    "model", "default", "macos", "ios", "android", "linux", "windows", "web", "js",
    "workerd", "node", "bun", "hermes", "tsn", "guest", "shell_prebuilt", "shell_package",
  ])
  let model = get_opt_str("entry", tbl, "model", "native")
  if model != "native" && model != "holt-guest" {
    raise ManifestError(
      "Invalid 'entry.model' '\{model}' (expected 'native' or 'holt-guest')",
    )
  }
  let default_pkg = get_opt_str_option("entry", tbl, "default")
  let macos = get_opt_str_option("entry", tbl, "macos")
  let ios = get_opt_str_option("entry", tbl, "ios")
  let android = get_opt_str_option("entry", tbl, "android")
  let linux = get_opt_str_option("entry", tbl, "linux")
  let windows = get_opt_str_option("entry", tbl, "windows")
  let web = get_opt_str_option("entry", tbl, "web")
  let js = get_opt_str_option("entry", tbl, "js")
  let workerd = get_opt_str_option("entry", tbl, "workerd")
  let node = get_opt_str_option("entry", tbl, "node")
  let bun = get_opt_str_option("entry", tbl, "bun")
  let hermes = get_opt_str_option("entry", tbl, "hermes")
  let tsn = get_opt_str_option("entry", tbl, "tsn")
  let guest = get_opt_str_option("entry", tbl, "guest")
  let shell_prebuilt = get_opt_str_option("entry", tbl, "shell_prebuilt")
  let shell_package = get_opt_str_option("entry", tbl, "shell_package")
  for
    opt in [
      default_pkg, macos, ios, android, linux, windows, web, js, workerd, node, bun,
      hermes, tsn, guest, shell_prebuilt, shell_package,
    ] {
    if opt is Some(v) && !v.is_empty() {
      check_safe_rel_target(v, "'entry' path")
    }
  }
  {
    model,
    default_pkg,
    macos,
    ios,
    android,
    linux,
    windows,
    web,
    js,
    workerd,
    node,
    bun,
    hermes,
    tsn,
    guest,
    shell_prebuilt,
    shell_package,
  }
}

///|
fn parse_capabilities_section(
  tbl : Map[String, TomlValue],
) -> CapabilitiesSection raise ManifestError {
  check_allowed_keys("capabilities", tbl, ["allow", "reasons"])
  let allow = get_opt_str_array("capabilities", tbl, "allow", [])
  let reasons_tbl = get_opt_table("capabilities.reasons", tbl, "reasons")
  let reasons : Map[String, String] = Map([])
  for k, v in reasons_tbl {
    reasons[k] = expect_str("capabilities.reasons", k, v)
  }
  let _ = map_capabilities(allow, reasons)
  { allow, reasons, }
}

///|
fn parse_apple_macos_section(
  tbl : Map[String, TomlValue],
) -> AppleMacosSection raise ManifestError {
  check_allowed_keys("apple.macos", tbl, [
    "min_os", "category", "formats", "hardened_runtime", "notarize", "entitlements",
    "info_plist", "info_plist_merge",
  ])
  let info_plist_merge = get_opt_str("apple.macos", tbl, "info_plist_merge", "")
  if !info_plist_merge.is_empty() {
    check_safe_rel_target(info_plist_merge, "'apple.macos.info_plist_merge'")
  }
  {
    min_os: get_opt_str("apple.macos", tbl, "min_os", "14.0"),
    category: get_opt_str("apple.macos", tbl, "category", ""),
    formats: get_opt_str_array("apple.macos", tbl, "formats", ["app"]),
    hardened_runtime: get_opt_bool("apple.macos", tbl, "hardened_runtime", true),
    notarize: get_opt_bool("apple.macos", tbl, "notarize", false),
    entitlements: get_opt_table("apple.macos.entitlements", tbl, "entitlements"),
    info_plist: get_opt_table("apple.macos.info_plist", tbl, "info_plist"),
    info_plist_merge,
  }
}

///|
fn parse_apple_ios_section(
  tbl : Map[String, TomlValue],
) -> AppleIosSection raise ManifestError {
  check_allowed_keys("apple.ios", tbl, [
    "min_os", "devices", "orientations", "scene_delegate", "multiple_scenes", "entitlements",
    "info_plist", "info_plist_merge", "mobileprovision",
  ])
  let entitlements = get_opt_table(
    "apple.ios.entitlements", tbl, "entitlements",
  )
  let info_plist = get_opt_table("apple.ios.info_plist", tbl, "info_plist")
  let orientations = get_opt_str_array("apple.ios", tbl, "orientations", [
    "portrait",
  ])
  for orient in orientations {
    let norm = orient.trim().to_lower().replace_all(old="-", new="_")
    match norm {
      "portrait"
      | "portrait_upside_down"
      | "upside_down"
      | "landscape_left"
      | "landscape_right"
      | "uiinterfaceorientationportrait"
      | "uiinterfaceorientationportraitupsidedown"
      | "uiinterfaceorientationlandscapeleft"
      | "uiinterfaceorientationlandscaperight" => ()
      other =>
        raise ManifestError(
          "Unknown iOS orientation '\{orient}' in [apple.ios].orientations (normalized '\{other}'; expected portrait, portrait-upside-down, landscape-left, or landscape-right)",
        )
    }
  }
  let info_plist_merge = get_opt_str("apple.ios", tbl, "info_plist_merge", "")
  if !info_plist_merge.is_empty() {
    check_safe_rel_target(info_plist_merge, "'apple.ios.info_plist_merge'")
  }
  let mobileprovision = get_opt_str("apple.ios", tbl, "mobileprovision", "")
  if !mobileprovision.is_empty() {
    check_safe_rel_target(mobileprovision, "'apple.ios.mobileprovision'")
  }
  {
    min_os: get_opt_str("apple.ios", tbl, "min_os", "16.0"),
    devices: get_opt_str_array("apple.ios", tbl, "devices", ["iphone", "ipad"]),
    orientations,
    scene_delegate: get_opt_str("apple.ios", tbl, "scene_delegate", ""),
    multiple_scenes: get_opt_bool("apple.ios", tbl, "multiple_scenes", false),
    entitlements,
    info_plist,
    info_plist_merge,
    mobileprovision,
  }
}

///|
fn parse_apple_section(
  tbl : Map[String, TomlValue],
) -> AppleSection raise ManifestError {
  check_allowed_keys("apple", tbl, [
    "team_id", "signing", "prebuilt_assets_car", "macos", "ios",
  ])
  let macos_tbl = get_opt_table("apple.macos", tbl, "macos")
  let ios_tbl = get_opt_table("apple.ios", tbl, "ios")
  let prebuilt_assets_car = get_opt_str("apple", tbl, "prebuilt_assets_car", "")
  if !prebuilt_assets_car.is_empty() {
    check_safe_rel_target(prebuilt_assets_car, "'apple.prebuilt_assets_car'")
  }
  {
    team_id: get_opt_str("apple", tbl, "team_id", ""),
    signing: get_opt_str("apple", tbl, "signing", "adhoc"),
    prebuilt_assets_car,
    macos: parse_apple_macos_section(macos_tbl),
    ios: parse_apple_ios_section(ios_tbl),
  }
}

///|
fn parse_android_section(
  tbl : Map[String, TomlValue],
) -> AndroidSection raise ManifestError {
  check_allowed_keys("android", tbl, [
    "application_id", "min_sdk", "target_sdk", "abis", "page_size_16kb", "formats",
    "androidx_lockfile", "jni_stubs",
  ])
  let min_sdk = get_opt_int("android", tbl, "min_sdk", 26)
  let target_sdk = get_opt_int("android", tbl, "target_sdk", 35)
  if min_sdk < 21 {
    raise ManifestError("'android.min_sdk' (\{min_sdk}) must be >= 21")
  }
  if target_sdk < min_sdk {
    raise ManifestError(
      "'android.target_sdk' (\{target_sdk}) must be >= min_sdk (\{min_sdk})",
    )
  }
  {
    application_id: get_opt_str("android", tbl, "application_id", ""),
    min_sdk,
    target_sdk,
    abis: get_opt_str_array("android", tbl, "abis", ["arm64-v8a"]),
    page_size_16kb: get_opt_bool("android", tbl, "page_size_16kb", true),
    formats: get_opt_str_array("android", tbl, "formats", ["apk"]),
    androidx_lockfile: get_opt_str("android", tbl, "androidx_lockfile", ""),
    jni_stubs: get_opt_str_array("android", tbl, "jni_stubs", []),
  }
}

///|
fn parse_linux_section(
  tbl : Map[String, TomlValue],
) -> LinuxSection raise ManifestError {
  check_allowed_keys("linux", tbl, [
    "min_glibc", "formats", "categories", "startup_wm_class", "depends",
  ])
  {
    min_glibc: get_opt_str("linux", tbl, "min_glibc", "2.28"),
    formats: get_opt_str_array("linux", tbl, "formats", ["tar.gz", "deb"]),
    categories: get_opt_str_array("linux", tbl, "categories", ["Utility"]),
    startup_wm_class: get_opt_str("linux", tbl, "startup_wm_class", ""),
    depends: get_opt_str_array("linux", tbl, "depends", []),
  }
}

///|
/// Converts a parsed `TomlValue` into an Apple `@Plist.PlistValue`.
pub fn toml_value_to_plist(val : TomlValue) -> @Plist.PlistValue {
  match val {
    TStr(s) => PString(s)
    TInt(n) => PInt(n.to_int64())
    TInt64(n) => PInt(n)
    TFloat(f) => PReal("\{f}")
    TBool(b) => PBool(b)
    TArray(items) => {
      let out : Array[@Plist.PlistValue] = []
      for item in items {
        out.push(toml_value_to_plist(item))
      }
      PArray(out)
    }
    TTable(tbl) => PDict(toml_table_to_plist_dict(tbl))
  }
}

///|
/// Converts a TOML table (`[apple.ios.info_plist]`, `[apple.macos.entitlements]`, etc.)
/// into a `@Plist.PlistValue` dictionary.
pub fn toml_table_to_plist_dict(
  tbl : Map[String, TomlValue],
) -> Map[String, @Plist.PlistValue] {
  let out : Map[String, @Plist.PlistValue] = Map([])
  for k, v in tbl {
    out[k] = toml_value_to_plist(v)
  }
  out
}

///|
fn parse_windows_section(
  tbl : Map[String, TomlValue],
) -> WindowsSection raise ManifestError {
  check_allowed_keys("windows", tbl, [
    "ui_backend", "arch", "min_os", "dpi_awareness", "utf8_codepage", "formats",
    "subsystem", "winappsdk", "winappsdk_mode", "winappsdk_profile",
  ])
  let subsystem = get_opt_str("windows", tbl, "subsystem", "")
  match subsystem.trim().to_lower() {
    "" | "windows" | "console" => ()
    other =>
      raise ManifestError(
        "windows.subsystem must be 'windows' or 'console', got '\{other}'",
      )
  }
  let dpi_awareness = get_opt_str(
    "windows", tbl, "dpi_awareness", "per-monitor-v2",
  )
  let dpi_norm = dpi_awareness.trim().to_lower().replace_all(old="_", new="-")
  match dpi_norm {
    ""
    | "per-monitor-v2"
    | "permonitorv2"
    | "per-monitor"
    | "permonitor"
    | "system"
    | "unaware" => ()
    _ =>
      raise ManifestError(
        "windows.dpi_awareness must be 'per-monitor-v2', 'per-monitor', 'system', or 'unaware', got '\{dpi_awareness}'",
      )
  }
  let winappsdk_mode = get_opt_str(
    "windows", tbl, "winappsdk_mode", "self-contained",
  )
  match winappsdk_mode {
    "self-contained"
    | "framework"
    | "framework-bootstrap"
    | "framework-unpackaged" => ()
    other =>
      raise ManifestError(
        "windows.winappsdk_mode must be 'self-contained', 'framework', 'framework-bootstrap', or 'framework-unpackaged', got '\{other}'",
      )
  }
  let winappsdk_profile = get_opt_str("windows", tbl, "winappsdk_profile", "ui")
  match winappsdk_profile {
    "ui" | "full" => ()
    other =>
      raise ManifestError(
        "windows.winappsdk_profile must be 'ui' or 'full', got '\{other}'",
      )
  }
  let ui_backend = get_opt_str("windows", tbl, "ui_backend", "win32")
    .trim()
    .to_lower()
    .to_owned()
  match ui_backend {
    "win32" | "winui3" | "none" => ()
    other =>
      raise ManifestError(
        "windows.ui_backend must be 'win32', 'winui3', or 'none', got '\{other}'",
      )
  }
  let arch = get_opt_str("windows", tbl, "arch", "x86_64")
    .trim()
    .to_lower()
    .to_owned()
  match arch {
    "x86_64" | "x64" | "arm64" | "aarch64" => ()
    other =>
      raise ManifestError(
        "windows.arch must be 'x86_64', 'x64', 'arm64', or 'aarch64', got '\{other}'",
      )
  }
  {
    ui_backend,
    arch,
    min_os: get_opt_str("windows", tbl, "min_os", "10.0.19041"),
    dpi_awareness,
    utf8_codepage: get_opt_bool("windows", tbl, "utf8_codepage", true),
    formats: get_opt_str_array("windows", tbl, "formats", ["exe", "zip"]),
    subsystem: subsystem.trim().to_lower().to_owned(),
    winappsdk: get_opt_str("windows", tbl, "winappsdk", ""),
    winappsdk_mode,
    winappsdk_profile,
  }
}

///|
fn parse_web_section(
  tbl : Map[String, TomlValue],
) -> WebSection raise ManifestError {
  check_allowed_keys("web", tbl, [
    "formats", "coop_coep", "dev_port", "html", "css", "css_minify", "css_targets",
  ])
  let dev_port = get_opt_int("web", tbl, "dev_port", 4173)
  if dev_port <= 0 || dev_port > 65535 {
    raise ManifestError("Invalid 'web.dev_port' \{dev_port}; expected 1..65535")
  }
  let html = get_opt_str("web", tbl, "html", "")
  if !html.is_empty() {
    check_safe_rel_target(html, "'web.html'")
  }
  let css = get_opt_str_array("web", tbl, "css", [])
  for c in css {
    check_safe_rel_target(c, "'web.css'")
  }
  {
    formats: get_opt_str_array("web", tbl, "formats", ["dir"]),
    coop_coep: get_opt_bool("web", tbl, "coop_coep", false),
    dev_port,
    html,
    css,
    css_minify: get_opt_bool_option("web", tbl, "css_minify"),
    css_targets: get_opt_str_array("web", tbl, "css_targets", []),
  }
}

///|
fn parse_js_section(
  tbl : Map[String, TomlValue],
) -> JsSection raise ManifestError {
  check_allowed_keys("js", tbl, [
    "bundler", "optimize", "minify", "sourcemap", "blit_checked", "bigint_const_hoist",
    "mangle_internal_props", "format", "external", "alias", "define", "jsx", "jsx_module",
    "jsx_generate", "node_builtins_external", "ext_syntax", "assets", "asset_density",
    "hermes_bytecode", "hermesc", "hermes_bin", "bun_bytecode", "bun_bin", "workerd_compat_date",
    "workerd_nodejs_compat", "workerd_port",
  ])
  let format = get_opt_str("js", tbl, "format", "").trim().to_owned().to_lower()
  if !format.is_empty() &&
    format != "esm" &&
    format != "cjs" &&
    format != "iife" &&
    format != "script" {
    raise ManifestError(
      "Invalid 'js.format' '\{format}' (expected esm, cjs, iife, or script)",
    )
  }
  let workerd_port = get_opt_int("js", tbl, "workerd_port", 8787)
  if workerd_port <= 0 || workerd_port > 65535 {
    raise ManifestError(
      "Invalid 'js.workerd_port' \{workerd_port}; expected 1..65535",
    )
  }
  let alias_tbl = get_opt_table("js.alias", tbl, "alias")
  let aliases : Map[String, String] = Map([])
  for k, v in alias_tbl {
    aliases[k] = expect_str("js.alias", k, v)
  }
  let define_tbl = get_opt_table("js.define", tbl, "define")
  let defines : Map[String, String] = Map([])
  for k, v in define_tbl {
    defines[k] = expect_str("js.define", k, v)
  }
  {
    bundler: get_opt_bool("js", tbl, "bundler", true),
    optimize: get_opt_bool("js", tbl, "optimize", true),
    minify: get_opt_bool_option("js", tbl, "minify"),
    sourcemap: get_opt_bool("js", tbl, "sourcemap", false),
    blit_checked: get_opt_bool("js", tbl, "blit_checked", true),
    bigint_const_hoist: get_opt_bool_option("js", tbl, "bigint_const_hoist"),
    mangle_internal_props: get_opt_bool_option(
      "js", tbl, "mangle_internal_props",
    ),
    format,
    external: get_opt_str_array("js", tbl, "external", []),
    aliases,
    defines,
    jsx: get_opt_str("js", tbl, "jsx", ""),
    jsx_module: get_opt_str("js", tbl, "jsx_module", ""),
    jsx_generate: get_opt_str("js", tbl, "jsx_generate", ""),
    node_builtins_external: get_opt_bool_option(
      "js", tbl, "node_builtins_external",
    ),
    ext_syntax: get_opt_bool_option("js", tbl, "ext_syntax"),
    assets: get_opt_bool("js", tbl, "assets", false),
    asset_density: get_opt_int("js", tbl, "asset_density", 1),
    hermes_bytecode: get_opt_bool("js", tbl, "hermes_bytecode", true),
    hermesc: get_opt_str("js", tbl, "hermesc", ""),
    hermes_bin: get_opt_str("js", tbl, "hermes_bin", ""),
    bun_bytecode: get_opt_bool("js", tbl, "bun_bytecode", true),
    bun_bin: get_opt_str("js", tbl, "bun_bin", ""),
    workerd_compat_date: get_opt_str(
      "js", tbl, "workerd_compat_date", "2025-01-01",
    ),
    workerd_nodejs_compat: get_opt_bool(
      "js", tbl, "workerd_nodejs_compat", true,
    ),
    workerd_port,
  }
}

///|
fn parse_variants_section(
  tbl : Map[String, TomlValue],
) -> Map[String, VariantConfig] raise ManifestError {
  let out : Map[String, VariantConfig] = Map([])
  for vname, raw in tbl {
    let sub = expect_table("variant.\{vname}", raw)
    check_allowed_keys("variant.\{vname}", sub, [
      "id_suffix", "name_suffix", "version_suffix", "channel",
    ])
    let channel = get_opt_str("variant.\{vname}", sub, "channel", "")
      .trim()
      .to_owned()
      .to_lower()
    if !channel.is_empty() && channel != "direct" && channel != "store" {
      raise ManifestError(
        "Invalid 'variant.\{vname}.channel' '\{channel}'; expected \"direct\" or \"store\"",
      )
    }
    out[vname] = {
      id_suffix: get_opt_str("variant.\{vname}", sub, "id_suffix", ""),
      name_suffix: get_opt_str("variant.\{vname}", sub, "name_suffix", ""),
      version_suffix: get_opt_str("variant.\{vname}", sub, "version_suffix", ""),
      channel,
    }
  }
  out
}

///|
/// Applies a named `[variant.<name>]` overlay to `AppManifest`.
pub fn AppManifest::apply_variant(
  self : AppManifest,
  name : String,
) -> AppManifest raise ManifestError {
  let clean = name.trim().to_owned()
  if clean.is_empty() {
    return self
  }
  guard self.variants.get(clean) is Some(v) else {
    let available : Array[String] = self.variants.keys().collect()
    available.sort()
    let avail_str = if available.is_empty() {
      "(none defined)"
    } else {
      available.join(", ")
    }
    raise ManifestError(
      "Unknown build variant '\{clean}'; defined [variant.*]: \{avail_str}",
    )
  }
  let new_id = "\{self.app.id}\{v.id_suffix}"
  let new_name = "\{self.app.name}\{v.name_suffix}"
  let new_ver = "\{self.app.version}\{v.version_suffix}"
  check_safe_segment(new_name, "'app.name' (after variant '\{clean}')")
  check_safe_segment(new_ver, "'app.version' (after variant '\{clean}')")
  check_safe_segment(new_id, "'app.id' (after variant '\{clean}')")
  let new_channel = if v.channel.is_empty() {
    self.app.channel
  } else {
    v.channel
  }
  let new_android_id = if self.android.application_id.is_empty() {
    ""
  } else {
    "\{self.android.application_id}\{v.id_suffix}"
  }
  {
    ..self,
    app: {
      ..self.app,
      name: new_name,
      id: new_id,
      version: new_ver,
      channel: new_channel,
    },
    android: { ..self.android, application_id: new_android_id, },
  }
}

///|
fn looks_like_jsonc(src : String) -> Bool {
  let cleaned = match src.strip_prefix("\u{FEFF}") {
    Some(rest) => rest.trim_start()
    None => src.trim_start()
  }
  cleaned.has_prefix("{") ||
  cleaned.has_prefix("//") ||
  cleaned.has_prefix("/*")
}

///|
fn parse_manifest_from_table(
  root : Map[String, TomlValue],
) -> AppManifest raise ManifestError {
  check_allowed_keys("", root, [
    "$schema", "schema_version", "app", "entry", "capabilities", "apple", "android",
    "linux", "windows", "web", "js", "variant",
  ])
  let _ = get_opt_str("", root, "$schema", "")
  let schema_version = match root.get("schema_version") {
    Some(TInt(1)) => 1
    Some(TInt(other)) =>
      raise ManifestError(
        "Unsupported schema_version \{other}; expected schema_version = 1",
      )
    Some(_) => raise ManifestError("Expected 'schema_version' to be an integer")
    None =>
      raise ManifestError("Missing required top-level key 'schema_version'")
  }
  let app_tbl = match root.get("app") {
    Some(v) => expect_table("app", v)
    None => raise ManifestError("Missing required [app] section")
  }
  let app = parse_app_section(app_tbl)
  let entry_tbl = get_opt_table("entry", root, "entry")
  let entry = parse_entry_section(entry_tbl)
  let caps_tbl = get_opt_table("capabilities", root, "capabilities")
  let capabilities = parse_capabilities_section(caps_tbl)
  let apple_tbl = get_opt_table("apple", root, "apple")
  let apple = parse_apple_section(apple_tbl)
  let android_tbl = get_opt_table("android", root, "android")
  let android = parse_android_section(android_tbl)
  let linux_tbl = get_opt_table("linux", root, "linux")
  let linux = parse_linux_section(linux_tbl)
  let windows_tbl = get_opt_table("windows", root, "windows")
  let windows = parse_windows_section(windows_tbl)
  let web_tbl = get_opt_table("web", root, "web")
  let web = parse_web_section(web_tbl)
  let js_tbl = get_opt_table("js", root, "js")
  let js = parse_js_section(js_tbl)
  let variant_tbl = get_opt_table("variant", root, "variant")
  let variants = parse_variants_section(variant_tbl)
  {
    schema_version,
    app,
    entry,
    capabilities,
    apple,
    android,
    linux,
    windows,
    web,
    js,
    variants,
  }
}

///|
pub fn parse_manifest(src : String) -> AppManifest raise ManifestError {
  let root = if looks_like_jsonc(src) {
    parse_jsonc(src)
  } else {
    parse_toml(src)
  }
  parse_manifest_from_table(root)
}

///|
pub async fn load_manifest(path : String) -> AppManifest raise ManifestError {
  let text = @fs.read_text(path) catch {
    e => raise ManifestError("Failed to read manifest '\{path}': \{e}")
  }
  let low = path.trim().to_lower()
  if low.has_suffix(".jsonc") || low.has_suffix(".json") {
    parse_manifest_from_table(parse_jsonc(text))
  } else if low.has_suffix(".toml") {
    parse_manifest_from_table(parse_toml(text))
  } else {
    parse_manifest(text)
  }
}

///|
fn non_empty_opt(v : String?) -> String? {
  match v {
    Some(s) if s.trim().to_owned().length() > 0 => Some(s)
    _ => None
  }
}

///|
pub fn resolve_entry_pkg(m : AppManifest, target_family : String) -> String? {
  let platform_pkg = match target_family {
    "macos" => non_empty_opt(m.entry.macos)
    "ios" => non_empty_opt(m.entry.ios)
    "android" => non_empty_opt(m.entry.android)
    "linux" => non_empty_opt(m.entry.linux)
    "windows" => non_empty_opt(m.entry.windows)
    "web" =>
      match non_empty_opt(m.entry.web) {
        Some(p) => Some(p)
        None => non_empty_opt(m.entry.js)
      }
    "workerd" =>
      match non_empty_opt(m.entry.workerd) {
        Some(p) => Some(p)
        None =>
          match non_empty_opt(m.entry.js) {
            Some(p) => Some(p)
            None => non_empty_opt(m.entry.web)
          }
      }
    "node" =>
      match non_empty_opt(m.entry.node) {
        Some(p) => Some(p)
        None =>
          match non_empty_opt(m.entry.js) {
            Some(p) => Some(p)
            None => non_empty_opt(m.entry.web)
          }
      }
    "bun" =>
      match non_empty_opt(m.entry.bun) {
        Some(p) => Some(p)
        None =>
          match non_empty_opt(m.entry.js) {
            Some(p) => Some(p)
            None => non_empty_opt(m.entry.web)
          }
      }
    "hermes" =>
      match non_empty_opt(m.entry.hermes) {
        Some(p) => Some(p)
        None =>
          match non_empty_opt(m.entry.js) {
            Some(p) => Some(p)
            None => non_empty_opt(m.entry.web)
          }
      }
    "tsn" =>
      match non_empty_opt(m.entry.tsn) {
        Some(p) => Some(p)
        None =>
          match non_empty_opt(m.entry.js) {
            Some(p) => Some(p)
            None => non_empty_opt(m.entry.web)
          }
      }
    "guest" | "holt-guest" => non_empty_opt(m.entry.guest)
    _ => None
  }
  match platform_pkg {
    Some(p) => Some(p)
    None => non_empty_opt(m.entry.default_pkg)
  }
}

///|
fn escape_toml_basic(s : String) -> String {
  let sb = StringBuilder()
  for ch in s {
    match ch {
      '\\' => sb.write_string("\\\\")
      '"' => sb.write_string("\\\"")
      '\n' => sb.write_string("\\n")
      '\r' => sb.write_string("\\r")
      '\t' => sb.write_string("\\t")
      _ => sb.write_char(ch)
    }
  }
  sb.to_string()
}

///|
fn escape_json_string(s : String) -> String {
  let sb = StringBuilder()
  let hex = "0123456789abcdef"
  for ch in s {
    let code = ch.to_int()
    match ch {
      '\\' => sb.write_string("\\\\")
      '"' => sb.write_string("\\\"")
      '\n' => sb.write_string("\\n")
      '\r' => sb.write_string("\\r")
      '\t' => sb.write_string("\\t")
      '\u{0008}' => sb.write_string("\\b")
      '\u{000C}' => sb.write_string("\\f")
      _ =>
        if code >= 0 && code < 0x20 {
          sb.write_string("\\u00")
          sb.write_char(
            hex[(code >> 4) & 0xf].to_int() |> Int32::unsafe_to_char,
          )
          sb.write_char(hex[code & 0xf].to_int() |> Int32::unsafe_to_char)
        } else {
          sb.write_char(ch)
        }
    }
  }
  sb.to_string()
}

///|
pub fn default_manifest_jsonc(
  name : String,
  slug : String,
  app_id : String,
) -> String {
  let esc_name = escape_json_string(name)
  let esc_slug = escape_json_string(slug)
  let esc_id = escape_json_string(app_id)
  (
    $|{
    $|  "$schema": "https://raw.githubusercontent.com/opraying/mbt-xtool/main/schemas/mx.schema.json",
    $|  "schema_version": 1,
    $|  "app": {
    $|    "name": "\{esc_name}",
    $|    "slug": "\{esc_slug}",
    $|    "id": "\{esc_id}",
    $|    "version": "0.1.0",
    $|    "build_number": 1,
    $|    "publisher": "",
    $|    "copyright": "",
    $|    "icon": "assets/icon.png",
    $|    "assets": ["assets"]
    $|  },
    $|  "entry": {
    $|    "model": "native",
    $|    "default": "app"
    $|  },
    $|  "capabilities": {
    $|    "allow": ["network.client"],
    $|    "reasons": {}
    $|  },
    $|  "apple": {
    $|    "team_id": "",
    $|    "signing": "adhoc",
    $|    "prebuilt_assets_car": "",
    $|    "macos": {
    $|      "min_os": "14.0",
    $|      "category": "public.app-category.utilities",
    $|      "formats": ["app"],
    $|      "hardened_runtime": true,
    $|      "notarize": false
    $|    },
    $|    "ios": {
    $|      "min_os": "16.0",
    $|      "devices": ["iphone", "ipad"],
    $|      "orientations": ["portrait", "landscape-left", "landscape-right"]
    $|    }
    $|  },
    $|  "android": {
    $|    "application_id": "\{esc_id}",
    $|    "min_sdk": 26,
    $|    "target_sdk": 35,
    $|    "abis": ["arm64-v8a"],
    $|    "page_size_16kb": true,
    $|    "formats": ["apk"],
    $|    "androidx_lockfile": "",
    $|    "jni_stubs": []
    $|  },
    $|  "linux": {
    $|    "min_glibc": "2.28",
    $|    "formats": ["tar.gz", "deb"],
    $|    "categories": ["Utility"],
    $|    "startup_wm_class": "\{esc_slug}"
    $|  },
    $|  "windows": {
    $|    "ui_backend": "win32",
    $|    "arch": "x86_64",
    $|    "min_os": "10.0.19041",
    $|    "dpi_awareness": "per-monitor-v2",
    $|    "utf8_codepage": true,
    $|    "formats": ["exe", "zip"]
    $|  },
    $|  "web": {
    $|    "formats": ["dir"],
    $|    "coop_coep": false
    $|  }
    $|}
    $|
  )
}

///|
pub fn default_manifest_toml(
  name : String,
  slug : String,
  app_id : String,
) -> String {
  let esc_name = escape_toml_basic(name)
  let esc_slug = escape_toml_basic(slug)
  let esc_id = escape_toml_basic(app_id)
  (
    $|schema_version = 1
    $|
    $|[app]
    $|name = "\{esc_name}"
    $|slug = "\{esc_slug}"
    $|id = "\{esc_id}"
    $|version = "0.1.0"
    $|build_number = 1
    $|publisher = ""
    $|copyright = ""
    $|icon = "assets/icon.png"
    $|assets = ["assets"]
    $|
    $|[entry]
    $|model = "native"
    $|default = "app"
    $|
    $|[capabilities]
    $|allow = ["network.client"]
    $|
    $|[capabilities.reasons]
    $|
    $|[apple]
    $|team_id = ""
    $|signing = "adhoc"
    $|prebuilt_assets_car = ""
    $|
    $|[apple.macos]
    $|min_os = "14.0"
    $|category = "public.app-category.utilities"
    $|formats = ["app"]
    $|hardened_runtime = true
    $|notarize = false
    $|
    $|[apple.ios]
    $|min_os = "16.0"
    $|devices = ["iphone", "ipad"]
    $|orientations = ["portrait", "landscape-left", "landscape-right"]
    $|
    $|[android]
    $|application_id = "\{esc_id}"
    $|min_sdk = 26
    $|target_sdk = 35
    $|abis = ["arm64-v8a"]
    $|page_size_16kb = true
    $|formats = ["apk"]
    $|androidx_lockfile = ""
    $|jni_stubs = []
    $|
    $|[linux]
    $|min_glibc = "2.28"
    $|formats = ["tar.gz", "deb"]
    $|categories = ["Utility"]
    $|startup_wm_class = "\{esc_slug}"
    $|
    $|[windows]
    $|ui_backend = "win32"
    $|arch = "x86_64"
    $|min_os = "10.0.19041"
    $|dpi_awareness = "per-monitor-v2"
    $|utf8_codepage = true
    $|formats = ["exe", "zip"]
    $|
    $|[web]
    $|formats = ["dir"]
    $|coop_coep = false
    $|
  )
}
