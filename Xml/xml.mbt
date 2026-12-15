///|
/// Standalone pure-MoonBit XML 1.0 parser, DOM AST, and deterministic serializer.
/// Powers Apple Plist/Entitlements, AndroidManifest.xml, and Windows PE/MSIX manifests.

///|
#derive(Eq, Debug)
pub(all) suberror XmlError {
  XmlError(String)
}

///|
pub impl Show for XmlError with fn output(self, logger) {
  match self {
    XmlError(msg) => logger.write_string("XmlError: \{msg}")
  }
}

///|
#derive(Eq, Debug)
pub(all) enum XmlNode {
  Element(XmlElement)
  Text(String)
  CData(String)
  Comment(String)
}

///|
#derive(Eq, Debug)
pub(all) struct XmlElement {
  name : String
  attrs : Array[(String, String)]
  children : Array[XmlNode]
}

///|
#derive(Eq, Debug)
pub(all) struct XmlDoc {
  prolog : String
  doctype : String
  root : XmlElement
}

///|
pub fn XmlElement::new(
  name : String,
  attrs~ : Array[(String, String)] = [],
  children~ : Array[XmlNode] = [],
) -> XmlElement {
  { name, attrs, children, }
}

///|
pub fn XmlElement::text_elem(
  name : String,
  text : String,
  attrs~ : Array[(String, String)] = [],
) -> XmlElement {
  let children : Array[XmlNode] = if text.is_empty() {
    []
  } else {
    [Text(text)]
  }
  { name, attrs, children, }
}

///|
pub fn XmlElement::attr(self : XmlElement, key : String) -> String? {
  for pair in self.attrs {
    if pair.0 == key {
      return Some(pair.1)
    }
  }
  None
}

///|
pub fn XmlElement::set_attr(
  self : XmlElement,
  key : String,
  val : String,
) -> XmlElement {
  let out : Array[(String, String)] = []
  let mut replaced = false
  for pair in self.attrs {
    if pair.0 == key {
      out.push((key, val))
      replaced = true
    } else {
      out.push(pair)
    }
  }
  if !replaced {
    out.push((key, val))
  }
  { ..self, attrs: out, }
}

///|
pub fn XmlElement::child_elements(self : XmlElement) -> Array[XmlElement] {
  let out : Array[XmlElement] = []
  for node in self.children {
    if node is Element(el) {
      out.push(el)
    }
  }
  out
}

///|
pub fn XmlElement::first_child(self : XmlElement, name : String) -> XmlElement? {
  for node in self.children {
    if node is Element(el) && el.name == name {
      return Some(el)
    }
  }
  None
}

///|
pub fn XmlElement::text_content(self : XmlElement) -> String {
  let buf = StringBuilder()
  for node in self.children {
    match node {
      Text(s) | CData(s) => buf.write_string(s)
      Element(el) => buf.write_string(el.text_content())
      Comment(_) => ()
    }
  }
  buf.to_string()
}

///|
pub fn XmlDoc::new(
  root : XmlElement,
  prolog~ : String = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
  doctype~ : String = "",
) -> XmlDoc {
  { prolog, doctype, root, }
}

///|
pub fn is_valid_xml_char(code : Int32) -> Bool {
  code == 0x9 ||
  code == 0xA ||
  code == 0xD ||
  (code >= 0x20 && code <= 0xD7FF) ||
  (code >= 0xE000 && code <= 0xFFFD) ||
  (code >= 0x10000 && code <= 0x10FFFF)
}

///|
pub fn escape_xml(s : String) -> String {
  let buf = StringBuilder()
  for ch in s {
    match ch {
      '&' => buf.write_string("&amp;")
      '<' => buf.write_string("&lt;")
      '>' => buf.write_string("&gt;")
      '"' => buf.write_string("&quot;")
      '\'' => buf.write_string("&apos;")
      '\r' => buf.write_string("&#13;")
      _ => buf.write_char(ch)
    }
  }
  buf.to_string()
}

///|
pub fn escape_xml_text(s : String) -> String {
  let buf = StringBuilder()
  for ch in s {
    match ch {
      '&' => buf.write_string("&amp;")
      '<' => buf.write_string("&lt;")
      '>' => buf.write_string("&gt;")
      '\r' => buf.write_string("&#13;")
      _ => buf.write_char(ch)
    }
  }
  buf.to_string()
}

///|
fn parse_uint_radix(s : String, radix : Int32) -> Int32? {
  if s.is_empty() {
    return None
  }
  let mut acc : Int32 = 0
  for ch in s {
    let digit : Int32 = if ch >= '0' && ch <= '9' {
      ch.to_int() - '0'.to_int()
    } else if radix == 16 && ch >= 'a' && ch <= 'f' {
      10 + (ch.to_int() - 'a'.to_int())
    } else if radix == 16 && ch >= 'A' && ch <= 'F' {
      10 + (ch.to_int() - 'A'.to_int())
    } else {
      return None
    }
    if digit >= radix {
      return None
    }
    acc = acc * radix + digit
    if acc > 0x10FFFF {
      return None
    }
  }
  Some(acc)
}

///|
pub fn unescape_xml(s : String) -> String raise XmlError {
  if !s.contains("&") {
    return s
  }
  let chars = s.to_array()
  let n = chars.length()
  let buf = StringBuilder()
  let mut i = 0
  while i < n {
    if chars[i] != '&' {
      buf.write_char(chars[i])
      i += 1
      continue
    }
    let mut semi = i + 1
    while semi < n && chars[semi] != ';' && semi - i <= 16 {
      semi += 1
    }
    if semi >= n || chars[semi] != ';' {
      raise XmlError("Unterminated XML entity starting at offset \{i}")
    }
    let ent_buf = StringBuilder()
    for j in (i + 1)..<semi {
      ent_buf.write_char(chars[j])
    }
    let ent = ent_buf.to_string()
    match ent {
      "amp" => buf.write_char('&')
      "lt" => buf.write_char('<')
      "gt" => buf.write_char('>')
      "quot" => buf.write_char('"')
      "apos" => buf.write_char('\'')
      _ =>
        if ent.has_prefix("#x") {
          let hex = ent.clamped_view(start=2, end=ent.length()).to_owned()
          match parse_uint_radix(hex, 16) {
            Some(cp) if is_valid_xml_char(cp) =>
              buf.write_char(Int32::unsafe_to_char(cp))
            _ =>
              raise XmlError("Invalid hex XML character reference '&\{ent};'")
          }
        } else if ent.has_prefix("#X") {
          raise XmlError(
            "Hex XML character reference must use lowercase 'x': '&\{ent};'",
          )
        } else if ent.has_prefix("#") {
          let dec = ent.clamped_view(start=1, end=ent.length()).to_owned()
          match parse_uint_radix(dec, 10) {
            Some(cp) if is_valid_xml_char(cp) =>
              buf.write_char(Int32::unsafe_to_char(cp))
            _ =>
              raise XmlError(
                "Invalid decimal XML character reference '&\{ent};'",
              )
          }
        } else {
          raise XmlError("Unknown XML entity '&\{ent};'")
        }
    }
    i = semi + 1
  }
  buf.to_string()
}

///|
priv struct XmlParser {
  chars : Array[Char]
  mut pos : Int32
  len : Int32
}

///|
fn XmlParser::new(src : String) -> XmlParser {
  // Normalize literal CR / CRLF line endings to LF per W3C XML 1.0 section 2.11
  // (explicit &#13; character references are decoded later and preserved verbatim).
  let raw = src.to_array()
  let chars : Array[Char] = Array(capacity=raw.length())
  let mut i = if raw.length() > 0 && raw[0] == '\u{FEFF}' { 1 } else { 0 }
  while i < raw.length() {
    if raw[i] == '\r' {
      chars.push('\n')
      if i + 1 < raw.length() && raw[i + 1] == '\n' {
        i += 2
      } else {
        i += 1
      }
    } else {
      chars.push(raw[i])
      i += 1
    }
  }
  { chars, pos: 0, len: chars.length(), }
}

///|
fn XmlParser::eof(self : XmlParser) -> Bool {
  self.pos >= self.len
}

///|
fn XmlParser::peek(self : XmlParser) -> Char? {
  if self.pos < self.len {
    Some(self.chars[self.pos])
  } else {
    None
  }
}

///|
fn XmlParser::starts_with(self : XmlParser, pat : String) -> Bool {
  let pchars = pat.to_array()
  if self.pos + pchars.length() > self.len {
    return false
  }
  for i in 0..<pchars.length() {
    if self.chars[self.pos + i] != pchars[i] {
      return false
    }
  }
  true
}

///|
fn is_xml_ws(ch : Char) -> Bool {
  ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r'
}

///|
fn is_xml_name_start_char(ch : Char) -> Bool {
  let c = ch.to_int()
  ch == ':' ||
  ch == '_' ||
  (ch >= 'A' && ch <= 'Z') ||
  (ch >= 'a' && ch <= 'z') ||
  (c >= 0xC0 && c <= 0xD6) ||
  (c >= 0xD8 && c <= 0xF6) ||
  (c >= 0xF8 && c <= 0x2FF) ||
  (c >= 0x370 && c <= 0x37D) ||
  (c >= 0x37F && c <= 0x1FFF) ||
  (c >= 0x200C && c <= 0x200D) ||
  (c >= 0x2070 && c <= 0x218F) ||
  (c >= 0x2C00 && c <= 0x2FEF) ||
  (c >= 0x3001 && c <= 0xD7FF) ||
  (c >= 0xF900 && c <= 0xFDCF) ||
  (c >= 0xFDF0 && c <= 0xFFFD) ||
  (c >= 0x10000 && c <= 0xEFFFF)
}

///|
fn is_xml_name_char(ch : Char) -> Bool {
  let c = ch.to_int()
  is_xml_name_start_char(ch) ||
  ch == '-' ||
  ch == '.' ||
  (ch >= '0' && ch <= '9') ||
  c == 0xB7 ||
  (c >= 0x0300 && c <= 0x036F) ||
  (c >= 0x203F && c <= 0x2040)
}

///|
fn XmlParser::skip_ws(self : XmlParser) -> Unit {
  while !self.eof() && is_xml_ws(self.chars[self.pos]) {
    self.pos += 1
  }
}

///|
fn XmlParser::read_name(self : XmlParser) -> String raise XmlError {
  let start = self.pos
  if self.eof() || !is_xml_name_start_char(self.chars[self.pos]) {
    raise XmlError("Expected XML name at offset \{self.pos}")
  }
  self.pos += 1
  while !self.eof() && is_xml_name_char(self.chars[self.pos]) {
    self.pos += 1
  }
  let buf = StringBuilder()
  for i in start..<self.pos {
    buf.write_char(self.chars[i])
  }
  buf.to_string()
}

///|
fn XmlParser::read_until(
  self : XmlParser,
  end_pat : String,
) -> String raise XmlError {
  let buf = StringBuilder()
  while !self.eof() {
    if self.starts_with(end_pat) {
      self.pos += end_pat.to_array().length()
      return buf.to_string()
    }
    buf.write_char(self.chars[self.pos])
    self.pos += 1
  }
  raise XmlError("Unterminated XML construct; expected '\{end_pat}'")
}

///|
fn XmlParser::read_doctype(self : XmlParser) -> String raise XmlError {
  let start = self.pos
  let mut depth : Int32 = 0
  let mut quote : Char? = None
  while !self.eof() {
    let ch = self.chars[self.pos]
    self.pos += 1
    match quote {
      Some(q) => if ch == q { quote = None }
      None =>
        if ch == '"' || ch == '\'' {
          quote = Some(ch)
        } else if ch == '<' {
          depth += 1
        } else if ch == '>' {
          depth -= 1
          if depth == 0 {
            let buf = StringBuilder()
            for i in start..<self.pos {
              buf.write_char(self.chars[i])
            }
            return buf.to_string()
          }
        }
    }
  }
  raise XmlError("Unterminated <!DOCTYPE ...> declaration")
}

///|
fn XmlParser::read_attr_value(self : XmlParser) -> String raise XmlError {
  guard self.peek() is Some(q) && (q == '"' || q == '\'') else {
    raise XmlError("Expected quoted XML attribute value at offset \{self.pos}")
  }
  self.pos += 1
  let buf = StringBuilder()
  while !self.eof() {
    let ch = self.chars[self.pos]
    self.pos += 1
    if ch == q {
      return unescape_xml(buf.to_string())
    }
    if ch == '<' {
      raise XmlError("Unescaped '<' is forbidden inside XML attribute value")
    }
    if !is_valid_xml_char(ch.to_int()) {
      raise XmlError("Invalid XML character in attribute value")
    }
    buf.write_char(ch)
  }
  raise XmlError("Unterminated XML attribute string")
}

///|
let max_xml_depth : Int32 = 256

///|
fn XmlParser::parse_element(
  self : XmlParser,
  depth : Int32,
) -> XmlElement raise XmlError {
  if depth > max_xml_depth {
    raise XmlError("XML nesting exceeds maximum depth (\{max_xml_depth})")
  }
  guard self.peek() is Some('<') else {
    raise XmlError("Expected '<' to start XML element at offset \{self.pos}")
  }
  self.pos += 1
  let name = self.read_name()
  let attrs : Array[(String, String)] = []
  let seen_attrs : Map[String, Bool] = Map([])
  while true {
    self.skip_ws()
    if self.starts_with("/>") {
      self.pos += 2
      return { name, attrs, children: [], }
    }
    if self.peek() is Some('>') {
      self.pos += 1
      break
    }
    if self.eof() {
      raise XmlError("Unexpected EOF inside opening tag <\{name}>")
    }
    let k = self.read_name()
    if seen_attrs.contains(k) {
      raise XmlError("Duplicate XML attribute '\{k}' on <\{name}>")
    }
    seen_attrs[k] = true
    self.skip_ws()
    guard self.peek() is Some('=') else {
      raise XmlError("Expected '=' after attribute '\{k}' in <\{name}>")
    }
    self.pos += 1
    self.skip_ws()
    let v = self.read_attr_value()
    attrs.push((k, v))
  }

  let raw_children : Array[XmlNode] = []
  let mut has_child_elem = false
  while !self.eof() {
    if self.starts_with("</") {
      self.pos += 2
      let close_name = self.read_name()
      self.skip_ws()
      guard self.peek() is Some('>') else {
        raise XmlError("Expected '>' to close </\{close_name}>")
      }
      self.pos += 1
      if close_name != name {
        raise XmlError(
          "Mismatched closing tag: expected </\{name}>, got </\{close_name}>",
        )
      }
      let children : Array[XmlNode] = if has_child_elem {
        let filtered : Array[XmlNode] = []
        for n in raw_children {
          match n {
            Text(s) if s.trim().is_empty() => ()
            _ => filtered.push(n)
          }
        }
        filtered
      } else {
        raw_children
      }
      return { name, attrs, children, }
    }
    if self.starts_with("<!--") {
      self.pos += 4
      let c = self.read_until("-->")
      if c.contains("--") || c.has_suffix("-") {
        raise XmlError("XML comment must not contain '--' or end with '-'")
      }
      raw_children.push(Comment(c))
      continue
    }
    if self.starts_with("<![CDATA[") {
      self.pos += 9
      let cd = self.read_until("]]>")
      for ch in cd {
        if !is_valid_xml_char(ch.to_int()) {
          raise XmlError("Invalid XML character inside CDATA section")
        }
      }
      raw_children.push(CData(cd))
      continue
    }
    if self.starts_with("<?") {
      self.pos += 2
      ignore(self.read_until("?>"))
      continue
    }
    if self.peek() is Some('<') {
      has_child_elem = true
      raw_children.push(Element(self.parse_element(depth + 1)))
      continue
    }
    let text_buf = StringBuilder()
    while !self.eof() && self.chars[self.pos] != '<' {
      let ch = self.chars[self.pos]
      if !is_valid_xml_char(ch.to_int()) {
        raise XmlError("Invalid XML character in text content")
      }
      text_buf.write_char(ch)
      self.pos += 1
    }
    let raw_text = text_buf.to_string()
    if raw_text.contains("]]>") {
      raise XmlError("Sequence ']]>' is forbidden in XML character data")
    }
    let decoded = unescape_xml(raw_text)
    if !decoded.is_empty() {
      raw_children.push(Text(decoded))
    }
  }
  raise XmlError("Unclosed XML element <\{name}>")
}

///|
pub fn parse_xml(src : String) -> XmlDoc raise XmlError {
  let p = XmlParser::new(src)
  let mut prolog = ""
  let mut doctype = ""
  while !p.eof() {
    p.skip_ws()
    if p.starts_with("<?xml") {
      p.pos += 2
      let body = p.read_until("?>")
      prolog = "<?\{body}?>"
      continue
    }
    if p.starts_with("<?") {
      p.pos += 2
      ignore(p.read_until("?>"))
      continue
    }
    if p.starts_with("<!--") {
      p.pos += 4
      let c = p.read_until("-->")
      if c.contains("--") || c.has_suffix("-") {
        raise XmlError("XML comment must not contain '--' or end with '-'")
      }
      continue
    }
    if p.starts_with("<!DOCTYPE") || p.starts_with("<!doctype") {
      doctype = p.read_doctype()
      continue
    }
    break
  }
  p.skip_ws()
  let root = p.parse_element(0)
  while !p.eof() {
    p.skip_ws()
    if p.starts_with("<!--") {
      p.pos += 4
      let c = p.read_until("-->")
      if c.contains("--") || c.has_suffix("-") {
        raise XmlError("XML comment must not contain '--' or end with '-'")
      }
      continue
    }
    if p.starts_with("<?") {
      p.pos += 2
      ignore(p.read_until("?>"))
      continue
    }
    if !p.eof() {
      raise XmlError("Unexpected trailing content after root XML element")
    }
  }
  { prolog, doctype, root, }
}

///|
fn write_indent(
  buf : StringBuilder,
  depth : Int32,
  indent_str : String,
) -> Unit {
  for _ in 0..<depth {
    buf.write_string(indent_str)
  }
}

///|
fn render_element_into(
  buf : StringBuilder,
  el : XmlElement,
  depth : Int32,
  indent_str : String,
) -> Unit {
  write_indent(buf, depth, indent_str)
  buf.write_char('<')
  buf.write_string(el.name)
  for pair in el.attrs {
    buf.write_char(' ')
    buf.write_string(pair.0)
    buf.write_string("=\"")
    buf.write_string(escape_xml(pair.1))
    buf.write_char('"')
  }
  if el.children.is_empty() {
    buf.write_string("/>\n")
    return
  }
  if el.children.length() == 1 {
    match el.children[0] {
      Text(t) => {
        buf.write_char('>')
        buf.write_string(escape_xml_text(t))
        buf.write_string("</")
        buf.write_string(el.name)
        buf.write_string(">\n")
        return
      }
      CData(cd) => {
        buf.write_string("><![CDATA[")
        buf.write_string(cd)
        buf.write_string("]]></")
        buf.write_string(el.name)
        buf.write_string(">\n")
        return
      }
      _ => ()
    }
  }
  buf.write_string(">\n")
  for child in el.children {
    match child {
      Element(sub) => render_element_into(buf, sub, depth + 1, indent_str)
      Text(t) => {
        write_indent(buf, depth + 1, indent_str)
        buf.write_string(escape_xml_text(t))
        buf.write_char('\n')
      }
      CData(cd) => {
        write_indent(buf, depth + 1, indent_str)
        buf.write_string("<![CDATA[")
        buf.write_string(cd)
        buf.write_string("]]>\n")
      }
      Comment(c) => {
        write_indent(buf, depth + 1, indent_str)
        buf.write_string("<!--")
        buf.write_string(c)
        buf.write_string("-->\n")
      }
    }
  }
  write_indent(buf, depth, indent_str)
  buf.write_string("</")
  buf.write_string(el.name)
  buf.write_string(">\n")
}

///|
pub fn render_xml(doc : XmlDoc, indent~ : String = "  ") -> String {
  let buf = StringBuilder()
  if !doc.prolog.is_empty() {
    buf.write_string(doc.prolog)
    buf.write_char('\n')
  }
  if !doc.doctype.is_empty() {
    buf.write_string(doc.doctype)
    buf.write_char('\n')
  }
  render_element_into(buf, doc.root, 0, indent)
  buf.to_string()
}
