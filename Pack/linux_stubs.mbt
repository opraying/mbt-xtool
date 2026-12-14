///|
let libc_syms : Array[String] = [
  "malloc", "calloc", "realloc", "free", "abort", "exit", "_exit", "memcpy", "memmove",
  "memset", "memcmp", "strlen", "strcmp", "strncmp", "strcpy", "strncpy", "strdup",
  "strndup", "strchr", "strrchr", "strstr", "printf", "fprintf", "sprintf", "snprintf",
  "vsnprintf", "vfprintf", "fopen", "fclose", "fread", "fwrite", "fseek", "ftell",
  "fflush", "open", "close", "read", "write", "lseek", "mkstemp", "unlink", "dlopen",
  "dlsym", "dlclose", "dlerror", "pthread_mutex_lock", "pthread_mutex_unlock", "pthread_mutex_init",
  "pthread_mutex_destroy", "pthread_cond_wait", "pthread_cond_timedwait", "pthread_cond_signal",
  "pthread_cond_broadcast", "pthread_cond_init", "pthread_create", "pthread_join",
  "pthread_self", "usleep", "sleep", "nanosleep", "clock_gettime", "gettimeofday",
  "getenv", "setenv", "unsetenv", "strerror", "qsort", "bsearch",
]

///|
let gobject_prefixes : Array[String] = [
  "g_object_", "g_value_", "g_type_", "g_closure_", "g_signal_", "g_param_", "g_cclosure_",
  "g_boxed_", "g_initially_", "g_enum_", "g_flags_", "g_binding_", "g_weak_ref_",
]

///|
let gio_prefixes : Array[String] = [
  "g_application_", "g_cancellable_", "g_dbus_", "g_file_", "g_async_", "g_task_",
  "g_io_stream_", "g_io_module_", "g_io_extension_", "g_io_scheduler_", "g_io_error_",
  "g_input_", "g_output_", "g_memory_input_", "g_memory_output_", "g_simple_", "g_app_",
  "g_mount_", "g_volume_", "g_drive_", "g_menu_", "g_action_", "g_settings_", "g_subprocess_",
  "g_socket_", "g_tls_", "g_network_", "g_resolver_", "g_icon_", "g_themed_", "g_emblemed_",
  "g_list_store_", "g_list_model_", "g_notification_", "g_permission_", "g_credentials_",
  "g_unix_fd_list_", "g_unix_socket_", "g_desktop_app_", "g_content_type_", "g_data_input_",
  "g_data_output_", "g_buffered_", "g_filter_", "g_converter_", "g_zlib_", "g_charset_converter_",
  "g_inet_", "g_proxy_", "g_seekable_", "g_pollable_", "g_resource_", "g_resources_",
  "g_vfs_", "g_debug_controller_", "g_power_profile_", "g_memory_monitor_", "g_network_monitor_",
  "g_property_action_",
]

///|
let c_decl_skip_toks : Array[String] = [
  "static", "typedef", "return", "if", "while", "for", "switch", "else",
]

///|
fn is_ident_start(c : Int32) -> Bool {
  (c >= 'A'.to_int() && c <= 'Z'.to_int()) ||
  (c >= 'a'.to_int() && c <= 'z'.to_int()) ||
  c == '_'.to_int()
}

///|
fn is_word(c : Int32) -> Bool {
  is_ident_start(c) || (c >= '0'.to_int() && c <= '9'.to_int())
}

///|
fn is_c_space(c : Int32) -> Bool {
  c == ' '.to_int() ||
  c == '\t'.to_int() ||
  c == '\n'.to_int() ||
  c == '\r'.to_int()
}

///|
fn is_decl_prefix_char(c : Int32) -> Bool {
  is_word(c) || c == ' '.to_int() || c == '\t'.to_int() || c == '*'.to_int()
}

///|
fn split_ws(s : String) -> Array[String] {
  let out : Array[String] = []
  let mut start = -1
  let n = s.length()
  for i in 0..<n {
    if is_c_space(s[i].to_int()) {
      if start >= 0 {
        out.push(s[start:i].to_owned())
        start = -1
      }
    } else if start < 0 {
      start = i
    }
  }
  if start >= 0 {
    out.push(s[start:n].to_owned())
  }
  out
}

///|
fn strip_c_comments(raw : String) -> String {
  let n = raw.length()
  let buf = StringBuilder()
  let mut i = 0
  while i < n {
    if raw[i] == '/' && i + 1 < n && raw[i + 1] == '*' {
      i = i + 2
      while i < n && !(raw[i] == '*' && i + 1 < n && raw[i + 1] == '/') {
        if raw[i] == '\n' {
          buf.write_char('\n')
        }
        i = i + 1
      }
      if i + 1 < n {
        i = i + 2
      }
      continue
    }
    if raw[i] == '/' && i + 1 < n && raw[i + 1] == '/' {
      while i < n && raw[i] != '\n' {
        i = i + 1
      }
      continue
    }
    buf.write_char(raw[i].to_int().unsafe_to_char())
    i = i + 1
  }
  buf.to_string()
}

///|
priv struct CScanner {
  txt : String
  n : Int32
  next_stop : FixedArray[Int32]
}

///|
fn CScanner::new(txt : String) -> CScanner {
  let n = txt.length()
  let next_stop = FixedArray::make(n + 1, n)
  for i = n - 1; i >= 0; i = i - 1 {
    let c = txt[i]
    next_stop[i] = if c == ';' || c == '{' || c == '}' {
      i
    } else {
      next_stop[i + 1]
    }
  }
  { txt, n, next_stop, }
}

///|
fn CScanner::code(self : CScanner, i : Int32) -> Int32 {
  self.txt[i].to_int()
}

///|
fn CScanner::try_call(
  self : CScanner,
  s : Int32,
  term : Int32,
) -> (String, Int32)? {
  if !is_ident_start(self.code(s)) || (s > 0 && is_word(self.code(s - 1))) {
    return None
  }
  let mut e = s + 1
  while e < self.n && is_word(self.code(e)) {
    e = e + 1
  }
  let mut j = e
  while j < self.n && is_c_space(self.code(j)) {
    j = j + 1
  }
  if j >= self.n || self.code(j) != '('.to_int() {
    return None
  }
  let q = self.next_stop[j + 1]
  if q >= self.n || self.code(q) != term {
    return None
  }
  let mut k = q - 1
  while k >= j + 1 && is_c_space(self.code(k)) {
    k = k - 1
  }
  if k >= j + 1 && self.code(k) == ')'.to_int() {
    Some((self.txt[s:e].to_owned(), q + 1))
  } else {
    None
  }
}

///|
fn CScanner::match_def(self : CScanner, l : Int32) -> (String, Int32)? {
  let mut s = l
  while s < self.n {
    if self.try_call(s, '{'.to_int()) is Some(m) {
      return Some(m)
    }
    let c = self.code(s)
    if c == '\n'.to_int() ||
      c == '#'.to_int() ||
      c == ';'.to_int() ||
      c == '{'.to_int() ||
      c == '}'.to_int() {
      return None
    }
    s = s + 1
  }
  None
}

///|
fn CScanner::match_decl(self : CScanner, l : Int32) -> (String, String, Int32)? {
  if l >= self.n || !is_ident_start(self.code(l)) {
    return None
  }
  let mut s = l + 1
  while s < self.n {
    if self.try_call(s, ';'.to_int()) is Some((sym, end)) {
      return Some((self.txt[l:s].to_owned(), sym, end))
    }
    if !is_decl_prefix_char(self.code(s)) {
      return None
    }
    s = s + 1
  }
  None
}

///|
fn[T] CScanner::each_line_match(
  self : CScanner,
  matcher : (CScanner, Int32) -> (T, Int32)?,
  f : (T) -> Unit,
) -> Unit {
  let mut i = 0
  while i <= self.n {
    if i == 0 || self.code(i - 1) == '\n'.to_int() {
      if matcher(self, i) is Some((v, end)) {
        f(v)
        i = end
        continue
      }
    }
    i = i + 1
  }
}

///|
fn extract_c_extern_funcs(c_files : Array[String]) -> Map[String, Unit] {
  let defined : Map[String, Unit] = Map([])
  let externs : Map[String, Unit] = Map([])
  for file_path in c_files {
    let raw = @CoreFfi.fs_read_text(file_path) catch { _ => continue }
    let sc = CScanner::new(strip_c_comments(raw))
    sc.each_line_match(CScanner::match_def, fn(name) { defined[name] = () })
    sc.each_line_match(
      fn(sc, l) {
        match sc.match_decl(l) {
          Some((prefix, sym, end)) => Some(((prefix, sym), end))
          None => None
        }
      },
      fn(m) {
        let (prefix, sym) = m
        let toks = split_ws(prefix)
        let first_tok = if toks.length() > 0 { toks[0] } else { "" }
        if c_decl_skip_toks.contains(first_tok) {
          return
        }
        if libc_syms.contains(sym) ||
          sym.has_prefix("linux_") ||
          sym.has_prefix("mbt_") ||
          sym.has_prefix("moonbit_") {
          return
        }
        externs[sym] = ()
      },
    )
  }
  for d, _ in defined {
    externs.remove(d)
  }
  externs
}

///|
pub fn route_symbol_to_soname(sym : String, pkg_soname : String) -> String {
  if sym.has_prefix("cairo_gobject_") {
    "libcairo-gobject.so.2"
  } else if sym.has_prefix("cairo_") {
    "libcairo.so.2"
  } else if gobject_prefixes.iter().any(fn(p) { sym.has_prefix(p) }) {
    "libgobject-2.0.so.0"
  } else if gio_prefixes.iter().any(fn(p) { sym.has_prefix(p) }) {
    "libgio-2.0.so.0"
  } else if sym.has_prefix("g_") && !sym.has_prefix("g_sk_") {
    "libglib-2.0.so.0"
  } else {
    pkg_soname
  }
}

///|
fn ifs_target_for_arch(arch : String) -> String {
  let a = arch.trim().to_owned()
  if a.contains("-linux-") {
    a
  } else {
    match a {
      "amd64" | "x64" | "x86_64" => "x86_64-linux-gnu"
      "arm64" | "aarch64" => "aarch64-linux-gnu"
      other => "\{other}-linux-gnu"
    }
  }
}

///|
fn resolve_llvm_ifs_bin(explicit : String) -> String raise PackError {
  if !explicit.is_empty() {
    let ok = @CoreFfi.fs_is_file(explicit) catch { _ => false }
    if ok {
      return explicit
    }
    raise PackError("llvm-ifs not found at '\{explicit}'")
  }
  if @env.get_env_var("DEV_LLVM_BIN") is Some(dir) && !dir.is_empty() {
    let cand = join_path(dir, "llvm-ifs")
    let ok = @CoreFfi.fs_is_file(cand) catch { _ => false }
    if ok {
      return cand
    }
  }
  match find_in_path("llvm-ifs") {
    Some(p) => p
    None =>
      raise PackError(
        "llvm-ifs not found (set DEV_LLVM_BIN or pass llvm_ifs_bin)",
      )
  }
}

///|
pub fn render_ifs_stub(
  soname : String,
  target : String,
  symbols : Array[String],
) -> String {
  let buf = StringBuilder()
  buf.write_string("--- !ifs-v1\n")
  buf.write_string("IfsVersion: 3.0\n")
  buf.write_string("SoName: \{soname}\n")
  buf.write_string("Target: \{target}\n")
  buf.write_string("Symbols:\n")
  for sym in sort_strings(symbols) {
    buf.write_string("  - { Name: \{sym}, Type: Func }\n")
  }
  buf.write_string("...\n")
  buf.to_string()
}

///|
pub fn generate_linux_micro_stubs(
  mbt_linux_dir : String,
  out_dir : String,
  arch : String,
  llvm_ifs_bin : String,
) -> Array[String] raise PackError {
  let gen_root = join_path(mbt_linux_dir, "generated")
  let gen_exists = @CoreFfi.fs_is_dir(gen_root) catch { _ => false }
  if !gen_exists {
    raise PackError("mbt-linux generated directory not found: '\{gen_root}'")
  }
  let llvm_ifs = resolve_llvm_ifs_bin(llvm_ifs_bin)
  let ifs_target = ifs_target_for_arch(arch)
  @CoreFfi.fs_mkdir_all(out_dir) catch {
    err => raise PackError("mkdir '\{out_dir}': \{err}")
  }

  let by_soname : Map[String, Map[String, Unit]] = Map([])
  let pkg_dirs : Array[(String, String)] = []

  let runtime_dir = join_path(mbt_linux_dir, "LinuxRuntime")
  let has_runtime = @CoreFfi.fs_is_dir(runtime_dir) catch { _ => false }
  if has_runtime {
    pkg_dirs.push((runtime_dir, "libglib-2.0.so.0"))
  }

  let pkg_names = @CoreFfi.fs_list_dir(gen_root) catch {
    err => raise PackError("list_dir '\{gen_root}': \{err}")
  }
  for pkg in pkg_names {
    let pdir = join_path(gen_root, pkg)
    let is_dir = @CoreFfi.fs_is_dir(pdir) catch { _ => false }
    if !is_dir {
      continue
    }
    let link_path = join_path(pdir, "link.json")
    let has_link = @CoreFfi.fs_is_file(link_path) catch { _ => false }
    if !has_link {
      continue
    }
    let raw_link = @CoreFfi.fs_read_text(link_path) catch {
      err => raise PackError("read '\{link_path}': \{err}")
    }
    let doc = @json.parse(raw_link) catch {
      err => raise PackError("parse '\{link_path}': \{err}")
    }
    guard doc is Object(obj) else { continue }
    let has_lazy = match obj.get("lazy_soname") {
      Some(String(s)) => !s.is_empty()
      _ => false
    }
    if has_lazy {
      continue
    }
    guard obj.get("soname") is Some(String(soname)) && !soname.is_empty() else {
      continue
    }
    if !by_soname.contains(soname) {
      by_soname[soname] = Map([])
    }
    pkg_dirs.push((pdir, soname))
  }

  for entry in pkg_dirs {
    let (pdir, default_soname) = entry
    let files = @CoreFfi.fs_list_dir(pdir) catch { _ => continue }
    let c_files : Array[String] = []
    for f in files {
      if f.has_suffix(".c") {
        c_files.push(join_path(pdir, f))
      }
    }
    let syms = extract_c_extern_funcs(c_files)
    for sym, _ in syms {
      let target_so = route_symbol_to_soname(sym, default_soname)
      match by_soname.get(target_so) {
        Some(set) => set[sym] = ()
        None => by_soname[target_so] = Map::from_array([(sym, ())])
      }
    }
  }

  let produced : Array[String] = []
  let sonames = sort_strings(by_soname.keys().collect())
  for soname in sonames {
    guard by_soname.get(soname) is Some(sym_map) else { continue }
    let syms = sym_map.keys().collect()
    if syms.is_empty() {
      continue
    }
    let ifs_path = join_path(out_dir, "\{soname}.ifs")
    let so_path = join_path(out_dir, soname)
    let ifs_content = render_ifs_stub(soname, ifs_target, syms)
    @CoreFfi.fs_write_text(ifs_path, ifs_content, mode=420) catch {
      err => raise PackError("write '\{ifs_path}': \{err}")
    }
    run_checked(llvm_ifs, [
      "--input-format=IFS",
      "--output-elf=\{so_path}",
      ifs_path,
    ])
    |> ignore
    produced.push(so_path)
  }
  produced
}
