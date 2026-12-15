///|
#derive(Debug)
pub(all) suberror PackError {
  PackError(String)
}

///|
pub impl Show for PackError with fn output(self, logger) {
  let PackError(msg) = self
  logger.write_string("PackError(\{msg})")
}

///|
#derive(Debug)
pub(all) struct PackOutput {
  artifact_path : String
  format : String
  sha256 : String
  extra_files : Array[String]
}

///|
fn is_windows_host() -> Bool {
  match @env.get_env_var("OS") {
    Some(os) if os == "Windows_NT" => true
    _ =>
      @env.get_env_var("WINDIR") is Some(_) ||
      @env.get_env_var("SystemRoot") is Some(_)
  }
}

///|
fn join_path(a : String, b : String) -> String {
  if a.is_empty() {
    b
  } else if b.is_empty() {
    a
  } else if a.has_suffix("/") || a.has_suffix("\\") {
    let clean_b = if b.has_prefix("/") || b.has_prefix("\\") {
      b[1:].to_owned()
    } else {
      b
    }
    a + clean_b
  } else if b.has_prefix("/") || b.has_prefix("\\") {
    a + b
  } else {
    a + "/" + b
  }
}

///|
pub fn validate_filename_segment(
  name : String,
  label : String,
) -> String raise PackError {
  if name.is_empty() || name == "." || name == ".." {
    raise PackError("invalid \{label}: '\{name}'")
  }
  for ch in name {
    if ch == '/' || ch == '\\' || ch.to_int() < 0x20 || ch.to_int() == 0x7F {
      raise PackError(
        "\{label} contains unsafe path or control character: '\{name}'",
      )
    }
  }
  name
}

///|
fn validate_rel_path(rel : String) -> String raise PackError {
  if rel.contains("\\") || rel.contains("\u{0000}") {
    raise PackError("invalid path character in '\{rel}'")
  }
  let mut s = rel.trim().to_owned()
  while s.has_prefix("./") {
    s = s[2:].to_owned()
  }
  while s.has_prefix("/") {
    s = s[1:].to_owned()
  }
  if s.is_empty() {
    raise PackError("relative path must not be empty")
  }
  for part in s.split("/") {
    let seg = part.to_owned()
    if seg.is_empty() || seg == "." || seg == ".." {
      raise PackError("invalid relative path segment in '\{rel}'")
    }
  }
  s
}

///|
fn lex_compare(a : String, b : String) -> Int32 {
  let na = a.length()
  let nb = b.length()
  let n = if na < nb { na } else { nb }
  for i in 0..<n {
    let ca = a[i].to_int()
    let cb = b[i].to_int()
    if ca != cb {
      return ca - cb
    }
  }
  na - nb
}

///|
fn sort_strings(arr : Array[String]) -> Array[String] {
  let out = arr.copy()
  out.sort_by(lex_compare)
  out
}

///|
fn html_escape(s : String) -> String {
  let buf = StringBuilder()
  for ch in s {
    match ch {
      '&' => buf.write_string("&amp;")
      '<' => buf.write_string("&lt;")
      '>' => buf.write_string("&gt;")
      '"' => buf.write_string("&quot;")
      '\'' => buf.write_string("&#39;")
      _ => buf.write_char(ch)
    }
  }
  buf.to_string()
}

///|
fn sanitize_slug(raw : String) -> String {
  let buf = StringBuilder()
  for ch in raw {
    if (ch >= 'a' && ch <= 'z') ||
      (ch >= '0' && ch <= '9') ||
      ch == '-' ||
      ch == '_' {
      buf.write_char(ch)
    } else if ch >= 'A' && ch <= 'Z' {
      buf.write_char(Int32::unsafe_to_char(ch.to_int() + 32))
    } else if ch == ' ' || ch == '.' {
      buf.write_char('-')
    }
  }
  let res = buf.to_string()
  if res.is_empty() {
    "app"
  } else {
    res
  }
}

///|
fn validate_symlink_target_within_depth(
  target : String,
  depth : Int32,
) -> Unit raise PackError {
  if target.is_empty() ||
    target.has_prefix("/") ||
    target.has_prefix("\\") ||
    target.contains("\u{0000}") {
    raise PackError("unsafe absolute or empty symlink target '\{target}'")
  }
  let norm = target.replace_all(old="\\", new="/")
  let mut level = depth
  for part in norm.split("/") {
    let seg = part.to_owned()
    if seg.is_empty() || seg == "." {
      continue
    }
    if seg == ".." {
      level -= 1
      if level < 0 {
        raise PackError("symlink target '\{target}' escapes copy root")
      }
    } else {
      level += 1
    }
  }
}

///|
fn copy_tree_inner(
  src : String,
  dst : String,
  depth : Int32,
) -> Array[String] raise PackError {
  if depth > 32 {
    raise PackError("copy_tree exceeded maximum directory depth at '\{src}'")
  }
  let copied : Array[String] = []
  let is_sym = @CoreFfi.fs_is_symlink(src) catch { _ => false }
  if is_sym {
    let target = @CoreFfi.fs_read_link(src) catch {
      err => raise PackError("read_link '\{src}': \{err}")
    }
    validate_symlink_target_within_depth(target, depth)
    @CoreFfi.fs_symlink(target, dst) catch {
      err => raise PackError("symlink '\{target}' -> '\{dst}': \{err}")
    }
    copied.push(dst)
    return copied
  }
  let is_dir = @CoreFfi.fs_is_dir(src) catch {
    err => raise PackError("stat '\{src}': \{err}")
  }
  if is_dir {
    @CoreFfi.fs_mkdir_all(dst) catch {
      err => raise PackError("mkdir '\{dst}': \{err}")
    }
    let entries = @CoreFfi.fs_list_dir(src) catch {
      err => raise PackError("list_dir '\{src}': \{err}")
    }
    for name in entries {
      let sub = copy_tree_inner(
        join_path(src, name),
        join_path(dst, name),
        depth + 1,
      )
      for p in sub {
        copied.push(p)
      }
    }
  } else {
    @CoreFfi.fs_copy_file(src, dst) catch {
      err => raise PackError("copy '\{src}' -> '\{dst}': \{err}")
    }
    copied.push(dst)
  }
  copied
}

///|
fn copy_tree(src : String, dst : String) -> Array[String] raise PackError {
  copy_tree_inner(src, dst, 0)
}

///|
fn run_checked(
  program : String,
  args : Array[String],
  cwd? : String,
  env? : Map[String, String],
) -> @CoreFfi.ExecOutput raise PackError {
  let res = match (cwd, env) {
    (Some(c), Some(e)) =>
      @CoreFfi.exec(program, args, cwd=c, env=e) catch {
        err => raise PackError("exec '\{program}': \{err}")
      }
    (Some(c), None) =>
      @CoreFfi.exec(program, args, cwd=c) catch {
        err => raise PackError("exec '\{program}': \{err}")
      }
    (None, Some(e)) =>
      @CoreFfi.exec(program, args, env=e) catch {
        err => raise PackError("exec '\{program}': \{err}")
      }
    (None, None) =>
      @CoreFfi.exec(program, args) catch {
        err => raise PackError("exec '\{program}': \{err}")
      }
  }
  if res.exit_code != 0 {
    let detail = if !res.stderr.trim().is_empty() {
      res.stderr.trim().to_owned()
    } else {
      res.stdout.trim().to_owned()
    }
    raise PackError(
      "command '\{program}' failed with exit \{res.exit_code}: \{detail}",
    )
  }
  res
}

///|
fn probe_exec_in_dir(dir : String, bin_name : String) -> String? {
  let suffixes : Array[String] = if is_windows_host() &&
    !bin_name.has_suffix(".exe") &&
    !bin_name.has_suffix(".bat") &&
    !bin_name.has_suffix(".cmd") {
    ["", ".exe", ".bat", ".cmd"]
  } else {
    [""]
  }
  for ext in suffixes {
    let candidate = join_path(dir, "\{bin_name}\{ext}")
    if (@CoreFfi.fs_is_file(candidate) catch { _ => false }) {
      return Some(candidate)
    }
  }
  None
}

///|
fn find_in_path(bin_name : String) -> String? {
  match @env.get_env_var("PATH") {
    None => None
    Some(path_env) => {
      let sep = if is_windows_host() { ";" } else { ":" }
      for dir_view in path_env.split(sep) {
        let dir = dir_view.trim().to_owned()
        if dir.is_empty() {
          continue
        }
        if probe_exec_in_dir(dir, bin_name) is Some(found) {
          return Some(found)
        }
      }
      None
    }
  }
}
