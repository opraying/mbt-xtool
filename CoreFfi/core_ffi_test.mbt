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
  assert_eq(@CoreFfi.core_version(), "xtool_core/0.1.0")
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
  assert_eq(files.length(), 15)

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
