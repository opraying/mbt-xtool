///|
/// Pure-MoonBit JSONC (JSON with comments and trailing commas) parser for `mx.jsonc`.

///|
fn is_json_whitespace(ch : Char) -> Bool {
  ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n'
}

///|
/// Strips UTF-8 BOM, `//` line comments, `/* ... */` block comments, and trailing commas
/// outside string literals so strict `@json.parse` can decode JSONC safely.
pub fn strip_jsonc(raw : String) -> String raise ManifestError {
  let chars : Array[Char] = []
  for ch in raw {
    if chars.is_empty() && ch.to_int() == 0xFEFF {
      continue
    }
    chars.push(ch)
  }
  let n = chars.length()
  let no_comments : Array[Char] = []
  let mut i = 0
  let mut in_string = false
  while i < n {
    let ch = chars[i]
    if in_string {
      no_comments.push(ch)
      if ch == '\\' && i + 1 < n {
        no_comments.push(chars[i + 1])
        i = i + 2
        continue
      }
      if ch == '"' {
        in_string = false
      }
      i = i + 1
    } else if ch == '"' {
      in_string = true
      no_comments.push(ch)
      i = i + 1
    } else if ch == '/' && i + 1 < n && chars[i + 1] == '/' {
      i = i + 2
      while i < n && chars[i] != '\n' {
        i = i + 1
      }
      if i < n && chars[i] == '\n' {
        no_comments.push('\n')
        i = i + 1
      }
    } else if ch == '/' && i + 1 < n && chars[i + 1] == '*' {
      i = i + 2
      let mut closed = false
      while i + 1 < n {
        if chars[i] == '*' && chars[i + 1] == '/' {
          i = i + 2
          closed = true
          break
        }
        if chars[i] == '\n' {
          no_comments.push('\n')
        }
        i = i + 1
      }
      if !closed {
        raise ManifestError("Unterminated block comment in JSONC manifest")
      }
    } else {
      no_comments.push(ch)
      i = i + 1
    }
  }

  let out = StringBuilder()
  let m = no_comments.length()
  let mut j = 0
  let mut in_str2 = false
  while j < m {
    let ch = no_comments[j]
    if in_str2 {
      out.write_char(ch)
      if ch == '\\' && j + 1 < m {
        out.write_char(no_comments[j + 1])
        j = j + 2
        continue
      }
      if ch == '"' {
        in_str2 = false
      }
      j = j + 1
    } else if ch == '"' {
      in_str2 = true
      out.write_char(ch)
      j = j + 1
    } else if ch == ',' {
      let mut k = j + 1
      while k < m && is_json_whitespace(no_comments[k]) {
        k = k + 1
      }
      if k < m && (no_comments[k] == '}' || no_comments[k] == ']') {
        j = j + 1
      } else {
        out.write_char(',')
        j = j + 1
      }
    } else {
      out.write_char(ch)
      j = j + 1
    }
  }
  out.to_string()
}

///|
fn parse_json_hex4(chars : Array[Char], pos : Int32) -> Int32? {
  if pos + 4 > chars.length() {
    return None
  }
  let mut val = 0
  for k in 0..<4 {
    let ch = chars[pos + k]
    let d = if ch >= '0' && ch <= '9' {
      ch.to_int() - '0'.to_int()
    } else if ch >= 'a' && ch <= 'f' {
      ch.to_int() - 'a'.to_int() + 10
    } else if ch >= 'A' && ch <= 'F' {
      ch.to_int() - 'A'.to_int() + 10
    } else {
      return None
    }
    val = val * 16 + d
  }
  Some(val)
}

///|
fn read_json_string_for_dup_check(
  chars : Array[Char],
  start : Int32,
) -> (String, Int32) raise ManifestError {
  let sb = StringBuilder()
  let n = chars.length()
  let mut i = start + 1
  while i < n {
    let ch = chars[i]
    if ch == '"' {
      return (sb.to_string(), i + 1)
    }
    if ch == '\\' {
      if i + 1 >= n {
        break
      }
      let esc = chars[i + 1]
      match esc {
        '"' => {
          sb.write_char('"')
          i = i + 2
        }
        '\\' => {
          sb.write_char('\\')
          i = i + 2
        }
        '/' => {
          sb.write_char('/')
          i = i + 2
        }
        'b' => {
          sb.write_char('\u{0008}')
          i = i + 2
        }
        'f' => {
          sb.write_char('\u{000C}')
          i = i + 2
        }
        'n' => {
          sb.write_char('\n')
          i = i + 2
        }
        'r' => {
          sb.write_char('\r')
          i = i + 2
        }
        't' => {
          sb.write_char('\t')
          i = i + 2
        }
        'u' =>
          match parse_json_hex4(chars, i + 2) {
            Some(cp) => {
              sb.write_char(Int32::unsafe_to_char(cp))
              i = i + 6
            }
            None => {
              sb.write_char('u')
              i = i + 2
            }
          }
        other => {
          sb.write_char(other)
          i = i + 2
        }
      }
    } else {
      sb.write_char(ch)
      i = i + 1
    }
  }
  raise ManifestError("Unterminated string literal in mx.jsonc")
}

///|
fn check_json_duplicate_keys(clean : String) -> Unit raise ManifestError {
  let chars : Array[Char] = []
  for ch in clean {
    chars.push(ch)
  }
  // state kind: 0 = array, 1 = obj expect key, 2 = obj after key, 3 = obj after ':', 4 = obj after value
  let kinds : Array[Int32] = []
  let seen : Array[Map[String, Bool]] = []
  let n = chars.length()
  let mut i = 0
  while i < n {
    let ch = chars[i]
    if is_json_whitespace(ch) {
      i = i + 1
      continue
    }
    if ch == '{' {
      kinds.push(1)
      seen.push(Map([]))
      i = i + 1
    } else if ch == '[' {
      kinds.push(0)
      seen.push(Map([]))
      i = i + 1
    } else if ch == '}' || ch == ']' {
      if !kinds.is_empty() {
        let _ = kinds.pop()
        let _ = seen.pop()
      }
      if !kinds.is_empty() && kinds[kinds.length() - 1] == 3 {
        kinds[kinds.length() - 1] = 4
      }
      i = i + 1
    } else if ch == ':' {
      if !kinds.is_empty() && kinds[kinds.length() - 1] == 2 {
        kinds[kinds.length() - 1] = 3
      }
      i = i + 1
    } else if ch == ',' {
      if !kinds.is_empty() && kinds[kinds.length() - 1] == 4 {
        kinds[kinds.length() - 1] = 1
      }
      i = i + 1
    } else if ch == '"' {
      let (s, next_i) = read_json_string_for_dup_check(chars, i)
      i = next_i
      if !kinds.is_empty() {
        let top = kinds.length() - 1
        if kinds[top] == 1 {
          if seen[top].contains(s) {
            raise ManifestError("Duplicate key '\{s}' in mx.jsonc")
          }
          seen[top][s] = true
          kinds[top] = 2
        } else if kinds[top] == 3 {
          kinds[top] = 4
        }
      }
    } else {
      while i < n &&
            !is_json_whitespace(chars[i]) &&
            chars[i] != ',' &&
            chars[i] != '}' &&
            chars[i] != ']' &&
            chars[i] != ':' &&
            chars[i] != '{' &&
            chars[i] != '[' &&
            chars[i] != '"' {
        i = i + 1
      }
      if !kinds.is_empty() && kinds[kinds.length() - 1] == 3 {
        kinds[kinds.length() - 1] = 4
      }
    }
  }
}

///|
fn json_to_toml_value(j : Json) -> TomlValue raise ManifestError {
  match j {
    String(s) => TStr(s)
    True => TBool(true)
    False => TBool(false)
    Number(num, ..) => {
      if num.is_nan() || num.is_inf() {
        raise ManifestError("Expected finite number in mx.jsonc, got \{num}")
      }
      if num.floor() == num {
        if num >= -2147483648.0 && num <= 2147483647.0 {
          TInt(num.to_int())
        } else if num >= -9223372036854775808.0 && num <= 9223372036854774784.0 {
          TInt64(num.to_int64())
        } else {
          TFloat(num)
        }
      } else {
        TFloat(num)
      }
    }
    Array(items) => {
      let out : Array[TomlValue] = []
      for item in items {
        out.push(json_to_toml_value(item))
      }
      TArray(out)
    }
    Object(obj) => {
      let tbl : Map[String, TomlValue] = Map([])
      for k, v in obj {
        tbl[k] = json_to_toml_value(v)
      }
      TTable(tbl)
    }
    Null => raise ManifestError("Null values are not supported in mx.jsonc")
  }
}

///|
/// Parses a JSONC manifest string into the shared manifest table representation.
pub fn parse_jsonc(src : String) -> Map[String, TomlValue] raise ManifestError {
  let clean = strip_jsonc(src)
  check_json_duplicate_keys(clean)
  let parsed = @json.parse(clean) catch {
    err => raise ManifestError("Invalid JSONC manifest: \{err}")
  }
  match json_to_toml_value(parsed) {
    TTable(tbl) => tbl
    _ => raise ManifestError("mx.jsonc root must be a JSON object")
  }
}
