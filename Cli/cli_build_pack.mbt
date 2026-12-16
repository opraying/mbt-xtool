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
) -> Array[@Shim.TargetTriple] raise CliExit {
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
    let jsonc_cand = join_path(proj, "mx.jsonc")
    let toml_cand = join_path(proj, "mx.toml")
    let manifest_p = if (@CoreFfi.fs_exists(jsonc_cand) catch { _ => false }) {
      jsonc_cand
    } else if (@CoreFfi.fs_exists(toml_cand) catch { _ => false }) {
      toml_cand
    } else {
      jsonc_cand
    }
    (proj, manifest_p)
  }
}

///|
fn parse_positive_int32(
  raw : String,
  label : String,
  log : CliLogger,
) -> Int32 raise CliExit {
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
    raise CliExit(1)
  }
}

///|
fn cmd_inspect(m : @argparse.Matches, log : CliLogger) -> Unit raise CliExit {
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
  let manifest_jsonc = @Manifest.default_manifest_jsonc(name, slug, app_id)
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
  @fs.write_text(
    join_path(dir, "mx.jsonc"),
    manifest_jsonc,
    create_mode=CreateOrTruncate,
  ) catch {
    err => log.fail("write mx.jsonc: \{err}")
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
fn cmd_inject(m : @argparse.Matches, log : CliLogger) -> Unit raise CliExit {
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
