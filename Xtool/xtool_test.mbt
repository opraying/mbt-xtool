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
    },
    {
      target: @Shim.TargetTriple::LinuxX86_64,
      ok: false,
      exit_code: 2,
      target_dir: "build/linux-x86_64",
      artifact_path: "",
      error_msg: "missing zig",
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
