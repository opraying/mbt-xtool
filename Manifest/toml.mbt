///|
/// Strict TOML parser and shared manifest error/edit-distance utilities.

///|
#derive(Debug, Eq)
pub(all) suberror ManifestError {
  ManifestError(String)
}

///|
pub impl Show for ManifestError with fn output(self, logger) {
  match self {
    ManifestError(msg) => logger.write_string("ManifestError: \{msg}")
  }
}

///|
#derive(Debug, Eq)
pub(all) enum TomlValue {
  TStr(String)
  TInt(Int32)
  TInt64(Int64)
  TFloat(Double)
  TBool(Bool)
  TArray(Array[TomlValue])
  TTable(Map[String, TomlValue])
}

///|
fn to_chars(s : String) -> Array[Char] {
  let out : Array[Char] = []
  for ch in s {
    out.push(ch)
  }
  out
}

///|
pub fn levenshtein_distance(a : String, b : String) -> Int32 {
  let ca = to_chars(a)
  let cb = to_chars(b)
  let m = ca.length()
  let n = cb.length()
  if m == 0 {
    return n
  }
  if n == 0 {
    return m
  }
  let mut prev = Array::make(n + 1, 0)
  let mut curr = Array::make(n + 1, 0)
  for j in 0..<=n {
    prev[j] = j
  }
  for i in 1..<=m {
    curr[0] = i
    for j in 1..<=n {
      let cost = if ca[i - 1] == cb[j - 1] { 0 } else { 1 }
      let del = prev[j] + 1
      let ins = curr[j - 1] + 1
      let sub = prev[j - 1] + cost
      let mut best = if del < ins { del } else { ins }
      if sub < best {
        best = sub
      }
      curr[j] = best
    }
    let tmp = prev
    prev = curr
    curr = tmp
  }
  prev[n]
}

///|
pub fn suggest_closest_key(
  unknown : String,
  allowed : Array[String],
) -> String? {
  let mut best_key : String? = None
  let mut best_dist = 2147483647
  for cand in allowed {
    let d = levenshtein_distance(unknown, cand)
    if d < best_dist {
      best_dist = d
      best_key = Some(cand)
    }
  }
  match best_key {
    None => None
    Some(k) => {
      let max_len = if unknown.length() > k.length() {
        unknown.length()
      } else {
        k.length()
      }
      let threshold = if max_len <= 4 { 2 } else { max_len / 2 + 1 }
      if best_dist <= threshold {
        Some(k)
      } else {
        None
      }
    }
  }
}

///|
pub fn unknown_key_error(
  section : String,
  key : String,
  allowed : Array[String],
) -> ManifestError {
  let where_str = if section.length() == 0 {
    "top-level"
  } else {
    "[\{section}]"
  }
  match suggest_closest_key(key, allowed) {
    Some(suggestion) =>
      ManifestError(
        "Unknown key '\{key}' in \{where_str}; did you mean '\{suggestion}'?",
      )
    None => {
      let allowed_str = allowed.join(", ")
      ManifestError(
        "Unknown key '\{key}' in \{where_str} (allowed: \{allowed_str})",
      )
    }
  }
}

///|
priv struct TomlParser {
  chars : Array[Char]
  len : Int32
  mut pos : Int32
  mut line : Int32
  mut col : Int32
  root : Map[String, TomlValue]
  explicit_tables : Map[String, Bool]
  aot_paths : Map[String, Bool]
  dotted_tables : Map[String, Bool]
}

///|
fn TomlParser::new(src : String) -> TomlParser {
  let chars = to_chars(src)
  {
    chars,
    len: chars.length(),
    pos: 0,
    line: 1,
    col: 1,
    root: Map([]),
    explicit_tables: Map([]),
    aot_paths: Map([]),
    dotted_tables: Map([]),
  }
}

///|
fn TomlParser::eof(self : TomlParser) -> Bool {
  self.pos >= self.len
}

///|
fn TomlParser::peek(self : TomlParser) -> Char? {
  if self.pos < self.len {
    Some(self.chars[self.pos])
  } else {
    None
  }
}

///|
fn TomlParser::peek_at(self : TomlParser, offset : Int32) -> Char? {
  let idx = self.pos + offset
  if idx >= 0 && idx < self.len {
    Some(self.chars[idx])
  } else {
    None
  }
}

///|
fn TomlParser::advance(self : TomlParser) -> Char? {
  if self.pos >= self.len {
    return None
  }
  let ch = self.chars[self.pos]
  self.pos += 1
  if ch == '\n' {
    self.line += 1
    self.col = 1
  } else {
    self.col += 1
  }
  Some(ch)
}

///|
fn[T] TomlParser::fail(
  self : TomlParser,
  msg : String,
) -> T raise ManifestError {
  raise ManifestError("TOML parse error at \{self.line}:\{self.col}: \{msg}")
}

///|
fn TomlParser::skip_ws_inline(self : TomlParser) -> Unit {
  while self.pos < self.len {
    let ch = self.chars[self.pos]
    if ch == ' ' || ch == '\t' {
      let _ = self.advance()
    } else {
      break
    }
  }
}

///|
fn TomlParser::skip_comment(self : TomlParser) -> Unit {
  if self.peek() is Some('#') {
    while self.pos < self.len {
      let ch = self.chars[self.pos]
      if ch == '\n' || ch == '\r' {
        break
      }
      let _ = self.advance()
    }
  }
}

///|
fn TomlParser::consume_newline_or_eof(self : TomlParser) -> Bool {
  match self.peek() {
    None => true
    Some('\n') => {
      let _ = self.advance()
      true
    }
    Some('\r') => {
      let _ = self.advance()
      if self.peek() is Some('\n') {
        let _ = self.advance()
      }
      true
    }
    Some(_) => false
  }
}

///|
fn TomlParser::skip_ws_and_comments_multiline(self : TomlParser) -> Unit {
  for ;; {
    match self.peek() {
      Some(' ') | Some('\t') | Some('\n') | Some('\r') => {
        let _ = self.advance()
      }
      Some('#') => self.skip_comment()
      _ => break
    }
  }
}

///|
fn is_bare_key_char(ch : Char) -> Bool {
  (ch >= 'A' && ch <= 'Z') ||
  (ch >= 'a' && ch <= 'z') ||
  (ch >= '0' && ch <= '9') ||
  ch == '_' ||
  ch == '-'
}

///|
fn hex_val(ch : Char) -> Int32? {
  if ch >= '0' && ch <= '9' {
    Some(ch.to_int() - '0'.to_int())
  } else if ch >= 'a' && ch <= 'f' {
    Some(ch.to_int() - 'a'.to_int() + 10)
  } else if ch >= 'A' && ch <= 'F' {
    Some(ch.to_int() - 'A'.to_int() + 10)
  } else {
    None
  }
}

///|
fn TomlParser::parse_unicode_escape(
  self : TomlParser,
  digits : Int32,
) -> Char raise ManifestError {
  let mut code = 0
  for _ in 0..<digits {
    match self.advance() {
      Some(ch) =>
        match hex_val(ch) {
          Some(v) => code = (code << 4) | v
          None => self.fail("Invalid hex digit '\{ch}' in unicode escape")
        }
      None => self.fail("Unexpected EOF in unicode escape")
    }
  }
  match code.to_char() {
    Some(c) => c
    None => self.fail("Invalid unicode scalar value in escape")
  }
}

///|
fn TomlParser::parse_escape_char(self : TomlParser) -> Char raise ManifestError {
  match self.advance() {
    Some('"') => '"'
    Some('\\') => '\\'
    Some('b') => '\u{0008}'
    Some('f') => '\u{000C}'
    Some('n') => '\n'
    Some('r') => '\r'
    Some('t') => '\t'
    Some('u') => self.parse_unicode_escape(4)
    Some('U') => self.parse_unicode_escape(8)
    Some(other) => self.fail("Invalid escape sequence '\\\{other}'")
    None => self.fail("Unexpected EOF after backslash in string")
  }
}

///|
fn TomlParser::parse_basic_string(
  self : TomlParser,
) -> String raise ManifestError {
  let _ = self.advance() // opening '"'
  if self.peek() is Some('"') && self.peek_at(1) is Some('"') {
    // Multiline basic string """..."""
    let _ = self.advance()
    let _ = self.advance()
    // Trim first immediate newline if present
    if self.peek() is Some('\r') && self.peek_at(1) is Some('\n') {
      let _ = self.advance()
      let _ = self.advance()
    } else if self.peek() is Some('\n') {
      let _ = self.advance()
    }
    let sb = StringBuilder()
    for ;; {
      match self.peek() {
        None => self.fail("Unterminated multiline basic string")
        Some('"') =>
          if self.peek_at(1) is Some('"') && self.peek_at(2) is Some('"') {
            let _ = self.advance()
            let _ = self.advance()
            let _ = self.advance()
            // Up to two extra quotes allowed at closing
            let mut extra = 0
            while self.peek() is Some('"') && extra < 2 {
              let _ = self.advance()
              sb.write_char('"')
              extra += 1
            }
            break
          } else {
            let _ = self.advance()
            sb.write_char('"')
          }
        Some('\\') => {
          let _ = self.advance()
          // Line-ending backslash trims whitespace/newlines
          let mut is_line_trim = false
          let mut look = 0
          while self.peek_at(look) is Some(c) && (c == ' ' || c == '\t') {
            look += 1
          }
          if self.peek_at(look) is Some('\n') ||
            (
              self.peek_at(look) is Some('\r') &&
              self.peek_at(look + 1) is Some('\n')
            ) {
            is_line_trim = true
          }
          if is_line_trim {
            while self.peek() is Some(c) &&
                  (c == ' ' || c == '\t' || c == '\n' || c == '\r') {
              let _ = self.advance()
            }
          } else {
            sb.write_char(self.parse_escape_char())
          }
        }
        Some('\r') => {
          let _ = self.advance()
          if self.peek() is Some('\n') {
            let _ = self.advance()
          }
          sb.write_char('\n')
        }
        Some(ch) => {
          let _ = self.advance()
          sb.write_char(ch)
        }
      }
    }
    return sb.to_string()
  }
  let sb = StringBuilder()
  for ;; {
    match self.advance() {
      None => self.fail("Unterminated basic string")
      Some('"') => break
      Some('\n') | Some('\r') =>
        self.fail("Newline not allowed inside single-line basic string")
      Some('\\') => sb.write_char(self.parse_escape_char())
      Some(ch) => sb.write_char(ch)
    }
  }
  sb.to_string()
}

///|
fn TomlParser::parse_literal_string(
  self : TomlParser,
) -> String raise ManifestError {
  let _ = self.advance() // opening '\''
  if self.peek() is Some('\'') && self.peek_at(1) is Some('\'') {
    let _ = self.advance()
    let _ = self.advance()
    if self.peek() is Some('\r') && self.peek_at(1) is Some('\n') {
      let _ = self.advance()
      let _ = self.advance()
    } else if self.peek() is Some('\n') {
      let _ = self.advance()
    }
    let sb = StringBuilder()
    for ;; {
      match self.peek() {
        None => self.fail("Unterminated multiline literal string")
        Some('\'') =>
          if self.peek_at(1) is Some('\'') && self.peek_at(2) is Some('\'') {
            let _ = self.advance()
            let _ = self.advance()
            let _ = self.advance()
            let mut extra = 0
            while self.peek() is Some('\'') && extra < 2 {
              let _ = self.advance()
              sb.write_char('\'')
              extra += 1
            }
            break
          } else {
            let _ = self.advance()
            sb.write_char('\'')
          }
        Some('\r') => {
          let _ = self.advance()
          if self.peek() is Some('\n') {
            let _ = self.advance()
          }
          sb.write_char('\n')
        }
        Some(ch) => {
          let _ = self.advance()
          sb.write_char(ch)
        }
      }
    }
    return sb.to_string()
  }
  let sb = StringBuilder()
  for ;; {
    match self.advance() {
      None => self.fail("Unterminated literal string")
      Some('\'') => break
      Some('\n') | Some('\r') =>
        self.fail("Newline not allowed inside single-line literal string")
      Some(ch) => sb.write_char(ch)
    }
  }
  sb.to_string()
}

///|
fn TomlParser::parse_single_key(
  self : TomlParser,
) -> String raise ManifestError {
  match self.peek() {
    Some('"') =>
      if self.peek_at(1) is Some('"') && self.peek_at(2) is Some('"') {
        self.fail("Multiline string cannot be used as a key")
      } else {
        self.parse_basic_string()
      }
    Some('\'') =>
      if self.peek_at(1) is Some('\'') && self.peek_at(2) is Some('\'') {
        self.fail("Multiline string cannot be used as a key")
      } else {
        self.parse_literal_string()
      }
    Some(ch) if is_bare_key_char(ch) => {
      let sb = StringBuilder()
      while self.peek() is Some(c) && is_bare_key_char(c) {
        let _ = self.advance()
        sb.write_char(c)
      }
      sb.to_string()
    }
    Some(ch) => self.fail("Expected key, found '\{ch}'")
    None => self.fail("Expected key, found EOF")
  }
}

///|
fn TomlParser::parse_key_path(
  self : TomlParser,
) -> Array[String] raise ManifestError {
  let parts : Array[String] = []
  parts.push(self.parse_single_key())
  for ;; {
    self.skip_ws_inline()
    if self.peek() is Some('.') {
      let _ = self.advance()
      self.skip_ws_inline()
      parts.push(self.parse_single_key())
    } else {
      break
    }
  }
  parts
}

///|
fn TomlParser::parse_value(self : TomlParser) -> TomlValue raise ManifestError {
  match self.peek() {
    Some('"') => TStr(self.parse_basic_string())
    Some('\'') => TStr(self.parse_literal_string())
    Some('[') => self.parse_array()
    Some('{') => self.parse_inline_table()
    Some(ch) if ch == 't' || ch == 'f' => self.parse_bool_or_fail()
    Some(ch) if ch == '+' || ch == '-' || (ch >= '0' && ch <= '9') =>
      TInt(self.parse_int())
    Some(ch) => self.fail("Unexpected character '\{ch}' while parsing value")
    None => self.fail("Expected value, found EOF")
  }
}

///|
fn TomlParser::parse_bool_or_fail(
  self : TomlParser,
) -> TomlValue raise ManifestError {
  let sb = StringBuilder()
  while self.peek() is Some(ch) && is_bare_key_char(ch) {
    let _ = self.advance()
    sb.write_char(ch)
  }
  let word = sb.to_string()
  if word == "true" {
    TBool(true)
  } else if word == "false" {
    TBool(false)
  } else {
    self.fail("Invalid bare value '\{word}' (strings must be quoted)")
  }
}

///|
fn TomlParser::parse_int(self : TomlParser) -> Int32 raise ManifestError {
  let sb = StringBuilder()
  while self.peek() is Some(ch) &&
        (
          (ch >= '0' && ch <= '9') ||
          ch == '+' ||
          ch == '-' ||
          ch == '_' ||
          (ch >= 'a' && ch <= 'z') ||
          (ch >= 'A' && ch <= 'Z') ||
          ch == '.'
        ) {
    let _ = self.advance()
    sb.write_char(ch)
  }
  let raw = sb.to_string()
  let chars = to_chars(raw)
  if chars.length() == 0 {
    self.fail("Expected integer")
  }
  let mut idx = 0
  let mut neg = false
  if chars[0] == '+' {
    idx = 1
  } else if chars[0] == '-' {
    neg = true
    idx = 1
  }
  if idx >= chars.length() {
    self.fail("Invalid integer '\{raw}'")
  }
  if chars[idx] == '_' || chars[chars.length() - 1] == '_' {
    self.fail("Invalid underscore placement in integer '\{raw}'")
  }
  // Reject leading zero like 01 unless single 0
  if chars.length() - idx > 1 && chars[idx] == '0' {
    self.fail("Leading zero not allowed in integer '\{raw}'")
  }
  let mut acc : Int64 = 0L
  let mut prev_underscore = false
  for i in idx..<chars.length() {
    let c = chars[i]
    if c == '_' {
      if prev_underscore {
        self.fail("Consecutive underscores in integer '\{raw}'")
      }
      prev_underscore = true
      continue
    }
    prev_underscore = false
    if c < '0' || c > '9' {
      self.fail("Invalid integer '\{raw}'")
    }
    let digit = (c.to_int() - '0'.to_int()).to_int64()
    acc = acc * 10L + digit
    if acc > 2147483648L {
      self.fail("Integer overflow in '\{raw}'")
    }
  }
  let signed = if neg { -acc } else { acc }
  if signed < -2147483648L || signed > 2147483647L {
    self.fail("32-bit integer out of range in '\{raw}'")
  }
  signed.to_int()
}

///|
fn TomlParser::parse_array(self : TomlParser) -> TomlValue raise ManifestError {
  let _ = self.advance() // '['
  let items : Array[TomlValue] = []
  for ;; {
    self.skip_ws_and_comments_multiline()
    if self.peek() is Some(']') {
      let _ = self.advance()
      break
    }
    if self.eof() {
      self.fail("Unterminated array")
    }
    items.push(self.parse_value())
    self.skip_ws_and_comments_multiline()
    match self.peek() {
      Some(',') => {
        let _ = self.advance()
      }
      Some(']') => {
        let _ = self.advance()
        break
      }
      Some(ch) => self.fail("Expected ',' or ']' in array, found '\{ch}'")
      None => self.fail("Unterminated array")
    }
  }
  TArray(items)
}

///|
fn insert_dotted_in_table(
  tbl : Map[String, TomlValue],
  path : Array[String],
  val : TomlValue,
  parser : TomlParser,
) -> Unit raise ManifestError {
  let mut cur = tbl
  for i in 0..<(path.length() - 1) {
    let seg = path[i]
    match cur.get(seg) {
      None => {
        let sub : Map[String, TomlValue] = Map([])
        cur[seg] = TTable(sub)
        cur = sub
      }
      Some(TTable(sub)) => cur = sub
      Some(_) =>
        parser.fail("Key '\{seg}' conflicts with non-table value in dotted key")
    }
  }
  let leaf = path[path.length() - 1]
  if cur.contains(leaf) {
    parser.fail("Duplicate key '\{leaf}'")
  }
  cur[leaf] = val
}

///|
fn TomlParser::parse_inline_table(
  self : TomlParser,
) -> TomlValue raise ManifestError {
  let _ = self.advance() // '{'
  let tbl : Map[String, TomlValue] = Map([])
  for ;; {
    self.skip_ws_and_comments_multiline()
    if self.peek() is Some('}') {
      let _ = self.advance()
      break
    }
    if self.eof() {
      self.fail("Unterminated inline table")
    }
    let key_path = self.parse_key_path()
    self.skip_ws_inline()
    match self.peek() {
      Some('=') => {
        let _ = self.advance()
      }
      Some(ch) => self.fail("Expected '=' in inline table, found '\{ch}'")
      None => self.fail("Unexpected EOF in inline table")
    }
    self.skip_ws_inline()
    let val = self.parse_value()
    insert_dotted_in_table(tbl, key_path, val, self)
    self.skip_ws_and_comments_multiline()
    match self.peek() {
      Some(',') => {
        let _ = self.advance()
      }
      Some('}') => {
        let _ = self.advance()
        break
      }
      Some(ch) =>
        self.fail("Expected ',' or '}' in inline table, found '\{ch}'")
      None => self.fail("Unterminated inline table")
    }
  }
  TTable(tbl)
}

///|
fn join_path_key(parts : Array[String], upto : Int32) -> String {
  let segs : Array[String] = []
  for i in 0..<=upto {
    segs.push(parts[i])
  }
  segs.join(".")
}

///|
fn TomlParser::navigate_table_parents(
  self : TomlParser,
  path : Array[String],
) -> Map[String, TomlValue] raise ManifestError {
  let mut cur = self.root
  for i in 0..<(path.length() - 1) {
    let seg = path[i]
    let prefix = join_path_key(path, i)
    match cur.get(seg) {
      None => {
        let sub : Map[String, TomlValue] = Map([])
        cur[seg] = TTable(sub)
        cur = sub
      }
      Some(TTable(sub)) =>
        if self.dotted_tables.contains(prefix) {
          self.fail("Cannot reopen dotted-key table '\{prefix}' as header")
        } else {
          cur = sub
        }
      Some(TArray(arr)) => {
        if !self.aot_paths.contains(prefix) || arr.is_empty() {
          self.fail("'\{prefix}' is not an array of tables")
        }
        match arr[arr.length() - 1] {
          TTable(last) => cur = last
          _ => self.fail("'\{prefix}' array element is not a table")
        }
      }
      Some(_) => self.fail("'\{prefix}' is not a table")
    }
  }
  cur
}

///|
fn TomlParser::enter_std_table(
  self : TomlParser,
  path : Array[String],
) -> Map[String, TomlValue] raise ManifestError {
  let parent = self.navigate_table_parents(path)
  let leaf = path[path.length() - 1]
  let full = join_path_key(path, path.length() - 1)
  if self.aot_paths.contains(full) {
    self.fail("'[\{full}]' conflicts with existing '[[\{full}]]'")
  }
  if self.explicit_tables.contains(full) || self.dotted_tables.contains(full) {
    self.fail("Duplicate table definition '[\{full}]'")
  }
  self.explicit_tables[full] = true
  match parent.get(leaf) {
    None => {
      let tbl : Map[String, TomlValue] = Map([])
      parent[leaf] = TTable(tbl)
      tbl
    }
    Some(TTable(existing)) => existing
    Some(_) => self.fail("'\{full}' already defined as non-table")
  }
}

///|
fn TomlParser::enter_array_table(
  self : TomlParser,
  path : Array[String],
) -> Map[String, TomlValue] raise ManifestError {
  let parent = self.navigate_table_parents(path)
  let leaf = path[path.length() - 1]
  let full = join_path_key(path, path.length() - 1)
  if self.explicit_tables.contains(full) || self.dotted_tables.contains(full) {
    self.fail("'[[\{full}]]' conflicts with existing table '[\{full}]'")
  }
  let fresh : Map[String, TomlValue] = Map([])
  match parent.get(leaf) {
    None => {
      self.aot_paths[full] = true
      parent[leaf] = TArray([TTable(fresh)])
      fresh
    }
    Some(TArray(arr)) => {
      if !self.aot_paths.contains(full) {
        self.fail("'[[\{full}]]' conflicts with static array '\{full}'")
      }
      arr.push(TTable(fresh))
      fresh
    }
    Some(_) => self.fail("'[[\{full}]]' conflicts with existing non-array")
  }
}

///|
fn TomlParser::assign_key_in_section(
  self : TomlParser,
  section_prefix : String,
  section_tbl : Map[String, TomlValue],
  path : Array[String],
  val : TomlValue,
) -> Unit raise ManifestError {
  let mut cur = section_tbl
  let mut prefix = section_prefix
  for i in 0..<(path.length() - 1) {
    let seg = path[i]
    prefix = if prefix.length() == 0 { seg } else { "\{prefix}.\{seg}" }
    if self.explicit_tables.contains(prefix) {
      self.fail("Cannot extend explicit table '[\{prefix}]' via dotted key")
    }
    match cur.get(seg) {
      None => {
        let sub : Map[String, TomlValue] = Map([])
        cur[seg] = TTable(sub)
        self.dotted_tables[prefix] = true
        cur = sub
      }
      Some(TTable(sub)) => cur = sub
      Some(_) => self.fail("Key '\{prefix}' is not a table")
    }
  }
  let leaf = path[path.length() - 1]
  if cur.contains(leaf) {
    let full = if prefix.length() == 0 { leaf } else { "\{prefix}.\{leaf}" }
    self.fail("Duplicate key '\{full}'")
  }
  cur[leaf] = val
}

///|
pub fn parse_toml(src : String) -> Map[String, TomlValue] raise ManifestError {
  let p = TomlParser::new(src)
  let mut current_tbl = p.root
  let mut current_prefix = ""
  for ;; {
    p.skip_ws_inline()
    p.skip_comment()
    if p.eof() {
      break
    }
    if p.consume_newline_or_eof() {
      continue
    }
    match p.peek() {
      Some('[') => {
        let _ = p.advance()
        if p.peek() is Some('[') {
          let _ = p.advance()
          p.skip_ws_inline()
          let path = p.parse_key_path()
          p.skip_ws_inline()
          if !(p.peek() is Some(']') && p.peek_at(1) is Some(']')) {
            p.fail("Expected ']]' to close array-of-tables header")
          }
          let _ = p.advance()
          let _ = p.advance()
          p.skip_ws_inline()
          p.skip_comment()
          if !p.consume_newline_or_eof() {
            p.fail("Unexpected trailing tokens after array-of-tables header")
          }
          current_tbl = p.enter_array_table(path)
          current_prefix = join_path_key(path, path.length() - 1)
        } else {
          p.skip_ws_inline()
          let path = p.parse_key_path()
          p.skip_ws_inline()
          if !(p.peek() is Some(']')) {
            p.fail("Expected ']' to close table header")
          }
          let _ = p.advance()
          p.skip_ws_inline()
          p.skip_comment()
          if !p.consume_newline_or_eof() {
            p.fail("Unexpected trailing tokens after table header")
          }
          current_tbl = p.enter_std_table(path)
          current_prefix = join_path_key(path, path.length() - 1)
        }
      }
      _ => {
        let key_path = p.parse_key_path()
        p.skip_ws_inline()
        match p.peek() {
          Some('=') => {
            let _ = p.advance()
          }
          Some(ch) => p.fail("Expected '=' after key, found '\{ch}'")
          None => p.fail("Expected '=' after key, found EOF")
        }
        p.skip_ws_inline()
        let val = p.parse_value()
        p.skip_ws_inline()
        p.skip_comment()
        if !p.consume_newline_or_eof() {
          p.fail("Unexpected trailing tokens after value on line")
        }
        p.assign_key_in_section(current_prefix, current_tbl, key_path, val)
      }
    }
  }
  p.root
}
