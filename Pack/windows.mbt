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
  min_os : String
  winappsdk_root : String?
  winappsdk_mode : String
  winappsdk_profile : String
  skip_manifest_embed : Bool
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
  min_os~ : String = "10.0.19041",
  winappsdk_root~ : String? = None,
  winappsdk_mode~ : String = "self-contained",
  winappsdk_profile~ : String = "ui",
  skip_manifest_embed~ : Bool = false,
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
    min_os,
    winappsdk_root,
    winappsdk_mode,
    winappsdk_profile,
    skip_manifest_embed,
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
priv struct WinAppSdkMetadata {
  package_name : String
  package_version : String
  publisher : String
  in_process_servers : Array[(String, Array[(String, String)])]
}

///|
pub fn normalize_win32_dpi_awareness(raw : String) -> String {
  let t = raw.trim().to_owned()
  if t.is_empty() {
    return ""
  }
  match t.to_lower().replace_all(old="_", new="-") {
    "per-monitor-v2" | "permonitorv2" => "PerMonitorV2"
    "per-monitor" | "permonitor" => "PerMonitor"
    "system" => "System"
    "unaware" => "unaware"
    _ => t
  }
}

///|
fn should_drop_winappsdk_root_entry(name : String, profile : String) -> Bool {
  let low = name.trim().to_lower()
  if low == "appxmanifest.xml" ||
    low == "appxsignature.p7x" ||
    low == "appxblockmap.xml" ||
    low == "[content_types].xml" ||
    low == "appxmetadata" ||
    low == "winappsdk-meta.json" ||
    low == "microsoft.windowsappruntime.bootstrap.dll" {
    return true
  }
  if profile.trim().to_lower() != "full" {
    if low == "msix" ||
      low == "npudetect" ||
      low == "directml.dll" ||
      low == "eventlog-instrumentation.man" ||
      low == "sessionhandleipcproxystub.dll" ||
      low == "windowsappruntime.png" ||
      low == "microsoft.windowsappruntime.insights.resource.dll" ||
      low.has_prefix("onnxruntime") ||
      low.has_prefix("workloads.") ||
      low.has_prefix("microsoft.windows.workloads.") ||
      low.has_prefix("microsoft.windows.ai.") ||
      low.has_prefix("microsoft.windows.vision") ||
      low.has_prefix("microsoft.windows.internal.vision") ||
      low.has_prefix("microsoft.graphics.imaging") ||
      low.has_prefix("microsoft.graphics.internal.imaging") ||
      low.has_prefix("microsoft.windows.widgets.") ||
      low.has_prefix("microsoft.windowsappruntime.release") ||
      low.has_prefix("windowsappsdk.appxdeploymentextensions.") ||
      low.has_prefix("windowsappruntime.deploymentextensions.") ||
      low.has_suffix(".winmd") {
      return true
    }
  }
  false
}

///|
fn winappsdk_top_segment(rel_path : String) -> String {
  let normalized = rel_path.replace_all(old="\\", new="/")
  match normalized.find("/") {
    Some(idx) => normalized[:idx].to_owned()
    None => normalized
  }
}

///|
fn parse_winappsdk_meta_json(raw : String) -> WinAppSdkMetadata raise PackError {
  let json = @json.parse(raw) catch {
    err => raise PackError("parse winappsdk metadata JSON: \{err}")
  }
  guard json is Object(obj) else {
    raise PackError("winappsdk metadata must be a JSON object")
  }
  let package_name = match obj.get("package_name") {
    Some(String(s)) => s
    _ => ""
  }
  let package_version = match obj.get("package_version") {
    Some(String(s)) => s
    _ => ""
  }
  let publisher = match obj.get("publisher") {
    Some(String(s)) => s
    _ => ""
  }
  let servers : Array[(String, Array[(String, String)])] = []
  if obj.get("in_process_servers") is Some(Array(arr)) {
    for item in arr {
      guard item is Object(sobj) else { continue }
      let path = match sobj.get("path") {
        Some(String(p)) => p
        _ => ""
      }
      if path.is_empty() {
        continue
      }
      let classes : Array[(String, String)] = []
      if sobj.get("classes") is Some(Array(carr)) {
        for citem in carr {
          guard citem is Object(cobj) else { continue }
          let cid = match cobj.get("id") {
            Some(String(s)) => s
            _ => ""
          }
          let tm = match cobj.get("threading_model") {
            Some(String(s)) if !s.is_empty() => s
            _ => "both"
          }
          if !cid.is_empty() {
            classes.push((cid, tm))
          }
        }
      }
      if !classes.is_empty() {
        servers.push((path, classes))
      }
    }
  }
  { package_name, package_version, publisher, in_process_servers: servers, }
}

///|
fn load_winappsdk_meta(rt_dir : String) -> WinAppSdkMetadata raise PackError {
  let meta_file = join_path(rt_dir, "winappsdk-meta.json")
  let has_meta = @CoreFfi.fs_is_file(meta_file) catch { _ => false }
  let raw = if has_meta {
    @CoreFfi.fs_read_text(meta_file) catch {
      err => raise PackError("read '\{meta_file}': \{err}")
    }
  } else {
    let inspect_req = Json::object({
      "mode": Json::string("inspect"),
      "out_dir": Json::string(rt_dir),
    })
    @CoreFfi.winappsdk_install(inspect_req.stringify()) catch {
      err => raise PackError("inspect winappsdk '\{rt_dir}': \{err}")
    }
  }
  parse_winappsdk_meta_json(raw)
}

///|
fn filter_winappsdk_servers(
  rt_dir : String,
  profile : String,
  servers : Array[(String, Array[(String, String)])],
) -> Array[(String, Array[(String, String)])] {
  let runtime_files = collect_winappsdk_runtime_files(rt_dir, profile) catch {
    _ => []
  }
  let disk_map : Map[String, String] = Map([])
  for pair in runtime_files {
    let (_, rel_p) = pair
    let norm = rel_p.replace_all(old="\\", new="/")
    disk_map[norm.to_lower()] = rel_p
  }
  let kept : Array[(String, Array[(String, String)])] = []
  for entry in servers {
    let (dll_path, classes) = entry
    let top = winappsdk_top_segment(dll_path)
    if should_drop_winappsdk_root_entry(top, profile) {
      continue
    }
    let norm = dll_path.replace_all(old="\\", new="/")
    match disk_map.get(norm.to_lower()) {
      Some(actual_rel) => {
        let win_rel = actual_rel.replace_all(old="/", new="\\")
        kept.push((win_rel, classes))
      }
      None => {
        let disk_path = join_path(rt_dir, norm)
        let exists = @CoreFfi.fs_is_file(disk_path) catch { _ => false }
        if exists {
          kept.push((dll_path, classes))
        }
      }
    }
  }
  kept
}

///|
fn collect_winappsdk_runtime_files_rec(
  src_dir : String,
  rel_prefix : String,
  profile : String,
  is_root : Bool,
  out : Array[(String, String)],
) -> Unit raise PackError {
  let names = @CoreFfi.fs_list_dir(src_dir) catch {
    err => raise PackError("list winappsdk dir '\{src_dir}': \{err}")
  }
  for name in names {
    if is_root && should_drop_winappsdk_root_entry(name, profile) {
      continue
    }
    if profile.trim().to_lower() != "full" &&
      name.trim().to_lower().has_suffix(".winmd") {
      continue
    }
    let src_p = join_path(src_dir, name)
    let rel_p = if rel_prefix.is_empty() {
      name
    } else {
      "\{rel_prefix}/\{name}"
    }
    let is_dir = @CoreFfi.fs_is_dir(src_p) catch { _ => false }
    if is_dir {
      collect_winappsdk_runtime_files_rec(src_p, rel_p, profile, false, out)
    } else {
      let is_file = @CoreFfi.fs_is_file(src_p) catch { _ => false }
      if is_file {
        out.push((src_p, rel_p))
      }
    }
  }
}

///|
fn collect_winappsdk_runtime_files(
  rt_dir : String,
  profile : String,
) -> Array[(String, String)] raise PackError {
  let out : Array[(String, String)] = []
  collect_winappsdk_runtime_files_rec(rt_dir, "", profile, true, out)
  out
}

///|
fn verify_winappsdk_self_contained_dir(rt_dir : String) -> Unit raise PackError {
  let rt_dll = join_path(rt_dir, "Microsoft.WindowsAppRuntime.dll")
  let has_dll = @CoreFfi.fs_is_file(rt_dll) catch { _ => false }
  if !has_dll {
    raise PackError(
      "WinAppSDK self-contained runtime incomplete: missing 'Microsoft.WindowsAppRuntime.dll' in '\{rt_dir}'; run `mx sdk install winappsdk --accept-ms-license`",
    )
  }
  let pri = join_path(rt_dir, "resources.pri")
  let has_pri = @CoreFfi.fs_is_file(pri) catch { _ => false }
  if !has_pri {
    raise PackError(
      "WinAppSDK self-contained runtime incomplete: missing 'resources.pri' in '\{rt_dir}' (WinUI 3 crashes with 0xC0000005 on exit without resources.pri); reinstall via `mx sdk install winappsdk --accept-ms-license`",
    )
  }
}

///|
pub fn render_windows_manifest_with_servers(
  spec : WindowsPackSpec,
  in_proc_servers : Array[(String, Array[(String, String)])],
) -> String {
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
  let root_children : Array[@Xml.XmlNode] = [
    @Xml.XmlNode::Element(
      @Xml.XmlElement::new("assemblyIdentity", attrs=[
        ("version", "\{v0}.\{v1}.\{v2}.\{v3}"),
        ("processorArchitecture", win_arch),
        ("name", id_name),
        ("type", "win32"),
      ]),
    ),
    @Xml.XmlNode::Element(@Xml.XmlElement::text_elem("description", desc)),
  ]
  for srv in in_proc_servers {
    let (dll_name, classes) = srv
    let cls_nodes : Array[@Xml.XmlNode] = []
    for cls in classes {
      let (cid, tm) = cls
      cls_nodes.push(
        @Xml.XmlNode::Element(
          @Xml.XmlElement::new("activatableClass", attrs=[
            ("name", cid),
            ("threadingModel", tm),
            ("xmlns", "urn:schemas-microsoft-com:winrt.v1"),
          ]),
        ),
      )
    }
    root_children.push(
      @Xml.XmlNode::Element(
        @Xml.XmlElement::new(
          "file",
          attrs=[("name", dll_name)],
          children=cls_nodes,
        ),
      ),
    )
  }
  root_children.push(
    @Xml.XmlNode::Element(
      @Xml.XmlElement::new("dependency", children=[
        @Xml.XmlNode::Element(
          @Xml.XmlElement::new("dependentAssembly", children=[
            @Xml.XmlNode::Element(
              @Xml.XmlElement::new("assemblyIdentity", attrs=[
                ("type", "win32"),
                ("name", "Microsoft.Windows.Common-Controls"),
                ("version", "6.0.0.0"),
                ("processorArchitecture", "*"),
                ("publicKeyToken", "6595b64144ccf1df"),
                ("language", "*"),
              ]),
            ),
          ]),
        ),
      ]),
    ),
  )
  root_children.push(
    @Xml.XmlNode::Element(
      @Xml.XmlElement::new(
        "compatibility",
        attrs=[("xmlns", "urn:schemas-microsoft-com:compatibility.v1")],
        children=[
          @Xml.XmlNode::Element(
            @Xml.XmlElement::new("application", children=[
              @Xml.XmlNode::Element(
                @Xml.XmlElement::new("supportedOS", attrs=[
                  ("Id", "{8e0f7a12-bfb3-4fe8-b9a5-48fd50a15a9a}"),
                ]),
              ),
              @Xml.XmlNode::Element(
                @Xml.XmlElement::new("maxversiontested", attrs=[
                  ("Id", "10.0.26100.0"),
                ]),
              ),
            ]),
          ),
        ],
      ),
    ),
  )
  root_children.push(
    @Xml.XmlNode::Element(
      @Xml.XmlElement::new(
        "trustInfo",
        attrs=[("xmlns", "urn:schemas-microsoft-com:asm.v3")],
        children=[
          @Xml.XmlNode::Element(
            @Xml.XmlElement::new("security", children=[
              @Xml.XmlNode::Element(
                @Xml.XmlElement::new("requestedPrivileges", children=[
                  @Xml.XmlNode::Element(
                    @Xml.XmlElement::new("requestedExecutionLevel", attrs=[
                      ("level", "asInvoker"),
                      ("uiAccess", "false"),
                    ]),
                  ),
                ]),
              ),
            ]),
          ),
        ],
      ),
    ),
  )
  let ws_children : Array[@Xml.XmlNode] = []
  if !spec.dpi_awareness.is_empty() {
    let dpi = normalize_win32_dpi_awareness(spec.dpi_awareness)
    ws_children.push(
      @Xml.XmlNode::Element(
        @Xml.XmlElement::text_elem("dpiAware", "true/pm", attrs=[
          ("xmlns", "http://schemas.microsoft.com/SMI/2005/WindowsSettings"),
        ]),
      ),
    )
    ws_children.push(
      @Xml.XmlNode::Element(
        @Xml.XmlElement::text_elem("dpiAwareness", dpi, attrs=[
          ("xmlns", "http://schemas.microsoft.com/SMI/2016/WindowsSettings"),
        ]),
      ),
    )
  }
  if spec.utf8_codepage {
    ws_children.push(
      @Xml.XmlNode::Element(
        @Xml.XmlElement::text_elem("activeCodePage", "UTF-8", attrs=[
          ("xmlns", "http://schemas.microsoft.com/SMI/2019/WindowsSettings"),
        ]),
      ),
    )
  }
  ws_children.push(
    @Xml.XmlNode::Element(
      @Xml.XmlElement::text_elem("longPathAware", "true", attrs=[
        ("xmlns", "http://schemas.microsoft.com/SMI/2016/WindowsSettings"),
      ]),
    ),
  )
  root_children.push(
    @Xml.XmlNode::Element(
      @Xml.XmlElement::new(
        "application",
        attrs=[("xmlns", "urn:schemas-microsoft-com:asm.v3")],
        children=[
          @Xml.XmlNode::Element(
            @Xml.XmlElement::new("windowsSettings", children=ws_children),
          ),
        ],
      ),
    ),
  )
  let root = @Xml.XmlElement::new(
    "assembly",
    attrs=[
      ("xmlns", "urn:schemas-microsoft-com:asm.v1"),
      ("manifestVersion", "1.0"),
    ],
    children=root_children,
  )
  @Xml.render_xml(
    @Xml.XmlDoc::new(
      root,
      prolog="<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>",
    ),
    indent="  ",
  )
}

///|
pub fn render_windows_manifest(spec : WindowsPackSpec) -> String {
  render_windows_manifest_with_servers(spec, [])
}

///|
fn embed_manifest_into_exe(
  exe_path : String,
  manifest_xml : String,
  stage_dir : String,
) -> Unit raise PackError {
  let req = Json::object({
    "exe_path": Json::string(exe_path),
    "manifest_xml": Json::string(manifest_xml),
  })
  try {
    ignore(@CoreFfi.pe_embed_manifest(req.stringify()))
    return
  } catch {
    err => {
      let msg = "\{err}"
      if msg.contains(".rsrc") &&
        (@CoreFfi.fs_is_file("C:/Windows/System32/cmd.exe") catch {
          _ => false
        }) {
        let manifest_file = join_path(stage_dir, "embed.manifest")
        @CoreFfi.fs_write_text(manifest_file, manifest_xml) catch {
          werr => raise PackError("write '\{manifest_file}': \{werr}")
        }
        let mt_bin = find_in_path("mt").unwrap_or("mt.exe")
        let res = @CoreFfi.exec(mt_bin, [
          "-nologo",
          "-manifest",
          manifest_file,
          "-outputresource:\{exe_path};#1",
        ]) catch {
          merr =>
            raise PackError("mt.exe embed manifest failed (\{msg}): \{merr}")
        }
        if res.exit_code != 0 {
          raise PackError(
            "mt.exe embed manifest failed (exit \{res.exit_code}): \{res.stderr}",
          )
        }
        return
      }
      raise PackError("pe_embed_manifest: \{msg}")
    }
  }
}

///|
pub fn render_windows_rc(
  spec : WindowsPackSpec,
  ico_path : String?,
  manifest_path : String,
  include_manifest~ : Bool = true,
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
  if include_manifest {
    buf.write_string("1 RT_MANIFEST \"\{rc_escape(manifest_path)}\"\n\n")
  } else {
    buf.write_string("\n")
  }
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
  include_manifest~ : Bool = true,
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
  if include_manifest {
    @CoreFfi.fs_write_text(
      manifest_path,
      render_windows_manifest(spec),
      mode=420,
    ) catch {
      err => raise PackError("write Windows manifest: \{err}")
    }
  }
  let rc_path = join_path(stage_dir, "\{slug}.rc")
  @CoreFfi.fs_write_text(
    rc_path,
    render_windows_rc(spec, ico_opt, manifest_path, include_manifest~),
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
pub fn prepare_windows_manifest_exe(
  spec : WindowsPackSpec,
  src_exe : String,
  dst_exe : String,
  stage_dir : String,
) -> Unit raise PackError {
  let mode_norm = spec.winappsdk_mode.trim().to_lower()
  let manifest_xml = if spec.winappsdk_root is Some(rt_dir) &&
    !rt_dir.trim().is_empty() &&
    (mode_norm.is_empty() || mode_norm == "self-contained") {
    let meta = load_winappsdk_meta(rt_dir)
    let servers = filter_winappsdk_servers(
      rt_dir,
      spec.winappsdk_profile,
      meta.in_process_servers,
    )
    render_windows_manifest_with_servers(spec, servers)
  } else {
    render_windows_manifest(spec)
  }
  @CoreFfi.fs_copy_file(src_exe, dst_exe, mode=493) catch {
    err => raise PackError("stage '\{dst_exe}': \{err}")
  }
  embed_manifest_into_exe(dst_exe, manifest_xml, stage_dir)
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
  let stage_dir = join_path(spec.out_dir, ".win_zip_stage_\{slug}_\{arch}")
  @CoreFfi.fs_remove_all(stage_dir) catch {
    err => raise PackError("clean '\{stage_dir}': \{err}")
  }
  @CoreFfi.fs_mkdir_all(stage_dir) catch {
    err => raise PackError("mkdir '\{stage_dir}': \{err}")
  }

  let entries : Array[Json] = []
  let seen_archive : Map[String, Bool] = Map([])
  let exe_archive_name = "\{slug}.exe"
  seen_archive[exe_archive_name.to_lower()] = true

  let mode_norm = spec.winappsdk_mode.trim().to_lower()
  if mode_norm == "framework" {
    raise PackError(
      "winappsdk_mode='framework' requires MSIX format (-f msix); use 'self-contained' or 'framework-bootstrap' for zip",
    )
  }
  if mode_norm == "framework-bootstrap" {
    guard spec.winappsdk_root is Some(rt_dir) && !rt_dir.trim().is_empty() else {
      raise PackError(
        "winappsdk_mode='framework-bootstrap' requires winappsdk_root containing Microsoft.WindowsAppRuntime.Bootstrap.dll",
      )
    }
    let bs_name = "Microsoft.WindowsAppRuntime.Bootstrap.dll"
    let bs_path = join_path(rt_dir, bs_name)
    let has_bs = @CoreFfi.fs_is_file(bs_path) catch { _ => false }
    if !has_bs {
      raise PackError(
        "Microsoft.WindowsAppRuntime.Bootstrap.dll not found under '\{rt_dir}'; reinstall Windows App SDK via `mx sdk install winappsdk --accept-ms-license`",
      )
    }
    entries.push(
      Json::object({
        "archive_path": Json::string(exe_archive_name),
        "src_path": Json::string(spec.binary_path),
        "mode": Json::number(493.0),
      }),
    )
    entries.push(
      Json::object({
        "archive_path": Json::string("\{slug}.exe.manifest"),
        "content_utf8": Json::string(render_windows_manifest(spec)),
        "mode": Json::number(420.0),
      }),
    )
    seen_archive["\{slug}.exe.manifest".to_lower()] = true
    seen_archive[bs_name.to_lower()] = true
    entries.push(
      Json::object({
        "archive_path": Json::string(bs_name),
        "src_path": Json::string(bs_path),
        "mode": Json::number(493.0),
      }),
    )
  } else if spec.winappsdk_root is Some(rt_dir) &&
    !rt_dir.trim().is_empty() &&
    (mode_norm.is_empty() || mode_norm == "self-contained") {
    verify_winappsdk_self_contained_dir(rt_dir)
    let meta = load_winappsdk_meta(rt_dir)
    if spec.skip_manifest_embed {
      entries.push(
        Json::object({
          "archive_path": Json::string(exe_archive_name),
          "src_path": Json::string(spec.binary_path),
          "mode": Json::number(493.0),
        }),
      )
    } else {
      let servers = filter_winappsdk_servers(
        rt_dir,
        spec.winappsdk_profile,
        meta.in_process_servers,
      )
      let manifest_xml = render_windows_manifest_with_servers(spec, servers)
      let staged_exe = join_path(stage_dir, exe_archive_name)
      @CoreFfi.fs_copy_file(spec.binary_path, staged_exe, mode=493) catch {
        err => raise PackError("stage '\{staged_exe}': \{err}")
      }
      embed_manifest_into_exe(staged_exe, manifest_xml, stage_dir)
      entries.push(
        Json::object({
          "archive_path": Json::string(exe_archive_name),
          "src_path": Json::string(staged_exe),
          "mode": Json::number(493.0),
        }),
      )
    }
    for
      rt_pair in collect_winappsdk_runtime_files(rt_dir, spec.winappsdk_profile) {
      let (src, rel) = rt_pair
      let key = rel.to_lower()
      if seen_archive.get(key) is None {
        seen_archive[key] = true
        entries.push(
          Json::object({
            "archive_path": Json::string(rel),
            "src_path": Json::string(src),
            "mode": Json::number(
              if key.has_suffix(".dll") {
                493.0
              } else {
                420.0
              },
            ),
          }),
        )
      }
    }
  } else {
    entries.push(
      Json::object({
        "archive_path": Json::string(exe_archive_name),
        "src_path": Json::string(spec.binary_path),
        "mode": Json::number(493.0),
      }),
    )
    entries.push(
      Json::object({
        "archive_path": Json::string("\{slug}.exe.manifest"),
        "content_utf8": Json::string(render_windows_manifest(spec)),
        "mode": Json::number(420.0),
      }),
    )
    seen_archive["\{slug}.exe.manifest".to_lower()] = true
  }

  if spec.icon_png is Some(png) && !png.is_empty() {
    let ico_path = join_path(stage_dir, "\{slug}.ico")
    generate_icons(IconGenerateSpec::new(src_png=png, ico_path=Some(ico_path)))
    |> ignore
    if seen_archive.get("\{slug}.ico".to_lower()) is None {
      seen_archive["\{slug}.ico".to_lower()] = true
      entries.push(
        Json::object({
          "archive_path": Json::string("\{slug}.ico"),
          "src_path": Json::string(ico_path),
          "mode": Json::number(420.0),
        }),
      )
    }
  }

  for asset_pair in expand_asset_files(spec.assets, "") {
    let (src, rel) = asset_pair
    let key = rel.to_lower()
    if seen_archive.get(key) is None {
      seen_archive[key] = true
      entries.push(
        Json::object({
          "archive_path": Json::string(rel),
          "src_path": Json::string(src),
          "mode": Json::number(420.0),
        }),
      )
    }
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
  let mode_norm = spec.winappsdk_mode.trim().to_lower()
  if mode_norm == "framework-bootstrap" {
    raise PackError(
      "winappsdk_mode='framework-bootstrap' produces zip packages (-f zip), not MSIX; use 'framework' or 'self-contained' for MSIX",
    )
  }
  if mode_norm == "framework-unpackaged" {
    raise PackError(
      "winappsdk_mode='framework-unpackaged' is for local unpackaged dev runs, not MSIX; use 'framework' or 'self-contained' for MSIX",
    )
  }
  let stage_dir = join_path(spec.out_dir, ".win_msix_stage_\{slug}_\{arch}")
  @CoreFfi.fs_remove_all(stage_dir) catch {
    err => raise PackError("clean '\{stage_dir}': \{err}")
  }
  @CoreFfi.fs_mkdir_all(stage_dir) catch {
    err => raise PackError("mkdir '\{stage_dir}': \{err}")
  }

  let entries : Array[Json] = []
  let seen_paths : Map[String, Bool] = Map([])
  let exe_archive_name = "\{slug}.exe"
  seen_paths[exe_archive_name.to_lower()] = true

  let pkg_deps : Array[Json] = []
  if spec.winappsdk_root is Some(rt_dir) && !rt_dir.trim().is_empty() {
    let meta = load_winappsdk_meta(rt_dir)
    if mode_norm == "framework" {
      if !meta.package_name.is_empty() && !meta.package_version.is_empty() {
        pkg_deps.push(
          Json::object({
            "name": Json::string(meta.package_name),
            "min_version": Json::string(meta.package_version),
            "publisher": Json::string(meta.publisher),
          }),
        )
      }
      entries.push(
        Json::object({
          "msix_path": Json::string(exe_archive_name),
          "src_path": Json::string(spec.binary_path),
        }),
      )
      entries.push(
        Json::object({
          "msix_path": Json::string("\{slug}.exe.manifest"),
          "content_utf8": Json::string(render_windows_manifest(spec)),
        }),
      )
      seen_paths["\{slug}.exe.manifest".to_lower()] = true
    } else if mode_norm == "self-contained" || mode_norm.is_empty() {
      verify_winappsdk_self_contained_dir(rt_dir)
      if spec.skip_manifest_embed {
        entries.push(
          Json::object({
            "msix_path": Json::string(exe_archive_name),
            "src_path": Json::string(spec.binary_path),
          }),
        )
      } else {
        let servers = filter_winappsdk_servers(
          rt_dir,
          spec.winappsdk_profile,
          meta.in_process_servers,
        )
        let manifest_xml = render_windows_manifest_with_servers(spec, servers)
        let staged_exe = join_path(stage_dir, exe_archive_name)
        @CoreFfi.fs_copy_file(spec.binary_path, staged_exe, mode=493) catch {
          err => raise PackError("stage '\{staged_exe}': \{err}")
        }
        embed_manifest_into_exe(staged_exe, manifest_xml, stage_dir)
        entries.push(
          Json::object({
            "msix_path": Json::string(exe_archive_name),
            "src_path": Json::string(staged_exe),
          }),
        )
      }
      for
        rt_pair in collect_winappsdk_runtime_files(
          rt_dir,
          spec.winappsdk_profile,
        ) {
        let (src, rel) = rt_pair
        let key = rel.to_lower()
        if seen_paths.get(key) is None {
          seen_paths[key] = true
          entries.push(
            Json::object({
              "msix_path": Json::string(rel),
              "src_path": Json::string(src),
            }),
          )
        }
      }
    } else {
      entries.push(
        Json::object({
          "msix_path": Json::string(exe_archive_name),
          "src_path": Json::string(spec.binary_path),
        }),
      )
      entries.push(
        Json::object({
          "msix_path": Json::string("\{slug}.exe.manifest"),
          "content_utf8": Json::string(render_windows_manifest(spec)),
        }),
      )
      seen_paths["\{slug}.exe.manifest".to_lower()] = true
    }
  } else {
    entries.push(
      Json::object({
        "msix_path": Json::string(exe_archive_name),
        "src_path": Json::string(spec.binary_path),
      }),
    )
    entries.push(
      Json::object({
        "msix_path": Json::string("\{slug}.exe.manifest"),
        "content_utf8": Json::string(render_windows_manifest(spec)),
      }),
    )
    seen_paths["\{slug}.exe.manifest".to_lower()] = true
  }

  for asset_pair in expand_asset_files(spec.assets, "") {
    let (src, rel) = asset_pair
    let key = rel.to_lower()
    if seen_paths.get(key) is None {
      seen_paths[key] = true
      entries.push(
        Json::object({
          "msix_path": Json::string(rel),
          "src_path": Json::string(src),
        }),
      )
    }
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
      if seen_paths.get(msix_rel.to_lower()) is None {
        seen_paths[msix_rel.to_lower()] = true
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
    "min_os": Json::string(spec.min_os),
    "package_dependencies": Json::array(pkg_deps),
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
