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
test "pack_macos_app creates signed .app bundle in scratchpad" {
  let base = "scratchpad/pack_macos_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  // Compile a tiny valid Mach-O executable using clang or copy /bin/echo?
  // Copying /bin/echo? On macOS /bin/echo is SIP-protected/signed; let's compile a 2-line C binary if cc exists, else copy.
  let c_src = "\{base}/hello.c"
  let bin_path = "\{base}/hello_bin"
  @CoreFfi.fs_write_text(c_src, "int main(void) { return 0; }\n")
  let cc_res = @CoreFfi.exec("cc", [c_src, "-o", bin_path])
  assert_eq(cc_res.exit_code, 0)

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

  let verify = @CoreFfi.exec("codesign", [
    "--verify",
    "--strict",
    out.artifact_path,
  ])
  assert_eq(verify.exit_code, 0)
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
test "pack_android_apk builds 16KB aligned signed APK when Android SDK is present" {
  let base = "scratchpad/pack_android_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)

  let dummy_so = "\{base}/libdemo.so"
  @CoreFfi.fs_write_text(dummy_so, "\u007fELF_ANDROID_SO_PAYLOAD")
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

  let tools = @Pack.discover_android_tools(spec)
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
  )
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
