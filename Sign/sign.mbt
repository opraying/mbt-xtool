///|
/// Cross-platform Apple Mach-O / `.app` code signing (via pure-Rust `apple-codesign`)
/// and Android APK signing (via `apksigner`).

///|
#derive(Debug)
pub(all) suberror SignError {
  SignError(String)
}

///|
pub impl Show for SignError with fn output(self, logger) {
  let SignError(msg) = self
  logger.write_string("SignError(\{msg})")
}

///|
#derive(Eq, Debug)
pub(all) struct AppleSignSpec {
  path : String
  identity : String
  p12_path : String?
  p12_password : String?
  cert_pem_path : String?
  key_pem_path : String?
  entitlements_path : String?
  identifier : String?
  hardened_runtime : Bool
  timestamp_url : String?
}

///|
/// Constructs an `AppleSignSpec` with sensible defaults for adhoc or certificate signing.
pub fn AppleSignSpec::new(
  path : String,
  identity~ : String = "adhoc",
  p12_path~ : String? = None,
  p12_password~ : String? = None,
  cert_pem_path~ : String? = None,
  key_pem_path~ : String? = None,
  entitlements_path~ : String? = None,
  identifier~ : String? = None,
  hardened_runtime~ : Bool = false,
  timestamp_url~ : String? = None,
) -> AppleSignSpec {
  let id_low = identity.trim().to_lower()
  let wants_adhoc = id_low == "-" || id_low == "adhoc"
  let is_pkg = path.trim().to_lower().has_suffix(".pkg")
  let p12_env_key = if is_pkg {
    "MX_APPLE_INSTALLER_P12"
  } else {
    "MX_APPLE_P12"
  }
  let p12_pw_env_key = if is_pkg {
    "MX_APPLE_INSTALLER_P12_PASSWORD"
  } else {
    "MX_APPLE_P12_PASSWORD"
  }
  let effective_p12_path = match p12_path {
    Some(v) if !v.trim().is_empty() => Some(v.trim().to_owned())
    _ =>
      if !wants_adhoc && cert_pem_path is None && key_pem_path is None {
        match @env.get_env_var(p12_env_key) {
          Some(v) if !v.trim().is_empty() => Some(v.trim().to_owned())
          _ => None
        }
      } else {
        None
      }
  }
  let effective_p12_pass = match p12_password {
    Some(v) => Some(v)
    None =>
      if effective_p12_path is Some(_) {
        @env.get_env_var(p12_pw_env_key)
      } else {
        None
      }
  }
  {
    path,
    identity,
    p12_path: effective_p12_path,
    p12_password: effective_p12_pass,
    cert_pem_path,
    key_pem_path,
    entitlements_path,
    identifier,
    hardened_runtime,
    timestamp_url,
  }
}

///|
#derive(Eq, Debug)
pub(all) struct AppleVerifyReport {
  signed : Bool
  identifier : String
  team_id : String
  has_der_entitlements : Bool
  platform : String
  minos : String
  sdk : String
  sdk_warning : String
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
fn put_opt_string(
  fields : Map[String, Json],
  key : String,
  val : String?,
) -> Unit {
  if val is Some(s) {
    fields[key] = Json::string(s)
  }
}

///|
fn parse_json_object(
  raw : String,
  context : String,
) -> Map[String, Json] raise SignError {
  let parsed = @json.parse(raw) catch {
    err => raise SignError("invalid JSON from \{context}: \{err}")
  }
  guard parsed is Object(obj) else {
    raise SignError("expected JSON object from \{context}")
  }
  obj
}

///|
fn get_bool_field(
  obj : Map[String, Json],
  key : String,
  context : String,
) -> Bool raise SignError {
  match obj.get(key) {
    Some(True) => true
    Some(False) => false
    _ => raise SignError("missing boolean field '\{key}' in \{context}")
  }
}

///|
fn get_string_field(
  obj : Map[String, Json],
  key : String,
  context : String,
) -> String raise SignError {
  match obj.get(key) {
    Some(String(s)) => s
    _ => raise SignError("missing string field '\{key}' in \{context}")
  }
}

///|
/// Signs a Mach-O executable or `.app` bundle cross-platform via pure-Rust `apple-codesign`.
pub fn sign_apple(spec : AppleSignSpec) -> String raise SignError {
  if spec.path.trim().is_empty() {
    raise SignError("apple sign path must not be empty")
  }
  let fields : Map[String, Json] = {
    "path": Json::string(spec.path),
    "identity": Json::string(spec.identity),
    "hardened_runtime": Json::boolean(spec.hardened_runtime),
  }
  put_opt_string(fields, "p12_path", spec.p12_path)
  put_opt_string(fields, "p12_password", spec.p12_password)
  put_opt_string(fields, "cert_pem_path", spec.cert_pem_path)
  put_opt_string(fields, "key_pem_path", spec.key_pem_path)
  put_opt_string(fields, "entitlements_path", spec.entitlements_path)
  put_opt_string(fields, "identifier", spec.identifier)
  put_opt_string(fields, "timestamp_url", spec.timestamp_url)

  let raw = @CoreFfi.apple_sign(Json::object(fields).stringify()) catch {
    err => raise SignError("apple_sign failed: \{err}")
  }
  let obj = parse_json_object(raw, "apple_sign")
  if !get_bool_field(obj, "ok", "apple_sign") {
    raise SignError("apple_sign returned ok=false")
  }
  get_string_field(obj, "path", "apple_sign")
}

///|
/// Inspects an Apple Mach-O binary or `.app` bundle signature and `LC_BUILD_VERSION` metadata.
pub fn verify_apple(path : String) -> AppleVerifyReport raise SignError {
  if path.trim().is_empty() {
    raise SignError("apple verify path must not be empty")
  }
  let raw = @CoreFfi.apple_verify_info(path) catch {
    err => raise SignError("apple_verify_info failed: \{err}")
  }
  let obj = parse_json_object(raw, "apple_verify_info")
  if !get_bool_field(obj, "ok", "apple_verify_info") {
    raise SignError("apple_verify_info returned ok=false")
  }
  {
    signed: get_bool_field(obj, "signed", "apple_verify_info"),
    identifier: get_string_field(obj, "identifier", "apple_verify_info"),
    team_id: get_string_field(obj, "team_id", "apple_verify_info"),
    has_der_entitlements: get_bool_field(
      obj, "has_der_entitlements", "apple_verify_info",
    ),
    platform: get_string_field(obj, "platform", "apple_verify_info"),
    minos: get_string_field(obj, "minos", "apple_verify_info"),
    sdk: get_string_field(obj, "sdk", "apple_verify_info"),
    sdk_warning: get_string_field(obj, "sdk_warning", "apple_verify_info"),
  }
}

///|
fn parse_version_parts(s : String) -> Array[Int32] {
  let parts : Array[Int32] = []
  let mut cur = 0
  let mut has_digit = false
  for ch in s {
    if ch >= '0' && ch <= '9' {
      cur = cur * 10 + (ch.to_int() - '0'.to_int())
      has_digit = true
    } else if has_digit {
      parts.push(cur)
      cur = 0
      has_digit = false
    }
  }
  if has_digit {
    parts.push(cur)
  }
  parts
}

///|
fn compare_version_desc(a : String, b : String) -> Int32 {
  let va = parse_version_parts(a)
  let vb = parse_version_parts(b)
  let n = if va.length() < vb.length() { va.length() } else { vb.length() }
  for i in 0..<n {
    if va[i] != vb[i] {
      return vb[i].compare(va[i])
    }
  }
  if va.length() != vb.length() {
    return vb.length().compare(va.length())
  }
  b.compare(a)
}

///|
fn is_windows_host() -> Bool {
  match @env.get_env_var("OS") {
    Some(os) if os == "Windows_NT" => true
    _ =>
      @env.get_env_var("WINDIR") is Some(_) ||
      @env.get_env_var("SystemRoot") is Some(_)
  }
}

///|
fn probe_exec_in_dir(dir : String, bin_name : String) -> String? {
  let suffixes : Array[String] = if is_windows_host() &&
    !bin_name.has_suffix(".exe") &&
    !bin_name.has_suffix(".bat") &&
    !bin_name.has_suffix(".cmd") {
    ["", ".exe", ".bat", ".cmd"]
  } else {
    [""]
  }
  for ext in suffixes {
    let cand = join_path(dir, "\{bin_name}\{ext}")
    if (@CoreFfi.fs_is_file(cand) catch { _ => false }) {
      return Some(cand)
    }
  }
  None
}

///|
fn candidate_android_sdk_roots() -> Array[String] {
  let roots : Array[String] = []
  if @env.get_env_var("ANDROID_HOME") is Some(v) && !v.trim().is_empty() {
    roots.push(v.trim().to_owned())
  }
  if @env.get_env_var("ANDROID_SDK_ROOT") is Some(v) && !v.trim().is_empty() {
    roots.push(v.trim().to_owned())
  }
  roots.push("/opt/homebrew/share/android-commandlinetools")
  roots.push("/usr/local/share/android-commandlinetools")
  roots.push("/usr/lib/android-sdk")
  if @env.get_env_var("LOCALAPPDATA") is Some(lad) && !lad.trim().is_empty() {
    roots.push(join_path(lad.trim().to_owned(), "Android/Sdk"))
  }
  if @env.get_env_var("USERPROFILE") is Some(up) && !up.trim().is_empty() {
    roots.push(join_path(up.trim().to_owned(), "Android/Sdk"))
  }
  if @env.get_env_var("HOME") is Some(h) && !h.trim().is_empty() {
    let home = h.trim().to_owned()
    roots.push(join_path(home, "Library/Android/sdk"))
    roots.push(join_path(home, "Android/Sdk"))
  }
  roots
}

///|
fn find_in_path(bin_name : String) -> String? {
  match @env.get_env_var("PATH") {
    None => None
    Some(path_env) => {
      let sep = if is_windows_host() { ";" } else { ":" }
      for raw_dir in path_env.split(sep) {
        let dir = raw_dir.trim().to_owned()
        if dir.is_empty() {
          continue
        }
        if probe_exec_in_dir(dir, bin_name) is Some(found) {
          return Some(found)
        }
      }
      None
    }
  }
}

///|
fn resolve_apksigner(explicit : String?) -> String raise SignError {
  if explicit is Some(p) && !p.trim().is_empty() {
    let trimmed = p.trim().to_owned()
    let ok = @CoreFfi.fs_is_file(trimmed) catch { _ => false }
    if ok {
      return trimmed
    }
    raise SignError("apksigner not found at '\{trimmed}'")
  }
  for root in candidate_android_sdk_roots() {
    let bt_parent = join_path(root, "build-tools")
    let has_bt = @CoreFfi.fs_is_dir(bt_parent) catch { _ => false }
    if !has_bt {
      continue
    }
    let versions = @CoreFfi.fs_list_dir(bt_parent) catch { _ => [] }
    versions.sort_by(compare_version_desc)
    for ver in versions {
      if probe_exec_in_dir(join_path(bt_parent, ver), "apksigner")
        is Some(found) {
        return found
      }
    }
  }
  match find_in_path("apksigner") {
    Some(p) => p
    None =>
      raise SignError(
        "Android 'apksigner' not found (pass apksigner_path or set ANDROID_HOME / PATH)",
      )
  }
}

///|
/// Signs an Android APK in-place using `apksigner`.
pub fn sign_android_apk(
  apk_path~ : String,
  keystore_path~ : String,
  keystore_pass~ : String,
  key_alias~ : String,
  key_pass~ : String,
  apksigner_path~ : String? = None,
) -> String raise SignError {
  if apk_path.trim().is_empty() {
    raise SignError("apk_path must not be empty")
  }
  if keystore_path.trim().is_empty() {
    raise SignError("keystore_path must not be empty")
  }
  if key_alias.trim().is_empty() {
    raise SignError("key_alias must not be empty")
  }
  let has_apk = @CoreFfi.fs_is_file(apk_path) catch { _ => false }
  if !has_apk {
    raise SignError("APK file not found: '\{apk_path}'")
  }
  let has_ks = @CoreFfi.fs_is_file(keystore_path) catch { _ => false }
  if !has_ks {
    raise SignError("keystore file not found: '\{keystore_path}'")
  }
  let apksigner = resolve_apksigner(apksigner_path)
  let sign_env : Map[String, String] = {
    "XTOOL_KS_PASS": keystore_pass,
    "XTOOL_KEY_PASS": key_pass,
  }
  let res = @CoreFfi.exec(
    apksigner,
    [
      "sign", "--ks", keystore_path, "--ks-key-alias", key_alias, "--ks-pass", "env:XTOOL_KS_PASS",
      "--key-pass", "env:XTOOL_KEY_PASS", apk_path,
    ],
    env=sign_env,
  ) catch {
    err => raise SignError("exec '\{apksigner}': \{err}")
  }
  if res.exit_code != 0 {
    let detail = if !res.stderr.trim().is_empty() {
      res.stderr.trim().to_owned()
    } else {
      res.stdout.trim().to_owned()
    }
    raise SignError("apksigner failed with exit \{res.exit_code}: \{detail}")
  }
  apk_path
}
