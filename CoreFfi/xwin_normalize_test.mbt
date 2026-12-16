///|
test "normalize_xwin_sysroot creates case-compat symlinks idempotently" {
  let base = "_build/xwin_normalize_test"
  @CoreFfi.fs_remove_all(base) catch {
    _ => ()
  }
  @CoreFfi.fs_mkdir_all("\{base}/sdk/include/um")
  @CoreFfi.fs_mkdir_all("\{base}/sdk/lib/um/x86_64")
  let probe_target = "\{base}/probe.txt"
  let probe_link = "\{base}/probe_link.txt"
  @CoreFfi.fs_write_text(probe_target, "ok")
  let symlink_supported = try {
    @CoreFfi.fs_symlink("probe.txt", probe_link)
    @CoreFfi.fs_exists(probe_link)
  } catch {
    @CoreFfi.CoreError(_) => false
  }
  if !symlink_supported {
    @CoreFfi.fs_remove_all(base)
    return
  }
  @CoreFfi.fs_write_text("\{base}/sdk/include/um/mswsock.h", "// mswsock\n")
  @CoreFfi.fs_write_text("\{base}/sdk/include/um/SHCore.h", "// shcore\n")
  @CoreFfi.fs_write_text("\{base}/sdk/lib/um/x86_64/bcrypt.lib", "lib")
  @CoreFfi.fs_write_text("\{base}/sdk/lib/um/x86_64/DbgHelp.Lib", "lib")
  @CoreFfi.normalize_xwin_sysroot(base)
  // Running a second time must be a safe no-op.
  @CoreFfi.normalize_xwin_sysroot(base)
  assert_true(@CoreFfi.fs_exists("\{base}/sdk/include/um/Mswsock.h"))
  assert_true(@CoreFfi.fs_exists("\{base}/sdk/include/um/shcore.h"))
  assert_true(@CoreFfi.fs_exists("\{base}/sdk/lib/um/x86_64/Bcrypt.lib"))
  assert_true(@CoreFfi.fs_exists("\{base}/sdk/lib/um/x86_64/BCrypt.lib"))
  assert_true(@CoreFfi.fs_exists("\{base}/sdk/lib/um/x86_64/dbghelp.lib"))
  assert_true(@CoreFfi.fs_exists("\{base}/sdk/lib/um/x86_64/DbgHelp.lib"))
  @CoreFfi.fs_remove_all(base)
}
