///|
/// Main entrypoint for `mx` (`opraying/xtool`).
/// Dispatches `argv[0]` compiler shims (`cc`/`ar`/`ranlib`) immediately with
/// zero overhead, then delegates CLI parsing to `moonbitlang/core/argparse`.

///|
extern "C" fn c_exit(code : Int32) -> Unit = "exit"

///|
async fn default_host_target_raw() -> String {
  let arch = @Build.detect_host_arch()
  if @async.platform is MacOS {
    "macos-\{arch}"
  } else if @async.platform is Windows {
    "windows-\{arch}"
  } else if @async.platform is Linux {
    "linux-\{arch}"
  } else {
    "macos-arm64"
  }
}

///|
fn is_abs_path(path : String) -> Bool {
  if path.has_prefix("/") || path.has_prefix("\\") {
    return true
  }
  if path.length() >= 3 {
    let c0 = path[0].unsafe_to_char()
    let c1 = path[1].unsafe_to_char()
    let c2 = path[2].unsafe_to_char()
    let is_alpha = (c0 >= 'A' && c0 <= 'Z') || (c0 >= 'a' && c0 <= 'z')
    if is_alpha && c1 == ':' && (c2 == '/' || c2 == '\\') {
      return true
    }
  }
  false
}

///|
fn join_path(a : String, b : String) -> String {
  if a.is_empty() {
    return b
  }
  if b.is_empty() {
    return a
  }
  if is_abs_path(b) {
    return b
  }
  if a.has_suffix("/") {
    "\{a}\{b}"
  } else {
    "\{a}/\{b}"
  }
}

///|
fn parent_dir(path : String) -> String {
  let norm = path.replace_all(old="\\", new="/")
  match norm.rev_find("/") {
    Some(0) => "/"
    Some(i) => norm[:i].to_owned()
    None => "."
  }
}

///|
fn sanitize_slug(raw : String) -> String {
  let buf = StringBuilder()
  let mut last_dash = false
  for ch in raw.to_lower() {
    let ok = (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9')
    if ok {
      buf.write_char(ch)
      last_dash = false
    } else if !last_dash && buf.to_string().length() > 0 {
      buf.write_char('-')
      last_dash = true
    }
  }
  let s = buf.to_string()
  if s.has_suffix("-") && s.length() > 1 {
    s[:s.length() - 1].to_owned()
  } else if s.is_empty() {
    "mbt-app"
  } else {
    s
  }
}

///|
fn sanitize_android_id(raw : String) -> String {
  let buf = StringBuilder()
  for ch in raw {
    if ch == '-' {
      buf.write_char('_')
    } else {
      buf.write_char(ch)
    }
  }
  buf.to_string()
}

///|
fn basename_str(path : String) -> String {
  match path.rev_find("/") {
    Some(i) => path[i + 1:].to_owned()
    None => path
  }
}

///|
async fn resolve_self_exe(argv0 : String) -> String {
  let norm = argv0.replace_all(old="\\", new="/")
  if norm.contains("/") {
    return @fs.realpath(argv0) catch { _ => argv0 }
  }
  match @env.get_env_var("PATH") {
    Some(path_env) => {
      let sep = if @async.platform is Windows { ";" } else { ":" }
      let suffixes : Array[String] = if @async.platform is Windows &&
        !argv0.has_suffix(".exe") &&
        !argv0.has_suffix(".bat") &&
        !argv0.has_suffix(".cmd") {
        ["", ".exe", ".bat", ".cmd"]
      } else {
        [""]
      }
      for dir_view in path_env.split(sep) {
        let dir = dir_view.trim().to_owned()
        if dir.is_empty() {
          continue
        }
        for ext in suffixes {
          let cand = join_path(dir, "\{argv0}\{ext}")
          if (@fs.exists(cand) catch { _ => false }) {
            return @fs.realpath(cand) catch { _ => cand }
          }
        }
      }
      argv0
    }
    None => argv0
  }
}

///|
fn parse_targets_csv(
  raw : String,
  log : CliLogger,
) -> Array[@Shim.TargetTriple] {
  let out : Array[@Shim.TargetTriple] = []
  for part in raw.split(",") {
    let s = part.trim().to_owned()
    if s.is_empty() {
      continue
    }
    match @Shim.parse_target(s) {
      Some(t) => out.push(t)
      None =>
        log.fail(
          "Unknown target '\{s}'",
          hint="Supported: macos-arm64, macos-x86_64, ios-arm64, ios-sim-arm64, android-arm64, android-x86_64, linux-x86_64, linux-arm64, windows-x86_64, windows-arm64, web, workerd, node, bun, hermes, tsn",
          code=2,
        )
    }
  }
  if out.is_empty() {
    log.fail("No targets specified", hint="Pass -t <triple>", code=2)
  }
  out
}

///|
fn resolve_project_and_manifest(
  project_arg : String,
  manifest_arg : String,
) -> (String, String) {
  let cwd = @env.current_dir().unwrap_or(".")
  if !manifest_arg.is_empty() {
    let abs_m = if is_abs_path(manifest_arg) {
      manifest_arg
    } else {
      join_path(cwd, manifest_arg)
    }
    let proj = if !project_arg.is_empty() {
      if is_abs_path(project_arg) {
        project_arg
      } else {
        join_path(cwd, project_arg)
      }
    } else {
      parent_dir(abs_m)
    }
    (proj, abs_m)
  } else {
    let proj = if project_arg.is_empty() {
      cwd
    } else if is_abs_path(project_arg) {
      project_arg
    } else {
      join_path(cwd, project_arg)
    }
    (proj, join_path(proj, "mx.toml"))
  }
}

///|
fn parse_positive_int32(raw : String, label : String, log : CliLogger) -> Int32 {
  let mut acc : Int64 = 0L
  let mut seen = false
  for ch in raw.trim() {
    if ch >= '0' && ch <= '9' {
      acc = acc * 10L + (ch.to_int() - '0'.to_int()).to_int64()
      if acc > 86_400_000L {
        log.fail("\{label} value '\{raw}' exceeds maximum (86400000)", code=2)
      }
      seen = true
    } else {
      log.fail("Invalid integer for \{label}: '\{raw}'", code=2)
    }
  }
  if seen && acc > 0L {
    acc.to_int()
  } else {
    log.fail("\{label} must be a positive integer (got '\{raw}')", code=2)
  }
}

///|
fn split_addon_arg(raw : String) -> (String, String) {
  let has_win_drive = if raw.length() >= 3 {
    let c0 = raw[0].unsafe_to_char()
    let c1 = raw[1].unsafe_to_char()
    ((c0 >= 'A' && c0 <= 'Z') || (c0 >= 'a' && c0 <= 'z')) && c1 == ':'
  } else {
    false
  }
  let search_from = if has_win_drive { raw[2:].to_owned() } else { raw }
  match search_from.rev_find(":") {
    Some(rel_pos) => {
      let pos = if has_win_drive { rel_pos + 2 } else { rel_pos }
      (raw[:pos].to_owned(), raw[pos + 1:].to_owned())
    }
    None => (raw, basename_str(raw))
  }
}

///|
async fn cmd_doctor(m : @argparse.Matches, log : CliLogger) -> Unit {
  let target_filter = m_opt_some(m, "target")
  log.debug("doctor", "probing host toolchains and SDK caches")
  let report = @Doctor.run_doctor(target_filter)
  if log.json {
    println(@Doctor.format_doctor_json(report))
  } else {
    log.print_report(@Doctor.format_doctor_text(report))
  }
}

///|
async fn cmd_check(
  m : @argparse.Matches,
  self_exe : String,
  log : CliLogger,
) -> Unit {
  let target_filter = m_opt_some(m, "target")
  let project_arg = m_opt(m, "project")
  let manifest_arg = m_opt(m, "manifest")
  let out_dir_arg = m_opt(m, "out")
  let strict = m_flag(m, "strict")
  let variant = m_opt(m, "variant")
  let (project_dir, manifest_path) = resolve_project_and_manifest(
    project_arg, manifest_arg,
  )
  log.debug("check", "project=\{project_dir} manifest=\{manifest_path}")
  let ctx = @Xtool.XtoolContext::load(
    project_dir~,
    manifest_path~,
    out_dir=out_dir_arg,
    xtool_exe=self_exe,
    variant~,
  ) catch {
    err => log.fail("Load context failed: \{err}", code=2)
  }
  let report = ctx.check(target_filter~)
  if log.json {
    println(report.to_json())
  } else {
    log.print_check_card(report, project_dir)
  }
  if report.error_count() > 0 || (strict && report.warn_count() > 0) {
    c_exit(1)
  }
}

///|
fn cmd_inspect(m : @argparse.Matches, log : CliLogger) -> Unit {
  let target_path = m_opt(m, "path")
  let to_xml_path = m_opt(m, "to-xml")
  let to_bin_path = m_opt(m, "to-binary")
  if !to_xml_path.is_empty() {
    @Xtool.convert_plist_file(target_path, to_xml_path, false) catch {
      err => log.fail("\{err}", code=1)
    }
    if log.json {
      println(
        Json::object({
          "ok": Json::boolean(true),
          "src": Json::string(target_path),
          "dst": Json::string(to_xml_path),
          "format": Json::string("xml"),
        }).stringify(indent=2),
      )
    } else {
      log.ok("convert", "'\{target_path}' -> XML plist '\{to_xml_path}'")
    }
    return
  }
  if !to_bin_path.is_empty() {
    @Xtool.convert_plist_file(target_path, to_bin_path, true) catch {
      err => log.fail("\{err}", code=1)
    }
    if log.json {
      println(
        Json::object({
          "ok": Json::boolean(true),
          "src": Json::string(target_path),
          "dst": Json::string(to_bin_path),
          "format": Json::string("bplist00"),
        }).stringify(indent=2),
      )
    } else {
      log.ok("convert", "'\{target_path}' -> binary bplist00 '\{to_bin_path}'")
    }
    return
  }
  let report = @Xtool.inspect_artifact(target_path) catch {
    err => log.fail("\{err}", code=1)
  }
  if log.json {
    println(report.to_json())
  } else {
    log.print_inspect_card(report)
  }
}

///|
async fn cmd_new(m : @argparse.Matches, log : CliLogger) -> Unit {
  let dir = m_opt(m, "dir")
  let mut name = m_opt(m, "name")
  let mut slug = m_opt(m, "slug")
  let mut app_id = m_opt(m, "id")
  let mut clean_dir = dir.trim().to_owned()
  while clean_dir.length() > 1 &&
        (clean_dir.has_suffix("/") || clean_dir.has_suffix("\\")) {
    clean_dir = clean_dir[:clean_dir.length() - 1].to_owned()
  }
  let base = basename_str(clean_dir)
  if name.is_empty() {
    name = if base.is_empty() || base == "." { "mbt-app" } else { base }
  }
  slug = if slug.is_empty() { sanitize_slug(name) } else { sanitize_slug(slug) }
  if app_id.is_empty() {
    app_id = "com.opraying.\{sanitize_android_id(slug)}"
  }
  @fs.mkdir(dir, recursive=true, allow_existing=true) catch {
    err => log.fail("Failed to create '\{dir}': \{err}")
  }
  let app_dir = join_path(dir, "app")
  @fs.mkdir(app_dir, recursive=true, allow_existing=true) catch {
    err => log.fail("Failed to create '\{app_dir}': \{err}")
  }
  let moon_mod_full = "name = \"opraying/\{slug}\"\nversion = \"0.1.0\"\nlicense = \"Apache-2.0\"\npreferred_target = \"native\"\nsupported_targets = \"native+js\"\n"
  let moon_pkg =
    #|pkgtype(kind: "executable")
    #|
    #|supported_targets = "native+js"
    #|
  let main_mbt =
    #|///|
    #|fn main {
    #|  println("Hello from mx cross-platform MoonBit app!")
    #|}
    #|
  let gitignore =
    #|_build/
    #|.mooncakes/
    #|dist/
    #|scratchpad/
    #|
  let toml = @Manifest.default_manifest_toml(name, slug, app_id)
  @fs.write_text(
    join_path(dir, "moon.mod"),
    moon_mod_full,
    create_mode=CreateOrTruncate,
  ) catch {
    err => log.fail("write moon.mod: \{err}")
  }
  @fs.write_text(
    join_path(app_dir, "moon.pkg"),
    moon_pkg,
    create_mode=CreateOrTruncate,
  ) catch {
    err => log.fail("write app/moon.pkg: \{err}")
  }
  @fs.write_text(
    join_path(app_dir, "main.mbt"),
    main_mbt,
    create_mode=CreateOrTruncate,
  ) catch {
    err => log.fail("write app/main.mbt: \{err}")
  }
  @fs.write_text(
    join_path(dir, ".gitignore"),
    gitignore,
    create_mode=CreateOrTruncate,
  ) catch {
    err => log.fail("write .gitignore: \{err}")
  }
  @fs.write_text(join_path(dir, "mx.toml"), toml, create_mode=CreateOrTruncate) catch {
    err => log.fail("write mx.toml: \{err}")
  }
  if log.json {
    println(
      Json::object({
        "ok": Json::boolean(true),
        "dir": Json::string(dir),
        "id": Json::string(app_id),
        "slug": Json::string(slug),
      }).stringify(indent=2),
    )
  } else {
    log.ok("new", "Created app scaffold at \{dir} (id=\{app_id}, slug=\{slug})")
  }
}

///|
async fn cmd_build(
  m : @argparse.Matches,
  self_exe : String,
  log : CliLogger,
) -> Unit {
  let targets_raw = match m_opt_some(m, "target") {
    Some(v) => v
    None => default_host_target_raw()
  }
  let opt_size = m_flag(m, "size")
  let release = m_flag(m, "release") || opt_size
  let use_ccache = !m_flag(m, "no-ccache")
  let project_arg = m_opt(m, "project")
  let manifest_arg = m_opt(m, "manifest")
  let variant = m_opt(m, "variant")
  let stub_libs = m_opts(m, "stub-lib")

  let (project_dir, manifest_path) = resolve_project_and_manifest(
    project_arg, manifest_arg,
  )
  log.debug(
    "build",
    "project=\{project_dir} release=\{release} opt_size=\{opt_size} ccache=\{use_ccache}",
  )
  let ctx = @Xtool.XtoolContext::load(
    project_dir~,
    manifest_path~,
    xtool_exe=self_exe,
    use_ccache~,
    variant~,
  ) catch {
    err => log.fail("Load context failed: \{err}", code=2)
  }
  let targets = parse_targets_csv(targets_raw, log)
  let mode_label = if opt_size {
    "size"
  } else if release {
    "release"
  } else {
    "debug"
  }
  log.banner(
    "build",
    "\{ctx.manifest.app.name} v\{ctx.manifest.app.version}",
    meta="\{mode_label} · \{targets.length()} target(s)",
  )
  let total_steps = targets.length()
  let results : Array[@Build.BuildResult] = []
  if total_steps == 1 {
    let target = targets[0]
    let tid = @Shim.target_id(target)
    log.step_live(1, 1, "Compiling", "\{tid} (\{mode_label})…")
    let res = ctx.build(target, release~, opt_size~, stub_libs~, quiet=true) catch {
      err => log.fail("\{err}")
    }
    results.push(res)
    log.step_done(1, 1, "Compiled", tid, res.elapsed_ms)
    let sz = dir_size_bytes(res.artifact_path, 0)
    let sz_tag = if sz >= 0L {
      "  \{log.dim("(\{format_bytes(sz)})")}"
    } else {
      ""
    }
    log.kv("binary", "\{res.artifact_path}\{sz_tag}")
    let lp = join_path(res.target_dir, "build.log")
    let has_log = @CoreFfi.fs_is_file(lp) catch { _ => false }
    log.emit_build_diagnostics(
      res.stdout,
      res.stderr,
      log_path=if has_log { lp } else { "" },
    )
  } else {
    let t0 = @CoreFfi.monotonic_ms()
    log.info("build", "compiling \{total_steps} targets in parallel…")
    let slots : Array[Result[@Build.BuildResult, @Xtool.XtoolError]?] = Array::make(
      total_steps,
      None,
    )
    @async.with_task_group(group => {
      for idx, target in targets {
        group.spawn_bg(() => {
          slots[idx] = Some(
            Ok(ctx.build(target, release~, opt_size~, stub_libs~, quiet=true)) catch {
              err => Err(err)
            },
          )
        })
      }
    }) catch {
      err => log.fail("Parallel build failed: \{err}")
    }
    for idx, slot in slots {
      let tid = @Shim.target_id(targets[idx])
      match slot {
        Some(Ok(res)) => {
          results.push(res)
          log.step_done(idx + 1, total_steps, "Compiled", tid, res.elapsed_ms)
          let sz = dir_size_bytes(res.artifact_path, 0)
          let sz_tag = if sz >= 0L {
            "  \{log.dim("(\{format_bytes(sz)})")}"
          } else {
            ""
          }
          log.kv("binary", "\{res.artifact_path}\{sz_tag}")
          let lp = join_path(res.target_dir, "build.log")
          let has_log = @CoreFfi.fs_is_file(lp) catch { _ => false }
          log.emit_build_diagnostics(
            res.stdout,
            res.stderr,
            log_path=if has_log { lp } else { "" },
          )
        }
        Some(Err(err)) => log.fail("\{err}")
        None => log.fail("Build task for \{tid} did not complete")
      }
    }
    log.ok(
      "built",
      "\{total_steps} targets in \{format_duration_ms(@CoreFfi.monotonic_ms() - t0)}",
    )
  }
  if log.json {
    println(@Xtool.format_build_results_json(results))
  }
}

///|
async fn cmd_pack(
  m : @argparse.Matches,
  self_exe : String,
  log : CliLogger,
) -> Array[(String, String, String, String)] {
  let targets_raw = match m_opt_some(m, "target") {
    Some(v) => v
    None => default_host_target_raw()
  }
  let format_override = m_opt(m, "format")
  let opt_size = m_flag(m, "size")
  let release = m_flag(m, "release") || opt_size
  let strip_symbols : Bool? = if m_flag(m, "no-strip") ||
    m_flag(m, "keep-symbols") {
    Some(false)
  } else if m_flag(m, "strip") {
    Some(true)
  } else {
    None
  }
  let project_arg = m_opt(m, "project")
  let manifest_arg = m_opt(m, "manifest")
  let out_dir_arg = m_opt(m, "out")
  let variant = m_opt(m, "variant")
  let skip_codesign = m_flag(m, "skip-codesign")
  let use_ccache = !m_flag(m, "no-ccache")
  let stub_libs = m_opts(m, "stub-lib")

  let (project_dir, manifest_path) = resolve_project_and_manifest(
    project_arg, manifest_arg,
  )
  log.debug(
    "pack",
    "project=\{project_dir} out=\{out_dir_arg} release=\{release} opt_size=\{opt_size}",
  )
  let ctx = @Xtool.XtoolContext::load(
    project_dir~,
    manifest_path~,
    out_dir=out_dir_arg,
    xtool_exe=self_exe,
    use_ccache~,
    variant~,
  ) catch {
    err => log.fail("Load context failed: \{err}", code=2)
  }
  let summaries : Array[@Xtool.PackSummary] = []
  let outputs : Array[(String, String, String, String)] = []

  let mode_label = if opt_size {
    "size"
  } else if release {
    "release"
  } else {
    "debug"
  }
  let fmt_tag = if format_override.is_empty() {
    "default"
  } else {
    format_override
  }

  if targets_raw.trim().to_owned().to_lower() == "macos-universal" {
    log.banner(
      "pack",
      "\{ctx.manifest.app.name} v\{ctx.manifest.app.version}",
      meta="macos-universal · \{mode_label} · \{fmt_tag}",
    )
    let t0 = @CoreFfi.monotonic_ms()
    let has_wrap = format_override == "dmg" ||
      format_override == "macos-dmg" ||
      format_override == "pkg" ||
      format_override == "macos-pkg"
    let total_steps = if has_wrap {
      if skip_codesign {
        3
      } else {
        4
      }
    } else if skip_codesign {
      2
    } else {
      3
    }
    let summary = ctx.pack_macos_universal(
      format=format_override,
      release~,
      opt_size~,
      strip_symbols~,
      skip_codesign~,
      quiet=true,
      on_phase=Some(fn(phase) {
        match phase {
          "build-universal" =>
            log.step_live(
              1, total_steps, "Building", "macos-arm64 + macos-x86_64 in parallel…",
            )
          "merge" =>
            log.step_live(2, total_steps, "Merging", "lipo universal binary…")
          "sign" =>
            log.step_live(3, total_steps, "Signing", "universal .app bundle…")
          "dmg" => log.step_live(total_steps, total_steps, "Imaging", ".dmg…")
          "pkg" =>
            log.step_live(
              total_steps, total_steps, "Packaging", "installer .pkg…",
            )
          _ => ()
        }
      }),
      on_stage_done=Some(fn(stage, ms) {
        match stage {
          "build-universal" =>
            log.step_done(
              1, total_steps, "Built", "macos-arm64 + macos-x86_64", ms,
            )
          "merge" =>
            log.step_done(2, total_steps, "Merged", "lipo universal binary", ms)
          "sign" =>
            log.step_done(3, total_steps, "Signed", "universal .app bundle", ms)
          "dmg" => log.step_done(total_steps, total_steps, "Imaged", ".dmg", ms)
          "pkg" =>
            log.step_done(
              total_steps, total_steps, "Packaged", "installer .pkg", ms,
            )
          _ => ()
        }
      }),
    ) catch {
      err => log.fail("\{err}")
    }
    summaries.push(summary)
    log.print_pack_summary(summary, @CoreFfi.monotonic_ms() - t0)
    outputs.push(
      (summary.target, summary.artifact_path, summary.slug, summary.bundle_id),
    )
    if log.json {
      println(@Xtool.format_pack_summaries_json(summaries))
    }
    return outputs
  }

  if targets_raw.trim().to_owned().to_lower() == "android-universal" {
    let eff_fmt = if format_override.is_empty() {
      "aab"
    } else {
      format_override
    }
    log.banner(
      "pack",
      "\{ctx.manifest.app.name} v\{ctx.manifest.app.version}",
      meta="android-universal · \{mode_label} · \{eff_fmt}",
    )
    let t0 = @CoreFfi.monotonic_ms()
    let effective_release = release || opt_size
    let will_strip = strip_symbols.unwrap_or(effective_release)
    let total_steps = if will_strip { 3 } else { 2 }
    let summary = ctx.pack_android_universal(
      format=eff_fmt,
      release~,
      opt_size~,
      strip_symbols~,
      quiet=true,
      on_phase=Some(fn(phase) {
        match phase {
          "build-universal" =>
            log.step_live(
              1, total_steps, "Building", "android-arm64 + android-x86_64 in parallel…",
            )
          "strip" =>
            log.step_live(2, total_steps, "Stripping", "native .so slices…")
          "bundle" =>
            log.step_live(
              total_steps,
              total_steps,
              "Packaging",
              "multi-ABI \{eff_fmt}…",
            )
          _ => ()
        }
      }),
      on_stage_done=Some(fn(stage, ms) {
        match stage {
          "build-universal" =>
            log.step_done(
              1, total_steps, "Built", "android-arm64 + android-x86_64", ms,
            )
          "strip" =>
            log.step_done(2, total_steps, "Stripped", "native .so slices", ms)
          "bundle" =>
            log.step_done(
              total_steps,
              total_steps,
              "Packaged",
              "multi-ABI \{eff_fmt}",
              ms,
            )
          _ => ()
        }
      }),
    ) catch {
      err => log.fail("\{err}")
    }
    summaries.push(summary)
    log.print_pack_summary(summary, @CoreFfi.monotonic_ms() - t0)
    outputs.push(
      (summary.target, summary.artifact_path, summary.slug, summary.bundle_id),
    )
    if log.json {
      println(@Xtool.format_pack_summaries_json(summaries))
    }
    return outputs
  }

  let targets = parse_targets_csv(targets_raw, log)
  log.banner(
    "pack",
    "\{ctx.manifest.app.name} v\{ctx.manifest.app.version}",
    meta="\{mode_label} · \{targets.length()} target(s)",
  )

  if targets.length() == 1 {
    let target = targets[0]
    let tid = @Shim.target_id(target)
    let t0 = @CoreFfi.monotonic_ms()
    let has_wrap = format_override == "dmg" ||
      format_override == "macos-dmg" ||
      format_override == "pkg" ||
      format_override == "macos-pkg"
    let will_strip = strip_symbols.unwrap_or(release || opt_size) &&
      !@Shim.is_js_target(target) &&
      !(target is (WindowsX86_64 | WindowsArm64))
    let total_steps = 2 +
      (if will_strip { 1 } else { 0 }) +
      (if has_wrap { 1 } else { 0 })
    let bundle_idx = if will_strip { 3 } else { 2 }
    let summary = ctx.pack(
      target,
      format=format_override,
      release~,
      opt_size~,
      strip_symbols~,
      skip_codesign~,
      stub_libs~,
      quiet=true,
      on_phase=Some(fn(phase) {
        match phase {
          "build" =>
            log.step_live(
              1,
              total_steps,
              "Compiling",
              "\{tid} (\{mode_label})…",
            )
          "strip" =>
            log.step_live(2, total_steps, "Stripping", "debug symbols…")
          "bundle" =>
            log.step_live(
              bundle_idx,
              total_steps,
              "Bundling",
              "\{tid} (\{fmt_tag})…",
            )
          "inject" =>
            log.step_live(1, 1, "Injecting", "Holt guest into \{tid} shell…")
          "dmg" =>
            log.step_live(total_steps, total_steps, "Imaging", ".dmg image…")
          "pkg" =>
            log.step_live(
              total_steps, total_steps, "Packaging", "macOS .pkg installer…",
            )
          _ => ()
        }
      }),
      on_stage_done=Some(fn(stage, ms) {
        match stage {
          "build" =>
            log.step_done(
              1,
              total_steps,
              "Compiled",
              "\{tid} (\{mode_label})",
              ms,
            )
          "strip" =>
            log.step_done(
              2, total_steps, "Stripped", "debug symbols -> symbols/", ms,
            )
          "strip (cached)" =>
            log.step_done(
              2, total_steps, "Stripped", "debug symbols (cached)", ms,
            )
          "bundle" =>
            log.step_done(
              bundle_idx,
              total_steps,
              "Bundled",
              "\{tid} (\{fmt_tag})",
              ms,
            )
          "inject" => log.step_done(1, 1, "Injected", "Holt guest (\{tid})", ms)
          "dmg" =>
            log.step_done(total_steps, total_steps, "Imaged", "macOS .dmg", ms)
          "pkg" =>
            log.step_done(
              total_steps, total_steps, "Packaged", "macOS .pkg installer", ms,
            )
          _ => ()
        }
      }),
    ) catch {
      err => log.fail("\{err}")
    }
    summaries.push(summary)
    log.print_pack_summary(summary, @CoreFfi.monotonic_ms() - t0)
    outputs.push(
      (summary.target, summary.artifact_path, summary.slug, summary.bundle_id),
    )
  } else {
    let t0 = @CoreFfi.monotonic_ms()
    log.info("pack", "packaging \{targets.length()} targets in parallel…")
    let slots : Array[(Result[@Xtool.PackSummary, @Xtool.XtoolError]?, Int64)] = Array::make(
      targets.length(),
      (None, 0L),
    )
    @async.with_task_group(group => {
      for idx, target in targets {
        group.spawn_bg(() => {
          let st0 = @CoreFfi.monotonic_ms()
          let res = Ok(
            ctx.pack(
              target,
              format=format_override,
              release~,
              opt_size~,
              strip_symbols~,
              skip_codesign~,
              stub_libs~,
              quiet=true,
            ),
          ) catch {
            err => Err(err)
          }
          slots[idx] = (Some(res), @CoreFfi.monotonic_ms() - st0)
        })
      }
    }) catch {
      err => log.fail("Parallel pack failed: \{err}")
    }
    for idx, pair in slots {
      let tid = @Shim.target_id(targets[idx])
      match pair.0 {
        Some(Ok(summary)) => {
          summaries.push(summary)
          log.print_pack_summary(summary, pair.1)
          outputs.push(
            (
              summary.target,
              summary.artifact_path,
              summary.slug,
              summary.bundle_id,
            ),
          )
        }
        Some(Err(err)) => log.fail("\{err}")
        None => log.fail("Pack task for \{tid} did not complete")
      }
    }
    log.ok(
      "packed",
      "\{targets.length()} targets in \{format_duration_ms(@CoreFfi.monotonic_ms() - t0)}",
    )
  }
  if log.json {
    println(@Xtool.format_pack_summaries_json(summaries))
  }
  outputs
}

///|
fn cmd_inject(m : @argparse.Matches, log : CliLogger) -> Unit {
  let shell_binary = m_opt(m, "shell")
  let target = m_opt(m, "target")
  let app_name = m_opt(m, "name")
  let slug = m_opt(m, "slug")
  let bundle_id = m_opt(m, "id")
  let version = match m_opt_some(m, "version") {
    Some(v) => v
    None => "0.1.0"
  }
  let boot_path = m_opt(m, "boot")
  let jsbundle_path = m_opt_some(m, "jsbundle")
  let hbc_map_path = m_opt_some(m, "hbc-map")
  let embed_trailer = m_flag(m, "embed-trailer")
  let addon_files : Array[(String, String)] = []
  for raw_addon in m_opts(m, "addon") {
    addon_files.push(split_addon_arg(raw_addon))
  }
  let out_dir = match m_opt_some(m, "out") {
    Some(v) => v
    None => "dist/holt"
  }
  let icon_png = m_opt_some(m, "icon")
  let format = m_opt(m, "format")
  let skip_codesign = m_flag(m, "skip-codesign")
  let winappsdk_root = m_opt_some(m, "winappsdk-dir")
  let winappsdk_mode = match m_opt_some(m, "winappsdk-mode") {
    Some(v) => v
    None => "self-contained"
  }
  let winappsdk_profile = match m_opt_some(m, "winappsdk-profile") {
    Some(v) => v
    None => "ui"
  }

  let boot_json = @CoreFfi.fs_read_text(boot_path) catch {
    err => log.fail("Failed to read boot.json '\{boot_path}': \{err}")
  }
  let spec = @Holt.ShellInjectSpec::new(
    shell_binary~,
    target~,
    app_name~,
    bundle_id~,
    boot_json~,
    out_dir~,
    slug~,
    version~,
    jsbundle_path~,
    hbc_map_path~,
    embed_trailer~,
    addon_files~,
    icon_png~,
    format~,
    skip_codesign~,
    winappsdk_root~,
    winappsdk_mode~,
    winappsdk_profile~,
  )
  let res = @Holt.inject_shell(spec) catch {
    err => log.fail("inject failed: \{err}")
  }
  if log.json {
    println(res.to_json())
  } else {
    log.ok(
      "injected",
      "Holt shell (\{res.format}) -> \{res.artifact_path} (trailer_embedded=\{res.trailer_embedded})",
    )
  }
}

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
      let pid = @CoreFfi.spawn_bg(
        "wrangler",
        ["dev", "--local", "--port", wport],
        cwd=worker_dir,
      ) catch {
        err => {
          if !state.warned_non_runnable {
            state.warned_non_runnable = true
            log.warn(
              "dev workerd server skipped (wrangler not available: \{err})",
            )
          }
          return
        }
      }
      state.desktop_pid = pid
      log.ok(
        "dev",
        "running wrangler dev pid=\{pid} (port=\{wport}, \{worker_dir})",
      )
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
          c_exit(res.exit_code)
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
          c_exit(res.exit_code)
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
          c_exit(res.exit_code)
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
        c_exit(res.exit_code)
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
        c_exit(res.exit_code)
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
            hint="Install wrangler (`npm i -g wrangler`) or run the bundled worker at \{artifact}",
          )
      }
      if res.exit_code != 0 {
        c_exit(res.exit_code)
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
        c_exit(res.exit_code)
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
        c_exit(res.exit_code)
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
        c_exit(res.exit_code)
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
        c_exit(res.exit_code)
      }
    } else {
      log.ok("run", "packaged artifact ready at \{artifact}")
    }
  }
}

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
fn cmd_sign(m : @argparse.Matches, log : CliLogger) -> Unit {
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
  let p12_path = match m_opt_some(m, "p12") {
    Some(v) => Some(v)
    None => sign_env_opt("MX_APPLE_P12")
  }
  let p12_password = match m_opt_some(m, "password") {
    Some(v) => Some(v)
    None =>
      match @env.get_env_var("MX_APPLE_P12_PASSWORD") {
        Some(v) if !v.is_empty() => Some(v)
        _ => None
      }
  }
  let cert_pem_path = match m_opt_some(m, "cert-pem") {
    Some(v) => Some(v)
    None => sign_env_opt("MX_APPLE_CERT_PEM")
  }
  let key_pem_path = match m_opt_some(m, "key-pem") {
    Some(v) => Some(v)
    None => sign_env_opt("MX_APPLE_KEY_PEM")
  }
  let entitlements_path = m_opt_some(m, "entitlements")
  let identifier = m_opt_some(m, "identifier")
  let hardened_runtime = m_flag(m, "hardened")
  let identity = if p12_path is Some(_) {
    "p12"
  } else if cert_pem_path is Some(_) || key_pem_path is Some(_) {
    "pem"
  } else {
    "adhoc"
  }
  let is_apple_container = low_path.has_suffix(".dmg") ||
    low_path.has_suffix(".pkg") ||
    low_path.has_suffix(".zip")
  if !verify_only && !is_apple_container {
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

///|
async fn main {
  let argv = @env.args()
  // Fast-path: compiler shim (`cc`/`ar`/`ranlib`) accepts arbitrary clang args,
  // so it MUST bypass argparse completely.
  if @Shim.run_shim_if_invoked(argv) is Some(code) {
    if code != 0 {
      c_exit(code)
    }
    return
  }

  let self_exe = if argv.length() > 0 {
    resolve_self_exe(argv[0])
  } else {
    "mx"
  }
  let env_vars = @env.get_env_vars()
  let cli_args : Array[String] = []
  for i in 1..<argv.length() {
    cli_args.push(argv[i])
  }

  let cmd = build_cli_command()
  match cmd.parse_outcome(argv=cli_args[:], env=env_vars) {
    Help(text) => println(text)
    Version(text) => println(text)
    Failed(err) => {
      let json_req = has_cli_flag_before_sep(cli_args, "--json")
      let no_color = has_cli_flag_before_sep(cli_args, "--no-color")
      let fallback_log : CliLogger = {
        color: detect_color_enabled(
          no_color,
          json_req,
          env_vars,
          is_tty=@CoreFfi.stderr_is_tty(),
        ),
        stdout_color: detect_color_enabled(
          no_color,
          json_req,
          env_vars,
          is_tty=@CoreFfi.stdout_is_tty(),
        ),
        is_tty: @CoreFfi.stderr_is_tty(),
        quiet: false,
        verbose: 0,
        json: json_req,
      }
      if json_req {
        fallback_log.fail("\{err}", code=2)
      } else {
        fallback_log.error("\{err}")
        c_exit(2)
      }
    }
    Parsed(root_matches) => {
      let log = CliLogger::from_matches(root_matches, env_vars)
      match root_matches.subcommand {
        Some(("version", _)) =>
          if log.json {
            println(
              Json::object({
                "version": Json::string(@Xtool.version()),
                "core": Json::string(@CoreFfi.core_version()),
              }).stringify(indent=2),
            )
          } else if log.stdout_color {
            println(
              "\{log.ostyle("1;36", "mx")} \{log.ostyle("1", @Xtool.version())} \{log.ostyle("2", "(core: \{@CoreFfi.core_version()})")}",
            )
          } else {
            println("mx \{@Xtool.version()} (core: \{@CoreFfi.core_version()})")
          }
        Some(("doctor", sub)) => cmd_doctor(sub, log)
        Some(("check", sub)) => cmd_check(sub, self_exe, log)
        Some(("inspect", sub)) => cmd_inspect(sub, log)
        Some(("devices", _)) => cmd_devices(log)
        Some(("sdk", sub)) => cmd_sdk(sub, log)
        Some(("new", sub)) => cmd_new(sub, log)
        Some(("build", sub)) => cmd_build(sub, self_exe, log)
        Some(("pack", sub)) => {
          let _ = cmd_pack(sub, self_exe, log)
        }
        Some(("inject", sub)) => cmd_inject(sub, log)
        Some(("dev", sub)) => cmd_dev(sub, self_exe, log)
        Some(("sign", sub)) => cmd_sign(sub, log)
        Some(("run", sub)) => cmd_run(sub, self_exe, log)
        Some(("symbolize", sub)) => cmd_symbolize(sub, log)
        Some(("cap-gen", sub)) => cmd_cap_gen(sub, log)
        Some(("linux-stubs", sub)) => cmd_linux_stubs(sub, log)
        _ => println(cmd.render_help().trim_end())
      }
    }
  }
}
