///|
test "parse_target and target helpers" {
  assert_eq(
    @Shim.parse_target("macos-arm64"),
    Some(@Shim.TargetTriple::MacosArm64),
  )
  assert_eq(
    @Shim.parse_target("MACOS-X86_64"),
    Some(@Shim.TargetTriple::MacosX86_64),
  )
  assert_eq(@Shim.parse_target("ios-arm64"), Some(@Shim.TargetTriple::IosArm64))
  assert_eq(
    @Shim.parse_target("ios-sim-arm64"),
    Some(@Shim.TargetTriple::IosSimArm64),
  )
  assert_eq(
    @Shim.parse_target("android-arm64"),
    Some(@Shim.TargetTriple::AndroidArm64),
  )
  assert_eq(
    @Shim.parse_target("android-x86_64"),
    Some(@Shim.TargetTriple::AndroidX86_64),
  )
  assert_eq(
    @Shim.parse_target("linux-x86_64"),
    Some(@Shim.TargetTriple::LinuxX86_64),
  )
  assert_eq(
    @Shim.parse_target("linux-arm64"),
    Some(@Shim.TargetTriple::LinuxArm64),
  )
  assert_eq(
    @Shim.parse_target("windows-x86_64"),
    Some(@Shim.TargetTriple::WindowsX86_64),
  )
  assert_eq(
    @Shim.parse_target("windows-arm64"),
    Some(@Shim.TargetTriple::WindowsArm64),
  )
  assert_eq(@Shim.parse_target("web"), Some(@Shim.TargetTriple::Web))
  assert_eq(@Shim.parse_target("browser"), Some(@Shim.TargetTriple::Web))
  assert_eq(@Shim.parse_target("workerd"), Some(@Shim.TargetTriple::Workerd))
  assert_eq(@Shim.parse_target("cf-worker"), Some(@Shim.TargetTriple::Workerd))
  assert_eq(@Shim.parse_target("node"), Some(@Shim.TargetTriple::Node))
  assert_eq(@Shim.parse_target("bun"), Some(@Shim.TargetTriple::Bun))
  assert_eq(@Shim.parse_target("hermes"), Some(@Shim.TargetTriple::Hermes))
  assert_eq(@Shim.parse_target("tsn"), Some(@Shim.TargetTriple::Tsn))
  assert_eq(@Shim.parse_target("unknown-triple"), None)
  assert_true(@Shim.is_js_target(Web))
  assert_true(@Shim.is_js_target(Workerd))
  assert_true(@Shim.is_js_target(Node))
  assert_true(@Shim.is_js_target(Bun))
  assert_true(@Shim.is_js_target(Hermes))
  assert_true(@Shim.is_js_target(Tsn))
  assert_false(@Shim.is_js_target(MacosArm64))
  assert_eq(@Shim.target_id(Workerd), "workerd")
  assert_eq(@Shim.target_family(Hermes), "hermes")
  assert_eq(@Shim.target_arch(Workerd), "js")

  assert_eq(@Shim.target_id(AndroidArm64), "android-arm64")
  assert_eq(@Shim.target_family(IosSimArm64), "ios")
  assert_eq(@Shim.target_family(WindowsX86_64), "windows")
  assert_eq(@Shim.target_dumpmachine(LinuxX86_64), "x86_64-unknown-linux-gnu")
  assert_eq(@Shim.target_arch(LinuxArm64), "arm64")
  assert_eq(@Shim.target_arch(Web), "wasm32")
}

///|
test "ShimManifest JSON round-trip" {
  let manifest : @Shim.ShimManifest = {
    target_id: "android-arm64",
    dumpmachine: "aarch64-unknown-linux-android26",
    cc_bin: "/opt/ndk/bin/aarch64-linux-android26-clang",
    ar_bin: "/opt/ndk/bin/llvm-ar",
    cc_prefix_args: [],
    common_flags: ["-fPIC"],
    compile_flags: ["-g1", "-ffunction-sections", "-fdata-sections"],
    runtime_c_flags: [],
    link_flags: ["-Wl,-z,max-page-size=16384", "-Wl,--gc-sections"],
    strip_flags: ["-rdynamic", "libbacktrace.a"],
    strip_flag_pairs: ["-arch", "-framework"],
    stub_libs: [],
    ccache_bin: "/usr/local/bin/ccache",
    compat_env_c_flags: ["-include", "android26-compat.h"],
    log_file: "scratchpad/shim.jsonl",
  }
  let encoded = @Shim.shim_manifest_to_json(manifest)
  let decoded = @Shim.shim_manifest_from_json(encoded)
  assert_eq(decoded, Some(manifest))
  assert_eq(@Shim.shim_manifest_from_json("{}"), None)

  // Backward-compatible parsing when runtime_c_flags is omitted in older JSON manifests.
  let legacy_json =
    #|{
    #|  "target_id": "linux-x86_64",
    #|  "cc_bin": "/usr/bin/zig"
    #|}
  match @Shim.shim_manifest_from_json(legacy_json) {
    Some(legacy) => assert_eq(legacy.runtime_c_flags, [])
    None => fail("expected legacy manifest without runtime_c_flags to parse")
  }
}

///|
test "inner ccache ordering and probe bypass" {
  let manifest : @Shim.ShimManifest = {
    target_id: "linux-x86_64",
    dumpmachine: "x86_64-unknown-linux-gnu",
    cc_bin: "/opt/zig/bin/zig",
    ar_bin: "/opt/zig/bin/zig",
    cc_prefix_args: ["cc", "-target", "x86_64-linux-gnu.2.28"],
    common_flags: [],
    compile_flags: ["-ffunction-sections", "-fno-sanitize=undefined"],
    runtime_c_flags: [],
    link_flags: ["-fno-sanitize=undefined"],
    strip_flags: ["-rdynamic", "-DMOONBIT_ALLOW_STACKTRACE", "libbacktrace.a"],
    strip_flag_pairs: ["-arch"],
    stub_libs: ["stubs/libgtk-4.so.1"],
    ccache_bin: "/usr/bin/ccache",
    compat_env_c_flags: [],
    log_file: "",
  }

  // 1. Static -dumpmachine probe bypasses cc and ccache
  let (exe_dm, argv_dm, probe_dm) = @Shim.build_cc_argv(manifest, [
    "-dumpmachine",
  ])
  assert_true(probe_dm)
  assert_eq(exe_dm, "")
  assert_eq(argv_dm, ["x86_64-unknown-linux-gnu"])

  // 2. --version probe forwards to zig cc -target ... without ccache
  let (exe_ver, argv_ver, probe_ver) = @Shim.build_cc_argv(manifest, [
    "--version",
  ])
  assert_true(probe_ver)
  assert_eq(exe_ver, "/opt/zig/bin/zig")
  assert_eq(argv_ver, ["cc", "-target", "x86_64-linux-gnu.2.28", "--version"])

  // 3. -c compile wraps ccache AFTER expanding cc_prefix_args (-target ...)
  let (exe_c, argv_c, probe_c) = @Shim.build_cc_argv(manifest, [
    "-c", "-O2", "-DMOONBIT_ALLOW_STACKTRACE", "foo.c", "-o", "foo.o",
  ])
  assert_false(probe_c)
  assert_eq(exe_c, "/usr/bin/ccache")
  assert_eq(argv_c, [
    "/opt/zig/bin/zig", "cc", "-target", "x86_64-linux-gnu.2.28", "-ffunction-sections",
    "-fno-sanitize=undefined", "-c", "-O2", "foo.c", "-o", "foo.o",
  ])

  // 4. Link never wraps ccache, strips -rdynamic and */libbacktrace.a, appends stub_libs
  let (exe_l, argv_l, probe_l) = @Shim.build_cc_argv(manifest, [
    "-rdynamic", "-arch", "arm64", "-o", "app.exe", "foo.o", "/nix/store/moon/lib/libbacktrace.a",
  ])
  assert_false(probe_l)
  assert_eq(exe_l, "/opt/zig/bin/zig")
  assert_eq(argv_l, [
    "cc", "-target", "x86_64-linux-gnu.2.28", "-fno-sanitize=undefined", "-o", "app.exe",
    "foo.o", "stubs/libgtk-4.so.1",
  ])
}

///|
test "android 16KB page size and env.c compat injection" {
  let manifest : @Shim.ShimManifest = {
    target_id: "android-arm64",
    dumpmachine: "aarch64-unknown-linux-android26",
    cc_bin: "/opt/ndk/aarch64-linux-android26-clang",
    ar_bin: "/opt/ndk/llvm-ar",
    cc_prefix_args: [],
    common_flags: ["-fPIC"],
    compile_flags: ["-g1", "-funwind-tables"],
    runtime_c_flags: [],
    link_flags: ["-Wl,-z,max-page-size=16384", "-Wl,--gc-sections"],
    strip_flags: ["-rdynamic", "libbacktrace.a"],
    strip_flag_pairs: ["-arch"],
    stub_libs: [],
    ccache_bin: "",
    compat_env_c_flags: ["-include", "/cache/android26-compat.h"],
    log_file: "",
  }

  let (exe_env, argv_env, _) = @Shim.build_cc_argv(manifest, [
    "-c", "/nix/store/moon/lib/runtime/env.c", "-o", "runtime-env.o",
  ])
  assert_eq(exe_env, "/opt/ndk/aarch64-linux-android26-clang")
  assert_eq(argv_env, [
    "-fPIC", "-g1", "-funwind-tables", "-include", "/cache/android26-compat.h", "-c",
    "/nix/store/moon/lib/runtime/env.c", "-o", "runtime-env.o",
  ])

  let (_, argv_link, _) = @Shim.build_cc_argv(manifest, [
    "-o", "hello.exe", "hello.o", "libruntime.a",
  ])
  assert_true(argv_link.contains("-Wl,-z,max-page-size=16384"))
}

///|
test "apple isysroot and target flags" {
  let manifest : @Shim.ShimManifest = {
    target_id: "macos-arm64",
    dumpmachine: "arm64-apple-macos14.0",
    cc_bin: "/Library/Developer/CommandLineTools/usr/bin/clang",
    ar_bin: "/usr/bin/ar",
    cc_prefix_args: [],
    common_flags: [
      "-target", "arm64-apple-macos14.0", "-isysroot", "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk",
    ],
    compile_flags: [],
    runtime_c_flags: [],
    link_flags: [],
    strip_flags: [],
    strip_flag_pairs: [],
    stub_libs: [],
    ccache_bin: "/usr/bin/ccache",
    compat_env_c_flags: [],
    log_file: "",
  }
  let (exe, argv, is_probe) = @Shim.build_cc_argv(manifest, [
    "-c", "main.c", "-o", "main.o",
  ])
  assert_false(is_probe)
  assert_eq(exe, "/usr/bin/ccache")
  assert_eq(argv, [
    "/Library/Developer/CommandLineTools/usr/bin/clang", "-target", "arm64-apple-macos14.0",
    "-isysroot", "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk", "-c", "main.c",
    "-o", "main.o",
  ])
}

///|
test "windows-gnu runtime_c_flags, stacktrace strip, bare .lib rewrite, and stub_libs" {
  let manifest : @Shim.ShimManifest = {
    target_id: "windows-x86_64",
    dumpmachine: "x86_64-windows-gnu",
    cc_bin: "/opt/zig/bin/zig",
    ar_bin: "/opt/zig/bin/zig",
    cc_prefix_args: ["cc", "-target", "x86_64-windows-gnu"],
    common_flags: [],
    compile_flags: [
      "-ffunction-sections", "-fdata-sections", "-fno-sanitize=undefined",
    ],
    runtime_c_flags: [
      "-D_MSC_VER=1930", "-D_MSC_EXTENSIONS", "-D__CRT__NO_INLINE=1", "-DSO_REUSE_MULTICASTPORT=0x3007",
      "-fms-extensions", "-Wno-unknown-pragmas",
    ],
    link_flags: ["-fno-sanitize=undefined", "-Wl,--gc-sections", "-lws2_32"],
    strip_flags: ["-lm", "-lpthread", "-ldl", "-rdynamic", "libbacktrace.a"],
    strip_flag_pairs: ["-arch"],
    stub_libs: ["app.res", "vendor/custom.lib"],
    ccache_bin: "",
    compat_env_c_flags: [],
    log_file: "",
  }

  // Runtime C files receive runtime_c_flags and strip -DMOONBIT_ALLOW_STACKTRACE.
  let (_, argv_rt, _) = @Shim.build_cc_argv(manifest, [
    "-c", "-O2", "-DMOONBIT_ALLOW_STACKTRACE", "/moon/lib/runtime/runtime.c", "-o",
    "runtime.o",
  ])
  assert_true(argv_rt.contains("-D_MSC_VER=1930"))
  assert_true(argv_rt.contains("-fms-extensions"))
  assert_false(argv_rt.contains("-DMOONBIT_ALLOW_STACKTRACE"))

  // Regular user C files do NOT receive runtime_c_flags.
  let (_, argv_user, _) = @Shim.build_cc_argv(manifest, [
    "-c", "-O2", "src/ffi.c", "-o", "ffi.o",
  ])
  assert_false(argv_user.contains("-D_MSC_VER=1930"))
  assert_false(argv_user.contains("-fms-extensions"))

  // Link rewrites bare *.lib to -l<lower>, preserves path-qualified .lib, and appends stub_libs.
  let (_, argv_link, _) = @Shim.build_cc_argv(manifest, [
    "-arch", "arm64", "-lm", "-lpthread", "-o", "app.exe", "main.o", "User32.lib",
    "deps/helper.lib", "/moon/lib/libbacktrace.a",
  ])
  assert_eq(argv_link, [
    "cc", "-target", "x86_64-windows-gnu", "-fno-sanitize=undefined", "-Wl,--gc-sections",
    "-lws2_32", "-o", "app.exe", "main.o", "-luser32", "deps/helper.lib", "app.res",
    "vendor/custom.lib",
  ])
}

///|
test "windows-msvc clang link rewrites bare .lib to -Wl,<lower>.lib and lowercases -l flags" {
  let manifest : @Shim.ShimManifest = {
    target_id: "windows-x86_64",
    dumpmachine: "x86_64-pc-windows-msvc",
    cc_bin: "/usr/bin/clang-19",
    ar_bin: "/usr/bin/llvm-ar-19",
    cc_prefix_args: [],
    common_flags: [
      "--target=x86_64-pc-windows-msvc", "-idirafter", "/xwin/crt/include",
    ],
    compile_flags: ["-ffunction-sections", "-fdata-sections"],
    runtime_c_flags: [],
    link_flags: ["-fuse-ld=lld", "-Wl,/libpath:/xwin/sdk/lib/um/x86_64"],
    strip_flags: ["-lm", "-lpthread", "-ldl", "-rdynamic", "libbacktrace.a"],
    strip_flag_pairs: ["-arch"],
    stub_libs: [],
    ccache_bin: "",
    compat_env_c_flags: [],
    log_file: "",
  }
  let (_, argv_link, _) = @Shim.build_cc_argv(manifest, [
    "-lm", "-o", "app.exe", "main.obj", "User32.lib", "SDL2.lib", "deps/helper.lib",
    "-lBcrypt", "-lDbgHelp", "-lCustomLib",
  ])
  assert_eq(argv_link, [
    "--target=x86_64-pc-windows-msvc", "-idirafter", "/xwin/crt/include", "-fuse-ld=lld",
    "-Wl,/libpath:/xwin/sdk/lib/um/x86_64", "-o", "app.exe", "main.obj", "-Wl,user32.lib",
    "SDL2.lib", "deps/helper.lib", "-lbcrypt", "-ldbghelp", "-lCustomLib",
  ])

  let clang_cl_manifest : @Shim.ShimManifest = {
    ..manifest,
    cc_bin: "/usr/bin/clang-cl",
    link_flags: [],
  }
  let (_, clang_cl_argv, _) = @Shim.build_cc_argv(clang_cl_manifest, [
    "-o", "app.exe", "main.obj", "User32.lib",
  ])
  assert_eq(clang_cl_argv, [
    "--target=x86_64-pc-windows-msvc", "-idirafter", "/xwin/crt/include", "-o", "app.exe",
    "main.obj", "User32.lib",
  ])
}

///|
async test "run_shim_if_invoked returns None for non-shim argv0" {
  let res = @Shim.run_shim_if_invoked(["mbt-xtool", "doctor"])
  assert_eq(res, None)
}
