///|
/// Android Binary XML (AXML) types, error model, and parser.
/// Adapted from hnlyxiaobing/axml (Apache-2.0); specification: AOSP ResourceTypes.h.

///|
/// AXML chunk kind (`RES_STRING_POOL_TYPE` / `RES_XML_*_TYPE`).
pub(all) enum ChunkType {
  StringPool
  XmlTree
  StartNamespace
  EndNamespace
  StartElement
  EndElement
  CData
  ResourceMap
}

///|
/// String pool character encoding (`UTF8_FLAG = 0x100` selects `Utf8`, otherwise `Utf16`).
pub(all) enum StringEncoding {
  Utf8
  Utf16
}

///|
/// Subset of `Res_value.dataType`; `Unknown` preserves the raw type byte.
pub(all) enum ValueType {
  Null
  Reference
  Attribute
  String
  Float
  Dimension
  Fraction
  IntDec
  IntHex
  IntBoolean
  Unknown(Int32)
}

///|
/// A single typed attribute on an AXML element.
pub(all) struct XmlAttribute {
  ns : String?
  name : String
  raw_value : String?
  value_type : ValueType
  res0 : Byte
  raw_data : UInt32
  line : Int32
}

///|
/// A flat-indexed XML document tree node in `AxmlDoc::nodes`.
pub(all) struct XmlNode {
  line : Int32
  ns : String?
  name : String
  attributes : Array[XmlAttribute]
  children : Array[Int32]
  parent : Int32?
  chunk : ChunkType
}

///|
/// Decoded AXML/ARSC string pool.
pub(all) struct StringPool {
  encoding : StringEncoding
  strings : Array[String]
  styles : Bytes
}

///|
/// Parsed Android Binary XML (`AXML`) document tree.
pub(all) struct AxmlDoc {
  pool : StringPool
  nodes : Array[XmlNode]
  roots : Array[Int32]
  resource_map : Array[UInt32]
}

///|
/// Recoverable AXML decode/encode error carrying byte or index offsets.
#derive(Debug)
pub suberror AxmlError {
  UnexpectedEof(Int32)
  BadChunkType(Int32, UInt32)
  BadHeaderSize(Int32, Int32)
  BadStringPool(Int32, String)
  InvalidStringIndex(Int32)
  InvalidNodeIndex(Int32)
  UnsupportedEncoding(String)
  VendorVariant(String)
}

///|
pub extend AxmlError with Debug::{to_repr}

///|
/// Index into `AxmlDoc.pool.strings`.
pub type StringIndex = Int32

///|
/// Index into `AxmlDoc.nodes`.
pub type NodeIndex = Int32

///|
/// Parses raw Android Binary XML (`RES_XML_TYPE`) bytes into an `AxmlDoc`.
/// Unknown chunk types are skipped by header/chunk size for forward compatibility.
pub fn parse(data : Bytes) -> AxmlDoc raise AxmlError {
  let limit = data.length()
  let doc_type = read_u16(data, 0, limit)
  if doc_type != 0x0003 {
    raise BadChunkType(0, doc_type.reinterpret_as_uint())
  }
  let header_size = read_u16(data, 2, limit)
  if header_size != 8 {
    raise BadHeaderSize(0, header_size)
  }
  let size = read_u32(data, 4, limit)
  if size < limit {
    raise BadHeaderSize(4, size)
  }
  if size > limit {
    raise UnexpectedEof(limit)
  }
  let mut pool : StringPool? = None
  let nodes : Array[XmlNode] = []
  let roots : Array[Int32] = []
  let resource_map : Array[UInt32] = []
  let stack : Array[Int32] = []
  let mut off = 8
  while off < size {
    let chunk_type = read_u16(data, off, limit)
    let chunk_header_size = read_u16(data, off + 2, limit)
    let chunk_size = read_u32(data, off + 4, limit)
    if chunk_size < 8 {
      raise BadHeaderSize(off, chunk_size)
    }
    if chunk_header_size < 8 || chunk_header_size > chunk_size {
      raise BadHeaderSize(off, chunk_header_size)
    }
    if off + chunk_size > size {
      raise UnexpectedEof(off)
    }
    if chunk_type == 0x0001 {
      if pool is Some(_) {
        raise BadChunkType(off, 0x0001U)
      }
      if chunk_header_size != 28 {
        raise BadHeaderSize(off, chunk_header_size)
      }
      pool = Some(parse_string_pool(data, off, chunk_size))
    } else if chunk_type == 0x0180 {
      if chunk_header_size != 8 {
        raise BadHeaderSize(off, chunk_header_size)
      }
      if (chunk_size - 8) % 4 != 0 {
        raise BadHeaderSize(off, chunk_size)
      }
      let mut p = off + 8
      while p < off + chunk_size {
        resource_map.push(read_u32u(data, p, off + chunk_size))
        p = p + 4
      }
    } else if chunk_type >= 0x0100 && chunk_type <= 0x0104 {
      let pool = require_pool(pool, off, chunk_type)
      if chunk_header_size != 16 {
        raise BadHeaderSize(off, chunk_header_size)
      }
      if chunk_type == 0x0102 {
        parse_start_element(data, off, chunk_size, pool, nodes, roots, stack)
      } else if chunk_type == 0x0103 {
        parse_end_element(data, off, chunk_size, pool, nodes, stack)
      } else if chunk_type == 0x0104 {
        parse_cdata(data, off, chunk_size, pool, nodes, roots, stack)
      } else {
        let chunk_end = off + chunk_size
        ignore(string_opt(pool, read_u32(data, off + 16, chunk_end)))
        ignore(string_opt(pool, read_u32(data, off + 20, chunk_end)))
      }
    } else {
      ()
    }
    off = off + chunk_size
  }
  if !stack.is_empty() {
    raise UnexpectedEof(off)
  }
  let pool = match pool {
    Some(p) => p
    None => raise BadStringPool(8, "missing RES_STRING_POOL_TYPE chunk")
  }
  { pool, nodes, roots, resource_map, }
}

///|
fn require_pool(
  pool : StringPool?,
  off : Int32,
  chunk_type : Int32,
) -> StringPool raise AxmlError {
  match pool {
    Some(p) => p
    None => raise BadChunkType(off, chunk_type.reinterpret_as_uint())
  }
}

///|
fn attach(
  nodes : Array[XmlNode],
  roots : Array[Int32],
  parent : Int32?,
  index : Int32,
) -> Unit {
  match parent {
    Some(p) => nodes.at(p).children.push(index)
    None => roots.push(index)
  }
}

///|
fn parse_start_element(
  data : Bytes,
  off : Int32,
  csize : Int32,
  pool : StringPool,
  nodes : Array[XmlNode],
  roots : Array[Int32],
  stack : Array[Int32],
) -> Unit raise AxmlError {
  let limit = off + csize
  let line = read_u32(data, off + 8, limit)
  let ns_index = read_u32(data, off + 16, limit)
  let name_index = read_u32(data, off + 20, limit)
  let attribute_start = read_u16(data, off + 24, limit)
  let attribute_size = read_u16(data, off + 26, limit)
  let attribute_count = read_u16(data, off + 28, limit)
  if attribute_start < 20 || attribute_size < 20 {
    raise VendorVariant(
      "start element at offset \{off}: attributeStart=\{attribute_start}, attributeSize=\{attribute_size}",
    )
  }
  let attr_base = off + 16 + attribute_start
  if attribute_count > (csize - 16 - attribute_start) / attribute_size {
    raise UnexpectedEof(attr_base)
  }
  let attributes : Array[XmlAttribute] = []
  let mut i = 0
  while i < attribute_count {
    let a = attr_base + i * attribute_size
    let attr_ns = read_u32(data, a, limit)
    let attr_name = read_u32(data, a + 4, limit)
    let attr_raw = read_u32(data, a + 8, limit)
    let value_size = read_u16(data, a + 12, limit)
    let res0 = read_u8(data, a + 14, limit)
    let data_type = read_u8(data, a + 15, limit)
    let raw_data = read_u32u(data, a + 16, limit)
    if value_size != 8 {
      raise BadHeaderSize(a + 12, value_size)
    }
    attributes.push({
      ns: string_opt(pool, attr_ns),
      name: string_req(pool, attr_name),
      raw_value: string_opt(pool, attr_raw),
      value_type: value_type_of(data_type),
      res0: res0.to_byte(),
      raw_data,
      line,
    })
    i = i + 1
  }
  let parent : Int32? = if stack.is_empty() {
    None
  } else {
    Some(stack.at(stack.length() - 1))
  }
  let index = nodes.length()
  nodes.push({
    line,
    ns: string_opt(pool, ns_index),
    name: string_req(pool, name_index),
    attributes,
    children: [],
    parent,
    chunk: StartElement,
  })
  attach(nodes, roots, parent, index)
  stack.push(index)
}

///|
fn parse_end_element(
  data : Bytes,
  off : Int32,
  csize : Int32,
  pool : StringPool,
  nodes : Array[XmlNode],
  stack : Array[Int32],
) -> Unit raise AxmlError {
  let limit = off + csize
  let ns_index = read_u32(data, off + 16, limit)
  let name_index = read_u32(data, off + 20, limit)
  if stack.is_empty() {
    raise BadChunkType(off, 0x0103U)
  }
  let top = stack.at(stack.length() - 1)
  let node = nodes.at(top)
  if node.name != string_req(pool, name_index) ||
    node.ns != string_opt(pool, ns_index) {
    raise BadChunkType(off, 0x0103U)
  }
  ignore(stack.pop())
}

///|
fn parse_cdata(
  data : Bytes,
  off : Int32,
  csize : Int32,
  pool : StringPool,
  nodes : Array[XmlNode],
  roots : Array[Int32],
  stack : Array[Int32],
) -> Unit raise AxmlError {
  let limit = off + csize
  let line = read_u32(data, off + 8, limit)
  let text_index = read_u32(data, off + 16, limit)
  let value_size = read_u16(data, off + 20, limit)
  ignore(read_u8(data, off + 22, limit))
  ignore(read_u8(data, off + 23, limit))
  ignore(read_u32u(data, off + 24, limit))
  if value_size != 8 {
    raise BadHeaderSize(off + 20, value_size)
  }
  let parent : Int32? = if stack.is_empty() {
    None
  } else {
    Some(stack.at(stack.length() - 1))
  }
  let index = nodes.length()
  nodes.push({
    line,
    ns: None,
    name: string_req(pool, text_index),
    attributes: [],
    children: [],
    parent,
    chunk: CData,
  })
  attach(nodes, roots, parent, index)
}

///|
pub fn AxmlDoc::elements(self : AxmlDoc) -> Array[XmlNode] raise AxmlError {
  let count = self.nodes.length()
  for root in self.roots {
    if root < 0 || root >= count {
      raise InvalidNodeIndex(root)
    }
  }
  for i in 0..<count {
    let node = self.nodes.at(i)
    match node.parent {
      Some(parent) =>
        if parent < 0 || parent >= count {
          raise InvalidNodeIndex(parent)
        }
      None => ()
    }
    for child in node.children {
      if child < 0 || child >= count {
        raise InvalidNodeIndex(child)
      }
    }
  }
  self.nodes.filter(fn(node) { node.chunk is StartElement })
}

///|
pub fn AxmlDoc::string_at(
  self : AxmlDoc,
  index : StringIndex,
) -> String raise AxmlError {
  if index < 0 || index >= self.pool.strings.length() {
    raise InvalidStringIndex(index)
  }
  self.pool.strings.at(index)
}

///|
pub fn AxmlDoc::node_at(
  self : AxmlDoc,
  index : NodeIndex,
) -> XmlNode raise AxmlError {
  if index < 0 || index >= self.nodes.length() {
    raise InvalidNodeIndex(index)
  }
  self.nodes.at(index)
}

///|
pub fn XmlNode::attrs(self : XmlNode) -> Array[XmlAttribute] {
  self.attributes
}
