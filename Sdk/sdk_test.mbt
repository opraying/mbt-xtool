///|
test "format_sdks_text and format_sdks_json" {
  let entries : Array[@Sdk.SdkEntry] = [
    {
      id: "apple-macos-sdk",
      target: "macos",
      installed: true,
      path: "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk",
      version: "15.0",
      detail: "xcrun --sdk macosx",
      install_hint: "Install Xcode",
    },
    {
      id: "windows-xwin",
      target: "windows-x86_64,windows-arm64",
      installed: false,
      path: "/home/user/.cache/mbt/sdk/xwin",
      version: "",
      detail: "optional xwin cache not populated",
      install_hint: "Run xwin splat",
    },
  ]
  let text = @Sdk.format_sdks_text(entries)
  assert_true(text.contains("mbt-xtool sdk (1/2 installed)"))
  assert_true(text.contains("[installed] apple-macos-sdk (macos) (15.0)"))
  assert_true(text.contains("[missing  ] windows-xwin"))
  assert_true(text.contains("hint: Run xwin splat"))

  let json_str = @Sdk.format_sdks_json(entries)
  assert_true(@json.valid(json_str))
  match @json.parse(json_str) {
    Object(root) => {
      assert_eq(root.get("count"), Some(Json::number(2.0)))
      assert_eq(root.get("installed"), Some(Json::number(1.0)))
      match root.get("sdks") {
        Some(Array(arr)) => {
          assert_eq(arr.length(), 2)
          match arr[0] {
            Object(item) => {
              assert_eq(item.get("id"), Some(Json::string("apple-macos-sdk")))
              assert_eq(item.get("installed"), Some(Json::boolean(true)))
              assert_eq(item.get("version"), Some(Json::string("15.0")))
            }
            _ => fail("expected SdkEntry JSON object")
          }
        }
        _ => fail("expected sdks array")
      }
    }
    _ => fail("expected root JSON object")
  }
}

///|
async test "list_sdks probes expected categories and emits valid JSON" {
  let entries = @Sdk.list_sdks()
  assert_true(entries.length() >= 10)
  let ids : Array[String] = []
  for e in entries {
    ids.push(e.id)
  }
  for
    expected_id in [
      "apple-macos-sdk", "apple-darwin-sysroot", "android-ndk", "android-build-tools",
      "android-platform", "linux-zig", "linux-stubs", "windows-xwin", "windows-zig-mingw",
      "llvm-clang", "llvm-ifs", "llvm-rc", "llvm-symbolizer",
    ] {
    assert_true(ids.contains(expected_id))
  }
  let json_out = @Sdk.format_sdks_json(entries)
  assert_true(@json.valid(json_out))
  let text_out = @Sdk.format_sdks_text(entries)
  assert_true(text_out.contains("mbt-xtool sdk"))
}
