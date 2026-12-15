///|
/// Cross-platform Windows PE (`.exe`/`.dll`) and `.msix` Authenticode signing
/// via custom HSM command (`MX_WINDOWS_SIGN_COMMAND`), Windows `signtool.exe`,
/// or Unix `osslsigncode`, with automatic RFC 3161 TSA failover and secret redaction.

///|
#derive(Eq, Debug)
pub(all) struct WindowsSignSpec {
  path : String
  pfx_path : String?
  pfx_password : String?
  cert_sha1 : String?
  description : String?
  timestamp_urls : Array[String]
  sign_command : String?
}

///|
/// Default RFC 3161 SHA-256 timestamp authority failover list.
pub fn default_rfc3161_tsas() -> Array[String] {
  [
    "http://timestamp.digicert.com", "http://timestamp.sectigo.com", "http://timestamp.globalsign.com/tsa/r6advanced1",
  ]
}

///|
/// Constructs a `WindowsSignSpec`, falling back to `MX_WINDOWS_SIGN_COMMAND`
/// and default RFC 3161 timestamp servers.
pub fn WindowsSignSpec::new(
  path : String,
  pfx_path~ : String? = None,
  pfx_password~ : String? = None,
  cert_sha1~ : String? = None,
  description~ : String? = None,
  timestamp_urls~ : Array[String] = [],
  sign_command~ : String? = None,
) -> WindowsSignSpec {
  let effective_cmd = match sign_command {
    Some(v) if !v.trim().is_empty() => Some(v.trim().to_owned())
    _ =>
      match @env.get_env_var("MX_WINDOWS_SIGN_COMMAND") {
        Some(v) if !v.trim().is_empty() => Some(v.trim().to_owned())
        _ => None
      }
  }
  let tsas = if timestamp_urls.is_empty() {
    default_rfc3161_tsas()
  } else {
    timestamp_urls
  }
  {
    path,
    pfx_path,
    pfx_password,
    cert_sha1,
    description,
    timestamp_urls: tsas,
    sign_command: effective_cmd,
  }
}

///|
fn is_win_host() -> Bool {
  match @env.get_env_var("OS") {
    Some(os) if os == "Windows_NT" => true
    _ =>
      @env.get_env_var("WINDIR") is Some(_) ||
      @env.get_env_var("SystemRoot") is Some(_)
  }
}

///|
fn discover_signtool_exe() -> String {
  let base = "C:/Program Files (x86)/Windows Kits/10/bin"
  if (@CoreFfi.fs_is_dir(base) catch { _ => false }) {
    let entries = @CoreFfi.fs_list_dir(base) catch { _ => [] }
    entries.sort()
    let mut best = ""
    for e in entries {
      if e.has_prefix("10.") {
        let cand = join_path(join_path(base, e), "x64/signtool.exe")
        if (@CoreFfi.fs_is_file(cand) catch { _ => false }) {
          best = cand
        }
      }
    }
    if !best.is_empty() {
      return best
    }
  }
  "signtool.exe"
}

///|
fn has_cmd_meta(s : String) -> Bool {
  for ch in s {
    if ch == '"' ||
      ch == '&' ||
      ch == '|' ||
      ch == '<' ||
      ch == '>' ||
      ch == '^' ||
      ch == '%' ||
      ch == '\r' ||
      ch == '\n' {
      return true
    }
  }
  false
}

///|
/// Signs a Windows `.exe`, `.dll`, or `.msix` using HSM custom command,
/// `signtool.exe` (Windows), or `osslsigncode` (macOS/Linux).
pub fn sign_windows(spec : WindowsSignSpec) -> String raise SignError {
  if spec.path.trim().is_empty() {
    raise SignError("windows sign path must not be empty")
  }
  if !(@CoreFfi.fs_is_file(spec.path) catch { _ => false }) {
    raise SignError("windows sign artifact not found: '\{spec.path}'")
  }
  let secrets : Array[String] = []
  if spec.pfx_password is Some(pw) && !pw.is_empty() {
    secrets.push(pw)
  }

  // 1. Custom HSM / Azure Trusted Signing command (`%1` placeholder)
  // Pass artifact path via positional arg ($1 on Unix) or environment variable
  // (%MX_SIGN_ARTIFACT% on Windows) so spaces & shell metacharacters cannot inject.
  if spec.sign_command is Some(tmpl) {
    let cmd_env : Map[String, String] = { "MX_SIGN_ARTIFACT": spec.path }
    let (sh, args) = if is_win_host() {
      if has_cmd_meta(spec.path) {
        raise SignError(
          "windows sign artifact path contains unsafe cmd.exe metacharacters: '\{spec.path}'",
        )
      }
      let expanded = if tmpl.contains("\"%1\"") {
        tmpl.replace_all(old="\"%1\"", new="\"%MX_SIGN_ARTIFACT%\"")
      } else {
        tmpl.replace_all(old="%1", new="\"%MX_SIGN_ARTIFACT%\"")
      }
      ("cmd.exe", ["/C", expanded])
    } else {
      let rewritten = if tmpl.contains("\"%1\"") {
        tmpl.replace_all(old="\"%1\"", new="\"$1\"")
      } else if tmpl.contains("'%1'") {
        tmpl.replace_all(old="'%1'", new="\"$1\"")
      } else {
        tmpl.replace_all(old="%1", new="\"$1\"")
      }
      ("/bin/sh", ["-c", rewritten, "mx-sign", spec.path])
    }
    let res = @CoreFfi.exec(sh, args, env=cmd_env) catch {
      err =>
        raise SignError(
          "custom windows sign command failed: \{redact_secrets("\{err}", secrets)}",
        )
    }
    if res.exit_code != 0 {
      raise SignError(
        "custom windows sign command exited \{res.exit_code}: \{redact_secrets(res.stderr + res.stdout, secrets)}",
      )
    }
    return spec.path
  }

  // 2. Native Windows signtool.exe with RFC 3161 failover
  if is_win_host() {
    let signtool = discover_signtool_exe()
    let mut last_err = ""
    for tsa in spec.timestamp_urls {
      let args : Array[String] = ["sign", "/fd", "SHA256"]
      if spec.pfx_path is Some(pfx) && !pfx.is_empty() {
        args.push("/f")
        args.push(pfx)
      }
      if spec.pfx_password is Some(pw) && !pw.is_empty() {
        args.push("/p")
        args.push(pw)
      }
      if spec.cert_sha1 is Some(sha) && !sha.is_empty() {
        args.push("/sha1")
        args.push(sha)
      }
      if spec.description is Some(desc) && !desc.is_empty() {
        args.push("/d")
        args.push(desc)
      }
      if !tsa.is_empty() && tsa != "none" {
        args.push("/tr")
        args.push(tsa)
        args.push("/td")
        args.push("SHA256")
      }
      args.push(spec.path)
      let res = @CoreFfi.exec(signtool, args) catch {
        err => {
          last_err = redact_secrets("\{err}", secrets)
          continue
        }
      }
      if res.exit_code == 0 {
        return spec.path
      }
      last_err = redact_secrets(res.stderr + res.stdout, secrets)
    }
    raise SignError("signtool.exe failed across all TSAs: \{last_err}")
  }

  // 3. Cross-host Unix osslsigncode with RFC 3161 failover
  guard spec.pfx_path is Some(pfx) && !pfx.is_empty() else {
    raise SignError(
      "Cross-host Windows signing requires --p12/--pfx <file.pfx> (with osslsigncode) or MX_WINDOWS_SIGN_COMMAND",
    )
  }
  let tmp_out = "\{spec.path}.signed.\{@CoreFfi.monotonic_ms()}.tmp"
  let mut pw_file : String? = None
  if spec.pfx_password is Some(pw) && !pw.is_empty() {
    let pf = "\{spec.path}.pw.\{@CoreFfi.monotonic_ms()}.tmp"
    @CoreFfi.fs_write_text(pf, pw, mode=384) catch {
      err => raise SignError("write temporary passfile: \{err}")
    }
    pw_file = Some(pf)
  }
  let mut last_err = ""
  for tsa in spec.timestamp_urls {
    let _ = @CoreFfi.fs_remove_all(tmp_out) catch { _ => () }
    let args : Array[String] = ["sign", "-pkcs12", pfx, "-h", "sha256"]
    if pw_file is Some(pf) {
      args.push("-readpass")
      args.push(pf)
    }
    if spec.description is Some(desc) && !desc.is_empty() {
      args.push("-n")
      args.push(desc)
    }
    if !tsa.is_empty() && tsa != "none" {
      args.push("-ts")
      args.push(tsa)
    }
    args.push("-in")
    args.push(spec.path)
    args.push("-out")
    args.push(tmp_out)
    let res = @CoreFfi.exec("osslsigncode", args) catch {
      err => {
        last_err = redact_secrets("\{err}", secrets)
        continue
      }
    }
    if res.exit_code == 0 {
      if pw_file is Some(pf) {
        let _ = @CoreFfi.fs_remove_all(pf) catch { _ => () }
      }
      @CoreFfi.fs_rename(tmp_out, spec.path) catch {
        err => raise SignError("replace signed windows artifact: \{err}")
      }
      return spec.path
    }
    last_err = redact_secrets(res.stderr + res.stdout, secrets)
  }
  if pw_file is Some(pf) {
    let _ = @CoreFfi.fs_remove_all(pf) catch { _ => () }
  }
  let _ = @CoreFfi.fs_remove_all(tmp_out) catch { _ => () }
  raise SignError(
    "osslsigncode failed across all TSAs (install osslsigncode or set MX_WINDOWS_SIGN_COMMAND): \{last_err}",
  )
}
