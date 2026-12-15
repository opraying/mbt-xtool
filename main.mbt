///|
/// Main entrypoint for `mbt-xtool` (`mx`).
/// Dispatches `cc`/`ar`/`ranlib` shim calls immediately via `argv[0]` before CLI parsing.

///|
extern "C" fn c_exit(code : Int32) -> Unit = "exit"

///|
fn[T] die(msg : String, code~ : Int32 = 1) -> T {
  println("[mx] ERROR: \{msg}")
  c_exit(code)
  abort(msg)
}

///|
fn[T] die_json(msg : String, json_mode : Bool, code~ : Int32 = 1) -> T {
  if json_mode {
    let payload = Json::object({
      "ok": Json::boolean(false),
      "error": Json::string(msg),
      "exit_code": Json::number(code.to_double()),
    }).stringify(indent=2)
    println(payload)
  } else {
    println("[mx] ERROR: \{msg}")
  }
  c_exit(code)
  abort(msg)
}

///|
async fn default_host_target_raw() -> String {
  let arch = @Build.detect_host_arch()
  if @async.platform is MacOS {
    "macos-\{arch}"
  } else if @async.platform is Linux {
    "linux-\{arch}"
  } else if @async.platform is Windows {
    "windows-\{arch}"
  } else {
    "macos-\{arch}"
  }
}

///|
fn print_usage() -> Unit {
  let usage =
    #|mx — Cross-platform MoonBit native build, check & packaging CLI
    #|
    #|Usage:
    #|  mx <command> [options]
    #|
    #|Commands:
    #|  doctor [--target <t>] [--json]        Inspect host toolchains, MOON_WORK & SDK readiness
    #|  check  [-t <t>] [--strict] [--json]   Pre-flight manifest, lifecycle (iOS SceneDelegate, TCC, ELF, WinUI3) & bundle audit
    #|  inspect <path> [--to-xml <f>|--to-binary <f>] [--json]
    #|                                        Inspect .app/.apk/.plist/.desktop/.xml/AXML/ELF/Mach-O or convert XML<->bplist00
    #|  devices [--json]                      List connected/ready targets (host, Android, iOS, Web)
    #|  sdk list [--json]                     Inspect installed & cached cross-platform SDKs/sysroots
    #|  sdk install <linux-stubs|windows|winappsdk> ...
    #|                                        Install Linux ELF stubs, MSVC SDK (xwin), or Windows App SDK runtime
    #|  sdk extract-xcode <Xcode.xip>         Extract Darwin .tbd sysroot locally from Xcode.xip
    #|  new <dir> [--name N] [--id ID]        Scaffold a MoonBit app with mbt-app.toml
    #|  build [-t <t1,t2>] [--release] [--size] [--json]
    #|                                        Cross-compile targets into isolated _build/xtool/<triple>
    #|  pack  [-t <t1,t2>] [--format <fmt>] [--release] [--size] [--no-strip] [--json]
    #|                                        Build & pack (.app/.ipa, .apk, .deb/.rpm/.AppImage, .zip/.msix, web)
    #|  inject --shell <bin> --target <os> ... Assemble Holt Model-B shell + boot.json/.jsbundle/addons
    #|  dev   [-t <target>] [--once]          Watch sources and rebuild/repack incrementally
    #|  sign  <artifact> [--verify]           Cross-platform Apple Mach-O/.app signing & inspection
    #|  run   [-t <target>] [-d <device>] [-- <app-args...>]
    #|                                        Build, pack, and launch on desktop / iOS Sim / Android
    #|  symbolize <crash.log> --binary <path> Symbolize Android/Linux/Apple crash backtraces
    #|  cap-gen [--manifest <m>] [--out <f>]  Generate opraying/caps SessionScope MoonBit allowlist
    #|  linux-stubs --mbt-linux <dir> --out <dir> [--arch x86_64|aarch64]
    #|                                        Generate <500KB ELF .so micro-stubs via llvm-ifs
    #|  version                               Show mx and libxtool_core versions
    #|
    #|Targets (-t / --target):
    #|  macos-arm64, macos-x86_64, ios-arm64, ios-sim-arm64,
    #|  android-arm64, android-x86_64, linux-x86_64, linux-arm64,
    #|  windows-x86_64, windows-arm64, web
  println(usage)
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
  if a.has_suffix("/") || a.has_suffix("\\") {
    "\{a}\{b}"
  } else {
    "\{a}/\{b}"
  }
}

///|
fn parent_dir(path : String) -> String {
  let s1 = path.rev_find("/")
  let s2 = path.rev_find("\\")
  let idx = match (s1, s2) {
    (Some(a), Some(b)) => Some(if a > b { a } else { b })
    (Some(a), None) => Some(a)
    (None, Some(b)) => Some(b)
    (None, None) => None
  }
  match idx {
    Some(0) => path[:1].to_owned()
    Some(i) => path[:i].to_owned()
    None => "."
  }
}

///|
fn sanitize_slug(raw : String) -> String {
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
  let clean = path.replace_all(old="\\", new="/")
  match clean.rev_find("/") {
    Some(i) => clean[i + 1:].to_owned()
    None => clean
  }
}

///|
async fn resolve_self_exe(argv0 : String) -> String {
  if argv0.contains("/") || argv0.contains("\\") {
    let rp = @fs.realpath(argv0) catch { _ => argv0 }
    return rp
  }
  match @env.get_env_var("PATH") {
    Some(path_env) => {
      let win = @async.platform is Windows
      let sep = if win { ";" } else { ":" }
      let suffixes : Array[String] = if win &&
        !argv0.to_lower().has_suffix(".exe") {
        ["", ".exe"]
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
    }
    None => ()
  }
  argv0
}

///|
async fn parse_targets_csv(
  raw : String,
  json_mode~ : Bool = false,
) -> Array[@Shim.TargetTriple] {
  if raw.trim().to_owned().is_empty() {
    let def = default_host_target_raw()
    return [@Shim.parse_target(def).unwrap_or(@Shim.MacosArm64)]
  }
  let out : Array[@Shim.TargetTriple] = []
  for part in raw.split(",") {
    let tok = part.trim().to_owned()
    if tok.is_empty() {
      continue
    }
    match @Shim.parse_target(tok) {
      Some(t) => out.push(t)
      None => die_json("Unknown target '\{tok}'", json_mode, code=2)
    }
  }
  if out.is_empty() {
    die_json("No targets specified", json_mode, code=2)
  }
  out
}

///|
fn resolve_project_and_manifest(
  explicit_project : String,
  explicit_manifest : String,
) -> (String, String) {
  let cwd = @env.current_dir().unwrap_or(".")
  let abs_proj = if explicit_project.is_empty() {
    ""
  } else if is_abs_path(explicit_project) {
    explicit_project
  } else {
    join_path(cwd, explicit_project)
  }
  if !explicit_manifest.is_empty() {
    let abs_m = if is_abs_path(explicit_manifest) {
      explicit_manifest
    } else {
      join_path(cwd, explicit_manifest)
    }
    let proj = if abs_proj.is_empty() { parent_dir(abs_m) } else { abs_proj }
    return (proj, abs_m)
  }
  let base = if abs_proj.is_empty() { cwd } else { abs_proj }
  (base, join_path(base, "mbt-app.toml"))
}

///|
async fn cmd_doctor(args : Array[String]) -> Unit {
  let mut target_filter : String? = None
  let mut json_mode = args.contains("--json")
  let mut i = 0
  while i < args.length() {
    match args[i] {
      "--json" => {
        json_mode = true
        i += 1
      }
      "--target" | "-t" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --target", json_mode, code=2)
        }
        target_filter = Some(args[i + 1])
        i += 2
      }
      other => die_json("Unknown doctor option '\{other}'", json_mode, code=2)
    }
  }
  let report = @Doctor.run_doctor(target_filter)
  if json_mode {
    println(@Doctor.format_doctor_json(report))
  } else {
    println(@Doctor.format_doctor_text(report))
  }
}

///|
async fn cmd_new(args : Array[String]) -> Unit {
  let mut dir = ""
  let mut name = ""
  let mut slug = ""
  let mut app_id = ""
  let mut i = 0
  while i < args.length() {
    match args[i] {
      "--name" => {
        if i + 1 >= args.length() {
          die("Missing value for --name", code=2)
        }
        name = args[i + 1]
        i += 2
      }
      "--slug" => {
        if i + 1 >= args.length() {
          die("Missing value for --slug", code=2)
        }
        slug = args[i + 1]
        i += 2
      }
      "--id" => {
        if i + 1 >= args.length() {
          die("Missing value for --id", code=2)
        }
        app_id = args[i + 1]
        i += 2
      }
      other =>
        if other.has_prefix("-") {
          die("Unknown new option '\{other}'", code=2)
        } else if dir.is_empty() {
          dir = other
          i += 1
        } else {
          die("Unexpected extra argument '\{other}'", code=2)
        }
    }
  }
  if dir.is_empty() {
    die("Usage: mx new <dir> [--name <Name>] [--id <com.example.app>]", code=2)
  }
  let mut clean_dir = dir.trim().to_owned()
  while clean_dir.length() > 1 &&
        (clean_dir.has_suffix("/") || clean_dir.has_suffix("\\")) {
    clean_dir = clean_dir[:clean_dir.length() - 1].to_owned()
  }
  let base = basename_str(clean_dir)
  if name.is_empty() {
    name = if base.is_empty() || base == "." { "mbt-app" } else { base }
  }
  if slug.is_empty() {
    slug = sanitize_slug(name)
  } else {
    slug = sanitize_slug(slug)
  }
  if app_id.is_empty() {
    app_id = "com.opraying.\{sanitize_android_id(slug)}"
  }

  @fs.mkdir(dir, recursive=true, allow_existing=true) catch {
    err => die("Failed to create '\{dir}': \{err}")
  }

  let app_dir = join_path(dir, "app")
  @fs.mkdir(app_dir, recursive=true, allow_existing=true) catch {
    err => die("Failed to create '\{app_dir}': \{err}")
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
    #|  println("Hello from mbt-xtool cross-platform app!")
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
    err => die("write moon.mod: \{err}")
  }
  @fs.write_text(
    join_path(app_dir, "moon.pkg"),
    moon_pkg,
    create_mode=CreateOrTruncate,
  ) catch {
    err => die("write app/moon.pkg: \{err}")
  }
  @fs.write_text(
    join_path(app_dir, "main.mbt"),
    main_mbt,
    create_mode=CreateOrTruncate,
  ) catch {
    err => die("write app/main.mbt: \{err}")
  }
  @fs.write_text(
    join_path(dir, ".gitignore"),
    gitignore,
    create_mode=CreateOrTruncate,
  ) catch {
    err => die("write .gitignore: \{err}")
  }
  @fs.write_text(
    join_path(dir, "mbt-app.toml"),
    toml,
    create_mode=CreateOrTruncate,
  ) catch {
    err => die("write mbt-app.toml: \{err}")
  }
  println("[mx] Created app scaffold at \{dir} (id=\{app_id}, slug=\{slug})")
}

///|
async fn cmd_build(args : Array[String], self_exe : String) -> Unit {
  let mut targets_raw = default_host_target_raw()
  let mut release = false
  let mut opt_size = false
  let mut project_arg = ""
  let mut manifest_arg = ""
  let mut use_ccache = true
  let mut json_mode = args.contains("--json")
  let stub_libs : Array[String] = []
  let mut i = 0
  while i < args.length() {
    match args[i] {
      "-t" | "--target" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --target", json_mode, code=2)
        }
        targets_raw = args[i + 1]
        i += 2
      }
      "--release" => {
        release = true
        i += 1
      }
      "--size" => {
        release = true
        opt_size = true
        i += 1
      }
      "--project" | "-C" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --project", json_mode, code=2)
        }
        project_arg = args[i + 1]
        i += 2
      }
      "--manifest" | "-m" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --manifest", json_mode, code=2)
        }
        manifest_arg = args[i + 1]
        i += 2
      }
      "--no-ccache" => {
        use_ccache = false
        i += 1
      }
      "--json" => {
        json_mode = true
        i += 1
      }
      "--stub-lib" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --stub-lib", json_mode, code=2)
        }
        stub_libs.push(args[i + 1])
        i += 2
      }
      other => die_json("Unknown build option '\{other}'", json_mode, code=2)
    }
  }

  let (project_dir, manifest_path) = resolve_project_and_manifest(
    project_arg, manifest_arg,
  )
  let ctx = @Xtool.XtoolContext::load(
    project_dir~,
    manifest_path~,
    xtool_exe=self_exe,
    use_ccache~,
  ) catch {
    err => die_json("Load context failed: \{err}", json_mode, code=2)
  }
  let targets = parse_targets_csv(targets_raw, json_mode~)
  let results : Array[@Build.BuildResult] = []
  for target in targets {
    let res = ctx.build(
      target,
      release~,
      opt_size~,
      stub_libs~,
      quiet=json_mode,
    ) catch {
      err => die_json("\{err}", json_mode)
    }
    results.push(res)
    if !json_mode {
      println(
        "[mx] built \{@Shim.target_id(target)} -> \{res.artifact_path} (target-dir: \{res.target_dir})",
      )
    }
  }
  if json_mode {
    println(@Xtool.format_build_results_json(results))
  }
}

///|
async fn cmd_pack(
  args : Array[String],
  self_exe : String,
) -> Array[(String, String, String, String)] {
  let mut targets_raw = default_host_target_raw()
  let mut format_override = ""
  let mut release = false
  let mut opt_size = false
  let mut strip_symbols : Bool? = None
  let mut project_arg = ""
  let mut manifest_arg = ""
  let mut out_dir_arg = ""
  let mut skip_codesign = false
  let mut use_ccache = true
  let mut json_mode = args.contains("--json")
  let stub_libs : Array[String] = []
  let mut i = 0
  while i < args.length() {
    match args[i] {
      "-t" | "--target" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --target", json_mode, code=2)
        }
        targets_raw = args[i + 1]
        i += 2
      }
      "--format" | "-f" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --format", json_mode, code=2)
        }
        format_override = args[i + 1]
        i += 2
      }
      "--release" => {
        release = true
        i += 1
      }
      "--size" => {
        release = true
        opt_size = true
        i += 1
      }
      "--project" | "-C" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --project", json_mode, code=2)
        }
        project_arg = args[i + 1]
        i += 2
      }
      "--manifest" | "-m" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --manifest", json_mode, code=2)
        }
        manifest_arg = args[i + 1]
        i += 2
      }
      "--out" | "-o" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --out", json_mode, code=2)
        }
        out_dir_arg = args[i + 1]
        i += 2
      }
      "--skip-codesign" => {
        skip_codesign = true
        i += 1
      }
      "--no-strip" | "--keep-symbols" => {
        strip_symbols = Some(false)
        i += 1
      }
      "--strip" => {
        strip_symbols = Some(true)
        i += 1
      }
      "--no-ccache" => {
        use_ccache = false
        i += 1
      }
      "--json" => {
        json_mode = true
        i += 1
      }
      "--stub-lib" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --stub-lib", json_mode, code=2)
        }
        stub_libs.push(args[i + 1])
        i += 2
      }
      other => die_json("Unknown pack option '\{other}'", json_mode, code=2)
    }
  }

  let (project_dir, manifest_path) = resolve_project_and_manifest(
    project_arg, manifest_arg,
  )
  let ctx = @Xtool.XtoolContext::load(
    project_dir~,
    manifest_path~,
    out_dir=out_dir_arg,
    xtool_exe=self_exe,
    use_ccache~,
  ) catch {
    err => die_json("Load context failed: \{err}", json_mode, code=2)
  }
  let targets = parse_targets_csv(targets_raw, json_mode~)
  let summaries : Array[@Xtool.PackSummary] = []
  let outputs : Array[(String, String, String, String)] = []

  for target in targets {
    let summary = ctx.pack(
      target,
      format=format_override,
      release~,
      opt_size~,
      strip_symbols~,
      skip_codesign~,
      stub_libs~,
      quiet=json_mode,
    ) catch {
      err => die_json("\{err}", json_mode)
    }
    summaries.push(summary)
    if !json_mode {
      if summary.sha256.is_empty() {
        println(
          "[mx] packed \{summary.target} (\{summary.format}) -> \{summary.artifact_path}",
        )
      } else {
        println(
          "[mx] packed \{summary.target} (\{summary.format}) -> \{summary.artifact_path} (sha256=\{summary.sha256})",
        )
      }
    }
    outputs.push(
      (summary.target, summary.artifact_path, summary.slug, summary.bundle_id),
    )
  }
  if json_mode {
    println(@Xtool.format_pack_summaries_json(summaries))
  }
  outputs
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
fn cmd_inject(args : Array[String]) -> Unit {
  let mut shell_binary = ""
  let mut target = ""
  let mut app_name = ""
  let mut slug = ""
  let mut bundle_id = ""
  let mut version = "0.1.0"
  let mut boot_path = ""
  let mut jsbundle_path : String? = None
  let mut hbc_map_path : String? = None
  let mut embed_trailer = false
  let addon_files : Array[(String, String)] = []
  let mut out_dir = "dist/holt"
  let mut icon_png : String? = None
  let mut format = ""
  let mut skip_codesign = false
  let mut winappsdk_root : String? = None
  let mut winappsdk_mode = "self-contained"
  let mut winappsdk_profile = "ui"
  let mut json_mode = args.contains("--json")
  let mut i = 0
  while i < args.length() {
    match args[i] {
      "--shell" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --shell", json_mode, code=2)
        }
        shell_binary = args[i + 1]
        i += 2
      }
      "--target" | "-t" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --target", json_mode, code=2)
        }
        target = args[i + 1]
        i += 2
      }
      "--name" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --name", json_mode, code=2)
        }
        app_name = args[i + 1]
        i += 2
      }
      "--slug" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --slug", json_mode, code=2)
        }
        slug = args[i + 1]
        i += 2
      }
      "--id" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --id", json_mode, code=2)
        }
        bundle_id = args[i + 1]
        i += 2
      }
      "--version" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --version", json_mode, code=2)
        }
        version = args[i + 1]
        i += 2
      }
      "--boot" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --boot", json_mode, code=2)
        }
        boot_path = args[i + 1]
        i += 2
      }
      "--jsbundle" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --jsbundle", json_mode, code=2)
        }
        jsbundle_path = Some(args[i + 1])
        i += 2
      }
      "--hbc-map" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --hbc-map", json_mode, code=2)
        }
        hbc_map_path = Some(args[i + 1])
        i += 2
      }
      "--embed-trailer" => {
        embed_trailer = true
        i += 1
      }
      "--addon" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --addon", json_mode, code=2)
        }
        addon_files.push(split_addon_arg(args[i + 1]))
        i += 2
      }
      "--out" | "-o" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --out", json_mode, code=2)
        }
        out_dir = args[i + 1]
        i += 2
      }
      "--icon" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --icon", json_mode, code=2)
        }
        icon_png = Some(args[i + 1])
        i += 2
      }
      "--format" | "-f" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --format", json_mode, code=2)
        }
        format = args[i + 1]
        i += 2
      }
      "--skip-codesign" => {
        skip_codesign = true
        i += 1
      }
      "--winappsdk-dir" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --winappsdk-dir", json_mode, code=2)
        }
        winappsdk_root = Some(args[i + 1])
        i += 2
      }
      "--winappsdk-mode" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --winappsdk-mode", json_mode, code=2)
        }
        winappsdk_mode = args[i + 1]
        i += 2
      }
      "--winappsdk-profile" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --winappsdk-profile", json_mode, code=2)
        }
        winappsdk_profile = args[i + 1]
        i += 2
      }
      "--json" => {
        json_mode = true
        i += 1
      }
      other => die_json("Unknown inject option '\{other}'", json_mode, code=2)
    }
  }

  if shell_binary.is_empty() ||
    target.is_empty() ||
    app_name.is_empty() ||
    bundle_id.is_empty() ||
    boot_path.is_empty() {
    die_json(
      "Usage: mx inject --shell <bin> --target <macos|ios|linux|windows|android> --name <N> --id <ID> --boot <boot.json> [--jsbundle <file>] [--addon <src:name>] [--embed-trailer] [--out <dir>] [--json]",
      json_mode,
      code=2,
    )
  }

  let boot_json = @CoreFfi.fs_read_text(boot_path) catch {
    err =>
      die_json("Failed to read boot.json '\{boot_path}': \{err}", json_mode)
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
    err => die_json("inject failed: \{err}", json_mode)
  }
  if json_mode {
    println(res.to_json())
  } else {
    println(
      "[mx] injected Holt shell (\{res.format}) -> \{res.artifact_path} (trailer_embedded=\{res.trailer_embedded})",
    )
  }
}

///|
async fn cmd_dev(args : Array[String], self_exe : String) -> Unit {
  let mut target_raw = default_host_target_raw()
  let mut project_arg = ""
  let mut manifest_arg = ""
  let mut poll_ms : Int32 = 500
  let mut once = false
  let mut release = false
  let mut i = 0
  while i < args.length() {
    match args[i] {
      "-t" | "--target" => {
        if i + 1 >= args.length() {
          die("Missing value for --target", code=2)
        }
        target_raw = args[i + 1]
        i += 2
      }
      "--project" | "-C" => {
        if i + 1 >= args.length() {
          die("Missing value for --project", code=2)
        }
        project_arg = args[i + 1]
        i += 2
      }
      "--manifest" | "-m" => {
        if i + 1 >= args.length() {
          die("Missing value for --manifest", code=2)
        }
        manifest_arg = args[i + 1]
        i += 2
      }
      "--poll-ms" => {
        if i + 1 >= args.length() {
          die("Missing value for --poll-ms", code=2)
        }
        poll_ms = parse_positive_int32(args[i + 1], "--poll-ms")
        i += 2
      }
      "--once" => {
        once = true
        i += 1
      }
      "--release" => {
        release = true
        i += 1
      }
      other => die("Unknown dev option '\{other}'", code=2)
    }
  }

  let target = match @Shim.parse_target(target_raw) {
    Some(t) => t
    None => die("Unknown target '\{target_raw}'", code=2)
  }
  let (project_dir, manifest_path) = resolve_project_and_manifest(
    project_arg, manifest_arg,
  )
  let mut ctx = @Xtool.XtoolContext::load(
    project_dir~,
    manifest_path~,
    xtool_exe=self_exe,
  ) catch {
    err => die("Load context failed: \{err}", code=2)
  }
  let initial = ctx.pack(target, release~) catch {
    err => die("Initial dev pack failed: \{err}")
  }
  println("[mx] dev ready: \{initial.target} -> \{initial.artifact_path}")
  if once {
    return
  }

  println("[mx] watching \{ctx.project_dir} (poll=\{poll_ms}ms)...")
  @Dev.run_dev_loop(ctx.project_dir, poll_ms~, max_cycles=0, async fn(
    changed,
    kind,
  ) {
    let changed_str = changed.join(", ")
    match kind {
      NoChange => ()
      GuestOnly =>
        if target == Web || ctx.manifest.entry.model == "holt-guest" {
          println("[mx] dev change (GuestOnly, repackaging): \{changed_str}")
          let updated = ctx.pack(target, release~) catch {
            err => {
              println("[mx] dev guest repack error: \{err}")
              return
            }
          }
          println(
            "[mx] dev updated \{updated.target} -> \{updated.artifact_path}",
          )
        } else {
          println(
            "[mx] dev change (GuestOnly, skipping native rebuild): \{changed_str}",
          )
        }
      ManifestChanged | NativeRebuild => {
        println("[mx] dev change (\{kind}): \{changed_str}")
        if kind == ManifestChanged {
          let reloaded = @Xtool.XtoolContext::load(
            project_dir~,
            manifest_path~,
            xtool_exe=self_exe,
          ) catch {
            err => {
              println("[mx] manifest reload error: \{err}")
              return
            }
          }
          ctx = reloaded
        }
        let updated = ctx.pack(target, release~) catch {
          err => {
            println("[mx] dev rebuild error: \{err}")
            return
          }
        }
        println(
          "[mx] dev updated \{updated.target} -> \{updated.artifact_path}",
        )
      }
    }
  })
}

///|
fn parse_positive_int32(raw : String, label : String) -> Int32 {
  let mut acc : Int64 = 0L
  let mut seen = false
  for ch in raw.trim() {
    if ch >= '0' && ch <= '9' {
      acc = acc * 10L + (ch.to_int() - '0'.to_int()).to_int64()
      if acc > 86_400_000L {
        die("\{label} value '\{raw}' exceeds maximum (86400000)", code=2)
      }
      seen = true
    } else {
      die("Invalid integer for \{label}: '\{raw}'", code=2)
    }
  }
  if seen && acc > 0L {
    acc.to_int()
  } else {
    die("\{label} must be a positive integer (got '\{raw}')", code=2)
  }
}

///|
async fn cmd_run(args : Array[String], self_exe : String) -> Unit {
  let mut device_id = ""
  let pack_args : Array[String] = []
  let app_args : Array[String] = []
  let mut i = 0
  let mut after_sep = false
  while i < args.length() {
    if after_sep {
      app_args.push(args[i])
      i += 1
      continue
    }
    match args[i] {
      "--" => {
        after_sep = true
        i += 1
      }
      "-d" | "--device" => {
        if i + 1 >= args.length() {
          die("Missing value for --device", code=2)
        }
        device_id = args[i + 1]
        i += 2
      }
      other => {
        pack_args.push(other)
        i += 1
      }
    }
  }
  let outputs = cmd_pack(pack_args, self_exe)
  for item in outputs {
    let (tid, artifact, slug, bundle_id) = item
    if tid.has_prefix("macos-") {
      guard @async.platform is MacOS else {
        die(
          "Running \{tid} bundle requires a macOS host (packaged at \{artifact})",
          code=2,
        )
      }
      let inner_bin = join_path(join_path(artifact, "Contents/MacOS"), slug)
      if (@fs.exists(inner_bin) catch { _ => false }) {
        let res = @process.run(
          inner_bin,
          app_args[:],
          stdin=Inherit,
          stdout=Inherit,
          stderr=Inherit,
          accepted_exit_code=_ => true,
        ) catch {
          err => die("Failed to run \{inner_bin}: \{err}")
        }
        if res.exit_code != 0 {
          c_exit(res.exit_code)
        }
      } else {
        println("[mx] packaged bundle ready at \{artifact}")
      }
    } else if tid.has_prefix("ios-sim-") {
      guard @async.platform is MacOS else {
        die("Running iOS Simulator requires a macOS host with Xcode", code=2)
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
        die(
          "No booted iOS Simulator found (pass -d <udid> or boot a simulator)",
          code=2,
        )
      }
      let install_res = @process.run(
        "xcrun",
        ["simctl", "install", sim_udid, artifact],
        stdin=Inherit,
        stdout=Inherit,
        stderr=Inherit,
        accepted_exit_code=_ => true,
      ) catch {
        err => die("simctl install failed: \{err}")
      }
      if install_res.exit_code != 0 {
        die(
          "xcrun simctl install failed with exit \{install_res.exit_code}",
          code=install_res.exit_code,
        )
      }
      println("[mx] installed \{artifact} on Simulator \{sim_udid}")
      let sim_launch_args : Array[String] = [
        "simctl", "launch", sim_udid, bundle_id,
      ]
      for a in app_args {
        sim_launch_args.push(a)
      }
      let launch_res = @process.run(
        "xcrun",
        sim_launch_args[:],
        stdin=Inherit,
        stdout=Inherit,
        stderr=Inherit,
        accepted_exit_code=_ => true,
      ) catch {
        err => die("simctl launch failed: \{err}")
      }
      if launch_res.exit_code != 0 {
        c_exit(launch_res.exit_code)
      }
    } else if tid.has_prefix("android-") {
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
        die("No ready Android device/emulator found (pass -d <serial>)", code=2)
      }
      let adb_bin = discover_adb_bin()
      let res = @process.run(
        adb_bin,
        ["-s", dev_id, "install", "-r", artifact],
        stdin=Inherit,
        stdout=Inherit,
        stderr=Inherit,
        accepted_exit_code=_ => true,
      ) catch {
        err => die("adb install failed: \{err}")
      }
      if res.exit_code != 0 {
        c_exit(res.exit_code)
      }
      println("[mx] installed \{artifact} on Android device \{dev_id}")
      let pkg_id = sanitize_android_id(bundle_id)
      let launch_res = @process.run(
        adb_bin,
        [
          "-s", dev_id, "shell", "monkey", "-p", pkg_id, "-c", "android.intent.category.LAUNCHER",
          "1",
        ],
        stdin=Inherit,
        stdout=Inherit,
        stderr=Inherit,
        accepted_exit_code=_ => true,
      ) catch {
        err => die("adb launch failed: \{err}")
      }
      if launch_res.exit_code != 0 {
        c_exit(launch_res.exit_code)
      }
      println("[mx] launched \{pkg_id} on Android device \{dev_id}")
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
          err => die("Failed to run \{artifact}: \{err}")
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
          err => die("Failed to extract \{artifact}: \{err}")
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
          err => die("Failed to run \{exe_path}: \{err}")
        }
        if res.exit_code != 0 {
          c_exit(res.exit_code)
        }
      } else {
        println("[mx] packaged artifact ready at \{artifact}")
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
        err => die("Failed to run \{artifact}: \{err}")
      }
      if res.exit_code != 0 {
        c_exit(res.exit_code)
      }
    } else {
      println("[mx] packaged artifact ready at \{artifact}")
    }
  }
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
async fn cmd_devices(args : Array[String]) -> Unit {
  let mut json_mode = false
  for arg in args {
    match arg {
      "--json" => json_mode = true
      other => die("Unknown devices option '\{other}'", code=2)
    }
  }
  let devs = merge_usbmuxd_devices(@Devices.list_devices())
  if json_mode {
    println(@Devices.format_devices_json(devs))
  } else {
    println(@Devices.format_devices_text(devs))
  }
}

///|
async fn cmd_sdk(args : Array[String]) -> Unit {
  if args.length() == 0 || args[0] == "list" || args[0] == "--json" {
    let mut json_mode = false
    for arg in args {
      match arg {
        "list" => ()
        "--json" => json_mode = true
        other => die("Unknown sdk option '\{other}'", code=2)
      }
    }
    let sdks = @Sdk.list_sdks()
    if json_mode {
      println(@Sdk.format_sdks_json(sdks))
    } else {
      println(@Sdk.format_sdks_text(sdks))
    }
    return
  }

  match args[0] {
    "extract-xcode" => {
      let mut xip_path = ""
      let mut out_dir : String? = None
      let mut slim = true
      let mut i = 1
      while i < args.length() {
        match args[i] {
          "--out" | "-o" => {
            if i + 1 >= args.length() {
              die("Missing value for --out", code=2)
            }
            out_dir = Some(args[i + 1])
            i += 2
          }
          "--slim" => {
            slim = true
            i += 1
          }
          "--full" => {
            slim = false
            i += 1
          }
          other =>
            if other.has_prefix("-") {
              die("Unknown extract-xcode option '\{other}'", code=2)
            } else if xip_path.is_empty() {
              xip_path = other
              i += 1
            } else {
              die("Unexpected argument '\{other}'", code=2)
            }
        }
      }
      if xip_path.is_empty() {
        die(
          "Usage: mx sdk extract-xcode <Xcode.xip> [--out <dir>] [--slim|--full]",
          code=2,
        )
      }
      let out = @Sdk.extract_xcode_xip(xip_path, out_dir~, slim~) catch {
        err => die("sdk extract-xcode failed: \{err}")
      }
      println(out)
    }
    "install" => {
      if args.length() < 2 {
        die(
          "Usage: mx sdk install <linux-stubs|windows|winappsdk> [options]",
          code=2,
        )
      }
      match args[1] {
        "linux-stubs" => {
          let mut mbt_linux = ""
          let mut arch = "x86_64"
          let mut out_dir : String? = None
          let mut i = 2
          while i < args.length() {
            match args[i] {
              "--mbt-linux" => {
                if i + 1 >= args.length() {
                  die("Missing value for --mbt-linux", code=2)
                }
                mbt_linux = args[i + 1]
                i += 2
              }
              "--arch" => {
                if i + 1 >= args.length() {
                  die("Missing value for --arch", code=2)
                }
                arch = args[i + 1]
                i += 2
              }
              "--out" | "-o" => {
                if i + 1 >= args.length() {
                  die("Missing value for --out", code=2)
                }
                out_dir = Some(args[i + 1])
                i += 2
              }
              other =>
                die("Unknown sdk install linux-stubs option '\{other}'", code=2)
            }
          }
          if mbt_linux.is_empty() {
            die("Missing --mbt-linux <dir>", code=2)
          }
          let llvm_ifs = @Build.discover_llvm_bin("llvm-ifs")
          let stubs = @Sdk.install_linux_stubs(
            mbt_linux,
            arch~,
            out_dir~,
            llvm_ifs_bin=llvm_ifs,
          ) catch {
            err => die("sdk install linux-stubs failed: \{err}")
          }
          println(
            "[mx] installed \{stubs.length()} Linux stub .so files (arch=\{arch})",
          )
        }
        "windows" => {
          let mut out_dir : String? = None
          let mut arch_csv = "x86_64"
          let mut accept_license = false
          let mut i = 2
          while i < args.length() {
            match args[i] {
              "--out" | "-o" => {
                if i + 1 >= args.length() {
                  die("Missing value for --out", code=2)
                }
                out_dir = Some(args[i + 1])
                i += 2
              }
              "--arch" => {
                if i + 1 >= args.length() {
                  die("Missing value for --arch", code=2)
                }
                arch_csv = args[i + 1]
                i += 2
              }
              "--accept-ms-license" => {
                accept_license = true
                i += 1
              }
              other =>
                die("Unknown sdk install windows option '\{other}'", code=2)
            }
          }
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
            err => die("sdk install windows failed: \{err}", code=2)
          }
          println(out)
        }
        "winappsdk" => {
          let mut version = "1.8"
          let mut arch = "x64"
          let mut out_dir : String? = None
          let mut source_path : String? = None
          let mut accept_license = false
          let mut i = 2
          while i < args.length() {
            match args[i] {
              "--version" => {
                if i + 1 >= args.length() {
                  die("Missing value for --version", code=2)
                }
                version = args[i + 1]
                i += 2
              }
              "--arch" => {
                if i + 1 >= args.length() {
                  die("Missing value for --arch", code=2)
                }
                arch = args[i + 1]
                i += 2
              }
              "--out" | "-o" => {
                if i + 1 >= args.length() {
                  die("Missing value for --out", code=2)
                }
                out_dir = Some(args[i + 1])
                i += 2
              }
              "--source" => {
                if i + 1 >= args.length() {
                  die("Missing value for --source", code=2)
                }
                source_path = Some(args[i + 1])
                i += 2
              }
              "--accept-ms-license" => {
                accept_license = true
                i += 1
              }
              other =>
                die("Unknown sdk install winappsdk option '\{other}'", code=2)
            }
          }
          let out = @Sdk.install_windows_winappsdk(
            version~,
            arch~,
            out_dir~,
            accept_license~,
            source_path~,
          ) catch {
            err => die("sdk install winappsdk failed: \{err}", code=2)
          }
          println(out)
        }
        other =>
          die(
            "Unknown sdk install target '\{other}' (supported: linux-stubs, windows, winappsdk)",
            code=2,
          )
      }
    }
    other =>
      die(
        "Unknown sdk subcommand '\{other}' (supported: list, install, extract-xcode)",
        code=2,
      )
  }
}

///|
fn cmd_sign(args : Array[String]) -> Unit {
  let mut target_path = ""
  let mut verify_only = false
  let mut identity = "adhoc"
  let mut p12_path : String? = None
  let mut p12_password : String? = None
  let mut cert_pem_path : String? = None
  let mut key_pem_path : String? = None
  let mut entitlements_path : String? = None
  let mut identifier : String? = None
  let mut hardened_runtime = false
  let mut i = 0
  while i < args.length() {
    match args[i] {
      "--verify" => {
        verify_only = true
        i += 1
      }
      "--p12" => {
        if i + 1 >= args.length() {
          die("Missing value for --p12", code=2)
        }
        identity = "p12"
        p12_path = Some(args[i + 1])
        i += 2
      }
      "--password" => {
        if i + 1 >= args.length() {
          die("Missing value for --password", code=2)
        }
        p12_password = Some(args[i + 1])
        i += 2
      }
      "--cert-pem" => {
        if i + 1 >= args.length() {
          die("Missing value for --cert-pem", code=2)
        }
        identity = "pem"
        cert_pem_path = Some(args[i + 1])
        i += 2
      }
      "--key-pem" => {
        if i + 1 >= args.length() {
          die("Missing value for --key-pem", code=2)
        }
        identity = "pem"
        key_pem_path = Some(args[i + 1])
        i += 2
      }
      "--entitlements" => {
        if i + 1 >= args.length() {
          die("Missing value for --entitlements", code=2)
        }
        entitlements_path = Some(args[i + 1])
        i += 2
      }
      "--identifier" => {
        if i + 1 >= args.length() {
          die("Missing value for --identifier", code=2)
        }
        identifier = Some(args[i + 1])
        i += 2
      }
      "--hardened" => {
        hardened_runtime = true
        i += 1
      }
      other =>
        if other.has_prefix("-") {
          die("Unknown sign option '\{other}'", code=2)
        } else if target_path.is_empty() {
          target_path = other
          i += 1
        } else {
          die("Unexpected extra argument '\{other}'", code=2)
        }
    }
  }
  if target_path.is_empty() {
    die(
      "Usage: mx sign <artifact> [--verify] [--p12 <file>] [--entitlements <plist>]",
      code=2,
    )
  }
  if !verify_only {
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
    let res = @Sign.sign_apple(spec) catch { err => die("sign failed: \{err}") }
    println("[mx] signed -> \{res}")
  }
  let info = @Sign.verify_apple(target_path) catch {
    err => die("verify failed: \{err}")
  }
  println(
    "[mx] apple-verify: signed=\{info.signed} id=\{info.identifier} platform=\{info.platform} minos=\{info.minos} sdk=\{info.sdk} der_entitlements=\{info.has_der_entitlements}",
  )
  if !info.sdk_warning.is_empty() {
    println("[mx] WARNING: \{info.sdk_warning}")
  }
}

///|
async fn cmd_symbolize(args : Array[String]) -> Unit {
  let mut log_path = ""
  let mut binary_path = ""
  let mut symbolizer_bin : String? = None
  let mut json_mode = false
  let mut i = 0
  while i < args.length() {
    match args[i] {
      "--binary" | "-b" => {
        if i + 1 >= args.length() {
          die("Missing value for --binary", code=2)
        }
        binary_path = args[i + 1]
        i += 2
      }
      "--symbolizer" => {
        if i + 1 >= args.length() {
          die("Missing value for --symbolizer", code=2)
        }
        symbolizer_bin = Some(args[i + 1])
        i += 2
      }
      "--json" => {
        json_mode = true
        i += 1
      }
      other =>
        if other.has_prefix("-") {
          die("Unknown symbolize option '\{other}'", code=2)
        } else if log_path.is_empty() {
          log_path = other
          i += 1
        } else {
          die("Unexpected argument '\{other}'", code=2)
        }
    }
  }
  if log_path.is_empty() || binary_path.is_empty() {
    die("Usage: mx symbolize <crash.log> --binary <path> [--json]", code=2)
  }
  let raw_log = @CoreFfi.fs_read_text(log_path) catch {
    err => die("Failed to read crash log '\{log_path}': \{err}")
  }
  let frames = @Symbolize.symbolize_log(raw_log, binary_path, symbolizer_bin)
  if json_mode {
    println(@Symbolize.format_symbolized_json(frames))
  } else {
    println(@Symbolize.format_symbolized_text(frames))
  }
}

///|
async fn cmd_cap_gen(args : Array[String]) -> Unit {
  let mut manifest_arg = ""
  let mut out_file = ""
  let mut i = 0
  while i < args.length() {
    match args[i] {
      "--manifest" | "-m" => {
        if i + 1 >= args.length() {
          die("Missing value for --manifest", code=2)
        }
        manifest_arg = args[i + 1]
        i += 2
      }
      "--out" | "-o" => {
        if i + 1 >= args.length() {
          die("Missing value for --out", code=2)
        }
        out_file = args[i + 1]
        i += 2
      }
      other => die("Unknown cap-gen option '\{other}'", code=2)
    }
  }
  let (_, manifest_path) = resolve_project_and_manifest("", manifest_arg)
  let manifest = @Manifest.load_manifest(manifest_path) catch {
    err => die("Manifest error: \{err}", code=2)
  }
  let code = @Manifest.render_mbt_cap_scope(manifest) catch {
    err => die("cap-gen failed: \{err}", code=2)
  }
  if out_file.is_empty() {
    println(code)
  } else {
    @fs.write_text(out_file, code, create_mode=CreateOrTruncate) catch {
      err => die("Failed to write '\{out_file}': \{err}")
    }
    println("[mx] generated capability scope -> \{out_file}")
  }
}

///|
async fn cmd_linux_stubs(args : Array[String]) -> Unit {
  let mut mbt_linux_dir = ""
  let mut out_dir = ""
  let mut arch = "x86_64"
  let mut i = 0
  while i < args.length() {
    match args[i] {
      "--mbt-linux" => {
        if i + 1 >= args.length() {
          die("Missing value for --mbt-linux", code=2)
        }
        mbt_linux_dir = args[i + 1]
        i += 2
      }
      "--out" | "-o" => {
        if i + 1 >= args.length() {
          die("Missing value for --out", code=2)
        }
        out_dir = args[i + 1]
        i += 2
      }
      "--arch" => {
        if i + 1 >= args.length() {
          die("Missing value for --arch", code=2)
        }
        arch = args[i + 1]
        i += 2
      }
      other => die("Unknown linux-stubs option '\{other}'", code=2)
    }
  }
  if mbt_linux_dir.is_empty() || out_dir.is_empty() {
    die(
      "Usage: mx linux-stubs --mbt-linux <dir> --out <dir> [--arch x86_64|aarch64]",
      code=2,
    )
  }
  let llvm_ifs = @Build.discover_llvm_bin("llvm-ifs").unwrap_or("llvm-ifs")
  let stubs = @Pack.generate_linux_micro_stubs(
    mbt_linux_dir, out_dir, arch, llvm_ifs,
  ) catch {
    err => die("linux-stubs failed: \{err}")
  }
  println("[mx] generated \{stubs.length()} ELF stub .so files in \{out_dir}")
}

///|
async fn cmd_check(args : Array[String], self_exe : String) -> Unit {
  let mut target_filter : String? = None
  let mut project_arg = ""
  let mut manifest_arg = ""
  let mut out_dir_arg = ""
  let mut strict = false
  let mut json_mode = args.contains("--json")
  let mut i = 0
  while i < args.length() {
    match args[i] {
      "-t" | "--target" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --target", json_mode, code=2)
        }
        target_filter = Some(args[i + 1])
        i += 2
      }
      "--project" | "-C" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --project", json_mode, code=2)
        }
        project_arg = args[i + 1]
        i += 2
      }
      "--manifest" | "-m" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --manifest", json_mode, code=2)
        }
        manifest_arg = args[i + 1]
        i += 2
      }
      "--out" | "-o" => {
        if i + 1 >= args.length() {
          die_json("Missing value for --out", json_mode, code=2)
        }
        out_dir_arg = args[i + 1]
        i += 2
      }
      "--strict" => {
        strict = true
        i += 1
      }
      "--json" => {
        json_mode = true
        i += 1
      }
      other => die_json("Unknown check option '\{other}'", json_mode, code=2)
    }
  }
  let (project_dir, manifest_path) = resolve_project_and_manifest(
    project_arg, manifest_arg,
  )
  let ctx = @Xtool.XtoolContext::load(
    project_dir~,
    manifest_path~,
    out_dir=out_dir_arg,
    xtool_exe=self_exe,
  ) catch {
    err => die_json("Load context failed: \{err}", json_mode, code=2)
  }
  let report = ctx.check(target_filter~)
  if json_mode {
    println(report.to_json())
  } else {
    println(report.to_text())
  }
  if report.error_count() > 0 || (strict && report.warn_count() > 0) {
    c_exit(1)
  }
}

///|
fn cmd_inspect(args : Array[String]) -> Unit {
  let mut json_mode = false
  let mut target_path = ""
  let mut to_xml_path = ""
  let mut to_bin_path = ""
  let mut i = 0
  while i < args.length() {
    match args[i] {
      "--json" => {
        json_mode = true
        i += 1
      }
      "--to-xml" => {
        if i + 1 >= args.length() {
          die_json("--to-xml requires an output file path", json_mode, code=2)
        }
        to_xml_path = args[i + 1]
        i += 2
      }
      "--to-binary" => {
        if i + 1 >= args.length() {
          die_json(
            "--to-binary requires an output file path",
            json_mode,
            code=2,
          )
        }
        to_bin_path = args[i + 1]
        i += 2
      }
      "-h" | "--help" => {
        println(
          "Usage: mx inspect <path> [--to-xml <out> | --to-binary <out>] [--json]",
        )
        return
      }
      other =>
        if other.has_prefix("-") {
          die_json("Unknown inspect option '\{other}'", json_mode, code=2)
        } else if target_path.is_empty() {
          target_path = other
          i += 1
        } else {
          die_json("Unexpected extra argument '\{other}'", json_mode, code=2)
        }
    }
  }
  if target_path.is_empty() {
    die_json("mx inspect requires a file or bundle path", json_mode, code=2)
  }
  if !to_xml_path.is_empty() && !to_bin_path.is_empty() {
    die_json("Cannot specify both --to-xml and --to-binary", json_mode, code=2)
  }
  if !to_xml_path.is_empty() {
    @Xtool.convert_plist_file(target_path, to_xml_path, false) catch {
      err => die_json("\{err}", json_mode, code=1)
    }
    if json_mode {
      println(
        Json::object({
          "ok": Json::boolean(true),
          "src": Json::string(target_path),
          "dst": Json::string(to_xml_path),
          "format": Json::string("xml"),
        }).stringify(indent=2),
      )
    } else {
      println("[mx] Converted '\{target_path}' -> XML plist '\{to_xml_path}'")
    }
    return
  }
  if !to_bin_path.is_empty() {
    @Xtool.convert_plist_file(target_path, to_bin_path, true) catch {
      err => die_json("\{err}", json_mode, code=1)
    }
    if json_mode {
      println(
        Json::object({
          "ok": Json::boolean(true),
          "src": Json::string(target_path),
          "dst": Json::string(to_bin_path),
          "format": Json::string("bplist00"),
        }).stringify(indent=2),
      )
    } else {
      println(
        "[mx] Converted '\{target_path}' -> binary bplist00 '\{to_bin_path}'",
      )
    }
    return
  }
  let report = @Xtool.inspect_artifact(target_path) catch {
    err => die_json("\{err}", json_mode, code=1)
  }
  if json_mode {
    println(report.to_json())
  } else {
    println(report.to_text().trim_end())
  }
}

///|
async fn main {
  let argv = @env.args()
  if @Shim.run_shim_if_invoked(argv) is Some(code) {
    if code != 0 {
      c_exit(code)
    }
    return
  }

  if argv.length() < 2 {
    print_usage()
    return
  }

  let self_exe = resolve_self_exe(argv[0])
  let cmd = argv[1]
  let rest : Array[String] = []
  for i in 2..<argv.length() {
    rest.push(argv[i])
  }

  match cmd {
    "-h" | "--help" | "help" => print_usage()
    "-V" | "--version" | "version" =>
      println("mx \{@Xtool.version()} (core: \{@CoreFfi.core_version()})")
    "doctor" => cmd_doctor(rest)
    "check" => cmd_check(rest, self_exe)
    "inspect" => cmd_inspect(rest)
    "devices" => cmd_devices(rest)
    "sdk" => cmd_sdk(rest)
    "new" => cmd_new(rest)
    "build" => cmd_build(rest, self_exe)
    "pack" => {
      let _ = cmd_pack(rest, self_exe)
    }
    "inject" => cmd_inject(rest)
    "dev" => cmd_dev(rest, self_exe)
    "sign" => cmd_sign(rest)
    "run" => cmd_run(rest, self_exe)
    "symbolize" => cmd_symbolize(rest)
    "cap-gen" => cmd_cap_gen(rest)
    "linux-stubs" => cmd_linux_stubs(rest)
    other => {
      println("[mx] Unknown command '\{other}'\n")
      print_usage()
      c_exit(2)
    }
  }
}
