///|
/// Cross-platform Apple notarization and stapling:
/// uses pure-Rust Notary v2 + S3 SigV4 + `apple-codesign` Stapler when API key is
/// configured (works on Linux/Windows/macOS), or `xcrun notarytool` / `stapler`
/// when using a macOS `--keychain-profile`.

///|
#derive(Eq, Debug)
pub(all) struct AppleNotarizeSpec {
  artifact_path : String
  keychain_profile : String?
  key_path : String?
  key_id : String?
  issuer_id : String?
  staple : Bool
}

///|
/// Searches Apple's standard `AuthKey_<key_id>.p8` private key locations
/// (`./private_keys`, `~/.appstoreconnect/private_keys`, `~/.private_keys`, `~/private_keys`).
pub fn discover_apple_auth_key_p8(key_id : String) -> String? {
  let kid = key_id.trim().to_owned()
  if kid.is_empty() ||
    kid.contains("/") ||
    kid.contains("\\") ||
    kid.contains("..") {
    return None
  }
  let fname = "AuthKey_\{kid}.p8"
  let dirs : Array[String] = ["private_keys"]
  let home_opt = match @env.get_env_var("HOME") {
    Some(h) if !h.trim().is_empty() => Some(h.trim().to_owned())
    _ =>
      match @env.get_env_var("USERPROFILE") {
        Some(h) if !h.trim().is_empty() => Some(h.trim().to_owned())
        _ => None
      }
  }
  if home_opt is Some(home) {
    for
      rel in [".appstoreconnect/private_keys", ".private_keys", "private_keys"] {
      dirs.push(join_path(home, rel))
    }
  }
  for dir in dirs {
    let cand = join_path(dir, fname)
    if (@CoreFfi.fs_is_file(cand) catch { _ => false }) {
      return Some(cand)
    }
  }
  None
}

///|
/// Constructs an `AppleNotarizeSpec`, falling back to `MX_NOTARY_PROFILE`,
/// `MX_NOTARY_KEY` (`APP_STORE_CONNECT_PRIVATE_KEY` or Apple standard `AuthKey_<key_id>.p8`),
/// `MX_NOTARY_KEY_ID` (`APP_STORE_CONNECT_KEY_ID`), and `MX_NOTARY_ISSUER` (`APP_STORE_CONNECT_ISSUER_ID`).
pub fn AppleNotarizeSpec::new(
  artifact_path : String,
  keychain_profile~ : String? = None,
  key_path~ : String? = None,
  key_id~ : String? = None,
  issuer_id~ : String? = None,
  staple~ : Bool = true,
) -> AppleNotarizeSpec {
  fn env_opt(name : String) -> String? {
    match @env.get_env_var(name) {
      Some(v) if !v.trim().is_empty() => Some(v.trim().to_owned())
      _ => None
    }
  }
  let resolved_key_id = match key_id {
    Some(v) if !v.is_empty() => Some(v)
    _ =>
      match env_opt("MX_NOTARY_KEY_ID") {
        Some(v) => Some(v)
        None => env_opt("APP_STORE_CONNECT_KEY_ID")
      }
  }
  let resolved_issuer = match issuer_id {
    Some(v) if !v.is_empty() => Some(v)
    _ =>
      match env_opt("MX_NOTARY_ISSUER") {
        Some(v) => Some(v)
        None => env_opt("APP_STORE_CONNECT_ISSUER_ID")
      }
  }
  let resolved_key_path = match key_path {
    Some(v) if !v.is_empty() => Some(v)
    _ =>
      match env_opt("MX_NOTARY_KEY") {
        Some(v) => Some(v)
        None =>
          match env_opt("APP_STORE_CONNECT_PRIVATE_KEY") {
            Some(v) => Some(v)
            None =>
              match resolved_key_id {
                Some(kid) => discover_apple_auth_key_p8(kid)
                None => None
              }
          }
      }
  }
  {
    artifact_path,
    keychain_profile: match keychain_profile {
      Some(v) if !v.is_empty() => Some(v)
      _ => env_opt("MX_NOTARY_PROFILE")
    },
    key_path: resolved_key_path,
    key_id: resolved_key_id,
    issuer_id: resolved_issuer,
    staple,
  }
}

///|
#derive(Eq, Debug)
pub(all) struct AppleNotarizeReport {
  submission_id : String
  status : String
  stapled : Bool
  log_summary : String
}

///|
fn append_notary_auth_args(
  args : Array[String],
  spec : AppleNotarizeSpec,
) -> Unit raise SignError {
  if spec.keychain_profile is Some(prof) && !prof.is_empty() {
    args.push("--keychain-profile")
    args.push(prof)
    return
  }
  match (spec.key_path, spec.key_id, spec.issuer_id) {
    (Some(kp), Some(kid), Some(iss)) => {
      args.push("--key")
      args.push(kp)
      args.push("--key-id")
      args.push(kid)
      args.push("--issuer")
      args.push(iss)
    }
    _ =>
      raise SignError(
        "Apple notarization requires --keychain-profile (MX_NOTARY_PROFILE) or --notary-key + --notary-key-id + --notary-issuer (MX_NOTARY_KEY/KEY_ID/ISSUER)",
      )
  }
}

///|
fn redact_secrets(raw : String, secrets : Array[String]) -> String {
  let mut out = raw
  for s in secrets {
    if !s.is_empty() {
      out = out.replace_all(old=s, new="[REDACTED]")
    }
  }
  out
}

///|
fn strip_trailing_seps(raw : String) -> String {
  let mut s = raw.trim().to_owned()
  while s.length() > 1 && (s.has_suffix("/") || s.has_suffix("\\")) {
    s = s[:s.length() - 1].to_owned()
  }
  s
}

///|
/// Submits a macOS `.app`, `.dmg`, `.pkg`, or `.zip` to Apple's Notary Service,
/// waits for completion, fetches rejection logs on failure, and staples the ticket.
pub fn notarize_apple(
  spec : AppleNotarizeSpec,
) -> AppleNotarizeReport raise SignError {
  let clean_path = strip_trailing_seps(spec.artifact_path)
  if clean_path.is_empty() {
    raise SignError("notarize_apple requires a non-empty artifact path")
  }
  let secrets : Array[String] = []
  if spec.key_path is Some(k) {
    secrets.push(k)
  }
  if spec.key_id is Some(kid) {
    secrets.push(kid)
  }
  if spec.issuer_id is Some(i) {
    secrets.push(i)
  }
  if spec.keychain_profile is Some(kp) {
    secrets.push(kp)
  }

  let use_keychain = spec.keychain_profile is Some(kp) && !kp.trim().is_empty()
  if !use_keychain {
    match (spec.key_path, spec.key_id, spec.issuer_id) {
      (Some(kp), Some(kid), Some(iss)) => {
        let req = Json::object({
          "artifact_path": Json::string(clean_path),
          "key_path": Json::string(kp),
          "key_id": Json::string(kid),
          "issuer_id": Json::string(iss),
          "staple": Json::boolean(spec.staple),
        })
        let raw = @CoreFfi.apple_notarize(req.stringify()) catch {
          err =>
            raise SignError(
              "Apple notarization failed: \{redact_secrets("\{err}", secrets)}",
            )
        }
        let obj = parse_json_object(raw, "apple_notarize")
        guard obj.get("ok") is Some(True) else {
          raise SignError("apple_notarize returned ok=false")
        }
        return {
          submission_id: match obj.get("submission_id") {
            Some(String(s)) => s
            _ => ""
          },
          status: match obj.get("status") {
            Some(String(s)) => s
            _ => "Accepted"
          },
          stapled: match obj.get("stapled") {
            Some(True) => true
            _ => false
          },
          log_summary: match obj.get("log_summary") {
            Some(String(s)) => s
            _ => "Accepted"
          },
        }
      }
      _ => ()
    }
  }

  if !(@CoreFfi.fs_is_file("/usr/bin/xcrun") catch { _ => false }) {
    raise SignError(
      "Apple notarization requires --notary-key + --notary-key-id + --notary-issuer (MX_NOTARY_KEY/KEY_ID/ISSUER) on non-macOS hosts",
    )
  }

  let is_dir = @CoreFfi.fs_is_dir(clean_path) catch { _ => false }
  let mut temp_zip : String? = None
  let submit_path = if is_dir {
    let zip_path = "\{clean_path}.notarize.\{@CoreFfi.unique_token()}.zip"
    let _ = @CoreFfi.fs_remove_all(zip_path) catch { _ => () }
    let ditto_res = @CoreFfi.exec("/usr/bin/ditto", [
      "-c", "-k", "--keepParent", clean_path, zip_path,
    ]) catch {
      err => raise SignError("ditto zip for notarization failed: \{err}")
    }
    if ditto_res.exit_code != 0 {
      let _ = @CoreFfi.fs_remove_all(zip_path) catch { _ => () }
      raise SignError(
        "ditto zip failed (exit \{ditto_res.exit_code}): \{ditto_res.stderr}",
      )
    }
    temp_zip = Some(zip_path)
    zip_path
  } else {
    clean_path
  }

  let submit_args : Array[String] = [
    "notarytool", "submit", submit_path, "--wait", "--output-format", "json",
  ]
  append_notary_auth_args(submit_args, spec)
  let res = @CoreFfi.exec("/usr/bin/xcrun", submit_args) catch {
    err => {
      if temp_zip is Some(z) {
        let _ = @CoreFfi.fs_remove_all(z) catch { _ => () }
      }
      raise SignError(
        "xcrun notarytool submit failed: \{redact_secrets("\{err}", secrets)}",
      )
    }
  }
  if temp_zip is Some(z) {
    let _ = @CoreFfi.fs_remove_all(z) catch { _ => () }
  }

  let obj = parse_json_object(res.stdout, "xcrun notarytool submit") catch {
    _ =>
      raise SignError(
        "xcrun notarytool submit failed (exit \{res.exit_code}): \{redact_secrets(res.stderr + res.stdout, secrets)}",
      )
  }
  let submission_id = match obj.get("id") {
    Some(String(s)) => s
    _ => ""
  }
  let status = match obj.get("status") {
    Some(String(s)) => s
    _ => "Unknown"
  }
  if status != "Accepted" {
    let mut log_out = ""
    if !submission_id.is_empty() {
      let log_args : Array[String] = ["notarytool", "log", submission_id]
      let _ = try {
        append_notary_auth_args(log_args, spec)
        let lres = @CoreFfi.exec("/usr/bin/xcrun", log_args)
        log_out = lres.stdout
      } catch {
        _ => ()
      }
    }
    raise SignError(
      "Apple notarization rejected (id=\{submission_id}, status=\{status}): \{redact_secrets(log_out, secrets)}",
    )
  }

  let mut stapled = false
  let low_art = clean_path.to_lower()
  let is_staplable = low_art.has_suffix(".app") ||
    low_art.has_suffix(".dmg") ||
    low_art.has_suffix(".pkg")
  if spec.staple && is_staplable {
    let st = @CoreFfi.exec("/usr/bin/xcrun", ["stapler", "staple", clean_path]) catch {
      err => raise SignError("xcrun stapler staple failed: \{err}")
    }
    if st.exit_code != 0 {
      raise SignError(
        "xcrun stapler staple failed (exit \{st.exit_code}): \{st.stderr}",
      )
    }
    stapled = true
  }
  { submission_id, status, stapled, log_summary: "Accepted", }
}
