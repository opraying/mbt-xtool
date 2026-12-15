///|
test "parse_crash_frames parses Android bionic/tombstone format" {
  let log =
    #|Build fingerprint: 'google/panther/panther:14'
    #|backtrace:
    #|      #00 pc 000000000014a3bc  /data/app/~~abc==/com.demo/lib/arm64/libfoo.so (offset 0x1000) (crash_here+64)
    #|01-02 03:04:05.678  1234  1234 F DEBUG   :       #01 pc 0000000000089abc  /apex/com.android.runtime/lib64/bionic/libc.so (abort+164) (BuildId: deadbeef)
    #|#02 pc 00123456  /data/local/tmp/tool
    #|#03 pc 0x0000dead  (deleted)
    #|
  let frames = @Symbolize.parse_crash_frames(log)
  assert_eq(frames.length(), 4)
  assert_eq(frames[0].index, 0)
  assert_eq(frames[0].address, "0x000000000014a3bc")
  assert_eq(
    frames[0].module_name,
    "/data/app/~~abc==/com.demo/lib/arm64/libfoo.so",
  )
  assert_eq(frames[1].index, 1)
  assert_eq(frames[1].address, "0x0000000000089abc")
  assert_eq(
    frames[1].module_name,
    "/apex/com.android.runtime/lib64/bionic/libc.so",
  )
  assert_eq(frames[2].index, 2)
  assert_eq(frames[2].address, "0x00123456")
  assert_eq(frames[2].module_name, "/data/local/tmp/tool")
  assert_eq(frames[3].index, 3)
  assert_eq(frames[3].address, "0x0000dead")
  assert_eq(frames[3].module_name, "")
}

///|
test "parse_crash_frames parses Linux backtrace format" {
  let log =
    #|Signal 11 (SIGSEGV) received
    #|/path/to/app(+0x1234)
    #|/path/to/app(+0x5678) [0x555555555678]
    #|/usr/lib/libc.so.6(gsignal+0x145) [0x7f1234567890]
    #|app [0x401234]
    #|Unrelated status line [ok]
    #|
  let frames = @Symbolize.parse_crash_frames(log)
  assert_eq(frames.length(), 4)
  assert_eq(frames[0].index, 0)
  assert_eq(frames[0].address, "0x1234")
  assert_eq(frames[0].module_name, "/path/to/app")
  assert_eq(frames[1].index, 1)
  assert_eq(frames[1].address, "0x5678")
  assert_eq(frames[1].module_name, "/path/to/app")
  assert_eq(frames[2].index, 2)
  assert_eq(frames[2].address, "0x7f1234567890")
  assert_eq(frames[2].module_name, "/usr/lib/libc.so.6")
  assert_eq(frames[3].index, 3)
  assert_eq(frames[3].address, "0x401234")
  assert_eq(frames[3].module_name, "app")
}

///|
test "parse_crash_frames parses Apple crash log format" {
  let log =
    #|Date/Time:           2026-12-14 09:00:00.000 +0000
    #|Thread 0 Crashed:
    #|0   MyApp   0x0000000100004abc 0x100000000 + 19132
    #|1   Design Studio               0x0000000100005000 0x100000000 + 20480
    #|2   libsystem_c.dylib           0x0000000180123456 abort + 180
    #|
  let frames = @Symbolize.parse_crash_frames(log)
  assert_eq(frames.length(), 3)
  assert_eq(frames[0].index, 0)
  assert_eq(frames[0].module_name, "MyApp")
  assert_eq(frames[0].address, "0x0000000100004abc")
  assert_eq(frames[1].index, 1)
  assert_eq(frames[1].module_name, "Design Studio")
  assert_eq(frames[1].address, "0x0000000100005000")
  assert_eq(frames[2].index, 2)
  assert_eq(frames[2].module_name, "libsystem_c.dylib")
  assert_eq(frames[2].address, "0x0000000180123456")
}

///|
test "format_symbolized_text and format_symbolized_json produce structured output" {
  let frames : Array[@Symbolize.CrashFrame] = [
    {
      raw_line: "0   MyApp   0x0000000100004abc 0x100000000 + 19132",
      index: 0,
      address: "0x0000000100004abc",
      module_name: "MyApp",
      resolved_symbol: "crash_inner",
      resolved_location: "src/main.c:42",
    },
    {
      raw_line: "app [0x401234]",
      index: 1,
      address: "0x401234",
      module_name: "app",
      resolved_symbol: "",
      resolved_location: "",
    },
  ]
  let text = @Symbolize.format_symbolized_text(frames)
  assert_true(text.contains("mx symbolize (2 frames)"))
  assert_true(
    text.contains("#0 0x0000000100004abc MyApp crash_inner (src/main.c:42)"),
  )
  assert_true(text.contains("#1 0x401234 app <unresolved>"))

  let json_str = @Symbolize.format_symbolized_json(frames)
  assert_true(@json.valid(json_str))
  match @json.parse(json_str) {
    Object(root) => {
      match root.get("count") {
        Some(Number(n, ..)) => assert_eq(n, 2.0)
        _ => fail("expected count number")
      }
      match root.get("frames") {
        Some(Array(arr)) => {
          assert_eq(arr.length(), 2)
          match arr[0] {
            Object(f0) => {
              match f0.get("resolved_symbol") {
                Some(String(s)) => assert_eq(s, "crash_inner")
                _ => fail("expected resolved_symbol")
              }
              match f0.get("resolved_location") {
                Some(String(s)) => assert_eq(s, "src/main.c:42")
                _ => fail("expected resolved_location")
              }
            }
            _ => fail("expected frame object")
          }
        }
        _ => fail("expected frames array")
      }
    }
    _ => fail("expected root JSON object")
  }

  assert_eq(@Symbolize.format_symbolized_text([]), "No crash frames found.\n")
}

///|
fn extract_nm_symbol_hex(nm_stdout : String, sym_name : String) -> String? {
  for line_view in nm_stdout.split("\n") {
    let line = line_view.trim().to_owned()
    if line.has_suffix(" _\{sym_name}") || line.has_suffix(" \{sym_name}") {
      match line.find(" ") {
        Some(i) => {
          let hex = line.clamped_view(start=0, end=i).trim().to_owned()
          if hex.length() > 0 {
            return Some("0x" + hex)
          }
        }
        None => ()
      }
    }
  }
  None
}

///|
async test "symbolize_log batch-resolves real binary symbols and file:line" {
  @fs.mkdir("scratchpad", recursive=true, allow_existing=true)
  let c_path = "scratchpad/symbolize_probe.c"
  let bin_path = "scratchpad/symbolize_probe.exe"
  let dsym_path = "scratchpad/symbolize_probe.exe.dSYM"
  let c_src =
    #|#include <stdio.h>
    #|__attribute__((noinline)) void xtool_sym_inner(void) { puts("inner"); }
    #|__attribute__((noinline)) void xtool_sym_outer(void) { xtool_sym_inner(); }
    #|int main(void) { xtool_sym_outer(); return 0; }
    #|
  @fs.write_text(c_path, c_src, create_mode=CreateOrTruncate)
  defer (@fs.remove(c_path, allow_missing=true) catch { _ => () })
  defer (@fs.remove(bin_path, allow_missing=true) catch { _ => () })
  defer (@fs.remove(dsym_path, recursive=true, allow_missing=true) catch {
    _ => ()
  })

  let run_exit = async fn(cmd : String, args : Array[String]) -> Int32 {
    let r = @process.run(
      cmd,
      args[:],
      stdin=Empty,
      stdout=Collect,
      stderr=Collect,
      accepted_exit_code=_ => true,
    ) catch {
      _ => return -1
    }
    r.exit_code
  }
  let mut cc_code = run_exit("cc", ["-g", "-O0", c_path, "-o", bin_path])
  if cc_code != 0 {
    cc_code = run_exit("clang", ["-g", "-O0", c_path, "-o", bin_path])
  }
  let nm_res = Some(
    @process.run(
      "nm",
      ["-n", bin_path][:],
      stdin=Empty,
      stdout=Collect,
      stderr=Collect,
      accepted_exit_code=_ => true,
    ),
  ) catch {
    _ => None
  }
  let has_llvm_sym = run_exit("llvm-symbolizer", ["--version"]) == 0 ||
    (
      @env.get_env_var("DEV_LLVM_BIN") is Some(d) &&
      @fs.exists("\{d}/llvm-symbolizer")
    )
  let has_atos = @async.platform is MacOS && @fs.exists("/usr/bin/atos")
  if cc_code == 0 &&
    nm_res is Some(nm_ok) &&
    nm_ok.exit_code == 0 &&
    (has_llvm_sym || has_atos) {
    let nm_out = nm_ok.stdout_text()
    let addr_inner = match extract_nm_symbol_hex(nm_out, "xtool_sym_inner") {
      Some(a) => a
      None => fail("missing xtool_sym_inner address in nm output")
    }
    let addr_outer = match extract_nm_symbol_hex(nm_out, "xtool_sym_outer") {
      Some(a) => a
      None => fail("missing xtool_sym_outer address in nm output")
    }

    let crash_log =
      $|0   symbolize_probe.exe   \{addr_inner} 0x100000000 + 0
      $|1   symbolize_probe.exe   \{addr_outer} 0x100000000 + 0
      $|
    let resolved = @Symbolize.symbolize_log(crash_log, bin_path, None)
    assert_eq(resolved.length(), 2)
    assert_eq(resolved[0].resolved_symbol, "xtool_sym_inner")
    assert_true(resolved[0].resolved_location.contains("symbolize_probe.c:2"))
    assert_eq(resolved[1].resolved_symbol, "xtool_sym_outer")
    assert_true(resolved[1].resolved_location.contains("symbolize_probe.c:3"))

    if has_atos {
      let atos_resolved = @Symbolize.symbolize_log(
        crash_log,
        bin_path,
        Some("/usr/bin/atos"),
      )
      assert_eq(atos_resolved.length(), 2)
      assert_eq(atos_resolved[0].resolved_symbol, "xtool_sym_inner")
      assert_true(
        atos_resolved[0].resolved_location.contains("symbolize_probe.c:2"),
      )
      assert_eq(atos_resolved[1].resolved_symbol, "xtool_sym_outer")
      assert_true(
        atos_resolved[1].resolved_location.contains("symbolize_probe.c:3"),
      )
    }
  }

  let fallback_log = "0   missing.exe   0x100001000 0x100000000 + 0\n"
  // Unresolved / missing binary remains graceful without failing
  let missing = @Symbolize.symbolize_log(
    fallback_log,
    "scratchpad/does_not_exist.exe",
    None,
  )
  assert_eq(missing.length(), 1)
  assert_eq(missing[0].resolved_symbol, "")
}

///|
test "extract_atos_target_context selects target module load_addr from multi-module crash log" {
  let multi_module_log =
    #|0   MyApp              0x100004abc 0x100000000 + 19132
    #|1   UIKitCore          0x1a2345678 0x1a2000000 + 3430008
    #|2   MyApp              0x100008def 0x100000000 + 36335
    #|3   libsystem_c.dylib  0x1b0001111 0x1b0000000 + 4369
    #|
  let (load_addr, addrs) = @Symbolize.extract_atos_target_context(
    multi_module_log, "dist/macos-arm64/MyApp.app/Contents/MacOS/MyApp",
  )
  assert_eq(load_addr, Some("0x100000000"))
  assert_eq(addrs, ["0x100004abc", "0x100008def"])
}

///|
test "parse_crash_frames parses Windows PE/PDB and WinDbg frames" {
  let win_log =
    #|00 000000a112340000 00007ff712345678 demo.exe+0x1a40
    #|01 000000a112340040 00007ff712346789 host.dll!0x2b80
    #|
  let frames = @Symbolize.parse_crash_frames(win_log)
  assert_eq(frames.length(), 2)
  assert_eq(frames[0].index, 0)
  assert_eq(frames[0].module_name, "demo.exe")
  assert_eq(frames[0].address, "0x1a40")
  assert_eq(frames[1].index, 1)
  assert_eq(frames[1].module_name, "host.dll")
  assert_eq(frames[1].address, "0x2b80")
}

///|
async test "symbolize_log filters multi-module full device paths using module stem" {
  let base = "scratchpad/symbolize_stem_filter_test"
  @fs.mkdir(base, recursive=true, allow_existing=true)
  defer (@fs.remove(base, recursive=true, allow_missing=true) catch { _ => () })
  let fake_bin = "\{base}/libmyapp.so"
  @fs.write_text(fake_bin, "stub", create_mode=CreateOrTruncate)

  let tombstone =
    #|    #00 pc 0000000000001234  /data/app/~~abc==/com.demo-1/lib/arm64/libmyapp.so
    #|    #01 pc 0000000000005678  /apex/com.android.runtime/lib64/bionic/libc.so
    #|
  let frames = @Symbolize.symbolize_log(tombstone, fake_bin, None)
  assert_eq(frames.length(), 2)
  assert_true(frames[0].module_name.has_suffix("libmyapp.so"))
  assert_true(frames[1].module_name.has_suffix("libc.so"))
  // Foreign module libc.so must remain unresolved (never fed to libmyapp.so)
  assert_eq(frames[1].resolved_symbol, "")
}
