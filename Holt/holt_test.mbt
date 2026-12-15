///|
fn inspect_error_label(
  data : Bytes,
  require_page_aligned~ : Bool = true,
) -> String {
  ignore(@Holt.inspect_trailer_bytes(data, require_page_aligned~)) catch {
    err => return "\{err}"
  }
  "ok"
}

///|
test "HOLTHBC1 pack_trailer_bytes and inspect_trailer_bytes parity and errors" {
  let runner = b"ELF_RUNNER_STUB"
  let manifest = b"{\"schemaVersion\":1}\n"
  let hbc = b"\xC6\x1F\xBC\x03\xC1\x03\x19\x1F\x64\x00\x00\x00HBC_PAYLOAD"
  let packed = @Holt.pack_trailer_bytes(runner~, manifest_json=manifest, hbc~)
  let (footer, got_man, got_hbc) = @Holt.inspect_trailer_bytes(packed)
  assert_eq(footer.version, @Holt.holt_trailer_version)
  assert_eq(footer.manifest_offset, runner.length().to_uint64())
  assert_eq(footer.manifest_size, manifest.length().to_uint64())
  assert_eq(footer.hbc_offset % @Holt.holt_hbc_page_size.to_uint64(), 0UL)
  assert_eq(footer.hbc_size, hbc.length().to_uint64())
  assert_eq(got_man, manifest)
  assert_eq(got_hbc, hbc)

  // InvalidSize (< 48 bytes)
  assert_true(inspect_error_label(b"SHORT").contains("must be 48 bytes"))

  // InvalidMagic
  let bad_magic = Bytes::make(64, b'\x00')
  assert_true(inspect_error_label(bad_magic).contains("missing HOLTHBC1 magic"))

  // UnsupportedVersion (version = 2)
  let bad_ver_buf : Array[Byte] = []
  for _ in 0..<16 {
    bad_ver_buf.push(b'\x00')
  }
  for b in b"HOLTHBC1" {
    bad_ver_buf.push(b)
  }
  let write_u64 = fn(arr : Array[Byte], v : UInt64) {
    for i = 0; i < 8; i = i + 1 {
      arr.push(((v >> (i * 8)) & 0xFFUL).to_byte())
    }
  }
  write_u64(bad_ver_buf, 2UL)
  write_u64(bad_ver_buf, 0UL)
  write_u64(bad_ver_buf, 0UL)
  write_u64(bad_ver_buf, 0UL)
  write_u64(bad_ver_buf, 0UL)
  assert_true(
    inspect_error_label(Bytes::from_array(bad_ver_buf)).contains(
      "unsupported HOLTHBC1 version",
    ),
  )

  // OverlappingSlices
  let overlap_buf : Array[Byte] = []
  for _ in 0..<16448 {
    overlap_buf.push(b'\x00')
  }
  for b in b"HOLTHBC1" {
    overlap_buf.push(b)
  }
  write_u64(overlap_buf, 1UL)
  write_u64(overlap_buf, 16380UL)
  write_u64(overlap_buf, 16UL)
  write_u64(overlap_buf, 16384UL)
  write_u64(overlap_buf, 8UL)
  assert_true(
    inspect_error_label(Bytes::from_array(overlap_buf)).contains(
      "manifest and hbc slices overlap",
    ),
  )

  // UnalignedHbc: construct valid footer with hbc_offset = 100 (non-16KiB)
  let unaligned_buf : Array[Byte] = []
  for _ in 0..<256 {
    unaligned_buf.push(b'\xAA')
  }
  for b in b"HOLTHBC1" {
    unaligned_buf.push(b)
  }
  write_u64(unaligned_buf, 1UL) // version
  write_u64(unaligned_buf, 10UL) // manifest_offset
  write_u64(unaligned_buf, 20UL) // manifest_size
  write_u64(unaligned_buf, 100UL) // hbc_offset (unaligned)
  write_u64(unaligned_buf, 32UL) // hbc_size
  let unaligned_bytes = Bytes::from_array(unaligned_buf)
  assert_true(
    inspect_error_label(unaligned_bytes).contains("not 16 KiB page-aligned"),
  )
  // Passes when require_page_aligned=false
  let (unaligned_footer, _, _) = @Holt.inspect_trailer_bytes(
    unaligned_bytes,
    require_page_aligned=false,
  )
  assert_eq(unaligned_footer.hbc_offset, 100UL)

  // SliceOutOfBounds: hbc_offset + hbc_size > body_end
  let oob_buf : Array[Byte] = []
  for _ in 0..<64 {
    oob_buf.push(b'\x00')
  }
  for b in b"HOLTHBC1" {
    oob_buf.push(b)
  }
  write_u64(oob_buf, 1UL)
  write_u64(oob_buf, 0UL)
  write_u64(oob_buf, 8UL)
  write_u64(oob_buf, 0UL)
  write_u64(oob_buf, 9999UL)
  assert_true(
    inspect_error_label(Bytes::from_array(oob_buf)).contains(
      "hbc slice out of bounds",
    ),
  )
}

///|
fn write_u32_le_buf(buf : FixedArray[Byte], off : Int32, v : UInt32) -> Unit {
  buf[off] = (v & 0xFFU).to_byte()
  buf[off + 1] = ((v >> 8) & 0xFFU).to_byte()
  buf[off + 2] = ((v >> 16) & 0xFFU).to_byte()
  buf[off + 3] = ((v >> 24) & 0xFFU).to_byte()
}

///|
fn write_u64_le_buf(buf : FixedArray[Byte], off : Int32, v : UInt64) -> Unit {
  write_u32_le_buf(buf, off, (v & 0xFFFFFFFFUL).to_uint())
  write_u32_le_buf(buf, off + 4, ((v >> 32) & 0xFFFFFFFFUL).to_uint())
}

///|
fn write_ascii_buf(buf : FixedArray[Byte], off : Int32, s : String) -> Unit {
  for i = 0; i < s.length(); i = i + 1 {
    buf[off + i] = s[i].to_byte()
  }
}

///|
/// Builds a minimal 16KB page-aligned arm64 Mach-O executable for cross-host testing.
fn build_minimal_macho_stub() -> Bytes {
  let size = 16384
  let buf : FixedArray[Byte] = FixedArray::make(size, b'\x00')
  write_u32_le_buf(buf, 0, 0xFEEDFACFU)
  write_u32_le_buf(buf, 4, 0x0100000CU) // CPU_TYPE_ARM64
  write_u32_le_buf(buf, 12, 2U) // MH_EXECUTE
  write_u32_le_buf(buf, 16, 4U) // ncmds (__PAGEZERO, __TEXT, __LINKEDIT, LC_BUILD_VERSION)
  write_u32_le_buf(buf, 20, 320U) // sizeofcmds (72 + 152 + 72 + 24)
  write_u32_le_buf(buf, 24, 0x00200085U)
  // __PAGEZERO (off 32, size 72)
  write_u32_le_buf(buf, 32, 0x19U)
  write_u32_le_buf(buf, 36, 72U)
  write_ascii_buf(buf, 40, "__PAGEZERO")
  write_u64_le_buf(buf, 64, 0x100000000UL)
  // __TEXT (off 104, size 152 = 72 + 80)
  write_u32_le_buf(buf, 104, 0x19U)
  write_u32_le_buf(buf, 108, 152U)
  write_ascii_buf(buf, 112, "__TEXT")
  write_u64_le_buf(buf, 128, 0x100000000UL)
  write_u64_le_buf(buf, 136, 0x4000UL)
  write_u64_le_buf(buf, 152, 0x4000UL)
  write_u32_le_buf(buf, 160, 5U)
  write_u32_le_buf(buf, 164, 5U)
  write_u32_le_buf(buf, 168, 1U) // nsects = 1
  // section_64 __text (off 176, size 80)
  write_ascii_buf(buf, 176, "__text")
  write_ascii_buf(buf, 192, "__TEXT")
  write_u64_le_buf(buf, 208, 0x100001000UL)
  write_u64_le_buf(buf, 216, 4UL)
  write_u32_le_buf(buf, 224, 0x1000U)
  write_u32_le_buf(buf, 228, 2U)
  write_u32_le_buf(buf, 240, 0x80000400U)
  // __LINKEDIT (off 256, size 72)
  write_u32_le_buf(buf, 256, 0x19U)
  write_u32_le_buf(buf, 260, 72U)
  write_ascii_buf(buf, 264, "__LINKEDIT")
  write_u64_le_buf(buf, 280, 0x100004000UL)
  write_u64_le_buf(buf, 288, 0x4000UL)
  write_u64_le_buf(buf, 296, 0x4000UL)
  write_u32_le_buf(buf, 312, 1U)
  write_u32_le_buf(buf, 316, 1U)
  // LC_BUILD_VERSION (off 328, size 24)
  write_u32_le_buf(buf, 328, 0x32U)
  write_u32_le_buf(buf, 332, 24U)
  write_u32_le_buf(buf, 336, 1U)
  write_u32_le_buf(buf, 340, 0x000D0000U)
  write_u32_le_buf(buf, 344, 0x000E0000U)
  // ARM64 ret at 0x1000
  write_u32_le_buf(buf, 0x1000, 0xD65F03C0U)
  Bytes::from_array(buf)
}

///|
test "inject_shell macos signs bundle, hashes addons, and passes apple-codesign and codesign verify" {
  let base = "scratchpad/holt_inject_macos_signed_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let shell_bin = "\{base}/holt-shell"
  if @CoreFfi.fs_is_file("/usr/bin/codesign") {
    let c_src = "\{base}/shell.c"
    @CoreFfi.fs_write_text(c_src, "int main(void) { return 0; }\n")
    let cc_res = @CoreFfi.exec("cc", [c_src, "-o", shell_bin])
    assert_eq(cc_res.exit_code, 0)
  } else {
    @CoreFfi.fs_write_bytes(shell_bin, build_minimal_macho_stub())
  }

  let jsbundle_path = "\{base}/app.jsbundle"
  @CoreFfi.fs_write_bytes(
    jsbundle_path, b"\xC6\x1F\xBC\x03\xC1\x03\x19\x1F\x64\x00\x00\x00DUMMY_HBC_BUNDLE",
  )

  let hbc_map_path = "\{base}/app.hbc.map"
  @CoreFfi.fs_write_text(hbc_map_path, "{\"version\":3,\"mappings\":\"\"}\n")

  let addon_path = "\{base}/native_addon.node"
  @CoreFfi.fs_write_bytes(addon_path, b"DUMMY_NODE_ADDON_BINARY_1234")
  let expected_addon_sha = @CoreFfi.sha256_file(addon_path)

  let out_dir = "\{base}/dist"
  let spec = @Holt.ShellInjectSpec::new(
    shell_binary=shell_bin,
    target="macos",
    app_name="HoltDemo",
    slug="holt-demo",
    bundle_id="dev.opraying.holtdemo",
    version="1.2.3",
    boot_json="{\"schemaVersion\":1,\"title\":\"Holt Demo\"}",
    jsbundle_path=Some(jsbundle_path),
    hbc_map_path=Some(hbc_map_path),
    embed_trailer=false,
    addon_files=[(addon_path, "native_addon.node")],
    out_dir~,
    skip_codesign=false,
  )

  let res = @Holt.inject_shell(spec)
  assert_eq(res.format, "macos-app")
  assert_eq(res.artifact_path, "\{out_dir}/HoltDemo.app")
  assert_false(res.trailer_embedded)
  assert_eq(
    res.addon_sha256s.get("native_addon.node"),
    Some(expected_addon_sha),
  )
  assert_eq(res.sha256.length(), 64)
  assert_true(res.to_json().contains("native_addon.node"))

  // Verify staged resources inside .app
  let res_dir = "\{res.artifact_path}/Contents/Resources"
  assert_true(@CoreFfi.fs_is_file("\{res_dir}/boot.json"))
  assert_true(@CoreFfi.fs_is_file("\{res_dir}/app.jsbundle"))
  assert_true(@CoreFfi.fs_is_file("\{res_dir}/app.hbc.map"))
  assert_true(@CoreFfi.fs_is_file("\{res_dir}/addons/native_addon.node"))
  let boot_text = @CoreFfi.fs_read_text("\{res_dir}/boot.json")
  assert_true(boot_text.contains(expected_addon_sha))

  // Verify signature via pure-Rust @Sign.verify_apple and macOS /usr/bin/codesign
  let verify_report = @Sign.verify_apple(res.artifact_path)
  assert_true(verify_report.signed)
  assert_eq(verify_report.identifier, "dev.opraying.holtdemo")

  if @CoreFfi.fs_is_file("/usr/bin/codesign") {
    let cs = @CoreFfi.exec("/usr/bin/codesign", [
      "--verify",
      "--verbose=2",
      res.artifact_path,
    ])
    assert_eq(cs.exit_code, 0)
  }

  // Verify fail-closed rejection when both embed_trailer=true and skip_codesign=false on macOS
  let conflict_spec = @Holt.ShellInjectSpec::new(
    shell_binary=shell_bin,
    target="macos",
    app_name="HoltDemoConflict",
    slug="holt-demo-conflict",
    bundle_id="dev.opraying.holtdemo",
    boot_json="{\"schemaVersion\":1}",
    jsbundle_path=Some(jsbundle_path),
    embed_trailer=true,
    out_dir~,
    skip_codesign=false,
  )
  let conflict_msg = try {
    ignore(@Holt.inject_shell(conflict_spec))
    "ok"
  } catch {
    err => "\{err}"
  }
  assert_true(conflict_msg.contains("HOLTHBC1 EOF trailer"))

  @CoreFfi.fs_remove_all(base)
}

///|
test "inject_shell macos with skip_codesign=true embeds 16KB-aligned HOLTHBC1 trailer and linux/windows succeed" {
  let base = "scratchpad/holt_inject_trailer_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let shell_bin = "\{base}/holt-shell"
  if @CoreFfi.fs_is_file("/usr/bin/codesign") {
    let c_src = "\{base}/shell.c"
    @CoreFfi.fs_write_text(c_src, "int main(void) { return 0; }\n")
    let cc_res = @CoreFfi.exec("cc", [c_src, "-o", shell_bin])
    assert_eq(cc_res.exit_code, 0)
  } else {
    @CoreFfi.fs_write_bytes(shell_bin, build_minimal_macho_stub())
  }

  let jsbundle_path = "\{base}/app.jsbundle"
  @CoreFfi.fs_write_bytes(
    jsbundle_path, b"\xC6\x1F\xBC\x03\xC1\x03\x19\x1F\x64\x00\x00\x00DUMMY_HBC_BUNDLE",
  )
  let addon_path = "\{base}/native_addon.node"
  @CoreFfi.fs_write_bytes(addon_path, b"ADDON_BYTES")
  let expected_addon_sha = @CoreFfi.sha256_file(addon_path)

  // macOS with embed_trailer=true and skip_codesign=true
  let mac_res = @Holt.inject_shell(
    @Holt.ShellInjectSpec::new(
      shell_binary=shell_bin,
      target="macos",
      app_name="HoltTrailerMac",
      slug="holt-trailer-mac",
      bundle_id="dev.opraying.holttrailer",
      boot_json="{\"schemaVersion\":1}",
      jsbundle_path=Some(jsbundle_path),
      embed_trailer=true,
      addon_files=[(addon_path, "native_addon.node")],
      out_dir="\{base}/mac",
      skip_codesign=true,
    ),
  )
  assert_true(mac_res.trailer_embedded)
  assert_eq(
    mac_res.addon_sha256s.get("native_addon.node"),
    Some(expected_addon_sha),
  )
  let mac_exe = "\{mac_res.artifact_path}/Contents/MacOS/holt-trailer-mac"
  let footer = @Holt.inspect_trailer_file(mac_exe, require_page_aligned=true)
  assert_eq(footer.hbc_offset % 16384UL, 0UL)

  // Linux tar.gz with embed_trailer=true
  let linux_stub = "\{base}/linux-elf-stub"
  @CoreFfi.fs_write_bytes(linux_stub, b"\x7fELF_LINUX_RUNNER")
  let linux_res = @Holt.inject_shell(
    @Holt.ShellInjectSpec::new(
      shell_binary=linux_stub,
      target="linux",
      app_name="HoltLinux",
      slug="holt-linux",
      bundle_id="dev.opraying.holtlinux",
      boot_json="{\"schemaVersion\":1}",
      jsbundle_path=Some(jsbundle_path),
      embed_trailer=true,
      addon_files=[(addon_path, "native_addon.node")],
      out_dir="\{base}/linux",
      format="targz",
    ),
  )
  assert_eq(linux_res.format, "linux-targz")
  assert_true(linux_res.trailer_embedded)
  assert_true(@CoreFfi.fs_is_file(linux_res.artifact_path))

  // Windows zip with embed_trailer=true
  let win_stub = "\{base}/win-pe-stub.exe"
  @CoreFfi.fs_write_bytes(win_stub, b"MZ_WIN_RUNNER")
  let win_res = @Holt.inject_shell(
    @Holt.ShellInjectSpec::new(
      shell_binary=win_stub,
      target="windows",
      app_name="HoltWin",
      slug="holt-win",
      bundle_id="dev.opraying.holtwin",
      boot_json="{\"schemaVersion\":1}",
      jsbundle_path=Some(jsbundle_path),
      embed_trailer=true,
      addon_files=[(addon_path, "native_addon.node")],
      out_dir="\{base}/win",
      format="zip",
    ),
  )
  assert_eq(win_res.format, "windows-zip")
  assert_true(win_res.trailer_embedded)
  assert_true(@CoreFfi.fs_is_file(win_res.artifact_path))

  @CoreFfi.fs_remove_all(base)
}

///|
fn holt_test_pe64_stub() -> Bytes {
  let buf : FixedArray[Byte] = FixedArray::make(0x400, b'\x00')
  buf[0] = b'M'
  buf[1] = b'Z'
  buf[60] = b'\x80'
  buf[0x80] = b'P'
  buf[0x81] = b'E'
  let coff = 0x84
  buf[coff] = b'\x64'
  buf[coff + 1] = b'\x86'
  buf[coff + 2] = b'\x01'
  buf[coff + 16] = b'\xf0'
  buf[coff + 18] = b'\x22'
  let opt = coff + 20
  buf[opt] = b'\x0b'
  buf[opt + 1] = b'\x02'
  buf[opt + 16 + 1] = b'\x10'
  buf[opt + 32 + 1] = b'\x10'
  buf[opt + 36 + 1] = b'\x02'
  buf[opt + 56 + 1] = b'\x20'
  buf[opt + 60 + 1] = b'\x02'
  buf[opt + 68] = b'\x03'
  buf[opt + 108] = b'\x10'
  let sec0 = opt + 0xF0
  buf[sec0] = b'.'
  buf[sec0 + 1] = b't'
  buf[sec0 + 2] = b'e'
  buf[sec0 + 3] = b'x'
  buf[sec0 + 4] = b't'
  buf[sec0 + 8 + 1] = b'\x02'
  buf[sec0 + 12 + 1] = b'\x10'
  buf[sec0 + 16 + 1] = b'\x02'
  buf[sec0 + 20 + 1] = b'\x02'
  buf[sec0 + 36] = b'\x20'
  buf[sec0 + 39] = b'\x60'
  buf[0x200] = b'\xc3'
  Bytes::from_array(buf)
}

///|
fn bytes_has_ascii(haystack : Bytes, needle : String) -> Bool {
  let nlen = needle.length()
  if nlen == 0 || haystack.length() < nlen {
    return false
  }
  for i = 0; i <= haystack.length() - nlen; i = i + 1 {
    let mut matched = true
    for j = 0; j < nlen; j = j + 1 {
      if haystack[i + j].to_int() != needle[j].to_int() {
        matched = false
        break
      }
    }
    if matched {
      return true
    }
  }
  false
}

///|
test "inject_shell windows with both embed_trailer=true and self-contained winappsdk preserves HOLTHBC1 and RT_MANIFEST" {
  let base = "scratchpad/holt_winui_trailer_test"
  @CoreFfi.fs_remove_all(base)
  let rt = "\{base}/rt"
  @CoreFfi.fs_mkdir_all(rt)
  let appx = "<?xml version=\"1.0\" encoding=\"utf-8\"?><Package xmlns=\"http://schemas.microsoft.com/appx/manifest/foundation/windows10\"><Identity Name=\"Microsoft.WindowsAppRuntime.1.8\" Publisher=\"CN=Microsoft\" Version=\"8000.994.2142.0\" ProcessorArchitecture=\"x64\" /><Extensions><Extension Category=\"windows.activatableClass.inProcessServer\"><InProcessServer><Path>Microsoft.ui.xaml.dll</Path><ActivatableClass ActivatableClassId=\"Microsoft.UI.Xaml.Application\" ThreadingModel=\"Both\" /></InProcessServer></Extension></Extensions></Package>"
  @CoreFfi.fs_write_text("\{rt}/AppxManifest.xml", appx)
  @CoreFfi.fs_write_bytes("\{rt}/Microsoft.WindowsAppRuntime.dll", b"MZ_RT")
  @CoreFfi.fs_write_bytes("\{rt}/Microsoft.ui.xaml.dll", b"MZ_XAML")
  @CoreFfi.fs_write_bytes("\{rt}/resources.pri", b"PRI")

  let pe_stub = "\{base}/shell.exe"
  @CoreFfi.fs_write_bytes(pe_stub, holt_test_pe64_stub())
  let hbc_path = "\{base}/app.hbc"
  @CoreFfi.fs_write_bytes(hbc_path, b"HBC_TEST_PAYLOAD_FOR_WINUI")

  let res = @Holt.inject_shell(
    @Holt.ShellInjectSpec::new(
      shell_binary=pe_stub,
      target="windows",
      app_name="HoltWinUI",
      slug="holt-winui",
      bundle_id="dev.opraying.holtwinui",
      boot_json="{\"schemaVersion\":1}",
      jsbundle_path=Some(hbc_path),
      embed_trailer=true,
      out_dir="\{base}/out",
      format="zip",
      winappsdk_root=Some(rt),
      winappsdk_mode="self-contained",
      winappsdk_profile="ui",
    ),
  )
  assert_true(res.trailer_embedded)
  let unpacked = "\{base}/unpacked"
  @CoreFfi.fs_extract_zip(res.artifact_path, unpacked)
  let packed_exe = "\{unpacked}/holt-winui.exe"
  assert_true(@CoreFfi.fs_is_file(packed_exe))

  let exe_bytes = @CoreFfi.fs_read_bytes(packed_exe)
  let (_, got_manifest, got_hbc) = @Holt.inspect_trailer_bytes(
    exe_bytes,
    require_page_aligned=true,
  )
  assert_true(@utf8.decode_lossy(got_manifest[:]).contains("schemaVersion"))
  assert_eq(got_hbc, b"HBC_TEST_PAYLOAD_FOR_WINUI")

  assert_true(bytes_has_ascii(exe_bytes, "Microsoft.UI.Xaml.Application"))

  // Verify Holt full triple target parsing (linux-arm64 -> arm64 .deb filename)
  let lin_shell = "\{base}/holt-linux-arm64"
  @CoreFfi.fs_write_bytes(lin_shell, b"\x7fELF_LINUX_ARM64")
  let lin_res = @Holt.inject_shell(
    @Holt.ShellInjectSpec::new(
      shell_binary=lin_shell,
      target="linux-arm64",
      app_name="HoltArm",
      slug="holt-arm",
      bundle_id="dev.opraying.holtarm",
      boot_json="{\"schemaVersion\":1}",
      out_dir="\{base}/lin_arm64_out",
      format="deb",
    ),
  )
  assert_true(lin_res.artifact_path.has_suffix("_arm64.deb"))
  @CoreFfi.fs_remove_all(base)
}
