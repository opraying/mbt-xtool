///|
/// Linux package GPG signing for `.deb` (`dpkg-sig` / `debsigs`),
/// `.rpm` (`rpmsign`), and generic detached ASCII-armored `.asc` signatures (`gpg`).

///|
#derive(Eq, Debug)
pub(all) struct LinuxSignSpec {
  path : String
  gpg_key : String?
  detached : Bool
}

///|
/// Constructs a `LinuxSignSpec`, falling back to `MX_GPG_KEY` when `gpg_key` is omitted.
pub fn LinuxSignSpec::new(
  path : String,
  gpg_key~ : String? = None,
  detached~ : Bool = false,
) -> LinuxSignSpec {
  let effective_key = match gpg_key {
    Some(v) if !v.trim().is_empty() => Some(v.trim().to_owned())
    _ =>
      match @env.get_env_var("MX_GPG_KEY") {
        Some(v) if !v.trim().is_empty() => Some(v.trim().to_owned())
        _ => None
      }
  }
  { path, gpg_key: effective_key, detached, }
}

///|
fn gpg_detach_sign(path : String, gpg_key : String?) -> String raise SignError {
  let sig_path = "\{path}.asc"
  let _ = @CoreFfi.fs_remove_all(sig_path) catch { _ => () }
  let args : Array[String] = ["--batch", "--yes", "--armor", "--detach-sign"]
  if gpg_key is Some(k) && !k.is_empty() {
    args.push("--local-user")
    args.push(k)
  }
  args.push("--output")
  args.push(sig_path)
  args.push(path)
  let res = @CoreFfi.exec("gpg", args) catch {
    err => raise SignError("failed to invoke gpg: \{err}")
  }
  if res.exit_code != 0 {
    raise SignError(
      "gpg --detach-sign exited \{res.exit_code}: \{(res.stderr + res.stdout).trim().to_owned()}",
    )
  }
  sig_path
}

///|
/// Signs a Linux package (`.deb`, `.rpm`, `.tar.gz`, `.AppImage`) using GPG.
/// Returns the signed artifact path (or `.asc` detached signature path).
pub fn sign_linux_package(spec : LinuxSignSpec) -> String raise SignError {
  if spec.path.trim().is_empty() {
    raise SignError("linux sign path must not be empty")
  }
  if !(@CoreFfi.fs_is_file(spec.path) catch { _ => false }) {
    raise SignError("linux package artifact not found: '\{spec.path}'")
  }
  if spec.detached {
    return gpg_detach_sign(spec.path, spec.gpg_key)
  }
  let low = spec.path.to_lower()
  if low.has_suffix(".deb") {
    // Prefer dpkg-sig, then debsigs, then detached gpg .asc
    let args : Array[String] = ["--sign", "builder"]
    if spec.gpg_key is Some(k) && !k.is_empty() {
      args.push("-k")
      args.push(k)
    }
    args.push(spec.path)
    match (Ok(@CoreFfi.exec("dpkg-sig", args)) catch { _ => Err(()) }) {
      Ok(res) if res.exit_code == 0 => return spec.path
      _ => ()
    }
    let ds_args : Array[String] = ["--sign=origin"]
    if spec.gpg_key is Some(k) && !k.is_empty() {
      ds_args.push("-k")
      ds_args.push(k)
    }
    ds_args.push(spec.path)
    match (Ok(@CoreFfi.exec("debsigs", ds_args)) catch { _ => Err(()) }) {
      Ok(res) if res.exit_code == 0 => return spec.path
      _ => ()
    }
    return gpg_detach_sign(spec.path, spec.gpg_key)
  }
  if low.has_suffix(".rpm") {
    let args : Array[String] = ["--addsign"]
    if spec.gpg_key is Some(k) && !k.is_empty() {
      args.push("--define")
      args.push("_gpg_name \{k}")
    }
    args.push(spec.path)
    match (Ok(@CoreFfi.exec("rpmsign", args)) catch { _ => Err(()) }) {
      Ok(res) if res.exit_code == 0 => return spec.path
      _ => ()
    }
    return gpg_detach_sign(spec.path, spec.gpg_key)
  }
  gpg_detach_sign(spec.path, spec.gpg_key)
}
