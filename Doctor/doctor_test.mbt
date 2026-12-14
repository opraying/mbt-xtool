///|
test "summarize_probes and format_doctor_json produce valid JSON matching report fields" {
  let probes : Array[@Doctor.ProbeItem] = [
    {
      name: "moon",
      category: "core",
      ok: true,
      path: "/usr/local/bin/moon",
      version: "moon 0.1.20261119",
      detail: "",
    },
    {
      name: "zig",
      category: "linux",
      ok: false,
      path: "",
      version: "",
      detail: "zig not found",
    },
  ]
  let (ok_count, warn_count) = @Doctor.summarize_probes(probes)
  assert_eq(ok_count, 1)
  assert_eq(warn_count, 1)
  let report : @Doctor.DoctorReport = {
    host_os: "macos",
    host_arch: "arm64",
    moon_work: "off",
    probes,
    summary_ok: ok_count,
    summary_warn: warn_count,
  }
  let json_str = @Doctor.format_doctor_json(report)
  let parsed = @json.parse(json_str)
  match parsed {
    Object(root) => {
      assert_eq(root.get("host_os"), Some(Json::string("macos")))
      assert_eq(root.get("host_arch"), Some(Json::string("arm64")))
      assert_eq(root.get("moon_work"), Some(Json::string("off")))
      assert_eq(root.get("summary_ok"), Some(Json::number(1.0)))
      assert_eq(root.get("summary_warn"), Some(Json::number(1.0)))
      match root.get("probes") {
        Some(Array(arr)) => {
          assert_eq(arr.length(), 2)
          match arr[0] {
            Object(item) => {
              assert_eq(item.get("name"), Some(Json::string("moon")))
              assert_eq(item.get("ok"), Some(Json::boolean(true)))
              assert_eq(
                item.get("version"),
                Some(Json::string("moon 0.1.20261119")),
              )
            }
            _ => fail("expected probe object")
          }
        }
        _ => fail("expected probes array")
      }
    }
    _ => fail("expected root JSON object")
  }
  let text = @Doctor.format_doctor_text(report)
  assert_true(text.contains("host: macos/arm64"))
  assert_true(text.contains("[ok] moon"))
  assert_true(text.contains("[warn] zig"))
  assert_true(text.contains("1 ok, 1 warnings"))
}

///|
test "version comparison and target filter logic" {
  assert_eq(
    @Doctor.pick_highest_version_name([
      "26.1.10909125", "27.2.12479018", "25.2.9519653",
    ]),
    Some("27.2.12479018"),
  )
  assert_eq(
    @Doctor.pick_highest_version_name(["android-33", "android-35", "android-34"]),
    Some("android-35"),
  )
  assert_true(@Doctor.should_probe_category(None, "apple"))
  assert_true(@Doctor.should_probe_category(Some("android"), "core"))
  assert_true(@Doctor.should_probe_category(Some("android"), "android"))
  assert_false(@Doctor.should_probe_category(Some("android"), "apple"))
  assert_false(@Doctor.should_probe_category(Some("android"), "linux"))
  assert_true(@Doctor.should_probe_category(Some("linux-x86_64"), "linux"))
  assert_true(@Doctor.should_probe_category(Some("linux-x86_64"), "llvm"))
  assert_true(@Doctor.should_probe_category(Some("windows-x86_64"), "windows"))
  assert_true(@Doctor.should_probe_category(Some("windows-x86_64"), "llvm"))
}

///|
async test "run_doctor executes live probes and emits valid JSON" {
  let report = @Doctor.run_doctor(Some("android"))
  assert_true(report.host_os.length() > 0)
  assert_true(report.host_arch.length() > 0)
  assert_eq(report.summary_ok + report.summary_warn, report.probes.length())
  let mut saw_moon = false
  let mut saw_android_sdk = false
  let mut saw_apple = false
  for p in report.probes {
    if p.name == "moon" {
      saw_moon = true
    }
    if p.name == "android-sdk" {
      saw_android_sdk = true
    }
    if p.category == "apple" {
      saw_apple = true
    }
  }
  assert_true(saw_moon)
  assert_true(saw_android_sdk)
  assert_false(saw_apple)
  let json_out = @Doctor.format_doctor_json(report)
  assert_true(@json.valid(json_out))
}

///|
async test "run_doctor(None) probes all host categories and formats text and json" {
  let report = @Doctor.run_doctor(None)
  assert_true(report.probes.length() >= 8)
  assert_eq(report.summary_ok + report.summary_warn, report.probes.length())
  let text = @Doctor.format_doctor_text(report)
  assert_true(text.contains("mbt-xtool doctor"))
  assert_true(text.contains("[core]"))
  assert_true(text.contains("[android]"))
  assert_true(text.contains("[linux]"))
  assert_true(text.contains("[llvm]"))
  let json_out = @Doctor.format_doctor_json(report)
  assert_true(@json.valid(json_out))
}
