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
fn json_to_toml_value(j : Json) -> TomlValue raise ManifestError {
  match j {
    String(s) => TStr(s)
    True => TBool(true)
    False => TBool(false)
    Number(num, ..) => {
      if num.is_nan() ||
        num.is_inf() ||
        num.floor() != num ||
        num < -2147483648.0 ||
        num > 2147483647.0 {
        raise ManifestError(
          "Expected 32-bit integer in mx.jsonc, got number \{num}",
        )
      }
      TInt(num.to_int())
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
  let parsed = @json.parse(clean) catch {
    err => raise ManifestError("Invalid JSONC manifest: \{err}")
  }
  match json_to_toml_value(parsed) {
    TTable(tbl) => tbl
    _ => raise ManifestError("mx.jsonc root must be a JSON object")
  }
}
