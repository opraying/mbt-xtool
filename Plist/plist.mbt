///|
/// Standalone pure-MoonBit Apple XML Property List 1.0 parser, typed AST,
/// deep-merger, and deterministic serializer (for Info.plist and .entitlements).

///|
#derive(Eq, Debug)
pub(all) suberror PlistError {
  PlistError(String)
}

///|
pub impl Show for PlistError with fn output(self, logger) {
  match self {
    PlistError(msg) => logger.write_string("PlistError: \{msg}")
  }
}

///|
#derive(Eq, Debug)
pub(all) enum PlistValue {
  PString(String)
  PInt(Int64)
  PReal(String)
  PBool(Bool)
  PData(String)
  PDate(String)
  PArray(Array[PlistValue])
  PDict(Map[String, PlistValue])
}

///|
let apple_plist_prolog : String = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"

///|
let apple_plist_doctype : String = "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">"

///|
fn parse_int64_str(raw : String) -> Int64 raise PlistError {
  let s = raw.trim().to_owned()
  if s.is_empty() {
    raise PlistError("Empty <integer> element in plist")
  }
  let mut neg = false
  let mut start = 0
  if s.has_prefix("-") {
    neg = true
    start = 1
  } else if s.has_prefix("+") {
    start = 1
  }
  let chars = s.to_array()
  if start >= chars.length() {
    raise PlistError("Invalid <integer> value '\{s}'")
  }
  // Accumulate as negative Int64 so Int64::min_value (-9223372036854775808) parses without overflow.
  let min_div10 : Int64 = -922337203685477580L
  let min_rem : Int64 = 8L
  let max_rem : Int64 = 7L
  let mut neg_acc : Int64 = 0L
  for i in start..<chars.length() {
    let ch = chars[i]
    if ch >= '0' && ch <= '9' {
      let digit = (ch.to_int() - '0'.to_int()).to_int64()
      let limit_rem = if neg { min_rem } else { max_rem }
      if neg_acc < min_div10 || (neg_acc == min_div10 && digit > limit_rem) {
        raise PlistError(
          "<integer> value '\{s}' overflows 64-bit signed integer",
        )
      }
      neg_acc = neg_acc * 10L - digit
    } else {
      raise PlistError("Invalid <integer> value '\{s}'")
    }
  }
  if neg {
    neg_acc
  } else {
    -neg_acc
  }
}

///|
fn decode_plist_element(el : @Xml.XmlElement) -> PlistValue raise PlistError {
  match el.name {
    "string" => PString(el.text_content())
    "integer" => PInt(parse_int64_str(el.text_content()))
    "real" => PReal(el.text_content().trim().to_owned())
    "true" => PBool(true)
    "false" => PBool(false)
    "data" => PData(el.text_content().trim().to_owned())
    "date" => PDate(el.text_content().trim().to_owned())
    "array" => {
      let items : Array[PlistValue] = []
      for sub in el.child_elements() {
        items.push(decode_plist_element(sub))
      }
      PArray(items)
    }
    "dict" => {
      let elems = el.child_elements()
      if elems.length() % 2 != 0 {
        raise PlistError("Plist <dict> has odd number of child elements")
      }
      let out : Map[String, PlistValue] = Map([])
      let mut i = 0
      while i < elems.length() {
        let key_el = elems[i]
        if key_el.name != "key" {
          raise PlistError(
            "Expected <key> in plist <dict>, got <\{key_el.name}>",
          )
        }
        let val_el = elems[i + 1]
        let key_name = key_el.text_content()
        if out.contains(key_name) {
          raise PlistError("Duplicate key '\{key_name}' in plist <dict>")
        }
        out[key_name] = decode_plist_element(val_el)
        i += 2
      }
      PDict(out)
    }
    other => raise PlistError("Unsupported plist element <\{other}>")
  }
}

///|
pub fn parse_plist(src : String) -> PlistValue raise PlistError {
  let doc = @Xml.parse_xml(src) catch {
    err => raise PlistError("XML parse error: \{err}")
  }
  if doc.root.name != "plist" {
    raise PlistError("Expected root <plist>, got <\{doc.root.name}>")
  }
  let top = doc.root.child_elements()
  if top.is_empty() {
    return PDict(Map([]))
  }
  if top.length() != 1 {
    raise PlistError("Expected single top-level value inside <plist>")
  }
  decode_plist_element(top[0])
}

///|
pub fn parse_plist_dict(
  src : String,
) -> Map[String, PlistValue] raise PlistError {
  match parse_plist(src) {
    PDict(m) => m
    _ => raise PlistError("Expected top-level <dict> in plist")
  }
}

///|
/// Deep-merges `overlay` into `base`: nested `PDict`s merge recursively;
/// scalars and `PArray`s in `overlay` replace `base`.
pub fn merge_plist_dict(
  base : Map[String, PlistValue],
  overlay : Map[String, PlistValue],
) -> Map[String, PlistValue] {
  let out : Map[String, PlistValue] = Map([])
  for k, v in base {
    out[k] = v
  }
  for k, v in overlay {
    match (out.get(k), v) {
      (Some(PDict(bmap)), PDict(omap)) =>
        out[k] = PDict(merge_plist_dict(bmap, omap))
      _ => out[k] = v
    }
  }
  out
}

///|
fn encode_plist_value(val : PlistValue) -> @Xml.XmlElement {
  match val {
    PString(s) => @Xml.XmlElement::text_elem("string", s)
    PInt(n) => @Xml.XmlElement::text_elem("integer", "\{n}")
    PReal(r) => @Xml.XmlElement::text_elem("real", r)
    PBool(true) => @Xml.XmlElement::new("true")
    PBool(false) => @Xml.XmlElement::new("false")
    PData(d) => @Xml.XmlElement::text_elem("data", d)
    PDate(dt) => @Xml.XmlElement::text_elem("date", dt)
    PArray(items) => {
      let children : Array[@Xml.XmlNode] = []
      for item in items {
        children.push(@Xml.XmlNode::Element(encode_plist_value(item)))
      }
      @Xml.XmlElement::new("array", children~)
    }
    PDict(map) => {
      let keys : Array[String] = map.keys().collect()
      keys.sort()
      let children : Array[@Xml.XmlNode] = []
      for k in keys {
        if map.get(k) is Some(v) {
          children.push(
            @Xml.XmlNode::Element(@Xml.XmlElement::text_elem("key", k)),
          )
          children.push(@Xml.XmlNode::Element(encode_plist_value(v)))
        }
      }
      @Xml.XmlElement::new("dict", children~)
    }
  }
}

///|
pub fn render_plist(val : PlistValue) -> String {
  let root = @Xml.XmlElement::new("plist", attrs=[("version", "1.0")], children=[
    @Xml.XmlNode::Element(encode_plist_value(val)),
  ])
  let doc = @Xml.XmlDoc::new(
    root,
    prolog=apple_plist_prolog,
    doctype=apple_plist_doctype,
  )
  @Xml.render_xml(doc, indent="  ")
}

///|
pub fn render_plist_dict(dict : Map[String, PlistValue]) -> String {
  render_plist(PDict(dict))
}
