///|
/// macOS `.dmg` disk image packager (headless LZFSE `hdiutil`, 3x retry, no Finder
/// AppleScript) and `macos-universal` (`lipo -create`) bundle merger.

///|
fn dmg_basename(path : String) -> String {
  let clean = if path.length() > 1 && path.has_suffix("/") {
    path.clamped_view(start=0, end=path.length() - 1).to_owned()
  } else {
    path
  }
  match clean.rev_find("/") {
    Some(i) => clean.clamped_view(start=i + 1, end=clean.length()).to_owned()
    None => clean
  }
}

///|
/// Wraps an existing macOS `.app` bundle into a compressed LZFSE (`ULFO`) `.dmg`
/// with an `/Applications` drag-install symlink (macOS host only).
pub fn pack_macos_dmg(
  app_bundle_path : String,
  out_dir : String,
  dmg_name~ : String = "",
  volume_name~ : String = "",
  codesign_identity~ : String? = None,
  fast_compression~ : Bool = false,
) -> PackOutput raise PackError {
  if !(@CoreFfi.fs_is_file("/usr/bin/hdiutil") catch { _ => false }) {
    raise PackError(
      "macOS .dmg creation requires /usr/bin/hdiutil on a macOS host",
    )
  }
  if !(@CoreFfi.fs_is_dir(app_bundle_path) catch { _ => false }) {
    raise PackError("macOS .app bundle not found: '\{app_bundle_path}'")
  }
  let app_base = dmg_basename(app_bundle_path)
  let stem = if app_base.has_suffix(".app") {
    app_base.clamped_view(start=0, end=app_base.length() - 4).to_owned()
  } else {
    app_base
  }
  let vol = if volume_name.trim().is_empty() {
    stem
  } else {
    volume_name.trim().to_owned()
  }
  let out_file = if dmg_name.trim().is_empty() {
    "\{stem}.dmg"
  } else if dmg_name.has_suffix(".dmg") {
    dmg_name
  } else {
    "\{dmg_name}.dmg"
  }
  @CoreFfi.fs_mkdir_all(out_dir) catch {
    err => raise PackError("mkdir '\{out_dir}': \{err}")
  }
  let stage_dir = join_path(out_dir, ".dmg-stage-\{stem}")
  let _ = @CoreFfi.fs_remove_all(stage_dir) catch { _ => () }
  @CoreFfi.fs_mkdir_all(stage_dir) catch {
    err => raise PackError("mkdir dmg stage: \{err}")
  }
  let staged_app = join_path(stage_dir, app_base)
  let _ = run_checked("/usr/bin/ditto", [app_bundle_path, staged_app])
  let _ = run_checked("/bin/ln", [
    "-s",
    "/Applications",
    join_path(stage_dir, "Applications"),
  ])
  let dmg_path = join_path(out_dir, out_file)
  let _ = @CoreFfi.fs_remove_all(dmg_path) catch { _ => () }

  // Retry hdiutil up to 3 times to handle transient macOS Spotlight/resource-busy errors.
  let hdi_args : Array[String] = if fast_compression {
    [
      "create", "-volname", vol, "-srcfolder", stage_dir, "-ov", "-format", "UDZO",
      "-imagekey", "zlib-level=1", dmg_path,
    ]
  } else {
    [
      "create", "-volname", vol, "-srcfolder", stage_dir, "-ov", "-format", "ULFO",
      dmg_path,
    ]
  }
  let mut created = false
  let mut last_err = ""
  for _ in 0..<3 {
    let res = @CoreFfi.exec("/usr/bin/hdiutil", hdi_args) catch {
      err => {
        last_err = "\{err}"
        continue
      }
    }
    if res.exit_code == 0 {
      created = true
      break
    }
    last_err = res.stderr + res.stdout
  }
  let _ = @CoreFfi.fs_remove_all(stage_dir) catch { _ => () }
  if !created {
    raise PackError("hdiutil create failed after 3 attempts: \{last_err}")
  }

  if codesign_identity is Some(id) &&
    !id.is_empty() &&
    id != "-" &&
    id != "adhoc" {
    if (@CoreFfi.fs_is_file("/usr/bin/codesign") catch { _ => false }) {
      run_checked("/usr/bin/codesign", ["--force", "--sign", id, dmg_path])
      |> ignore
    }
  }
  let sha256 = @CoreFfi.sha256_file(dmg_path) catch {
    err => raise PackError("sha256 '\{dmg_path}': \{err}")
  }
  { artifact_path: dmg_path, format: "macos-dmg", sha256, extra_files: [], }
}

///|
fn is_macho_file(path : String) -> Bool {
  if (@CoreFfi.fs_is_symlink(path) catch { _ => true }) {
    return false
  }
  let raw = @CoreFfi.fs_read_bytes(path) catch { _ => return false }
  if raw.length() < 4 {
    return false
  }
  // Thin 64/32-bit Mach-O magic (LE/BE): CF FA ED FE / FE ED FA CF / CE FA ED FE / FE ED FA CE
  (
    raw[0] == b'\xCF' &&
    raw[1] == b'\xFA' &&
    raw[2] == b'\xED' &&
    raw[3] == b'\xFE'
  ) ||
  (
    raw[0] == b'\xFE' &&
    raw[1] == b'\xED' &&
    raw[2] == b'\xFA' &&
    raw[3] == b'\xCF'
  ) ||
  (
    raw[0] == b'\xCE' &&
    raw[1] == b'\xFA' &&
    raw[2] == b'\xED' &&
    raw[3] == b'\xFE'
  ) ||
  (
    raw[0] == b'\xFE' &&
    raw[1] == b'\xED' &&
    raw[2] == b'\xFA' &&
    raw[3] == b'\xCE'
  )
}

///|
fn lipo_merge_tree(
  arm_dir : String,
  x64_dir : String,
  out_dir : String,
  depth : Int32,
) -> Unit raise PackError {
  if depth > 6 ||
    !(@CoreFfi.fs_is_dir(arm_dir) catch { _ => false }) ||
    !(@CoreFfi.fs_is_dir(x64_dir) catch { _ => false }) {
    return
  }
  let entries = @CoreFfi.fs_list_dir(arm_dir) catch { _ => return }
  entries.sort()
  for name in entries {
    let a = join_path(arm_dir, name)
    let x = join_path(x64_dir, name)
    let o = join_path(out_dir, name)
    if (@CoreFfi.fs_is_symlink(a) catch { _ => false }) {
      continue
    }
    if (@CoreFfi.fs_is_dir(a) catch { _ => false }) {
      lipo_merge_tree(a, x, o, depth + 1)
    } else if (@CoreFfi.fs_is_file(a) catch { _ => false }) &&
      (@CoreFfi.fs_is_file(x) catch { _ => false }) &&
      is_macho_file(a) &&
      is_macho_file(x) {
      let _ = run_checked("/usr/bin/lipo", ["-create", a, x, "-output", o])
    }
  }
}

///|
/// Merges `arm64_app` and `x86_64_app` bundles into a single Universal macOS `.app`
/// using `lipo -create` on the main executable and all nested Mach-O binaries in
/// `Contents/Frameworks`, `Contents/PlugIns`, and `Contents/Helpers`.
pub fn merge_macos_universal(
  arm64_app : String,
  x86_64_app : String,
  out_app : String,
  exec_name : String,
) -> String raise PackError {
  if !(@CoreFfi.fs_is_file("/usr/bin/lipo") catch { _ => false }) {
    raise PackError("macos-universal merging requires /usr/bin/lipo on macOS")
  }
  let _ = @CoreFfi.fs_remove_all(out_app) catch { _ => () }
  let _ = run_checked("/usr/bin/ditto", [arm64_app, out_app])
  let arm_bin = join_path(join_path(arm64_app, "Contents/MacOS"), exec_name)
  let x64_bin = join_path(join_path(x86_64_app, "Contents/MacOS"), exec_name)
  let out_bin = join_path(join_path(out_app, "Contents/MacOS"), exec_name)
  let _ = run_checked("/usr/bin/lipo", [
    "-create", arm_bin, x64_bin, "-output", out_bin,
  ])
  for sub in ["Contents/Frameworks", "Contents/PlugIns", "Contents/Helpers"] {
    lipo_merge_tree(
      join_path(arm64_app, sub),
      join_path(x86_64_app, sub),
      join_path(out_app, sub),
      0,
    )
  }
  out_app
}

///|
/// Wraps a macOS `.app` bundle into a Mac App Store / installer `.pkg` using
/// `/usr/bin/productbuild --component <App>.app /Applications <out>.pkg`.
pub fn pack_macos_pkg(
  app_bundle_path : String,
  out_dir : String,
  pkg_name~ : String = "",
  installer_identity~ : String? = None,
) -> PackOutput raise PackError {
  if !(@CoreFfi.fs_is_file("/usr/bin/productbuild") catch { _ => false }) {
    raise PackError(
      "macOS .pkg creation requires /usr/bin/productbuild on a macOS host",
    )
  }
  if !(@CoreFfi.fs_is_dir(app_bundle_path) catch { _ => false }) {
    raise PackError("macOS .app bundle not found: '\{app_bundle_path}'")
  }
  let app_base = dmg_basename(app_bundle_path)
  let stem = if app_base.has_suffix(".app") {
    app_base.clamped_view(start=0, end=app_base.length() - 4).to_owned()
  } else {
    app_base
  }
  let out_file = if pkg_name.trim().is_empty() {
    "\{stem}.pkg"
  } else if pkg_name.has_suffix(".pkg") {
    pkg_name
  } else {
    "\{pkg_name}.pkg"
  }
  @CoreFfi.fs_mkdir_all(out_dir) catch {
    err => raise PackError("mkdir '\{out_dir}': \{err}")
  }
  let pkg_path = join_path(out_dir, out_file)
  let _ = @CoreFfi.fs_remove_all(pkg_path) catch { _ => () }
  let args : Array[String] = ["--component", app_bundle_path, "/Applications"]
  if installer_identity is Some(id) && !id.is_empty() {
    args.push("--sign")
    args.push(id)
  }
  args.push(pkg_path)
  run_checked("/usr/bin/productbuild", args) |> ignore
  let sha256 = @CoreFfi.sha256_file(pkg_path) catch {
    err => raise PackError("sha256 '\{pkg_path}': \{err}")
  }
  { artifact_path: pkg_path, format: "macos-pkg", sha256, extra_files: [], }
}
