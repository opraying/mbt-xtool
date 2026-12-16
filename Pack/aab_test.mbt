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

///|
fn aab_put_u16_le(buf : FixedArray[Byte], off : Int32, v : Int32) -> Unit {
  buf[off] = (v & 0xff).to_byte()
  buf[off + 1] = ((v >> 8) & 0xff).to_byte()
}

///|
fn aab_put_u32_le(buf : FixedArray[Byte], off : Int32, v : Int32) -> Unit {
  buf[off] = (v & 0xff).to_byte()
  buf[off + 1] = ((v >> 8) & 0xff).to_byte()
  buf[off + 2] = ((v >> 16) & 0xff).to_byte()
  buf[off + 3] = ((v >> 24) & 0xff).to_byte()
}

///|
fn aab_put_u64_le(buf : FixedArray[Byte], off : Int32, v : Int32) -> Unit {
  aab_put_u32_le(buf, off, v)
  aab_put_u32_le(buf, off + 4, 0)
}

///|
fn aab_put_cstr(buf : FixedArray[Byte], off : Int32, s : String) -> Unit {
  let mut idx = 0
  for ch in s {
    buf[off + idx] = (ch.to_int() & 0xff).to_byte()
    idx += 1
  }
  buf[off + idx] = b'\x00'
}

///|
fn build_minimal_android_elf64_so(e_machine : Int32) -> Bytes {
  let buf : FixedArray[Byte] = FixedArray::make(512, b'\x00')
  // ELF64 header [0..64)
  buf[0] = b'\x7f'
  buf[1] = b'E'
  buf[2] = b'L'
  buf[3] = b'F'
  buf[4] = b'\x02' // ELFCLASS64
  buf[5] = b'\x01' // ELFDATA2LSB
  buf[6] = b'\x01' // EV_CURRENT
  aab_put_u16_le(buf, 16, 3) // ET_DYN
  aab_put_u16_le(buf, 18, e_machine)
  aab_put_u32_le(buf, 20, 1) // EV_CURRENT
  aab_put_u64_le(buf, 32, 64) // e_phoff
  aab_put_u16_le(buf, 52, 64) // e_ehsize
  aab_put_u16_le(buf, 54, 56) // e_phentsize
  aab_put_u16_le(buf, 56, 2) // e_phnum

  // Program Header 0: PT_LOAD [64..120) mapping file [0..512) at vaddr 0
  aab_put_u32_le(buf, 64, 1) // PT_LOAD
  aab_put_u32_le(buf, 68, 5) // PF_R | PF_X
  aab_put_u64_le(buf, 72, 0) // p_offset
  aab_put_u64_le(buf, 80, 0) // p_vaddr
  aab_put_u64_le(buf, 88, 0) // p_paddr
  aab_put_u64_le(buf, 96, 512) // p_filesz
  aab_put_u64_le(buf, 104, 512) // p_memsz
  aab_put_u64_le(buf, 112, 0x1000) // p_align

  // Program Header 1: PT_DYNAMIC [120..176) at [176..272)
  aab_put_u32_le(buf, 120, 2) // PT_DYNAMIC
  aab_put_u32_le(buf, 124, 6) // PF_R | PF_W
  aab_put_u64_le(buf, 128, 176) // p_offset
  aab_put_u64_le(buf, 136, 176) // p_vaddr
  aab_put_u64_le(buf, 144, 176) // p_paddr
  aab_put_u64_le(buf, 152, 96) // p_filesz
  aab_put_u64_le(buf, 160, 96) // p_memsz
  aab_put_u64_le(buf, 168, 8) // p_align

  // _DYNAMIC entries [176..272) (6 * 16 bytes)
  aab_put_u64_le(buf, 176, 4) // DT_HASH
  aab_put_u64_le(buf, 184, 272)
  aab_put_u64_le(buf, 192, 5) // DT_STRTAB
  aab_put_u64_le(buf, 200, 304)
  aab_put_u64_le(buf, 208, 6) // DT_SYMTAB
  aab_put_u64_le(buf, 216, 336)
  aab_put_u64_le(buf, 224, 10) // DT_STRSZ
  aab_put_u64_le(buf, 232, 32)
  aab_put_u64_le(buf, 240, 11) // DT_SYMENT
  aab_put_u64_le(buf, 248, 24)
  // [256..272) = DT_NULL (0, 0)

  // SysV DT_HASH [272..292): nbucket=1, nchain=2
  aab_put_u32_le(buf, 272, 1) // nbucket
  aab_put_u32_le(buf, 276, 2) // nchain
  aab_put_u32_le(buf, 280, 1) // bucket[0]

  // .dynstr [304..336)
  aab_put_cstr(buf, 305, "ANativeActivity_onCreate")

  // .dynsym [336..384): entry 0 NULL, entry 1 at 360
  aab_put_u32_le(buf, 360, 1) // st_name = 1 ("ANativeActivity_onCreate")
  buf[364] = b'\x12' // STB_GLOBAL | STT_FUNC
  aab_put_u16_le(buf, 366, 1) // st_shndx = 1 (defined)
  aab_put_u64_le(buf, 368, 0x1000) // st_value
  aab_put_u64_le(buf, 376, 4) // st_size

  Bytes::from_array(buf)
}

///|
test "pack_android_aab builds and JAR-signs valid AAB when Android SDK + jarsigner exist" {
  let base = "scratchpad/pack_aab_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let dummy_so = "\{base}/libdemo.so"
  @CoreFfi.fs_write_bytes(dummy_so, build_minimal_android_elf64_so(183))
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
test "pack_android_aab_with_options builds multi-ABI AAB with custom manifest merge" {
  let base = "scratchpad/pack_aab_multi_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let arm64_so = "\{base}/libdemo_arm64.so"
  let x64_so = "\{base}/libdemo_x64.so"
  @CoreFfi.fs_write_bytes(arm64_so, build_minimal_android_elf64_so(183))
  @CoreFfi.fs_write_bytes(x64_so, build_minimal_android_elf64_so(62))
  let out_dir = "\{base}/dist"
  let ks_cache = "\{base}/ks_cache"

  let spec = @Pack.AndroidPackSpec::new(
    app_name="MultiBundle",
    package_id="dev.opraying.multibundle",
    lib_slug="demo",
    native_lib_path=arm64_so,
    out_dir~,
    abi="arm64-v8a",
    permissions=["android.permission.INTERNET"],
    keystore_cache_dir=Some(ks_cache),
  )

  let dup_err = Ok(
    @Pack.pack_android_aab_with_options(spec, extra_abi_slices=[
      @Pack.AndroidAbiSlice::new(abi="arm64-v8a", native_lib_path=arm64_so),
    ]),
  ) catch {
    e => Err(e)
  }
  assert_true(dup_err is Err(_))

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

  let custom_xml =
    #|<?xml version="1.0" encoding="utf-8"?>
    #|<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="com.old.placeholder">
    #|    <application android:allowBackup="false">
    #|        <service android:name=".BgWorker" android:exported="false" />
    #|        <activity android:name="android.app.NativeActivity" android:exported="true">
    #|            <intent-filter>
    #|                <action android:name="android.intent.action.MAIN" />
    #|                <category android:name="android.intent.category.LAUNCHER" />
    #|            </intent-filter>
    #|        </activity>
    #|    </application>
    #|</manifest>

  let out = @Pack.pack_android_aab_with_options(
    spec,
    extra_abi_slices=[
      @Pack.AndroidAbiSlice::new(abi="x86_64", native_lib_path=x64_so),
    ],
    custom_manifest_xml=Some(custom_xml),
  )
  assert_eq(out.format, "android-aab")
  assert_true(@CoreFfi.fs_is_file(out.artifact_path))

  let extract_dir = "\{base}/extracted"
  @CoreFfi.fs_extract_zip(out.artifact_path, extract_dir)
  assert_true(
    @CoreFfi.fs_is_file("\{extract_dir}/base/lib/arm64-v8a/libdemo.so"),
  )
  assert_true(@CoreFfi.fs_is_file("\{extract_dir}/base/lib/x86_64/libdemo.so"))
  let native_pb = @CoreFfi.fs_read_bytes("\{extract_dir}/base/native.pb")
  let expected_pb = @Pack.encode_native_pb(["arm64-v8a", "x86_64"])
  assert_eq(native_pb, expected_pb)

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

///|
test "pure-Rust CoreFfi pack_dmg and pack_pkg produce valid archives" {
  let base = "scratchpad/pack_dmg_pkg_rust_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let c_src = "\{base}/hello.c"
  let bin_path = "\{base}/hello_bin"
  @CoreFfi.fs_write_text(c_src, "int main(void) { return 0; }\n")
  let cc_res = @CoreFfi.exec("cc", [c_src, "-o", bin_path])
  assert_eq(cc_res.exit_code, 0)

  let out_dir = "\{base}/dist"
  let app_spec = @Pack.MacosPackSpec::new(
    app_name="RustPkgDmg",
    bundle_id="dev.opraying.rustpkgdmg",
    version="0.6.5",
    binary_path=bin_path,
    out_dir~,
  )
  let app_out = @Pack.pack_macos_app(app_spec)

  let dmg_path = "\{out_dir}/RustPkgDmg.dmg"
  let dmg_req = Json::object({
    "source_dir": Json::string(app_out.artifact_path),
    "output": Json::string(dmg_path),
    "volume_name": Json::string("RustPkgDmg"),
  })
  let dmg_resp = @json.parse(@CoreFfi.pack_dmg(dmg_req.stringify()))
  guard dmg_resp is Object(dobj) else {
    fail("expected JSON object from pack_dmg")
  }
  assert_eq(dobj.get("ok"), Some(Json::boolean(true)))
  assert_true(@CoreFfi.fs_is_file(dmg_path))

  let pkg_path = "\{out_dir}/RustPkgDmg.pkg"
  let pkg_req = Json::object({
    "app_bundle_path": Json::string(app_out.artifact_path),
    "output": Json::string(pkg_path),
    "install_location": Json::string("/Applications"),
  })
  let pkg_resp = @json.parse(@CoreFfi.pack_pkg(pkg_req.stringify()))
  guard pkg_resp is Object(pobj) else {
    fail("expected JSON object from pack_pkg")
  }
  assert_eq(pobj.get("ok"), Some(Json::boolean(true)))
  assert_true(@CoreFfi.fs_is_file(pkg_path))

  if (@CoreFfi.fs_is_file("/usr/bin/hdiutil") catch { _ => false }) {
    let hv = @CoreFfi.exec("/usr/bin/hdiutil", ["verify", dmg_path])
    assert_eq(hv.exit_code, 0)
  }
  if (@CoreFfi.fs_is_file("/usr/sbin/pkgutil") catch { _ => false }) {
    let exp_dir = "\{base}/expanded"
    let pe = @CoreFfi.exec("/usr/sbin/pkgutil", [
      "--expand-full", pkg_path, exp_dir,
    ])
    assert_eq(pe.exit_code, 0)
    assert_true(
      @CoreFfi.fs_is_file(
        "\{exp_dir}/dev.opraying.rustpkgdmg.pkg/Payload/RustPkgDmg.app/Contents/MacOS/RustPkgDmg",
      ),
    )
  }
  @CoreFfi.fs_remove_all(base)
}
