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
      "windows-winappsdk", "llvm-clang", "llvm-ifs", "llvm-rc", "llvm-symbolizer",
    ] {
    assert_true(ids.contains(expected_id))
  }
  let json_out = @Sdk.format_sdks_json(entries)
  assert_true(@json.valid(json_out))
  let text_out = @Sdk.format_sdks_text(entries)
  assert_true(text_out.contains("mbt-xtool sdk"))
}

///|
fn push_be_u16(out : Array[Byte], v : Int32) -> Unit {
  out.push(((v >> 8) & 0xff).to_byte())
  out.push((v & 0xff).to_byte())
}

///|
fn push_be_u32(out : Array[Byte], v : Int32) -> Unit {
  out.push(((v >> 24) & 0xff).to_byte())
  out.push(((v >> 16) & 0xff).to_byte())
  out.push(((v >> 8) & 0xff).to_byte())
  out.push((v & 0xff).to_byte())
}

///|
fn push_be_u64(out : Array[Byte], v : Int64) -> Unit {
  push_be_u32(out, (v >> 32).to_int())
  push_be_u32(out, v.to_int())
}

///|
fn push_bytes(out : Array[Byte], b : Bytes) -> Unit {
  for i in 0..<b.length() {
    out.push(b[i])
  }
}

///|
fn zlib_store_uncompressed(data : Bytes) -> Bytes {
  let out : Array[Byte] = []
  // zlib header (CM=8, CINFO=7, FCHECK=1 -> 0x7801 % 31 == 0)
  out.push(b'\x78')
  out.push(b'\x01')
  // DEFLATE final stored block
  let n = data.length()
  out.push(b'\x01')
  out.push((n & 0xff).to_byte())
  out.push(((n >> 8) & 0xff).to_byte())
  let nlen = n ^ 0xffff
  out.push((nlen & 0xff).to_byte())
  out.push(((nlen >> 8) & 0xff).to_byte())
  push_bytes(out, data)
  // Adler-32 big-endian
  let mut s1 = 1
  let mut s2 = 0
  for i in 0..<n {
    s1 = (s1 + data[i].to_int()) % 65521
    s2 = (s2 + s1) % 65521
  }
  let adler = (s2 << 16) | s1
  push_be_u32(out, adler)
  Bytes::from_array(out)
}

///|
fn octal_pad(v : Int32, width : Int32) -> String {
  let mut x = v
  let digits : Array[Char] = []
  for _ in 0..<width {
    let d = x & 7
    digits.push(Int32::unsafe_to_char('0'.to_int() + d))
    x = x >> 3
  }
  let sb = StringBuilder()
  for i = width - 1; i >= 0; i = i - 1 {
    sb.write_char(digits[i])
  }
  sb.to_string()
}

///|
fn push_cpio_odc_entry(
  out : Array[Byte],
  path : String,
  mode : Int32,
  data : Bytes,
) -> Unit {
  let name_bytes = @utf8.encode(path)
  let namesize = name_bytes.length() + 1
  let hdr = "070707" +
    octal_pad(0, 6) +
    octal_pad(1, 6) +
    octal_pad(mode, 6) +
    octal_pad(0, 6) +
    octal_pad(0, 6) +
    octal_pad(1, 6) +
    octal_pad(0, 6) +
    octal_pad(0, 11) +
    octal_pad(namesize, 6) +
    octal_pad(data.length(), 11)
  push_bytes(out, @utf8.encode(hdr))
  push_bytes(out, name_bytes)
  out.push(b'\x00')
  push_bytes(out, data)
}

///|
fn build_synthetic_xip_bytes() -> Bytes {
  let cpio : Array[Byte] = []
  push_cpio_odc_entry(
    cpio,
    "./Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk/SDKSettings.json",
    0o100644,
    @utf8.encode("{\"CanonicalName\":\"iphoneos18.0\"}"),
  )
  push_cpio_odc_entry(
    cpio,
    "./Xcode.app/Contents/MacOS/Xcode",
    0o100755,
    @utf8.encode("IDE_BINARY_SKIPPED"),
  )
  push_cpio_odc_entry(cpio, "TRAILER!!!", 0o100644, b"")
  let cpio_bytes = Bytes::from_array(cpio)

  let pbzx : Array[Byte] = []
  push_bytes(pbzx, b"pbzx")
  push_be_u64(pbzx, 0x01000000L)
  push_be_u64(pbzx, cpio_bytes.length().to_int64())
  push_be_u64(pbzx, cpio_bytes.length().to_int64())
  push_bytes(pbzx, cpio_bytes)
  let pbzx_bytes = Bytes::from_array(pbzx)

  let pbzx_len = pbzx_bytes.length()
  let toc_xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<xar><toc><file id=\"1\"><name>Content</name><type>file</type><data><length>\{pbzx_len}</length><offset>0</offset><size>\{pbzx_len}</size><encoding style=\"application/octet-stream\"/></data></file></toc></xar>"
  let toc_raw = @utf8.encode(toc_xml)
  let toc_comp = zlib_store_uncompressed(toc_raw)

  let xar : Array[Byte] = []
  push_bytes(xar, b"xar!")
  push_be_u16(xar, 28)
  push_be_u16(xar, 1)
  push_be_u64(xar, toc_comp.length().to_int64())
  push_be_u64(xar, toc_raw.length().to_int64())
  push_be_u32(xar, 1)
  push_bytes(xar, toc_comp)
  push_bytes(xar, pbzx_bytes)
  Bytes::from_array(xar)
}

///|
test "install_windows_xwin rejects unaccepted license with SdkError" {
  let err = try {
    let _ = @Sdk.install_windows_xwin(
      out_dir=Some("scratchpad/sdk_xwin_unused"),
      arch=["x86_64"],
      accept_license=false,
    )
    ""
  } catch {
    @Sdk.SdkError(msg) => msg
  }
  assert_true(err.contains("accept_license"))
}

///|
test "extract_xcode_xip extracts slim SDK from synthetic XAR+PBZX+CPIO and errors on missing xip" {
  let base = "scratchpad/sdk_xip_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let xip_path = "\{base}/Xcode_test.xip"
  @CoreFfi.fs_write_bytes(xip_path, build_synthetic_xip_bytes())

  let out_dir = "\{base}/darwin-sysroot"
  let returned = @Sdk.extract_xcode_xip(
    xip_path,
    out_dir=Some(out_dir),
    slim=true,
  )
  assert_eq(returned, out_dir)
  assert_true(
    @CoreFfi.fs_is_file(
      "\{out_dir}/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk/SDKSettings.json",
    ),
  )
  assert_false(@CoreFfi.fs_exists("\{out_dir}/Xcode.app/Contents/MacOS/Xcode"))

  let missing_err = try {
    let _ = @Sdk.extract_xcode_xip(
      "\{base}/missing.xip",
      out_dir=Some("\{base}/unused_out"),
    )
    false
  } catch {
    @Sdk.SdkError(_) => true
  }
  assert_true(missing_err)
  @CoreFfi.fs_remove_all(base)
}

///|
test "install_linux_stubs validates inputs and delegates to Pack.generate_linux_micro_stubs" {
  let base = "scratchpad/sdk_linux_stubs_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let bad_ifs = try {
    let _ = @Sdk.install_linux_stubs(
      "\{base}/mbt-linux",
      arch="x86_64",
      out_dir=Some("\{base}/stubs"),
      llvm_ifs_bin=Some("\{base}/no_such_llvm_ifs"),
    )
    false
  } catch {
    @Sdk.SdkError(msg) => msg.contains("llvm-ifs")
  }
  assert_true(bad_ifs)

  // Synthetic mbt-linux + stub script verifying delegation with explicit llvm_ifs_bin
  let pkg_dir = "\{base}/mbt-linux/generated/Demo"
  @CoreFfi.fs_mkdir_all(pkg_dir)
  @CoreFfi.fs_write_text(
    "\{pkg_dir}/link.json",
    "{\"package\":\"Demo\",\"pkg_config\":[],\"soname\":\"libdemo.so.1\"}\n",
  )
  @CoreFfi.fs_write_text(
    "\{pkg_dir}/demo.generated.c",
    "void demo_init(void);\n",
  )
  let stubs_out = "\{base}/stubs_out"
  let is_windows = @CoreFfi.fs_is_file("C:/Windows/System32/cmd.exe")
  let fake_ifs = if is_windows {
    "\{base}/fake-llvm-ifs.cmd"
  } else {
    "\{base}/fake-llvm-ifs.sh"
  }
  if is_windows {
    @CoreFfi.fs_write_text(
      fake_ifs,
      "@echo off\r\npowershell -NoProfile -Command \"[IO.File]::WriteAllBytes('\{stubs_out}/libdemo.so.1', [byte[]](0x7f,0x45,0x4c,0x46))\"\r\n",
    )
  } else {
    @CoreFfi.fs_write_text(
      fake_ifs,
      "#!/bin/sh\nfor arg in \"$@\"; do\n  case \"$arg\" in\n    --output-elf=*) printf '\\177ELF' > \"${arg#--output-elf=}\" ;;\n  esac\ndone\n",
      mode=493,
    )
  }
  let produced = @Sdk.install_linux_stubs(
    "\{base}/mbt-linux",
    arch="aarch64",
    out_dir=Some(stubs_out),
    llvm_ifs_bin=Some(fake_ifs),
  )
  assert_eq(produced, ["\{stubs_out}/libdemo.so.1"])
  assert_true(@CoreFfi.fs_is_file("\{stubs_out}/libdemo.so.1"))
  let ifs_text = @CoreFfi.fs_read_text("\{stubs_out}/libdemo.so.1.ifs")
  assert_true(ifs_text.contains("aarch64-linux-gnu"))
  assert_true(ifs_text.contains("demo_init"))
  @CoreFfi.fs_remove_all(base)
}

///|
test "install_windows_winappsdk rejects unaccepted license and installs offline msix" {
  let rej = try {
    ignore(
      @Sdk.install_windows_winappsdk(
        out_dir=Some("scratchpad/sdk_winappsdk_unused"),
        accept_license=false,
      ),
    )
    false
  } catch {
    @Sdk.SdkError(msg) => msg.contains("accept_license")
  }
  assert_true(rej)

  let base = "scratchpad/sdk_winappsdk_msix_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)
  let msix_path = "\{base}/runtime.msix"
  let appx = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<Package xmlns=\"http://schemas.microsoft.com/appx/manifest/foundation/windows10\"><Identity Name=\"Microsoft.WindowsAppRuntime.1.8\" Publisher=\"CN=Microsoft\" Version=\"8000.994.2142.0\" ProcessorArchitecture=\"x64\" /><Extensions><Extension Category=\"windows.activatableClass.inProcessServer\"><InProcessServer><Path>Microsoft.ui.xaml.dll</Path><ActivatableClass ActivatableClassId=\"Microsoft.UI.Xaml.Application\" ThreadingModel=\"Both\" /></InProcessServer></Extension></Extensions></Package>"
  let zip_spec = Json::object({
    "out_path": Json::string(msix_path),
    "entries": Json::array([
      Json::object({
        "archive_path": Json::string("AppxManifest.xml"),
        "content_utf8": Json::string(appx),
        "mode": Json::number(420.0),
      }),
      Json::object({
        "archive_path": Json::string("Microsoft.WindowsAppRuntime.dll"),
        "content_utf8": Json::string("MZ_RT"),
        "mode": Json::number(493.0),
      }),
      Json::object({
        "archive_path": Json::string("Microsoft.ui.xaml.dll"),
        "content_utf8": Json::string("MZ_XAML"),
        "mode": Json::number(493.0),
      }),
    ]),
  })
  ignore(@CoreFfi.zip_pack(zip_spec.stringify()))

  let rt_out = "\{base}/rt"
  let installed = @Sdk.install_windows_winappsdk(
    version="1.8",
    arch="x64",
    out_dir=Some(rt_out),
    accept_license=true,
    source_path=Some(msix_path),
  )
  assert_eq(installed, rt_out)
  assert_true(@CoreFfi.fs_is_file("\{rt_out}/Microsoft.WindowsAppRuntime.dll"))
  assert_true(@CoreFfi.fs_is_file("\{rt_out}/winappsdk-meta.json"))
  let meta = @CoreFfi.fs_read_text("\{rt_out}/winappsdk-meta.json")
  assert_true(meta.contains("8000.994.2142.0"))
  assert_true(meta.contains("Microsoft.UI.Xaml.Application"))
  @CoreFfi.fs_remove_all(base)
}
