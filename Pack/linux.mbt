///|
#derive(Debug)
pub(all) struct LinuxPackSpec {
  package_name : String
  app_name : String
  exec_name : String
  binary_path : String
  out_dir : String
  version : String
  arch : String
  maintainer : String
  depends : String
  description : String
  desktop_id : String
  categories : String
  startup_wm_class : String
  terminal : Bool
  icon_path : String?
  icon_png : String?
  appimage_runtime_path : String?
  extra_libs : Array[(String, String)]
  assets : Array[(String, String)]
}

///|
pub fn LinuxPackSpec::new(
  package_name~ : String,
  app_name~ : String,
  binary_path~ : String,
  out_dir~ : String,
  version~ : String,
  exec_name~ : String = "",
  arch~ : String = "amd64",
  maintainer~ : String = "MoonBit App <dev@example.com>",
  depends~ : String = "",
  description~ : String = "MoonBit native application",
  desktop_id~ : String = "",
  categories~ : String = "Utility;",
  startup_wm_class~ : String = "",
  terminal~ : Bool = false,
  icon_path~ : String? = None,
  icon_png~ : String? = None,
  appimage_runtime_path~ : String? = None,
  extra_libs~ : Array[(String, String)] = [],
  assets~ : Array[(String, String)] = [],
) -> LinuxPackSpec {
  let pkg_norm = normalize_deb_pkg_name(package_name)
  let resolved_exec = if exec_name.is_empty() { pkg_norm } else { exec_name }
  let resolved_desktop = if desktop_id.is_empty() {
    pkg_norm
  } else {
    desktop_id
  }
  {
    package_name: pkg_norm,
    app_name,
    exec_name: resolved_exec,
    binary_path,
    out_dir,
    version,
    arch,
    maintainer,
    depends,
    description,
    desktop_id: resolved_desktop,
    categories,
    startup_wm_class,
    terminal,
    icon_path,
    icon_png,
    appimage_runtime_path,
    extra_libs,
    assets,
  }
}

///|
fn normalize_deb_pkg_name(raw : String) -> String {
  let buf = StringBuilder()
  let mut started = false
  for ch in raw {
    if (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') {
      buf.write_char(ch)
      started = true
    } else if ch >= 'A' && ch <= 'Z' {
      buf.write_char(Int32::unsafe_to_char(ch.to_int() + 32))
      started = true
    } else if started && (ch == '+' || ch == '.' || ch == '-') {
      buf.write_char(ch)
    } else if started && (ch == '_' || ch == ' ') {
      buf.write_char('-')
    }
  }
  let res = buf.to_string()
  if res.length() < 2 {
    if res.is_empty() {
      "mbt-app"
    } else {
      "\{res}-app"
    }
  } else {
    res
  }
}

///|
fn normalize_deb_arch(arch : String) -> String {
  match arch.trim().to_owned() {
    "x86_64" | "x64" | "amd64" | "x86_64-linux-gnu" => "amd64"
    "aarch64" | "arm64" | "aarch64-linux-gnu" => "arm64"
    other => other
  }
}

///|
fn normalize_rpm_arch(arch : String) -> String {
  match arch.trim().to_owned() {
    "x86_64" | "x64" | "amd64" | "x86_64-linux-gnu" => "x86_64"
    "aarch64" | "arm64" | "aarch64-linux-gnu" => "aarch64"
    other => other
  }
}

///|
fn resolve_linux_icon(spec : LinuxPackSpec) -> String? {
  if spec.icon_path is Some(p) && !p.is_empty() {
    Some(p)
  } else if spec.icon_png is Some(p) && !p.is_empty() {
    Some(p)
  } else {
    None
  }
}

///|
fn sanitize_desktop_line(s : String) -> String {
  let buf = StringBuilder()
  for ch in s {
    if ch == '\n' || ch == '\r' || ch == '\u{0000}' {
      buf.write_char(' ')
    } else {
      buf.write_char(ch)
    }
  }
  buf.to_string().trim().to_owned()
}

///|
fn sh_single_quote(s : String) -> String {
  let buf = StringBuilder()
  buf.write_char('\'')
  for ch in s {
    if ch == '\'' {
      buf.write_string("'\"'\"'")
    } else {
      buf.write_char(ch)
    }
  }
  buf.write_char('\'')
  buf.to_string()
}

///|
pub fn map_soname_to_deb_pkg(soname : String) -> String? {
  match soname.trim().to_owned() {
    "libgtk-4.so.1" => Some("libgtk-4-1")
    "libadwaita-1.so.0" => Some("libadwaita-1-0")
    "libcairo.so.2" => Some("libcairo2")
    "libcairo-gobject.so.2" => Some("libcairo-gobject2")
    "libglib-2.0.so.0" => Some("libglib2.0-0")
    "libgobject-2.0.so.0" => Some("libglib2.0-0")
    "libgio-2.0.so.0" => Some("libglib2.0-0")
    "libpango-1.0.so.0" => Some("libpango-1.0-0")
    "libpangocairo-1.0.so.0" => Some("libpangocairo-1.0-0")
    "libgdk_pixbuf-2.0.so.0" => Some("libgdk-pixbuf-2.0-0")
    "libgraphene-1.0.so.0" => Some("libgraphene-1.0-0")
    "libvulkan.so.1" => Some("libvulkan1")
    "libasound.so.2" => Some("libasound2 | libasound2t64")
    "libpulse.so.0" => Some("libpulse0")
    "libwebkitgtk-6.0.so.4" => Some("libwebkitgtk-6.0-4")
    "libgstreamer-1.0.so.0" => Some("libgstreamer1.0-0")
    _ => None
  }
}

///|
fn find_readelf_bin() -> String? {
  for tool in ["llvm-readelf", "readelf"] {
    if find_in_path(tool) is Some(p) {
      return Some(p)
    }
  }
  if @env.get_env_var("DEV_LLVM_BIN") is Some(dir) && !dir.trim().is_empty() {
    let cand = join_path(dir.trim().to_owned(), "llvm-readelf")
    if (@CoreFfi.fs_is_file(cand) catch { _ => false }) {
      return Some(cand)
    }
  }
  for
    dir in ["/opt/homebrew/opt/llvm/bin", "/usr/local/opt/llvm/bin", "/usr/bin"] {
    for tool in ["llvm-readelf", "readelf"] {
      let cand = join_path(dir, tool)
      if (@CoreFfi.fs_is_file(cand) catch { _ => false }) {
        return Some(cand)
      }
    }
  }
  if (@CoreFfi.fs_is_dir("/nix/store") catch { _ => false }) {
    let entries = @CoreFfi.fs_list_dir("/nix/store") catch { _ => [] }
    for entry in entries {
      if entry.contains("dev-llvm") || entry.contains("-llvm-") {
        let cand = join_path(join_path("/nix/store", entry), "bin/llvm-readelf")
        if (@CoreFfi.fs_is_file(cand) catch { _ => false }) {
          return Some(cand)
        }
      }
    }
  }
  None
}

///|
fn run_readelf(args : Array[String]) -> String {
  match find_readelf_bin() {
    Some(bin) => {
      let res = @CoreFfi.exec(bin, args) catch { _ => return "" }
      if res.exit_code == 0 {
        res.stdout
      } else {
        ""
      }
    }
    None => ""
  }
}

///|
/// Extracts ELF `DT_NEEDED` shared library SONAMEs via `llvm-readelf -d` / `readelf -d`.
pub fn inspect_elf_needed_libs(binary_path : String) -> Array[String] {
  let out = run_readelf(["-d", binary_path])
  let libs : Array[String] = []
  for raw in out.split("\n") {
    let line = raw.trim().to_owned()
    if !line.contains("(NEEDED)") {
      continue
    }
    match line.find("[") {
      Some(s) => {
        let rest = line.clamped_view(start=s + 1, end=line.length()).to_owned()
        if rest.find("]") is Some(e) {
          let name = rest.clamped_view(start=0, end=e).trim().to_owned()
          if !name.is_empty() && !libs.contains(name) {
            libs.push(name)
          }
        }
      }
      None => ()
    }
  }
  libs
}

///|
fn parse_glibc_pair(ver : String) -> (Int32, Int32)? {
  let parts : Array[String] = ver
    .trim()
    .split(".")
    .map(fn(v) { v.to_owned() })
    .collect()
  if parts.length() < 2 {
    return None
  }
  let parse_num = fn(s : String) -> Int32? {
    if s.is_empty() {
      return None
    }
    let mut acc : Int32 = 0
    for ch in s {
      if ch >= '0' && ch <= '9' {
        acc = acc * 10 + (ch.to_int() - '0'.to_int())
      } else {
        return None
      }
    }
    Some(acc)
  }
  match (parse_num(parts[0]), parse_num(parts[1])) {
    (Some(maj), Some(min)) => Some((maj, min))
    _ => None
  }
}

///|
/// Scans ELF version requirements for the maximum `GLIBC_X.Y` symbol version.
pub fn inspect_elf_max_glibc(binary_path : String) -> String? {
  let out = run_readelf(["--version-info", binary_path])
  if out.is_empty() {
    return None
  }
  let mut best : (Int32, Int32)? = None
  let mut best_str : String? = None
  for raw in out.split("\n") {
    let line = raw.trim().to_owned()
    if !line.contains("GLIBC_") {
      continue
    }
    match line.find("GLIBC_") {
      Some(idx) => {
        let tail = line
          .clamped_view(start=idx + 6, end=line.length())
          .to_owned()
        let vbuf = StringBuilder()
        for ch in tail {
          if (ch >= '0' && ch <= '9') || ch == '.' {
            vbuf.write_char(ch)
          } else {
            break
          }
        }
        let vstr = vbuf.to_string()
        if parse_glibc_pair(vstr) is Some((maj, min)) {
          let is_newer = match best {
            None => true
            Some((bmaj, bmin)) => maj > bmaj || (maj == bmaj && min > bmin)
          }
          if is_newer {
            best = Some((maj, min))
            best_str = Some(vstr)
          }
        }
      }
      None => ()
    }
  }
  best_str
}

///|
pub fn glibc_exceeds(actual : String, min_glibc : String) -> Bool {
  match (parse_glibc_pair(actual), parse_glibc_pair(min_glibc)) {
    (Some((amaj, amin)), Some((mmaj, mmin))) =>
      amaj > mmaj || (amaj == mmaj && amin > mmin)
    _ => false
  }
}

///|
pub fn infer_deb_depends_from_elf(
  binary_path : String,
  extra_depends : Array[String],
) -> String {
  let pkgs : Array[String] = []
  let add_unique = fn(p : String) {
    let t = p.trim().to_owned()
    if !t.is_empty() && !pkgs.contains(t) {
      pkgs.push(t)
    }
  }
  for dep in extra_depends {
    add_unique(dep)
  }
  let info = @CoreFfi.inspect_elf(binary_path) catch {
    _ => return pkgs.join(", ")
  }
  if info.is_elf {
    for soname in inspect_elf_needed_libs(binary_path) {
      if map_soname_to_deb_pkg(soname) is Some(pkg) {
        add_unique(pkg)
      }
    }
  }
  pkgs.join(", ")
}

///|
/// Infers RPM `Requires` entries (`<soname>()(64bit)`) from ELF `DT_NEEDED`,
/// keeping only user-supplied dependencies that do not use Debian `|` syntax.
pub fn infer_rpm_requires_from_elf(
  binary_path : String,
  extra_depends : Array[String],
) -> String {
  let reqs : Array[String] = []
  let add_unique = fn(r : String) {
    let t = r.trim().to_owned()
    if !t.is_empty() && !t.contains("|") && !reqs.contains(t) {
      reqs.push(t)
    }
  }
  for dep in extra_depends {
    add_unique(dep)
  }
  let info = @CoreFfi.inspect_elf(binary_path) catch {
    _ => return reqs.join(", ")
  }
  if info.is_elf {
    let suffix = if info.machine == 183 || info.machine == 62 {
      "()(64bit)"
    } else {
      ""
    }
    for soname in inspect_elf_needed_libs(binary_path) {
      if soname.has_prefix("linux-vdso.") ||
        soname.has_prefix("ld-linux-") ||
        soname == "libc.so.6" ||
        soname == "libm.so.6" ||
        soname == "libpthread.so.0" ||
        soname == "libdl.so.2" {
        continue
      }
      add_unique("\{soname}\{suffix}")
    }
  }
  reqs.join(", ")
}

///|
pub fn render_linux_desktop(spec : LinuxPackSpec) -> String {
  let exec_name = sanitize_desktop_line(
    if spec.exec_name.is_empty() {
      sanitize_slug(spec.package_name)
    } else {
      spec.exec_name
    },
  )
  let icon_name = sanitize_desktop_line(
    if spec.desktop_id.is_empty() {
      sanitize_slug(spec.package_name)
    } else {
      spec.desktop_id
    },
  )
  let cats = sanitize_desktop_line(
    if spec.categories.is_empty() {
      "Utility;"
    } else {
      spec.categories
    },
  )
  let app_name = sanitize_desktop_line(spec.app_name)
  let desc = sanitize_desktop_line(spec.description)
  let term_str = if spec.terminal { "true" } else { "false" }
  let entries : Array[(String, String)] = [
    ("Type", "Application"),
    ("Version", "1.0"),
    ("Name", app_name),
    ("Comment", desc),
    ("Exec", exec_name),
  ]
  if resolve_linux_icon(spec) is Some(_) {
    entries.push(("Icon", icon_name))
  }
  entries.push(("Terminal", term_str))
  entries.push(("Categories", cats))
  let wm_class = sanitize_desktop_line(spec.startup_wm_class)
  if !wm_class.is_empty() {
    entries.push(("StartupWMClass", wm_class))
  }
  @Desktop.render_desktop(
    @Desktop.DesktopFile::new([{ name: "Desktop Entry", entries, }]),
  )
}

///|
fn stage_linux_icon_file(
  spec : LinuxPackSpec,
  stage_dir : String,
) -> (String, Bool)? raise PackError {
  match resolve_linux_icon(spec) {
    None => None
    Some(icon_src) =>
      if icon_src.to_lower().has_suffix(".svg") {
        Some((icon_src, true))
      } else {
        let out_256 = join_path(stage_dir, "icon_256.png")
        generate_icons(
          IconGenerateSpec::new(
            src_png=icon_src,
            linux_icon_256_path=Some(out_256),
          ),
        )
        |> ignore
        Some((out_256, false))
      }
  }
}

///|
fn render_linux_lib_wrapper(pkg_name : String, exec_name : String) -> String {
  let lib_dir = sh_single_quote("/usr/lib/\{pkg_name}")
  let bin_path = sh_single_quote("/usr/lib/\{pkg_name}/\{exec_name}")
  "#!/bin/sh\nexport LD_LIBRARY_PATH=\{lib_dir}${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}\nexec \{bin_path} \"$@\"\n"
}

///|
fn collect_dir_files(
  src_dir : String,
  prefix_rel : String,
  out : Array[(String, String)],
) -> Unit raise PackError {
  let entries = @CoreFfi.fs_list_dir(src_dir) catch {
    err => raise PackError("list_dir '\{src_dir}': \{err}")
  }
  for name in entries {
    let full = join_path(src_dir, name)
    let rel = join_path(prefix_rel, name)
    let is_sym = @CoreFfi.fs_is_symlink(full) catch { _ => false }
    if is_sym {
      out.push((full, rel))
      continue
    }
    let is_dir = @CoreFfi.fs_is_dir(full) catch { _ => false }
    if is_dir {
      collect_dir_files(full, rel, out)
    } else {
      out.push((full, rel))
    }
  }
}

///|
fn expand_asset_files(
  assets : Array[(String, String)],
  base_prefix : String,
) -> Array[(String, String)] raise PackError {
  let out : Array[(String, String)] = []
  for pair in assets {
    let (src, raw_rel) = pair
    let rel = validate_rel_path(raw_rel)
    let is_dir = @CoreFfi.fs_is_dir(src) catch { _ => false }
    if is_dir {
      collect_dir_files(src, join_path(base_prefix, rel), out)
    } else {
      out.push((src, join_path(base_prefix, rel)))
    }
  }
  out
}

///|
pub fn pack_linux_deb(spec : LinuxPackSpec) -> PackOutput raise PackError {
  if spec.package_name.is_empty() {
    raise PackError("Linux package_name must not be empty")
  }
  let bin_exists = @CoreFfi.fs_is_file(spec.binary_path) catch {
    err => raise PackError("check binary '\{spec.binary_path}': \{err}")
  }
  if !bin_exists {
    raise PackError("Linux binary not found: '\{spec.binary_path}'")
  }
  @CoreFfi.fs_mkdir_all(spec.out_dir) catch {
    err => raise PackError("mkdir '\{spec.out_dir}': \{err}")
  }

  let pkg_name = normalize_deb_pkg_name(spec.package_name)
  let deb_arch = normalize_deb_arch(spec.arch)
  let exec_name = validate_filename_segment(
    if spec.exec_name.is_empty() {
      pkg_name
    } else {
      spec.exec_name
    },
    "Linux exec_name",
  )
  let desktop_id = validate_filename_segment(
    if spec.desktop_id.is_empty() {
      pkg_name
    } else {
      spec.desktop_id
    },
    "Linux desktop_id",
  )

  let icon_stage = join_path(spec.out_dir, ".deb_icon_stage_\{pkg_name}")
  defer (@CoreFfi.fs_remove_all(icon_stage) catch { _ => () })

  let entries : Array[Json] = if spec.extra_libs.is_empty() {
    [
      Json::object({
        "deb_path": Json::string("usr/bin/\{exec_name}"),
        "src_path": Json::string(spec.binary_path),
        "mode": Json::number(493.0),
      }),
      Json::object({
        "deb_path": Json::string("usr/share/applications/\{desktop_id}.desktop"),
        "content_utf8": Json::string(render_linux_desktop(spec)),
        "mode": Json::number(420.0),
      }),
    ]
  } else {
    [
      Json::object({
        "deb_path": Json::string("usr/lib/\{pkg_name}/\{exec_name}"),
        "src_path": Json::string(spec.binary_path),
        "mode": Json::number(493.0),
      }),
      Json::object({
        "deb_path": Json::string("usr/bin/\{exec_name}"),
        "content_utf8": Json::string(
          render_linux_lib_wrapper(pkg_name, exec_name),
        ),
        "mode": Json::number(493.0),
      }),
      Json::object({
        "deb_path": Json::string("usr/share/applications/\{desktop_id}.desktop"),
        "content_utf8": Json::string(render_linux_desktop(spec)),
        "mode": Json::number(420.0),
      }),
    ]
  }

  for lib_pair in spec.extra_libs {
    let (src, raw_name) = lib_pair
    let lib_name = validate_rel_path(raw_name)
    entries.push(
      Json::object({
        "deb_path": Json::string("usr/lib/\{pkg_name}/\{lib_name}"),
        "src_path": Json::string(src),
        "mode": Json::number(493.0),
      }),
    )
  }

  if stage_linux_icon_file(spec, icon_stage) is Some((icon_src, is_svg)) {
    let icon_rel = if is_svg {
      "usr/share/icons/hicolor/scalable/apps/\{desktop_id}.svg"
    } else {
      "usr/share/icons/hicolor/256x256/apps/\{desktop_id}.png"
    }
    entries.push(
      Json::object({
        "deb_path": Json::string(icon_rel),
        "src_path": Json::string(icon_src),
        "mode": Json::number(420.0),
      }),
    )
  }

  for asset_pair in expand_asset_files(spec.assets, "usr/share/\{pkg_name}") {
    let (src, rel) = asset_pair
    entries.push(
      Json::object({
        "deb_path": Json::string(rel),
        "src_path": Json::string(src),
        "mode": Json::number(420.0),
      }),
    )
  }

  let deb_path = join_path(
    spec.out_dir,
    "\{pkg_name}_\{spec.version}_\{deb_arch}.deb",
  )
  let deb_spec = Json::object({
    "out_path": Json::string(deb_path),
    "package": Json::string(pkg_name),
    "version": Json::string(spec.version),
    "arch": Json::string(deb_arch),
    "maintainer": Json::string(spec.maintainer),
    "depends": Json::string(spec.depends),
    "description": Json::string(spec.description),
    "entries": Json::array(entries),
  })

  let out_path = @CoreFfi.deb_pack(deb_spec.stringify()) catch {
    err => raise PackError("deb_pack: \{err}")
  }
  let sha256 = @CoreFfi.sha256_file(out_path) catch {
    err => raise PackError("sha256 '\{out_path}': \{err}")
  }
  { artifact_path: out_path, format: "linux-deb", sha256, extra_files: [], }
}

///|
pub fn pack_linux_targz(spec : LinuxPackSpec) -> PackOutput raise PackError {
  if spec.package_name.is_empty() {
    raise PackError("Linux package_name must not be empty")
  }
  let bin_exists = @CoreFfi.fs_is_file(spec.binary_path) catch {
    err => raise PackError("check binary '\{spec.binary_path}': \{err}")
  }
  if !bin_exists {
    raise PackError("Linux binary not found: '\{spec.binary_path}'")
  }
  @CoreFfi.fs_mkdir_all(spec.out_dir) catch {
    err => raise PackError("mkdir '\{spec.out_dir}': \{err}")
  }

  let pkg_name = normalize_deb_pkg_name(spec.package_name)
  let arch_label = if spec.arch.is_empty() { "x86_64" } else { spec.arch }
  let exec_name = validate_filename_segment(
    if spec.exec_name.is_empty() {
      pkg_name
    } else {
      spec.exec_name
    },
    "Linux exec_name",
  )
  let desktop_id = validate_filename_segment(
    if spec.desktop_id.is_empty() {
      pkg_name
    } else {
      spec.desktop_id
    },
    "Linux desktop_id",
  )
  let root_prefix = "\{pkg_name}-\{spec.version}-\{arch_label}"

  let entries : Array[Json] = [
    Json::object({
      "archive_path": Json::string("\{root_prefix}/bin/\{exec_name}"),
      "src_path": Json::string(spec.binary_path),
      "mode": Json::number(493.0),
    }),
    Json::object({
      "archive_path": Json::string(
        "\{root_prefix}/share/applications/\{desktop_id}.desktop",
      ),
      "content_utf8": Json::string(render_linux_desktop(spec)),
      "mode": Json::number(420.0),
    }),
  ]

  for lib_pair in spec.extra_libs {
    let (src, raw_name) = lib_pair
    let lib_name = validate_rel_path(raw_name)
    entries.push(
      Json::object({
        "archive_path": Json::string("\{root_prefix}/lib/\{lib_name}"),
        "src_path": Json::string(src),
        "mode": Json::number(493.0),
      }),
    )
  }

  for
    asset_pair in expand_asset_files(
      spec.assets,
      "\{root_prefix}/share/\{pkg_name}",
    ) {
    let (src, rel) = asset_pair
    entries.push(
      Json::object({
        "archive_path": Json::string(rel),
        "src_path": Json::string(src),
        "mode": Json::number(420.0),
      }),
    )
  }

  let icon_stage = join_path(spec.out_dir, ".targz_icon_stage_\{pkg_name}")
  defer (@CoreFfi.fs_remove_all(icon_stage) catch { _ => () })

  if stage_linux_icon_file(spec, icon_stage) is Some((icon_src, is_svg)) {
    let icon_rel = if is_svg {
      "\{root_prefix}/share/icons/hicolor/scalable/apps/\{desktop_id}.svg"
    } else {
      "\{root_prefix}/share/icons/hicolor/256x256/apps/\{desktop_id}.png"
    }
    entries.push(
      Json::object({
        "archive_path": Json::string(icon_rel),
        "src_path": Json::string(icon_src),
        "mode": Json::number(420.0),
      }),
    )
  }

  let targz_path = join_path(
    spec.out_dir,
    "\{pkg_name}-\{spec.version}-\{arch_label}.tar.gz",
  )
  let targz_spec = Json::object({
    "out_path": Json::string(targz_path),
    "entries": Json::array(entries),
  })
  let out_path = @CoreFfi.targz_pack(targz_spec.stringify()) catch {
    err => raise PackError("targz_pack: \{err}")
  }
  let sha256 = @CoreFfi.sha256_file(out_path) catch {
    err => raise PackError("sha256 '\{out_path}': \{err}")
  }
  { artifact_path: out_path, format: "linux-targz", sha256, extra_files: [], }
}

///|
pub fn pack_linux_rpm(spec : LinuxPackSpec) -> PackOutput raise PackError {
  if spec.package_name.is_empty() {
    raise PackError("Linux package_name must not be empty")
  }
  let bin_exists = @CoreFfi.fs_is_file(spec.binary_path) catch {
    err => raise PackError("check binary '\{spec.binary_path}': \{err}")
  }
  if !bin_exists {
    raise PackError("Linux binary not found: '\{spec.binary_path}'")
  }
  @CoreFfi.fs_mkdir_all(spec.out_dir) catch {
    err => raise PackError("mkdir '\{spec.out_dir}': \{err}")
  }

  let pkg_name = normalize_deb_pkg_name(spec.package_name)
  let rpm_arch = normalize_rpm_arch(spec.arch)
  let exec_name = validate_filename_segment(
    if spec.exec_name.is_empty() {
      pkg_name
    } else {
      spec.exec_name
    },
    "Linux exec_name",
  )
  let desktop_id = validate_filename_segment(
    if spec.desktop_id.is_empty() {
      pkg_name
    } else {
      spec.desktop_id
    },
    "Linux desktop_id",
  )
  let summary = if spec.description.trim().is_empty() {
    spec.app_name
  } else {
    spec.description
  }

  let icon_stage = join_path(spec.out_dir, ".rpm_icon_stage_\{pkg_name}")
  defer (@CoreFfi.fs_remove_all(icon_stage) catch { _ => () })

  let entries : Array[Json] = if spec.extra_libs.is_empty() {
    [
      Json::object({
        "rpm_path": Json::string("/usr/bin/\{exec_name}"),
        "src_path": Json::string(spec.binary_path),
        "mode": Json::number(493.0),
      }),
      Json::object({
        "rpm_path": Json::string(
          "/usr/share/applications/\{desktop_id}.desktop",
        ),
        "content_utf8": Json::string(render_linux_desktop(spec)),
        "mode": Json::number(420.0),
      }),
    ]
  } else {
    [
      Json::object({
        "rpm_path": Json::string("/usr/lib/\{pkg_name}/\{exec_name}"),
        "src_path": Json::string(spec.binary_path),
        "mode": Json::number(493.0),
      }),
      Json::object({
        "rpm_path": Json::string("/usr/bin/\{exec_name}"),
        "content_utf8": Json::string(
          render_linux_lib_wrapper(pkg_name, exec_name),
        ),
        "mode": Json::number(493.0),
      }),
      Json::object({
        "rpm_path": Json::string(
          "/usr/share/applications/\{desktop_id}.desktop",
        ),
        "content_utf8": Json::string(render_linux_desktop(spec)),
        "mode": Json::number(420.0),
      }),
    ]
  }

  for lib_pair in spec.extra_libs {
    let (src, raw_name) = lib_pair
    let lib_name = validate_rel_path(raw_name)
    entries.push(
      Json::object({
        "rpm_path": Json::string("/usr/lib/\{pkg_name}/\{lib_name}"),
        "src_path": Json::string(src),
        "mode": Json::number(493.0),
      }),
    )
  }

  if stage_linux_icon_file(spec, icon_stage) is Some((icon_src, is_svg)) {
    let icon_rel = if is_svg {
      "/usr/share/icons/hicolor/scalable/apps/\{desktop_id}.svg"
    } else {
      "/usr/share/icons/hicolor/256x256/apps/\{desktop_id}.png"
    }
    entries.push(
      Json::object({
        "rpm_path": Json::string(icon_rel),
        "src_path": Json::string(icon_src),
        "mode": Json::number(420.0),
      }),
    )
  }

  for asset_pair in expand_asset_files(spec.assets, "/usr/share/\{pkg_name}") {
    let (src, rel) = asset_pair
    entries.push(
      Json::object({
        "rpm_path": Json::string(rel),
        "src_path": Json::string(src),
        "mode": Json::number(420.0),
      }),
    )
  }

  let requires : Array[Json] = []
  for part in spec.depends.split(",") {
    let req = part.trim().to_owned()
    if !req.is_empty() {
      requires.push(Json::string(req))
    }
  }

  let rpm_path = join_path(
    spec.out_dir,
    "\{pkg_name}-\{spec.version}-1.\{rpm_arch}.rpm",
  )
  let rpm_spec = Json::object({
    "out_path": Json::string(rpm_path),
    "name": Json::string(pkg_name),
    "version": Json::string(spec.version),
    "release": Json::string("1"),
    "arch": Json::string(rpm_arch),
    "summary": Json::string(summary),
    "requires": Json::array(requires),
    "entries": Json::array(entries),
  })
  let out_path = @CoreFfi.rpm_pack(rpm_spec.stringify()) catch {
    err => raise PackError("rpm_pack: \{err}")
  }
  let sha256 = @CoreFfi.sha256_file(out_path) catch {
    err => raise PackError("sha256 '\{out_path}': \{err}")
  }
  { artifact_path: out_path, format: "linux-rpm", sha256, extra_files: [], }
}

///|
pub fn pack_linux_appimage(spec : LinuxPackSpec) -> PackOutput raise PackError {
  if spec.package_name.is_empty() {
    raise PackError("Linux package_name must not be empty")
  }
  let bin_exists = @CoreFfi.fs_is_file(spec.binary_path) catch {
    err => raise PackError("check binary '\{spec.binary_path}': \{err}")
  }
  if !bin_exists {
    raise PackError("Linux binary not found: '\{spec.binary_path}'")
  }
  @CoreFfi.fs_mkdir_all(spec.out_dir) catch {
    err => raise PackError("mkdir '\{spec.out_dir}': \{err}")
  }

  let pkg_name = normalize_deb_pkg_name(spec.package_name)
  let arch_label = normalize_rpm_arch(spec.arch)
  let exec_name = validate_filename_segment(
    if spec.exec_name.is_empty() {
      pkg_name
    } else {
      spec.exec_name
    },
    "Linux exec_name",
  )
  let desktop_id = validate_filename_segment(
    if spec.desktop_id.is_empty() {
      pkg_name
    } else {
      spec.desktop_id
    },
    "Linux desktop_id",
  )

  let quoted_exec = sh_single_quote(exec_name)
  let app_run =
    $|#!/bin/sh
    $|HERE="$(dirname "$(readlink -f "$0")")"
    $|export LD_LIBRARY_PATH="$HERE/usr/lib:$LD_LIBRARY_PATH"
    $|exec "$HERE/usr/bin/"\{quoted_exec} "$@"
    $|
  let desktop_content = render_linux_desktop(spec)

  let entries : Array[Json] = [
    Json::object({
      "path": Json::string("AppRun"),
      "content_utf8": Json::string(app_run),
      "mode": Json::number(493.0),
    }),
    Json::object({
      "path": Json::string("usr/bin/\{exec_name}"),
      "src_path": Json::string(spec.binary_path),
      "mode": Json::number(493.0),
    }),
    Json::object({
      "path": Json::string("\{desktop_id}.desktop"),
      "content_utf8": Json::string(desktop_content),
      "mode": Json::number(420.0),
    }),
    Json::object({
      "path": Json::string("usr/share/applications/\{desktop_id}.desktop"),
      "content_utf8": Json::string(desktop_content),
      "mode": Json::number(420.0),
    }),
  ]

  for lib_pair in spec.extra_libs {
    let (src, raw_name) = lib_pair
    let lib_name = validate_rel_path(raw_name)
    entries.push(
      Json::object({
        "path": Json::string("usr/lib/\{lib_name}"),
        "src_path": Json::string(src),
        "mode": Json::number(493.0),
      }),
    )
  }

  let icon_stage = join_path(spec.out_dir, ".appimage_icon_stage_\{pkg_name}")
  defer (@CoreFfi.fs_remove_all(icon_stage) catch { _ => () })

  if stage_linux_icon_file(spec, icon_stage) is Some((icon_src, is_svg)) {
    let ext = if is_svg { ".svg" } else { ".png" }
    entries.push(
      Json::object({
        "path": Json::string("\{desktop_id}\{ext}"),
        "src_path": Json::string(icon_src),
        "mode": Json::number(420.0),
      }),
    )
    entries.push(
      Json::object({
        "path": Json::string(".DirIcon"),
        "src_path": Json::string(icon_src),
        "mode": Json::number(420.0),
      }),
    )
  }

  for asset_pair in expand_asset_files(spec.assets, "usr/share/\{pkg_name}") {
    let (src, rel) = asset_pair
    entries.push(
      Json::object({
        "path": Json::string(rel),
        "src_path": Json::string(src),
        "mode": Json::number(420.0),
      }),
    )
  }

  let appimage_path = join_path(
    spec.out_dir,
    "\{pkg_name}-\{spec.version}-\{arch_label}.AppImage",
  )
  let spec_obj : Map[String, Json] = {
    "out_path": Json::string(appimage_path),
    "entries": Json::array(entries),
  }
  if spec.appimage_runtime_path is Some(rp) && !rp.is_empty() {
    spec_obj["runtime_path"] = Json::string(rp)
  }
  let out_path = @CoreFfi.appimage_pack(Json::object(spec_obj).stringify()) catch {
    err => raise PackError("appimage_pack: \{err}")
  }
  let sha256 = @CoreFfi.sha256_file(out_path) catch {
    err => raise PackError("sha256 '\{out_path}': \{err}")
  }
  {
    artifact_path: out_path,
    format: "linux-appimage",
    sha256,
    extra_files: [],
  }
}
