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
    #|  devices [--json]                      List connected/ready targets (host, Android, iOS, Web)
    #|  sdk list [--json]                     Inspect installed & cached cross-platform SDKs/sysroots
    #|  sdk install <linux-stubs|windows> ... Install Linux ELF micro-stubs or Windows MSVC SDK (xwin)
    #|  sdk extract-xcode <Xcode.xip>         Extract Darwin .tbd sysroot locally from Xcode.xip
    #|  new <dir> [--name N] [--id ID]        Scaffold a MoonBit app with mbt-app.toml
    #|  build [-t <t1,t2>] [--release]        Cross-compile targets into isolated _build/xtool/<triple>
    #|  pack  [-t <t1,t2>] [--format <fmt>]   Build & pack (.app/.ipa, .apk, .deb/.rpm/.AppImage, .zip/.msix, web)
    #|  sign  <artifact> [--verify]           Cross-platform Apple Mach-O/.app signing & inspection
    #|  run   [-t <target>] [-d <device>]     Build, pack, and launch on desktop / iOS Sim / Android
    #|  symbolize <crash.log> --binary <path> Symbolize Android/Linux/Apple crash backtraces
    #|  cap-gen [--manifest <m>] [--out <f>]  Generate opraying/caps SessionScope MoonBit allowlist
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
) -> Array[(String, String, String, String)] {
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
  let icon_png : String? = if manifest.app.icon.is_empty() {
    None
  } else {
    let abs_icon = join_path(project_dir, manifest.app.icon)
    if (@fs.exists(abs_icon) catch { _ => false }) {
      Some(abs_icon)
    } else {
      None
    }
  }
  let targets = parse_targets_csv(targets_raw)
  let outputs : Array[(String, String, String, String)] = []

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
          icon_png~,
          skip_codesign~,
        )
        let pout = @Pack.pack_macos_app(spec) catch {
          err => die("Pack macos failed: \{err}")
        }
        println(
          "[mbt-xtool] packed \{tid} (\{pout.format}) -> \{pout.artifact_path}",
        )
        outputs.push(
          (tid, pout.artifact_path, manifest.app.slug, manifest.app.id),
        )
      }
      IosArm64 | IosSimArm64 => {
        let assets_car : String? = if manifest.apple.prebuilt_assets_car.is_empty() {
          None
        } else {
          let p = join_path(project_dir, manifest.apple.prebuilt_assets_car)
          if (@fs.exists(p) catch { _ => false }) {
            Some(p)
          } else {
            None
          }
        }
        let spec = @Pack.IosPackSpec::new(
          app_name=manifest.app.name,
          exec_name=manifest.app.slug,
          bundle_id=manifest.app.id,
          version=manifest.app.version,
          build_number="\{manifest.app.build_number}",
          min_ios_version=manifest.apple.ios.min_os,
          binary_path=bres.artifact_path,
          out_dir=join_path(out_base, "ios"),
          devices=manifest.apple.ios.devices,
          orientations=manifest.apple.ios.orientations,
          usage_descriptions=manifest.capabilities.reasons,
          extra_plist_keys=caps.apple_plist_keys,
          icon_png~,
          prebuilt_assets_car=assets_car,
          skip_codesign~,
        )
        let fmt = format_override.trim().to_owned().to_lower()
        let pout = if fmt == "ipa" {
          @Pack.pack_ios_ipa(spec) catch {
            err => die("Pack ios ipa failed: \{err}")
          }
        } else {
          @Pack.pack_ios_app(spec) catch {
            err => die("Pack ios app failed: \{err}")
          }
        }
        println(
          "[mbt-xtool] packed \{tid} (\{pout.format}) -> \{pout.artifact_path}",
        )
        outputs.push(
          (tid, pout.artifact_path, manifest.app.slug, manifest.app.id),
        )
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
          icon_png~,
        )
        let pout = @Pack.pack_android_apk(spec) catch {
          err => die("Pack android failed: \{err}")
        }
        println(
          "[mbt-xtool] packed \{tid} (\{pout.format}) -> \{pout.artifact_path} (sha256=\{pout.sha256})",
        )
        outputs.push(
          (tid, pout.artifact_path, manifest.app.slug, manifest.app.id),
        )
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
          icon_png~,
        )
        let fmt = if format_override.is_empty() {
          if manifest.linux.formats.length() > 0 {
            manifest.linux.formats[0].to_lower()
          } else {
            "deb"
          }
        } else {
          format_override.trim().to_owned().to_lower()
        }
        let pout = match fmt {
          "targz" | "tar.gz" =>
            @Pack.pack_linux_targz(spec) catch {
              err => die("Pack linux targz failed: \{err}")
            }
          "rpm" =>
            @Pack.pack_linux_rpm(spec) catch {
              err => die("Pack linux rpm failed: \{err}")
            }
          "appimage" =>
            @Pack.pack_linux_appimage(spec) catch {
              err => die("Pack linux appimage failed: \{err}")
            }
          _ =>
            @Pack.pack_linux_deb(spec) catch {
              err => die("Pack linux deb failed: \{err}")
            }
        }
        println(
          "[mbt-xtool] packed \{tid} (\{pout.format}) -> \{pout.artifact_path} (sha256=\{pout.sha256})",
        )
        outputs.push(
          (tid, pout.artifact_path, manifest.app.slug, manifest.app.id),
        )
      }
      WindowsX86_64 | WindowsArm64 => {
        let win_arch = if target == WindowsArm64 { "arm64" } else { "x64" }
        let pub_name = if manifest.app.publisher.is_empty() {
          "CN=Opraying Labs"
        } else if manifest.app.publisher.contains("=") {
          manifest.app.publisher
        } else {
          "CN=\{manifest.app.publisher}"
        }
        let llvm_rc_path = @Build.discover_llvm_bin("llvm-rc")
        let spec = @Pack.WindowsPackSpec::new(
          app_name=manifest.app.name,
          slug=manifest.app.slug,
          identity_name=manifest.app.id,
          publisher=pub_name,
          publisher_display_name=manifest.app.publisher,
          version=manifest.app.version,
          arch=win_arch,
          binary_path=bres.artifact_path,
          out_dir=join_path(out_base, "windows"),
          capabilities=caps.windows_capabilities,
          dpi_awareness=manifest.windows.dpi_awareness,
          utf8_codepage=manifest.windows.utf8_codepage,
          icon_png~,
          llvm_rc_path~,
        )
        let fmt = if format_override.is_empty() {
          if manifest.windows.formats.length() > 0 &&
            manifest.windows.formats[0].to_lower() == "msix" {
            "msix"
          } else {
            "zip"
          }
        } else {
          format_override.trim().to_owned().to_lower()
        }
        let pout = if fmt == "msix" {
          @Pack.pack_windows_msix(spec) catch {
            err => die("Pack windows msix failed: \{err}")
          }
        } else {
          @Pack.pack_windows_zip(spec) catch {
            err => die("Pack windows zip failed: \{err}")
          }
        }
        println(
          "[mbt-xtool] packed \{tid} (\{pout.format}) -> \{pout.artifact_path} (sha256=\{pout.sha256})",
        )
        outputs.push(
          (tid, pout.artifact_path, manifest.app.slug, manifest.app.id),
        )
      }
      Web => {
        let spec = @Pack.WebPackSpec::new(
          app_name=manifest.app.name,
          slug=manifest.app.slug,
          js_path=bres.artifact_path,
          out_dir=join_path(out_base, "web"),
          title=manifest.app.name,
          icon_png~,
        )
        let pout = @Pack.pack_web(spec) catch {
          err => die("Pack web failed: \{err}")
        }
        println(
          "[mbt-xtool] packed \{tid} (\{pout.format}) -> \{pout.artifact_path}",
        )
        outputs.push(
          (tid, pout.artifact_path, manifest.app.slug, manifest.app.id),
        )
      }
    }
  }
  outputs
}

///|
async fn cmd_run(args : Array[String], self_exe : String) -> Unit {
  let mut device_id = ""
  let pack_args : Array[String] = []
  let mut i = 0
  while i < args.length() {
    match args[i] {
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
    } else if tid.has_prefix("ios-sim-") {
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
      println("[mbt-xtool] installed \{artifact} on Simulator \{sim_udid}")
      let launch_res = @process.run(
        "xcrun",
        ["simctl", "launch", sim_udid, bundle_id],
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
      println("[mbt-xtool] installed \{artifact} on Android device \{dev_id}")
    } else {
      println("[mbt-xtool] packaged artifact ready at \{artifact}")
    }
  }
}

///|
async fn discover_adb_bin() -> String {
  for env_name in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
    if @env.get_env_var(env_name) is Some(root) && !root.is_empty() {
      let cand = join_path(root, "platform-tools/adb")
      if (@fs.exists(cand) catch { _ => false }) {
        return cand
      }
    }
  }
  let brew_adb = "/opt/homebrew/share/android-commandlinetools/platform-tools/adb"
  if (@fs.exists(brew_adb) catch { _ => false }) {
    return brew_adb
  }
  "adb"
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
          "Usage: mbt-xtool sdk extract-xcode <Xcode.xip> [--out <dir>] [--slim|--full]",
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
          "Usage: mbt-xtool sdk install <linux-stubs|windows> [options]",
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
            "[mbt-xtool] installed \{stubs.length()} Linux stub .so files (arch=\{arch})",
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
        other =>
          die(
            "Unknown sdk install target '\{other}' (supported: linux-stubs, windows)",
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
      "Usage: mbt-xtool sign <artifact> [--verify] [--p12 <file>] [--entitlements <plist>]",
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
    println("[mbt-xtool] signed -> \{res}")
  }
  let info = @Sign.verify_apple(target_path) catch {
    err => die("verify failed: \{err}")
  }
  println(
    "[mbt-xtool] apple-verify: signed=\{info.signed} id=\{info.identifier} platform=\{info.platform} minos=\{info.minos} sdk=\{info.sdk} der_entitlements=\{info.has_der_entitlements}",
  )
  if !info.sdk_warning.is_empty() {
    println("[mbt-xtool] WARNING: \{info.sdk_warning}")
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
    die(
      "Usage: mbt-xtool symbolize <crash.log> --binary <path> [--json]",
      code=2,
    )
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
    println("[mbt-xtool] generated capability scope -> \{out_file}")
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
    "devices" => cmd_devices(rest)
    "sdk" => cmd_sdk(rest)
    "new" => cmd_new(rest)
    "build" => cmd_build(rest, self_exe)
    "pack" => {
      let _ = cmd_pack(rest, self_exe)
    }
    "sign" => cmd_sign(rest)
    "run" => cmd_run(rest, self_exe)
    "symbolize" => cmd_symbolize(rest)
    "cap-gen" => cmd_cap_gen(rest)
    "linux-stubs" => cmd_linux_stubs(rest)
    other => {
      println("[mbt-xtool] Unknown command '\{other}'\n")
      print_usage()
      c_exit(2)
    }
  }
}
