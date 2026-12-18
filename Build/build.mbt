///|
/// Build specification for a single target invocation of `moon build`.
#derive(Eq, Debug)
pub(all) struct BuildPlan {
  project_dir : String
  entry_pkg : String
  target : @Shim.TargetTriple
  release : Bool
  opt_size : Bool
  min_os : String
  min_glibc : String
  android_min_sdk : Int32
  windows_subsystem : String
  stub_libs : Array[String]
  use_ccache : Bool
}

///|
/// Constructs a `BuildPlan` with sensible defaults for optional build settings.
pub fn BuildPlan::new(
  project_dir~ : String,
  entry_pkg~ : String,
  target~ : @Shim.TargetTriple,
  release~ : Bool = false,
  opt_size~ : Bool = false,
  min_os~ : String = "",
  min_glibc~ : String = "2.28",
  android_min_sdk~ : Int32 = 26,
  windows_subsystem~ : String = "",
  stub_libs~ : Array[String] = [],
  use_ccache~ : Bool = true,
) -> BuildPlan {
  {
    project_dir,
    entry_pkg,
    target,
    release: release || opt_size,
    opt_size,
    min_os,
    min_glibc,
    android_min_sdk,
    windows_subsystem,
    stub_libs,
    use_ccache,
  }
}

///|
/// Outcome of running `execute_build`.
#derive(Eq, Debug)
pub(all) struct BuildResult {
  target : @Shim.TargetTriple
  ok : Bool
  exit_code : Int32
  target_dir : String
  artifact_path : String
  error_msg : String
  stdout : String
  stderr : String
  elapsed_ms : Int64
}

///|
let android26_compat_header : String =
  #|#ifndef MBT_ANDROID26_COMPAT_H
  #|#define MBT_ANDROID26_COMPAT_H
  #|
  #|#if defined(__ANDROID__) && (__ANDROID_API__ < 28)
  #|#include <errno.h>
  #|#include <fcntl.h>
  #|#include <stddef.h>
  #|#include <stdint.h>
  #|#include <sys/random.h>
  #|#include <sys/syscall.h>
  #|#include <unistd.h>
  #|
  #|static inline int mbt_android26_getentropy(void *buf, size_t buflen) {
  #|  if (buflen > 256) {
  #|    errno = EIO;
  #|    return -1;
  #|  }
  #|  uint8_t *p = (uint8_t *)buf;
  #|  size_t rem = buflen;
  #|#ifdef __NR_getrandom
  #|  while (rem > 0) {
  #|    long n = syscall(__NR_getrandom, p, rem, 0);
  #|    if (n > 0) {
  #|      p += (size_t)n;
  #|      rem -= (size_t)n;
  #|      continue;
  #|    }
  #|    if (n == 0) {
  #|      errno = EIO;
  #|      return -1;
  #|    }
  #|    if (errno == EINTR) {
  #|      continue;
  #|    }
  #|    if (errno == ENOSYS || errno == EPERM) {
  #|      break;
  #|    }
  #|    return -1;
  #|  }
  #|#endif
  #|  if (rem > 0) {
  #|    int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
  #|    if (fd < 0) {
  #|      return -1;
  #|    }
  #|    while (rem > 0) {
  #|      ssize_t r = read(fd, p, rem);
  #|      if (r > 0) {
  #|        p += (size_t)r;
  #|        rem -= (size_t)r;
  #|        continue;
  #|      }
  #|      if (r == 0) {
  #|        close(fd);
  #|        errno = EIO;
  #|        return -1;
  #|      }
  #|      if (errno == EINTR) {
  #|        continue;
  #|      }
  #|      int saved_errno = errno;
  #|      close(fd);
  #|      errno = saved_errno;
  #|      return -1;
  #|    }
  #|    close(fd);
  #|  }
  #|  return 0;
  #|}
  #|
  #|#define getentropy mbt_android26_getentropy
  #|#endif
  #|#endif
  #|

///|
/// Returns the xtool cache root under `$XDG_CACHE_HOME/mbt/xtool`, `$HOME/.cache/mbt/xtool`, or `$LOCALAPPDATA/mbt/xtool`.
pub fn cache_root_dir() -> String {
  match @env.get_env_var("XDG_CACHE_HOME") {
    Some(xdg) if xdg.length() > 0 => return join_path(xdg, "mbt/xtool")
    _ => ()
  }
  match @env.get_env_var("HOME") {
    Some(home) if home.length() > 0 =>
      return join_path(home, ".cache/mbt/xtool")
    _ => ()
  }
  match @env.get_env_var("LOCALAPPDATA") {
    Some(lad) if lad.length() > 0 => return join_path(lad, "mbt/xtool")
    _ => ()
  }
  match @env.get_env_var("USERPROFILE") {
    Some(up) if up.length() > 0 => return join_path(up, ".cache/mbt/xtool")
    _ => ()
  }
  ".cache/mbt/xtool"
}

///|
/// Computes the isolated `--target-dir` for `target`:
/// `<workspace_root>/_build/xtool/<triple_id>` when `moon_work` is present,
/// or `<project_dir>/_build/xtool/<triple_id>` when `moon_work` is `None`.
pub fn compute_target_dir(
  project_dir : String,
  moon_work : String?,
  target : @Shim.TargetTriple,
) -> String {
  let triple_id = @Shim.target_id(target)
  let base_root = match moon_work {
    Some(mw) if mw.length() > 0 =>
      if mw.has_suffix("/moon.work") ||
        mw.has_suffix("\\moon.work") ||
        mw == "moon.work" {
        parent_dir(mw).unwrap_or(project_dir)
      } else {
        mw
      }
    _ => project_dir
  }
  join_path(join_path(base_root, "_build/xtool"), triple_id)
}

///|
/// Validates a `BuildPlan` before execution, returning an error message if invalid.
pub fn validate_build_plan(plan : BuildPlan) -> String? {
  if plan.project_dir.trim().to_owned().length() == 0 {
    return Some("BuildPlan.project_dir must not be empty")
  }
  if plan.entry_pkg.trim().to_owned().length() == 0 {
    return Some("BuildPlan.entry_pkg must not be empty")
  }
  match plan.target {
    AndroidArm64 | AndroidX86_64 =>
      if plan.android_min_sdk != 0 && plan.android_min_sdk < 21 {
        return Some(
          "BuildPlan.android_min_sdk (\{plan.android_min_sdk}) must be >= 21",
        )
      }
    _ => ()
  }
  None
}

///|
fn is_msvc_cl_bin(cc_bin : String) -> Bool {
  let cc_low = cc_bin.to_lower()
  cc_low == "cl" ||
  cc_low == "cl.exe" ||
  cc_low.has_suffix("/cl.exe") ||
  cc_low.has_suffix("\\cl.exe")
}

///|
/// Constructs a `ShimManifest` for `plan` and discovered toolchain binaries.
fn read_apple_sdk_version(sdk_path : String) -> String {
  if sdk_path.trim().is_empty() {
    return ""
  }
  let settings_path = join_path(sdk_path, "SDKSettings.json")
  let raw = @CoreFfi.fs_read_text(settings_path) catch { _ => return "" }
  let parsed = @json.parse(raw) catch { _ => return "" }
  match parsed {
    Object(obj) =>
      match obj.get("Version") {
        Some(String(v)) => v.trim().to_owned()
        _ => ""
      }
    _ => ""
  }
}

///|
pub fn build_shim_manifest(
  plan : BuildPlan,
  cc_bin : String,
  ar_bin : String,
  sdk_or_ndk_path : String,
  ccache_bin : String,
  compat_header_path : String,
) -> @Shim.ShimManifest {
  let triple_id = @Shim.target_id(plan.target)
  let arch = @Shim.target_arch(plan.target)
  let effective_ccache = if plan.use_ccache { ccache_bin } else { "" }

  match plan.target {
    MacosArm64 | MacosX86_64 => {
      let min_os = if plan.min_os.length() > 0 { plan.min_os } else { "14.0" }
      let dm = "\{arch}-apple-macos\{min_os}"
      let common : Array[String] = ["-target", dm]
      if sdk_or_ndk_path.length() > 0 {
        common.push("-isysroot")
        common.push(sdk_or_ndk_path)
      }
      let compile_flags : Array[String] = if !plan.release {
        ["-g"]
      } else if plan.opt_size {
        [
          "-ffunction-sections", "-fdata-sections", "-Os", "-fdebug-compilation-dir=.",
        ]
      } else {
        ["-ffunction-sections", "-fdata-sections", "-fdebug-compilation-dir=."]
      }
      if plan.release && !plan.project_dir.is_empty() {
        compile_flags.push("-ffile-prefix-map=\{plan.project_dir}=.")
      }
      let link_flags : Array[String] = if !is_system_apple_clang(cc_bin) {
        let sdk_ver = read_apple_sdk_version(sdk_or_ndk_path)
        if !sdk_ver.is_empty() {
          ["-fuse-ld=lld", "-Wl,-platform_version,macos,\{min_os},\{sdk_ver}"]
        } else {
          ["-fuse-ld=lld"]
        }
      } else {
        []
      }
      if plan.release {
        link_flags.push("-Wl,-dead_strip")
      }
      let strip_flags : Array[String] = if plan.opt_size { ["-O2"] } else { [] }
      {
        target_id: triple_id,
        dumpmachine: dm,
        cc_bin,
        ar_bin,
        cc_prefix_args: [],
        common_flags: common,
        compile_flags,
        runtime_c_flags: [],
        link_flags,
        strip_flags,
        strip_flag_pairs: [],
        stub_libs: [],
        ccache_bin: effective_ccache,
        compat_env_c_flags: [],
        log_file: "",
      }
    }
    IosArm64 | IosSimArm64 => {
      let min_os = if plan.min_os.length() > 0 { plan.min_os } else { "16.0" }
      let dm = if plan.target == IosArm64 {
        "arm64-apple-ios\{min_os}"
      } else {
        "arm64-apple-ios\{min_os}-simulator"
      }
      let common : Array[String] = ["-target", dm]
      if sdk_or_ndk_path.length() > 0 {
        common.push("-isysroot")
        common.push(sdk_or_ndk_path)
      }
      let compile_flags : Array[String] = if !plan.release {
        ["-g"]
      } else if plan.opt_size {
        [
          "-ffunction-sections", "-fdata-sections", "-Os", "-fdebug-compilation-dir=.",
        ]
      } else {
        ["-ffunction-sections", "-fdata-sections", "-fdebug-compilation-dir=."]
      }
      if plan.release && !plan.project_dir.is_empty() {
        compile_flags.push("-ffile-prefix-map=\{plan.project_dir}=.")
      }
      if compat_header_path.length() > 0 {
        compile_flags.push("-isystem")
        compile_flags.push(compat_header_path)
      }
      let link_flags : Array[String] = if !is_system_apple_clang(cc_bin) {
        let sdk_ver = read_apple_sdk_version(sdk_or_ndk_path)
        let plat_name = if plan.target == IosArm64 {
          "ios"
        } else {
          "ios-simulator"
        }
        if !sdk_ver.is_empty() {
          [
            "-fuse-ld=lld",
            "-Wl,-platform_version,\{plat_name},\{min_os},\{sdk_ver}",
          ]
        } else {
          ["-fuse-ld=lld"]
        }
      } else {
        []
      }
      if plan.release {
        link_flags.push("-Wl,-dead_strip")
      }
      let strip_flags : Array[String] = if plan.opt_size {
        ["libbacktrace.a", "-O2"]
      } else {
        ["libbacktrace.a"]
      }
      {
        target_id: triple_id,
        dumpmachine: dm,
        cc_bin,
        ar_bin,
        cc_prefix_args: [],
        common_flags: common,
        compile_flags,
        runtime_c_flags: [],
        link_flags,
        strip_flags,
        strip_flag_pairs: [],
        stub_libs: [],
        ccache_bin: effective_ccache,
        compat_env_c_flags: [],
        log_file: "",
      }
    }
    AndroidArm64 | AndroidX86_64 => {
      let api = if plan.android_min_sdk > 0 { plan.android_min_sdk } else { 26 }
      let dm = if plan.target == AndroidArm64 {
        "aarch64-unknown-linux-android\{api}"
      } else {
        "x86_64-unknown-linux-android\{api}"
      }
      let compat = if api < 28 && compat_header_path.length() > 0 {
        ["-include", compat_header_path]
      } else {
        []
      }
      let android_compile : Array[String] = if !plan.release {
        ["-g", "-funwind-tables", "-ffunction-sections", "-fdata-sections"]
      } else if plan.opt_size {
        [
          "-g1", "-funwind-tables", "-ffunction-sections", "-fdata-sections", "-Os",
          "-fdebug-compilation-dir=.",
        ]
      } else {
        [
          "-g1", "-funwind-tables", "-ffunction-sections", "-fdata-sections", "-fdebug-compilation-dir=.",
        ]
      }
      if plan.release && !plan.project_dir.is_empty() {
        android_compile.push("-ffile-prefix-map=\{plan.project_dir}=.")
      }
      let android_strip : Array[String] = if plan.opt_size {
        ["-rdynamic", "libbacktrace.a", "-O2"]
      } else {
        ["-rdynamic", "libbacktrace.a"]
      }
      {
        target_id: triple_id,
        dumpmachine: dm,
        cc_bin,
        ar_bin,
        cc_prefix_args: [],
        common_flags: ["-fPIC"],
        compile_flags: android_compile,
        runtime_c_flags: [],
        link_flags: [
          "-Wl,-z,max-page-size=16384", "-Wl,--gc-sections", "-Wl,--icf=safe", "-Wl,--build-id=sha1",
        ],
        strip_flags: android_strip,
        strip_flag_pairs: ["-arch"],
        stub_libs: plan.stub_libs,
        ccache_bin: effective_ccache,
        compat_env_c_flags: compat,
        log_file: "",
      }
    }
    LinuxX86_64 | LinuxArm64 => {
      let glibc = if plan.min_glibc.trim().length() > 0 {
        plan.min_glibc.trim().to_owned()
      } else {
        "2.28"
      }
      let cc_prefix_args : Array[String] = if is_zig_path(cc_bin) {
        let zig_triple = if plan.target == LinuxX86_64 {
          "x86_64-linux-gnu.\{glibc}"
        } else {
          "aarch64-linux-gnu.\{glibc}"
        }
        ["cc", "-target", zig_triple]
      } else {
        []
      }
      let linux_compile : Array[String] = [
        "-ffunction-sections", "-fdata-sections", "-fno-sanitize=undefined",
      ]
      if !plan.release {
        linux_compile.push("-g")
      } else {
        if plan.opt_size {
          linux_compile.push("-Os")
        }
        linux_compile.push("-fdebug-compilation-dir=.")
        if !plan.project_dir.is_empty() {
          linux_compile.push("-ffile-prefix-map=\{plan.project_dir}=.")
        }
      }
      let linux_link : Array[String] = [
        "-fno-sanitize=undefined", "-Wl,-rpath,$ORIGIN", "-Wl,-rpath,$ORIGIN/../lib",
      ]
      if plan.release {
        linux_link.push("-Wl,--gc-sections")
      }
      if is_zig_path(cc_bin) {
        linux_link.push("-lunwind")
      }
      let linux_strip : Array[String] = [
        "-rdynamic", "-DMOONBIT_ALLOW_STACKTRACE", "libbacktrace.a",
      ]
      if plan.opt_size {
        linux_strip.push("-O2")
      }
      {
        target_id: triple_id,
        dumpmachine: @Shim.target_dumpmachine(plan.target),
        cc_bin,
        ar_bin,
        cc_prefix_args,
        common_flags: [],
        compile_flags: linux_compile,
        runtime_c_flags: [],
        link_flags: linux_link,
        strip_flags: linux_strip,
        strip_flag_pairs: ["-arch"],
        stub_libs: plan.stub_libs,
        ccache_bin: effective_ccache,
        compat_env_c_flags: [],
        log_file: "",
      }
    }
    WindowsX86_64 | WindowsArm64 => {
      let win_arch = if plan.target == WindowsArm64 {
        "aarch64"
      } else {
        "x86_64"
      }
      let use_msvc = sdk_or_ndk_path.length() > 0 && !is_zig_path(cc_bin)
      if use_msvc {
        let dm = "\{win_arch}-pc-windows-msvc"
        {
          target_id: triple_id,
          dumpmachine: dm,
          cc_bin,
          ar_bin,
          cc_prefix_args: [],
          common_flags: [
            "--target=\{dm}",
            "-D_MT",
            "-Xclang",
            "--dependent-lib=libcmt",
            "-idirafter",
            join_path(sdk_or_ndk_path, "crt/include"),
            "-idirafter",
            join_path(sdk_or_ndk_path, "sdk/include/ucrt"),
            "-idirafter",
            join_path(sdk_or_ndk_path, "sdk/include/um"),
            "-idirafter",
            join_path(sdk_or_ndk_path, "sdk/include/shared"),
            "-idirafter",
            join_path(sdk_or_ndk_path, "sdk/include/winrt"),
          ],
          compile_flags: {
            let cf : Array[String] = ["-ffunction-sections", "-fdata-sections"]
            if !plan.release {
              cf.push("-g")
            } else {
              if plan.opt_size {
                cf.push("-Os")
              }
              cf.push("-fdebug-compilation-dir=.")
              if !plan.project_dir.is_empty() {
                cf.push("-ffile-prefix-map=\{plan.project_dir}=.")
              }
            }
            cf
          },
          runtime_c_flags: [],
          link_flags: {
            let win_links : Array[String] = [
              "-fuse-ld=lld",
              "-Wl,/opt:ref,/opt:icf",
              "-Wl,/libpath:\{sdk_or_ndk_path}/crt/lib/\{win_arch}",
              "-Wl,/libpath:\{sdk_or_ndk_path}/sdk/lib/ucrt/\{win_arch}",
              "-Wl,/libpath:\{sdk_or_ndk_path}/sdk/lib/um/\{win_arch}",
            ]
            if plan.windows_subsystem.trim().to_lower() == "windows" {
              win_links.push("-Wl,/subsystem:windows,/entry:mainCRTStartup")
            }
            win_links
          },
          strip_flags: {
            let sf : Array[String] = [
              "-lm", "-lpthread", "-ldl", "-rdynamic", "libbacktrace.a",
            ]
            if plan.opt_size {
              sf.push("-O2")
            }
            sf
          },
          strip_flag_pairs: ["-arch"],
          stub_libs: plan.stub_libs,
          ccache_bin: effective_ccache,
          compat_env_c_flags: [],
          log_file: "",
        }
      } else if is_zig_path(cc_bin) {
        let zig_triple = "\{win_arch}-windows-gnu"
        {
          target_id: triple_id,
          dumpmachine: zig_triple,
          cc_bin,
          ar_bin,
          cc_prefix_args: ["cc", "-target", zig_triple],
          common_flags: [],
          compile_flags: {
            let cf : Array[String] = [
              "-ffunction-sections", "-fdata-sections", "-fno-sanitize=undefined",
            ]
            if !plan.release {
              cf.push("-g")
            } else {
              if plan.opt_size {
                cf.push("-Os")
              }
              cf.push("-fdebug-compilation-dir=.")
              if !plan.project_dir.is_empty() {
                cf.push("-ffile-prefix-map=\{plan.project_dir}=.")
              }
            }
            cf
          },
          runtime_c_flags: [
            "-D_MSC_VER=1930", "-D_MSC_EXTENSIONS", "-D__CRT__NO_INLINE=1", "-DSO_REUSE_MULTICASTPORT=0x3007",
            "-fms-extensions", "-Wno-unknown-pragmas",
          ],
          link_flags: {
            let win_links : Array[String] = [
              "-fno-sanitize=undefined", "-Wl,--gc-sections", "-lws2_32", "-ladvapi32",
              "-luser32", "-lbcrypt", "-ldbghelp",
            ]
            if plan.windows_subsystem.trim().to_lower() == "windows" {
              win_links.push("-Wl,--subsystem,windows")
            }
            win_links
          },
          strip_flags: [
            "-lm", "-lpthread", "-ldl", "-rdynamic", "-DMOONBIT_ALLOW_STACKTRACE",
            "libbacktrace.a",
          ],
          strip_flag_pairs: ["-arch"],
          stub_libs: plan.stub_libs,
          ccache_bin: effective_ccache,
          compat_env_c_flags: [],
          log_file: "",
        }
      } else {
        let is_msvc_cl = is_msvc_cl_bin(cc_bin)
        let dm = if is_msvc_cl {
          "\{win_arch}-pc-windows-msvc"
        } else {
          "\{win_arch}-windows-gnu"
        }
        {
          target_id: triple_id,
          dumpmachine: dm,
          cc_bin,
          ar_bin,
          cc_prefix_args: [],
          common_flags: [],
          compile_flags: if is_msvc_cl {
            []
          } else {
            [
              "-ffunction-sections", "-fdata-sections", "-fno-sanitize=undefined",
            ]
          },
          runtime_c_flags: if is_msvc_cl {
            []
          } else {
            [
              "-D_MSC_VER=1930", "-D_MSC_EXTENSIONS", "-D__CRT__NO_INLINE=1", "-DSO_REUSE_MULTICASTPORT=0x3007",
              "-fms-extensions", "-Wno-unknown-pragmas",
            ]
          },
          link_flags: if is_msvc_cl {
            if plan.windows_subsystem.trim().to_lower() == "windows" {
              ["-Wl,/subsystem:windows,/entry:mainCRTStartup"]
            } else {
              []
            }
          } else {
            let win_links : Array[String] = [
              "-fno-sanitize=undefined", "-Wl,--gc-sections", "-lws2_32", "-ladvapi32",
              "-luser32", "-lbcrypt", "-ldbghelp",
            ]
            if plan.windows_subsystem.trim().to_lower() == "windows" {
              win_links.push("-Wl,--subsystem,windows")
            }
            win_links
          },
          strip_flags: [
            "-lm", "-lpthread", "-ldl", "-rdynamic", "-DMOONBIT_ALLOW_STACKTRACE",
            "libbacktrace.a",
          ],
          strip_flag_pairs: ["-arch"],
          stub_libs: plan.stub_libs,
          ccache_bin: effective_ccache,
          compat_env_c_flags: [],
          log_file: "",
        }
      }
    }
    Web | Workerd | Node | Bun | Hermes | Tsn =>
      {
        target_id: @Shim.target_id(plan.target),
        dumpmachine: @Shim.target_dumpmachine(plan.target),
        cc_bin: "",
        ar_bin: "",
        cc_prefix_args: [],
        common_flags: [],
        compile_flags: [],
        runtime_c_flags: [],
        link_flags: [],
        strip_flags: [],
        strip_flag_pairs: [],
        stub_libs: [],
        ccache_bin: "",
        compat_env_c_flags: [],
        log_file: "",
      }
  }
}

///|
fn is_zig_path(bin : String) -> Bool {
  let lower = bin.to_lower()
  lower == "zig" ||
  lower == "zig.exe" ||
  lower.has_suffix("/zig") ||
  lower.has_suffix("\\zig") ||
  lower.has_suffix("/zig.exe") ||
  lower.has_suffix("\\zig.exe")
}

///|
/// Creates `<cache>/shims/<triple_id>/{cc,ar,ranlib}` symlinks (or `.exe` copies on Windows) pointing to `xtool_exe`.
pub async fn prepare_shim_dir(
  xtool_exe : String,
  triple_id : String,
) -> String raise Failure {
  let shim_dir = join_path(join_path(cache_root_dir(), "shims"), triple_id)
  @fs.mkdir(shim_dir, recursive=true, allow_existing=true) catch {
    err => raise Failure::Failure("mkdir '\{shim_dir}': \{err}")
  }
  let resolved_exe = if (@fs.exists(xtool_exe) catch { _ => false }) {
    @fs.realpath(xtool_exe) catch {
      _ => xtool_exe
    }
  } else {
    xtool_exe
  }
  let suffix = if @async.platform is Windows { ".exe" } else { "" }
  for name in ["cc", "ar", "ranlib"] {
    let link_path = join_path(shim_dir, "\{name}\{suffix}")
    let already_ok = if @async.platform is Windows {
      let exists = @CoreFfi.fs_is_file(link_path) catch { _ => false }
      if exists {
        let s1 = @CoreFfi.sha256_file(resolved_exe) catch { _ => "" }
        let s2 = @CoreFfi.sha256_file(link_path) catch { _ => "" }
        !s1.is_empty() && s1 == s2
      } else {
        false
      }
    } else {
      let cur = @fs.realpath(link_path) catch { _ => "" }
      !cur.is_empty() && cur == resolved_exe
    }
    if already_ok {
      continue
    }
    let tmp_path = join_path(
      shim_dir,
      "\{name}.tmp.\{stable_short_hash(triple_id + resolved_exe)}\{suffix}",
    )
    @CoreFfi.fs_remove_all(tmp_path) catch {
      _ => ()
    }
    let linked = try {
      @fs.symlink(target=resolved_exe, tmp_path, force_symlink=true)
      true
    } catch {
      _ => false
    }
    if !linked {
      @CoreFfi.fs_copy_file(resolved_exe, tmp_path, mode=493) catch {
        err => raise Failure::Failure("copy shim '\{tmp_path}': \{err}")
      }
    }
    @CoreFfi.fs_rename(tmp_path, link_path) catch {
      err => {
        @CoreFfi.fs_remove_all(tmp_path) catch {
          _ => ()
        }
        if !(@CoreFfi.fs_is_file(link_path) catch { _ => false }) {
          raise Failure::Failure("install shim '\{link_path}': \{err}")
        }
      }
    }
  }
  shim_dir
}

///|

///|
let ios_shim_spawn_h : String =
  #|#ifndef MBT_IOS_SHIM_SPAWN_H
  #|#define MBT_IOS_SHIM_SPAWN_H
  #|#include_next <spawn.h>
  #|#include <errno.h>
  #|#include <TargetConditionals.h>
  #|#if !TARGET_OS_OSX
  #|#define posix_spawn_file_actions_addchdir_np(...) (ENOSYS)
  #|#define posix_spawn_file_actions_addchdir(...) (ENOSYS)
  #|#define posix_spawn_file_actions_adddup2(...) (ENOSYS)
  #|#define posix_spawn_file_actions_init(...) (0)
  #|#define posix_spawn_file_actions_destroy(...) (0)
  #|#define posix_spawnattr_init(...) (0)
  #|#define posix_spawnattr_destroy(...) (0)
  #|#define posix_spawnattr_setflags(...) (0)
  #|#define posix_spawnattr_setsigmask(...) (0)
  #|#define posix_spawnattr_setsigdefault(...) (0)
  #|#define posix_spawn(...) (ENOSYS)
  #|#define posix_spawnp(...) (ENOSYS)
  #|#endif
  #|#endif
  #|

///|
let ios_shim_sys_random_h : String =
  #|#ifndef MBT_IOS_SHIM_SYS_RANDOM_H
  #|#define MBT_IOS_SHIM_SYS_RANDOM_H
  #|#include <errno.h>
  #|#include <stddef.h>
  #|#include <stdlib.h>
  #|static inline int getentropy(void *buf, size_t buflen) {
  #|  if (buflen > 256) {
  #|    errno = EIO;
  #|    return -1;
  #|  }
  #|  arc4random_buf(buf, buflen);
  #|  return 0;
  #|}
  #|#endif
  #|

///|
let ios_shim_sys_vnode_h : String =
  #|#ifndef MBT_IOS_SHIM_SYS_VNODE_H
  #|#define MBT_IOS_SHIM_SYS_VNODE_H
  #|enum vtype {
  #|  VNON, VREG, VDIR, VBLK, VCHR, VLNK, VSOCK, VFIFO, VBAD
  #|};
  #|#endif
  #|

///|
async fn atomic_write_text_if_changed(path : String, body : String) -> Bool {
  let exists = @fs.exists(path) catch { _ => false }
  if exists {
    let cur = @fs.read_text(path) catch { _ => "" }
    if cur == body {
      return true
    }
  }
  let tmp = "\{path}.tmp.\{@CoreFfi.unique_token()}"
  try {
    @fs.write_text(tmp, body, create_mode=CreateOrTruncate, permission=420)
    @fs.rename(tmp, path, replace=true)
    true
  } catch {
    _ => {
      @fs.remove(tmp, allow_missing=true) catch {
        _ => ()
      }
      false
    }
  }
}

///|
async fn ensure_ios_shims_dir() -> String {
  let shims_dir = join_path(join_path(cache_root_dir(), "include"), "ios-shims")
  let sys_dir = join_path(shims_dir, "sys")
  @fs.mkdir(sys_dir, recursive=true, allow_existing=true) catch {
    _ => ()
  }
  let pairs : Array[(String, String)] = [
    (join_path(shims_dir, "spawn.h"), ios_shim_spawn_h),
    (join_path(sys_dir, "random.h"), ios_shim_sys_random_h),
    (join_path(sys_dir, "vnode.h"), ios_shim_sys_vnode_h),
  ]
  for pair in pairs {
    let (p, body) = pair
    let _ = atomic_write_text_if_changed(p, body)
  }
  shims_dir
}

///|
async fn ensure_android26_compat_header() -> String {
  let inc_dir = join_path(cache_root_dir(), "include")
  @fs.mkdir(inc_dir, recursive=true, allow_existing=true) catch {
    _ => ()
  }
  let header_path = join_path(inc_dir, "android26-compat.h")
  let _ = atomic_write_text_if_changed(header_path, android26_compat_header)
  header_path
}

///|
async fn resolve_moon_bin() -> String {
  if find_in_path("moon") is Some(p) {
    return p
  }
  let home_opt = match @env.get_env_var("HOME") {
    Some(h) if h.length() > 0 => Some(h)
    _ => @env.get_env_var("USERPROFILE")
  }
  let exe_name = if @async.platform is Windows { "moon.exe" } else { "moon" }
  match home_opt {
    Some(home) if home.length() > 0 => {
      let cand = join_path(home, ".moon/bin/\{exe_name}")
      if is_executable_file(cand) {
        return cand
      }
    }
    _ => ()
  }
  exe_name
}

///|
fn stable_short_hash(s : String) -> String {
  let mut h : UInt64 = 14695981039346656037UL
  for ch in s {
    h = h ^ ch.to_int().to_uint64()
    h = h * 1099511628211UL
  }
  let digits = "0123456789abcdef"
  let buf = StringBuilder()
  for i in 0..<8 {
    let nibble = ((h >> (i * 4)) & 15UL).to_int()
    buf.write_char(Int32::unsafe_to_char(digits[nibble].to_int()))
  }
  buf.to_string()
}

///|
fn find_moon_mod_dir(start : String) -> String {
  let mut cur = if start.length() == 0 { "." } else { start }
  for _ in 0..<32 {
    for fname in ["moon.mod", "moon.mod.json"] {
      let exists = @CoreFfi.fs_is_file(join_path(cur, fname)) catch {
        _ => false
      }
      if exists {
        return cur
      }
    }
    match parent_dir(cur) {
      Some(parent) if parent != cur => cur = parent
      _ => break
    }
  }
  ""
}

///|
async fn canonicalize_dir(path : String) -> String {
  let raw = if path.length() == 0 { "." } else { path }
  let resolved = @fs.realpath(raw) catch { _ => raw }
  strip_trailing_slashes(slash_norm(resolved))
}

///|
/// `(module name, package prefix)`. The prefix is every directory between
/// `moon.mod` and `project_dir`, including nested groups (`org/team/app`),
/// not only the last segment. Paths are canonicalized so `.`, `..`, and
/// symlinks do not change the result.
async fn module_identity(project_dir : String) -> (String, String) {
  let start = canonicalize_dir(project_dir)
  let found = find_moon_mod_dir(start)
  if found.is_empty() {
    return ("", "")
  }
  let mod_dir = canonicalize_dir(found)
  (read_module_name(mod_dir), relative_package_prefix(start, mod_dir))
}

///|
fn read_module_name(project_dir : String) -> String {
  let dir = {
    let found = find_moon_mod_dir(project_dir)
    if found.is_empty() {
      project_dir
    } else {
      found
    }
  }
  for fname in ["moon.mod", "moon.mod.json"] {
    let p = join_path(dir, fname)
    let raw = @CoreFfi.fs_read_text(p) catch { _ => continue }
    if fname == "moon.mod" {
      for line in raw.split("\n") {
        let trimmed = line.trim_start(chars=" \t\r")
        guard trimmed.strip_prefix("name") is Some(rest) else { continue }
        guard rest.trim_start(chars=" \t").strip_prefix("=") is Some(rest) else {
          continue
        }
        guard rest.trim_start(chars=" \t").strip_prefix("\"") is Some(rest) else {
          continue
        }
        if rest.find("\"") is Some(end) && end > 0 {
          return rest[:end].to_owned()
        }
      }
    }
    let parsed = @json.parse(raw) catch { _ => continue }
    if parsed is Object(obj) && obj.get("name") is Some(String(mod_name)) {
      let trimmed = mod_name.trim().to_owned()
      if !trimmed.is_empty() {
        return trimmed
      }
    }
  }
  ""
}

///|
fn read_root_pkg_stem(project_dir : String) -> String {
  let mod_name = read_module_name(project_dir)
  if !mod_name.is_empty() {
    return match mod_name.rev_find("/") {
      Some(i) =>
        mod_name.clamped_view(start=i + 1, end=mod_name.length()).to_owned()
      None => mod_name
    }
  }
  ""
}

///|
let android_exports_map_content : String =
  #|{
  #|  global:
  #|    JNI_OnLoad*;
  #|    JNI_OnUnload*;
  #|    Java_*;
  #|    ANativeActivity_onCreate*;
  #|  local:
  #|    *;
  #|};
  #|

///|
async fn ensure_android_exports_map() -> String {
  let map_path = join_path(cache_root_dir(), "android-exports.map")
  @fs.mkdir(cache_root_dir(), recursive=true, allow_existing=true) catch {
    _ => return ""
  }
  if atomic_write_text_if_changed(map_path, android_exports_map_content) {
    map_path
  } else {
    ""
  }
}

///|
fn archive_stem_name(path : String) -> String {
  let norm = path.replace_all(old="\\", new="/")
  let base = match norm.rev_find("/") {
    Some(i) => norm.clamped_view(start=i + 1, end=norm.length()).to_owned()
    None => norm
  }
  if base.has_suffix(".a") && base.length() > 2 {
    base.clamped_view(start=0, end=base.length() - 2).to_owned()
  } else {
    base
  }
}

///|
async fn link_android_foreign_archive(
  cc_bin : String,
  archive_path : String,
  stub_libs : Array[String],
) -> (Bool, String, String) {
  let stem = archive_stem_name(archive_path)
  let out_dir = parent_dir(archive_path).unwrap_or(".")
  let lib_name = if stem.has_prefix("lib") {
    "\{stem}.so"
  } else {
    "lib\{stem}.so"
  }
  let so_out = join_path(out_dir, lib_name)
  let exports_map = ensure_android_exports_map()

  let make_args = fn(wrap_panic : Bool) -> Array[String] {
    let args : Array[String] = [
      "-shared", "-o", so_out, "-Wl,--whole-archive", archive_path, "-Wl,--no-whole-archive",
    ]
    if wrap_panic {
      args.push("-Wl,--wrap=moonbit_panic")
    }
    if !exports_map.is_empty() {
      args.push("-Wl,--version-script=\{exports_map}")
    } else {
      args.push("-Wl,--export-dynamic")
    }
    args.push("-Wl,--no-undefined")
    args.push("-Wl,-z,max-page-size=16384")
    args.push("-Wl,--gc-sections")
    args.push("-Wl,--icf=safe")
    args.push("-Wl,--build-id=sha1")
    for s in stub_libs {
      args.push(s)
    }
    args.push("-llog")
    args.push("-landroid")
    args.push("-lm")
    args.push("-ldl")
    args
  }

  let res1 = @process.run(
    cc_bin,
    make_args(true)[:],
    stdin=@process.Empty,
    stdout=@process.Collect,
    stderr=@process.Collect,
    accepted_exit_code=_ => true,
  ) catch {
    err => return (false, "", "failed to invoke Android NDK linker: \{err}")
  }
  if res1.exit_code == 0 {
    return (true, so_out, "")
  }
  let err1 = res1.stderr_text() catch { _ => "" }
  // Fallback for non-opraying/jni Android foreign_library packages without __wrap_moonbit_panic
  if err1.contains("__wrap_moonbit_panic") {
    let res2 = @process.run(
      cc_bin,
      make_args(false)[:],
      stdin=@process.Empty,
      stdout=@process.Collect,
      stderr=@process.Collect,
      accepted_exit_code=_ => true,
    ) catch {
      err => return (false, "", "failed to invoke Android NDK linker: \{err}")
    }
    if res2.exit_code == 0 {
      return (true, so_out, "")
    }
    let err2 = res2.stderr_text() catch { _ => "" }
    return (false, "", "Android NDK link failed: \{err2.trim()}")
  }
  (false, "", "Android NDK link failed: \{err1.trim()}")
}

///|
fn slash_norm(path : String) -> String {
  path.replace_all(old="\\", new="/")
}

///|
fn strip_trailing_slashes(path : String) -> String {
  let mut s = path
  while s.length() > 1 && s.has_suffix("/") {
    s = s.clamped_view(start=0, end=s.length() - 1).to_owned()
  }
  s
}

///|
fn has_suffix_ci(path : String, suffix : String) -> Bool {
  slash_norm(path).to_lower().has_suffix(slash_norm(suffix).to_lower())
}

///|
/// Split a path into collapsed segments. The bool is true when the path is absolute.
fn collapse_path_segments(path : String) -> (Bool, Array[String]) {
  let norm = strip_trailing_slashes(slash_norm(path))
  let absolute = norm.has_prefix("/")
  let out : Array[String] = []
  for seg in norm.split("/") {
    if seg.length() == 0 || seg == "." {
      continue
    }
    if seg == ".." {
      if out.length() > 0 {
        let _ = out.pop()
      }
      continue
    }
    out.push(seg.to_owned())
  }
  (absolute, out)
}

///|
/// Package path of `project_dir` relative to the directory that contains `moon.mod`.
/// Works for one level (`app`) or several (`org/team/app`). Returns "" when
/// `project_dir` is the module root, or when it is not inside that module.
fn relative_package_prefix(project_dir : String, mod_dir : String) -> String {
  let (abs_project, project) = collapse_path_segments(project_dir)
  let (abs_mod, mod_segs) = collapse_path_segments(mod_dir)
  if abs_project != abs_mod || project.length() < mod_segs.length() {
    return ""
  }
  for i in 0..<mod_segs.length() {
    if project[i] != mod_segs[i] {
      return ""
    }
  }
  let out = StringBuilder()
  let mut started = false
  for i in mod_segs.length()..<project.length() {
    if started {
      out.write_char('/')
    }
    started = true
    out.write_string(project[i])
  }
  out.to_string()
}

///|
fn unique_suffix(
  candidates : Array[String],
  suffix : String,
  case_insensitive : Bool,
) -> String {
  let mut found = ""
  let mut count = 0
  for cand in candidates {
    let norm = slash_norm(cand)
    let matched = if case_insensitive {
      has_suffix_ci(norm, suffix)
    } else {
      norm.has_suffix(suffix)
    }
    if matched {
      count = count + 1
      found = cand
    }
  }
  if count == 1 {
    found
  } else {
    ""
  }
}

///|
/// Pick this module's moon output.
///
/// `clean_entry` is the package path from the module root (`cmd/Bin` or
/// `org/team/app/cmd/Bin`). A qualified path never falls through to another
/// package that happens to end in the same filename. Case-folded build trees
/// match only when exactly one candidate does. Two matches is ambiguous and
/// returns "".
fn select_built_artifact(
  candidates : Array[String],
  mod_name : String,
  clean_entry : String,
  preferred_file : String,
) -> String {
  if preferred_file.length() == 0 {
    if candidates.length() == 1 {
      return candidates[0]
    }
    return ""
  }
  let qualified = clean_entry.contains("/")
  if !mod_name.is_empty() {
    let mod_suffix = if clean_entry != "." && clean_entry.length() > 0 {
      "/\{mod_name}/\{clean_entry}/\{preferred_file}"
    } else {
      "/\{mod_name}/\{preferred_file}"
    }
    let exact = unique_suffix(candidates, mod_suffix, false)
    if !exact.is_empty() {
      return exact
    }
    return unique_suffix(candidates, mod_suffix, true)
  }
  if clean_entry != "." && clean_entry.length() > 0 {
    let pkg_suffix = "/\{clean_entry}/\{preferred_file}"
    let exact = unique_suffix(candidates, pkg_suffix, false)
    if !exact.is_empty() {
      return exact
    }
    let folded = unique_suffix(candidates, pkg_suffix, true)
    if !folded.is_empty() {
      return folded
    }
  }
  if qualified {
    return ""
  }
  let bare = unique_suffix(candidates, "/" + preferred_file, false)
  if !bare.is_empty() {
    return bare
  }
  let bare_ci = unique_suffix(candidates, "/" + preferred_file, true)
  if !bare_ci.is_empty() {
    return bare_ci
  }
  if candidates.length() == 1 {
    candidates[0]
  } else {
    ""
  }
}

///|
async fn find_built_artifact_with_ext(
  project_dir : String,
  build_root : String,
  ext : String,
  entry_pkg : String,
) -> String {
  let clean_entry = entry_pkg.trim().to_owned()
  let preferred_stem = if clean_entry == "." || clean_entry.length() == 0 {
    read_root_pkg_stem(project_dir)
  } else {
    match clean_entry.rev_find("/") {
      Some(i) =>
        clean_entry
        .clamped_view(start=i + 1, end=clean_entry.length())
        .to_owned()
      None => clean_entry
    }
  }
  let candidates : Array[String] = []
  @fs.walk(
    build_root,
    fn(dir, entries) {
      for entry in entries {
        if entry.has_suffix(ext) {
          candidates.push(join_path(dir, entry))
        }
      }
    },
    allow_failure=true,
  ) catch {
    _ => ()
  }
  let preferred_file = if preferred_stem.length() == 0 {
    ""
  } else {
    preferred_stem + ext
  }
  let (mod_name, prefix) = module_identity(project_dir)
  let entry = if prefix.is_empty() {
    clean_entry
  } else if clean_entry == "." || clean_entry.is_empty() {
    prefix
  } else {
    prefix + "/" + clean_entry
  }
  let picked = select_built_artifact(
    candidates, mod_name, entry, preferred_file,
  )
  if !picked.is_empty() || prefix.is_empty() {
    // Module root: `mod_name` + entry is enough. Do not search other packages.
    picked
  } else {
    // `moon build --target-dir` may omit the module-name directory and keep
    // only the package path. Still qualified by `prefix`, so a sibling app
    // with the same entry name is not selected.
    select_built_artifact(candidates, "", entry, preferred_file)
  }
}

///|
/// True when the entry package declares `pkgtype(kind: "foreign_library")`
/// (`moon.pkg`) or a `"foreign_library"` kind (`moon.pkg.json`).
fn entry_is_foreign_library(project_dir : String, entry_pkg : String) -> Bool {
  let clean = entry_pkg.trim().to_owned()
  let dir = if clean == "." || clean.is_empty() {
    project_dir
  } else {
    join_path(project_dir, clean)
  }
  for fname in ["moon.pkg", "moon.pkg.json"] {
    let raw = @CoreFfi.fs_read_text(join_path(dir, fname)) catch {
      _ => continue
    }
    return raw.contains("foreign_library")
  }
  false
}

///|
async fn find_built_artifact(
  project_dir : String,
  target_dir : String,
  backend : String,
  release : Bool,
  entry_pkg : String,
  allow_archive~ : Bool = false,
  prefer_windows~ : Bool = false,
) -> String {
  let profile = if release { "release" } else { "debug" }
  let backends = if backend == "native" {
    if prefer_windows {
      ["native-windows", "native"]
    } else {
      ["native"]
    }
  } else {
    [backend]
  }
  // A `foreign_library` entry only ever produces an archive; an `.exe` next
  // to it is a leftover from an earlier executable build of the same package
  // and must not be packaged (it lacks the JNI exports).
  if allow_archive &&
    backend == "native" &&
    entry_is_foreign_library(project_dir, entry_pkg) {
    for b in backends {
      let build_root = join_path(target_dir, "\{b}/\{profile}/build")
      if !(@fs.exists(build_root) catch { _ => false }) {
        continue
      }
      let archive = find_built_artifact_with_ext(
        project_dir, build_root, ".a", entry_pkg,
      )
      if !archive.is_empty() {
        return archive
      }
    }
  }
  let ext = if backend == "js" { ".js" } else { ".exe" }
  for b in backends {
    let build_root = join_path(target_dir, "\{b}/\{profile}/build")
    let exists = @fs.exists(build_root) catch { _ => false }
    if !exists {
      continue
    }
    let found = find_built_artifact_with_ext(
      project_dir, build_root, ext, entry_pkg,
    )
    if !found.is_empty() {
      return found
    }
  }
  if allow_archive && backend == "native" {
    for b in backends {
      let build_root = join_path(target_dir, "\{b}/\{profile}/build")
      if !(@fs.exists(build_root) catch { _ => false }) {
        continue
      }
      let archive = find_built_artifact_with_ext(
        project_dir, build_root, ".a", entry_pkg,
      )
      if !archive.is_empty() {
        return archive
      }
    }
  }
  ""
}

///|
fn failed_result(
  target : @Shim.TargetTriple,
  target_dir : String,
  exit_code : Int32,
  error_msg : String,
  stdout~ : String = "",
  stderr~ : String = "",
  elapsed_ms~ : Int64 = 0L,
) -> BuildResult {
  {
    target,
    ok: false,
    exit_code,
    target_dir,
    artifact_path: "",
    error_msg,
    stdout,
    stderr,
    elapsed_ms,
  }
}

///|
/// Orchestrates toolchain discovery, shim manifest generation, `MOON_WORK` resolution,
/// isolated `--target-dir` execution, and artifact lookup for `plan`.
pub async fn execute_build(
  plan : BuildPlan,
  xtool_exe : String,
  quiet~ : Bool = false,
) -> BuildResult {
  let _ = quiet
  let t0 = @CoreFfi.monotonic_ms()
  if validate_build_plan(plan) is Some(err) {
    return failed_result(plan.target, "", 2, err)
  }

  let triple_id = @Shim.target_id(plan.target)
  let moon_work = resolve_moon_work(plan.project_dir)
  let target_dir = compute_target_dir(plan.project_dir, moon_work, plan.target)
  let moon_bin = resolve_moon_bin()

  let extra_env : Map[String, String] = Map([])
  if moon_work is Some(mw) {
    extra_env["MOON_WORK"] = mw
  }
  extra_env["MBT_TARGET"] = triple_id

  if @Shim.is_js_target(plan.target) {
    // Support direct JS/TS entry files (e.g. for pure-TS workerd/node/bun/hermes/tsn projects)
    // alongside standard MoonBit packages compiled with `moon build --target js`.
    let lower_entry = plan.entry_pkg.to_lower()
    if lower_entry.has_suffix(".js") ||
      lower_entry.has_suffix(".mjs") ||
      lower_entry.has_suffix(".cjs") ||
      lower_entry.has_suffix(".ts") ||
      lower_entry.has_suffix(".tsx") {
      let direct_path = if plan.entry_pkg.has_prefix("/") ||
        (plan.entry_pkg.length() >= 2 && plan.entry_pkg[1] == ':') {
        plan.entry_pkg
      } else {
        join_path(plan.project_dir, plan.entry_pkg)
      }
      if (@fs.exists(direct_path) catch { _ => false }) &&
        (@fs.kind(direct_path) catch { _ => Unknown }) is Regular {
        return {
          ok: true,
          target: plan.target,
          artifact_path: direct_path,
          target_dir,
          exit_code: 0,
          stdout: "",
          stderr: "",
          error_msg: "",
          elapsed_ms: @CoreFfi.monotonic_ms() - t0,
        }
      }
    }
    let args : Array[String] = ["build"]
    if plan.release {
      args.push("--release")
    }
    args.push("--target")
    args.push("js")
    args.push(plan.entry_pkg)
    args.push("--target-dir")
    args.push(target_dir)

    let res = @process.run(
      moon_bin,
      args[:],
      extra_env~,
      cwd=plan.project_dir,
      stdin=Inherit,
      stdout=@process.Collect,
      stderr=@process.Collect,
      accepted_exit_code=_ => true,
    ) catch {
      err =>
        return failed_result(
          plan.target,
          target_dir,
          127,
          "failed to run moon: \{err}",
          elapsed_ms=@CoreFfi.monotonic_ms() - t0,
        )
    }
    let out_txt = res.stdout_text() catch { _ => "" }
    let err_txt = res.stderr_text() catch { _ => "" }
    let elapsed_ms = @CoreFfi.monotonic_ms() - t0
    let artifact_path = if res.exit_code == 0 {
      find_built_artifact(
        plan.project_dir,
        target_dir,
        "js",
        plan.release,
        plan.entry_pkg,
      )
    } else {
      ""
    }
    let ok = res.exit_code == 0 && !artifact_path.is_empty()
    let combined_detail = (err_txt + "\n" + out_txt).trim().to_owned()
    let error_msg = if ok {
      ""
    } else if res.exit_code == 0 {
      "moon build exited 0 but produced no artifact in '\{target_dir}'"
    } else if combined_detail.is_empty() {
      "moon build failed with exit code \{res.exit_code}"
    } else {
      "moon build failed with exit code \{res.exit_code}\n\{combined_detail}"
    }
    return {
      target: plan.target,
      ok,
      exit_code: if res.exit_code != 0 {
        res.exit_code
      } else if !ok {
        1
      } else {
        0
      },
      target_dir,
      artifact_path,
      error_msg,
      stdout: out_txt,
      stderr: err_txt,
      elapsed_ms,
    }
  }

  let ccache_bin = if plan.use_ccache {
    discover_ccache().unwrap_or("")
  } else {
    ""
  }

  let (cc_bin, ar_bin, sdk_or_ndk_path, compat_header) = match plan.target {
    MacosArm64 | MacosX86_64 => {
      guard discover_apple_cc() is Some((cc, sdk)) else {
        return failed_result(
          plan.target,
          target_dir,
          2,
          "failed to discover macOS clang/SDK (set DARWIN_SYSROOT or install Xcode CommandLineTools)",
        )
      }
      if !is_system_apple_clang(cc) && discover_llvm_bin("llvm-ar") is None {
        return failed_result(
          plan.target,
          target_dir,
          2,
          "failed to discover llvm-ar for cross-host Darwin build (install LLVM or set DEV_LLVM_BIN)",
        )
      }
      extra_env["OBJC2_TARGET"] = "macos"
      extra_env["OBJC2_SDKROOT"] = sdk
      (cc, discover_apple_ar(cc), sdk, "")
    }
    IosArm64 => {
      guard discover_apple_sdk("iphoneos") is Some((cc, sdk)) else {
        return failed_result(
          plan.target,
          target_dir,
          2,
          "failed to discover iphoneos clang/SDK (run `sdk extract-xcode` or install Xcode)",
        )
      }
      if !is_system_apple_clang(cc) && discover_llvm_bin("llvm-ar") is None {
        return failed_result(
          plan.target,
          target_dir,
          2,
          "failed to discover llvm-ar for cross-host Darwin build (install LLVM or set DEV_LLVM_BIN)",
        )
      }
      extra_env["OBJC2_TARGET"] = "ios"
      extra_env["OBJC2_SDKROOT"] = sdk
      let ios_shims = ensure_ios_shims_dir()
      (cc, discover_apple_ar(cc), sdk, ios_shims)
    }
    IosSimArm64 => {
      guard discover_apple_sdk("iphonesimulator") is Some((cc, sdk)) else {
        return failed_result(
          plan.target,
          target_dir,
          2,
          "failed to discover iphonesimulator clang/SDK (run `sdk extract-xcode` or install Xcode)",
        )
      }
      if !is_system_apple_clang(cc) && discover_llvm_bin("llvm-ar") is None {
        return failed_result(
          plan.target,
          target_dir,
          2,
          "failed to discover llvm-ar for cross-host Darwin build (install LLVM or set DEV_LLVM_BIN)",
        )
      }
      extra_env["OBJC2_TARGET"] = "ios-sim"
      extra_env["OBJC2_SDKROOT"] = sdk
      let ios_shims = ensure_ios_shims_dir()
      (cc, discover_apple_ar(cc), sdk, ios_shims)
    }
    AndroidArm64 | AndroidX86_64 => {
      let api = if plan.android_min_sdk > 0 { plan.android_min_sdk } else { 26 }
      let arch = @Shim.target_arch(plan.target)
      guard discover_android_ndk_for_arch(api, arch) is Some((cc, ar, ndk)) else {
        return failed_result(
          plan.target,
          target_dir,
          2,
          "failed to discover Android NDK for API \{api} (\{arch})",
        )
      }
      extra_env["JNI_TARGET"] = "android"
      extra_env["ANDROID_MIN_API"] = "\{api}"
      let hdr = if api < 28 { ensure_android26_compat_header() } else { "" }
      (cc, ar, ndk, hdr)
    }
    LinuxX86_64 | LinuxArm64 => {
      let (cc, ar) = match discover_zig() {
        Some(zig) => (zig, zig)
        None =>
          if @async.platform is Linux {
            let host_arch = detect_host_arch()
            let req_arch = @Shim.target_arch(plan.target)
            let norm_req = if req_arch == "aarch64" {
              "arm64"
            } else {
              req_arch
            }
            if host_arch != norm_req {
              return failed_result(
                plan.target,
                target_dir,
                2,
                "cross-arch Linux build '\{triple_id}' on '\{host_arch}' host requires zig (host cc cannot emit \{norm_req} binaries)",
              )
            }
            match discover_host_linux_cc() {
              Some(host_cc) =>
                (host_cc, find_in_path("ar").unwrap_or("/usr/bin/ar"))
              None =>
                return failed_result(
                  plan.target,
                  target_dir,
                  2,
                  "failed to discover zig or host C compiler for Linux build",
                )
            }
          } else {
            return failed_result(
              plan.target,
              target_dir,
              2,
              "failed to discover zig for Linux cross-compilation",
            )
          }
      }
      extra_env["LINUX_TARGET"] = triple_id
      (cc, ar, "", "")
    }
    WindowsX86_64 | WindowsArm64 => {
      extra_env["WIN32_ARCH"] = @Shim.target_arch(plan.target)
      let xwin_dir = discover_xwin_dir()
      match xwin_dir {
        Some(xwin) => {
          if !(@async.platform is Windows) {
            @CoreFfi.normalize_xwin_sysroot(xwin)
          }
          guard discover_llvm_bin("clang") is Some(clang) else {
            return failed_result(
              plan.target,
              target_dir,
              2,
              "xwin sysroot is present at '\{xwin}' but clang was not found",
            )
          }
          let llvm_ar = discover_llvm_bin("llvm-ar").unwrap_or("llvm-ar")
          (clang, llvm_ar, xwin, "")
        }
        None =>
          if @async.platform is Windows {
            let req_arch = @Shim.target_arch(plan.target)
            let host_win_arch = match @env.get_env_var("VSCMD_ARG_TGT_ARCH") {
              Some(v) if !v.trim().is_empty() => {
                let low = v.trim().to_lower()
                if low == "arm64" || low == "aarch64" {
                  "arm64"
                } else {
                  "x86_64"
                }
              }
              _ => detect_host_arch()
            }
            if host_win_arch == req_arch {
              match discover_host_windows_cc() {
                Some((cc, ar)) => (cc, ar, "", "")
                None =>
                  match discover_zig() {
                    Some(zig) => (zig, zig, "", "")
                    None =>
                      return failed_result(
                        plan.target,
                        target_dir,
                        2,
                        "failed to discover host C compiler (cl/clang/gcc) or zig on Windows",
                      )
                  }
              }
            } else {
              match discover_zig() {
                Some(zig) => (zig, zig, "", "")
                None =>
                  return failed_result(
                    plan.target,
                    target_dir,
                    2,
                    "cross-arch Windows build '\{triple_id}' on '\{host_win_arch}' toolchain requires zig or xwin+clang",
                  )
              }
            }
          } else {
            match discover_zig() {
              Some(zig) => (zig, zig, "", "")
              None =>
                return failed_result(
                  plan.target,
                  target_dir,
                  2,
                  "failed to discover zig or xwin sysroot for Windows cross-compilation",
                )
            }
          }
      }
    }
    Web | Workerd | Node | Bun | Hermes | Tsn => ("", "", "", "")
  }

  let use_host_msvc = @async.platform is Windows &&
    sdk_or_ndk_path.is_empty() &&
    (plan.target is WindowsX86_64 || plan.target is WindowsArm64) &&
    is_msvc_cl_bin(cc_bin)

  if use_host_msvc {
    if plan.windows_subsystem.trim().to_lower() == "windows" {
      let cur_link = @env.get_env_var("LINK").unwrap_or("")
      let gui_flags = "/SUBSYSTEM:WINDOWS /ENTRY:mainCRTStartup"
      extra_env["LINK"] = if cur_link.trim().is_empty() {
        gui_flags
      } else {
        "\{cur_link} \{gui_flags}"
      }
    }
  }
  if !use_host_msvc {
    let manifest = build_shim_manifest(
      plan, cc_bin, ar_bin, sdk_or_ndk_path, ccache_bin, compat_header,
    )
    let runs_dir = join_path(cache_root_dir(), "runs")
    @fs.mkdir(runs_dir, recursive=true, allow_existing=true) catch {
      err =>
        return failed_result(
          plan.target,
          target_dir,
          2,
          "failed to create runs dir '\{runs_dir}': \{err}",
        )
    }
    let manifest_key = stable_short_hash(
      "\{plan.project_dir}:\{plan.entry_pkg}:\{target_dir}",
    )
    let manifest_path = join_path(runs_dir, "\{triple_id}-\{manifest_key}.json")
    let manifest_json = @Shim.shim_manifest_to_json(manifest)
    let prev_json = @fs.read_text(manifest_path) catch { _ => "" }
    if prev_json != manifest_json {
      @fs.write_text(manifest_path, manifest_json, create_mode=CreateOrTruncate) catch {
        err =>
          return failed_result(
            plan.target,
            target_dir,
            2,
            "failed to write shim manifest '\{manifest_path}': \{err}",
            elapsed_ms=@CoreFfi.monotonic_ms() - t0,
          )
      }
    }

    let shim_dir = prepare_shim_dir(xtool_exe, triple_id) catch {
      err =>
        return failed_result(
          plan.target,
          target_dir,
          2,
          "failed to prepare shim dir: \{err}",
        )
    }
    let cc_name = if @async.platform is Windows { "cc.exe" } else { "cc" }
    extra_env["MBT_XTOOL_SHIM_MANIFEST"] = manifest_path
    extra_env["MOON_CC"] = join_path(shim_dir, cc_name)
    let path_sep = if @async.platform is Windows { ";" } else { ":" }
    let existing_path = @env.get_env_var("PATH").unwrap_or("")
    extra_env["PATH"] = if existing_path.length() > 0 {
      "\{shim_dir}\{path_sep}\{existing_path}"
    } else {
      shim_dir
    }
    // Prevent external ccache wrapping the shim; the shim wraps ccache internally after target flag expansion.
    extra_env["MOON_CC_WRAPPER"] = ""
    if plan.use_ccache {
      if @env.get_env_var("CCACHE_NOHASHDIR") is None {
        extra_env["CCACHE_NOHASHDIR"] = "1"
      }
      if @env.get_env_var("CCACHE_SLOPPINESS") is None {
        extra_env["CCACHE_SLOPPINESS"] = "file_macro,time_macros,pch_defines"
      }
    }
  }

  let args : Array[String] = ["build"]
  if plan.release {
    args.push("--release")
  }
  args.push("--target")
  args.push("native")
  args.push(plan.entry_pkg)
  args.push("--target-dir")
  args.push(target_dir)

  let res = @process.run(
    moon_bin,
    args[:],
    extra_env~,
    cwd=plan.project_dir,
    stdin=Inherit,
    stdout=@process.Collect,
    stderr=@process.Collect,
    accepted_exit_code=_ => true,
  ) catch {
    err =>
      return failed_result(
        plan.target,
        target_dir,
        127,
        "failed to run moon: \{err}",
        elapsed_ms=@CoreFfi.monotonic_ms() - t0,
      )
  }
  let out_txt = res.stdout_text() catch { _ => "" }
  let err_txt = res.stderr_text() catch { _ => "" }
  let elapsed_ms = @CoreFfi.monotonic_ms() - t0

  let is_android = plan.target is (AndroidArm64 | AndroidX86_64)
  let is_windows = plan.target is (WindowsX86_64 | WindowsArm64)
  let mut artifact_path = if res.exit_code == 0 {
    find_built_artifact(
      plan.project_dir,
      target_dir,
      "native",
      plan.release,
      plan.entry_pkg,
      allow_archive=is_android,
      prefer_windows=is_windows,
    )
  } else {
    ""
  }
  if res.exit_code == 0 && is_android && artifact_path.has_suffix(".a") {
    let (link_ok, linked_so, link_err) = link_android_foreign_archive(
      cc_bin,
      artifact_path,
      plan.stub_libs,
    )
    if !link_ok {
      return failed_result(
        plan.target,
        target_dir,
        1,
        link_err,
        stdout=out_txt,
        stderr=err_txt,
        elapsed_ms~,
      )
    }
    artifact_path = linked_so
  }
  let ok = res.exit_code == 0 && !artifact_path.is_empty()
  let combined_detail = (err_txt + "\n" + out_txt).trim().to_owned()
  let error_msg = if ok {
    ""
  } else if res.exit_code == 0 {
    "moon build exited 0 but produced no artifact in '\{target_dir}'"
  } else if combined_detail.is_empty() {
    "moon build failed with exit code \{res.exit_code}"
  } else {
    "moon build failed with exit code \{res.exit_code}\n\{combined_detail}"
  }
  {
    target: plan.target,
    ok,
    exit_code: if res.exit_code != 0 {
      res.exit_code
    } else if !ok {
      1
    } else {
      0
    },
    target_dir,
    artifact_path,
    error_msg,
    stdout: out_txt,
    stderr: err_txt,
    elapsed_ms,
  }
}
