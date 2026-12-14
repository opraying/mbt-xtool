///|
/// Main entrypoint for `mbt-xtool` (`mx`).
/// Dispatches `cc`/`ar`/`ranlib` shim calls immediately via `argv[0]` before CLI parsing.

///|
extern "C" fn c_exit(code : Int32) -> Unit = "exit"

///|
fn[T] die(msg : String, code~ : Int32 = 1) -> T {
  println("[mbt-xtool] ERROR: \{msg}")
  c_exit(code)
  abort(msg)
}

///|
fn print_usage() -> Unit {
  let usage =
    #|mbt-xtool (mx) — Cross-platform MoonBit native build & packaging CLI
    #|
    #|Usage:
    #|  mbt-xtool <command> [options]
    #|
    #|Commands:
    #|  doctor [--target <t>] [--json]        Inspect host toolchains, MOON_WORK & SDK readiness
    #|  new <dir> [--name N] [--id ID]        Scaffold a MoonBit app with mbt-app.toml
    #|  build [-t <t1,t2>] [--release]        Cross-compile targets into isolated _build/xtool/<triple>
    #|  pack  [-t <t1,t2>] [--format <fmt>]   Build & pack (.app, 16KB .apk, .deb/.targz, web)
    #|  run   [-t <target>] [--release]       Build, pack, and launch target artifact
    #|  linux-stubs --mbt-linux <dir> --out <dir> [--arch x86_64|aarch64]
    #|                                        Generate <500KB ELF .so micro-stubs via llvm-ifs
    #|  version                               Show mbt-xtool and libxtool_core versions
    #|
    #|Targets (-t / --target):
    #|  macos-arm64, macos-x86_64, ios-arm64, ios-sim-arm64,
    #|  android-arm64, android-x86_64, linux-x86_64, linux-arm64,
    #|  windows-x86_64, windows-arm64, web
  println(usage)
}

///|
fn join_path(a : String, b : String) -> String {
  if a.is_empty() {
    return b
  }
  if b.is_empty() {
    return a
  }
  if b.has_prefix("/") {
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
  match path.rev_find("/") {
    Some(0) => "/"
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
  match path.rev_find("/") {
    Some(i) => path[i + 1:].to_owned()
    None => path
  }
}

///|
async fn resolve_self_exe(argv0 : String) -> String {
  if argv0.contains("/") {
    let rp = @fs.realpath(argv0) catch { _ => argv0 }
    return rp
  }
  match @env.get_env_var("PATH") {
    Some(path_env) =>
      for dir_view in path_env.split(":") {
        let dir = dir_view.to_owned()
        if dir.is_empty() {
          continue
        }
        let cand = join_path(dir, argv0)
        if (@fs.exists(cand) catch { _ => false }) {
          return @fs.realpath(cand) catch { _ => cand }
        }
      }
    None => ()
  }
  argv0
}

///|
fn parse_targets_csv(raw : String) -> Array[@Shim.TargetTriple] {
  if raw.trim().to_owned().is_empty() {
    return [@Shim.MacosArm64]
  }
  let out : Array[@Shim.TargetTriple] = []
  for part in raw.split(",") {
    let tok = part.trim().to_owned()
    if tok.is_empty() {
      continue
    }
    match @Shim.parse_target(tok) {
      Some(t) => out.push(t)
      None => die("Unknown target '\{tok}'", code=2)
    }
  }
  if out.is_empty() {
    die("No targets specified", code=2)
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
  } else if explicit_project.has_prefix("/") {
    explicit_project
  } else {
    join_path(cwd, explicit_project)
  }
  if !explicit_manifest.is_empty() {
    let abs_m = if explicit_manifest.has_prefix("/") {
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
  let mut json_mode = false
  let mut i = 0
  while i < args.length() {
    match args[i] {
      "--json" => {
        json_mode = true
        i += 1
      }
      "--target" | "-t" => {
        if i + 1 >= args.length() {
          die("Missing value for --target", code=2)
        }
        target_filter = Some(args[i + 1])
        i += 2
      }
      other => die("Unknown doctor option '\{other}'", code=2)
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
    die(
      "Usage: mbt-xtool new <dir> [--name <Name>] [--id <com.example.app>]",
      code=2,
    )
  }
  let base = basename_str(dir)
  if name.is_empty() {
    name = base
  }
  if slug.is_empty() {
    slug = sanitize_slug(name)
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
  println(
    "[mbt-xtool] Created app scaffold at \{dir} (id=\{app_id}, slug=\{slug})",
  )
}

///|
fn make_build_plan(
  manifest : @Manifest.AppManifest,
  project_dir : String,
  target : @Shim.TargetTriple,
  release : Bool,
  use_ccache : Bool,
  stub_libs : Array[String],
) -> @Build.BuildPlan {
  let family = @Shim.target_family(target)
  let entry_pkg = match @Manifest.resolve_entry_pkg(manifest, family) {
    Some(p) => p
    None =>
      die("No [entry] package configured for target family '\{family}'", code=2)
  }
  let min_os = match target {
    MacosArm64 | MacosX86_64 => manifest.apple.macos.min_os
    IosArm64 | IosSimArm64 => manifest.apple.ios.min_os
    _ => ""
  }
  {
    project_dir,
    entry_pkg,
    target,
    release,
    min_os,
    android_min_sdk: manifest.android.min_sdk,
    stub_libs,
    use_ccache,
  }
}

///|
async fn cmd_build(args : Array[String], self_exe : String) -> Unit {
  let mut targets_raw = "macos-arm64"
  let mut release = false
  let mut project_arg = ""
  let mut manifest_arg = ""
  let mut use_ccache = true
  let stub_libs : Array[String] = []
  let mut i = 0
  while i < args.length() {
    match args[i] {
      "-t" | "--target" => {
        if i + 1 >= args.length() {
          die("Missing value for --target", code=2)
        }
        targets_raw = args[i + 1]
        i += 2
      }
      "--release" => {
        release = true
        i += 1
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
      "--no-ccache" => {
        use_ccache = false
        i += 1
      }
      "--stub-lib" => {
        if i + 1 >= args.length() {
          die("Missing value for --stub-lib", code=2)
        }
        stub_libs.push(args[i + 1])
        i += 2
      }
      other => die("Unknown build option '\{other}'", code=2)
    }
  }

  let (project_dir, manifest_path) = resolve_project_and_manifest(
    project_arg, manifest_arg,
  )
  let manifest = @Manifest.load_manifest(manifest_path) catch {
    err => die("Manifest error: \{err}", code=2)
  }
  let targets = parse_targets_csv(targets_raw)
  for target in targets {
    let plan = make_build_plan(
      manifest, project_dir, target, release, use_ccache, stub_libs,
    )
    let res = @Build.execute_build(plan, self_exe)
    if !res.ok {
      die(
        "Build failed for \{@Shim.target_id(target)}: \{res.error_msg}",
        code=res.exit_code,
      )
    }
    println(
      "[mbt-xtool] built \{@Shim.target_id(target)} -> \{res.artifact_path} (target-dir: \{res.target_dir})",
    )
  }
}

///|
async fn cmd_pack(
  args : Array[String],
  self_exe : String,
) -> Array[(String, String, String)] {
  let mut targets_raw = "macos-arm64"
  let mut format_override = ""
  let mut release = false
  let mut project_arg = ""
  let mut manifest_arg = ""
  let mut out_dir_arg = ""
  let mut skip_codesign = false
  let mut use_ccache = true
  let stub_libs : Array[String] = []
  let mut i = 0
  while i < args.length() {
    match args[i] {
      "-t" | "--target" => {
        if i + 1 >= args.length() {
          die("Missing value for --target", code=2)
        }
        targets_raw = args[i + 1]
        i += 2
      }
      "--format" | "-f" => {
        if i + 1 >= args.length() {
          die("Missing value for --format", code=2)
        }
        format_override = args[i + 1]
        i += 2
      }
      "--release" => {
        release = true
        i += 1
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
      "--out" | "-o" => {
        if i + 1 >= args.length() {
          die("Missing value for --out", code=2)
        }
        out_dir_arg = args[i + 1]
        i += 2
      }
      "--skip-codesign" => {
        skip_codesign = true
        i += 1
      }
      "--no-ccache" => {
        use_ccache = false
        i += 1
      }
      "--stub-lib" => {
        if i + 1 >= args.length() {
          die("Missing value for --stub-lib", code=2)
        }
        stub_libs.push(args[i + 1])
        i += 2
      }
      other => die("Unknown pack option '\{other}'", code=2)
    }
  }

  let (project_dir, manifest_path) = resolve_project_and_manifest(
    project_arg, manifest_arg,
  )
  let manifest = @Manifest.load_manifest(manifest_path) catch {
    err => die("Manifest error: \{err}", code=2)
  }
  let caps = @Manifest.map_capabilities(
    manifest.capabilities.allow,
    manifest.capabilities.reasons,
  ) catch {
    err => die("Capability mapping error: \{err}", code=2)
  }

  let out_base = if out_dir_arg.is_empty() {
    join_path(project_dir, "dist")
  } else {
    out_dir_arg
  }
  let targets = parse_targets_csv(targets_raw)
  let outputs : Array[(String, String, String)] = []

  for target in targets {
    let plan = make_build_plan(
      manifest, project_dir, target, release, use_ccache, stub_libs,
    )
    let bres = @Build.execute_build(plan, self_exe)
    if !bres.ok {
      die(
        "Build failed for \{@Shim.target_id(target)}: \{bres.error_msg}",
        code=bres.exit_code,
      )
    }
    let tid = @Shim.target_id(target)
    match target {
      MacosArm64 | MacosX86_64 => {
        let spec = @Pack.MacosPackSpec::new(
          app_name=manifest.app.name,
          exec_name=manifest.app.slug,
          bundle_id=manifest.app.id,
          version=manifest.app.version,
          build_number="\{manifest.app.build_number}",
          min_macos_version=manifest.apple.macos.min_os,
          binary_path=bres.artifact_path,
          out_dir=join_path(out_base, "macos"),
          extra_plist_keys=caps.apple_plist_keys,
          skip_codesign~,
        )
        let pout = @Pack.pack_macos_app(spec) catch {
          err => die("Pack macos failed: \{err}")
        }
        println(
          "[mbt-xtool] packed \{tid} (\{pout.format}) -> \{pout.artifact_path}",
        )
        outputs.push((tid, pout.artifact_path, manifest.app.slug))
      }
      AndroidArm64 | AndroidX86_64 => {
        let abi = if target == AndroidArm64 { "arm64-v8a" } else { "x86_64" }
        let pkg_id = if manifest.android.application_id.is_empty() {
          sanitize_android_id(manifest.app.id)
        } else {
          sanitize_android_id(manifest.android.application_id)
        }
        let spec = @Pack.AndroidPackSpec::new(
          app_name=manifest.app.name,
          package_id=pkg_id,
          lib_slug=manifest.app.slug,
          native_lib_path=bres.artifact_path,
          out_dir=join_path(out_base, "android"),
          version_code=manifest.app.build_number,
          version_name=manifest.app.version,
          min_sdk=manifest.android.min_sdk,
          target_sdk=manifest.android.target_sdk,
          abi~,
          permissions=caps.android_permissions,
        )
        let pout = @Pack.pack_android_apk(spec) catch {
          err => die("Pack android failed: \{err}")
        }
        println(
          "[mbt-xtool] packed \{tid} (\{pout.format}) -> \{pout.artifact_path} (sha256=\{pout.sha256})",
        )
        outputs.push((tid, pout.artifact_path, manifest.app.slug))
      }
      LinuxX86_64 | LinuxArm64 => {
        let arch = if target == LinuxArm64 { "arm64" } else { "amd64" }
        let cats = manifest.linux.categories.join(";") + ";"
        let spec = @Pack.LinuxPackSpec::new(
          package_name=manifest.app.slug,
          app_name=manifest.app.name,
          exec_name=manifest.app.slug,
          binary_path=bres.artifact_path,
          out_dir=join_path(out_base, "linux"),
          version=manifest.app.version,
          arch~,
          desktop_id=manifest.app.id,
          categories=cats,
        )
        let fmt = if format_override.is_empty() {
          if manifest.linux.formats.length() > 0 &&
            (
              manifest.linux.formats[0] == "tar.gz" ||
              manifest.linux.formats[0] == "targz"
            ) {
            "targz"
          } else {
            "deb"
          }
        } else {
          format_override
        }
        let pout = if fmt == "targz" || fmt == "tar.gz" {
          @Pack.pack_linux_targz(spec) catch {
            err => die("Pack linux targz failed: \{err}")
          }
        } else {
          @Pack.pack_linux_deb(spec) catch {
            err => die("Pack linux deb failed: \{err}")
          }
        }
        println(
          "[mbt-xtool] packed \{tid} (\{pout.format}) -> \{pout.artifact_path} (sha256=\{pout.sha256})",
        )
        outputs.push((tid, pout.artifact_path, manifest.app.slug))
      }
      Web => {
        let spec = @Pack.WebPackSpec::new(
          app_name=manifest.app.name,
          slug=manifest.app.slug,
          js_path=bres.artifact_path,
          out_dir=join_path(out_base, "web"),
          title=manifest.app.name,
        )
        let pout = @Pack.pack_web(spec) catch {
          err => die("Pack web failed: \{err}")
        }
        println(
          "[mbt-xtool] packed \{tid} (\{pout.format}) -> \{pout.artifact_path}",
        )
        outputs.push((tid, pout.artifact_path, manifest.app.slug))
      }
      other =>
        die(
          "Pack for target '\{@Shim.target_id(other)}' is scheduled for Phase 1/2",
          code=2,
        )
    }
  }
  outputs
}

///|
async fn cmd_run(args : Array[String], self_exe : String) -> Unit {
  let outputs = cmd_pack(args, self_exe)
  for item in outputs {
    let (tid, artifact, slug) = item
    if tid.has_prefix("macos-") {
      let inner_bin = join_path(join_path(artifact, "Contents/MacOS"), slug)
      if (@fs.exists(inner_bin) catch { _ => false }) {
        let res = @process.run(
          inner_bin,
          [],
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
        println("[mbt-xtool] packaged bundle ready at \{artifact}")
      }
    } else {
      println("[mbt-xtool] packaged artifact ready at \{artifact}")
    }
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
      "Usage: mbt-xtool linux-stubs --mbt-linux <dir> --out <dir> [--arch x86_64|aarch64]",
      code=2,
    )
  }
  let llvm_ifs = @Build.discover_llvm_bin("llvm-ifs").unwrap_or("llvm-ifs")
  let stubs = @Pack.generate_linux_micro_stubs(
    mbt_linux_dir, out_dir, arch, llvm_ifs,
  ) catch {
    err => die("linux-stubs failed: \{err}")
  }
  println(
    "[mbt-xtool] generated \{stubs.length()} ELF stub .so files in \{out_dir}",
  )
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
      println("mbt-xtool 0.1.0 (core: \{@CoreFfi.core_version()})")
    "doctor" => cmd_doctor(rest)
    "new" => cmd_new(rest)
    "build" => cmd_build(rest, self_exe)
    "pack" => {
      let _ = cmd_pack(rest, self_exe)
    }
    "run" => cmd_run(rest, self_exe)
    "linux-stubs" => cmd_linux_stubs(rest)
    other => {
      println("[mbt-xtool] Unknown command '\{other}'\n")
      print_usage()
      c_exit(2)
    }
  }
}
