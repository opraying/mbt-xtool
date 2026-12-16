///|
fn build_web_static_server_script(
  web_dir : String,
  port : Int32,
  coop_coep : Bool,
) -> String {
  let esc_dir = web_dir
    .replace_all(old="\\", new="\\\\")
    .replace_all(old="\"", new="\\\"")
  let headers_code = if coop_coep {
    "        self.send_header('Cross-Origin-Opener-Policy', 'same-origin')\n        self.send_header('Cross-Origin-Embedder-Policy', 'require-corp')\n"
  } else {
    ""
  }
  "import http.server, socketserver, functools\n" +
  "class H(http.server.SimpleHTTPRequestHandler):\n" +
  "    def end_headers(self):\n" +
  headers_code +
  "        super().end_headers()\n" +
  "handler = functools.partial(H, directory=\"" +
  esc_dir +
  "\")\n" +
  "socketserver.TCPServer.allow_reuse_address = True\n" +
  "with socketserver.TCPServer(('127.0.0.1', " +
  port.to_string() +
  "), handler) as httpd:\n" +
  "    httpd.serve_forever()\n"
}

///|
async fn discover_adb_bin() -> String {
  let adb_name = if @async.platform is Windows { "adb.exe" } else { "adb" }
  for env_name in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
    if @env.get_env_var(env_name) is Some(root) && !root.is_empty() {
      let cand = join_path(root, "platform-tools/\{adb_name}")
      if (@fs.exists(cand) catch { _ => false }) {
        return cand
      }
    }
  }
  let brew_adb = "/opt/homebrew/share/android-commandlinetools/platform-tools/adb"
  if (@fs.exists(brew_adb) catch { _ => false }) {
    return brew_adb
  }
  adb_name
}

///|
fn merge_usbmuxd_devices(
  devs : Array[@Devices.DeviceInfo],
) -> Array[@Devices.DeviceInfo] {
  let raw = @CoreFfi.ios_devices() catch { _ => return devs }
  let parsed = @json.parse(raw) catch { _ => return devs }
  guard parsed is Object(root) else { return devs }
  guard root.get("devices") is Some(Array(items)) else { return devs }
  for item in items {
    guard item is Object(obj) else { continue }
    let udid = match obj.get("udid") {
      Some(String(s)) => s
      _ => ""
    }
    if udid.is_empty() {
      continue
    }
    let mut exists = false
    for d in devs {
      if d.id == udid {
        exists = true
        break
      }
    }
    if exists {
      continue
    }
    let conn = match obj.get("connection") {
      Some(String(s)) => s
      _ => "usb"
    }
    let name = match obj.get("name") {
      Some(String(s)) if !s.is_empty() => s
      _ => "iOS Device (\{conn})"
    }
    devs.push({
      id: udid,
      name,
      platform: "ios",
      kind: "device",
      state: "ready",
      arch: "arm64",
    })
  }
  devs
}

///|
async fn cmd_devices(log : CliLogger) -> Unit {
  let devs = merge_usbmuxd_devices(@Devices.list_devices())
  if log.json {
    println(@Devices.format_devices_json(devs))
  } else {
    log.print_devices_table(devs)
  }
}

///|
async fn cmd_sdk(m : @argparse.Matches, log : CliLogger) -> Unit {
  match m.subcommand {
    None | Some(("list", _)) => {
      let sdks = @Sdk.list_sdks()
      if log.json {
        println(@Sdk.format_sdks_json(sdks))
      } else {
        log.print_report(@Sdk.format_sdks_text(sdks))
      }
    }
    Some(("extract-xcode", sub)) => {
      let xip_path = m_opt(sub, "xip")
      let out_dir = m_opt_some(sub, "out")
      let slim = !m_flag(sub, "full")
      log.info("sdk", "extracting Xcode.xip (slim=\{slim})...")
      let out = @Sdk.extract_xcode_xip(xip_path, out_dir~, slim~) catch {
        err => log.fail("sdk extract-xcode failed: \{err}")
      }
      if log.json {
        println(
          Json::object({
            "ok": Json::boolean(true),
            "path": Json::string(out),
            "slim": Json::boolean(slim),
          }).stringify(indent=2),
        )
      } else {
        println(out)
      }
    }
    Some(("install", inst)) =>
      match inst.subcommand {
        Some(("linux-stubs", sub)) => {
          let mbt_linux = m_opt(sub, "mbt-linux")
          let arch = match m_opt_some(sub, "arch") {
            Some(v) => v
            None => "x86_64"
          }
          let out_dir = m_opt_some(sub, "out")
          let llvm_ifs = @Build.discover_llvm_bin("llvm-ifs")
          let stubs = @Sdk.install_linux_stubs(
            mbt_linux,
            arch~,
            out_dir~,
            llvm_ifs_bin=llvm_ifs,
          ) catch {
            err => log.fail("sdk install linux-stubs failed: \{err}")
          }
          if log.json {
            println(
              Json::object({
                "ok": Json::boolean(true),
                "arch": Json::string(arch),
                "count": Json::number(stubs.length().to_double()),
              }).stringify(indent=2),
            )
          } else {
            log.ok(
              "sdk",
              "installed \{stubs.length()} Linux stub .so files (arch=\{arch})",
            )
          }
        }
        Some(("windows", sub)) => {
          let out_dir = m_opt_some(sub, "out")
          let arch_csv = match m_opt_some(sub, "arch") {
            Some(v) => v
            None => "x86_64"
          }
          let accept_license = m_flag(sub, "accept-ms-license")
          let arches : Array[String] = []
          for part in arch_csv.split(",") {
            let a = part.trim().to_owned()
            if !a.is_empty() {
              arches.push(a)
            }
          }
          let out = @Sdk.install_windows_xwin(
            out_dir~,
            arch=arches,
            accept_license~,
          ) catch {
            err => log.fail("sdk install windows failed: \{err}", code=2)
          }
          if log.json {
            println(
              Json::object({
                "ok": Json::boolean(true),
                "path": Json::string(out),
                "arches": Json::array(arches.map(fn(a) { Json::string(a) })),
              }).stringify(indent=2),
            )
          } else {
            println(out)
          }
        }
        Some(("winappsdk", sub)) => {
          let version = match m_opt_some(sub, "version") {
            Some(v) => v
            None => "1.8"
          }
          let arch = match m_opt_some(sub, "arch") {
            Some(v) => v
            None => "x64"
          }
          let out_dir = m_opt_some(sub, "out")
          let source_path = m_opt_some(sub, "source")
          let accept_license = m_flag(sub, "accept-ms-license")
          let t0 = @CoreFfi.monotonic_ms()
          log.step_live(
            1,
            1,
            "Installing",
            "Windows App SDK \{version} (\{arch})…",
          )
          let out = @Sdk.install_windows_winappsdk(
            version~,
            arch~,
            out_dir~,
            accept_license~,
            source_path~,
          ) catch {
            err => log.fail("sdk install winappsdk failed: \{err}", code=2)
          }
          log.step_done(
            1,
            1,
            "Installed",
            "Windows App SDK \{version} (\{arch})",
            @CoreFfi.monotonic_ms() - t0,
          )
          if log.json {
            println(
              Json::object({
                "ok": Json::boolean(true),
                "version": Json::string(version),
                "arch": Json::string(arch),
                "path": Json::string(out),
              }).stringify(indent=2),
            )
          } else {
            println(out)
          }
        }
        Some(("appimage-runtime", sub)) => {
          let arch = match m_opt_some(sub, "arch") {
            Some(v) => v
            None => "x86_64"
          }
          let out_dir = m_opt_some(sub, "out")
          let url = m_opt_some(sub, "url")
          let t0 = @CoreFfi.monotonic_ms()
          log.step_live(
            1,
            1,
            "Downloading",
            "AppImage type2-runtime (\{arch})…",
          )
          let dst = @Sdk.install_appimage_runtime(arch~, out_dir~, url~) catch {
            err =>
              log.fail("sdk install appimage-runtime failed: \{err}", code=2)
          }
          log.step_done(
            1,
            1,
            "Installed",
            "AppImage runtime (\{arch}) -> \{dst}",
            @CoreFfi.monotonic_ms() - t0,
          )
          if log.json {
            println(
              Json::object({
                "ok": Json::boolean(true),
                "arch": Json::string(arch),
                "path": Json::string(dst),
              }).stringify(indent=2),
            )
          }
        }
        _ =>
          log.fail(
            "Missing sdk install target",
            hint="Use: mx sdk install <linux-stubs|appimage-runtime|windows|winappsdk>",
            code=2,
          )
      }
    Some((other, _)) => log.fail("Unknown sdk subcommand '\{other}'", code=2)
  }
}

///|
fn strip_trailing_path_seps(raw : String) -> String {
  let mut s = raw.trim().to_owned()
  while s.length() > 1 && (s.has_suffix("/") || s.has_suffix("\\")) {
    s = s[:s.length() - 1].to_owned()
  }
  s
}

///|
fn cmd_sign(m : @argparse.Matches, log : CliLogger) -> Unit raise CliExit {
  let target_path = strip_trailing_path_seps(m_opt(m, "artifact"))
  let low_path = target_path.to_lower()
  if m_flag(m, "gpg") ||
    low_path.has_suffix(".deb") ||
    low_path.has_suffix(".rpm") ||
    low_path.has_suffix(".appimage") {
    let t0 = @CoreFfi.monotonic_ms()
    log.step_live(1, 1, "Signing", "\{basename_str(target_path)} (GPG)…")
    let spec = @Sign.LinuxSignSpec::new(
      target_path,
      gpg_key=m_opt_some(m, "gpg-key"),
      detached=m_flag(m, "detached"),
    )
    let signed = @Sign.sign_linux_package(spec) catch {
      err => log.fail("Linux GPG signing failed: \{err}")
    }
    log.step_done(1, 1, "Signed", signed, @CoreFfi.monotonic_ms() - t0)
    if log.json {
      println(
        Json::object({
          "ok": Json::boolean(true),
          "platform": Json::string("linux"),
          "path": Json::string(signed),
        }).stringify(indent=2),
      )
    }
    return
  }
  if m_flag(m, "win") ||
    low_path.has_suffix(".exe") ||
    low_path.has_suffix(".dll") ||
    low_path.has_suffix(".msix") {
    let t0 = @CoreFfi.monotonic_ms()
    log.step_live(
      1,
      1,
      "Signing",
      "\{basename_str(target_path)} (Windows Authenticode)…",
    )
    let spec = @Sign.WindowsSignSpec::new(
      target_path,
      pfx_path=m_opt_some(m, "p12"),
      pfx_password=m_opt_some(m, "password"),
      cert_sha1=m_opt_some(m, "cert-sha1"),
      timestamp_urls=m_opts(m, "tsa"),
      sign_command=m_opt_some(m, "sign-command"),
    )
    let signed = @Sign.sign_windows(spec) catch {
      err => log.fail("Windows signing failed: \{err}")
    }
    log.step_done(1, 1, "Signed", signed, @CoreFfi.monotonic_ms() - t0)
    if log.json {
      println(
        Json::object({
          "ok": Json::boolean(true),
          "platform": Json::string("windows"),
          "path": Json::string(signed),
        }).stringify(indent=2),
      )
    }
    return
  }

  let verify_only = m_flag(m, "verify")
  let notarize = m_flag(m, "notarize")
  let staple = !m_flag(m, "no-staple")
  fn sign_env_opt(k : String) -> String? {
    match @env.get_env_var(k) {
      Some(v) if !v.trim().is_empty() => Some(v.trim().to_owned())
      _ => None
    }
  }
  let is_pkg = low_path.has_suffix(".pkg")
  let is_apple_container = low_path.has_suffix(".dmg") ||
    is_pkg ||
    low_path.has_suffix(".zip")
  let p12_path = if is_pkg {
    match m_opt_some(m, "p12") {
      Some(v) => Some(v)
      None => sign_env_opt("MX_APPLE_INSTALLER_P12")
    }
  } else {
    match m_opt_some(m, "p12") {
      Some(v) => Some(v)
      None => sign_env_opt("MX_APPLE_P12")
    }
  }
  let p12_password = if is_pkg {
    match m_opt_some(m, "password") {
      Some(v) => Some(v)
      None =>
        match @env.get_env_var("MX_APPLE_INSTALLER_P12_PASSWORD") {
          Some(v) if !v.is_empty() => Some(v)
          _ => None
        }
    }
  } else {
    match m_opt_some(m, "password") {
      Some(v) => Some(v)
      None =>
        match @env.get_env_var("MX_APPLE_P12_PASSWORD") {
          Some(v) if !v.is_empty() => Some(v)
          _ => None
        }
    }
  }
  let cert_pem_path = if is_pkg {
    match m_opt_some(m, "cert-pem") {
      Some(v) => Some(v)
      None => sign_env_opt("MX_APPLE_INSTALLER_CERT_PEM")
    }
  } else {
    match m_opt_some(m, "cert-pem") {
      Some(v) => Some(v)
      None => sign_env_opt("MX_APPLE_CERT_PEM")
    }
  }
  let key_pem_path = if is_pkg {
    match m_opt_some(m, "key-pem") {
      Some(v) => Some(v)
      None => sign_env_opt("MX_APPLE_INSTALLER_KEY_PEM")
    }
  } else {
    match m_opt_some(m, "key-pem") {
      Some(v) => Some(v)
      None => sign_env_opt("MX_APPLE_KEY_PEM")
    }
  }
  let entitlements_path = m_opt_some(m, "entitlements")
  let identifier = m_opt_some(m, "identifier")
  let hardened_runtime = m_flag(m, "hardened")
  let has_explicit_sign_inputs = m_opt_some(m, "p12") is Some(_) ||
    m_opt_some(m, "cert-pem") is Some(_) ||
    m_opt_some(m, "key-pem") is Some(_) ||
    entitlements_path is Some(_) ||
    identifier is Some(_) ||
    hardened_runtime
  let identity = if p12_path is Some(_) {
    "p12"
  } else if cert_pem_path is Some(_) || key_pem_path is Some(_) {
    "pem"
  } else {
    "adhoc"
  }
  let should_sign_pkg = is_pkg &&
    (identity == "p12" || identity == "pem") &&
    (!notarize || has_explicit_sign_inputs)
  let should_sign_bundle = !is_apple_container &&
    (!notarize || has_explicit_sign_inputs)
  if !verify_only && (should_sign_bundle || should_sign_pkg) {
    let spec = @Sign.AppleSignSpec::new(
      target_path,
      identity~,
      p12_path~,
      p12_password~,
      cert_pem_path~,
      key_pem_path~,
      entitlements_path~,
      identifier~,
      hardened_runtime~,
    )
    let res = @Sign.sign_apple(spec) catch {
      err => log.fail("sign failed: \{err}")
    }
    log.ok("signed", res)
  }
  if notarize {
    let nspec = @Sign.AppleNotarizeSpec::new(
      target_path,
      keychain_profile=m_opt_some(m, "keychain-profile"),
      key_path=m_opt_some(m, "notary-key"),
      key_id=m_opt_some(m, "notary-key-id"),
      issuer_id=m_opt_some(m, "notary-issuer"),
      staple~,
    )
    log.info(
      "notarize",
      "submitting '\{target_path}' to Apple Notary Service...",
    )
    let nrep = @Sign.notarize_apple(nspec) catch {
      err => log.fail("notarization failed: \{err}")
    }
    if log.json {
      println(
        Json::object({
          "ok": Json::boolean(true),
          "submission_id": Json::string(nrep.submission_id),
          "status": Json::string(nrep.status),
          "stapled": Json::boolean(nrep.stapled),
        }).stringify(indent=2),
      )
      return
    }
    log.ok(
      "notarized",
      "id=\{nrep.submission_id} status=\{nrep.status} stapled=\{nrep.stapled}",
    )
    if is_apple_container {
      return
    }
  }
  if is_apple_container {
    log.ok(
      "apple-verify",
      "container artifact '\{target_path}' (use --notarize to submit/staple)",
    )
    return
  }
  let info = @Sign.verify_apple(target_path) catch {
    err => log.fail("verify failed: \{err}")
  }
  if log.json {
    println(
      Json::object({
        "signed": Json::boolean(info.signed),
        "identifier": Json::string(info.identifier),
        "platform": Json::string(info.platform),
        "minos": Json::string(info.minos),
        "sdk": Json::string(info.sdk),
        "der_entitlements": Json::boolean(info.has_der_entitlements),
        "sdk_warning": Json::string(info.sdk_warning),
      }).stringify(indent=2),
    )
  } else {
    log.ok(
      "apple-verify",
      "signed=\{info.signed} id=\{info.identifier} platform=\{info.platform} minos=\{info.minos} sdk=\{info.sdk} der_entitlements=\{info.has_der_entitlements}",
    )
    if !info.sdk_warning.is_empty() {
      log.warn(info.sdk_warning)
    }
  }
}

///|
async fn cmd_symbolize(m : @argparse.Matches, log : CliLogger) -> Unit {
  let log_path = m_opt(m, "crash-log")
  let binary_path = m_opt(m, "binary")
  let symbolizer_bin = m_opt_some(m, "symbolizer")
  let raw_log = @CoreFfi.fs_read_text(log_path) catch {
    err => log.fail("Failed to read crash log '\{log_path}': \{err}")
  }
  if binary_path.to_lower().has_suffix(".pdb") {
    let stem = binary_path[:binary_path.length() - 4].to_owned()
    let has_pe = (@CoreFfi.fs_is_file("\{stem}.exe") catch { _ => false }) ||
      (@CoreFfi.fs_is_file("\{stem}.dll") catch { _ => false })
    if !has_pe {
      log.fail(
        "Standalone .pdb '\{binary_path}' cannot be symbolized without its sibling .exe or .dll",
        hint="Pass the corresponding PE binary path (.exe/.dll) with the .pdb in the same directory",
        code=2,
      )
    }
  }
  let frames = @Symbolize.symbolize_log(raw_log, binary_path, symbolizer_bin)
  if log.json {
    println(@Symbolize.format_symbolized_json(frames))
  } else {
    log.print_report(@Symbolize.format_symbolized_text(frames))
  }
}

///|
async fn cmd_cap_gen(m : @argparse.Matches, log : CliLogger) -> Unit {
  let manifest_arg = m_opt(m, "manifest")
  let out_file = m_opt(m, "out")
  let (_, manifest_path) = resolve_project_and_manifest("", manifest_arg)
  let manifest = @Manifest.load_manifest(manifest_path) catch {
    err => log.fail("Manifest error: \{err}", code=2)
  }
  let code = @Manifest.render_mbt_cap_scope(manifest) catch {
    err => log.fail("cap-gen failed: \{err}")
  }
  if out_file.is_empty() {
    if log.json {
      println(
        Json::object({ "ok": Json::boolean(true), "code": Json::string(code) }).stringify(
          indent=2,
        ),
      )
    } else {
      println(code)
    }
  } else {
    @fs.write_text(out_file, code, create_mode=CreateOrTruncate) catch {
      err => log.fail("Failed to write '\{out_file}': \{err}")
    }
    if log.json {
      println(
        Json::object({
          "ok": Json::boolean(true),
          "out": Json::string(out_file),
        }).stringify(indent=2),
      )
    } else {
      log.ok("cap-gen", "generated capability scope -> \{out_file}")
    }
  }
}

///|
async fn cmd_linux_stubs(m : @argparse.Matches, log : CliLogger) -> Unit {
  let mbt_linux_dir = m_opt(m, "mbt-linux")
  let out_dir = m_opt(m, "out")
  let arch = match m_opt_some(m, "arch") {
    Some(v) => v
    None => "x86_64"
  }
  let llvm_ifs = @Build.discover_llvm_bin("llvm-ifs").unwrap_or("llvm-ifs")
  let stubs = @Pack.generate_linux_micro_stubs(
    mbt_linux_dir, out_dir, arch, llvm_ifs,
  ) catch {
    err => log.fail("linux-stubs failed: \{err}")
  }
  if log.json {
    println(
      Json::object({
        "ok": Json::boolean(true),
        "arch": Json::string(arch),
        "out": Json::string(out_dir),
        "count": Json::number(stubs.length().to_double()),
      }).stringify(indent=2),
    )
  } else {
    log.ok(
      "linux-stubs",
      "generated \{stubs.length()} ELF stub .so files in \{out_dir}",
    )
  }
}

///|
async fn cmd_css(m : @argparse.Matches, log : CliLogger) -> Unit {
  let input_path = m_opt(m, "input")
  if !(@fs.exists(input_path) catch { _ => false }) {
    log.fail("CSS input file not found: '\{input_path}'", code=2)
  }
  let out_path = m_opt(m, "out")
  let minify = if m_flag(m, "no-minify") { false } else { true }
  let bundle = if m_flag(m, "no-bundle") { false } else { true }
  let sourcemap = m_flag(m, "sourcemap")
  let targets : Array[String] = []
  for raw_t in m_opts(m, "targets") {
    for part in raw_t.split(",") {
      let clean = part.trim().to_owned()
      if !clean.is_empty() {
        targets.push(clean)
      }
    }
  }
  let req : Map[String, Json] = {
    "input_path": Json::string(input_path),
    "bundle": Json::boolean(bundle),
    "minify": Json::boolean(minify),
    "sourcemap": Json::boolean(sourcemap),
    "error_recovery": Json::boolean(true),
  }
  if !out_path.is_empty() {
    req["output_path"] = Json::string(out_path)
    req["return_code"] = Json::boolean(false)
    if sourcemap {
      req["sourcemap_path"] = Json::string("\{out_path}.map")
    }
  } else {
    req["return_code"] = Json::boolean(true)
  }
  if !targets.is_empty() {
    req["targets"] = Json::array(targets.map(fn(t) { Json::string(t) }))
  }
  let res = @CoreFfi.css_process(Json::object(req).stringify()) catch {
    err => log.fail("css failed: \{err}")
  }
  if out_path.is_empty() {
    if log.json {
      let json_obj : Map[String, Json] = {
        "ok": Json::boolean(true),
        "input": Json::string(input_path),
        "input_bytes": Json::number(res.input_bytes.to_double()),
        "output_bytes": Json::number(res.output_bytes.to_double()),
        "warnings": Json::array(res.warnings.map(fn(w) { Json::string(w) })),
      }
      if res.code is Some(c) {
        json_obj["code"] = Json::string(c)
      }
      if res.map is Some(mp) {
        json_obj["map"] = Json::string(mp)
      }
      println(Json::object(json_obj).stringify(indent=2))
    } else {
      println(res.code.unwrap_or(""))
    }
  } else if log.json {
    let json_obj : Map[String, Json] = {
      "ok": Json::boolean(true),
      "input": Json::string(input_path),
      "out": Json::string(out_path),
      "input_bytes": Json::number(res.input_bytes.to_double()),
      "output_bytes": Json::number(res.output_bytes.to_double()),
      "warnings": Json::array(res.warnings.map(fn(w) { Json::string(w) })),
    }
    if res.sourcemap_path is Some(sp) {
      json_obj["sourcemap_path"] = Json::string(sp)
    }
    println(Json::object(json_obj).stringify(indent=2))
  } else {
    let pct = if res.input_bytes > 0 {
      (res.input_bytes - res.output_bytes) * 100 / res.input_bytes
    } else {
      0
    }
    log.ok(
      "css",
      "\{input_path} -> \{out_path} (\{res.input_bytes} B -> \{res.output_bytes} B, -\{pct}%)",
    )
    for w in res.warnings {
      log.warn("css: \{w}")
    }
  }
}

///|
fn has_cli_flag_before_sep(args : Array[String], flag : String) -> Bool {
  for a in args {
    if a == "--" {
      return false
    }
    if a == flag {
      return true
    }
  }
  false
}
