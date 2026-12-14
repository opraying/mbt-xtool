///|
#derive(Debug)
pub(all) struct WindowsPackSpec {
  app_name : String
  slug : String
  identity_name : String
  publisher : String
  publisher_display_name : String
  version : String
  arch : String
  binary_path : String
  out_dir : String
  description : String
  capabilities : Array[String]
  dpi_awareness : String
  utf8_codepage : Bool
  icon_png : String?
  assets : Array[(String, String)]
  llvm_rc_path : String?
}

///|
pub fn WindowsPackSpec::new(
  app_name~ : String,
  binary_path~ : String,
  out_dir~ : String,
  slug~ : String = "",
  identity_name~ : String = "",
  publisher~ : String = "CN=MoonBit App",
  publisher_display_name~ : String = "",
  version~ : String = "0.1.0",
  arch~ : String = "x64",
  description~ : String = "",
  capabilities~ : Array[String] = ["runFullTrust"],
  dpi_awareness~ : String = "PerMonitorV2",
  utf8_codepage~ : Bool = true,
  icon_png~ : String? = None,
  assets~ : Array[(String, String)] = [],
  llvm_rc_path~ : String? = None,
) -> WindowsPackSpec {
  let resolved_slug = if slug.is_empty() {
    sanitize_slug(app_name)
  } else {
    sanitize_slug(slug)
  }
  let resolved_identity = if identity_name.is_empty() {
    "opraying.\{resolved_slug.replace(old="_", new="-")}"
  } else {
    identity_name
  }
  let resolved_pub_display = if publisher_display_name.is_empty() {
    publisher
  } else {
    publisher_display_name
  }
  let resolved_desc = if description.is_empty() {
    app_name
  } else {
    description
  }
  {
    app_name,
    slug: resolved_slug,
    identity_name: resolved_identity,
    publisher,
    publisher_display_name: resolved_pub_display,
    version,
    arch,
    binary_path,
    out_dir,
    description: resolved_desc,
    capabilities,
    dpi_awareness,
    utf8_codepage,
    icon_png,
    assets,
    llvm_rc_path,
  }
}

///|
fn resolve_windows_slug(spec : WindowsPackSpec) -> String {
  if spec.slug.is_empty() {
    sanitize_slug(spec.app_name)
  } else {
    sanitize_slug(spec.slug)
  }
}

///|
fn normalize_windows_arch(arch : String) -> String {
  match arch.trim().to_owned() {
    "x64" | "x86_64" | "amd64" => "x64"
    "arm64" | "aarch64" => "arm64"
    "x86" | "i686" => "x86"
    other => other
  }
}

///|
fn win32_manifest_arch(arch : String) -> String {
  match normalize_windows_arch(arch) {
    "x64" => "amd64"
    "arm64" => "arm64"
    "x86" => "x86"
    _ => "*"
  }
}

///|
fn parse_windows_version_parts(
  version : String,
) -> (Int32, Int32, Int32, Int32) {
  let base = match version.trim().split("-").next() {
    Some(head) =>
      match head.split("+").next() {
        Some(h) => h.to_owned()
        None => head.to_owned()
      }
    None => ""
  }
  let nums : Array[Int32] = []
  for seg_view in base.split(".") {
    let seg = seg_view.to_owned()
    if seg.is_empty() {
      nums.push(0)
      continue
    }
    let mut val : Int64 = 0L
    for ch in seg {
      if ch >= '0' && ch <= '9' {
        val = val * 10L + (ch.to_int() - '0'.to_int()).to_int64()
        if val > 65535L {
          val = 65535L
          break
        }
      } else {
        break
      }
    }
    nums.push(val.to_int())
  }
  let v0 = if nums.length() > 0 { nums[0] } else { 0 }
  let v1 = if nums.length() > 1 { nums[1] } else { 0 }
  let v2 = if nums.length() > 2 { nums[2] } else { 0 }
  let v3 = if nums.length() > 3 { nums[3] } else { 0 }
  (v0, v1, v2, v3)
}

///|
fn rc_escape(s : String) -> String {
  let buf = StringBuilder()
  for ch in s {
    if ch == '\\' {
      buf.write_string("\\\\")
    } else if ch == '"' {
      buf.write_string("\\\"")
    } else if ch == '\n' {
      buf.write_string("\\n")
    } else if ch == '\r' {
      buf.write_string("\\r")
    } else if ch == '\t' {
      buf.write_string("\\t")
    } else {
      buf.write_char(ch)
    }
  }
  buf.to_string()
}

///|
pub fn render_windows_manifest(spec : WindowsPackSpec) -> String {
  let (v0, v1, v2, v3) = parse_windows_version_parts(spec.version)
  let win_arch = win32_manifest_arch(spec.arch)
  let id_name = if spec.identity_name.is_empty() {
    resolve_windows_slug(spec)
  } else {
    spec.identity_name
  }
  let desc = if spec.description.is_empty() {
    spec.app_name
  } else {
    spec.description
  }
  let buf = StringBuilder()
  buf.write_string(
    "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n",
  )
  buf.write_string(
    "<assembly xmlns=\"urn:schemas-microsoft-com:asm.v1\" manifestVersion=\"1.0\">\n",
  )
  buf.write_string(
    "  <assemblyIdentity version=\"\{v0}.\{v1}.\{v2}.\{v3}\" processorArchitecture=\"\{xml_escape(win_arch)}\" name=\"\{xml_escape(id_name)}\" type=\"win32\" />\n",
  )
  buf.write_string("  <description>\{xml_escape(desc)}</description>\n")
  buf.write_string("  <dependency>\n")
  buf.write_string("    <dependentAssembly>\n")
  buf.write_string(
    "      <assemblyIdentity type=\"win32\" name=\"Microsoft.Windows.Common-Controls\" version=\"6.0.0.0\" processorArchitecture=\"*\" publicKeyToken=\"6595b64144ccf1df\" language=\"*\" />\n",
  )
  buf.write_string("    </dependentAssembly>\n")
  buf.write_string("  </dependency>\n")
  buf.write_string(
    "  <compatibility xmlns=\"urn:schemas-microsoft-com:compatibility.v1\">\n",
  )
  buf.write_string("    <application>\n")
  buf.write_string(
    "      <supportedOS Id=\"{8e0f7a12-bfb3-4fe8-b9a5-48fd50a15a9a}\" />\n",
  )
  buf.write_string("    </application>\n")
  buf.write_string("  </compatibility>\n")
  buf.write_string("  <trustInfo xmlns=\"urn:schemas-microsoft-com:asm.v3\">\n")
  buf.write_string("    <security>\n")
  buf.write_string("      <requestedPrivileges>\n")
  buf.write_string(
    "        <requestedExecutionLevel level=\"asInvoker\" uiAccess=\"false\" />\n",
  )
  buf.write_string("      </requestedPrivileges>\n")
  buf.write_string("    </security>\n")
  buf.write_string("  </trustInfo>\n")
  buf.write_string(
    "  <application xmlns=\"urn:schemas-microsoft-com:asm.v3\">\n",
  )
  buf.write_string("    <windowsSettings>\n")
  if !spec.dpi_awareness.is_empty() {
    buf.write_string(
      "      <dpiAware xmlns=\"http://schemas.microsoft.com/SMI/2005/WindowsSettings\">true/pm</dpiAware>\n",
    )
    buf.write_string(
      "      <dpiAwareness xmlns=\"http://schemas.microsoft.com/SMI/2016/WindowsSettings\">\{xml_escape(spec.dpi_awareness)}</dpiAwareness>\n",
    )
  }
  if spec.utf8_codepage {
    buf.write_string(
      "      <activeCodePage xmlns=\"http://schemas.microsoft.com/SMI/2019/WindowsSettings\">UTF-8</activeCodePage>\n",
    )
  }
  buf.write_string("    </windowsSettings>\n")
  buf.write_string("  </application>\n")
  buf.write_string("</assembly>\n")
  buf.to_string()
}

///|
pub fn render_windows_rc(
  spec : WindowsPackSpec,
  ico_path : String?,
  manifest_path : String,
) -> String {
  let (v0, v1, v2, v3) = parse_windows_version_parts(spec.version)
  let slug = resolve_windows_slug(spec)
  let ver_str = "\{v0}.\{v1}.\{v2}.\{v3}"
  let desc = if spec.description.is_empty() {
    spec.app_name
  } else {
    spec.description
  }
  let company = if spec.publisher_display_name.is_empty() {
    spec.publisher
  } else {
    spec.publisher_display_name
  }
  let buf = StringBuilder()
  buf.write_string("#ifndef RT_MANIFEST\n")
  buf.write_string("#define RT_MANIFEST 24\n")
  buf.write_string("#endif\n")
  buf.write_string("#ifndef VS_VERSION_INFO\n")
  buf.write_string("#define VS_VERSION_INFO 1\n")
  buf.write_string("#endif\n")
  buf.write_string("#define IDI_APP_ICON 1\n\n")
  if ico_path is Some(ico) && !ico.is_empty() {
    buf.write_string("IDI_APP_ICON ICON \"\{rc_escape(ico)}\"\n")
  }
  buf.write_string("1 RT_MANIFEST \"\{rc_escape(manifest_path)}\"\n\n")
  buf.write_string("VS_VERSION_INFO VERSIONINFO\n")
  buf.write_string("  FILEVERSION \{v0},\{v1},\{v2},\{v3}\n")
  buf.write_string("  PRODUCTVERSION \{v0},\{v1},\{v2},\{v3}\n")
  buf.write_string("  FILEFLAGSMASK 0x3fL\n")
  buf.write_string("  FILEFLAGS 0x0L\n")
  buf.write_string("  FILEOS 0x40004L\n")
  buf.write_string("  FILETYPE 0x1L\n")
  buf.write_string("  FILESUBTYPE 0x0L\n")
  buf.write_string("BEGIN\n")
  buf.write_string("  BLOCK \"StringFileInfo\"\n")
  buf.write_string("  BEGIN\n")
  buf.write_string("    BLOCK \"040904b0\"\n")
  buf.write_string("    BEGIN\n")
  buf.write_string("      VALUE \"CompanyName\", \"\{rc_escape(company)}\"\n")
  buf.write_string("      VALUE \"FileDescription\", \"\{rc_escape(desc)}\"\n")
  buf.write_string("      VALUE \"FileVersion\", \"\{ver_str}\"\n")
  buf.write_string("      VALUE \"InternalName\", \"\{rc_escape(slug)}\"\n")
  buf.write_string(
    "      VALUE \"OriginalFilename\", \"\{rc_escape(slug)}.exe\"\n",
  )
  buf.write_string(
    "      VALUE \"ProductName\", \"\{rc_escape(spec.app_name)}\"\n",
  )
  buf.write_string("      VALUE \"ProductVersion\", \"\{ver_str}\"\n")
  buf.write_string("    END\n")
  buf.write_string("  END\n")
  buf.write_string("  BLOCK \"VarFileInfo\"\n")
  buf.write_string("  BEGIN\n")
  buf.write_string("    VALUE \"Translation\", 0x0409, 0x04b0\n")
  buf.write_string("  END\n")
  buf.write_string("END\n")
  buf.to_string()
}

///|
pub fn compile_windows_res(
  spec : WindowsPackSpec,
  stage_dir : String,
) -> String? raise PackError {
  if stage_dir.is_empty() {
    raise PackError("Windows stage_dir must not be empty")
  }
  @CoreFfi.fs_mkdir_all(stage_dir) catch {
    err => raise PackError("mkdir '\{stage_dir}': \{err}")
  }
  let slug = resolve_windows_slug(spec)
  let ico_opt : String? = if spec.icon_png is Some(png) && !png.is_empty() {
    let ico_path = join_path(stage_dir, "\{slug}.ico")
    generate_icons(IconGenerateSpec::new(src_png=png, ico_path=Some(ico_path)))
    |> ignore
    Some(ico_path)
  } else {
    None
  }
  let manifest_path = join_path(stage_dir, "\{slug}.exe.manifest")
  @CoreFfi.fs_write_text(manifest_path, render_windows_manifest(spec), mode=420) catch {
    err => raise PackError("write Windows manifest: \{err}")
  }
  let rc_path = join_path(stage_dir, "\{slug}.rc")
  @CoreFfi.fs_write_text(
    rc_path,
    render_windows_rc(spec, ico_opt, manifest_path),
    mode=420,
  ) catch {
    err => raise PackError("write Windows rc: \{err}")
  }
  let rc_bin : String? = match spec.llvm_rc_path {
    Some(p) if !p.is_empty() => {
      let ok = @CoreFfi.fs_is_file(p) catch { _ => false }
      if !ok {
        raise PackError("llvm-rc not found at '\{p}'")
      }
      Some(p)
    }
    _ => find_in_path("llvm-rc")
  }
  match rc_bin {
    Some(bin) => {
      let res_path = join_path(stage_dir, "\{slug}.res")
      run_checked(bin, ["/fo", res_path, rc_path]) |> ignore
      Some(res_path)
    }
    None => None
  }
}

///|
pub fn pack_windows_zip(spec : WindowsPackSpec) -> PackOutput raise PackError {
  if spec.app_name.is_empty() {
    raise PackError("Windows app_name must not be empty")
  }
  if spec.out_dir.is_empty() {
    raise PackError("Windows out_dir must not be empty")
  }
  let bin_exists = @CoreFfi.fs_is_file(spec.binary_path) catch {
    err => raise PackError("check binary '\{spec.binary_path}': \{err}")
  }
  if !bin_exists {
    raise PackError("Windows binary not found: '\{spec.binary_path}'")
  }
  @CoreFfi.fs_mkdir_all(spec.out_dir) catch {
    err => raise PackError("mkdir '\{spec.out_dir}': \{err}")
  }

  let slug = resolve_windows_slug(spec)
  let arch = normalize_windows_arch(spec.arch)
  let stage_dir = join_path(spec.out_dir, ".win_zip_stage_\{slug}")
  @CoreFfi.fs_remove_all(stage_dir) catch {
    err => raise PackError("clean '\{stage_dir}': \{err}")
  }
  @CoreFfi.fs_mkdir_all(stage_dir) catch {
    err => raise PackError("mkdir '\{stage_dir}': \{err}")
  }

  let entries : Array[Json] = [
    Json::object({
      "archive_path": Json::string("\{slug}.exe"),
      "src_path": Json::string(spec.binary_path),
      "mode": Json::number(493.0),
    }),
    Json::object({
      "archive_path": Json::string("\{slug}.exe.manifest"),
      "content_utf8": Json::string(render_windows_manifest(spec)),
      "mode": Json::number(420.0),
    }),
  ]

  if spec.icon_png is Some(png) && !png.is_empty() {
    let ico_path = join_path(stage_dir, "\{slug}.ico")
    generate_icons(IconGenerateSpec::new(src_png=png, ico_path=Some(ico_path)))
    |> ignore
    entries.push(
      Json::object({
        "archive_path": Json::string("\{slug}.ico"),
        "src_path": Json::string(ico_path),
        "mode": Json::number(420.0),
      }),
    )
  }

  for asset_pair in expand_asset_files(spec.assets, "") {
    let (src, rel) = asset_pair
    entries.push(
      Json::object({
        "archive_path": Json::string(rel),
        "src_path": Json::string(src),
        "mode": Json::number(420.0),
      }),
    )
  }

  let zip_path = join_path(spec.out_dir, "\{slug}-\{spec.version}-\{arch}.zip")
  let zip_spec = Json::object({
    "out_path": Json::string(zip_path),
    "entries": Json::array(entries),
  })
  let out_path = @CoreFfi.zip_pack(zip_spec.stringify()) catch {
    err => raise PackError("zip_pack Windows: \{err}")
  }
  @CoreFfi.fs_remove_all(stage_dir) catch {
    _ => ()
  }
  let sha256 = @CoreFfi.sha256_file(out_path) catch {
    err => raise PackError("sha256 '\{out_path}': \{err}")
  }
  { artifact_path: out_path, format: "windows-zip", sha256, extra_files: [], }
}

///|
pub fn pack_windows_msix(spec : WindowsPackSpec) -> PackOutput raise PackError {
  if spec.app_name.is_empty() {
    raise PackError("Windows app_name must not be empty")
  }
  if spec.out_dir.is_empty() {
    raise PackError("Windows out_dir must not be empty")
  }
  if spec.identity_name.trim().is_empty() {
    raise PackError("Windows identity_name must not be empty")
  }
  if spec.publisher.trim().is_empty() {
    raise PackError("Windows publisher must not be empty")
  }
  let bin_exists = @CoreFfi.fs_is_file(spec.binary_path) catch {
    err => raise PackError("check binary '\{spec.binary_path}': \{err}")
  }
  if !bin_exists {
    raise PackError("Windows binary not found: '\{spec.binary_path}'")
  }
  @CoreFfi.fs_mkdir_all(spec.out_dir) catch {
    err => raise PackError("mkdir '\{spec.out_dir}': \{err}")
  }

  let slug = resolve_windows_slug(spec)
  let arch = normalize_windows_arch(spec.arch)
  let stage_dir = join_path(spec.out_dir, ".win_msix_stage_\{slug}")
  @CoreFfi.fs_remove_all(stage_dir) catch {
    err => raise PackError("clean '\{stage_dir}': \{err}")
  }
  @CoreFfi.fs_mkdir_all(stage_dir) catch {
    err => raise PackError("mkdir '\{stage_dir}': \{err}")
  }

  let entries : Array[Json] = [
    Json::object({
      "msix_path": Json::string("\{slug}.exe"),
      "src_path": Json::string(spec.binary_path),
    }),
    Json::object({
      "msix_path": Json::string("\{slug}.exe.manifest"),
      "content_utf8": Json::string(render_windows_manifest(spec)),
    }),
  ]

  let seen_paths : Map[String, Bool] = Map([])
  for asset_pair in expand_asset_files(spec.assets, "") {
    let (src, rel) = asset_pair
    seen_paths[rel] = true
    entries.push(
      Json::object({
        "msix_path": Json::string(rel),
        "src_path": Json::string(src),
      }),
    )
  }

  if spec.icon_png is Some(png) && !png.is_empty() {
    let icons_msix_dir = join_path(stage_dir, "msix_icons")
    let ico_path = join_path(stage_dir, "\{slug}.ico")
    generate_icons(
      IconGenerateSpec::new(
        src_png=png,
        ico_path=Some(ico_path),
        msix_icon_dir=Some(icons_msix_dir),
      ),
    )
    |> ignore
    let store_logo = join_path(icons_msix_dir, "StoreLogo.png")
    let sq44_logo = join_path(icons_msix_dir, "Square44x44Logo.png")
    let sq150_logo = join_path(icons_msix_dir, "Square150x150Logo.png")
    let icon_mappings : Array[(String, String)] = [
      ("Assets/StoreLogo.png", store_logo),
      ("Assets/Square44x44Logo.png", sq44_logo),
      ("Assets/Square150x150Logo.png", sq150_logo),
      ("Assets/\{slug}.ico", ico_path),
    ]
    for mapping in icon_mappings {
      let (msix_rel, src_file) = mapping
      if seen_paths.get(msix_rel) is None {
        seen_paths[msix_rel] = true
        entries.push(
          Json::object({
            "msix_path": Json::string(msix_rel),
            "src_path": Json::string(src_file),
          }),
        )
      }
    }
  }

  let caps : Array[Json] = []
  for c in spec.capabilities {
    caps.push(Json::string(c))
  }

  let msix_path = join_path(
    spec.out_dir,
    "\{slug}-\{spec.version}-\{arch}.msix",
  )
  let msix_spec = Json::object({
    "out_path": Json::string(msix_path),
    "identity_name": Json::string(spec.identity_name),
    "publisher": Json::string(spec.publisher),
    "version": Json::string(spec.version),
    "arch": Json::string(arch),
    "display_name": Json::string(spec.app_name),
    "publisher_display_name": Json::string(spec.publisher_display_name),
    "description": Json::string(spec.description),
    "executable": Json::string("\{slug}.exe"),
    "capabilities": Json::array(caps),
    "entries": Json::array(entries),
  })
  let out_path = @CoreFfi.msix_pack(msix_spec.stringify()) catch {
    err => raise PackError("msix_pack: \{err}")
  }
  @CoreFfi.fs_remove_all(stage_dir) catch {
    _ => ()
  }
  let sha256 = @CoreFfi.sha256_file(out_path) catch {
    err => raise PackError("sha256 '\{out_path}': \{err}")
  }
  { artifact_path: out_path, format: "windows-msix", sha256, extra_files: [], }
}
