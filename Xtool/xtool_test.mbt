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
  let manifest_file = "\{base}/mbt-app.toml"
  @CoreFfi.fs_write_text(manifest_file, toml)

  let ctx = @Xtool.XtoolContext::load(project_dir=base)
  assert_true(ctx.project_dir.has_suffix(base))
  assert_true(ctx.manifest_path.has_suffix("\{base}/mbt-app.toml"))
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
  @CoreFfi.fs_write_text("\{base}/mbt-app.toml", toml)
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
  @CoreFfi.fs_write_text("\{base}/mbt-app.toml", toml)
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
