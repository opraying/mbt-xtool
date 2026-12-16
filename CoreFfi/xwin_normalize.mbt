///|
fn join_xwin_path(a : String, b : String) -> String {
  if a.length() == 0 {
    return b
  }
  if b.length() == 0 {
    return a
  }
  let left = if a.has_suffix("/") || a.has_suffix("\\") {
    a.clamped_view(start=0, end=a.length() - 1).to_owned()
  } else {
    a
  }
  "\{left}/\{b}"
}

///|
fn safe_is_dir(path : String) -> Bool {
  fs_is_dir(path) catch {
    _ => false
  }
}

///|
fn safe_is_file(path : String) -> Bool {
  fs_is_file(path) catch {
    _ => false
  }
}

///|
fn safe_exists_or_symlink(path : String) -> Bool {
  let exists = fs_exists(path) catch { _ => false }
  if exists {
    return true
  }
  fs_is_symlink(path) catch {
    _ => false
  }
}

///|
fn ensure_xwin_symlink(
  dir : String,
  target_name : String,
  link_name : String,
) -> Unit {
  if link_name == target_name || target_name.is_empty() || link_name.is_empty() {
    return
  }
  let dst = join_xwin_path(dir, link_name)
  if safe_exists_or_symlink(dst) {
    return
  }
  fs_symlink(target_name, dst) catch {
    _ => ()
  }
}

///|
let pascal_windows_import_libs : Array[String] = [
  "Bcrypt.lib", "BCrypt.lib", "DbgHelp.lib", "Dbghelp.lib", "Ws2_32.lib", "Mswsock.lib",
  "User32.lib", "Gdi32.lib", "Advapi32.lib", "Shell32.lib", "Ole32.lib", "OleAut32.lib",
  "Shlwapi.lib", "Shcore.lib", "SHCore.lib", "Kernel32.lib", "Secur32.lib", "Crypt32.lib",
  "Winmm.lib", "Imm32.lib", "Dwmapi.lib", "Dwrite.lib", "RuntimeObject.lib", "Comdlg32.lib",
  "Comctl32.lib", "Version.lib", "Iphlpapi.lib", "Psapi.lib", "Userenv.lib", "Netapi32.lib",
  "PowrProf.lib", "Wtsapi32.lib", "Ntdll.lib", "D3d11.lib", "Dxgi.lib", "UxTheme.lib",
  "WinHttp.lib", "NCrypt.lib", "WindowsApp.lib",
]

///|
fn ensure_header_alias(dir : String, lower : String, pascal : String) -> Unit {
  if safe_is_file(join_xwin_path(dir, lower)) {
    ensure_xwin_symlink(dir, lower, pascal)
  }
}

///|
/// Creates idempotent case-compatibility symlinks inside an unpacked `xwin`
/// sysroot so case-sensitive Unix hosts (`lld-link` / `clang`) find headers
/// such as `Mswsock.h` and PascalCase Windows import libraries such as `Bcrypt.lib`.
pub fn normalize_xwin_sysroot(xwin_root : String) -> Unit {
  let root = xwin_root.trim().to_owned()
  if root.is_empty() || !safe_is_dir(root) {
    return
  }
  let header_rel_dirs : Array[String] = [
    "sdk/include/um", "sdk/include/shared", "sdk/include/ucrt", "sdk/include/winrt",
    "crt/include",
  ]
  for rel in header_rel_dirs {
    let dir = join_xwin_path(root, rel)
    if !safe_is_dir(dir) {
      continue
    }
    let entries = fs_list_dir(dir) catch { _ => [] }
    for entry in entries {
      if safe_is_file(join_xwin_path(dir, entry)) {
        let lower = entry.to_lower()
        if entry != lower {
          ensure_xwin_symlink(dir, entry, lower)
        }
      }
    }
  }
  // MoonBit runtime and Windows C/C++ code often include PascalCase headers while `xwin` unpacks lowercase.
  let um_dir = join_xwin_path(root, "sdk/include/um")
  if safe_is_dir(um_dir) {
    if safe_is_file(join_xwin_path(um_dir, "MSWSock.h")) {
      ensure_xwin_symlink(um_dir, "MSWSock.h", "Mswsock.h")
    }
    for
      pair in [
        ("mswsock.h", "Mswsock.h"),
        ("windows.h", "Windows.h"),
        ("winsock2.h", "WinSock2.h"),
        ("shlobj.h", "ShlObj.h"),
      ] {
      ensure_header_alias(um_dir, pair.0, pair.1)
    }
  }
  let shared_dir = join_xwin_path(root, "sdk/include/shared")
  if safe_is_dir(shared_dir) {
    for pair in [("ws2tcpip.h", "WS2tcpip.h"), ("basetsd.h", "BaseTsd.h")] {
      ensure_header_alias(shared_dir, pair.0, pair.1)
    }
  }
  let lib_parent_dirs : Array[String] = [
    "sdk/lib/um", "sdk/lib/ucrt", "crt/lib",
  ]
  for rel in lib_parent_dirs {
    let parent_dir = join_xwin_path(root, rel)
    if !safe_is_dir(parent_dir) {
      continue
    }
    let arch_entries = fs_list_dir(parent_dir) catch { _ => [] }
    for arch_entry in arch_entries {
      let arch_dir = join_xwin_path(parent_dir, arch_entry)
      if !safe_is_dir(arch_dir) {
        continue
      }
      let entries = fs_list_dir(arch_dir) catch { _ => [] }
      for entry in entries {
        if safe_is_file(join_xwin_path(arch_dir, entry)) &&
          entry.to_lower().has_suffix(".lib") {
          let lower = entry.to_lower()
          if entry != lower {
            ensure_xwin_symlink(arch_dir, entry, lower)
          }
        }
      }
      for pascal in pascal_windows_import_libs {
        let lower = pascal.to_lower()
        if safe_is_file(join_xwin_path(arch_dir, lower)) {
          ensure_xwin_symlink(arch_dir, lower, pascal)
        }
      }
    }
  }
}
