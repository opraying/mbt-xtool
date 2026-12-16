///|
test "render_macos_info_plist includes bundle metadata and escaped usage descriptions" {
  let spec = @Pack.MacosPackSpec::new(
    app_name="DemoApp",
    exec_name="demo-bin",
    bundle_id="dev.opraying.demo",
    version="1.2.3",
    build_number="42",
    min_macos_version="14.0",
    binary_path="scratchpad/dummy",
    out_dir="scratchpad/out",
    usage_descriptions={ "NSCameraUsageDescription": "Camera & preview <test>" },
    icon_file=Some("AppIcon.icns"),
  )
  let plist = @Pack.render_macos_info_plist(spec)
  assert_true(plist.contains("<string>demo-bin</string>"))
  assert_true(plist.contains("<string>dev.opraying.demo</string>"))
  assert_true(plist.contains("<string>1.2.3</string>"))
  assert_true(plist.contains("<string>42</string>"))
  assert_true(plist.contains("<string>14.0</string>"))
  assert_true(plist.contains("<key>NSCameraUsageDescription</key>"))
  assert_true(plist.contains("Camera &amp; preview &lt;test&gt;"))
  assert_true(plist.contains("<key>CFBundleIconFile</key>"))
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
test "pack_macos_app creates signed .app bundle in scratchpad" {
  let base = "scratchpad/pack_macos_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let bin_path = "\{base}/hello_bin"
  if @CoreFfi.fs_is_file("/usr/bin/codesign") {
    let c_src = "\{base}/hello.c"
    @CoreFfi.fs_write_text(c_src, "int main(void) { return 0; }\n")
    let cc_res = @CoreFfi.exec("cc", [c_src, "-o", bin_path])
    assert_eq(cc_res.exit_code, 0)
  } else {
    @CoreFfi.fs_write_bytes(bin_path, build_minimal_macho_stub())
  }

  let asset_file = "\{base}/config.txt"
  @CoreFfi.fs_write_text(asset_file, "theme=dark\n")

  let out_dir = "\{base}/dist"
  let spec = @Pack.MacosPackSpec::new(
    app_name="HelloMac",
    bundle_id="dev.opraying.hellomac",
    version="0.1.0",
    binary_path=bin_path,
    out_dir~,
    assets=[(asset_file, "data/config.txt")],
    usage_descriptions={ "NSMicrophoneUsageDescription": "Audio input" },
  )
  let out = @Pack.pack_macos_app(spec)
  assert_eq(out.format, "macos-app")
  assert_eq(out.artifact_path, "\{out_dir}/HelloMac.app")
  assert_true(
    @CoreFfi.fs_is_file("\{out.artifact_path}/Contents/MacOS/HelloMac"),
  )
  assert_true(@CoreFfi.fs_is_file("\{out.artifact_path}/Contents/Info.plist"))
  assert_true(@CoreFfi.fs_is_file("\{out.artifact_path}/Contents/PkgInfo"))
  assert_true(
    @CoreFfi.fs_is_file(
      "\{out.artifact_path}/Contents/Resources/data/config.txt",
    ),
  )
  assert_eq(
    @CoreFfi.fs_read_text("\{out.artifact_path}/Contents/PkgInfo"),
    "APPL????",
  )

  if @CoreFfi.fs_is_file("/usr/bin/codesign") {
    let verify = @CoreFfi.exec("codesign", [
      "--verify",
      "--strict",
      out.artifact_path,
    ])
    assert_eq(verify.exit_code, 0)
  }
  @CoreFfi.fs_remove_all(base)
}

///|
test "render_android_manifest emits extractNativeLibs=false and permissions" {
  let spec = @Pack.AndroidPackSpec::new(
    app_name="SpikeApp",
    package_id="dev.opraying.spike",
    lib_slug="spike_app",
    native_lib_path="scratchpad/libspike.so",
    out_dir="scratchpad/out",
    min_sdk=26,
    target_sdk=35,
    permissions=["android.permission.INTERNET", "android.permission.CAMERA"],
  )
  let xml = @Pack.render_android_manifest(spec)
  assert_true(xml.contains("package=\"dev.opraying.spike\""))
  assert_true(xml.contains("android:minSdkVersion=\"26\""))
  assert_true(xml.contains("android:targetSdkVersion=\"35\""))
  assert_true(xml.contains("android:extractNativeLibs=\"false\""))
  assert_true(xml.contains("android:hasCode=\"false\""))
  assert_true(xml.contains("android.permission.INTERNET"))
  assert_true(xml.contains("android.app.NativeActivity"))
  assert_true(xml.contains("android:name=\"android.app.lib_name\""))
  assert_true(xml.contains("android:value=\"spike_app\""))
}

///|
test "merge_android_manifest_xml preserves custom service, queries, deep link, and deduplicates permissions" {
  let custom =
    #|<?xml version="1.0" encoding="utf-8"?>
    #|<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="com.placeholder.old">
    #|    <uses-permission android:name="android.permission.INTERNET" />
    #|    <queries>
    #|        <intent>
    #|            <action android:name="android.intent.action.VIEW" />
    #|        </intent>
    #|    </queries>
    #|    <application android:allowBackup="false" android:supportsRtl="true">
    #|        <service android:name=".SyncService" android:exported="false" />
    #|        <provider android:name=".FileProvider" android:authorities="dev.opraying.merged.files" android:exported="false" />
    #|        <activity android:name="mbt.runtime.MbtActivity" android:exported="true">
    #|            <intent-filter>
    #|                <action android:name="android.intent.action.MAIN" />
    #|                <category android:name="android.intent.category.LAUNCHER" />
    #|            </intent-filter>
    #|            <intent-filter>
    #|                <action android:name="android.intent.action.VIEW" />
    #|                <category android:name="android.intent.category.DEFAULT" />
    #|                <category android:name="android.intent.category.BROWSABLE" />
    #|                <data android:scheme="myapp" android:host="open" />
    #|            </intent-filter>
    #|        </activity>
    #|    </application>
    #|</manifest>
  let spec = @Pack.AndroidPackSpec::new(
    app_name="MergedApp",
    package_id="dev.opraying.merged",
    lib_slug="merged_app",
    native_lib_path="scratchpad/libmerged.so",
    out_dir="scratchpad/out",
    version_code=7,
    version_name="2.1.0",
    min_sdk=26,
    target_sdk=35,
    activity_name="mbt.runtime.MbtActivity",
    permissions=["android.permission.INTERNET", "android.permission.CAMERA"],
    optional_features=["android.hardware.camera"],
  )
  let merged = @Pack.merge_android_manifest_xml(custom, spec)
  let doc = @Xml.parse_xml(merged)
  assert_eq(doc.root.attr("package"), Some("dev.opraying.merged"))
  assert_eq(doc.root.attr("android:versionCode"), Some("7"))
  assert_eq(doc.root.attr("android:versionName"), Some("2.1.0"))
  let sdk = doc.root.first_child("uses-sdk").unwrap()
  assert_eq(sdk.attr("android:minSdkVersion"), Some("26"))
  assert_eq(sdk.attr("android:targetSdkVersion"), Some("35"))
  let mut internet_count = 0
  let mut has_camera_perm = false
  let mut has_camera_feat = false
  let mut has_queries = false
  for el in doc.root.child_elements() {
    if el.name == "uses-permission" {
      if el.attr("android:name") == Some("android.permission.INTERNET") {
        internet_count += 1
      } else if el.attr("android:name") == Some("android.permission.CAMERA") {
        has_camera_perm = true
      }
    } else if el.name == "uses-feature" &&
      el.attr("android:name") == Some("android.hardware.camera") {
      has_camera_feat = el.attr("android:required") == Some("false")
    } else if el.name == "queries" {
      has_queries = true
    }
  }
  assert_eq(internet_count, 1)
  assert_true(has_camera_perm)
  assert_true(has_camera_feat)
  assert_true(has_queries)
  let app = doc.root.first_child("application").unwrap()
  assert_eq(app.attr("android:label"), Some("MergedApp"))
  assert_eq(app.attr("android:allowBackup"), Some("false"))
  assert_eq(app.attr("android:extractNativeLibs"), Some("false"))
  assert_eq(app.attr("android:hasCode"), Some("true"))
  assert_true(app.first_child("service") is Some(_))
  assert_true(app.first_child("provider") is Some(_))
  assert_true(merged.contains("android:scheme=\"myapp\""))
  assert_true(merged.contains("android:name=\"android.app.lib_name\""))
  assert_true(merged.contains("android:value=\"merged_app\""))
}

///|
test "pack_android_apk builds 16KB aligned signed APK when Android SDK is present" {
  let base = "scratchpad/pack_android_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let dummy_so = "\{base}/libdemo.so"
  @CoreFfi.fs_write_bytes(dummy_so, build_minimal_android_elf64_so(183))
  let out_dir = "\{base}/dist"
  let ks_cache = "\{base}/ks_cache"

  let spec = @Pack.AndroidPackSpec::new(
    app_name="DemoDroid",
    package_id="dev.opraying.demodroid",
    lib_slug="demo",
    native_lib_path=dummy_so,
    out_dir~,
    keystore_cache_dir=Some(ks_cache),
  )

  let tools = @Pack.discover_android_tools(spec) catch {
    _ => {
      @CoreFfi.fs_remove_all(base)
      return
    }
  }
  let out = @Pack.pack_android_apk(spec)
  assert_eq(out.format, "android-apk")
  assert_true(@CoreFfi.fs_is_file(out.artifact_path))
  assert_eq(out.sha256.length(), 64)

  if tools.zipalign is Some(za) {
    let za_res = @CoreFfi.exec(za, ["-c", "-P", "16", "4", out.artifact_path])
    assert_eq(za_res.exit_code, 0)
  }
  let verify_res = @CoreFfi.exec(tools.apksigner, ["verify", out.artifact_path])
  assert_eq(verify_res.exit_code, 0)
  @CoreFfi.fs_remove_all(base)
}

///|
test "render_linux_desktop, pack_linux_deb, and pack_linux_targz" {
  let base = "scratchpad/pack_linux_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let bin_path = "\{base}/my-app"
  @CoreFfi.fs_write_text(bin_path, "#!/bin/sh\necho linux\n", mode=493)
  let asset_path = "\{base}/readme.txt"
  @CoreFfi.fs_write_text(asset_path, "hello assets\n")

  let spec = @Pack.LinuxPackSpec::new(
    package_name="My_App",
    app_name="My App",
    binary_path=bin_path,
    out_dir="\{base}/dist",
    version="0.2.0",
    arch="x86_64",
    depends="libgtk-4-1",
    description="Cross-packed Linux app",
    desktop_id="dev.opraying.myapp",
    assets=[(asset_path, "readme.txt")],
  )
  let desktop = @Pack.render_linux_desktop(spec)
  assert_true(desktop.contains("Name=My App"))
  assert_true(desktop.contains("Exec=my-app"))
  assert_true(desktop.contains("Terminal=false"))

  let deb_out = @Pack.pack_linux_deb(spec)
  assert_eq(deb_out.format, "linux-deb")
  assert_true(deb_out.artifact_path.has_suffix("my-app_0.2.0_amd64.deb"))
  assert_true(@CoreFfi.fs_is_file(deb_out.artifact_path))
  let ar_res = @CoreFfi.exec("ar", ["t", deb_out.artifact_path])
  assert_eq(ar_res.exit_code, 0)
  assert_true(ar_res.stdout.contains("control.tar.gz"))
  assert_true(ar_res.stdout.contains("data.tar.gz"))

  let tgz_out = @Pack.pack_linux_targz(spec)
  assert_eq(tgz_out.format, "linux-targz")
  assert_true(@CoreFfi.fs_is_file(tgz_out.artifact_path))
  let tar_res = @CoreFfi.exec("tar", ["-tzf", tgz_out.artifact_path])
  assert_eq(tar_res.exit_code, 0)
  assert_true(tar_res.stdout.contains("bin/my-app"))
  assert_true(tar_res.stdout.contains("dev.opraying.myapp.desktop"))
  @CoreFfi.fs_remove_all(base)
}

///|
test "route_symbol_to_soname and generate_linux_micro_stubs" {
  assert_eq(
    @Pack.route_symbol_to_soname("g_object_unref", "libgtk-4.so.1"),
    "libgobject-2.0.so.0",
  )
  assert_eq(
    @Pack.route_symbol_to_soname("g_application_run", "libgtk-4.so.1"),
    "libgio-2.0.so.0",
  )
  assert_eq(
    @Pack.route_symbol_to_soname("g_free", "libgtk-4.so.1"),
    "libglib-2.0.so.0",
  )
  assert_eq(
    @Pack.route_symbol_to_soname("g_sk_render", "libgtk-4.so.1"),
    "libgtk-4.so.1",
  )
  assert_eq(
    @Pack.route_symbol_to_soname(
      "cairo_gobject_context_get_type", "libgtk-4.so.1",
    ),
    "libcairo-gobject.so.2",
  )
  assert_eq(
    @Pack.route_symbol_to_soname("gtk_application_new", "libgtk-4.so.1"),
    "libgtk-4.so.1",
  )

  let base = "scratchpad/pack_stubs_test"
  @CoreFfi.fs_remove_all(base)
  let gtk_dir = "\{base}/mbt-linux/generated/Gtk"
  let webkit_dir = "\{base}/mbt-linux/generated/WebKit"
  @CoreFfi.fs_mkdir_all(gtk_dir)
  @CoreFfi.fs_mkdir_all(webkit_dir)
  @CoreFfi.fs_write_text(
    "\{gtk_dir}/link.json",
    "{\"package\":\"Gtk\",\"pkg_config\":[\"gtk4\"],\"soname\":\"libgtk-4.so.1\"}\n",
  )
  @CoreFfi.fs_write_text(
    "\{gtk_dir}/gtk.generated.c",
    "void gtk_init(void);\nvoid *gtk_window_new(void);\nvoid g_object_unref(void *);\nvoid g_free(void *);\nstatic void mbt_helper(void) {}\n",
  )
  @CoreFfi.fs_write_text(
    "\{webkit_dir}/link.json",
    "{\"package\":\"WebKit\",\"pkg_config\":[],\"lazy_soname\":\"libwebkitgtk-6.0.so.4\"}\n",
  )
  @CoreFfi.fs_write_text(
    "\{webkit_dir}/webkit.generated.c",
    "void *webkit_web_view_new(void);\n",
  )

  let out_dir = "\{base}/stubs"
  let stubs = @Pack.generate_linux_micro_stubs(
    "\{base}/mbt-linux",
    out_dir,
    "x86_64",
    "",
  ) catch {
    err => {
      let msg = "\{err}"
      if msg.contains("llvm-ifs not found") {
        @CoreFfi.fs_remove_all(base)
        return
      }
      fail(msg)
    }
  }
  assert_true(stubs.contains("\{out_dir}/libgtk-4.so.1"))
  assert_true(stubs.contains("\{out_dir}/libgobject-2.0.so.0"))
  assert_true(stubs.contains("\{out_dir}/libglib-2.0.so.0"))
  assert_true(!stubs.contains("\{out_dir}/libwebkitgtk-6.0.so.4"))

  let gtk_ifs = @CoreFfi.fs_read_text("\{out_dir}/libgtk-4.so.1.ifs")
  assert_true(gtk_ifs.contains("gtk_init"))
  assert_true(gtk_ifs.contains("gtk_window_new"))
  assert_true(!gtk_ifs.contains("g_object_unref"))
  assert_true(!gtk_ifs.contains("mbt_helper"))
  assert_true(@CoreFfi.fs_is_file("\{out_dir}/libgtk-4.so.1"))
  @CoreFfi.fs_remove_all(base)
}

///|
test "pack_web writes hashed js, index.html, and manifest.webmanifest" {
  let base = "scratchpad/pack_web_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let js_path = "\{base}/bundle.js"
  @CoreFfi.fs_write_text(js_path, "console.log('hello web');\n")
  let asset_path = "\{base}/logo.svg"
  @CoreFfi.fs_write_text(asset_path, "<svg/>")

  let out_dir = "\{base}/dist"
  let spec = @Pack.WebPackSpec::new(
    app_name="Web Demo",
    slug="web-demo",
    js_path~,
    out_dir~,
    assets=[(asset_path, "assets/logo.svg")],
  )
  let out = @Pack.pack_web(spec)
  assert_eq(out.format, "web")
  assert_eq(out.artifact_path, "\{out_dir}/index.html")
  let hash8 = out.sha256[0:8].to_owned()
  let hashed_js = "\{out_dir}/web-demo.\{hash8}.js"
  assert_true(@CoreFfi.fs_is_file(hashed_js))
  assert_true(@CoreFfi.fs_is_file("\{out_dir}/manifest.webmanifest"))
  assert_true(@CoreFfi.fs_is_file("\{out_dir}/assets/logo.svg"))
  let html = @CoreFfi.fs_read_text(out.artifact_path)
  assert_true(html.contains("web-demo.\{hash8}.js"))
  assert_true(html.contains("manifest.webmanifest"))
  @CoreFfi.fs_remove_all(base)
}

///|
let test_png_bytes : Bytes = b"\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\x0d\x49\x44\x41\x54\x78\x9c\x63\xf8\xcf\xc0\xf0\x1f\x00\x05\x00\x01\xff\x89\x99\x3d\x1d\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82"

///|
fn read_zip_u16_le(bytes : Bytes, off : Int32) -> Int32 {
  bytes[off].to_int() | (bytes[off + 1].to_int() << 8)
}

///|
fn read_zip_u32_le(bytes : Bytes, off : Int32) -> Int32 {
  bytes[off].to_int() |
  (bytes[off + 1].to_int() << 8) |
  (bytes[off + 2].to_int() << 16) |
  (bytes[off + 3].to_int() << 24)
}

///|
fn decode_ascii(view : BytesView) -> String {
  let buf = StringBuilder()
  for b in view {
    buf.write_char(Int32::unsafe_to_char(b.to_int()))
  }
  buf.to_string()
}

///|
fn parse_zip_central_entries(bytes : Bytes) -> Map[String, Int32] {
  let out : Map[String, Int32] = Map([])
  let n = bytes.length()
  let mut i = 0
  while i + 46 <= n {
    if bytes[i] == b'\x50' &&
      bytes[i + 1] == b'\x4b' &&
      bytes[i + 2] == b'\x01' &&
      bytes[i + 3] == b'\x02' {
      let name_len = read_zip_u16_le(bytes, i + 28)
      let extra_len = read_zip_u16_le(bytes, i + 30)
      let comment_len = read_zip_u16_le(bytes, i + 32)
      let ext_attr = read_zip_u32_le(bytes, i + 38)
      let unix_mode = (ext_attr >> 16) & 0o777
      let name = decode_ascii(bytes[i + 46:i + 46 + name_len])
      out[name] = unix_mode
      i = i + 46 + name_len + extra_len + comment_len
    } else {
      i = i + 1
    }
  }
  out
}

///|
test "generate_icons produces ico, icns, android, web, and ios icon assets" {
  let base = "scratchpad/pack_icons_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let src_png = "\{base}/icon.png"
  @CoreFfi.fs_write_bytes(src_png, test_png_bytes)

  let ico_path = "\{base}/out/app.ico"
  let icns_path = "\{base}/out/app.icns"
  let android_res_dir = "\{base}/out/android_res"
  let web_dir = "\{base}/out/web"
  let ios_icon_dir = "\{base}/out/ios"

  let spec = @Pack.IconGenerateSpec::new(
    src_png~,
    ico_path=Some(ico_path),
    icns_path=Some(icns_path),
    android_res_dir=Some(android_res_dir),
    web_dir=Some(web_dir),
    ios_icon_dir=Some(ios_icon_dir),
  )
  let files = @Pack.generate_icons(spec)
  assert_eq(files.length(), 16)

  let ico = @CoreFfi.fs_read_bytes(ico_path)
  assert_eq(ico[0], b'\x00')
  assert_eq(ico[1], b'\x00')
  assert_eq(ico[2], b'\x01')
  assert_eq(ico[3], b'\x00')

  let icns = @CoreFfi.fs_read_bytes(icns_path)
  assert_eq(decode_ascii(icns[0:4]), "icns")

  assert_true(
    @CoreFfi.fs_is_file("\{android_res_dir}/mipmap-xxxhdpi/ic_launcher.png"),
  )
  assert_true(@CoreFfi.fs_is_file("\{web_dir}/favicon.ico"))
  assert_true(@CoreFfi.fs_is_file("\{web_dir}/icon-512.png"))
  assert_true(@CoreFfi.fs_is_file("\{ios_icon_dir}/AppIcon-1024x1024.png"))
  @CoreFfi.fs_remove_all(base)
}

///|
test "windows manifest, rc, compile_windows_res, pack_windows_zip, and pack_windows_msix" {
  let base = "scratchpad/pack_windows_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let src_png = "\{base}/icon.png"
  @CoreFfi.fs_write_bytes(src_png, test_png_bytes)

  let exe_bin = "\{base}/demo_payload.exe"
  let buf = StringBuilder()
  for i in 0..<70000 {
    let ch = if i % 2 == 0 { 'M' } else { 'Z' }
    buf.write_char(ch)
  }
  @CoreFfi.fs_write_text(exe_bin, buf.to_string())

  let asset_file = "\{base}/readme.txt"
  @CoreFfi.fs_write_text(asset_file, "win assets\n")

  let spec = @Pack.WindowsPackSpec::new(
    app_name="Demo Win",
    slug="demo-win",
    identity_name="dev.opraying.demowin",
    publisher="CN=Opraying",
    publisher_display_name="Opraying",
    version="1.2.3",
    arch="x64",
    binary_path=exe_bin,
    out_dir="\{base}/dist",
    description="Demo Windows App",
    icon_png=Some(src_png),
    assets=[(asset_file, "data/readme.txt")],
  )

  let manifest = @Pack.render_windows_manifest(spec)
  assert_true(manifest.contains("PerMonitorV2"))
  assert_true(manifest.contains("<activeCodePage"))
  assert_true(manifest.contains(">UTF-8</activeCodePage>"))
  assert_true(manifest.contains("Microsoft.Windows.Common-Controls"))
  assert_true(manifest.contains("version=\"6.0.0.0\""))

  let rc = @Pack.render_windows_rc(
    spec,
    Some("demo-win.ico"),
    "demo-win.exe.manifest",
  )
  assert_true(rc.contains("IDI_APP_ICON ICON"))
  assert_true(rc.contains("1 RT_MANIFEST"))
  assert_true(rc.contains("VS_VERSION_INFO"))

  let rc_stage = "\{base}/rc_stage"
  let maybe_res = @Pack.compile_windows_res(spec, rc_stage)
  assert_true(@CoreFfi.fs_is_file("\{rc_stage}/demo-win.exe.manifest"))
  assert_true(@CoreFfi.fs_is_file("\{rc_stage}/demo-win.rc"))
  assert_true(@CoreFfi.fs_is_file("\{rc_stage}/demo-win.ico"))
  if maybe_res is Some(res_path) {
    assert_true(@CoreFfi.fs_is_file(res_path))
  }

  let zip_out = @Pack.pack_windows_zip(spec)
  assert_eq(zip_out.format, "windows-zip")
  assert_eq(zip_out.sha256.length(), 64)
  assert_true(@CoreFfi.fs_is_file(zip_out.artifact_path))
  let zip_entries = parse_zip_central_entries(
    @CoreFfi.fs_read_bytes(zip_out.artifact_path),
  )
  assert_eq(zip_entries.get("demo-win.exe"), Some(0o755))
  assert_eq(zip_entries.get("demo-win.exe.manifest"), Some(0o644))
  assert_true(zip_entries.get("demo-win.ico") is Some(_))
  assert_true(zip_entries.get("data/readme.txt") is Some(_))

  let msix_out = @Pack.pack_windows_msix(spec)
  assert_eq(msix_out.format, "windows-msix")
  assert_eq(msix_out.sha256.length(), 64)
  assert_true(@CoreFfi.fs_is_file(msix_out.artifact_path))
  let msix_entries = parse_zip_central_entries(
    @CoreFfi.fs_read_bytes(msix_out.artifact_path),
  )
  assert_true(msix_entries.get("AppxManifest.xml") is Some(_))
  assert_true(msix_entries.get("[Content_Types].xml") is Some(_))
  assert_true(msix_entries.get("AppxBlockMap.xml") is Some(_))
  assert_true(msix_entries.get("demo-win.exe") is Some(_))
  assert_true(msix_entries.get("Assets/StoreLogo.png") is Some(_))
  assert_true(msix_entries.get("Assets/Square150x150Logo.png") is Some(_))
  assert_true(msix_entries.get("Assets/Square44x44Logo.png") is Some(_))

  let blockmap_xml = try {
    let r = @CoreFfi.exec("unzip", [
      "-p",
      msix_out.artifact_path,
      "AppxBlockMap.xml",
    ])
    assert_eq(r.exit_code, 0)
    r.stdout
  } catch {
    _ => {
      let ps =
        $|Add-Type -AssemblyName System.IO.Compression.FileSystem
        $|$z=[System.IO.Compression.ZipFile]::OpenRead('\{msix_out.artifact_path}')
        $|$r=New-Object IO.StreamReader($z.GetEntry('AppxBlockMap.xml').Open())
        $|$r.ReadToEnd()
        $|$r.Close()
        $|$z.Dispose()
      let r = @CoreFfi.exec("powershell", ["-NoProfile", "-Command", ps])
      assert_eq(r.exit_code, 0)
      r.stdout
    }
  }
  assert_true(blockmap_xml.contains("Name=\"demo-win.exe\" Size=\"70000\""))
  assert_true(blockmap_xml.contains("<Block Hash=\""))
  @CoreFfi.fs_remove_all(base)
}

///|
test "pack_linux_rpm and pack_linux_appimage produce valid artifacts without Docker" {
  let base = "scratchpad/pack_linux_extra_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let bin_path = "\{base}/my-app"
  @CoreFfi.fs_write_text(bin_path, "#!/bin/sh\necho linux\n", mode=493)
  let icon_png = "\{base}/icon.png"
  @CoreFfi.fs_write_bytes(icon_png, test_png_bytes)
  let asset_path = "\{base}/data.txt"
  @CoreFfi.fs_write_text(asset_path, "hello linux\n")

  let spec = @Pack.LinuxPackSpec::new(
    package_name="My_App",
    app_name="My App",
    binary_path=bin_path,
    out_dir="\{base}/dist",
    version="0.3.0",
    arch="x86_64",
    depends="libc6, libgtk-4-1",
    description="Cross-packed Linux app",
    desktop_id="dev.opraying.myapp",
    icon_png=Some(icon_png),
    assets=[(asset_path, "data.txt")],
  )
  let desktop = @Pack.render_linux_desktop(spec)
  assert_true(desktop.contains("Icon=dev.opraying.myapp"))

  let rpm_out = @Pack.pack_linux_rpm(spec)
  assert_eq(rpm_out.format, "linux-rpm")
  assert_eq(rpm_out.sha256.length(), 64)
  assert_true(@CoreFfi.fs_is_file(rpm_out.artifact_path))
  let rpm_bytes = @CoreFfi.fs_read_bytes(rpm_out.artifact_path)
  assert_eq(rpm_bytes[0], b'\xed')
  assert_eq(rpm_bytes[1], b'\xab')
  assert_eq(rpm_bytes[2], b'\xee')
  assert_eq(rpm_bytes[3], b'\xdb')

  let appimg_out = @Pack.pack_linux_appimage(spec)
  assert_eq(appimg_out.format, "linux-appimage")
  assert_eq(appimg_out.sha256.length(), 64)
  assert_true(@CoreFfi.fs_is_file(appimg_out.artifact_path))
  let squash_bytes = @CoreFfi.fs_read_bytes(appimg_out.artifact_path)
  assert_eq(decode_ascii(squash_bytes[0:4]), "hsqs")

  let rt_path = "\{base}/fake_runtime"
  @CoreFfi.fs_write_text(rt_path, "\u007fELFRUNTIME", mode=493)
  let spec_rt = @Pack.LinuxPackSpec::new(
    package_name="My_App",
    app_name="My App",
    binary_path=bin_path,
    out_dir="\{base}/dist_rt",
    version="0.3.0",
    arch="x86_64",
    desktop_id="dev.opraying.myapp",
    icon_png=Some(icon_png),
    appimage_runtime_path=Some(rt_path),
  )
  let appimg_rt_out = @Pack.pack_linux_appimage(spec_rt)
  let rt_bytes = @CoreFfi.fs_read_bytes(appimg_rt_out.artifact_path)
  assert_eq(decode_ascii(rt_bytes[0:15]), "\u007fELFRUNTIMEhsqs")
  @CoreFfi.fs_remove_all(base)
}

///|
test "render_ios_info_plist, pack_ios_app, and pack_ios_ipa" {
  let base = "scratchpad/pack_ios_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let bin_path = "\{base}/HelloIos"
  @CoreFfi.fs_write_text(bin_path, "IOS_EXEC_PAYLOAD", mode=493)
  let icon_png = "\{base}/icon.png"
  @CoreFfi.fs_write_bytes(icon_png, test_png_bytes)
  let prov_path = "\{base}/dev.mobileprovision"
  @CoreFfi.fs_write_text(
    prov_path, "CMS_HDR<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict><key>Name</key><string>TestDev</string><key>UUID</key><string>00000000-0000-0000-0000-000000000001</string><key>Entitlements</key><dict><key>application-identifier</key><string>TEAM123456.dev.opraying.*</string></dict></dict></plist>CMS_SIG",
  )
  let car_path = "\{base}/Assets.car"
  @CoreFfi.fs_write_text(car_path, "BOMStore")
  let asset_path = "\{base}/config.json"
  @CoreFfi.fs_write_text(asset_path, "{}")

  let spec = @Pack.IosPackSpec::new(
    app_name="HelloIos",
    exec_name="HelloIosExec",
    bundle_id="dev.opraying.helloios",
    version="1.0.0",
    build_number="7",
    min_ios_version="16.0",
    binary_path=bin_path,
    out_dir="\{base}/dist",
    devices=["iphone", "ipad"],
    orientations=["portrait", "landscape_right"],
    usage_descriptions={ "NSCameraUsageDescription": "Camera access" },
    extra_plist_keys={ "ITSAppUsesNonExemptEncryption": "false" },
    icon_png=Some(icon_png),
    prebuilt_assets_car=Some(car_path),
    mobileprovision_path=Some(prov_path),
    skip_codesign=true,
    assets=[(asset_path, "data/config.json")],
  )

  let plist = @Pack.render_ios_info_plist(spec, ["AppIcon-60x60@2x.png"])
  assert_true(plist.contains("<key>UILaunchScreen</key>"))
  assert_true(plist.contains("<key>UIApplicationSceneManifest</key>"))
  assert_true(plist.contains("<key>UIApplicationSupportsMultipleScenes</key>"))
  assert_false(plist.contains("<key>UISceneDelegateClassName</key>"))
  assert_true(plist.contains("<key>UIDeviceFamily</key>"))
  assert_true(plist.contains("<integer>1</integer>"))
  assert_true(plist.contains("<integer>2</integer>"))
  assert_true(plist.contains("<key>UISupportedInterfaceOrientations</key>"))
  assert_true(plist.contains("UIInterfaceOrientationPortrait"))
  assert_true(plist.contains("UIInterfaceOrientationLandscapeRight"))
  assert_true(plist.contains("<key>MinimumOSVersion</key>"))
  assert_true(plist.contains("<key>CFBundleIcons</key>"))
  assert_true(plist.contains("<key>NSCameraUsageDescription</key>"))

  let app_out = @Pack.pack_ios_app(spec)
  assert_eq(app_out.format, "ios-app")
  assert_true(@CoreFfi.fs_is_file("\{app_out.artifact_path}/HelloIosExec"))
  assert_true(@CoreFfi.fs_is_file("\{app_out.artifact_path}/Info.plist"))
  assert_true(@CoreFfi.fs_is_file("\{app_out.artifact_path}/PkgInfo"))
  assert_true(
    @CoreFfi.fs_is_file("\{app_out.artifact_path}/embedded.mobileprovision"),
  )
  assert_true(@CoreFfi.fs_is_file("\{app_out.artifact_path}/Assets.car"))
  assert_true(
    @CoreFfi.fs_is_file("\{app_out.artifact_path}/AppIcon-1024x1024.png"),
  )
  assert_true(@CoreFfi.fs_is_file("\{app_out.artifact_path}/data/config.json"))

  let ipa_out = @Pack.pack_ios_ipa(spec)
  assert_eq(ipa_out.format, "ios-ipa")
  assert_eq(ipa_out.sha256.length(), 64)
  assert_true(@CoreFfi.fs_is_file(ipa_out.artifact_path))
  let ipa_entries = parse_zip_central_entries(
    @CoreFfi.fs_read_bytes(ipa_out.artifact_path),
  )
  assert_eq(ipa_entries.get("Payload/HelloIos.app/HelloIosExec"), Some(0o755))
  assert_eq(ipa_entries.get("Payload/HelloIos.app/Info.plist"), Some(0o644))
  assert_true(
    ipa_entries.get("Payload/HelloIos.app/embedded.mobileprovision") is Some(_),
  )
  assert_true(ipa_entries.get("Payload/HelloIos.app/Assets.car") is Some(_))
  assert_true(
    ipa_entries.get("Payload/HelloIos.app/AppIcon-1024x1024.png") is Some(_),
  )
  @CoreFfi.fs_remove_all(base)
}

///|
test "icon_png integration across macOS, Android, and Web packagers" {
  let base = "scratchpad/pack_icon_integration_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let icon_png = "\{base}/icon.png"
  @CoreFfi.fs_write_bytes(icon_png, test_png_bytes)

  // macOS
  let bin_path = "\{base}/hello_mac"
  if @CoreFfi.fs_is_file("/usr/bin/codesign") {
    let c_src = "\{base}/hello.c"
    @CoreFfi.fs_write_text(c_src, "int main(void) { return 0; }\n")
    let cc_res = @CoreFfi.exec("cc", [c_src, "-o", bin_path])
    assert_eq(cc_res.exit_code, 0)
  } else {
    @CoreFfi.fs_write_bytes(bin_path, build_minimal_macho_stub())
  }
  let mac_spec = @Pack.MacosPackSpec::new(
    app_name="IconMac",
    bundle_id="dev.opraying.iconmac",
    version="0.1.0",
    binary_path=bin_path,
    out_dir="\{base}/mac_dist",
    icon_png=Some(icon_png),
  )
  let mac_out = @Pack.pack_macos_app(mac_spec)
  assert_true(
    @CoreFfi.fs_is_file(
      "\{mac_out.artifact_path}/Contents/Resources/iconmac.icns",
    ),
  )
  let mac_plist = @CoreFfi.fs_read_text(
    "\{mac_out.artifact_path}/Contents/Info.plist",
  )
  assert_true(mac_plist.contains("<key>CFBundleIconFile</key>"))
  assert_true(mac_plist.contains("<string>iconmac.icns</string>"))
  if @CoreFfi.fs_is_file("/usr/bin/codesign") {
    let verify_mac = @CoreFfi.exec("codesign", [
      "--verify",
      "--strict",
      mac_out.artifact_path,
    ])
    assert_eq(verify_mac.exit_code, 0)
  }

  // Android
  let dummy_so = "\{base}/libicondroid.so"
  @CoreFfi.fs_write_bytes(dummy_so, build_minimal_android_elf64_so(183))
  let droid_spec = @Pack.AndroidPackSpec::new(
    app_name="IconDroid",
    package_id="dev.opraying.icondroid",
    lib_slug="icondroid",
    native_lib_path=dummy_so,
    out_dir="\{base}/droid_dist",
    keystore_cache_dir=Some("\{base}/ks_cache"),
    icon_png=Some(icon_png),
  )
  let droid_xml = @Pack.render_android_manifest(droid_spec)
  assert_true(droid_xml.contains("android:icon=\"@mipmap/ic_launcher\""))
  let has_android = try {
    ignore(@Pack.discover_android_tools(droid_spec))
    true
  } catch {
    _ => false
  }
  if has_android {
    let droid_out = @Pack.pack_android_apk(droid_spec)
    let apk_entries = parse_zip_central_entries(
      @CoreFfi.fs_read_bytes(droid_out.artifact_path),
    )
    let mut has_mipmap_icon = false
    for k in apk_entries.keys() {
      if k.contains("ic_launcher.png") {
        has_mipmap_icon = true
      }
    }
    assert_true(has_mipmap_icon)
  }

  // Web
  let js_path = "\{base}/app.js"
  @CoreFfi.fs_write_text(js_path, "console.log('icons');\n")
  let web_out_dir = "\{base}/web_dist"
  let web_spec = @Pack.WebPackSpec::new(
    app_name="IconWeb",
    slug="icon-web",
    js_path~,
    out_dir=web_out_dir,
    icon_png=Some(icon_png),
  )
  let web_out = @Pack.pack_web(web_spec)
  assert_true(@CoreFfi.fs_is_file("\{web_out_dir}/favicon.ico"))
  assert_true(@CoreFfi.fs_is_file("\{web_out_dir}/apple-touch-icon.png"))
  assert_true(@CoreFfi.fs_is_file("\{web_out_dir}/icon-192.png"))
  assert_true(@CoreFfi.fs_is_file("\{web_out_dir}/icon-512.png"))
  let web_html = @CoreFfi.fs_read_text(web_out.artifact_path)
  assert_true(web_html.contains("favicon.ico"))
  assert_true(web_html.contains("apple-touch-icon.png"))
  let web_manifest = @CoreFfi.fs_read_text(
    "\{web_out_dir}/manifest.webmanifest",
  )
  assert_true(web_manifest.contains("icon-192.png"))
  assert_true(web_manifest.contains("icon-512.png"))

  @CoreFfi.fs_remove_all(base)
}

///|
fn write_u16_le_buf(buf : FixedArray[Byte], off : Int32, v : Int32) -> Unit {
  buf[off] = (v & 0xFF).to_byte()
  buf[off + 1] = ((v >> 8) & 0xFF).to_byte()
}

///|
fn build_minimal_pe64_stub() -> Bytes {
  let buf : FixedArray[Byte] = FixedArray::make(0x400, b'\x00')
  buf[0] = b'M'
  buf[1] = b'Z'
  write_u32_le_buf(buf, 60, 0x80U) // e_lfanew
  buf[0x80] = b'P'
  buf[0x81] = b'E'
  let coff = 0x84
  write_u16_le_buf(buf, coff, 0x8664)
  write_u16_le_buf(buf, coff + 2, 1) // NumberOfSections
  write_u16_le_buf(buf, coff + 16, 0xF0) // SizeOfOptionalHeader
  write_u16_le_buf(buf, coff + 18, 0x0022)
  let opt = coff + 20
  write_u16_le_buf(buf, opt, 0x020b) // PE32+
  write_u32_le_buf(buf, opt + 16, 0x1000U)
  write_u32_le_buf(buf, opt + 32, 0x1000U) // SectionAlignment
  write_u32_le_buf(buf, opt + 36, 0x200U) // FileAlignment
  write_u32_le_buf(buf, opt + 56, 0x2000U) // SizeOfImage
  write_u32_le_buf(buf, opt + 60, 0x200U) // SizeOfHeaders
  write_u16_le_buf(buf, opt + 68, 3)
  write_u32_le_buf(buf, opt + 108, 16U)
  let sec0 = opt + 0xF0
  write_ascii_buf(buf, sec0, ".text")
  write_u32_le_buf(buf, sec0 + 8, 0x200U)
  write_u32_le_buf(buf, sec0 + 12, 0x1000U)
  write_u32_le_buf(buf, sec0 + 16, 0x200U)
  write_u32_le_buf(buf, sec0 + 20, 0x200U)
  write_u32_le_buf(buf, sec0 + 36, 0x60000020U)
  buf[0x200] = b'\xc3'
  Bytes::from_array(buf)
}

///|
fn bytes_contains_ascii(haystack : Bytes, needle : String) -> Bool {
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
test "pack_windows_zip self-contained winappsdk trims AI DLLs and embeds RT_MANIFEST #1" {
  let base = "scratchpad/pack_winappsdk_self_test"
  @CoreFfi.fs_remove_all(base)
  let rt = "\{base}/rt"
  @CoreFfi.fs_mkdir_all("\{rt}/Microsoft.UI.Xaml/Themes")
  let appx = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<Package xmlns=\"http://schemas.microsoft.com/appx/manifest/foundation/windows10\"><Identity Name=\"Microsoft.WindowsAppRuntime.1.8\" Publisher=\"CN=Microsoft Corporation\" Version=\"8000.994.2142.0\" ProcessorArchitecture=\"x64\" /><Extensions><Extension Category=\"windows.activatableClass.inProcessServer\"><InProcessServer><Path>Microsoft.ui.xaml.dll</Path><ActivatableClass ActivatableClassId=\"Microsoft.UI.Xaml.Application\" ThreadingModel=\"Both\" /></InProcessServer></Extension><Extension Category=\"windows.activatableClass.inProcessServer\"><InProcessServer><Path>onnxruntime.dll</Path><ActivatableClass ActivatableClassId=\"Microsoft.Windows.AI.Ort\" ThreadingModel=\"Both\" /></InProcessServer></Extension></Extensions></Package>"
  @CoreFfi.fs_write_text("\{rt}/AppxManifest.xml", appx)
  @CoreFfi.fs_write_bytes("\{rt}/Microsoft.WindowsAppRuntime.dll", b"MZ_RT")
  @CoreFfi.fs_write_bytes("\{rt}/Microsoft.ui.xaml.dll", b"MZ_XAML")
  @CoreFfi.fs_write_bytes("\{rt}/resources.pri", b"PRI_DATA")
  @CoreFfi.fs_write_bytes(
    "\{rt}/Microsoft.UI.Xaml/Themes/generic.xbf",
    b"XBF_DATA",
  )
  @CoreFfi.fs_write_bytes("\{rt}/onnxruntime.dll", b"MZ_ORT")
  @CoreFfi.fs_write_bytes("\{rt}/DirectML.dll", b"MZ_DML")
  @CoreFfi.fs_write_bytes("\{rt}/Foo.winmd", b"WINMD")
  @CoreFfi.fs_write_bytes("\{rt}/AppxSignature.p7x", b"SIG")

  let exe_bin = "\{base}/demo.exe"
  @CoreFfi.fs_write_bytes(exe_bin, build_minimal_pe64_stub())
  let spec = @Pack.WindowsPackSpec::new(
    app_name="Demo WinUI",
    slug="demo-winui",
    identity_name="dev.opraying.demowinui",
    version="0.1.0",
    arch="x64",
    binary_path=exe_bin,
    out_dir="\{base}/dist",
    min_os="10.0.19041",
    winappsdk_root=Some(rt),
    winappsdk_mode="self-contained",
    winappsdk_profile="ui",
  )
  let zip_out = @Pack.pack_windows_zip(spec)
  assert_true(@CoreFfi.fs_is_file(zip_out.artifact_path))

  let entries = parse_zip_central_entries(
    @CoreFfi.fs_read_bytes(zip_out.artifact_path),
  )
  assert_true(entries.get("demo-winui.exe") is Some(_))
  assert_true(entries.get("demo-winui.exe.manifest") is None)
  assert_true(entries.get("Microsoft.WindowsAppRuntime.dll") is Some(_))
  assert_true(entries.get("Microsoft.ui.xaml.dll") is Some(_))
  assert_true(entries.get("resources.pri") is Some(_))
  assert_true(entries.get("Microsoft.UI.Xaml/Themes/generic.xbf") is Some(_))
  assert_true(entries.get("onnxruntime.dll") is None)
  assert_true(entries.get("DirectML.dll") is None)
  assert_true(entries.get("Foo.winmd") is None)
  assert_true(entries.get("AppxManifest.xml") is None)
  assert_true(entries.get("AppxSignature.p7x") is None)

  // Inspect unpacked PE to confirm embedded RT_MANIFEST #1 contains XAML class and filters dropped AI DLL
  let unpacked = "\{base}/unpacked"
  @CoreFfi.fs_mkdir_all(unpacked)
  let ext_res = try {
    let r = @CoreFfi.exec("unzip", [
      "-o",
      zip_out.artifact_path,
      "demo-winui.exe",
      "-d",
      unpacked,
    ])
    r.exit_code
  } catch {
    _ => {
      let ps = "Expand-Archive -Path '\{zip_out.artifact_path}' -DestinationPath '\{unpacked}' -Force"
      @CoreFfi.exec("powershell", ["-NoProfile", "-Command", ps]).exit_code
    }
  }
  assert_eq(ext_res, 0)
  let exe_bytes = @CoreFfi.fs_read_bytes("\{unpacked}/demo-winui.exe")
  assert_true(bytes_contains_ascii(exe_bytes, "Microsoft.UI.Xaml.Application"))
  assert_false(bytes_contains_ascii(exe_bytes, "onnxruntime.dll"))

  // Also test framework MSIX writes PackageDependency & min_os without self-contained files
  let msix_spec = @Pack.WindowsPackSpec::new(
    app_name="Demo WinUI",
    slug="demo-winui",
    identity_name="dev.opraying.demowinui",
    publisher="CN=Opraying",
    version="0.1.0",
    arch="x64",
    binary_path=exe_bin,
    out_dir="\{base}/dist_msix",
    min_os="10.0.19041",
    winappsdk_root=Some(rt),
    winappsdk_mode="framework",
    winappsdk_profile="ui",
  )
  let msix_out = @Pack.pack_windows_msix(msix_spec)
  let msix_entries = parse_zip_central_entries(
    @CoreFfi.fs_read_bytes(msix_out.artifact_path),
  )
  assert_true(msix_entries.get("demo-winui.exe.manifest") is Some(_))
  assert_true(msix_entries.get("Microsoft.WindowsAppRuntime.dll") is None)

  let appx_xml = try {
    let r = @CoreFfi.exec("unzip", [
      "-p",
      msix_out.artifact_path,
      "AppxManifest.xml",
    ])
    assert_eq(r.exit_code, 0)
    r.stdout
  } catch {
    _ => {
      let ps =
        $|Add-Type -AssemblyName System.IO.Compression.FileSystem
        $|$z=[System.IO.Compression.ZipFile]::OpenRead('\{msix_out.artifact_path}')
        $|$r=New-Object IO.StreamReader($z.GetEntry('AppxManifest.xml').Open())
        $|$r.ReadToEnd()
        $|$r.Close()
        $|$z.Dispose()
      let r = @CoreFfi.exec("powershell", ["-NoProfile", "-Command", ps])
      assert_eq(r.exit_code, 0)
      r.stdout
    }
  }
  assert_true(appx_xml.contains("MinVersion=\"10.0.19041.0\""))
  assert_true(
    appx_xml.contains(
      "<PackageDependency Name=\"Microsoft.WindowsAppRuntime.1.8\" MinVersion=\"8000.994.2142.0\" Publisher=\"CN=Microsoft Corporation\" />",
    ),
  )

  @CoreFfi.fs_remove_all(base)
}

///|
test "DPI normalization, iOS hyphenated orientations, Windows framework-bootstrap & matrix guards, Linux StartupWMClass & wrapper, Android ELF guard" {
  // 1. Windows DPI normalization
  assert_eq(
    @Pack.normalize_win32_dpi_awareness("per-monitor-v2"),
    "PerMonitorV2",
  )
  assert_eq(@Pack.normalize_win32_dpi_awareness("per_monitor"), "PerMonitor")
  assert_eq(@Pack.normalize_win32_dpi_awareness("system"), "System")
  let base = "scratchpad/pack_contract_suite_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let pe_exe = "\{base}/app.exe"
  @CoreFfi.fs_write_bytes(pe_exe, build_minimal_pe64_stub())
  let win_man = @Pack.render_windows_manifest(
    @Pack.WindowsPackSpec::new(
      app_name="Contract Win",
      binary_path=pe_exe,
      out_dir="\{base}/win_out",
      dpi_awareness="per-monitor-v2",
    ),
  )
  assert_true(win_man.contains(">PerMonitorV2</dpiAwareness>"))

  // 2. framework-bootstrap zip packages Bootstrap.dll cleanly without activatableClass
  let rt = "\{base}/rt"
  @CoreFfi.fs_mkdir_all(rt)
  @CoreFfi.fs_write_text(
    "\{rt}/AppxManifest.xml",
    "<Package xmlns=\"http://schemas.microsoft.com/appx/manifest/foundation/windows10\"><Identity Name=\"Microsoft.WindowsAppRuntime.1.8\" Publisher=\"CN=Microsoft\" Version=\"8000.994.2142.0\" ProcessorArchitecture=\"x64\" /></Package>",
  )
  @CoreFfi.fs_write_bytes(
    "\{rt}/Microsoft.WindowsAppRuntime.Bootstrap.dll",
    b"MZ_BS",
  )
  @CoreFfi.fs_write_bytes("\{rt}/Microsoft.WindowsAppRuntime.dll", b"MZ_FULL")
  let bs_zip = @Pack.pack_windows_zip(
    @Pack.WindowsPackSpec::new(
      app_name="Boot Demo",
      slug="boot-demo",
      binary_path=pe_exe,
      out_dir="\{base}/win_bs",
      winappsdk_root=Some(rt),
      winappsdk_mode="framework-bootstrap",
    ),
  )
  let bs_entries = parse_zip_central_entries(
    @CoreFfi.fs_read_bytes(bs_zip.artifact_path),
  )
  assert_true(bs_entries.get("boot-demo.exe") is Some(_))
  assert_true(
    bs_entries.get("Microsoft.WindowsAppRuntime.Bootstrap.dll") is Some(_),
  )
  assert_true(bs_entries.get("Microsoft.WindowsAppRuntime.dll") is None)

  // 3. Matrix validation rejects invalid winappsdk_mode x format combinations
  let fw_zip_err = try {
    let _ = @Pack.pack_windows_zip(
      @Pack.WindowsPackSpec::new(
        app_name="Bad",
        binary_path=pe_exe,
        out_dir="\{base}/bad1",
        winappsdk_root=Some(rt),
        winappsdk_mode="framework",
      ),
    )
    ""
  } catch {
    @Pack.PackError(m) => m
  }
  assert_true(fw_zip_err.contains("framework"))

  let bs_msix_err = try {
    let _ = @Pack.pack_windows_msix(
      @Pack.WindowsPackSpec::new(
        app_name="Bad",
        binary_path=pe_exe,
        out_dir="\{base}/bad2",
        winappsdk_root=Some(rt),
        winappsdk_mode="framework-bootstrap",
      ),
    )
    ""
  } catch {
    @Pack.PackError(m) => m
  }
  assert_true(bs_msix_err.contains("framework-bootstrap"))

  // 4. iOS hyphenated orientations normalize to UIInterfaceOrientation*
  let ios_plist = @Pack.render_ios_info_plist(
    @Pack.IosPackSpec::new(
      app_name="OrientApp",
      bundle_id="dev.opraying.orient",
      version="1.0.0",
      binary_path=pe_exe,
      out_dir="\{base}/ios",
      orientations=["portrait", "landscape-left", "landscape-right"],
    ),
    [],
  )
  assert_true(
    ios_plist.contains("<string>UIInterfaceOrientationPortrait</string>"),
  )
  assert_true(
    ios_plist.contains("<string>UIInterfaceOrientationLandscapeLeft</string>"),
  )
  assert_true(
    ios_plist.contains("<string>UIInterfaceOrientationLandscapeRight</string>"),
  )

  // 5. Linux StartupWMClass and extra_libs wrapper
  let linux_bin = "\{base}/linux_bin"
  let extra_so = "\{base}/libextra.so"
  @CoreFfi.fs_write_bytes(linux_bin, b"ELF_BIN")
  @CoreFfi.fs_write_bytes(extra_so, b"ELF_SO")
  let lspec = @Pack.LinuxPackSpec::new(
    package_name="wm-demo",
    app_name="WM Demo",
    binary_path=linux_bin,
    out_dir="\{base}/linux",
    version="1.0.0",
    startup_wm_class="wm-demo-class",
    extra_libs=[(extra_so, "libextra.so")],
  )
  assert_true(
    @Pack.render_linux_desktop(lspec).contains("StartupWMClass=wm-demo-class"),
  )
  let deb_out = @Pack.pack_linux_deb(lspec)
  assert_true(@CoreFfi.fs_is_file(deb_out.artifact_path))

  // 6. Android ELF guard rejects ET_EXEC executable masquerading as .so
  let exec_elf : FixedArray[Byte] = FixedArray::make(64, b'\x00')
  exec_elf[0] = b'\x7f'
  exec_elf[1] = b'E'
  exec_elf[2] = b'L'
  exec_elf[3] = b'F'
  exec_elf[4] = b'\x02' // EI_CLASS = ELFCLASS64
  exec_elf[5] = b'\x01' // EI_DATA = little endian
  exec_elf[6] = b'\x01' // EI_VERSION = 1
  exec_elf[16] = b'\x02' // ET_EXEC = 2
  exec_elf[18] = b'\xb7' // EM_AARCH64 = 183
  let bad_so = "\{base}/not_shared.so"
  @CoreFfi.fs_write_bytes(bad_so, Bytes::from_array(exec_elf))
  let droid_err = try {
    let _ = @Pack.pack_android_apk(
      @Pack.AndroidPackSpec::new(
        app_name="BadElf",
        package_id="dev.opraying.badelf",
        lib_slug="badelf",
        native_lib_path=bad_so,
        out_dir="\{base}/droid",
      ),
    )
    ""
  } catch {
    @Pack.PackError(m) => m
  }
  assert_true(droid_err.contains("ET_DYN"))

  // 7. Android ELF guard rejects non-ELF payload cleanly (no bypass)
  let non_elf = "\{base}/not_elf.so"
  @CoreFfi.fs_write_bytes(non_elf, b"NOT_AN_ELF_BINARY")
  let non_elf_err = try {
    let _ = @Pack.pack_android_aab(
      @Pack.AndroidPackSpec::new(
        app_name="NonElf",
        package_id="dev.opraying.nonelf",
        lib_slug="nonelf",
        native_lib_path=non_elf,
        out_dir="\{base}/droid2",
      ),
    )
    ""
  } catch {
    @Pack.PackError(m) => m
  }
  assert_true(non_elf_err.contains("not a valid ELF"))

  // 8. RPM requires filters out Debian `|` alternatives
  let rpm_req = @Pack.infer_rpm_requires_from_elf(non_elf, [
    "libasound2 | libasound2t64", "gtk4",
  ])
  assert_eq(rpm_req, "gtk4")

  // 9. Apple bundle copy_tree preserves .framework symlinks without dereferencing
  let fw_src = "\{base}/assets_fw"
  @CoreFfi.fs_mkdir_all("\{fw_src}/Demo.framework/Versions/A")
  @CoreFfi.fs_write_bytes(
    "\{fw_src}/Demo.framework/Versions/A/Demo",
    b"\xcf\xfa\xed\xfe\x00\x00\x00\x00",
  )
  @CoreFfi.fs_symlink("A", "\{fw_src}/Demo.framework/Versions/Current")
  @CoreFfi.fs_symlink("Versions/Current/Demo", "\{fw_src}/Demo.framework/Demo")
  let mac_bin = "\{base}/mac_bin"
  @CoreFfi.fs_write_bytes(mac_bin, b"\xcf\xfa\xed\xfe\x00\x00\x00\x00")
  let mac_out = @Pack.pack_macos_app(
    @Pack.MacosPackSpec::new(
      app_name="SymApp",
      bundle_id="dev.opraying.symapp",
      version="1.0.0",
      binary_path=mac_bin,
      out_dir="\{base}/mac_sym",
      assets=[(fw_src, "Frameworks")],
      skip_codesign=true,
    ),
  )
  let copied_sym = "\{mac_out.artifact_path}/Contents/Resources/Frameworks/Demo.framework/Versions/Current"
  assert_true(@CoreFfi.fs_is_symlink(copied_sym))
  assert_eq(@CoreFfi.fs_read_link(copied_sym), "A")

  @CoreFfi.fs_remove_all(base)
}

///|
test "pack_web, pack_workerd, pack_node, pack_bun, and pack_hermes run Oxc + Rolldown" {
  let base = "scratchpad/pack_multi_js_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)
  @CoreFfi.fs_write_text(
    "\{base}/helper.js",
    "export function greet(name) { return 'hello ' + name; }\nexport function unusedHelper() { return 999; }\n",
  )
  @CoreFfi.fs_write_text(
    "\{base}/entry.js",
    "import { greet } from './helper.js';\nexport default { fetch() { return greet('world'); } };\n",
  )
  @CoreFfi.fs_write_text("\{base}/vars.css", ":root { --accent: #ff0000; }\n")
  @CoreFfi.fs_write_text(
    "\{base}/app.css",
    "@import \"./vars.css\";\n/* base comment */\nbody { color: #111111; & .card { margin: 8px; } }\n",
  )

  // 1. Web (Rolldown + Oxc minify + Lightning CSS @import/minify + COOP/COEP _headers)
  let web_out = @Pack.pack_web(
    @Pack.WebPackSpec::new(
      app_name="MultiWeb",
      slug="multiweb",
      js_path="\{base}/entry.js",
      project_dir=base,
      out_dir="\{base}/out_web",
      css_files=["app.css"],
      css_targets=["chrome >= 90"],
      coop_coep=true,
      js_opts=@Pack.JsBuildOptions::default(release=true),
    ),
  )
  assert_eq(web_out.format, "web")
  let html = @CoreFfi.fs_read_text(web_out.artifact_path)
  assert_true(html.contains("<link rel=\"stylesheet\" href=\"./multiweb.0."))
  assert_true(@CoreFfi.fs_is_file("\{base}/out_web/_headers"))
  assert_true(@CoreFfi.fs_is_file("\{base}/out_web/web.manifest.json"))
  let web_manifest_txt = @CoreFfi.fs_read_text(
    "\{base}/out_web/web.manifest.json",
  )
  assert_true(web_manifest_txt.contains("\"entry\": \"multiweb."))
  assert_true(web_manifest_txt.contains("\"format\": \"esm\""))
  assert_true(web_manifest_txt.contains("\"multiweb.0."))
  let mut emitted_css_path = ""
  for f in web_out.extra_files {
    if f.contains("multiweb.0.") && f.has_suffix(".css") {
      emitted_css_path = f
      break
    }
  }
  assert_false(emitted_css_path.is_empty())
  let emitted_css = @CoreFfi.fs_read_text(emitted_css_path)
  assert_false(emitted_css.contains("@import"))
  assert_false(emitted_css.contains("base comment"))
  assert_true(emitted_css.contains("#111"))
  assert_true(emitted_css.contains("body .card"))
  let headers = @CoreFfi.fs_read_text("\{base}/out_web/_headers")
  assert_true(headers.contains("Cross-Origin-Opener-Policy: same-origin"))

  // 1b. Web with custom index.html template auto-rewriting script, local CSS, inline <style>, & JS CSS import
  @CoreFfi.fs_write_text(
    "\{base}/mod.css",
    ".mod-box { color: #ffffff; }\n",
  )
  @CoreFfi.fs_write_text(
    "\{base}/entry_css.js",
    "import './mod.css';\nimport { greet } from './helper.js';\nexport default { fetch() { return greet('css'); } };\n",
  )
  @CoreFfi.fs_write_text(
    "\{base}/index.html",
    "<!doctype html><html><head><link rel=\"stylesheet\" href=\"./app.css\" /><style>/* inline */ #app { height: 100%; }</style></head><body><div id=\"app\"></div><script src=\"./old-bundle.js\"></script></body></html>\n",
  )
  let tpl_out = @Pack.pack_web(
    @Pack.WebPackSpec::new(
      app_name="TplWeb",
      slug="tplweb",
      js_path="\{base}/entry_css.js",
      project_dir=base,
      out_dir="\{base}/out_web_tpl",
      html_template=Some("\{base}/index.html"),
      css_targets=["chrome >= 90"],
      js_opts=@Pack.JsBuildOptions::default(release=true),
    ),
  )
  let tpl_html = @CoreFfi.fs_read_text(tpl_out.artifact_path)
  assert_true(tpl_html.contains("#app{height:100%}"))
  assert_false(tpl_html.contains("/* inline */"))
  assert_true(
    tpl_html.contains("<link rel=\"stylesheet\" href=\"./tplweb.tpl0."),
  )
  assert_true(
    tpl_html.contains("<link rel=\"stylesheet\" href=\"./tplweb.bundle."),
  )
  assert_true(tpl_html.contains("<script type=\"module\" src=\"./tplweb."))
  assert_false(tpl_html.contains("old-bundle.js"))
  assert_true(tpl_html.contains("manifest.webmanifest"))
  let tpl_manifest_txt = @CoreFfi.fs_read_text(
    "\{base}/out_web_tpl/web.manifest.json",
  )
  assert_true(tpl_manifest_txt.contains("tplweb.bundle."))
  assert_true(tpl_manifest_txt.contains("tplweb.tpl0."))

  // 2. Cloudflare workerd (worker.mjs + wrangler.toml)
  let w_out = @Pack.pack_workerd(
    @Pack.JsRuntimePackSpec::new(
      app_name="MultiWorker",
      slug="multiworker",
      entry_path="\{base}/entry.js",
      project_dir=base,
      out_dir="\{base}/out_workerd",
      js_opts=@Pack.JsBuildOptions::default(release=true),
    ),
  )
  assert_eq(w_out.format, "worker")
  let w_js = @CoreFfi.fs_read_text(w_out.artifact_path)
  assert_true(w_js.contains("export"))
  assert_false(w_js.contains("unusedHelper"))
  let wrangler = @CoreFfi.fs_read_text("\{base}/out_workerd/wrangler.toml")
  assert_true(wrangler.contains("main = \"worker.mjs\""))
  assert_true(wrangler.contains("nodejs_compat"))

  // 2b. Cloudflare workerd with entry.mjs wrapper auto-merged into single worker.mjs
  @CoreFfi.fs_write_text(
    "\{base}/worker.js",
    "globalThis.__mbt_cf_fetch = async () => 'ssr-ok';\n",
  )
  @CoreFfi.fs_write_text(
    "\{base}/worker_entry.mjs",
    "import './worker.js';\nexport default { async fetch(req) { return globalThis.__mbt_cf_fetch(req); } };\n",
  )
  let w_wrap = @Pack.pack_workerd(
    @Pack.JsRuntimePackSpec::new(
      app_name="WrappedWorker",
      slug="wrappedworker",
      entry_path="\{base}/worker.js",
      entry_wrapper=Some("\{base}/worker_entry.mjs"),
      project_dir=base,
      out_dir="\{base}/out_workerd_wrap",
      js_opts=@Pack.JsBuildOptions::default(release=true),
    ),
  )
  let w_wrap_js = @CoreFfi.fs_read_text(w_wrap.artifact_path)
  assert_true(w_wrap_js.contains("__mbt_cf_fetch"))
  assert_true(w_wrap_js.contains("export"))
  assert_false(@CoreFfi.fs_is_dir("\{base}/out_workerd_wrap/.mx_workerd_stage"))

  // 3. Node (ESM + package.json)
  let n_out = @Pack.pack_node(
    @Pack.JsRuntimePackSpec::new(
      app_name="MultiNode",
      slug="multinode",
      entry_path="\{base}/entry.js",
      project_dir=base,
      out_dir="\{base}/out_node",
      js_opts=@Pack.JsBuildOptions::default(release=true),
    ),
  )
  assert_eq(n_out.format, "esm")
  assert_true(@CoreFfi.fs_is_file("\{base}/out_node/package.json"))

  // 4. Bun (ESM explicit + default AOT bytecode when bun is available)
  let b_out = @Pack.pack_bun(
    @Pack.JsRuntimePackSpec::new(
      app_name="MultiBun",
      slug="multibun",
      entry_path="\{base}/entry.js",
      project_dir=base,
      out_dir="\{base}/out_bun_esm",
      format="esm",
      bun_bytecode=false,
      js_opts=@Pack.JsBuildOptions::default(release=true),
    ),
  )
  assert_eq(b_out.format, "esm")
  assert_true(@CoreFfi.fs_is_file(b_out.artifact_path))
  if @Pack.discover_bun_bin() is Some(_) {
    let b_aot = @Pack.pack_bun(
      @Pack.JsRuntimePackSpec::new(
        app_name="MultiBunAot",
        slug="multibunaot",
        entry_path="\{base}/entry.js",
        project_dir=base,
        out_dir="\{base}/out_bun_aot",
        js_opts=@Pack.JsBuildOptions::default(release=true),
      ),
    )
    assert_eq(b_aot.format, "bytecode")
    assert_true(@CoreFfi.fs_is_file(b_aot.artifact_path))
    assert_true(@CoreFfi.fs_is_file("\{b_aot.artifact_path}.jsc"))
  }

  // 5. Hermes (LowerEsm IIFE script, jsbundle)
  let h_out = @Pack.pack_hermes(
    @Pack.JsRuntimePackSpec::new(
      app_name="MultiHermes",
      slug="multihermes",
      entry_path="\{base}/entry.js",
      project_dir=base,
      out_dir="\{base}/out_hermes",
      format="jsbundle",
      hermes_bytecode=false,
      js_opts=@Pack.JsBuildOptions::default(release=false),
    ),
  )
  assert_eq(h_out.format, "jsbundle")
  let h_js = @CoreFfi.fs_read_text(h_out.artifact_path)
  assert_false(h_js.contains("export "))
  assert_true(h_js.has_prefix("(function(){"))

  @CoreFfi.fs_remove_all(base)
}
