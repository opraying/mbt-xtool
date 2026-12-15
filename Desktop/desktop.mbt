///|
/// Standalone pure-MoonBit FreeDesktop `.desktop` / INI parser, AST, and serializer.

///|
#derive(Eq, Debug)
pub(all) suberror DesktopError {
  DesktopError(String)
}

///|
pub impl Show for DesktopError with fn output(self, logger) {
  match self {
    DesktopError(msg) => logger.write_string("DesktopError: \{msg}")
  }
}

///|
#derive(Eq, Debug)
pub(all) struct DesktopSection {
  name : String
  entries : Array[(String, String)]
}

///|
#derive(Eq, Debug)
pub(all) struct DesktopFile {
  sections : Array[DesktopSection]
}

///|
pub fn DesktopFile::new(sections : Array[DesktopSection]) -> DesktopFile {
  { sections, }
}

///|
pub fn DesktopFile::get(
  self : DesktopFile,
  section : String,
  key : String,
) -> String? {
  for sec in self.sections {
    if sec.name == section {
      for pair in sec.entries {
        if pair.0 == key {
          return Some(pair.1)
        }
      }
    }
  }
  None
}

///|
/// Sets or appends `key = val` inside `section`, creating the section if absent.
pub fn DesktopFile::set(
  self : DesktopFile,
  section : String,
  key : String,
  val : String,
) -> DesktopFile {
  let out : Array[DesktopSection] = []
  let mut found_sec = false
  for sec in self.sections {
    if sec.name == section {
      found_sec = true
      let entries : Array[(String, String)] = []
      let mut replaced = false
      for pair in sec.entries {
        if pair.0 == key {
          entries.push((key, val))
          replaced = true
        } else {
          entries.push(pair)
        }
      }
      if !replaced {
        entries.push((key, val))
      }
      out.push({ name: sec.name, entries, })
    } else {
      out.push(sec)
    }
  }
  if !found_sec {
    out.push({ name: section, entries: [(key, val)], })
  }
  { sections: out, }
}

///|
fn sanitize_val(raw : String) -> String {
  let buf = StringBuilder()
  for ch in raw {
    if ch == '\n' || ch == '\r' || ch == '\u{0000}' {
      buf.write_char(' ')
    } else {
      buf.write_char(ch)
    }
  }
  buf.to_string().trim().to_owned()
}

///|
/// Parses a freedesktop.org `.desktop` / INI file.
/// Tolerates UTF-8 BOM, CRLF line endings, and `#` or `;` comment lines.
pub fn parse_desktop(src : String) -> DesktopFile raise DesktopError {
  let cleaned = if src.has_prefix("\u{FEFF}") {
    src.clamped_view(start=1, end=src.length()).to_owned()
  } else {
    src
  }
  let sections : Array[DesktopSection] = []
  let mut cur_name = ""
  let mut cur_entries : Array[(String, String)] = []
  let mut line_no = 0
  for raw_line in cleaned.split("\n") {
    line_no += 1
    let line = raw_line.trim().to_owned()
    if line.is_empty() || line.has_prefix("#") || line.has_prefix(";") {
      continue
    }
    if line.has_prefix("[") && line.has_suffix("]") && line.length() > 2 {
      if !cur_name.is_empty() {
        sections.push({ name: cur_name, entries: cur_entries, })
      }
      cur_name = line.clamped_view(start=1, end=line.length() - 1).to_owned()
      cur_entries = []
      continue
    }
    if cur_name.is_empty() {
      raise DesktopError("Line \{line_no}: key-value outside [Section]")
    }
    match line.find("=") {
      Some(eq) if eq > 0 => {
        let k = line.clamped_view(start=0, end=eq).trim().to_owned()
        let v = line
          .clamped_view(start=eq + 1, end=line.length())
          .trim()
          .to_owned()
        cur_entries.push((k, v))
      }
      _ => raise DesktopError("Line \{line_no}: expected 'Key=Value'")
    }
  }
  if !cur_name.is_empty() {
    sections.push({ name: cur_name, entries: cur_entries, })
  }
  { sections, }
}

///|
pub fn render_desktop(doc : DesktopFile) -> String {
  let buf = StringBuilder()
  for i, sec in doc.sections {
    if i > 0 {
      buf.write_char('\n')
    }
    buf.write_char('[')
    buf.write_string(sanitize_val(sec.name))
    buf.write_string("]\n")
    for pair in sec.entries {
      let k = sanitize_val(pair.0)
      let v = sanitize_val(pair.1)
      if !k.is_empty() {
        buf.write_string("\{k}=\{v}\n")
      }
    }
  }
  buf.to_string()
}
