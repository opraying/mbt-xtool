///|
/// Android resources.arsc table types, error model, and resource lookup/resolution.
/// Adapted from hnlyxiaobing/axml (Apache-2.0).

///|
/// Recoverable `resources.arsc` decode, encode, and theme-resolution errors.
#derive(Debug)
pub suberror ArscError {
  Eof(Int32)
  BadChunk(Int32, UInt32)
  BadHeader(Int32, Int32)
  BadPool(Int32, String)
  BadIndex(Int32)
  BadTable(Int32, String)
  BadQualifier(String)
  BagNotComplex(UInt32)
  BagMissingParent(UInt32)
  BagCycle(UInt32)
  AttrMissing(UInt32)
  AttrCycle(UInt32)
}

///|
pub extend ArscError with Debug::{to_repr}

///|
/// `Res_value.dataType` enumeration for `resources.arsc` entries.
pub(all) enum ResDataType {
  Null
  Reference
  Attribute
  String
  Float
  Dimension
  Fraction
  DynamicReference
  DynamicAttribute
  IntDec
  IntHex
  IntBoolean
  IntColorArgb8
  IntColorRgb8
  IntColorArgb4
  IntColorRgb4
  Unknown(Int32)
}

///|
pub(all) struct ResValue {
  data_type : ResDataType
  data : UInt32
}

///|
pub(all) struct ResMap {
  name : UInt32
  value : ResValue
}

///|
pub(all) struct ResBag {
  parent : UInt32
  maps : Array[ResMap]
}

///|
pub(all) enum ResEntryValue {
  Simple(ResValue)
  Complex(ResBag)
}

///|
pub(all) struct ResEntry {
  key : Int32
  key_name : String
  flags : Int32
  value : ResEntryValue
}

///|
pub(all) struct ResConfig {
  size : Int32
  mcc : Int32
  mnc : Int32
  language : String
  country : String
  orientation : Int32
  touchscreen : Int32
  density : Int32
  keyboard : Int32
  navigation : Int32
  input_flags : Int32
  screen_width : Int32
  screen_height : Int32
  sdk_version : Int32
  screen_layout : Int32
  ui_mode : Int32
  smallest_screen_width_dp : Int32
  screen_width_dp : Int32
  screen_height_dp : Int32
  locale_script : String
  color_mode : Int32
  raw : Bytes
}

///|
pub(all) struct ResTypeConfig {
  id : Int32
  flags : Int32
  config : ResConfig
  entries : Array[ResEntry?]
}

///|
pub(all) struct ResTypeSpec {
  id : Int32
  types_count : Int32
  entry_count : Int32
  spec_flags : Array[UInt32]
  configs : Array[ResTypeConfig]
}

///|
pub(all) struct ResLibrary {
  package_id : Int32
  name : String
}

///|
pub(all) struct ResPackage {
  id : Int32
  name : String
  type_id_offset : Int32
  type_pool : StringPool
  key_pool : StringPool
  types : Array[ResTypeSpec]
  libraries : Array[ResLibrary]
}

///|
pub(all) struct ResTable {
  global_pool : StringPool
  packages : Array[ResPackage]
  package_count : Int32
}

///|
pub(all) struct ResTableSet {
  tables : Array[ResTable]
}

///|
pub(all) struct DynamicRefView {
  origin_id : UInt32
  runtime_package_id : Int32
  library_name : String?
}

///|
pub(all) struct ResLookup {
  package_name : String
  type_name : String
  entry_name : String
  type_id : Int32
  entry_id : Int32
  config : ResConfig
  entry : ResEntry
}

///|
pub(all) enum ResolveOrigin {
  Literal
  FromId
  FromName
  FromTheme
  Unresolved(String)
}

///|
pub(all) struct ResolvedAttr {
  text : String
  id : UInt32?
  origin : ResolveOrigin
}

///|
/// Decodes an Android `resources.arsc` binary table (`RES_TABLE_TYPE`).
pub fn parse_arsc(data : Bytes) -> ResTable raise ArscError {
  parse_table(data)
}

///|
pub fn ResTable::package_by_id(self : ResTable, id : Int32) -> ResPackage? {
  for p in self.packages {
    if p.id == id {
      return Some(p)
    }
  }
  None
}

///|
pub fn ResTable::library_by_id(self : ResTable, id : Int32) -> ResLibrary? {
  for p in self.packages {
    for lib in p.libraries {
      if lib.package_id == id {
        return Some(lib)
      }
    }
  }
  None
}

///|
pub fn ResTable::dynamic_ref_view(
  self : ResTable,
  origin_id : UInt32,
) -> DynamicRefView {
  let runtime_pkg = ((origin_id >> 24) & 0xFF).reinterpret_as_int()
  let name = self.library_by_id(runtime_pkg).map(l => l.name)
  { origin_id, runtime_package_id: runtime_pkg, library_name: name, }
}

///|
pub fn ResConfig::is_default(self : ResConfig) -> Bool {
  self.mcc == 0 &&
  self.mnc == 0 &&
  self.language == "" &&
  self.country == "" &&
  self.orientation == 0 &&
  self.touchscreen == 0 &&
  self.density == 0 &&
  self.keyboard == 0 &&
  self.navigation == 0 &&
  self.input_flags == 0 &&
  self.screen_width == 0 &&
  self.screen_height == 0 &&
  self.sdk_version == 0 &&
  self.screen_layout == 0 &&
  self.ui_mode == 0 &&
  self.smallest_screen_width_dp == 0 &&
  self.screen_width_dp == 0 &&
  self.screen_height_dp == 0 &&
  self.locale_script == "" &&
  self.color_mode == 0
}

///|
///
pub fn ResTable::lookup(self : ResTable, id : UInt32) -> ResLookup? {
  let hits = self.collect_hits(id)
  if hits.is_empty() {
    return None
  }
  let mut best = hits.at(0)
  for hit in hits {
    if hit.config.is_default() {
      best = hit
      break
    }
  }
  Some(best)
}

///|
pub fn ResTable::lookup_all(self : ResTable, id : UInt32) -> Array[ResLookup] {
  self.collect_hits(id)
}

///|
fn ResTable::collect_hits(self : ResTable, id : UInt32) -> Array[ResLookup] {
  let out : Array[ResLookup] = []
  let pkg_id = ((id >> 24) & 255U).reinterpret_as_int()
  let type_id = ((id >> 16) & 255U).reinterpret_as_int()
  let entry_id = (id & 65535U).reinterpret_as_int()
  for p in self.packages {
    if p.id != pkg_id {
      continue
    }
    for spec in p.types {
      if spec.id + p.type_id_offset != type_id {
        continue
      }
      let type_name = pool_string(p.type_pool, spec.id - p.type_id_offset - 1)
      for cfg in spec.configs {
        if entry_id < cfg.entries.length() {
          match cfg.entries.at(entry_id) {
            Some(entry) =>
              out.push({
                package_name: p.name,
                type_name,
                entry_name: entry.key_name,
                type_id,
                entry_id,
                config: cfg.config,
                entry,
              })
            None => ()
          }
        }
      }
    }
  }
  out
}

///|
///
pub fn ResTable::find_id(
  self : ResTable,
  type_name : String,
  entry_name : String,
) -> UInt32? {
  for p in self.packages {
    for spec in p.types {
      let idx = spec.id - p.type_id_offset - 1
      if pool_string(p.type_pool, idx) == type_name {
        for cfg in spec.configs {
          let mut i = 0
          while i < cfg.entries.length() {
            match cfg.entries.at(i) {
              Some(entry) =>
                if entry.key_name == entry_name {
                  let id = ((p.id.reinterpret_as_uint() & 255U) << 24) |
                    (
                      (
                        (spec.id + p.type_id_offset).reinterpret_as_uint() &
                        255U
                      ) <<
                      16
                    ) |
                    (i.reinterpret_as_uint() & 65535U)
                  return Some(id)
                }
              None => ()
            }
            i = i + 1
          }
        }
      }
    }
  }
  None
}

///|
fn pool_string(pool : StringPool, index : Int32) -> String {
  if index < 0 || index >= pool.strings.length() {
    return "(invalid string index \{index})"
  }
  pool.strings.at(index)
}

///|
///
pub fn ResTable::format_value(self : ResTable, value : ResValue) -> String {
  match value.data_type {
    Null => if value.data == 0U { "(null)" } else { "(empty)" }
    Reference => self.format_ref(value.data)
    Attribute => "?\{self.format_ref(value.data)}"
    DynamicReference => "\{self.format_ref(value.data)} (dynamic)"
    DynamicAttribute => "?\{self.format_ref(value.data)} (dynamic)"
    String => pool_string(self.global_pool, value.data.reinterpret_as_int())
    Float => fixed6(Float::reinterpret_from_uint(value.data).to_double())
    Dimension => complex_number(value.data, false)
    Fraction => complex_number(value.data, true)
    IntDec => "\{value.data.reinterpret_as_int()}"
    IntHex => "0x\{hex8(value.data)}"
    IntBoolean => if value.data == 0U { "false" } else { "true" }
    IntColorArgb8 => "#\{hex_min(value.data, 8)}"
    IntColorRgb8 => "#\{hex_min(value.data, 6)}"
    IntColorArgb4 => "#\{hex_min(value.data, 4)}"
    IntColorRgb4 => "#\{hex_min(value.data, 3)}"
    Unknown(t) =>
      "(unknown type 0x\{hex2(t.reinterpret_as_uint())}=0x\{hex8(value.data)})"
  }
}

///|
fn ResTable::format_ref(self : ResTable, id : UInt32) -> String {
  let hits = self.collect_hits(id)
  if hits.is_empty() {
    return "@0x\{hex8(id)}"
  }
  let hit = hits.at(0)
  "@\{hit.type_name}/\{hit.entry_name}"
}

///|
///
///
pub fn ResTable::resolve_id(self : ResTable, id : UInt32) -> String {
  self.resolve_id_depth(id, 0, [])
}

///|
fn ResTable::resolve_id_depth(
  self : ResTable,
  id : UInt32,
  depth : Int32,
  path : Array[UInt32],
) -> String {
  if path.contains(id) {
    return "@0x\{hex8(id)} (cycle)"
  }
  if depth > 16 {
    return match self.ref_chain_closing_id(id, path) {
      Some(closing) => "@0x\{hex8(closing)} (cycle)"
      None => "@0x\{hex8(id)} (too deep)"
    }
  }
  path.push(id)
  match self.lookup(id) {
    None => "@0x\{hex8(id)}"
    Some(hit) =>
      match hit.entry.value {
        Simple(v) =>
          match v.data_type {
            Reference =>
              if v.data == id {
                "@0x\{hex8(id)} (self reference)"
              } else {
                self.resolve_id_depth(v.data, depth + 1, path)
              }
            DynamicReference =>
              "\{self.resolve_id_depth(v.data, depth + 1, path)} (dynamic)"
            _ => self.format_value(v)
          }
        Complex(_) => "@\{hit.type_name}/\{hit.entry_name}"
      }
  }
}

///|
fn ResTable::ref_chain_closing_id(
  self : ResTable,
  id : UInt32,
  path : Array[UInt32],
) -> UInt32? {
  if path.contains(id) {
    return Some(id)
  }
  path.push(id)
  match self.lookup(id) {
    None => None
    Some(hit) =>
      match hit.entry.value {
        Simple(v) =>
          match v.data_type {
            Reference | DynamicReference =>
              self.ref_chain_closing_id(v.data, path)
            _ => None
          }
        Complex(_) => None
      }
  }
}

///|
///
///
pub fn resolve_attr_value(
  doc : AxmlDoc,
  table : ResTable,
  attr : XmlAttribute,
) -> ResolvedAttr {
  let dt = res_data_type_of_attr(attr.value_type, attr.raw_data)
  match dt {
    Reference | Attribute | DynamicReference | DynamicAttribute => {
      let id = attr.raw_data
      match table.lookup(id) {
        Some(_) =>
          {
            text: if dt is DynamicReference || dt is DynamicAttribute {
              "\{table.resolve_id(id)} (dynamic)"
            } else {
              table.resolve_id(id)
            },
            id: Some(id),
            origin: if dt is DynamicReference || dt is DynamicAttribute {
              Unresolved(
                "dynamic reference not rewritten (RES_TABLE_LIBRARY_TYPE mapping inactive)",
              )
            } else {
              FromId
            },
          }
        None =>
          {
            text: "@0x\{hex8(id)}",
            id: Some(id),
            origin: Unresolved("resource id not found in table"),
          }
      }
    }
    _ =>
      match attr.raw_value {
        Some(raw) =>
          match try_resolve_raw_ref(table, raw) {
            Some(hit) => hit
            None => resolve_attr_literal(doc, table, attr, dt)
          }
        None => resolve_attr_literal(doc, table, attr, dt)
      }
  }
}

///|
pub fn resolve_attr_value_with_theme(
  doc : AxmlDoc,
  table : ResTable,
  attr : XmlAttribute,
  theme_id : UInt32,
  device : ResConfig,
) -> ResolvedAttr {
  let dt = res_data_type_of_attr(attr.value_type, attr.raw_data)
  match dt {
    Attribute | DynamicAttribute => {
      let evaluated = Ok(table.eval_theme_attr(theme_id, attr.raw_data, device)) catch {
        e => Err(e)
      }
      match evaluated {
        Err(e) =>
          {
            text: "?0x\{hex8(attr.raw_data)}",
            id: Some(attr.raw_data),
            origin: Unresolved(theme_eval_reason(e)),
          }
        Ok(final_value) => {
          let final_id = final_value.data
          match final_value.data_type {
            Reference | DynamicReference =>
              match table.lookup_with(final_id, device) {
                Some(_) =>
                  {
                    text: if final_value.data_type is DynamicReference {
                      "\{table.resolve_id(final_id)} (dynamic)"
                    } else {
                      table.resolve_id(final_id)
                    },
                    id: Some(final_id),
                    origin: FromTheme,
                  }
                None =>
                  {
                    text: "@0x\{hex8(final_id)}",
                    id: Some(final_id),
                    origin: Unresolved(
                      "theme evaluation target id not found in table",
                    ),
                  }
              }
            _ => {
              let fmt = table.format_value(final_value)
              { text: fmt, id: None, origin: FromTheme, }
            }
          }
        }
      }
    }
    _ => resolve_attr_value(doc, table, attr)
  }
}

///|
fn theme_eval_reason(e : ArscError) -> String {
  match e {
    AttrMissing(id) => "missing attr 0x\{hex8(id)} in theme"
    AttrCycle(id) => "cyclic ?attr reference chain (0x\{hex8(id)})"
    BagNotComplex(id) => "theme entry is not a complex bag (0x\{hex8(id)})"
    BagMissingParent(id) => "missing theme parent (0x\{hex8(id)})"
    BagCycle(id) => "cyclic theme parent chain (0x\{hex8(id)})"
    _ => "theme evaluation failed"
  }
}

///|
pub fn resolve_attr_value_multi(
  doc : AxmlDoc,
  set : ResTableSet,
  attr : XmlAttribute,
) -> ResolvedAttr {
  let dt = res_data_type_of_attr(attr.value_type, attr.raw_data)
  match dt {
    Reference | Attribute | DynamicReference | DynamicAttribute => {
      let id = attr.raw_data
      for t in set.tables {
        match t.lookup(id) {
          Some(_) => return resolve_attr_value(doc, t, attr)
          None => ()
        }
      }
      let text = if dt is DynamicReference || dt is DynamicAttribute {
        "@0x\{hex8(id)} (dynamic)"
      } else {
        "@0x\{hex8(id)}"
      }
      return {
        text,
        id: Some(id),
        origin: Unresolved(
          "multi-table lookup: reference id not found in any table",
        ),
      }
    }
    _ => ()
  }
  match attr.raw_value {
    Some(raw) =>
      for t in set.tables {
        match try_resolve_raw_ref(t, raw) {
          Some(hit) => return hit
          None => ()
        }
      }
    None => ()
  }
  let table_for_format = if set.tables.is_empty() {
    empty_res_table()
  } else {
    set.tables.at(0)
  }
  resolve_attr_literal(doc, table_for_format, attr, dt)
}

///|
fn empty_res_table() -> ResTable {
  let empty_pool : StringPool = {
    encoding: Utf16,
    strings: [],
    styles: Bytes::make(0, b'\x00'),
  }
  { global_pool: empty_pool, packages: [], package_count: 0, }
}

///|
fn resolve_attr_literal(
  doc : AxmlDoc,
  table : ResTable,
  attr : XmlAttribute,
  dt : ResDataType,
) -> ResolvedAttr {
  match dt {
    String =>
      match safe_string_at(doc, attr.raw_data.reinterpret_as_int()) {
        Some(s) => { text: s, id: None, origin: Literal, }
        None =>
          {
            text: attr.raw_value.unwrap_or(
              "(invalid string index \{attr.raw_data.reinterpret_as_int()})",
            ),
            id: None,
            origin: Unresolved("AXML string pool index out of range"),
          }
      }
    _ =>
      match attr.raw_value {
        Some(raw) => { text: raw, id: None, origin: Literal, }
        None =>
          {
            text: table.format_value({ data_type: dt, data: attr.raw_data, }),
            id: None,
            origin: Literal,
          }
      }
  }
}

///|
fn try_resolve_raw_ref(table : ResTable, raw : String) -> ResolvedAttr? {
  if raw.has_prefix("@0x") || raw.has_prefix("@0X") {
    match parse_hex_id(raw[3:].to_owned()) {
      Some(id) =>
        match table.lookup(id) {
          Some(_) =>
            Some({ text: table.resolve_id(id), id: Some(id), origin: FromId, })
          None =>
            Some({
              text: "@0x\{hex8(id)}",
              id: Some(id),
              origin: Unresolved("resource id not found in table"),
            })
        }
      None => None
    }
  } else if raw.has_prefix("@") {
    match parse_ref_name(raw[1:].to_owned()) {
      Some((type_name, entry_name)) =>
        match table.find_id(type_name, entry_name) {
          Some(id) =>
            Some({ text: table.resolve_id(id), id: Some(id), origin: FromName, })
          None =>
            Some({
              text: raw,
              id: None,
              origin: Unresolved("resource name not found in table"),
            })
        }
      None => None
    }
  } else {
    None
  }
}

///|
fn parse_ref_name(s : String) -> (String, String)? {
  let mut body = s
  match body.find(":") {
    Some(colon) => body = body[colon + 1:].to_owned()
    None => ()
  }
  match body.find("/") {
    Some(slash) => Some((body[:slash].to_owned(), body[slash + 1:].to_owned()))
    None => None
  }
}

///|
fn parse_hex_id(s : String) -> UInt32? {
  if s.is_empty() || s.length() > 8 {
    return None
  }
  let mut acc = 0U
  for c in s {
    let d = match c {
      '0' => Some(0)
      '1' => Some(1)
      '2' => Some(2)
      '3' => Some(3)
      '4' => Some(4)
      '5' => Some(5)
      '6' => Some(6)
      '7' => Some(7)
      '8' => Some(8)
      '9' => Some(9)
      'a' | 'A' => Some(10)
      'b' | 'B' => Some(11)
      'c' | 'C' => Some(12)
      'd' | 'D' => Some(13)
      'e' | 'E' => Some(14)
      'f' | 'F' => Some(15)
      _ => None
    }
    match d {
      Some(v) => acc = (acc << 4) | v.reinterpret_as_uint()
      None => return None
    }
  }
  Some(acc)
}

///|
fn res_data_type_of_attr(vt : ValueType, raw : UInt32) -> ResDataType {
  match vt {
    Null => Null
    Reference => Reference
    Attribute => Attribute
    String => String
    Float => Float
    Dimension => Dimension
    Fraction => Fraction
    IntDec => IntDec
    IntHex => IntHex
    IntBoolean => IntBoolean
    Unknown(t) => {
      ignore(raw)
      res_data_type_of(t)
    }
  }
}

///|
fn safe_string_at(doc : AxmlDoc, index : Int32) -> String? {
  if index < 0 || index >= doc.pool.strings.length() {
    return None
  }
  Some(doc.pool.strings.at(index))
}

///|
fn res_data_type_of(data_type : Int32) -> ResDataType {
  match data_type {
    0x00 => Null
    0x01 => Reference
    0x02 => Attribute
    0x03 => String
    0x04 => Float
    0x05 => Dimension
    0x06 => Fraction
    0x07 => DynamicReference
    0x08 => DynamicAttribute
    0x10 => IntDec
    0x11 => IntHex
    0x12 => IntBoolean
    0x1c => IntColorArgb8
    0x1d => IntColorRgb8
    0x1e => IntColorArgb4
    0x1f => IntColorRgb4
    _ => Unknown(data_type)
  }
}

///|
fn complex_number(data : UInt32, is_fraction : Bool) -> String {
  let unit = (data & 15U).reinterpret_as_int()
  let radix = ((data >> 4) & 3U).reinterpret_as_int()
  let mbits = (data >> 8) & 16777215U
  let mut v = mbits.to_double()
  if mbits >= 8388608U {
    v = v - 16777216.0
  }
  if radix == 1 {
    v = v / 128.0
  } else if radix == 2 {
    v = v / 32768.0
  } else if radix == 3 {
    v = v / 8388608.0
  }
  if is_fraction {
    let suffix = if unit == 1 { "%p" } else { "%" }
    "\{fixed6(v)}\{suffix}"
  } else {
    let unit_name = match unit {
      0 => "px"
      1 => "dp"
      2 => "sp"
      3 => "pt"
      4 => "in"
      5 => "mm"
      _ => "(unit\{unit})"
    }
    "\{fixed6(v)}\{unit_name}"
  }
}

///|
fn fixed6(x : Double) -> String {
  let neg = x < 0.0
  let a = if neg { 0.0 - x } else { x }
  let ip = a.floor()
  let mut frac = ((a - ip) * 1000000.0).round()
  let mut whole = ip
  if frac >= 1000000.0 {
    whole = whole + 1.0
    frac = 0.0
  }
  let mut digits = "\{frac.to_int()}"
  while digits.length() < 6 {
    digits = "0" + digits
  }
  let sign = if neg { "-" } else { "" }
  "\{sign}\{whole.to_int()}.\{digits}"
}

///|
fn hex_min(v : UInt32, width : Int32) -> String {
  let digits = "0123456789abcdef"
  let mut s = ""
  let mut x = v
  let mut n = 0
  while n < 8 {
    let d = (x & 15U).to_byte().to_int()
    s = digits[d:d + 1].to_owned() + s
    x = x >> 4
    n = n + 1
    if x == 0U {
      break
    }
  }
  while s.length() < width {
    s = "0" + s
  }
  s
}

///|
fn hex8(v : UInt32) -> String {
  hex_min(v, 8)
}

///|
fn hex2(v : UInt32) -> String {
  let digits = "0123456789abcdef"
  let hi = ((v >> 4) & 15U).to_byte().to_int()
  let lo = (v & 15U).to_byte().to_int()
  digits[hi:hi + 1].to_owned() + digits[lo:lo + 1].to_owned()
}
