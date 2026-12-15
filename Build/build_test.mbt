///|
test "compute_target_dir isolation with and without MOON_WORK" {
  assert_eq(
    @Build.compute_target_dir(
      "/ws/app",
      Some("/cache/workspaces/core/moon.work"),
      @Shim.TargetTriple::AndroidArm64,
    ),
    "/cache/workspaces/core/_build/xtool/android-arm64",
  )
  assert_eq(
    @Build.compute_target_dir(
      "/ws/app",
      Some("/cache/workspaces/core"),
      @Shim.TargetTriple::LinuxX86_64,
    ),
    "/cache/workspaces/core/_build/xtool/linux-x86_64",
  )
  assert_eq(
    @Build.compute_target_dir("/ws/app", None, @Shim.TargetTriple::MacosArm64),
    "/ws/app/_build/xtool/macos-arm64",
  )
  assert_eq(
    @Build.compute_target_dir("/ws/app", None, @Shim.TargetTriple::Web),
    "/ws/app/_build/xtool/web",
  )
}

///|
test "BuildPlan validation" {
  let valid : @Build.BuildPlan = {
    project_dir: "/ws/app",
    entry_pkg: ".",
    target: @Shim.TargetTriple::MacosArm64,
    release: true,
    opt_size: false,
    min_os: "14.0",
    min_glibc: "2.28",
    android_min_sdk: 26,
    windows_subsystem: "",
    stub_libs: [],
    use_ccache: true,
  }
  assert_eq(@Build.validate_build_plan(valid), None)

  let empty_dir : @Build.BuildPlan = { ..valid, project_dir: "  ", }
  assert_true(@Build.validate_build_plan(empty_dir) is Some(_))

  let empty_pkg : @Build.BuildPlan = { ..valid, entry_pkg: "", }
  assert_true(@Build.validate_build_plan(empty_pkg) is Some(_))

  let bad_api : @Build.BuildPlan = {
    ..valid,
    target: @Shim.TargetTriple::AndroidArm64,
    android_min_sdk: 19,
  }
  assert_true(@Build.validate_build_plan(bad_api) is Some(_))
}

///|
test "build_shim_manifest for macos-arm64, android-arm64, linux-x86_64" {
  let mac_plan : @Build.BuildPlan = {
    project_dir: "/ws/app",
    entry_pkg: ".",
    target: @Shim.TargetTriple::MacosArm64,
    release: true,
    opt_size: false,
    min_os: "14.0",
    min_glibc: "2.28",
    android_min_sdk: 26,
    windows_subsystem: "",
    stub_libs: [],
    use_ccache: true,
  }
  let mac_m = @Build.build_shim_manifest(
    mac_plan, "/Library/Developer/CommandLineTools/usr/bin/clang", "/usr/bin/ar",
    "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk", "/usr/bin/ccache", "",
  )
  assert_eq(mac_m.target_id, "macos-arm64")
  assert_eq(mac_m.dumpmachine, "arm64-apple-macos14.0")
  assert_eq(mac_m.common_flags, [
    "-target", "arm64-apple-macos14.0", "-isysroot", "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk",
  ])
  assert_true(mac_m.link_flags.contains("-Wl,-dead_strip"))
  assert_eq(mac_m.ccache_bin, "/usr/bin/ccache")

  let mac_dbg = @Build.build_shim_manifest(
    @Build.BuildPlan::new(
      project_dir="/ws/app",
      entry_pkg=".",
      target=@Shim.TargetTriple::MacosArm64,
      release=false,
      min_os="14.0",
    ),
    "/Library/Developer/CommandLineTools/usr/bin/clang",
    "/usr/bin/ar",
    "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk",
    "/usr/bin/ccache",
    "",
  )
  assert_true(mac_dbg.compile_flags.contains("-g"))
  assert_false(mac_dbg.link_flags.contains("-Wl,-dead_strip"))

  let mac_size = @Build.build_shim_manifest(
    @Build.BuildPlan::new(
      project_dir="/ws/app",
      entry_pkg=".",
      target=@Shim.TargetTriple::MacosArm64,
      opt_size=true,
      min_os="14.0",
    ),
    "/Library/Developer/CommandLineTools/usr/bin/clang",
    "/usr/bin/ar",
    "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk",
    "/usr/bin/ccache",
    "",
  )
  assert_true(mac_size.compile_flags.contains("-Os"))
  assert_true(mac_size.strip_flags.contains("-O2"))
  assert_true(mac_size.link_flags.contains("-Wl,-dead_strip"))

  let android_plan : @Build.BuildPlan = {
    project_dir: "/ws/app",
    entry_pkg: ".",
    target: @Shim.TargetTriple::AndroidArm64,
    release: true,
    opt_size: false,
    min_os: "",
    min_glibc: "2.28",
    android_min_sdk: 26,
    windows_subsystem: "",
    stub_libs: [],
    use_ccache: false,
  }
  let android_m = @Build.build_shim_manifest(
    android_plan, "/opt/ndk/aarch64-linux-android26-clang", "/opt/ndk/llvm-ar", "/opt/ndk",
    "/usr/bin/ccache", "/cache/include/android26-compat.h",
  )
  assert_eq(android_m.target_id, "android-arm64")
  assert_eq(android_m.dumpmachine, "aarch64-unknown-linux-android26")
  assert_eq(android_m.ccache_bin, "")
  assert_true(android_m.link_flags.contains("-Wl,-z,max-page-size=16384"))
  assert_eq(android_m.compat_env_c_flags, [
    "-include", "/cache/include/android26-compat.h",
  ])

  let linux_plan : @Build.BuildPlan = {
    project_dir: "/ws/app",
    entry_pkg: ".",
    target: @Shim.TargetTriple::LinuxX86_64,
    release: true,
    opt_size: false,
    min_os: "",
    min_glibc: "2.28",
    android_min_sdk: 26,
    windows_subsystem: "",
    stub_libs: ["/cache/stubs/libgtk-4.so.1"],
    use_ccache: true,
  }
  let linux_m = @Build.build_shim_manifest(
    linux_plan, "/nix/store/zig/bin/zig", "/nix/store/zig/bin/zig", "", "/usr/bin/ccache",
    "",
  )
  assert_eq(linux_m.target_id, "linux-x86_64")
  assert_eq(linux_m.dumpmachine, "x86_64-unknown-linux-gnu")
  assert_eq(linux_m.cc_prefix_args, ["cc", "-target", "x86_64-linux-gnu.2.28"])
  assert_true(linux_m.link_flags.contains("-Wl,--gc-sections"))
  assert_true(linux_m.link_flags.contains("-lunwind"))
  assert_true(linux_m.strip_flags.contains("-rdynamic"))
  assert_eq(linux_m.stub_libs, ["/cache/stubs/libgtk-4.so.1"])

  let win_plan = @Build.BuildPlan::new(
    project_dir="/ws/app",
    entry_pkg=".",
    target=@Shim.TargetTriple::WindowsX86_64,
    release=true,
    stub_libs=["/ws/app/app.res"],
  )
  let win_m = @Build.build_shim_manifest(
    win_plan, "/nix/store/zig/bin/zig", "/nix/store/zig/bin/zig", "", "/usr/bin/ccache",
    "",
  )
  assert_eq(win_m.target_id, "windows-x86_64")
  assert_eq(win_m.dumpmachine, "x86_64-windows-gnu")
  assert_eq(win_m.cc_prefix_args, ["cc", "-target", "x86_64-windows-gnu"])
  assert_true(win_m.compile_flags.contains("-fno-sanitize=undefined"))
  assert_true(win_m.runtime_c_flags.contains("-D_MSC_VER=1930"))
  assert_true(win_m.runtime_c_flags.contains("-fms-extensions"))
  assert_true(win_m.link_flags.contains("-lws2_32"))
  assert_true(win_m.link_flags.contains("-ldbghelp"))
  assert_true(win_m.strip_flags.contains("-DMOONBIT_ALLOW_STACKTRACE"))
  assert_true(win_m.strip_flags.contains("-lm"))
  assert_eq(win_m.stub_libs, ["/ws/app/app.res"])
}

///|
async test "toolchain discovery smoke checks" {
  // On macOS host we expect CommandLineTools/Xcode clang + SDK to be discoverable.
  if @CoreFfi.fs_is_file("/usr/bin/xcrun") {
    let apple = @Build.discover_apple_cc()
    assert_true(apple is Some(_))
  } else {
    let _ = @Build.discover_apple_cc()
  }

  // Verify resolve_moon_work respects MOON_WORK=off when running under moon test.
  if @env.get_env_var("MOON_WORK") == Some("off") {
    assert_eq(@Build.resolve_moon_work("."), None)
  } else {
    let _ = @Build.resolve_moon_work(".")
  }

  // Verify zig / llvm / ccache / host-cc probes run without crashing.
  let _ = @Build.discover_zig()
  let _ = @Build.discover_llvm_bin("llvm-ifs")
  let _ = @Build.discover_ccache()
  let _ = @Build.discover_host_linux_cc()
  let _ = @Build.discover_host_windows_cc()
}
