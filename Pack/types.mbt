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
fn join_path(a : String, b : String) -> String {
  if a.is_empty() {
    b
  } else if b.is_empty() {
    a
  } else if a.has_suffix("/") {
    let clean_b = if b.has_prefix("/") { b[1:].to_owned() } else { b }
    a + clean_b
  } else if b.has_prefix("/") {
    a + b
  } else {
    a + "/" + b
  }
}

///|
fn validate_rel_path(rel : String) -> String raise PackError {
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
fn xml_escape(s : String) -> String {
  let buf = StringBuilder()
  for ch in s {
    match ch {
      '&' => buf.write_string("&amp;")
      '<' => buf.write_string("&lt;")
      '>' => buf.write_string("&gt;")
      '"' => buf.write_string("&quot;")
      '\'' => buf.write_string("&apos;")
      _ => buf.write_char(ch)
    }
  }
  buf.to_string()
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
fn copy_tree(src : String, dst : String) -> Array[String] raise PackError {
  let copied : Array[String] = []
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
      let sub = copy_tree(join_path(src, name), join_path(dst, name))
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
fn run_checked(
  program : String,
  args : Array[String],
  cwd? : String,
) -> @CoreFfi.ExecOutput raise PackError {
  let res = match cwd {
    Some(c) =>
      @CoreFfi.exec(program, args, cwd=c) catch {
        err => raise PackError("exec '\{program}': \{err}")
      }
    None =>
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
fn find_in_path(bin_name : String) -> String? {
  match @env.get_env_var("PATH") {
    None => None
    Some(path_env) => {
      for dir_view in path_env.split(":") {
        let dir = dir_view.to_owned()
        if dir.is_empty() {
          continue
        }
        let candidate = join_path(dir, bin_name)
        let ok = @CoreFfi.fs_is_file(candidate) catch { _ => false }
        if ok {
          return Some(candidate)
        }
      }
      None
    }
  }
}
