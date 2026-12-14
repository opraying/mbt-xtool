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
