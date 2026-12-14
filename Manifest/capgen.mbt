///|
/// Generates a MoonBit capability-scope source module from `AppManifest`.

///|
fn escape_mbt_string(s : String) -> String {
  let sb = StringBuilder()
  for ch in s {
    match ch {
      '\\' => sb.write_string("\\\\")
      '"' => sb.write_string("\\\"")
      '\n' => sb.write_string("\\n")
      '\r' => sb.write_string("\\r")
      '\t' => sb.write_string("\\t")
      _ => sb.write_char(ch)
    }
  }
  sb.to_string()
}

///|
fn lexical_compare(a : String, b : String) -> Int32 {
  let len_a = a.length()
  let len_b = b.length()
  let min_len = if len_a < len_b { len_a } else { len_b }
  for i in 0..<min_len {
    let ca = a[i]
    let cb = b[i]
    if ca < cb {
      return -1
    }
    if ca > cb {
      return 1
    }
  }
  if len_a < len_b {
    -1
  } else if len_a > len_b {
    1
  } else {
    0
  }
}

///|
/// Validates `[capabilities]` via `map_capabilities`, deduplicates and sorts
/// capability names, and renders a MoonBit scope module.
pub fn render_mbt_cap_scope(m : AppManifest) -> String raise ManifestError {
  let mapped = map_capabilities(m.capabilities.allow, m.capabilities.reasons)
  let caps : Array[String] = []
  for cap in mapped.mbt_cap_names {
    push_unique(caps, cap)
  }
  caps.sort_by(lexical_compare)
  let sb = StringBuilder()
  sb.write_string(
    "///|\n/// Generated capability scope for `\{escape_mbt_string(m.app.id)}`.\n\n",
  )
  sb.write_string(
    "///|\npub let app_id : String = \"\{escape_mbt_string(m.app.id)}\"\n\n",
  )
  if caps.is_empty() {
    sb.write_string("///|\npub let allowed_caps : Array[String] = []\n\n")
  } else {
    let quoted : Array[String] = []
    for cap in caps {
      quoted.push("\"\{escape_mbt_string(cap)}\"")
    }
    let joined = quoted.join(", ")
    sb.write_string(
      "///|\npub let allowed_caps : Array[String] = [\{joined}]\n\n",
    )
  }
  sb.write_string(
    "///|\npub fn is_cap_allowed(cap : String) -> Bool {\n  allowed_caps.contains(cap)\n}\n",
  )
  sb.to_string()
}
