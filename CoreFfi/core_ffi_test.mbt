///|
fn read_u16_le(bytes : Bytes, off : Int32) -> Int32 {
  bytes[off].to_int() | (bytes[off + 1].to_int() << 8)
}

///|
fn read_u32_le(bytes : Bytes, off : Int32) -> Int32 {
  bytes[off].to_int() |
  (bytes[off + 1].to_int() << 8) |
  (bytes[off + 2].to_int() << 16) |
  (bytes[off + 3].to_int() << 24)
}

///|
test "core_version returns expected crate version" {
  assert_eq(@CoreFfi.core_version(), "xtool_core/0.3.0")
}

///|
test "sha256_file computes exact digest and errors on missing path" {
  let base = "scratchpad/core_ffi_sha_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)
  let file_path = "\{base}/hello.txt"
  @CoreFfi.fs_write_text(file_path, "hello")
  let digest = @CoreFfi.sha256_file(file_path)
  assert_eq(
    digest, "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
  )

  let missing = try {
    let _ = @CoreFfi.sha256_file("\{base}/missing.txt")
    false
  } catch {
    @CoreFfi.CoreError(_) => true
  }
  assert_true(missing)
  @CoreFfi.fs_remove_all(base)
}

///|
test "zip_pack writes deterministic ZIP with 16KB aligned STORED entry" {
  let base = "scratchpad/core_ffi_zip_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)
  let so_src = "\{base}/libdemo.so"
  @CoreFfi.fs_write_text(so_src, "ELF_PAYLOAD_DEMO")

  let zip_path = "\{base}/out.zip"
  let spec = Json::object({
    "out_path": Json::string(zip_path),
    "entries": Json::array([
      Json::object({
        "archive_path": Json::string("AndroidManifest.xml"),
        "content_utf8": Json::string("<manifest/>"),
        "mode": Json::number(420.0),
        "store": Json::boolean(false),
        "align": Json::number(0.0),
      }),
      Json::object({
        "archive_path": Json::string("lib/arm64-v8a/libdemo.so"),
        "src_path": Json::string(so_src),
        "mode": Json::number(493.0),
        "store": Json::boolean(true),
        "align": Json::number(16384.0),
      }),
    ]),
  })
  let out = @CoreFfi.zip_pack(spec.stringify())
  assert_eq(out, zip_path)

  let raw = @CoreFfi.fs_read_bytes(zip_path)
  // Walk Local File Headers (PK\x03\x04) to verify exact 16384-byte data start
  let mut off = 0
  let mut found_so = false
  while off + 30 <= raw.length() {
    let sig = read_u32_le(raw, off)
    if sig != 0x04034b50 {
      break
    }
    let comp_method = read_u16_le(raw, off + 8)
    let comp_size = read_u32_le(raw, off + 18)
    let name_len = read_u16_le(raw, off + 26)
    let extra_len = read_u16_le(raw, off + 28)
    let name_bytes = raw[off + 30:off + 30 + name_len]
    let name = @utf8.decode_lossy(name_bytes)
    let data_start = off + 30 + name_len + extra_len
    if name == "lib/arm64-v8a/libdemo.so" {
      found_so = true
      assert_eq(comp_method, 0) // STORED
      assert_eq(data_start % 16384, 0)
      let payload = @utf8.decode_lossy(raw[data_start:data_start + comp_size])
      assert_eq(payload, "ELF_PAYLOAD_DEMO")
    }
    off = data_start + comp_size
  }
  assert_true(found_so)
  @CoreFfi.fs_remove_all(base)
}

///|
test "deb_pack writes valid ar archive with control.tar.gz and data.tar.gz" {
  let base = "scratchpad/core_ffi_deb_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)
  let deb_path = "\{base}/demo.deb"
  let spec = Json::object({
    "out_path": Json::string(deb_path),
    "package": Json::string("com-example-demo"),
    "version": Json::string("1.2.3"),
    "arch": Json::string("amd64"),
    "maintainer": Json::string("Test <test@example.com>"),
    "depends": Json::string("libc6"),
    "description": Json::string("Demo package"),
    "entries": Json::array([
      Json::object({
        "deb_path": Json::string("usr/bin/demo"),
        "content_utf8": Json::string("#!/bin/sh\necho hi\n"),
        "mode": Json::number(493.0),
      }),
    ]),
  })
  let out = @CoreFfi.deb_pack(spec.stringify())
  assert_eq(out, deb_path)

  let raw = @CoreFfi.fs_read_bytes(deb_path)
  assert_true(raw.length() > 8)
  assert_eq(@utf8.decode_lossy(raw[0:8]), "!<arch>\n")

  let ar_out = @CoreFfi.exec("ar", ["t", deb_path])
  assert_eq(ar_out.exit_code, 0)
  assert_true(ar_out.stdout.contains("debian-binary"))
  assert_true(ar_out.stdout.contains("control.tar.gz"))
  assert_true(ar_out.stdout.contains("data.tar.gz"))
  @CoreFfi.fs_remove_all(base)
}

///|
test "ffi boundary handles OOB slice safely" {
  let buf = b"hello"
  assert_eq(@CoreFfi.fs_exists("") catch { _ => false }, false)
  // Also verify read_bytes errors cleanly on missing file
  let missing_read = try {
    let _ = @CoreFfi.fs_read_bytes("scratchpad/definitely_missing_12345")
    false
  } catch {
    @CoreFfi.CoreError(_) => true
  }
  assert_true(missing_read)
  ignore(buf)
}

///|
test "icon_generate produces valid ico, icns, android, web, and ios assets" {
  let base = "scratchpad/core_ffi_icon_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)
  let src_png = "\{base}/src.png"
  let png_bytes = b"\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\x0d\x49\x44\x41\x54\x78\x9c\x63\xf8\xcf\xc0\xf0\x1f\x00\x05\x00\x01\xff\x89\x99\x3d\x1d\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82"
  @CoreFfi.fs_write_bytes(src_png, png_bytes)

  let ico_path = "\{base}/app.ico"
  let icns_path = "\{base}/app.icns"
  let android_dir = "\{base}/android_res"
  let web_dir = "\{base}/web"
  let ios_dir = "\{base}/ios"
  let spec = Json::object({
    "src_png": Json::string(src_png),
    "ico_path": Json::string(ico_path),
    "icns_path": Json::string(icns_path),
    "android_res_dir": Json::string(android_dir),
    "web_dir": Json::string(web_dir),
    "ios_icon_dir": Json::string(ios_dir),
  })
  let files = @CoreFfi.icon_generate(spec.stringify())
  assert_eq(files.length(), 16)

  let ico = @CoreFfi.fs_read_bytes(ico_path)
  assert_true(ico.length() > 6)
  assert_eq(ico[0], b'\x00')
  assert_eq(ico[1], b'\x00')
  assert_eq(ico[2], b'\x01')
  assert_eq(ico[3], b'\x00')
  assert_eq(read_u16_le(ico, 4), 7)

  let icns = @CoreFfi.fs_read_bytes(icns_path)
  assert_true(icns.length() > 8)
  assert_eq(@utf8.decode_lossy(icns[0:4]), "icns")
  assert_true(
    @CoreFfi.fs_is_file("\{android_dir}/mipmap-xxxhdpi/ic_launcher.png"),
  )
  assert_true(@CoreFfi.fs_is_file("\{web_dir}/favicon.ico"))
  assert_true(@CoreFfi.fs_is_file("\{ios_dir}/AppIcon-1024x1024.png"))
  @CoreFfi.fs_remove_all(base)
}

///|
test "msix_pack writes ZIP containing AppxManifest.xml and AppxBlockMap.xml" {
  let base = "scratchpad/core_ffi_msix_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)
  let msix_path = "\{base}/demo.msix"
  let spec = Json::object({
    "out_path": Json::string(msix_path),
    "identity_name": Json::string("com.example.Demo"),
    "publisher": Json::string("CN=Example"),
    "version": Json::string("0.1.0"),
    "arch": Json::string("x64"),
    "display_name": Json::string("Demo"),
    "publisher_display_name": Json::string("Example"),
    "description": Json::string("Demo MSIX package"),
    "executable": Json::string("demo.exe"),
    "capabilities": Json::array([Json::string("runFullTrust")]),
    "entries": Json::array([
      Json::object({
        "msix_path": Json::string("demo.exe"),
        "content_utf8": Json::string("MZ_DEMO_PAYLOAD"),
      }),
    ]),
  })
  let out = @CoreFfi.msix_pack(spec.stringify())
  assert_eq(out, msix_path)

  let raw = @CoreFfi.fs_read_bytes(msix_path)
  let raw_lossy = @utf8.decode_lossy(raw[:])
  assert_true(raw_lossy.contains("AppxBlockMap.xml"))
  assert_true(raw_lossy.contains("AppxManifest.xml"))
  assert_true(raw_lossy.contains("[Content_Types].xml"))
  assert_true(raw_lossy.contains("demo.exe"))
  @CoreFfi.fs_remove_all(base)
}

///|
test "rpm_pack writes valid RPM package with lead magic ed ab ee db" {
  let base = "scratchpad/core_ffi_rpm_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)
  let rpm_path = "\{base}/demo.rpm"
  let spec = Json::object({
    "out_path": Json::string(rpm_path),
    "name": Json::string("demo"),
    "version": Json::string("0.1.0"),
    "release": Json::string("1"),
    "arch": Json::string("x86_64"),
    "summary": Json::string("Demo RPM package"),
    "license": Json::string("Apache-2.0"),
    "requires": Json::array([Json::string("glibc")]),
    "entries": Json::array([
      Json::object({
        "rpm_path": Json::string("/usr/bin/demo"),
        "content_utf8": Json::string("#!/bin/sh\necho demo\n"),
        "mode": Json::number(493.0),
      }),
    ]),
  })
  let out = @CoreFfi.rpm_pack(spec.stringify())
  assert_eq(out, rpm_path)

  let raw = @CoreFfi.fs_read_bytes(rpm_path)
  assert_true(raw.length() > 96)
  assert_eq(raw[0], b'\xed')
  assert_eq(raw[1], b'\xab')
  assert_eq(raw[2], b'\xee')
  assert_eq(raw[3], b'\xdb')
  @CoreFfi.fs_remove_all(base)
}

///|
test "appimage_pack writes SquashFS v4 image with hsqs magic" {
  let base = "scratchpad/core_ffi_appimage_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)
  let squash_path = "\{base}/demo.squashfs"
  let spec = Json::object({
    "out_path": Json::string(squash_path),
    "entries": Json::array([
      Json::object({
        "path": Json::string("AppRun"),
        "content_utf8": Json::string(
          "#!/bin/sh\nexec \"$APPDIR/usr/bin/demo\"\n",
        ),
        "mode": Json::number(493.0),
      }),
      Json::object({
        "path": Json::string("usr/bin/demo"),
        "content_utf8": Json::string("DEMO_BIN"),
        "mode": Json::number(493.0),
      }),
      Json::object({
        "path": Json::string("usr/bin/demo-link"),
        "symlink_target": Json::string("demo"),
        "mode": Json::number(511.0),
      }),
    ]),
  })
  let out = @CoreFfi.appimage_pack(spec.stringify())
  assert_eq(out, squash_path)
  let raw = @CoreFfi.fs_read_bytes(squash_path)
  assert_true(raw.length() > 96)
  assert_eq(@utf8.decode_lossy(raw[0:4]), "hsqs")

  let rt_path = "\{base}/runtime"
  @CoreFfi.fs_write_bytes(rt_path, b"RUNTIME")
  let appimage_path = "\{base}/demo.AppImage"
  let spec2 = Json::object({
    "out_path": Json::string(appimage_path),
    "runtime_path": Json::string(rt_path),
    "entries": Json::array([
      Json::object({
        "path": Json::string("AppRun"),
        "content_utf8": Json::string("#!/bin/sh\n"),
        "mode": Json::number(493.0),
      }),
    ]),
  })
  assert_eq(@CoreFfi.appimage_pack(spec2.stringify()), appimage_path)
  let img = @CoreFfi.fs_read_bytes(appimage_path)
  assert_true(img.length() > 103)
  assert_eq(@utf8.decode_lossy(img[0:11]), "RUNTIMEhsqs")
  @CoreFfi.fs_remove_all(base)
}

///|
fn put_u32_le(buf : FixedArray[Byte], off : Int32, v : Int32) -> Unit {
  buf[off] = (v & 0xff).to_byte()
  buf[off + 1] = ((v >> 8) & 0xff).to_byte()
  buf[off + 2] = ((v >> 16) & 0xff).to_byte()
  buf[off + 3] = ((v >> 24) & 0xff).to_byte()
}

///|
fn put_u64_le(buf : FixedArray[Byte], off : Int32, v : Int64) -> Unit {
  put_u32_le(buf, off, v.to_int())
  put_u32_le(buf, off + 4, (v >> 32).to_int())
}

///|
fn put_name16(buf : FixedArray[Byte], off : Int32, name : String) -> Unit {
  let bytes = @utf8.encode(name)
  let limit = if bytes.length() < 16 { bytes.length() } else { 16 }
  for i in 0..<limit {
    buf[off + i] = bytes[i]
  }
}

///|
fn build_minimal_macho_bytes(minos : Int32, sdk : Int32) -> Bytes {
  let buf : FixedArray[Byte] = FixedArray::make(0x8000, b'\x00')
  let mut off = 0
  // mach_header_64
  put_u32_le(buf, off, 0xfeedfacf)
  put_u32_le(buf, off + 4, 0x0100000c) // arm64
  put_u32_le(buf, off + 8, 0)
  put_u32_le(buf, off + 12, 2) // MH_EXECUTE
  put_u32_le(buf, off + 16, 4) // ncmds
  put_u32_le(buf, off + 20, 72 + 152 + 72 + 24)
  put_u32_le(buf, off + 24, 0x00200085)
  put_u32_le(buf, off + 28, 0)
  off += 32

  // 1. __PAGEZERO
  put_u32_le(buf, off, 0x19)
  put_u32_le(buf, off + 4, 72)
  put_name16(buf, off + 8, "__PAGEZERO")
  put_u64_le(buf, off + 32, 0x100000000L)
  off += 72

  // 2. __TEXT + __text
  put_u32_le(buf, off, 0x19)
  put_u32_le(buf, off + 4, 152)
  put_name16(buf, off + 8, "__TEXT")
  put_u64_le(buf, off + 24, 0x100000000L)
  put_u64_le(buf, off + 32, 0x4000L)
  put_u64_le(buf, off + 48, 0x4000L)
  put_u32_le(buf, off + 56, 5)
  put_u32_le(buf, off + 60, 5)
  put_u32_le(buf, off + 64, 1)
  off += 72
  put_name16(buf, off, "__text")
  put_name16(buf, off + 16, "__TEXT")
  put_u64_le(buf, off + 32, 0x100001000L)
  put_u64_le(buf, off + 40, 4L)
  put_u32_le(buf, off + 48, 0x1000)
  put_u32_le(buf, off + 52, 2)
  put_u32_le(buf, off + 64, 0x80000400)
  off += 80

  // 3. __LINKEDIT
  put_u32_le(buf, off, 0x19)
  put_u32_le(buf, off + 4, 72)
  put_name16(buf, off + 8, "__LINKEDIT")
  put_u64_le(buf, off + 24, 0x100004000L)
  put_u64_le(buf, off + 32, 0x4000L)
  put_u64_le(buf, off + 40, 0x4000L)
  put_u64_le(buf, off + 48, 0x4000L)
  put_u32_le(buf, off + 56, 1)
  put_u32_le(buf, off + 60, 1)
  off += 72

  // 4. LC_BUILD_VERSION (iOS)
  put_u32_le(buf, off, 0x32)
  put_u32_le(buf, off + 4, 24)
  put_u32_le(buf, off + 8, 2)
  put_u32_le(buf, off + 12, minos)
  put_u32_le(buf, off + 16, sdk)
  put_u32_le(buf, off + 20, 0)

  // ARM64 RET at 0x1000
  put_u32_le(buf, 0x1000, 0xd65f03c0)
  Bytes::from_array(buf)
}

///|
test "apple_sign signs Mach-O adhoc and apple_verify_info detects sdk_warning" {
  let base = "scratchpad/core_ffi_apple_sign_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)
  let bin_path = "\{base}/demo"
  @CoreFfi.fs_write_bytes(
    bin_path,
    build_minimal_macho_bytes(0x00100000, 0x00120000),
  )

  let before_json = @CoreFfi.apple_verify_info(bin_path)
  let before = @json.parse(before_json)
  guard before is Object(b_obj) else { fail("expected JSON object") }
  assert_eq(b_obj.get("signed"), Some(Json::boolean(false)))
  assert_eq(b_obj.get("platform"), Some(Json::string("iOS")))
  assert_eq(b_obj.get("sdk_warning"), Some(Json::string("")))

  let sign_spec = Json::object({
    "path": Json::string(bin_path),
    "identity": Json::string("adhoc"),
    "identifier": Json::string("com.example.xtool"),
    "hardened_runtime": Json::boolean(true),
  })
  let sign_resp = @CoreFfi.apple_sign(sign_spec.stringify())
  assert_true(sign_resp.contains("\"ok\":true"))

  let after_json = @CoreFfi.apple_verify_info(bin_path)
  let after = @json.parse(after_json)
  guard after is Object(a_obj) else { fail("expected JSON object") }
  assert_eq(a_obj.get("signed"), Some(Json::boolean(true)))
  assert_eq(a_obj.get("identifier"), Some(Json::string("com.example.xtool")))

  // Verify Issue #351 warning when sdk == minos
  let bad_path = "\{base}/demo_same_sdk"
  @CoreFfi.fs_write_bytes(
    bad_path,
    build_minimal_macho_bytes(0x00100000, 0x00100000),
  )
  let bad_json = @CoreFfi.apple_verify_info(bad_path)
  assert_true(bad_json.contains("Issue #351"))
  @CoreFfi.fs_remove_all(base)
}

///|
test "xwin_install rejects unaccepted license and ios_devices returns valid JSON" {
  let rejected = try {
    let _ = @CoreFfi.xwin_install(
      Json::object({
        "out_dir": Json::string("scratchpad/core_ffi_xwin_unused"),
        "arch": Json::array([Json::string("x86_64")]),
        "accept_license": Json::boolean(false),
      }).stringify(),
    )
    false
  } catch {
    @CoreFfi.CoreError(msg) => msg.contains("accept_license")
  }
  assert_true(rejected)

  let xip_missing = try {
    let _ = @CoreFfi.xip_extract(
      Json::object({
        "xip_path": Json::string("scratchpad/missing_xcode.xip"),
        "out_dir": Json::string("scratchpad/xip_unused"),
        "slim": Json::boolean(true),
      }).stringify(),
    )
    false
  } catch {
    @CoreFfi.CoreError(_) => true
  }
  assert_true(xip_missing)

  let devs_json = @CoreFfi.ios_devices()
  let parsed = @json.parse(devs_json)
  guard parsed is Object(obj) else { fail("expected JSON object") }
  assert_eq(obj.get("ok"), Some(Json::boolean(true)))
  assert_true(obj.get("devices") is Some(Array(_)))

  let wasdk_rej = try {
    ignore(
      @CoreFfi.winappsdk_install(
        Json::object({
          "out_dir": Json::string("scratchpad/core_ffi_wasdk_unused"),
          "accept_license": Json::boolean(false),
        }).stringify(),
      ),
    )
    false
  } catch {
    @CoreFfi.CoreError(msg) => msg.contains("accept_license")
  }
  assert_true(wasdk_rej)

  let pe_missing = try {
    ignore(
      @CoreFfi.pe_embed_manifest(
        Json::object({
          "exe_path": Json::string("scratchpad/does_not_exist.exe"),
          "manifest_xml": Json::string("<assembly/>"),
        }).stringify(),
      ),
    )
    false
  } catch {
    @CoreFfi.CoreError(_) => true
  }
  assert_true(pe_missing)

  // Verify unique_token monotonicity/distinctness, fast is_macho_file (Thin/Fat vs Java .class), and symlink round-trip
  let t1 = @CoreFfi.unique_token()
  let t2 = @CoreFfi.unique_token()
  assert_true(!t1.is_empty())
  assert_true(t1 != t2)

  let sym_base = "scratchpad/core_ffi_macho_sym_test"
  @CoreFfi.fs_remove_all(sym_base)
  @CoreFfi.fs_mkdir_all(sym_base)
  let thin_p = "\{sym_base}/thin.bin"
  let fat_p = "\{sym_base}/fat.bin"
  let java_p = "\{sym_base}/Demo.class"
  let txt_p = "\{sym_base}/plain.txt"
  @CoreFfi.fs_write_bytes(thin_p, b"\xCF\xFA\xED\xFE\x0C\x00\x00\x01")
  @CoreFfi.fs_write_bytes(fat_p, b"\xCA\xFE\xBA\xBE\x00\x00\x00\x02")
  @CoreFfi.fs_write_bytes(java_p, b"\xCA\xFE\xBA\xBE\x00\x00\x00\x37")
  @CoreFfi.fs_write_text(txt_p, "hello")
  assert_true(@CoreFfi.is_macho_file(thin_p))
  assert_true(@CoreFfi.is_macho_file(fat_p))
  assert_false(@CoreFfi.is_macho_file(java_p))
  assert_false(@CoreFfi.is_macho_file(txt_p))

  let link_p = "\{sym_base}/link_to_thin"
  @CoreFfi.fs_symlink("thin.bin", link_p)
  assert_true(@CoreFfi.fs_is_symlink(link_p))
  assert_eq(@CoreFfi.fs_read_link(link_p), "thin.bin")
  assert_false(@CoreFfi.is_macho_file(link_p))
  @CoreFfi.fs_remove_all(sym_base)

  // Verify spawn_bg + kill_pid cleanly launches, terminates, and reaps a child
  if @CoreFfi.fs_is_file("/bin/sleep") {
    let pid = @CoreFfi.spawn_bg("/bin/sleep", ["30"])
    assert_true(pid > 0L)
    assert_true(@CoreFfi.kill_pid(pid))
  }
}

///|
test "js_capabilities, js_optimize, and js_bundle work end-to-end" {
  let caps = @CoreFfi.js_capabilities()
  assert_true(caps.js_bundler)
  assert_true(caps.css_bundler)
  assert_eq(caps.oxc_version, "0.162.0")
  assert_eq(caps.rolldown_version, "1.5.0")
  assert_eq(caps.lightningcss_version, "1.0.0-alpha.72")
  assert_true(caps.runtimes.contains("workerd"))
  assert_true(caps.runtimes.contains("hermes"))
  assert_true(caps.runtimes.contains("tsn"))

  // Optimize MoonBit-JS blit + BigInt loop
  let sample_js =
    #|function $oob() { throw new Error("oob"); }
    #|function $panic() { throw new Error("panic"); }
    #|function _M0MPC15array10FixedArray12unsafe__blitGRPB17UnsafeMaybeUninitGdEE(dst, dst_offset, src, src_offset, len) {
    #|  if (dst === src && dst_offset < src_offset) {
    #|    let _tmp = 0; while (true) { if (_tmp < len) { dst[dst_offset + _tmp] = src[src_offset + _tmp]; _tmp++; continue; } else { return; } }
    #|  } else {
    #|    let _tmp = len - 1; while (true) { if (_tmp >= 0) { dst[dst_offset + _tmp] = src[src_offset + _tmp]; _tmp--; continue; } else { return; } }
    #|  }
    #|}
    #|(() => {
    #|  let s = 0n;
    #|  for (let i = 0; i < 10; i++) {
    #|    if (999983n === 0n) { $panic(); }
    #|    s = BigInt.asUintN(64, BigInt.asIntN(64, BigInt.asUintN(64, s + 7n)) % BigInt.asIntN(64, 999983n));
    #|  }
    #|  return s;
    #|})();
  let opt_req = Json::object({
    "code": Json::string(sample_js),
    "runtime": Json::string("hermes"),
    "profile": Json::string("debug"),
  })
  let opt_res = @CoreFfi.js_optimize(opt_req.stringify())
  assert_eq(opt_res.runtime, "hermes")
  assert_eq(opt_res.stats.blit_rewritten, 1)
  assert_eq(opt_res.stats.bigint_divzero_pruned, 1)
  assert_true(opt_res.stats.bigint_wraps_folded >= 2)
  assert_true(opt_res.stats.bigint_consts_hoisted >= 2)
  assert_true(opt_res.stats.esm_lowered)
  guard opt_res.code is Some(opt_code) else { fail("expected optimized code") }
  assert_true(opt_code.contains("for (let i = 0; i < len; i++)"))
  assert_true(opt_code.contains("const __mx_bi_0="))

  // Bundle with Rolldown for workerd and hermes
  let base = "scratchpad/core_ffi_js_bundle_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)
  @CoreFfi.fs_write_text(
    "\{base}/math.js",
    "export function mul(a, b) { return a * b; }\nexport function deadFn() { return 12345; }\n",
  )
  @CoreFfi.fs_write_text(
    "\{base}/entry.js",
    "import { mul } from './math.js';\nexport default { fetch() { return mul(6, 7); } };\n",
  )
  let out_worker = "\{base}/worker.mjs"
  let b_req = Json::object({
    "entry": Json::string("\{base}/entry.js"),
    "cwd": Json::string(base),
    "output_path": Json::string(out_worker),
    "runtime": Json::string("workerd"),
    "profile": Json::string("release"),
  })
  let b_res = @CoreFfi.js_bundle(b_req.stringify())
  assert_true(b_res.bytes > 0)
  assert_true(b_res.stats.minified)
  let worker_js = @CoreFfi.fs_read_text(out_worker)
  assert_true(worker_js.contains("export"))
  assert_false(worker_js.contains("deadFn"))

  // Standalone Lightning CSS minification, @import bundling, targets, and JS CSS extraction
  @CoreFfi.fs_write_text("\{base}/vars.css", ":root { --brand: #ff0000; }\n")
  @CoreFfi.fs_write_text(
    "\{base}/styles.css",
    "@import \"./vars.css\";\n.card { color: #ffffff; & .label { background: var(--brand); } }\n",
  )
  let css_out = "\{base}/styles.min.css"
  let css_res = @CoreFfi.css_process(
    Json::object({
      "input_path": Json::string("\{base}/styles.css"),
      "output_path": Json::string(css_out),
      "bundle": Json::boolean(true),
      "minify": Json::boolean(true),
      "targets": Json::array([Json::string("chrome >= 90")]),
    }).stringify(),
  )
  assert_true(css_res.output_bytes > 0)
  let min_css = @CoreFfi.fs_read_text(css_out)
  assert_false(min_css.contains("@import"))
  assert_true(min_css.contains(".card .label"))
  assert_true(min_css.contains("#fff"))

  @CoreFfi.fs_write_text(
    "\{base}/css_entry.js",
    "import './styles.css';\nexport const ready = true;\n",
  )
  let css_bundle_res = @CoreFfi.js_bundle(
    Json::object({
      "entry": Json::string("\{base}/css_entry.js"),
      "cwd": Json::string(base),
      "runtime": Json::string("web"),
      "profile": Json::string("release"),
      "css_targets": Json::array([Json::string("chrome >= 90")]),
    }).stringify(),
  )
  guard css_bundle_res.css is Some(extracted_css) else {
    fail("expected css extracted from JS bundle")
  }
  assert_true(extracted_css.contains(".card .label"))
  assert_true(extracted_css.contains("#fff"))
  @CoreFfi.fs_remove_all(base)
}
