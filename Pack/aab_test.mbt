///|
test "encode_bundle_config_pb emits bundletool 1.18.1, 16KB native alignment, and uncompressed globs" {
  let minimal = @Pack.encode_bundle_config_pb()
  // Field 1 (Bundletool, 10 bytes): [0x0A, 0x08, 0x12, 0x06, '1','.','1','8','.','1']
  // Field 2 (Optimizations -> UncompressNativeLibraries { enabled: true, alignment: PAGE_ALIGNMENT_16K(2) }, 8 bytes):
  //   [0x12, 0x06, 0x12, 0x04, 0x08, 0x01, 0x10, 0x02]
  assert_eq(minimal.length(), 18)
  assert_eq(minimal[0], b'\x0A')
  assert_eq(minimal[1], b'\x08')
  assert_eq(minimal[2], b'\x12')
  assert_eq(minimal[3], b'\x06')
  assert_eq(minimal[4], b'1')
  assert_eq(minimal[9], b'1')
  assert_eq(minimal[10], b'\x12') // field 2 (Optimizations)
  assert_eq(minimal[11], b'\x06')
  assert_eq(minimal[12], b'\x12') // field 2 (UncompressNativeLibraries)
  assert_eq(minimal[13], b'\x04')
  assert_eq(minimal[14], b'\x08') // enabled = true
  assert_eq(minimal[15], b'\x01')
  assert_eq(minimal[16], b'\x10') // alignment = PAGE_ALIGNMENT_16K (2)
  assert_eq(minimal[17], b'\x02')

  let with_glob = @Pack.encode_bundle_config_pb(uncompressed_globs=["**/*.so"])
  assert_true(with_glob.length() > minimal.length())
  assert_eq(with_glob[18], b'\x1A') // field 3 (Compression), wire type 2
}

///|
test "encode_native_pb encodes arm64-v8a and x86_64 and rejects unknown ABI" {
  let data = @Pack.encode_native_pb(["arm64-v8a", "x86_64"])
  // Each directory entry starts with tag 0x0A (field 1, length-delimited)
  assert_true(data.length() > 20)
  assert_eq(data[0], b'\x0A')

  let bad = Ok(@Pack.encode_native_pb(["mips64"])) catch { e => Err(e) }
  assert_true(bad is Err(_))
}

///|
test "pack_android_aab builds and JAR-signs valid AAB when Android SDK + jarsigner exist" {
  let base = "scratchpad/pack_aab_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let dummy_so = "\{base}/libdemo.so"
  @CoreFfi.fs_write_text(dummy_so, "\u007fELF_ANDROID_AAB_PAYLOAD")
  let out_dir = "\{base}/dist"
  let ks_cache = "\{base}/ks_cache"

  let spec = @Pack.AndroidPackSpec::new(
    app_name="DemoBundle",
    package_id="dev.opraying.demobundle",
    lib_slug="demo",
    native_lib_path=dummy_so,
    out_dir~,
    keystore_cache_dir=Some(ks_cache),
  )

  let _ = @Pack.discover_android_tools(spec) catch {
    _ => {
      @CoreFfi.fs_remove_all(base)
      return
    }
  }
  let js_probe = @CoreFfi.exec("jarsigner", ["-help"]) catch {
    _ => {
      @CoreFfi.fs_remove_all(base)
      return
    }
  }
  if js_probe.exit_code != 0 {
    @CoreFfi.fs_remove_all(base)
    return
  }

  let out = @Pack.pack_android_aab(spec)
  assert_eq(out.format, "android-aab")
  assert_true(out.artifact_path.has_suffix(".aab"))
  assert_true(@CoreFfi.fs_is_file(out.artifact_path))
  assert_eq(out.sha256.length(), 64)

  let extract_dir = "\{base}/extracted"
  @CoreFfi.fs_extract_zip(out.artifact_path, extract_dir)
  assert_true(@CoreFfi.fs_is_file("\{extract_dir}/BundleConfig.pb"))
  assert_true(@CoreFfi.fs_is_file("\{extract_dir}/base/native.pb"))
  assert_true(
    @CoreFfi.fs_is_file("\{extract_dir}/base/manifest/AndroidManifest.xml"),
  )
  assert_true(@CoreFfi.fs_is_file("\{extract_dir}/base/resources.pb"))
  assert_true(
    @CoreFfi.fs_is_file("\{extract_dir}/base/lib/arm64-v8a/libdemo.so"),
  )
  assert_true(@CoreFfi.fs_is_dir("\{extract_dir}/META-INF"))

  let verify = @CoreFfi.exec("jarsigner", ["-verify", out.artifact_path])
  assert_eq(verify.exit_code, 0)
  @CoreFfi.fs_remove_all(base)
}

///|
test "pack_macos_pkg builds signed-ready component installer when productbuild exists" {
  if !@CoreFfi.fs_is_file("/usr/bin/productbuild") ||
    !@CoreFfi.fs_is_file("/usr/bin/codesign") {
    return
  }
  let base = "scratchpad/pack_pkg_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let c_src = "\{base}/hello.c"
  let bin_path = "\{base}/hello_bin"
  @CoreFfi.fs_write_text(c_src, "int main(void) { return 0; }\n")
  let cc_res = @CoreFfi.exec("cc", [c_src, "-o", bin_path])
  assert_eq(cc_res.exit_code, 0)

  let out_dir = "\{base}/dist"
  let app_spec = @Pack.MacosPackSpec::new(
    app_name="HelloPkg",
    bundle_id="dev.opraying.hellopkg",
    version="0.4.1",
    binary_path=bin_path,
    out_dir~,
  )
  let app_out = @Pack.pack_macos_app(app_spec)
  let pkg_out = @Pack.pack_macos_pkg(
    app_out.artifact_path,
    out_dir,
    pkg_name="HelloPkg-0.4.1.pkg",
  )
  assert_eq(pkg_out.format, "macos-pkg")
  assert_true(@CoreFfi.fs_is_file(pkg_out.artifact_path))
  assert_eq(pkg_out.sha256.length(), 64)

  let xar_res = @CoreFfi.exec("xar", ["-tf", pkg_out.artifact_path])
  assert_eq(xar_res.exit_code, 0)
  assert_true(xar_res.stdout.contains("Distribution"))
  assert_true(xar_res.stdout.contains(".pkg"))
  @CoreFfi.fs_remove_all(base)
}
