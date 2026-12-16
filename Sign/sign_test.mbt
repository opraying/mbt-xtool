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
  put_u32_le(buf, off, 0xfeedfacf)
  put_u32_le(buf, off + 4, 0x0100000c)
  put_u32_le(buf, off + 8, 0)
  put_u32_le(buf, off + 12, 2)
  put_u32_le(buf, off + 16, 4)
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
test "sign_apple and verify_apple sign Mach-O and pass codesign --verify" {
  let base = "scratchpad/sign_apple_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  // Prefer compiling a real host Mach-O binary so Apple's /usr/bin/codesign accepts it;
  // fall back to minimal Mach-O bytes if a C compiler is unavailable.
  let bin_path = "\{base}/demo_bin"
  if @CoreFfi.fs_is_file("/usr/bin/codesign") {
    let c_path = "\{base}/demo.c"
    @CoreFfi.fs_write_text(c_path, "int main(void) { return 0; }\n")
    let cc_res = @CoreFfi.exec("cc", ["-o", bin_path, c_path])
    assert_eq(cc_res.exit_code, 0)
    // Strip any linker-applied adhoc signature so verify_apple initially sees unsigned
    let _ = @CoreFfi.exec("/usr/bin/codesign", ["--remove-signature", bin_path])
  } else {
    @CoreFfi.fs_write_bytes(
      bin_path,
      build_minimal_macho_bytes(0x00100000, 0x00120000),
    )
  }

  let before = @Sign.verify_apple(bin_path)
  assert_false(before.signed)

  let ent_path = "\{base}/entitlements.plist"
  @CoreFfi.fs_write_text(
    ent_path, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\"><dict><key>get-task-allow</key><true/></dict></plist>\n",
  )

  let spec = @Sign.AppleSignSpec::new(
    bin_path,
    entitlements_path=Some(ent_path),
    identifier=Some("com.example.sign_test"),
    hardened_runtime=true,
  )
  let signed_path = @Sign.sign_apple(spec)
  assert_eq(signed_path, bin_path)

  let after = @Sign.verify_apple(bin_path)
  assert_true(after.signed)
  assert_eq(after.identifier, "com.example.sign_test")
  assert_true(after.has_der_entitlements)

  if @CoreFfi.fs_is_file("/usr/bin/codesign") {
    let cs = @CoreFfi.exec("/usr/bin/codesign", [
      "--verify", "--verbose=2", bin_path,
    ])
    assert_eq(cs.exit_code, 0)
  }

  // Also test Issue #351 sdk == minos detection on minimal Mach-O
  let bad_sdk_path = "\{base}/bad_sdk"
  @CoreFfi.fs_write_bytes(
    bad_sdk_path,
    build_minimal_macho_bytes(0x00100000, 0x00100000),
  )
  let bad_report = @Sign.verify_apple(bad_sdk_path)
  assert_true(bad_report.sdk_warning.contains("Issue #351"))

  @CoreFfi.fs_remove_all(base)
}

///|
test "sign_apple and sign_android_apk reject missing inputs with SignError" {
  let apple_err = try {
    let _ = @Sign.sign_apple(
      @Sign.AppleSignSpec::new("scratchpad/definitely_missing_macho"),
    )
    false
  } catch {
    @Sign.SignError(_) => true
  }
  assert_true(apple_err)

  let apk_err = try {
    let _ = @Sign.sign_android_apk(
      apk_path="scratchpad/missing.apk",
      keystore_path="scratchpad/missing.jks",
      keystore_pass="android",
      key_alias="androiddebugkey",
      key_pass="android",
      apksigner_path=Some("scratchpad/missing_apksigner"),
    )
    false
  } catch {
    @Sign.SignError(_) => true
  }
  assert_true(apk_err)
}

///|
test "sign_linux_package validates missing artifact and LinuxSignSpec defaults" {
  let spec = @Sign.LinuxSignSpec::new(
    "scratchpad/missing.deb",
    gpg_key=Some("0x1234ABCD"),
    detached=true,
  )
  assert_eq(spec.gpg_key, Some("0x1234ABCD"))
  assert_eq(spec.detached, true)
  let err_hit = try {
    let _ = @Sign.sign_linux_package(spec)
    false
  } catch {
    @Sign.SignError(_) => true
  }
  assert_true(err_hit)
}

///|
test "sign_windows custom sign_command safely handles spaces and shell metacharacters without injection" {
  if !@CoreFfi.fs_is_file("/bin/sh") {
    return
  }
  let base = "scratchpad/sign_win_cmd_injection_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)
  let evil_path = "\{base}/my app $(touch \{base}/PWNED).exe"
  let out_capture = "\{base}/captured_arg.txt"
  @CoreFfi.fs_write_bytes(evil_path, b"MZ_DUMMY")
  let spec = @Sign.WindowsSignSpec::new(
    evil_path,
    sign_command=Some("printf '%s' %1 > '\{out_capture}'"),
  )
  let signed = @Sign.sign_windows(spec)
  assert_eq(signed, evil_path)
  assert_false(@CoreFfi.fs_is_file("\{base}/PWNED"))
  assert_eq(@CoreFfi.fs_read_text(out_capture), evil_path)

  // Also test single-quoted '%1' and repeated %1 in sign_command
  let out_capture2 = "\{base}/captured_arg2.txt"
  let spec2 = @Sign.WindowsSignSpec::new(
    evil_path,
    sign_command=Some("printf '%s|%s' '%1' \"%1\" > '\{out_capture2}'"),
  )
  ignore(@Sign.sign_windows(spec2))
  assert_eq(@CoreFfi.fs_read_text(out_capture2), "\{evil_path}|\{evil_path}")

  // Verify discover_apple_auth_key_p8 rejects traversal key IDs and finds ./private_keys/AuthKey_<id>.p8
  assert_eq(@Sign.discover_apple_auth_key_p8("../evil"), None)
  let p8_dir = "private_keys"
  let test_kid = "MXTESTKEY99"
  let p8_path = "\{p8_dir}/AuthKey_\{test_kid}.p8"
  let dir_existed = @CoreFfi.fs_is_dir(p8_dir) catch { _ => false }
  @CoreFfi.fs_mkdir_all(p8_dir)
  @CoreFfi.fs_write_text(
    p8_path,
    "-----BEGIN PRIVATE KEY-----\nDUMMY\n",
    mode=384,
  )
  assert_eq(@Sign.discover_apple_auth_key_p8(test_kid), Some(p8_path))
  let _ = @CoreFfi.fs_remove_all(p8_path) catch { _ => () }
  if !dir_existed {
    let _ = @CoreFfi.fs_remove_all(p8_dir) catch { _ => () }
  }

  @CoreFfi.fs_remove_all(base)
}

///|
test "AppleSignSpec::new falls back to MX_APPLE_P12 and MX_APPLE_P12_PASSWORD" {
  let prev_p12 = @env.get_env_var("MX_APPLE_P12")
  let prev_pass = @env.get_env_var("MX_APPLE_P12_PASSWORD")
  @env.set_env_var("MX_APPLE_P12", "/tmp/test-cert.p12")
  @env.set_env_var("MX_APPLE_P12_PASSWORD", "secret-pw")
  let spec = @Sign.AppleSignSpec::new("Demo.app", identity="Developer ID")
  assert_eq(spec.p12_path, Some("/tmp/test-cert.p12"))
  assert_eq(spec.p12_password, Some("secret-pw"))
  let adhoc_spec = @Sign.AppleSignSpec::new("Demo.app", identity="adhoc")
  assert_eq(adhoc_spec.p12_path, None)
  let empty_pass_spec = @Sign.AppleSignSpec::new(
    "Demo.app",
    identity="Developer ID",
    p12_path=Some("cert.p12"),
    p12_password=Some(""),
  )
  assert_eq(empty_pass_spec.p12_password, Some(""))
  let pem_spec = @Sign.AppleSignSpec::new(
    "Demo.app",
    cert_pem_path=Some("cert.pem"),
    key_pem_path=Some("key.pem"),
  )
  assert_eq(pem_spec.p12_path, None)
  match prev_p12 {
    Some(v) => @env.set_env_var("MX_APPLE_P12", v)
    None => @env.unset_env_var("MX_APPLE_P12")
  }
  match prev_pass {
    Some(v) => @env.set_env_var("MX_APPLE_P12_PASSWORD", v)
    None => @env.unset_env_var("MX_APPLE_P12_PASSWORD")
  }
}
