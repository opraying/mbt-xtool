///|
async test "XtoolContext::load parses manifest and generate_cap_scope emits capability code" {
  let base = "scratchpad/xtool_facade_load_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)
  let toml =
    #|schema_version = 1
    #|
    #|[app]
    #|name = "Facade Demo"
    #|slug = "facade-demo"
    #|id = "com.opraying.facadedemo"
    #|version = "0.2.0"
    #|build_number = 7
    #|
    #|[entry]
    #|model = "native"
    #|default = "app"
    #|
    #|[capabilities]
    #|allow = ["network.client", "camera"]
    #|
    #|[capabilities.reasons]
    #|camera = "Capture test frames"
    #|
  let manifest_file = "\{base}/mx.toml"
  @CoreFfi.fs_write_text(manifest_file, toml)

  let ctx = @Xtool.XtoolContext::load(project_dir=base)
  assert_true(ctx.project_dir.has_suffix(base))
  assert_true(ctx.manifest_path.has_suffix("\{base}/mx.toml"))
  assert_true(ctx.out_dir.has_suffix("\{base}/dist"))
  assert_eq(ctx.manifest.app.name, "Facade Demo")
  assert_eq(ctx.manifest.app.slug, "facade-demo")
  assert_eq(ctx.manifest.app.id, "com.opraying.facadedemo")
  assert_eq(ctx.use_ccache, true)

  let cap_code = ctx.generate_cap_scope()
  assert_true(cap_code.contains("\"network.client\""))
  assert_true(cap_code.contains("\"camera\""))
  assert_true(cap_code.contains("com.opraying.facadedemo"))

  let missing_ok = try {
    let _ = @Xtool.XtoolContext::load(project_dir="\{base}/does-not-exist")
    false
  } catch {
    @Xtool.XtoolError(_) => true
  }
  assert_true(missing_ok)
  @CoreFfi.fs_remove_all(base)
}

///|
async test "XtoolContext::load prefers mx.jsonc over mx.toml by default" {
  let base = "scratchpad/xtool_jsonc_prefer_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)
  let jsonc = @Manifest.default_manifest_jsonc(
    "Jsonc Primary", "jsonc-primary", "com.opraying.jsoncprimary",
  )
  @CoreFfi.fs_write_text("\{base}/mx.jsonc", jsonc)
  @CoreFfi.fs_write_text(
    "\{base}/mx.toml",
    @Manifest.default_manifest_toml(
      "Legacy Toml", "legacy-toml", "com.opraying.legacytoml",
    ),
  )
  let ctx = @Xtool.XtoolContext::load(project_dir=base)
  assert_true(ctx.manifest_path.has_suffix("\{base}/mx.jsonc"))
  assert_eq(ctx.manifest.app.name, "Jsonc Primary")
  @CoreFfi.fs_remove_all(base)
}

///|
async test "XtoolContext::doctor, devices, and sdks delegate cleanly" {
  let report = @Xtool.XtoolContext::doctor(target_filter=Some("android"))
  assert_true(report.host_os.length() > 0)
  assert_eq(report.summary_ok + report.summary_warn, report.probes.length())

  let devs = @Xtool.XtoolContext::devices()
  assert_true(devs.length() >= 2)
  assert_true(devs.iter().any(fn(d) { d.id == "web" }))

  let sdks = @Xtool.XtoolContext::sdks()
  assert_true(sdks.length() > 0)
}

///|
test "format_build_results_json and format_pack_summaries_json emit valid JSON" {
  let build_results : Array[@Build.BuildResult] = [
    {
      target: @Shim.TargetTriple::MacosArm64,
      ok: true,
      exit_code: 0,
      target_dir: "build/macos-arm64",
      artifact_path: "build/macos-arm64/app.exe",
      error_msg: "",
      stdout: "",
      stderr: "",
      elapsed_ms: 0L,
    },
    {
      target: @Shim.TargetTriple::LinuxX86_64,
      ok: false,
      exit_code: 2,
      target_dir: "build/linux-x86_64",
      artifact_path: "",
      error_msg: "missing zig",
      stdout: "",
      stderr: "",
      elapsed_ms: 0L,
    },
  ]
  let bjson = @Xtool.format_build_results_json(build_results)
  assert_true(@json.valid(bjson))
  match @json.parse(bjson) {
    Object(root) => {
      assert_eq(root.get("count"), Some(Json::number(2.0)))
      match root.get("results") {
        Some(Array(arr)) => {
          assert_eq(arr.length(), 2)
          match arr[0] {
            Object(item) => {
              assert_eq(item.get("target"), Some(Json::string("macos-arm64")))
              assert_eq(item.get("ok"), Some(Json::boolean(true)))
              assert_eq(item.get("exit_code"), Some(Json::number(0.0)))
            }
            _ => fail("expected build result object")
          }
        }
        _ => fail("expected results array")
      }
    }
    _ => fail("expected root JSON object")
  }

  let summary : @Xtool.PackSummary = {
    target: "macos-arm64",
    format: "macos-app",
    artifact_path: "dist/macos/Demo.app",
    target_dir: "build/macos-arm64",
    sha256: "abc123",
    slug: "demo",
    bundle_id: "com.opraying.demo",
    build_stdout: "",
    build_stderr: "",
    build_ms: 0L,
    pack_ms: 0L,
    stage_timings: [],
    build_log_path: "",
  }
  assert_true(@json.valid(summary.to_json()))

  let pjson = @Xtool.format_pack_summaries_json([summary])
  assert_true(@json.valid(pjson))
  match @json.parse(pjson) {
    Object(root) => {
      assert_eq(root.get("count"), Some(Json::number(1.0)))
      match root.get("artifacts") {
        Some(Array(arr)) => {
          assert_eq(arr.length(), 1)
          match arr[0] {
            Object(item) => {
              assert_eq(item.get("slug"), Some(Json::string("demo")))
              assert_eq(
                item.get("bundle_id"),
                Some(Json::string("com.opraying.demo")),
              )
              assert_eq(item.get("sha256"), Some(Json::string("abc123")))
            }
            _ => fail("expected summary object")
          }
        }
        _ => fail("expected artifacts array")
      }
    }
    _ => fail("expected root JSON object")
  }
}

///|
async test "render_entitlements_plist merges capabilities + iOS entries and holt-guest XtoolContext::pack routes to @Holt.inject_shell" {
  let cap_ent : Map[String, @Plist.PlistValue] = {
    "com.apple.security.network.client": @Plist.PBool(true),
    "com.apple.security.device.camera": @Plist.PBool(true),
    "com.apple.developer.nfc.readersession.formats": @Plist.PArray([
      @Plist.PString("NDEF"),
      @Plist.PString("TAG"),
    ]),
  }
  let ios_ent : Map[String, @Manifest.TomlValue] = {
    "aps-environment": @Manifest.TStr("development"),
  }
  let plist = match @Xtool.render_entitlements_plist(cap_ent, ios_ent) {
    Some(p) => p
    None => fail("expected entitlements plist")
  }
  assert_true(plist.contains("com.apple.security.network.client"))
  assert_true(plist.contains("com.apple.security.device.camera"))
  assert_true(plist.contains("<string>NDEF</string>"))
  assert_true(plist.contains("aps-environment"))
  assert_true(plist.contains("<string>development</string>"))
  let reparsed = @Plist.parse_plist_dict(plist)
  assert_eq(
    reparsed.get("aps-environment"),
    Some(@Plist.PString("development")),
  )
  assert_eq(@Xtool.render_entitlements_plist(Map([]), Map([])), None)

  // Verify detect_ios_scene_delegates_in_source catches ClassDecl::new UISceneDelegate
  let ios_src =
    #|let sd = @Objc2Runtime.ClassDecl::new("MyAppSceneDelegate")
    #|  .conform("UISceneDelegate")
    #|  .conform("UIWindowSceneDelegate")
    #|
  assert_eq(@Xtool.detect_ios_scene_delegates_in_source(ios_src), [
    "MyAppSceneDelegate",
  ])

  // End-to-end holt-guest XtoolContext::pack routing (macos-arm64 with skip_codesign=true)
  let base = "scratchpad/xtool_holt_guest_pack_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all("\{base}/shells")
  @CoreFfi.fs_mkdir_all("\{base}/guest")
  @CoreFfi.fs_write_bytes("\{base}/shells/holt-shell", b"\xcf\xfa\xed\xfeSHELL")
  @CoreFfi.fs_write_bytes("\{base}/guest/index.hbc", b"HBC_GUEST_BUNDLE")
  @CoreFfi.fs_write_text("\{base}/boot.json", "{\"schemaVersion\":1}")
  let toml =
    #|schema_version = 1
    #|
    #|[app]
    #|name = "Holt Facade"
    #|slug = "holt-facade"
    #|id = "dev.opraying.holtfacade"
    #|
    #|[entry]
    #|model = "holt-guest"
    #|guest = "guest/index.hbc"
    #|shell_prebuilt = "shells/holt-shell"
    #|
  @CoreFfi.fs_write_text("\{base}/mx.toml", toml)
  let ctx = @Xtool.XtoolContext::load(project_dir=base)
  let summary = ctx.pack(@Shim.TargetTriple::MacosArm64, skip_codesign=true)
  assert_eq(summary.format, "macos-app")
  assert_true(
    @CoreFfi.fs_is_file(
      "\{summary.artifact_path}/Contents/Resources/app.jsbundle",
    ),
  )
  @CoreFfi.fs_remove_all(base)
}

///|
test "inspect_artifact inspects AAB structure and JAR signature presence" {
  let base = "scratchpad/xtool_aab_inspect_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all("\{base}/stage/base/manifest")
  @CoreFfi.fs_mkdir_all("\{base}/stage/base/lib/arm64-v8a")
  @CoreFfi.fs_mkdir_all("\{base}/stage/base/dex")
  @CoreFfi.fs_mkdir_all("\{base}/stage/META-INF")
  @CoreFfi.fs_write_bytes(
    "\{base}/stage/BundleConfig.pb",
    @Pack.encode_bundle_config_pb(),
  )
  @CoreFfi.fs_write_bytes(
    "\{base}/stage/base/native.pb",
    @Pack.encode_native_pb(["arm64-v8a"]),
  )
  @CoreFfi.fs_write_bytes(
    "\{base}/stage/base/manifest/AndroidManifest.xml",
    b"\x0a\x04manifest",
  )
  @CoreFfi.fs_write_bytes("\{base}/stage/base/resources.pb", b"\x0a\x00")
  @CoreFfi.fs_write_bytes("\{base}/stage/base/dex/classes.dex", b"dex\n035\x00")
  @CoreFfi.fs_write_bytes(
    "\{base}/stage/base/lib/arm64-v8a/libdemo.so",
    b"\x7fELF",
  )
  @CoreFfi.fs_write_bytes("\{base}/stage/META-INF/CERT.RSA", b"SIG")

  let aab_path = "\{base}/demo.aab"
  let entries : Array[Json] = [
    Json::object({
      "archive_path": Json::string("BundleConfig.pb"),
      "src_path": Json::string("\{base}/stage/BundleConfig.pb"),
    }),
    Json::object({
      "archive_path": Json::string("base/native.pb"),
      "src_path": Json::string("\{base}/stage/base/native.pb"),
    }),
    Json::object({
      "archive_path": Json::string("base/manifest/AndroidManifest.xml"),
      "src_path": Json::string(
        "\{base}/stage/base/manifest/AndroidManifest.xml",
      ),
    }),
    Json::object({
      "archive_path": Json::string("base/resources.pb"),
      "src_path": Json::string("\{base}/stage/base/resources.pb"),
    }),
    Json::object({
      "archive_path": Json::string("base/dex/classes.dex"),
      "src_path": Json::string("\{base}/stage/base/dex/classes.dex"),
    }),
    Json::object({
      "archive_path": Json::string("base/lib/arm64-v8a/libdemo.so"),
      "src_path": Json::string("\{base}/stage/base/lib/arm64-v8a/libdemo.so"),
    }),
    Json::object({
      "archive_path": Json::string("META-INF/CERT.RSA"),
      "src_path": Json::string("\{base}/stage/META-INF/CERT.RSA"),
    }),
  ]
  let _ = @CoreFfi.zip_pack(
    Json::object({
      "out_path": Json::string(aab_path),
      "entries": Json::array(entries),
    }).stringify(),
  )

  let rep = @Xtool.inspect_artifact(aab_path)
  assert_eq(rep.kind, "aab")
  assert_true(rep.ok)
  assert_true(rep.warnings.is_empty())
  let rendered = rep.to_text()
  assert_true(rendered.contains("bundle_config"))
  assert_true(rendered.contains("arm64-v8a"))
  assert_true(rendered.contains("jar_signed"))
  @CoreFfi.fs_remove_all(base)
}

///|
async test "XtoolContext::check runs store compliance via [entry].default fallback" {
  let base = "scratchpad/xtool_check_default_entry_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)
  let toml =
    #|schema_version = 1
    #|
    #|[app]
    #|name = "DefaultEntryApp"
    #|slug = "default-entry"
    #|id = "com.opraying.defaultentry"
    #|version = "1.0.0"
    #|channel = "store"
    #|
    #|[entry]
    #|model = "native"
    #|default = "app"
    #|
    #|[apple.macos]
    #|hardened_runtime = false
    #|
    #|[android]
    #|target_sdk = 33
    #|
  @CoreFfi.fs_write_text("\{base}/mx.toml", toml)
  let ctx = @Xtool.XtoolContext::load(project_dir=base)
  let rep = ctx.check()
  assert_true(rep.error_count() >= 2)
  assert_true(
    rep.findings
    .iter()
    .any(fn(f) {
      f.severity == "error" &&
      f.category == "store" &&
      f.message.contains("hardened_runtime")
    }),
  )
  assert_true(
    rep.findings
    .iter()
    .any(fn(f) {
      f.severity == "error" &&
      f.category == "store" &&
      f.message.contains("target_sdk")
    }),
  )
  @CoreFfi.fs_remove_all(base)
}

///|
fn xtool_write_u16_le(buf : FixedArray[Byte], off : Int32, v : Int32) -> Unit {
  buf[off] = (v & 0xFF).to_byte()
  buf[off + 1] = ((v >> 8) & 0xFF).to_byte()
}

///|
fn xtool_write_u32_le(buf : FixedArray[Byte], off : Int32, v : UInt32) -> Unit {
  buf[off] = (v & 0xFFU).reinterpret_as_int().to_byte()
  buf[off + 1] = ((v >> 8) & 0xFFU).reinterpret_as_int().to_byte()
  buf[off + 2] = ((v >> 16) & 0xFFU).reinterpret_as_int().to_byte()
  buf[off + 3] = ((v >> 24) & 0xFFU).reinterpret_as_int().to_byte()
}

///|
fn xtool_minimal_pe64_stub() -> Bytes {
  let buf : FixedArray[Byte] = FixedArray::make(0x400, b'\x00')
  buf[0] = b'M'
  buf[1] = b'Z'
  xtool_write_u32_le(buf, 60, 0x80U)
  buf[0x80] = b'P'
  buf[0x81] = b'E'
  let coff = 0x84
  xtool_write_u16_le(buf, coff, 0x8664)
  xtool_write_u16_le(buf, coff + 2, 1)
  xtool_write_u16_le(buf, coff + 16, 0xF0)
  xtool_write_u16_le(buf, coff + 18, 0x0022)
  let opt = coff + 20
  xtool_write_u16_le(buf, opt, 0x020b)
  xtool_write_u32_le(buf, opt + 16, 0x1000U)
  xtool_write_u32_le(buf, opt + 32, 0x1000U)
  xtool_write_u32_le(buf, opt + 36, 0x200U)
  xtool_write_u32_le(buf, opt + 56, 0x2000U)
  xtool_write_u32_le(buf, opt + 60, 0x200U)
  xtool_write_u16_le(buf, opt + 68, 2)
  xtool_write_u32_le(buf, opt + 108, 16U)
  let sec0 = opt + 0xF0
  buf[sec0] = b'.'
  buf[sec0 + 1] = b't'
  buf[sec0 + 2] = b'e'
  buf[sec0 + 3] = b'x'
  buf[sec0 + 4] = b't'
  xtool_write_u32_le(buf, sec0 + 8, 0x200U)
  xtool_write_u32_le(buf, sec0 + 12, 0x1000U)
  xtool_write_u32_le(buf, sec0 + 16, 0x200U)
  xtool_write_u32_le(buf, sec0 + 20, 0x200U)
  xtool_write_u32_le(buf, sec0 + 36, 0x60000020U)
  buf[0x200] = b'\xc3'
  Bytes::from_array(buf)
}

///|
test "inspect_artifact parses deb and targz archives" {
  let base = "scratchpad/xtool_inspect_linux_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)
  let bin = "\{base}/demo"
  @CoreFfi.fs_write_text(bin, "#!/bin/sh\necho ok\n", mode=493)
  let spec = @Pack.LinuxPackSpec::new(
    package_name="demo-app",
    app_name="Demo App",
    binary_path=bin,
    out_dir="\{base}/out",
    version="0.1.0",
    arch="x86_64",
    desktop_id="com.opraying.demo",
  )
  let deb_out = @Pack.pack_linux_deb(spec)
  let deb_rep = @Xtool.inspect_artifact(deb_out.artifact_path)
  assert_eq(deb_rep.kind, "deb")
  assert_true(deb_rep.ok)
  assert_true(deb_rep.warnings.is_empty())
  let deb_txt = deb_rep.to_text()
  assert_true(deb_txt.contains("debian-binary"))
  assert_true(deb_txt.contains("control.tar.gz"))
  assert_true(deb_txt.contains("data.tar.gz"))

  let tgz_out = @Pack.pack_linux_targz(spec)
  let tgz_rep = @Xtool.inspect_artifact(tgz_out.artifact_path)
  assert_eq(tgz_rep.kind, "targz")
  assert_true(tgz_rep.ok)
  let tgz_txt = tgz_rep.to_text()
  assert_true(tgz_txt.contains("has_desktop: true"))
  assert_true(tgz_txt.contains("bin/demo-app"))
  @CoreFfi.fs_remove_all(base)
}

///|
test "inspect_artifact inspects windows zip PE manifest and detects missing XAML DLL" {
  let base = "scratchpad/xtool_inspect_win_zip_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let ok_exe = "\{base}/ok.exe"
  @CoreFfi.fs_write_bytes(ok_exe, xtool_minimal_pe64_stub())
  ignore(
    @CoreFfi.pe_embed_manifest(
      Json::object({
        "exe_path": Json::string(ok_exe),
        "manifest_xml": Json::string(
          "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?><assembly xmlns=\"urn:schemas-microsoft-com:asm.v1\" manifestVersion=\"1.0\"><file name=\"Microsoft.WindowsAppRuntime.dll\"/><file name=\"Microsoft.UI.Xaml.dll\"/></assembly>",
        ),
      }).stringify(),
    ),
  )
  let rt_dll = "\{base}/Microsoft.WindowsAppRuntime.dll"
  let pri = "\{base}/resources.pri"
  @CoreFfi.fs_write_bytes(rt_dll, b"MZ")
  @CoreFfi.fs_write_bytes(pri, b"PRI")
  let ok_zip = "\{base}/ok.zip"
  ignore(
    @CoreFfi.zip_pack(
      Json::object({
        "out_path": Json::string(ok_zip),
        "entries": Json::array([
          Json::object({
            "archive_path": Json::string("demo.exe"),
            "src_path": Json::string(ok_exe),
            "mode": Json::number(493.0),
          }),
          Json::object({
            "archive_path": Json::string("Microsoft.WindowsAppRuntime.dll"),
            "src_path": Json::string(rt_dll),
          }),
          Json::object({
            "archive_path": Json::string("resources.pri"),
            "src_path": Json::string(pri),
          }),
        ]),
      }).stringify(),
    ),
  )
  let ok_rep = @Xtool.inspect_artifact(ok_zip)
  assert_eq(ok_rep.kind, "zip")
  assert_true(ok_rep.ok)
  assert_true(ok_rep.warnings.is_empty())
  let ok_txt = ok_rep.to_text()
  assert_true(ok_txt.contains("pe_machine: x86_64"))
  assert_true(ok_txt.contains("pe_subsystem: WINDOWS_GUI"))
  assert_true(ok_txt.contains("pe_winrt_manifest_files: 2"))

  let bad_exe = "\{base}/bad.exe"
  @CoreFfi.fs_write_bytes(bad_exe, xtool_minimal_pe64_stub())
  ignore(
    @CoreFfi.pe_embed_manifest(
      Json::object({
        "exe_path": Json::string(bad_exe),
        "manifest_xml": Json::string(
          "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?><assembly xmlns=\"urn:schemas-microsoft-com:asm.v1\" manifestVersion=\"1.0\"><file name=\"Microsoft.WindowsAppRuntime.dll\"/></assembly>",
        ),
      }).stringify(),
    ),
  )
  let bad_zip = "\{base}/bad.zip"
  ignore(
    @CoreFfi.zip_pack(
      Json::object({
        "out_path": Json::string(bad_zip),
        "entries": Json::array([
          Json::object({
            "archive_path": Json::string("demo.exe"),
            "src_path": Json::string(bad_exe),
            "mode": Json::number(493.0),
          }),
          Json::object({
            "archive_path": Json::string("Microsoft.WindowsAppRuntime.dll"),
            "src_path": Json::string(rt_dll),
          }),
          Json::object({
            "archive_path": Json::string("resources.pri"),
            "src_path": Json::string(pri),
          }),
        ]),
      }).stringify(),
    ),
  )
  let bad_rep = @Xtool.inspect_artifact(bad_zip)
  assert_eq(bad_rep.kind, "zip")
  assert_false(bad_rep.warnings.is_empty())
  assert_true(bad_rep.warnings[0].contains("Microsoft.UI.Xaml.dll"))

  // Regression: nested DeploymentAgent.exe inside subdirectory must be skipped in favor of real app .exe
  let nested_zip = "\{base}/nested.zip"
  let agent_exe = "\{base}/DeploymentAgent.exe"
  @CoreFfi.fs_write_bytes(agent_exe, xtool_minimal_pe64_stub())
  ignore(
    @CoreFfi.zip_pack(
      Json::object({
        "out_path": Json::string(nested_zip),
        "entries": Json::array([
          Json::object({
            "archive_path": Json::string("Studio/DeploymentAgent.exe"),
            "src_path": Json::string(agent_exe),
          }),
          Json::object({
            "archive_path": Json::string("Studio/Studio.exe"),
            "src_path": Json::string(ok_exe),
          }),
          Json::object({
            "archive_path": Json::string(
              "Studio/Microsoft.WindowsAppRuntime.dll",
            ),
            "src_path": Json::string(rt_dll),
          }),
          Json::object({
            "archive_path": Json::string("Studio/resources.pri"),
            "src_path": Json::string(pri),
          }),
        ]),
      }).stringify(),
    ),
  )
  let nested_rep = @Xtool.inspect_artifact(nested_zip)
  assert_true(nested_rep.ok)
  assert_true(nested_rep.warnings.is_empty())
  assert_true(nested_rep.to_text().contains("executable: Studio/Studio.exe"))

  // Regression: PE with overflowing e_lfanew = 0x7ffffff0 must not panic
  let overflow_pe_arr = FixedArray::make(256, b'\x00')
  overflow_pe_arr[0] = b'M'
  overflow_pe_arr[1] = b'Z'
  overflow_pe_arr[60] = b'\xf0'
  overflow_pe_arr[61] = b'\xff'
  overflow_pe_arr[62] = b'\xff'
  overflow_pe_arr[63] = b'\x7f'
  let overflow_pe_path = "\{base}/bad-lfanew.exe"
  @CoreFfi.fs_write_bytes(
    overflow_pe_path,
    Bytes::from_array(overflow_pe_arr[:]),
  )
  let overflow_err = try {
    let _ = @Xtool.inspect_artifact(overflow_pe_path)
    false
  } catch {
    @Xtool.XtoolError(_) => true
  }
  assert_true(overflow_err)

  // Regression: Tar with PAX UTF-8 path + oversized octal block must not hang or garble UTF-8
  let tar_raw = FixedArray::make(512 * 4, b'\x00')
  let pax_rec_body = "path=app/bin/demo-中文\n"
  let body_len = @utf8.encode(pax_rec_body[:]).length()
  let mut pax_len = body_len + 3
  if @utf8.encode("\{pax_len} \{pax_rec_body}"[:]).length() != pax_len {
    pax_len = body_len + 4
  }
  let pax_full = @utf8.encode("\{pax_len} \{pax_rec_body}"[:])
  for i = 0; i < 9; i = i + 1 {
    tar_raw[i] = b"paxheader"[i]
  }
  // encode octal size of pax_full in tar header 124..135
  let mut o_v = pax_full.length()
  for k = 10; k >= 0; k = k - 1 {
    tar_raw[124 + k] = (o_v % 8 + '0'.to_int()).to_byte()
    o_v = o_v / 8
  }
  tar_raw[156] = b'x'
  for i = 0; i < pax_full.length(); i = i + 1 {
    tar_raw[512 + i] = pax_full[i]
  }
  // Entry header at block 2 (offset 1024)
  for i = 0; i < 8; i = i + 1 {
    tar_raw[1024 + i] = b"fallback"[i]
  }
  for k = 0; k < 11; k = k + 1 {
    tar_raw[1024 + 124 + k] = b'0'
  }
  tar_raw[1024 + 156] = b'0'
  // Oversized 77777777777 entry at block 3 (offset 1536) must break safely without loop
  for i = 0; i < 4; i = i + 1 {
    tar_raw[1536 + i] = b"huge"[i]
  }
  for k = 0; k < 11; k = k + 1 {
    tar_raw[1536 + 124 + k] = b'7'
  }
  let tgz_path = "\{base}/pax-utf8.tar.gz"
  @CoreFfi.fs_write_bytes(
    tgz_path,
    @CoreFfi.gzip_compress(Bytes::from_array(tar_raw[:])),
  )
  let tgz_rep = @Xtool.inspect_artifact(tgz_path)
  assert_eq(tgz_rep.kind, "targz")
  assert_true(tgz_rep.ok)
  assert_true(tgz_rep.to_text().contains("binaries: app/bin/demo-中文"))

  // Regression: inspect_artifact handles .rpm, .AppImage, and .dmg (including truncated .dmg error)
  let rpm_path = "\{base}/demo.rpm"
  ignore(
    @CoreFfi.rpm_pack(
      Json::object({
        "out_path": Json::string(rpm_path),
        "name": Json::string("demo"),
        "version": Json::string("0.1.0"),
        "release": Json::string("1"),
        "arch": Json::string("x86_64"),
        "summary": Json::string("Demo RPM"),
        "license": Json::string("Apache-2.0"),
        "requires": Json::array([]),
        "entries": Json::array([
          Json::object({
            "rpm_path": Json::string("/usr/bin/demo"),
            "content_utf8": Json::string("#!/bin/sh\necho ok\n"),
            "mode": Json::number(493.0),
          }),
        ]),
      }).stringify(),
    ),
  )
  let rpm_rep = @Xtool.inspect_artifact(rpm_path)
  assert_eq(rpm_rep.kind, "rpm")
  assert_true(rpm_rep.ok)

  let appimg_path = "\{base}/demo.AppImage"
  ignore(
    @CoreFfi.appimage_pack(
      Json::object({
        "out_path": Json::string(appimg_path),
        "entries": Json::array([
          Json::object({
            "path": Json::string("AppRun"),
            "content_utf8": Json::string("#!/bin/sh\necho ok\n"),
            "mode": Json::number(493.0),
          }),
        ]),
      }).stringify(),
    ),
  )
  let appimg_rep = @Xtool.inspect_artifact(appimg_path)
  assert_eq(appimg_rep.kind, "appimage")
  assert_true(appimg_rep.ok)
  assert_true(appimg_rep.to_text().contains("squashfs_offset: 0"))

  let dmg_arr = FixedArray::make(544, b'\x00')
  let xml_bytes = @utf8.encode("<plist><dict/></plist>"[:])
  for i = 0; i < xml_bytes.length(); i = i + 1 {
    dmg_arr[i] = xml_bytes[i]
  }
  let t = 32
  dmg_arr[t] = b'k'
  dmg_arr[t + 1] = b'o'
  dmg_arr[t + 2] = b'l'
  dmg_arr[t + 3] = b'y'
  dmg_arr[t + 7] = b'\x04' // udif_version = 4
  dmg_arr[t + 223] = b'\x00' // xml_off = 0
  dmg_arr[t + 231] = xml_bytes.length().to_byte() // xml_len
  let dmg_path = "\{base}/demo.dmg"
  @CoreFfi.fs_write_bytes(dmg_path, Bytes::from_array(dmg_arr[:]))
  let dmg_rep = @Xtool.inspect_artifact(dmg_path)
  assert_eq(dmg_rep.kind, "dmg")
  assert_true(dmg_rep.ok)
  assert_true(dmg_rep.to_text().contains("udif_version: 4"))

  let bad_dmg_path = "\{base}/short.dmg"
  @CoreFfi.fs_write_bytes(bad_dmg_path, b"not-a-dmg")
  let bad_dmg_err = try {
    let _ = @Xtool.inspect_artifact(bad_dmg_path)
    false
  } catch {
    @Xtool.XtoolError(_) => true
  }
  assert_true(bad_dmg_err)

  // Regression: inspect_artifact handles valid & missing-binary .ipa, and valid/invalid XAR .pkg
  let info_plist_file = "\{base}/Info.plist"
  let demo_bin_file = "\{base}/Demo"
  @CoreFfi.fs_write_text(
    info_plist_file, "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>com.example.demo</string><key>CFBundleExecutable</key><string>Demo</string><key>CFBundleShortVersionString</key><string>1.2.3</string><key>MinimumOSVersion</key><string>17.0</string></dict></plist>",
  )
  @CoreFfi.fs_write_bytes(demo_bin_file, b"\xcf\xfa\xed\xfeDEMO")
  let ok_ipa_path = "\{base}/demo.ipa"
  ignore(
    @CoreFfi.zip_pack(
      Json::object({
        "out_path": Json::string(ok_ipa_path),
        "entries": Json::array([
          Json::object({
            "archive_path": Json::string("Payload/Demo.app/Info.plist"),
            "src_path": Json::string(info_plist_file),
          }),
          Json::object({
            "archive_path": Json::string("Payload/Demo.app/Demo"),
            "src_path": Json::string(demo_bin_file),
            "mode": Json::number(493.0),
          }),
        ]),
      }).stringify(),
    ),
  )
  let ok_ipa_rep = @Xtool.inspect_artifact(ok_ipa_path)
  assert_eq(ok_ipa_rep.kind, "ipa")
  assert_true(ok_ipa_rep.ok)
  assert_true(
    ok_ipa_rep.to_text().contains("CFBundleIdentifier: com.example.demo"),
  )
  assert_true(ok_ipa_rep.to_text().contains("executable: Demo"))

  let bad_ipa_path = "\{base}/missing-bin.ipa"
  ignore(
    @CoreFfi.zip_pack(
      Json::object({
        "out_path": Json::string(bad_ipa_path),
        "entries": Json::array([
          Json::object({
            "archive_path": Json::string("Payload/Demo.app/Info.plist"),
            "src_path": Json::string(info_plist_file),
          }),
        ]),
      }).stringify(),
    ),
  )
  let bad_ipa_rep = @Xtool.inspect_artifact(bad_ipa_path)
  assert_eq(bad_ipa_rep.kind, "ipa")
  assert_false(bad_ipa_rep.ok)
  assert_false(bad_ipa_rep.warnings.is_empty())

  let toc_xml = "<xar><toc><signature style=\"CMS\"/><file><name>Distribution</name></file></toc></xar>"
  let toc_z = @zlib.compress(@utf8.encode(toc_xml[:])[:])
  let toc_len = toc_z.length()
  let pkg_arr = FixedArray::make(28 + toc_len, b'\x00')
  pkg_arr[0] = b'x'
  pkg_arr[1] = b'a'
  pkg_arr[2] = b'r'
  pkg_arr[3] = b'!'
  pkg_arr[5] = b'\x1c' // header_size = 28
  pkg_arr[7] = b'\x01' // version = 1
  pkg_arr[14] = ((toc_len >> 8) & 0xff).to_byte()
  pkg_arr[15] = (toc_len & 0xff).to_byte()
  pkg_arr[27] = b'\x01' // cksum_alg = sha1
  for i = 0; i < toc_len; i = i + 1 {
    pkg_arr[28 + i] = toc_z[i]
  }
  let pkg_path = "\{base}/demo.pkg"
  @CoreFfi.fs_write_bytes(pkg_path, Bytes::from_array(pkg_arr[:]))
  let pkg_rep = @Xtool.inspect_artifact(pkg_path)
  assert_eq(pkg_rep.kind, "pkg")
  assert_true(pkg_rep.ok)
  assert_true(pkg_rep.to_text().contains("signed: true"))
  assert_true(pkg_rep.to_text().contains("has_installer_meta: true"))

  let bad_pkg_path = "\{base}/short.pkg"
  @CoreFfi.fs_write_bytes(bad_pkg_path, b"not-a-pkg")
  let bad_pkg_err = try {
    let _ = @Xtool.inspect_artifact(bad_pkg_path)
    false
  } catch {
    @Xtool.XtoolError(_) => true
  }
  assert_true(bad_pkg_err)

  @CoreFfi.fs_remove_all(base)
}
