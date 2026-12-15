///|
/// Android Binary XML (AXML) binary encoder.
/// Adapted from hnlyxiaobing/axml (Apache-2.0).

///|
/// Encodes an `AxmlDoc` back into Android Binary XML (`RES_XML_TYPE`) bytes.
pub fn encode(doc : AxmlDoc) -> Bytes raise AxmlError {
  if doc.pool.styles.length() > 0 {
    raise VendorVariant("encode: string pool styles are not supported")
  }
  let visited : Array[Bool] = []
  for _ in 0..<doc.nodes.length() {
    visited.push(false)
  }
  let body : Array[Byte] = []
  for root in doc.roots {
    encode_node(doc, root, visited, body)
  }
  let mut i = 0
  while i < visited.length() {
    if !visited.at(i) {
      raise InvalidNodeIndex(i)
    }
    i = i + 1
  }
  let pool = encode_string_pool(doc.pool)
  let map = encode_resource_map(doc.resource_map)
  let header : Array[Byte] = []
  enc_u16(header, 0x0003)
  enc_u16(header, 8)
  enc_u32(header, 8 + pool.length() + map.length() + body.length())
  enc_cat([Bytes::from_array(header), pool, map, Bytes::from_array(body)])
}

///|
fn encode_node(
  doc : AxmlDoc,
  index : Int32,
  visited : Array[Bool],
  out : Array[Byte],
) -> Unit raise AxmlError {
  if index < 0 || index >= doc.nodes.length() {
    raise InvalidNodeIndex(index)
  }
  if visited.at(index) {
    raise InvalidNodeIndex(index)
  }
  visited.set(index, true)
  let node = doc.nodes.at(index)
  match node.chunk {
    CData => encode_cdata(node, doc.pool, out)
    StartElement => {
      encode_start_element(node, doc.pool, out)
      for child in node.children {
        encode_node(doc, child, visited, out)
      }
      encode_end_element(node, doc.pool, out)
    }
    _ =>
      raise VendorVariant(
        "encode: node \{index} has unsupported chunk \{node.name}",
      )
  }
}

///|
fn encode_start_element(
  node : XmlNode,
  pool : StringPool,
  out : Array[Byte],
) -> Unit raise AxmlError {
  let attr_count = node.attributes.length()
  enc_u16(out, 0x0102)
  enc_u16(out, 16)
  enc_u32(out, 16 + 20 + 20 * attr_count)
  enc_u32(out, node.line)
  enc_u32(out, -1)
  enc_u32(out, enc_string_index(pool, node.ns))
  enc_u32(out, enc_string_index_required(pool, node.name))
  enc_u16(out, 20)
  enc_u16(out, 20)
  enc_u16(out, attr_count)
  enc_u16(out, 0)
  enc_u16(out, 0)
  enc_u16(out, 0)
  for a in node.attributes {
    enc_u32(out, enc_string_index(pool, a.ns))
    enc_u32(out, enc_string_index_required(pool, a.name))
    enc_u32(out, enc_string_index(pool, a.raw_value))
    enc_u16(out, 8)
    enc_u8(out, a.res0.to_int())
    enc_u8(out, enc_value_type(a.value_type))
    enc_u32(out, a.raw_data.reinterpret_as_int())
  }
}

///|
fn encode_end_element(
  node : XmlNode,
  pool : StringPool,
  out : Array[Byte],
) -> Unit raise AxmlError {
  enc_u16(out, 0x0103)
  enc_u16(out, 16)
  enc_u32(out, 24)
  enc_u32(out, node.line)
  enc_u32(out, -1)
  enc_u32(out, enc_string_index(pool, node.ns))
  enc_u32(out, enc_string_index_required(pool, node.name))
}

///|
fn encode_cdata(
  node : XmlNode,
  pool : StringPool,
  out : Array[Byte],
) -> Unit raise AxmlError {
  let text = enc_string_index_required(pool, node.name)
  enc_u16(out, 0x0104)
  enc_u16(out, 16)
  enc_u32(out, 28)
  enc_u32(out, node.line)
  enc_u32(out, -1)
  enc_u32(out, text)
  enc_u16(out, 8)
  enc_u8(out, 0)
  enc_u8(out, 0x03)
  enc_u32(out, text)
}

///|
fn enc_string_index(pool : StringPool, s : String?) -> Int32 raise AxmlError {
  match s {
    None => -1
    Some(text) => enc_string_index_required(pool, text)
  }
}

///|
fn enc_string_index_required(
  pool : StringPool,
  text : String,
) -> Int32 raise AxmlError {
  let mut i = 0
  while i < pool.strings.length() {
    if pool.strings.at(i) == text {
      return i
    }
    i = i + 1
  }
  raise BadStringPool(0, "encode: string \"\{text}\" is missing from the pool")
}

///|
fn enc_value_type(v : ValueType) -> Int32 {
  match v {
    Null => 0x00
    Reference => 0x01
    Attribute => 0x02
    String => 0x03
    Float => 0x04
    Dimension => 0x05
    Fraction => 0x06
    IntDec => 0x10
    IntHex => 0x11
    IntBoolean => 0x12
    Unknown(n) => n
  }
}

///|
fn encode_string_pool(pool : StringPool) -> Bytes raise AxmlError {
  let offsets : Array[Int32] = []
  let data : Array[Byte] = []
  for s in pool.strings {
    offsets.push(data.length())
    if pool.encoding is Utf8 {
      enc_utf8_entry(s, data)
    } else {
      enc_utf16_entry(s, data)
    }
  }
  let count = pool.strings.length()
  let strings_start = 28 + 4 * count
  let out : Array[Byte] = []
  enc_u16(out, 0x0001)
  enc_u16(out, 28)
  enc_u32(out, strings_start + data.length())
  enc_u32(out, count)
  enc_u32(out, 0)
  enc_u32(out, if pool.encoding is Utf8 { 0x100 } else { 0 })
  enc_u32(out, strings_start)
  enc_u32(out, 0)
  for rel in offsets {
    enc_u32(out, rel)
  }
  for b in data {
    out.push(b)
  }
  Bytes::from_array(out)
}

///|
fn encode_resource_map(ids : Array[UInt32]) -> Bytes {
  if ids.is_empty() {
    return b""
  }
  let out : Array[Byte] = []
  enc_u16(out, 0x0180)
  enc_u16(out, 8)
  enc_u32(out, 8 + 4 * ids.length())
  for id in ids {
    enc_u32(out, id.reinterpret_as_int())
  }
  Bytes::from_array(out)
}

///|
fn enc_utf8_entry(s : String, out : Array[Byte]) -> Unit raise AxmlError {
  let payload = enc_utf8_bytes(s)
  enc_len8(out, enc_utf16_unit_len(s))
  enc_len8(out, payload.length())
  for b in payload {
    out.push(b)
  }
  out.push((0x00).to_byte())
}

///|
fn enc_utf16_entry(s : String, out : Array[Byte]) -> Unit {
  enc_len16(out, enc_utf16_unit_len(s))
  for c in s {
    let cp = c.to_int()
    if cp <= 0xFFFF {
      enc_u16(out, cp)
    } else {
      let v = cp - 0x10000
      enc_u16(out, 0xD800 + (v >> 10))
      enc_u16(out, 0xDC00 + (v & 0x3FF))
    }
  }
  enc_u16(out, 0)
}

///|
fn enc_utf16_unit_len(s : String) -> Int32 {
  let mut n = 0
  for c in s {
    if c.to_int() > 0xFFFF {
      n = n + 2
    } else {
      n = n + 1
    }
  }
  n
}

///|
fn enc_utf8_bytes(s : String) -> Array[Byte] {
  let out : Array[Byte] = []
  for c in s {
    let cp = c.to_int()
    if cp < 0x80 {
      out.push(cp.to_byte())
    } else if cp < 0x800 {
      out.push((0xC0 | (cp >> 6)).to_byte())
      out.push((0x80 | (cp & 0x3F)).to_byte())
    } else if cp < 0x10000 {
      out.push((0xE0 | (cp >> 12)).to_byte())
      out.push((0x80 | ((cp >> 6) & 0x3F)).to_byte())
      out.push((0x80 | (cp & 0x3F)).to_byte())
    } else {
      out.push((0xF0 | (cp >> 18)).to_byte())
      out.push((0x80 | ((cp >> 12) & 0x3F)).to_byte())
      out.push((0x80 | ((cp >> 6) & 0x3F)).to_byte())
      out.push((0x80 | (cp & 0x3F)).to_byte())
    }
  }
  out
}

///|
fn enc_len8(out : Array[Byte], n : Int32) -> Unit raise AxmlError {
  if n < 0 || n > 0x7FFF {
    raise BadStringPool(
      0,
      "string length \{n} exceeds the UTF-8 pool prefix limit",
    )
  }
  if n < 0x80 {
    out.push(n.to_byte())
  } else {
    out.push((0x80 | (n >> 8)).to_byte())
    out.push((n & 0xFF).to_byte())
  }
}

///|
fn enc_len16(out : Array[Byte], n : Int32) -> Unit {
  if n < 0x8000 {
    enc_u16(out, n)
  } else {
    enc_u16(out, 0x8000 | (n >> 16))
    enc_u16(out, n & 0xFFFF)
  }
}

///|
fn enc_u8(out : Array[Byte], n : Int32) -> Unit {
  out.push((n & 0xFF).to_byte())
}

///|
fn enc_u16(out : Array[Byte], n : Int32) -> Unit {
  enc_u8(out, n)
  enc_u8(out, n >> 8)
}

///|
fn enc_u32(out : Array[Byte], n : Int32) -> Unit {
  enc_u8(out, n)
  enc_u8(out, n >> 8)
  enc_u8(out, n >> 16)
  enc_u8(out, n >> 24)
}

///|
fn enc_cat(parts : Array[Bytes]) -> Bytes {
  let out : Array[Byte] = []
  for p in parts {
    for i in 0..<p.length() {
      out.push(p.at(i))
    }
  }
  Bytes::from_array(out)
}
