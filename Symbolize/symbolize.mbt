///|
/// Crash log parser and batch symbolizer (`llvm-symbolizer` / `atos` fallback).

///|
#derive(Eq, Debug)
pub(all) struct CrashFrame {
  raw_line : String
  index : Int32
  address : String
  module_name : String
  resolved_symbol : String
  resolved_location : String
}

///|
priv struct ParsedFrame {
  frame : CrashFrame
  load_addr : String?
  is_relative : Bool
}

///|
priv enum SymbolizerKind {
  LlvmSymbolizer
  Atos
}

///|
priv struct SymbolizerTool {
  kind : SymbolizerKind
  path : String
}

///|
fn slice_str(s : String, start : Int32, end : Int32) -> String {
  s.clamped_view(start~, end~).to_owned()
}

///|
fn strip_trailing_cr(s : String) -> String {
  if s.has_suffix("\r") {
    slice_str(s, 0, s.length() - 1)
  } else {
    s
  }
}

///|
fn is_ws(ch : Char) -> Bool {
  ch == ' ' || ch == '\t'
}

///|
fn is_ascii_digit(ch : Char) -> Bool {
  ch >= '0' && ch <= '9'
}

///|
fn is_hex_digit(ch : Char) -> Bool {
  (ch >= '0' && ch <= '9') ||
  (ch >= 'a' && ch <= 'f') ||
  (ch >= 'A' && ch <= 'F')
}

///|
fn parse_uint_decimal(s : String) -> Int32? {
  if s.length() == 0 {
    return None
  }
  let mut acc : Int64 = 0
  for ch in s {
    if !is_ascii_digit(ch) {
      return None
    }
    let d = (ch.to_int() - '0'.to_int()).to_int64()
    acc = acc * 10 + d
    if acc > 2147483647 {
      return None
    }
  }
  Some(acc.to_int())
}

///|
fn normalize_hex_addr(raw : String) -> String? {
  let trimmed = raw.trim().to_owned()
  let digits = if trimmed.has_prefix("0x") || trimmed.has_prefix("0X") {
    slice_str(trimmed, 2, trimmed.length())
  } else {
    trimmed
  }
  if digits.length() == 0 {
    return None
  }
  for ch in digits {
    if !is_hex_digit(ch) {
      return None
    }
  }
  Some("0x" + digits)
}

///|
fn join_path(a : String, b : String) -> String {
  if a.length() == 0 {
    return b
  }
  if b.length() == 0 {
    return a
  }
  if b.has_prefix("/") {
    return b
  }
  let left = if a.has_suffix("/") { slice_str(a, 0, a.length() - 1) } else { a }
  "\{left}/\{b}"
}

///|
fn non_empty_env(name : String) -> String? {
  match @env.get_env_var(name) {
    Some(v) => {
      let t = v.trim().to_owned()
      if t.length() > 0 {
        Some(t)
      } else {
        None
      }
    }
    None => None
  }
}

///|
fn chars_of(s : String) -> Array[Char] {
  let out : Array[Char] = []
  for ch in s {
    out.push(ch)
  }
  out
}

///|
fn string_from_chars(chars : Array[Char], start : Int32, end : Int32) -> String {
  let sb = StringBuilder()
  let mut i = start
  while i < end {
    sb.write_char(chars[i])
    i += 1
  }
  sb.to_string()
}

///|
fn skip_ws_chars(chars : Array[Char], pos : Int32) -> Int32 {
  let mut i = pos
  while i < chars.length() && is_ws(chars[i]) {
    i += 1
  }
  i
}

///|
fn read_non_ws_chars(chars : Array[Char], pos : Int32) -> (String, Int32) {
  let mut i = pos
  while i < chars.length() && !is_ws(chars[i]) {
    i += 1
  }
  (string_from_chars(chars, pos, i), i)
}

///|
fn parse_android_at(
  chars : Array[Char],
  hash_pos : Int32,
  raw_line : String,
) -> ParsedFrame? {
  let n = chars.length()
  let mut i = hash_pos + 1
  let d_start = i
  while i < n && is_ascii_digit(chars[i]) {
    i += 1
  }
  if i == d_start || i >= n || !is_ws(chars[i]) {
    return None
  }
  let idx = match parse_uint_decimal(string_from_chars(chars, d_start, i)) {
    Some(v) => v
    None => return None
  }
  i = skip_ws_chars(chars, i)
  let (pc_tok, after_pc) = read_non_ws_chars(chars, i)
  if pc_tok != "pc" || after_pc >= n || !is_ws(chars[after_pc]) {
    return None
  }
  i = skip_ws_chars(chars, after_pc)
  let (addr_tok, after_addr) = read_non_ws_chars(chars, i)
  let address = match normalize_hex_addr(addr_tok) {
    Some(a) => a
    None => return None
  }
  i = skip_ws_chars(chars, after_addr)
  let module_name = if i < n {
    let (mod_tok, _) = read_non_ws_chars(chars, i)
    if mod_tok.has_prefix("(") {
      ""
    } else {
      mod_tok
    }
  } else {
    ""
  }
  Some({
    frame: {
      raw_line,
      index: idx,
      address,
      module_name,
      resolved_symbol: "",
      resolved_location: "",
    },
    load_addr: None,
    is_relative: false,
  })
}

///|
fn parse_android_frame(raw_line : String) -> ParsedFrame? {
  let chars = chars_of(raw_line)
  let n = chars.length()
  for i in 0..<n {
    if chars[i] == '#' && (i == 0 || is_ws(chars[i - 1])) {
      if parse_android_at(chars, i, raw_line) is Some(parsed) {
        return Some(parsed)
      }
    }
  }
  None
}

///|
fn parse_apple_frame(raw_line : String) -> ParsedFrame? {
  let trimmed = raw_line.trim().to_owned()
  if trimmed.length() == 0 {
    return None
  }
  let chars = chars_of(trimmed)
  let n = chars.length()
  let mut i = 0
  while i < n && is_ascii_digit(chars[i]) {
    i += 1
  }
  if i == 0 || i >= n || !is_ws(chars[i]) {
    return None
  }
  let idx = match parse_uint_decimal(string_from_chars(chars, 0, i)) {
    Some(v) => v
    None => return None
  }
  let mod_start = skip_ws_chars(chars, i)
  let mut addr_start = -1
  let mut j = mod_start
  while j + 2 < n {
    if is_ws(chars[j]) &&
      chars[j + 1] == '0' &&
      (chars[j + 2] == 'x' || chars[j + 2] == 'X') {
      addr_start = j + 1
      break
    }
    j += 1
  }
  if addr_start < 0 {
    return None
  }
  let module_name = string_from_chars(chars, mod_start, addr_start - 1)
    .trim()
    .to_owned()
  if module_name.length() == 0 || module_name.contains(":") {
    return None
  }
  let (addr_tok, after_addr) = read_non_ws_chars(chars, addr_start)
  let address = match normalize_hex_addr(addr_tok) {
    Some(a) => a
    None => return None
  }
  let mut load_addr : String? = None
  let t1 = skip_ws_chars(chars, after_addr)
  if t1 < n {
    let (tok1, after_t1) = read_non_ws_chars(chars, t1)
    if tok1.has_prefix("0x") || tok1.has_prefix("0X") {
      if normalize_hex_addr(tok1) is Some(base) {
        let t2 = skip_ws_chars(chars, after_t1)
        let (plus_tok, after_plus) = read_non_ws_chars(chars, t2)
        if plus_tok == "+" {
          let t3 = skip_ws_chars(chars, after_plus)
          let (off_tok, _) = read_non_ws_chars(chars, t3)
          if parse_uint_decimal(off_tok) is Some(_) {
            load_addr = Some(base)
          }
        }
      }
    }
  }
  Some({
    frame: {
      raw_line,
      index: idx,
      address,
      module_name,
      resolved_symbol: "",
      resolved_location: "",
    },
    load_addr,
    is_relative: false,
  })
}

///|
fn find_plus_0x_paren(s : String) -> Int32? {
  match s.find("(+0x") {
    Some(i) => Some(i)
    None => s.find("(+0X")
  }
}

///|
fn parse_bracketed_hex(s : String) -> String? {
  if !s.has_prefix("[") || !s.has_suffix("]") || s.length() < 4 {
    return None
  }
  let inner = slice_str(s, 1, s.length() - 1).trim().to_owned()
  if !(inner.has_prefix("0x") || inner.has_prefix("0X")) {
    return None
  }
  normalize_hex_addr(inner)
}

///|
fn parse_linux_frame(raw_line : String, auto_index : Int32) -> ParsedFrame? {
  let trimmed = raw_line.trim().to_owned()
  if trimmed.length() == 0 {
    return None
  }
  // Pattern 1: /path/to/app(+0x1234) or /path/to/app(+0x1234) [0x5555...]
  if find_plus_0x_paren(trimmed) is Some(paren_pos) {
    let module_name = slice_str(trimmed, 0, paren_pos).trim().to_owned()
    if module_name.length() > 0 {
      let rest = slice_str(trimmed, paren_pos + 2, trimmed.length())
      if rest.find(")") is Some(rel_close) {
        let addr_raw = slice_str(rest, 0, rel_close)
        if normalize_hex_addr(addr_raw) is Some(address) {
          let tail = slice_str(rest, rel_close + 1, rest.length())
            .trim()
            .to_owned()
          if tail.length() == 0 || parse_bracketed_hex(tail) is Some(_) {
            return Some({
              frame: {
                raw_line,
                index: auto_index,
                address,
                module_name,
                resolved_symbol: "",
                resolved_location: "",
              },
              load_addr: None,
              is_relative: true,
            })
          }
        }
      }
    }
  }
  // Pattern 2: app [0x401234] or /path/to/app(func+0x1a) [0x401234] or [0x401234]
  if !trimmed.has_suffix("]") {
    return None
  }
  let lbrack = match trimmed.rev_find("[") {
    Some(i) => i
    None => return None
  }
  let bracket_part = slice_str(trimmed, lbrack, trimmed.length())
  let address = match parse_bracketed_hex(bracket_part) {
    Some(a) => a
    None => return None
  }
  let prefix = slice_str(trimmed, 0, lbrack).trim().to_owned()
  let module_name = if prefix.has_suffix(")") {
    match prefix.rev_find("(") {
      Some(lparen) => slice_str(prefix, 0, lparen).trim().to_owned()
      None => return None
    }
  } else {
    if prefix.length() > 0 &&
      (prefix.contains(" ") || prefix.contains("\t")) &&
      !prefix.has_prefix("/") &&
      !prefix.has_prefix("./") {
      return None
    }
    prefix
  }
  Some({
    frame: {
      raw_line,
      index: auto_index,
      address,
      module_name,
      resolved_symbol: "",
      resolved_location: "",
    },
    load_addr: None,
    is_relative: false,
  })
}

///|

///|
fn parse_windows_frame(raw_line : String, auto_index : Int32) -> ParsedFrame? {
  let trimmed = raw_line.trim().to_owned()
  if trimmed.is_empty() {
    return None
  }
  // Format 1: `<mod>.exe+0x<off>` or `... <mod>.dll+0x<off>` or WinDbg `00 ... <mod>+0x<off>`
  let tokens : Array[String] = []
  for part in trimmed.split(" ") {
    let t = part.trim().to_owned()
    if !t.is_empty() {
      tokens.push(t)
    }
  }
  if tokens.is_empty() {
    return None
  }
  // Look for `module+0xOFFSET` or `module!0xOFFSET`
  for tok in tokens {
    let clean_tok = tok.trim(chars="()[],;").to_owned()
    let split_pos : Int32? = match clean_tok.find("+0x") {
      Some(i) => Some(i)
      None =>
        match clean_tok.find("+0X") {
          Some(i) => Some(i)
          None =>
            match clean_tok.find("!0x") {
              Some(i) => Some(i)
              None => clean_tok.find("!0X")
            }
        }
    }
    if split_pos is Some(pos) && pos > 0 {
      let mod_name = slice_str(clean_tok, 0, pos)
      let off_raw = slice_str(clean_tok, pos + 1, clean_tok.length())
      let mod_low = mod_name.to_lower()
      let looks_win_mod = mod_low.has_suffix(".exe") ||
        mod_low.has_suffix(".dll") ||
        mod_low.has_suffix(".pdb") ||
        tokens.length() >= 3
      if looks_win_mod && normalize_hex_addr(off_raw) is Some(addr) {
        let idx = if tokens.length() >= 2 {
          parse_uint_decimal(tokens[0]).unwrap_or(auto_index)
        } else {
          auto_index
        }
        return Some({
          frame: {
            raw_line,
            index: idx,
            address: addr,
            module_name: mod_name,
            resolved_symbol: "",
            resolved_location: "",
          },
          load_addr: None,
          is_relative: true,
        })
      }
    }
  }
  None
}

///|
fn parse_crash_frames_internal(log_text : String) -> Array[ParsedFrame] {
  let out : Array[ParsedFrame] = []
  let mut auto_index : Int32 = 0
  for line_view in log_text.split("\n") {
    let raw_line = strip_trailing_cr(line_view.to_owned())
    let parsed = match parse_android_frame(raw_line) {
      Some(p) => Some(p)
      None =>
        match parse_apple_frame(raw_line) {
          Some(p) => Some(p)
          None =>
            match parse_linux_frame(raw_line, auto_index) {
              Some(p) => Some(p)
              None => parse_windows_frame(raw_line, auto_index)
            }
        }
    }
    if parsed is Some(p) {
      out.push(p)
      auto_index += 1
    }
  }
  out
}

///|
/// Parses Android bionic/tombstone, Linux backtrace, Apple crash log, and Windows PE/PDB frames.
pub fn parse_crash_frames(log_text : String) -> Array[CrashFrame] {
  let parsed = parse_crash_frames_internal(log_text)
  let out : Array[CrashFrame] = []
  for p in parsed {
    out.push(p.frame)
  }
  out
}

///|
async fn is_executable_file(path : String) -> Bool {
  if path.length() == 0 {
    return false
  }
  let kind_opt : @fs.FileKind? = Some(@fs.kind(path, follow_symlink=true)) catch {
    _ => None
  }
  match kind_opt {
    Some(Regular) =>
      match @async.platform {
        Windows => true
        _ => @fs.can_execute(path) catch { _ => false }
      }
    _ => false
  }
}

///|
async fn find_in_path(tool_name : String) -> String? {
  let sep = match @async.platform {
    Windows => ";"
    _ => ":"
  }
  guard non_empty_env("PATH") is Some(path_env) else { return None }
  for raw in path_env.split(sep) {
    let dir = raw.trim().to_owned()
    if dir.length() == 0 {
      continue
    }
    let cand = join_path(dir, tool_name)
    if is_executable_file(cand) {
      return Some(cand)
    }
    if @async.platform is Windows && !tool_name.has_suffix(".exe") {
      let exe_cand = cand + ".exe"
      if is_executable_file(exe_cand) {
        return Some(exe_cand)
      }
    }
  }
  None
}

///|
fn nix_store_name_suffix(entry : String) -> String {
  match entry.find("-") {
    Some(i) => slice_str(entry, i + 1, entry.length())
    None => entry
  }
}

///|
async fn latest_nix_store_bin(
  name_needle : String,
  bin_name : String,
) -> String? {
  let store_exists = @fs.exists("/nix/store") catch { _ => false }
  if !store_exists {
    return None
  }
  let entries = @fs.readdir("/nix/store", sort=false) catch { _ => return None }
  let mut best_suffix = ""
  let mut best_path : String? = None
  for entry in entries {
    if entry.has_suffix(".drv") || !entry.contains(name_needle) {
      continue
    }
    let cand = "/nix/store/\{entry}/bin/\{bin_name}"
    if is_executable_file(cand) {
      let suffix = nix_store_name_suffix(entry)
      if best_path is None || suffix > best_suffix {
        best_suffix = suffix
        best_path = Some(cand)
      }
    }
  }
  best_path
}

///|
fn classify_symbolizer_kind(path : String) -> SymbolizerKind {
  let s1 = path.rev_find("/")
  let s2 = path.rev_find("\\")
  let sep_idx = match (s1, s2) {
    (Some(a), Some(b)) => Some(if a > b { a } else { b })
    (Some(a), None) => Some(a)
    (None, Some(b)) => Some(b)
    (None, None) => None
  }
  let base = match sep_idx {
    Some(i) => slice_str(path, i + 1, path.length())
    None => path
  }
  if base == "atos" || base == "atos.exe" {
    Atos
  } else {
    LlvmSymbolizer
  }
}

///|
async fn discover_symbolizer(symbolizer_bin : String?) -> SymbolizerTool? {
  if symbolizer_bin is Some(raw) {
    let spec = raw.trim().to_owned()
    if spec.length() > 0 {
      let resolved = if is_executable_file(spec) {
        Some(spec)
      } else {
        find_in_path(spec)
      }
      return match resolved {
        Some(p) => Some({ kind: classify_symbolizer_kind(p), path: p, })
        None => None
      }
    }
  }
  if non_empty_env("DEV_LLVM_BIN") is Some(dir) {
    let names = if @async.platform is Windows {
      ["llvm-symbolizer.exe", "llvm-symbolizer"]
    } else {
      ["llvm-symbolizer"]
    }
    for name in names {
      let cand = join_path(dir, name)
      if is_executable_file(cand) {
        return Some({ kind: LlvmSymbolizer, path: cand, })
      }
    }
  }
  if find_in_path("llvm-symbolizer") is Some(p) {
    return Some({ kind: LlvmSymbolizer, path: p, })
  }
  if latest_nix_store_bin("dev-llvm", "llvm-symbolizer") is Some(p) {
    return Some({ kind: LlvmSymbolizer, path: p, })
  }
  if @async.platform is MacOS {
    if is_executable_file("/usr/bin/atos") {
      return Some({ kind: Atos, path: "/usr/bin/atos", })
    }
    if find_in_path("atos") is Some(p) {
      return Some({ kind: Atos, path: p, })
    }
  }
  None
}

///|
async fn run_capture(program : String, args : Array[String]) -> (Int32, String) {
  let res = @process.run(
    program,
    args[:],
    stdin=Empty,
    stdout=Collect,
    stderr=Collect,
    accepted_exit_code=_ => true,
  ) catch {
    _ => return (127, "")
  }
  let text = res.stdout_text() catch { _ => "" }
  (res.exit_code, text)
}

///|
fn extract_llvm_json_entry(obj : Map[String, Json]) -> (String, String) {
  guard obj.get("Symbol") is Some(Array(syms)) && syms.length() > 0 else {
    return ("", "")
  }
  for sym_val in syms {
    if sym_val is Object(sym) {
      let fn_name = match sym.get("FunctionName") {
        Some(String(s)) if s != "??" => s.trim().to_owned()
        _ => ""
      }
      let file_name = match sym.get("FileName") {
        Some(String(s)) if s != "??" => s.trim().to_owned()
        _ => ""
      }
      let line_num = match sym.get("Line") {
        Some(Number(n, ..)) => n.to_int()
        _ => 0
      }
      let loc = if file_name.length() > 0 && line_num > 0 {
        "\{file_name}:\{line_num}"
      } else if file_name.length() > 0 {
        file_name
      } else {
        ""
      }
      if fn_name.length() > 0 || loc.length() > 0 {
        return (fn_name, loc)
      }
    }
  }
  ("", "")
}

///|
fn parse_llvm_json_output(
  output : String,
  expected_addrs : Array[String],
) -> Map[String, (String, String)]? {
  let trimmed = output.trim().to_owned()
  if trimmed.length() == 0 {
    return None
  }
  let out : Map[String, (String, String)] = Map([])
  let parsed_opt : Json? = Some(@json.parse(trimmed)) catch { _ => None }
  match parsed_opt {
    Some(Array(entries)) => {
      let count = if entries.length() < expected_addrs.length() {
        entries.length()
      } else {
        expected_addrs.length()
      }
      for i in 0..<count {
        if entries[i] is Object(obj) {
          out[expected_addrs[i]] = extract_llvm_json_entry(obj)
        }
      }
      return Some(out)
    }
    Some(Object(obj)) if expected_addrs.length() == 1 => {
      out[expected_addrs[0]] = extract_llvm_json_entry(obj)
      return Some(out)
    }
    _ => ()
  }
  // Fallback for NDJSON (one JSON object per line)
  let mut idx = 0
  for line_view in trimmed.split("\n") {
    let line = strip_trailing_cr(line_view.to_owned()).trim().to_owned()
    if line.length() == 0 {
      continue
    }
    let obj_opt : Json? = Some(@json.parse(line)) catch { _ => None }
    match obj_opt {
      Some(Object(obj)) if idx < expected_addrs.length() => {
        out[expected_addrs[idx]] = extract_llvm_json_entry(obj)
        idx += 1
      }
      _ => return None
    }
  }
  if idx > 0 {
    Some(out)
  } else {
    None
  }
}

///|
fn format_llvm_location(raw_loc : String) -> String {
  let trimmed = raw_loc.trim().to_owned()
  if trimmed.length() == 0 || trimmed.has_prefix("??") {
    return ""
  }
  // Strip trailing :column when formatted as file:line:col
  if trimmed.rev_find(":") is Some(c2) {
    let col_str = slice_str(trimmed, c2 + 1, trimmed.length())
    if parse_uint_decimal(col_str) is Some(_) {
      let before_col = slice_str(trimmed, 0, c2)
      if before_col.rev_find(":") is Some(c1) {
        let line_str = slice_str(before_col, c1 + 1, before_col.length())
        if parse_uint_decimal(line_str) is Some(line_num) {
          let file_part = slice_str(before_col, 0, c1)
          if file_part == "??" || line_num <= 0 {
            return if file_part == "??" { "" } else { file_part }
          }
          return before_col
        }
      }
    }
  }
  trimmed
}

///|
fn parse_llvm_text_output(
  output : String,
  expected_addrs : Array[String],
) -> Map[String, (String, String)] {
  let out : Map[String, (String, String)] = Map([])
  let blocks : Array[Array[String]] = []
  let mut current : Array[String] = []
  for line_view in output.split("\n") {
    let line = strip_trailing_cr(line_view.to_owned()).trim().to_owned()
    if line.length() == 0 {
      if !current.is_empty() {
        blocks.push(current)
        current = []
      }
    } else {
      current.push(line)
    }
  }
  if !current.is_empty() {
    blocks.push(current)
  }
  let count = if blocks.length() < expected_addrs.length() {
    blocks.length()
  } else {
    expected_addrs.length()
  }
  for i in 0..<count {
    let blk = blocks[i]
    let fn_raw = if blk.length() > 0 { blk[0] } else { "" }
    let loc_raw = if blk.length() > 1 { blk[1] } else { "" }
    let fn_name = if fn_raw == "??" { "" } else { fn_raw }
    let loc = format_llvm_location(loc_raw)
    out[expected_addrs[i]] = (fn_name, loc)
  }
  out
}

///|
fn parse_atos_line(raw : String) -> (String, String) {
  let line = strip_trailing_cr(raw).trim().to_owned()
  if line.length() == 0 || line.has_prefix("0x") || line.has_prefix("0X") {
    return ("", "")
  }
  let in_idx = match line.rev_find(" (in ") {
    Some(i) => i
    None => return ("", "")
  }
  let sym = slice_str(line, 0, in_idx).trim().to_owned()
  if sym.length() == 0 || sym.has_prefix("0x") || sym.has_prefix("0X") {
    return ("", "")
  }
  let after_in = slice_str(line, in_idx + 5, line.length())
  let close_mod = match after_in.find(")") {
    Some(i) => i
    None => return (sym, "")
  }
  let tail = slice_str(after_in, close_mod + 1, after_in.length())
    .trim()
    .to_owned()
  let loc = if tail.has_suffix(")") {
    match tail.rev_find("(") {
      Some(lp) => {
        let inner = slice_str(tail, lp + 1, tail.length() - 1).trim().to_owned()
        if inner.contains(":") {
          inner
        } else {
          ""
        }
      }
      None => ""
    }
  } else {
    ""
  }
  (sym, loc)
}

///|
fn parse_atos_output(
  output : String,
  expected_addrs : Array[String],
) -> Map[String, (String, String)] {
  let out : Map[String, (String, String)] = Map([])
  let lines : Array[String] = []
  for line_view in output.split("\n") {
    let line = strip_trailing_cr(line_view.to_owned()).trim().to_owned()
    if line.length() > 0 {
      lines.push(line)
    }
  }
  let count = if lines.length() < expected_addrs.length() {
    lines.length()
  } else {
    expected_addrs.length()
  }
  for i in 0..<count {
    out[expected_addrs[i]] = parse_atos_line(lines[i])
  }
  out
}

///|
fn target_module_basename(binary_path : String) -> String {
  let norm = binary_path.trim().to_owned().replace_all(old="\\", new="/")
  let cleaned = if norm.has_suffix("/") && norm.length() > 1 {
    slice_str(norm, 0, norm.length() - 1)
  } else {
    norm
  }
  let base = match cleaned.rev_find("/") {
    Some(i) => slice_str(cleaned, i + 1, cleaned.length())
    None => cleaned
  }
  base.trim().to_owned()
}

///|
fn resolve_target_load_address_and_addrs(
  parsed : Array[ParsedFrame],
  binary_path : String,
) -> (String?, Array[String]) {
  let target_mod = target_module_basename(binary_path).to_lower()
  if !target_mod.is_empty() {
    let mut mod_load : String? = None
    let mod_addrs : Array[String] = []
    let seen : Map[String, Bool] = Map([])
    let mut consistent = true
    for p in parsed {
      let m = p.frame.module_name.trim().to_lower()
      if m == target_mod {
        if p.load_addr is Some(la) {
          match mod_load {
            None => mod_load = Some(la)
            Some(prev) => if prev != la { consistent = false }
          }
        }
        if !p.frame.address.is_empty() && seen.get(p.frame.address) is None {
          seen[p.frame.address] = true
          mod_addrs.push(p.frame.address)
        }
      }
    }
    if consistent && !mod_addrs.is_empty() {
      return (mod_load, mod_addrs)
    }
  }
  let seen : Map[String, Bool] = Map([])
  let all_addrs : Array[String] = []
  for p in parsed {
    if !p.frame.address.is_empty() && seen.get(p.frame.address) is None {
      seen[p.frame.address] = true
      all_addrs.push(p.frame.address)
    }
  }
  (uniform_load_address(parsed), all_addrs)
}

///|
pub fn extract_atos_target_context(
  log_text : String,
  binary_path : String,
) -> (String?, Array[String]) {
  resolve_target_load_address_and_addrs(
    parse_crash_frames_internal(log_text),
    binary_path,
  )
}

///|
fn uniform_load_address(parsed : Array[ParsedFrame]) -> String? {
  let mut common : String? = None
  for p in parsed {
    if p.load_addr is Some(la) {
      match common {
        None => common = Some(la)
        Some(prev) => if prev != la { return None }
      }
    }
  }
  common
}

///|
fn normalize_module_stem(raw : String) -> String {
  let base = target_module_basename(raw).trim().to_owned().to_lower()
  if base.is_empty() {
    return ""
  }
  for ext in [".exe", ".dll", ".pdb", ".dylib"] {
    if base.has_suffix(ext) && base.length() > ext.length() {
      return slice_str(base, 0, base.length() - ext.length())
    }
  }
  if base.has_suffix(".so") && base.length() > 3 {
    return slice_str(base, 0, base.length() - 3)
  }
  match base.find(".so.") {
    Some(idx) if idx > 0 => slice_str(base, 0, idx)
    _ => base
  }
}

///|
async fn resolve_pe_or_pdb_obj(binary_path : String) -> (String?, String?) {
  let low = binary_path.to_lower()
  let norm = binary_path.replace_all(old="\\", new="/")
  let parent : String? = match norm.rev_find("/") {
    Some(i) if i > 0 => Some(slice_str(norm, 0, i))
    _ => None
  }
  if low.has_suffix(".pdb") {
    let stem = slice_str(binary_path, 0, binary_path.length() - 4)
    for ext in [".exe", ".dll"] {
      let cand = stem + ext
      if (@fs.exists(cand) catch { _ => false }) {
        return (Some(cand), parent)
      }
    }
    return (None, parent)
  }
  if low.has_suffix(".exe") || low.has_suffix(".dll") {
    return (Some(binary_path), parent)
  }
  (Some(binary_path), None)
}

///|
async fn resolve_batch_with_llvm(
  tool_path : String,
  binary_path : String,
  addrs : Array[String],
  relative_address~ : Bool = false,
) -> Map[String, (String, String)] {
  if addrs.is_empty() {
    return Map([])
  }
  let (obj_opt, fallback_dir) = resolve_pe_or_pdb_obj(binary_path)
  guard obj_opt is Some(obj_path) else { return Map([]) }
  let json_args : Array[String] = [
    "--obj=\{obj_path}",
    "--demangle",
    "--output-style=JSON",
  ]
  if relative_address {
    json_args.push("--relative-address")
  }
  if fallback_dir is Some(dir) {
    json_args.push("--fallback-debug-path=\{dir}")
  }
  for a in addrs {
    json_args.push(a)
  }
  let (code, stdout) = run_capture(tool_path, json_args)
  if code == 0 {
    if parse_llvm_json_output(stdout, addrs) is Some(resolved) {
      return resolved
    }
  }
  let text_args : Array[String] = ["--obj=\{obj_path}", "--demangle"]
  if relative_address {
    text_args.push("--relative-address")
  }
  if fallback_dir is Some(dir) {
    text_args.push("--fallback-debug-path=\{dir}")
  }
  for a in addrs {
    text_args.push(a)
  }
  let (tcode, tout) = run_capture(tool_path, text_args)
  if tcode == 0 {
    return parse_llvm_text_output(tout, addrs)
  }
  Map([])
}

///|
async fn resolve_batch_with_atos(
  tool_path : String,
  binary_path : String,
  load_addr : String?,
  addrs : Array[String],
) -> Map[String, (String, String)] {
  let args : Array[String] = ["-o", binary_path]
  if load_addr is Some(la) {
    args.push("-l")
    args.push(la)
  }
  for a in addrs {
    args.push(a)
  }
  let (code, stdout) = run_capture(tool_path, args)
  if code == 0 {
    return parse_atos_output(stdout, addrs)
  }
  Map([])
}

///|
/// Parses `log_text` and resolves all extracted frame addresses in a single
/// batch invocation of `llvm-symbolizer` (or `atos` fallback on macOS).
pub async fn symbolize_log(
  log_text : String,
  binary_path : String,
  symbolizer_bin : String?,
) -> Array[CrashFrame] {
  let parsed = parse_crash_frames_internal(log_text)
  let base_frames : Array[CrashFrame] = []
  for p in parsed {
    base_frames.push(p.frame)
  }
  if base_frames.is_empty() {
    return base_frames
  }
  let bin = binary_path.trim().to_owned()
  if bin.length() == 0 {
    return base_frames
  }
  let bin_exists = @fs.exists(bin) catch { _ => false }
  if !bin_exists {
    return base_frames
  }
  let tool = match discover_symbolizer(symbolizer_bin) {
    Some(t) => t
    None => return base_frames
  }
  let target_stem = normalize_module_stem(bin)
  let mut has_matching_mod = false
  if !target_stem.is_empty() {
    for p in parsed {
      let m = normalize_module_stem(p.frame.module_name)
      if !m.is_empty() && m == target_stem {
        has_matching_mod = true
        break
      }
    }
  }
  let seen_rel : Map[String, Bool] = Map([])
  let seen_abs : Map[String, Bool] = Map([])
  let rel_addrs : Array[String] = []
  let abs_addrs : Array[String] = []
  for p in parsed {
    let f = p.frame
    let m = normalize_module_stem(f.module_name)
    if has_matching_mod && !m.is_empty() && m != target_stem {
      continue
    }
    if f.address.length() == 0 {
      continue
    }
    if p.is_relative {
      if seen_rel.get(f.address) is None {
        seen_rel[f.address] = true
        rel_addrs.push(f.address)
      }
    } else if seen_abs.get(f.address) is None {
      seen_abs[f.address] = true
      abs_addrs.push(f.address)
    }
  }
  if rel_addrs.is_empty() && abs_addrs.is_empty() {
    return base_frames
  }
  let resolved_rel : Map[String, (String, String)] = Map([])
  let resolved_abs : Map[String, (String, String)] = Map([])
  match tool.kind {
    LlvmSymbolizer => {
      if !rel_addrs.is_empty() {
        for
          k, v in resolve_batch_with_llvm(
            tool.path,
            bin,
            rel_addrs,
            relative_address=true,
          ) {
          resolved_rel[k] = v
        }
      }
      if !abs_addrs.is_empty() {
        for
          k, v in resolve_batch_with_llvm(
            tool.path,
            bin,
            abs_addrs,
            relative_address=false,
          ) {
          resolved_abs[k] = v
        }
      }
    }
    Atos => {
      let (target_load, target_addrs) = resolve_target_load_address_and_addrs(
        parsed, bin,
      )
      let atos_map = resolve_batch_with_atos(
        tool.path,
        bin,
        target_load,
        target_addrs,
      )
      for k, v in atos_map {
        resolved_abs[k] = v
        resolved_rel[k] = v
      }
    }
  }
  let out : Array[CrashFrame] = []
  for p in parsed {
    let f = p.frame
    let m = normalize_module_stem(f.module_name)
    if has_matching_mod && !m.is_empty() && m != target_stem {
      out.push(f)
      continue
    }
    let lookup = if p.is_relative {
      resolved_rel.get(f.address)
    } else {
      resolved_abs.get(f.address)
    }
    match lookup {
      Some((sym, loc)) =>
        out.push({
          raw_line: f.raw_line,
          index: f.index,
          address: f.address,
          module_name: f.module_name,
          resolved_symbol: sym,
          resolved_location: loc,
        })
      None => out.push(f)
    }
  }
  out
}

///|
/// Formats crash frames as human-readable CLI output.
pub fn format_symbolized_text(frames : Array[CrashFrame]) -> String {
  if frames.is_empty() {
    return "No crash frames found.\n"
  }
  let sb = StringBuilder()
  sb.write_string("mx symbolize (\{frames.length()} frames)\n")
  for f in frames {
    sb.write_string("  #\{f.index} \{f.address}")
    if f.module_name.length() > 0 {
      sb.write_string(" \{f.module_name}")
    }
    if f.resolved_symbol.length() > 0 {
      sb.write_string(" \{f.resolved_symbol}")
      if f.resolved_location.length() > 0 {
        sb.write_string(" (\{f.resolved_location})")
      }
    } else if f.resolved_location.length() > 0 {
      sb.write_string(" (\{f.resolved_location})")
    } else {
      sb.write_string(" <unresolved>")
    }
    sb.write_char('\n')
  }
  sb.to_string()
}

///|
/// Formats crash frames as a JSON string.
pub fn format_symbolized_json(frames : Array[CrashFrame]) -> String {
  let items : Array[Json] = []
  for f in frames {
    items.push(
      Json::object({
        "index": Json::number(f.index.to_double()),
        "address": Json::string(f.address),
        "module_name": Json::string(f.module_name),
        "resolved_symbol": Json::string(f.resolved_symbol),
        "resolved_location": Json::string(f.resolved_location),
        "raw_line": Json::string(f.raw_line),
      }),
    )
  }
  Json::object({
    "count": Json::number(frames.length().to_double()),
    "frames": Json::array(items),
  }).stringify(indent=2)
}
