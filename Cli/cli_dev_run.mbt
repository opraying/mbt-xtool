///|
priv struct DevProcessState {
  mut desktop_pid : Int64
  mut warned_non_runnable : Bool
}

///|
fn stop_dev_app(state : DevProcessState) -> Unit {
  if state.desktop_pid > 0L {
    let _ = @CoreFfi.kill_pid(state.desktop_pid)
    state.desktop_pid = 0L
  }
}

///|
fn find_linux_runnable_exe(dir : String) -> String? {
  let entries = @CoreFfi.fs_list_dir(dir) catch { _ => return None }
  entries.sort()
  for name in entries {
    let full = join_path(dir, name)
    if (@CoreFfi.fs_is_dir(full) catch { _ => false }) {
      if find_linux_runnable_exe(full) is Some(found) {
        return Some(found)
      }
    } else if name.has_suffix(".exe") &&
      (@CoreFfi.fs_is_file(full) catch { _ => false }) {
      return Some(full)
    }
  }
  None
}

///|

///|
/// Resolve the wrangler launcher for `mx dev -t workerd`: a `wrangler`
/// binary on PATH, else `bunx wrangler`, else `npx --yes wrangler`.
/// Resolution must happen before spawning: `spawn_bg` is fork+execvp,
/// so a missing binary fails only in the child (`_exit(127)`, invisible
/// to the parent, which would otherwise report a live pid for a dead
/// dev server).
async fn resolve_wrangler_program() -> (String, Array[String])? {
  if @Doctor.find_in_path("wrangler") is Some(_) {
    return Some(("wrangler", []))
  }
  if @Doctor.find_in_path("bunx") is Some(_) {
    return Some(("bunx", ["wrangler"]))
  }
  if @Doctor.find_in_path("npx") is Some(_) {
    return Some(("npx", ["--yes", "wrangler"]))
  }
  None
}

///|
/// `mx dev -t workerd` packs into a staging dir (`<dist>/workerd`)
/// whose generated `wrangler.toml` has no assets binding, so the
/// frontend would 404. When web assets exist in the parent dir (the
/// usual `./build.sh` output layout), append the ASSETS binding
/// pointing at that parent so one origin serves frontend + API.
fn ensure_dev_assets_binding(worker_dir : String, log : CliLogger) -> Unit {
  let parent = parent_dir(worker_dir)
  let has_index = @CoreFfi.fs_is_file(join_path(parent, "index.html")) catch {
    _ => false
  }
  if !has_index {
    return
  }
  let toml_path = join_path(worker_dir, "wrangler.toml")
  let toml = @CoreFfi.fs_read_text(toml_path) catch { _ => return }
  if toml.contains("[assets]") {
    return
  }
  let updated = toml.trim().to_owned() +
    "\n[assets]\ndirectory = \"..\"\nbinding = \"ASSETS\"\n"
  @CoreFfi.fs_write_text(toml_path, updated, mode=420) catch {
    err => log.warn("dev: failed to add ASSETS binding to \{toml_path}: \{err}")
  }
}

///|
async fn restart_dev_app(
  state : DevProcessState,
  target : @Shim.TargetTriple,
  summary : @Xtool.PackSummary,
  manifest : @Manifest.AppManifest,
  device_id : String,
  log : CliLogger,
) -> Unit {
  match target {
    MacosArm64 | MacosX86_64 => {
      if !(@async.platform is MacOS) {
        if !state.warned_non_runnable {
          state.warned_non_runnable = true
          log.warn(
            "dev: live restart for \{summary.target} requires a macOS host (continuing watch-repack only)",
          )
        }
        return
      }
      stop_dev_app(state)
      let inner_bin = join_path(
        join_path(summary.artifact_path, "Contents/MacOS"),
        summary.slug,
      )
      if (@CoreFfi.fs_is_file(inner_bin) catch { _ => false }) {
        let pid = @CoreFfi.spawn_bg(inner_bin, []) catch {
          err => {
            log.error("dev launch failed for '\{inner_bin}': \{err}")
            return
          }
        }
        state.desktop_pid = pid
        log.ok("dev", "running pid=\{pid} (\{basename_str(inner_bin)})")
      } else {
        log.warn("dev: bundle executable not found at '\{inner_bin}'")
      }
    }
    LinuxX86_64 | LinuxArm64 => {
      if !(@async.platform is Linux) {
        if !state.warned_non_runnable {
          state.warned_non_runnable = true
          log.warn(
            "dev: live restart for \{summary.target} requires a Linux host (continuing watch-repack only)",
          )
        }
        return
      }
      stop_dev_app(state)
      let run_bin : String? = if summary.artifact_path.has_suffix(".AppImage") {
        Some(summary.artifact_path)
      } else if !summary.target_dir.is_empty() {
        find_linux_runnable_exe(summary.target_dir)
      } else {
        None
      }
      match run_bin {
        Some(bin) => {
          let pid = @CoreFfi.spawn_bg(bin, []) catch {
            err => {
              log.error("dev launch failed for '\{bin}': \{err}")
              return
            }
          }
          state.desktop_pid = pid
          log.ok("dev", "running pid=\{pid} (\{basename_str(bin)})")
        }
        None =>
          if !state.warned_non_runnable {
            state.warned_non_runnable = true
            log.warn(
              "dev: no directly runnable Linux binary found for '\{summary.artifact_path}' (continuing watch-repack only)",
            )
          }
      }
    }
    WindowsX86_64 | WindowsArm64 => {
      if !(@async.platform is Windows) {
        if !state.warned_non_runnable {
          state.warned_non_runnable = true
          log.warn(
            "dev: live restart for \{summary.target} requires a Windows host (continuing watch-repack only)",
          )
        }
        return
      }
      stop_dev_app(state)
      if summary.artifact_path.has_suffix(".exe") {
        let pid = @CoreFfi.spawn_bg(summary.artifact_path, []) catch {
          err => {
            log.error(
              "dev launch failed for '\{summary.artifact_path}': \{err}",
            )
            return
          }
        }
        state.desktop_pid = pid
        log.ok(
          "dev",
          "running pid=\{pid} (\{basename_str(summary.artifact_path)})",
        )
      } else if summary.artifact_path.has_suffix(".zip") {
        let run_stage = join_path(
          parent_dir(summary.artifact_path),
          ".dev_run_stage_\{summary.slug}",
        )
        let _ = @CoreFfi.fs_remove_all(run_stage) catch { _ => () }
        @CoreFfi.fs_extract_zip(summary.artifact_path, run_stage) catch {
          err => {
            log.error(
              "dev extract failed for '\{summary.artifact_path}': \{err}",
            )
            return
          }
        }
        let exe_path = join_path(run_stage, "\{summary.slug}.exe")
        let pid = @CoreFfi.spawn_bg(exe_path, [], cwd=run_stage) catch {
          err => {
            log.error("dev launch failed for '\{exe_path}': \{err}")
            return
          }
        }
        state.desktop_pid = pid
        log.ok("dev", "running pid=\{pid} (\{summary.slug}.exe)")
      }
    }
    IosSimArm64 => {
      if !(@async.platform is MacOS) {
        if !state.warned_non_runnable {
          state.warned_non_runnable = true
          log.warn(
            "dev: iOS Simulator restart requires a macOS host with Xcode (continuing watch-repack only)",
          )
        }
        return
      }
      let mut sim_udid = device_id
      if sim_udid.is_empty() {
        let devs = @Devices.list_devices()
        for dev in devs {
          if dev.platform == "ios" &&
            dev.kind == "simulator" &&
            (dev.state == "ready" || dev.state == "booted") {
            sim_udid = dev.id
            break
          }
        }
      }
      if sim_udid.is_empty() {
        log.warn(
          "dev: no booted iOS Simulator found (boot one or pass -d <udid>; will retry on next change)",
        )
        return
      }
      let _ = @CoreFfi.exec("xcrun", [
        "simctl",
        "terminate",
        sim_udid,
        summary.bundle_id,
      ]) catch {
        _ => { exit_code: 0, stdout: "", stderr: "", }
      }
      let inst = @CoreFfi.exec("xcrun", [
        "simctl",
        "install",
        sim_udid,
        summary.artifact_path,
      ]) catch {
        err => {
          log.error("dev simctl install error: \{err}")
          return
        }
      }
      if inst.exit_code != 0 {
        log.error(
          "dev simctl install failed (exit \{inst.exit_code}): \{inst.stderr.trim()}",
        )
        return
      }
      let launch = @CoreFfi.exec("xcrun", [
        "simctl",
        "launch",
        sim_udid,
        summary.bundle_id,
      ]) catch {
        err => {
          log.error("dev simctl launch error: \{err}")
          return
        }
      }
      if launch.exit_code != 0 {
        log.error(
          "dev simctl launch failed (exit \{launch.exit_code}): \{launch.stderr.trim()}",
        )
        return
      }
      log.ok(
        "dev",
        "restarted \{summary.bundle_id} on iOS Simulator \{sim_udid}",
      )
    }
    AndroidArm64 | AndroidX86_64 => {
      if summary.artifact_path.to_lower().has_suffix(".aab") {
        if !state.warned_non_runnable {
          state.warned_non_runnable = true
          log.warn(
            "dev: .aab cannot be installed directly via adb (continuing watch-repack only)",
          )
        }
        return
      }
      let mut dev_id = device_id
      if dev_id.is_empty() {
        let devs = @Devices.list_devices()
        for dev in devs {
          if dev.platform == "android" && dev.state == "ready" {
            dev_id = dev.id
            break
          }
        }
      }
      if dev_id.is_empty() {
        log.warn(
          "dev: no ready Android device/emulator found (start an AVD or pass -d <serial>; will retry on next change)",
        )
        return
      }
      let adb_bin = discover_adb_bin()
      let pkg_id = sanitize_android_id(summary.bundle_id)
      let _ = @CoreFfi.exec(adb_bin, [
        "-s", dev_id, "shell", "am", "force-stop", pkg_id,
      ]) catch {
        _ => { exit_code: 0, stdout: "", stderr: "", }
      }
      let inst = @CoreFfi.exec(adb_bin, [
        "-s",
        dev_id,
        "install",
        "-r",
        summary.artifact_path,
      ]) catch {
        err => {
          log.error("dev adb install error: \{err}")
          return
        }
      }
      if inst.exit_code != 0 {
        log.error(
          "dev adb install failed (exit \{inst.exit_code}): \{inst.stderr.trim()}",
        )
        return
      }
      let launch = @CoreFfi.exec(adb_bin, [
        "-s", dev_id, "shell", "monkey", "-p", pkg_id, "-c", "android.intent.category.LAUNCHER",
        "1",
      ]) catch {
        err => {
          log.error("dev adb launch error: \{err}")
          return
        }
      }
      if launch.exit_code != 0 {
        log.error(
          "dev adb launch failed (exit \{launch.exit_code}): \{launch.stderr.trim()}",
        )
        return
      }
      log.ok("dev", "restarted \{pkg_id} on Android \{dev_id}")
    }
    IosArm64 =>
      if !state.warned_non_runnable {
        state.warned_non_runnable = true
        log.info(
          "dev",
          "watch-repack mode active for \{summary.target} (pass `mx run` to deploy)",
        )
      }
    Web =>
      if state.desktop_pid == 0L {
        let web_dir = parent_dir(summary.artifact_path)
        let port = manifest.web.dev_port
        let py_script = build_web_static_server_script(
          web_dir,
          port,
          manifest.web.coop_coep,
        )
        let pid = @CoreFfi.spawn_bg("python3", ["-c", py_script]) catch {
          err => {
            log.warn("dev web server failed to start: \{err}")
            return
          }
        }
        state.desktop_pid = pid
        log.ok(
          "dev",
          "serving \{web_dir} at http://127.0.0.1:\{port} (pid=\{pid})",
        )
      } else {
        log.ok(
          "dev",
          "rebuilt web assets in \{parent_dir(summary.artifact_path)}",
        )
      }
    Workerd => {
      stop_dev_app(state)
      let worker_dir = parent_dir(summary.artifact_path)
      let wport = manifest.js.workerd_port.to_string()
      ensure_dev_assets_binding(worker_dir, log)
      match resolve_wrangler_program() {
        Some((program, prefix)) => {
          let w_args : Array[String] = []
          for a in prefix {
            w_args.push(a)
          }
          w_args.push("dev")
          w_args.push("--local")
          w_args.push("--port")
          w_args.push(wport)
          let pid = @CoreFfi.spawn_bg(program, w_args, cwd=worker_dir) catch {
            err => {
              log.error(
                "dev workerd server failed to start: \{err}",
                hint="Install wrangler (`npm i -g wrangler` or `bun i -g wrangler`), then retry `mx dev -t workerd`",
              )
              return
            }
          }
          state.desktop_pid = pid
          log.ok(
            "dev",
            "running \{program} dev pid=\{pid} (port=\{wport}, \{worker_dir})",
          )
        }
        None => {
          log.error(
            "dev workerd server unavailable: wrangler not found in PATH (also tried bunx and npx fallbacks)",
            hint="Install wrangler (`npm i -g wrangler` or `bun i -g wrangler`), then retry `mx dev -t workerd`",
          )
          return
        }
      }
    }
    Node => {
      stop_dev_app(state)
      let pid = @CoreFfi.spawn_bg("node", [summary.artifact_path]) catch {
        err => {
          log.error("dev node launch failed: \{err}")
          return
        }
      }
      state.desktop_pid = pid
      log.ok(
        "dev",
        "running node pid=\{pid} (\{basename_str(summary.artifact_path)})",
      )
    }
    Bun => {
      stop_dev_app(state)
      let pid = @CoreFfi.spawn_bg("bun", ["run", summary.artifact_path]) catch {
        err => {
          log.error("dev bun launch failed: \{err}")
          return
        }
      }
      state.desktop_pid = pid
      log.ok(
        "dev",
        "running bun pid=\{pid} (\{basename_str(summary.artifact_path)})",
      )
    }
    Hermes => {
      stop_dev_app(state)
      match @Pack.discover_hermes_bin(explicit=manifest.js.hermes_bin) {
        Some(hbin) => {
          let pid = @CoreFfi.spawn_bg(hbin, [
            "-Xjit=force",
            summary.artifact_path,
          ]) catch {
            err => {
              log.error("dev hermes launch failed: \{err}")
              return
            }
          }
          state.desktop_pid = pid
          log.ok(
            "dev",
            "running hermes pid=\{pid} (\{basename_str(summary.artifact_path)})",
          )
        }
        None =>
          if !state.warned_non_runnable {
            state.warned_non_runnable = true
            log.warn(
              "dev: hermes runtime not found (set MX_HERMES or add hermes to PATH); continuing watch-repack",
            )
          }
      }
    }
    Tsn => {
      stop_dev_app(state)
      let pid = @CoreFfi.spawn_bg(summary.artifact_path, []) catch {
        err => {
          log.error("dev tsn launch failed: \{err}")
          return
        }
      }
      state.desktop_pid = pid
      log.ok(
        "dev",
        "running tsn pid=\{pid} (\{basename_str(summary.artifact_path)})",
      )
    }
  }
}

///|
async fn cmd_dev(
  m : @argparse.Matches,
  self_exe : String,
  log : CliLogger,
) -> Unit {
  let target_raw = match m_opt_some(m, "target") {
    Some(v) => v
    None => default_host_target_raw()
  }
  let project_arg = m_opt(m, "project")
  let manifest_arg = m_opt(m, "manifest")
  let variant_arg = m_opt(m, "variant")
  let device_id = m_opt(m, "device")
  let poll_ms = parse_positive_int32(
    match m_opt_some(m, "poll-ms") {
      Some(v) => v
      None => "500"
    },
    "--poll-ms",
    log,
  )
  let once = m_flag(m, "once")
  let no_run = m_flag(m, "no-run")
  let release = m_flag(m, "release")

  let target = match @Shim.parse_target(target_raw) {
    Some(t) => t
    None => log.fail("Unknown target '\{target_raw}'", code=2)
  }
  let (project_dir, manifest_path) = resolve_project_and_manifest(
    project_arg, manifest_arg,
  )
  let mut ctx = @Xtool.XtoolContext::load(
    project_dir~,
    manifest_path~,
    xtool_exe=self_exe,
    variant=variant_arg,
  ) catch {
    err => log.fail("Load context failed: \{err}", code=2)
  }
  let initial = ctx.pack(target, release~) catch {
    err => log.fail("Initial dev pack failed: \{err}")
  }
  if log.json {
    println(initial.to_json())
  } else {
    log.ok("dev", "ready: \{initial.target} -> \{initial.artifact_path}")
  }
  if once {
    return
  }

  let dev_state : DevProcessState = {
    desktop_pid: 0L,
    warned_non_runnable: false,
  }
  defer stop_dev_app(dev_state)
  if !no_run {
    match target {
      Workerd =>
        match resolve_wrangler_program() {
          Some(_) => ()
          None =>
            log.fail(
              "dev workerd server unavailable: wrangler not found in PATH (also tried bunx and npx fallbacks)",
              hint="Install wrangler (`npm i -g wrangler` or `bun i -g wrangler`), then retry `mx dev -t workerd`",
              code=1,
            )
        }
      _ => ()
    }
    restart_dev_app(dev_state, target, initial, ctx.manifest, device_id, log)
  }

  log.info("dev", "watching \{ctx.project_dir} (poll=\{poll_ms}ms)...")
  @Dev.run_dev_loop(ctx.project_dir, poll_ms~, max_cycles=0, async fn(
    changed,
    kind,
  ) {
    let changed_str = changed.join(", ")
    match kind {
      NoChange => ()
      GuestOnly =>
        if @Shim.is_js_target(target) ||
          ctx.manifest.entry.model == "holt-guest" ||
          !ctx.manifest.app.assets.is_empty() {
          log.info("dev", "change (GuestOnly, repackaging): \{changed_str}")
          let updated = ctx.pack(target, release~) catch {
            err => {
              log.error("dev guest repack error: \{err}")
              return
            }
          }
          log.ok("dev", "updated \{updated.target} -> \{updated.artifact_path}")
          if !no_run {
            restart_dev_app(
              dev_state,
              target,
              updated,
              ctx.manifest,
              device_id,
              log,
            )
          }
        } else {
          log.debug(
            "dev",
            "change (GuestOnly, skipping native rebuild): \{changed_str}",
          )
        }
      ManifestChanged | NativeRebuild => {
        log.info("dev", "change (\{kind}): \{changed_str}")
        if kind == ManifestChanged {
          let reloaded = @Xtool.XtoolContext::load(
            project_dir~,
            manifest_path~,
            xtool_exe=self_exe,
            variant=variant_arg,
          ) catch {
            err => {
              log.error("manifest reload error: \{err}")
              return
            }
          }
          ctx = reloaded
        }
        let updated = ctx.pack(target, release~) catch {
          err => {
            log.error("dev rebuild error: \{err}")
            return
          }
        }
        log.ok("dev", "updated \{updated.target} -> \{updated.artifact_path}")
        if !no_run {
          restart_dev_app(
            dev_state,
            target,
            updated,
            ctx.manifest,
            device_id,
            log,
          )
        }
      }
    }
  })
}

///|
async fn cmd_run(
  m : @argparse.Matches,
  self_exe : String,
  log : CliLogger,
) -> Unit {
  let device_id = m_opt(m, "device")
  let app_args = m_opts(m, "app-args")
  let outputs = cmd_pack(m, self_exe, log)
  for item in outputs {
    let (tid, artifact, slug, bundle_id) = item
    if tid.has_prefix("macos-") {
      guard @async.platform is MacOS else {
        log.fail(
          "Running \{tid} bundle requires a macOS host (packaged at \{artifact})",
          code=2,
        )
      }
      let inner_bin = join_path(join_path(artifact, "Contents/MacOS"), slug)
      if (@fs.exists(inner_bin) catch { _ => false }) {
        log.info("run", "launching \{inner_bin}")
        let res = @process.run(
          inner_bin,
          app_args[:],
          stdin=Inherit,
          stdout=Inherit,
          stderr=Inherit,
          accepted_exit_code=_ => true,
        ) catch {
          err => log.fail("Failed to run \{inner_bin}: \{err}")
        }
        if res.exit_code != 0 {
          raise CliExit(res.exit_code)
        }
      } else {
        log.ok("run", "packaged bundle ready at \{artifact}")
      }
    } else if tid == "ios-arm64" {
      guard @async.platform is MacOS else {
        log.fail(
          "Deploying to a physical iOS device requires a macOS host with Xcode",
          code=2,
        )
      }
      let mut dev_udid = device_id
      if dev_udid.is_empty() {
        let devs = merge_usbmuxd_devices(@Devices.list_devices())
        for dev in devs {
          if dev.platform == "ios" &&
            dev.kind == "device" &&
            dev.state == "ready" {
            dev_udid = dev.id
            break
          }
        }
      }
      if dev_udid.is_empty() {
        log.fail(
          "No connected physical iOS device found",
          hint="Connect an iPhone/iPad via USB/Wi-Fi, trust this Mac, or pass -d <udid> (check `mx devices`)",
          code=2,
        )
      }
      log.run_child_step(
        1,
        2,
        "Installing",
        "Installed",
        "\{basename_str(artifact)} -> iOS device \{dev_udid}",
        "xcrun",
        [
          "devicectl", "device", "install", "app", "--device", dev_udid, artifact,
        ],
        hint="Ensure the app is signed with a valid Apple Development certificate and [apple.ios].mobileprovision",
      )
      let launch_args : Array[String] = [
        "devicectl", "device", "process", "launch", "--device", dev_udid, bundle_id,
      ]
      if !app_args.is_empty() {
        launch_args.push("--")
        for a in app_args {
          launch_args.push(a)
        }
      }
      log.run_child_step(
        2,
        2,
        "Launching",
        "Launched",
        "\{bundle_id} on iOS device \{dev_udid}",
        "xcrun",
        launch_args,
        hint="Unlock the iOS device and trust the developer profile in Settings -> General -> VPN & Device Management",
      )
    } else if tid.has_prefix("ios-sim-") {
      guard @async.platform is MacOS else {
        log.fail(
          "Running iOS Simulator requires a macOS host with Xcode",
          code=2,
        )
      }
      let mut sim_udid = device_id
      if sim_udid.is_empty() {
        let devs = @Devices.list_devices()
        for dev in devs {
          if dev.platform == "ios" &&
            dev.kind == "simulator" &&
            (dev.state == "ready" || dev.state == "booted") {
            sim_udid = dev.id
            break
          }
        }
      }
      if sim_udid.is_empty() {
        log.fail(
          "No booted iOS Simulator found",
          hint="Pass -d <udid> or boot a simulator in Simulator.app",
          code=2,
        )
      }
      log.run_child_step(
        1,
        2,
        "Installing",
        "Installed",
        "\{basename_str(artifact)} -> Simulator \{sim_udid}",
        "xcrun",
        ["simctl", "install", sim_udid, artifact],
      )
      let sim_launch_args : Array[String] = [
        "simctl", "launch", sim_udid, bundle_id,
      ]
      for a in app_args {
        sim_launch_args.push(a)
      }
      log.run_child_step(
        2,
        2,
        "Launching",
        "Launched",
        "\{bundle_id} on Simulator \{sim_udid}",
        "xcrun",
        sim_launch_args,
      )
    } else if tid.has_prefix("android-") {
      if artifact.to_lower().has_suffix(".aab") {
        log.fail(
          "Cannot deploy Android App Bundle (.aab) directly via adb install",
          hint="Re-run without -f aab (or pass -f apk) for device/emulator deployment",
          code=2,
        )
      }
      let mut dev_id = device_id
      if dev_id.is_empty() {
        let devs = @Devices.list_devices()
        for dev in devs {
          if dev.platform == "android" && dev.state == "ready" {
            dev_id = dev.id
            break
          }
        }
      }
      if dev_id.is_empty() {
        log.fail(
          "No ready Android device/emulator found",
          hint="Start an AVD or pass -d <serial> (check `mx devices`)",
          code=2,
        )
      }
      let adb_bin = discover_adb_bin()
      log.run_child_step(
        1,
        2,
        "Installing",
        "Installed",
        "\{basename_str(artifact)} -> Android \{dev_id}",
        adb_bin,
        ["-s", dev_id, "install", "-r", artifact],
      )
      let pkg_id = sanitize_android_id(bundle_id)
      log.run_child_step(
        2,
        2,
        "Launching",
        "Launched",
        "\{pkg_id} on Android \{dev_id}",
        adb_bin,
        [
          "-s", dev_id, "shell", "monkey", "-p", pkg_id, "-c", "android.intent.category.LAUNCHER",
          "1",
        ],
      )
    } else if tid.has_prefix("windows-") && @async.platform is Windows {
      if artifact.has_suffix(".exe") {
        let res = @process.run(
          artifact,
          app_args[:],
          stdin=Inherit,
          stdout=Inherit,
          stderr=Inherit,
          accepted_exit_code=_ => true,
        ) catch {
          err => log.fail("Failed to run \{artifact}: \{err}")
        }
        if res.exit_code != 0 {
          raise CliExit(res.exit_code)
        }
      } else if artifact.has_suffix(".zip") {
        let run_stage = join_path(parent_dir(artifact), ".run_stage_\{slug}")
        @CoreFfi.fs_remove_all(run_stage) catch {
          _ => ()
        }
        @CoreFfi.fs_extract_zip(artifact, run_stage) catch {
          err => log.fail("Failed to extract \{artifact}: \{err}")
        }
        let exe_path = join_path(run_stage, "\{slug}.exe")
        let res = @process.run(
          exe_path,
          app_args[:],
          cwd=run_stage,
          stdin=Inherit,
          stdout=Inherit,
          stderr=Inherit,
          accepted_exit_code=_ => true,
        ) catch {
          err => log.fail("Failed to run \{exe_path}: \{err}")
        }
        if res.exit_code != 0 {
          raise CliExit(res.exit_code)
        }
      } else {
        log.ok("run", "packaged artifact ready at \{artifact}")
      }
    } else if tid.has_prefix("linux-") &&
      @async.platform is Linux &&
      artifact.has_suffix(".AppImage") {
      let res = @process.run(
        artifact,
        app_args[:],
        stdin=Inherit,
        stdout=Inherit,
        stderr=Inherit,
        accepted_exit_code=_ => true,
      ) catch {
        err => log.fail("Failed to run \{artifact}: \{err}")
      }
      if res.exit_code != 0 {
        raise CliExit(res.exit_code)
      }
    } else if tid == "web" {
      let web_dir = parent_dir(artifact)
      let coop_coep = @CoreFfi.fs_is_file(join_path(web_dir, "_headers")) catch {
        _ => false
      }
      let py_script = build_web_static_server_script(web_dir, 4173, coop_coep)
      log.info("run", "serving \{web_dir} at http://127.0.0.1:4173")
      let res = @process.run(
        "python3",
        ["-c", py_script][:],
        stdin=Inherit,
        stdout=Inherit,
        stderr=Inherit,
        accepted_exit_code=_ => true,
      ) catch {
        err => log.fail("Failed to start web dev server: \{err}")
      }
      if res.exit_code != 0 {
        raise CliExit(res.exit_code)
      }
    } else if tid == "workerd" {
      let worker_dir = parent_dir(artifact)
      log.info("run", "starting wrangler dev in \{worker_dir}")
      let w_args : Array[String] = ["dev", "--local"]
      for a in app_args {
        w_args.push(a)
      }
      let res = @process.run(
        "wrangler",
        w_args[:],
        cwd=worker_dir,
        stdin=Inherit,
        stdout=Inherit,
        stderr=Inherit,
        accepted_exit_code=_ => true,
      ) catch {
        err =>
          log.fail(
            "Failed to run wrangler dev: \{err}",
            hint="Install wrangler (`npm i -g wrangler` or `bun i -g wrangler`) or run the bundled worker at \{artifact}",
          )
      }
      if res.exit_code != 0 {
        raise CliExit(res.exit_code)
      }
    } else if tid == "node" {
      let run_args : Array[String] = [artifact]
      for a in app_args {
        run_args.push(a)
      }
      log.info("run", "node \{artifact}")
      let res = @process.run(
        "node",
        run_args[:],
        stdin=Inherit,
        stdout=Inherit,
        stderr=Inherit,
        accepted_exit_code=_ => true,
      ) catch {
        err => log.fail("Failed to run node: \{err}")
      }
      if res.exit_code != 0 {
        raise CliExit(res.exit_code)
      }
    } else if tid == "bun" {
      let run_args : Array[String] = ["run", artifact]
      for a in app_args {
        run_args.push(a)
      }
      log.info("run", "bun run \{artifact}")
      let res = @process.run(
        "bun",
        run_args[:],
        stdin=Inherit,
        stdout=Inherit,
        stderr=Inherit,
        accepted_exit_code=_ => true,
      ) catch {
        err => log.fail("Failed to run bun: \{err}")
      }
      if res.exit_code != 0 {
        raise CliExit(res.exit_code)
      }
    } else if tid == "hermes" {
      guard @Pack.discover_hermes_bin() is Some(hbin) else {
        log.fail(
          "Hermes runtime not found",
          hint="Set MX_HERMES=/path/to/hermes or install hermes on PATH (artifact ready at \{artifact})",
          code=2,
        )
      }
      let run_args : Array[String] = ["-Xjit=force", artifact]
      for a in app_args {
        run_args.push(a)
      }
      log.info("run", "\{hbin} -Xjit=force \{artifact}")
      let res = @process.run(
        hbin,
        run_args[:],
        stdin=Inherit,
        stdout=Inherit,
        stderr=Inherit,
        accepted_exit_code=_ => true,
      ) catch {
        err => log.fail("Failed to run hermes: \{err}")
      }
      if res.exit_code != 0 {
        raise CliExit(res.exit_code)
      }
    } else if tid == "tsn" {
      log.info("run", "launching \{artifact}")
      let res = @process.run(
        artifact,
        app_args[:],
        stdin=Inherit,
        stdout=Inherit,
        stderr=Inherit,
        accepted_exit_code=_ => true,
      ) catch {
        err => log.fail("Failed to run tsn binary \{artifact}: \{err}")
      }
      if res.exit_code != 0 {
        raise CliExit(res.exit_code)
      }
    } else {
      log.ok("run", "packaged artifact ready at \{artifact}")
    }
  }
}
