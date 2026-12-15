///|
/// Internal resources.arsc binary chunk decoder.
/// Adapted from hnlyxiaobing/axml (Apache-2.0).

///|
/// Internal byte-level chunk decoder for resources.arsc (not exported).
///
/// （`VerifyResTableType` / `VerifyResTableEntry` / `GetEntryOffset`）。

///|
fn axml_err(e : AxmlError) -> ArscError {
  match e {
    UnexpectedEof(o) => Eof(o)
    BadChunkType(o, t) => BadChunk(o, t)
    BadHeaderSize(o, s) => BadHeader(o, s)
    BadStringPool(o, d) => BadPool(o, d)
    InvalidStringIndex(i) => BadIndex(i)
    InvalidNodeIndex(i) => BadIndex(i)
    UnsupportedEncoding(d) => BadPool(0, d)
    VendorVariant(d) => BadTable(0, d)
  }
}

///|
fn r_u8(data : Bytes, off : Int32, limit : Int32) -> Int32 raise ArscError {
  read_u8(data, off, limit) catch {
    e => raise axml_err(e)
  }
}

///|
fn r_u16(data : Bytes, off : Int32, limit : Int32) -> Int32 raise ArscError {
  read_u16(data, off, limit) catch {
    e => raise axml_err(e)
  }
}

///|
fn r_u32(data : Bytes, off : Int32, limit : Int32) -> Int32 raise ArscError {
  read_u32(data, off, limit) catch {
    e => raise axml_err(e)
  }
}

///|
fn r_u32u(data : Bytes, off : Int32, limit : Int32) -> UInt32 raise ArscError {
  read_u32u(data, off, limit) catch {
    e => raise axml_err(e)
  }
}

///|
fn arsc_pool(
  data : Bytes,
  off : Int32,
  csize : Int32,
) -> StringPool raise ArscError {
  parse_string_pool(data, off, csize) catch {
    e => raise axml_err(e)
  }
}

///|
fn utf16z(
  data : Bytes,
  off : Int32,
  max_units : Int32,
  limit : Int32,
) -> String raise ArscError {
  let mut n = 0
  while n < max_units {
    let u = r_u16(data, off + 2 * n, limit)
    if u == 0 {
      break
    }
    n = n + 1
  }
  decode_utf16(data, off, n) catch {
    e => raise axml_err(e)
  }
}

///|
fn parse_table(data : Bytes) -> ResTable raise ArscError {
  let limit = data.length()
  let table_type = r_u16(data, 0, limit)
  if table_type != 0x0002 {
    raise BadChunk(0, table_type.reinterpret_as_uint())
  }
  let header_size = r_u16(data, 2, limit)
  if header_size != 12 {
    raise BadHeader(0, header_size)
  }
  let size = r_u32(data, 4, limit)
  if size < limit {
    raise BadHeader(4, size)
  }
  if size > limit {
    raise Eof(limit)
  }
  let package_count = r_u32(data, 8, limit)
  let mut global_pool : StringPool? = None
  let packages : Array[ResPackage] = []
  let mut off = 12
  while off < size {
    let chunk_type = r_u16(data, off, limit)
    let chunk_header_size = r_u16(data, off + 2, limit)
    let chunk_size = r_u32(data, off + 4, limit)
    if chunk_size < 8 {
      raise BadHeader(off, chunk_size)
    }
    if chunk_header_size < 8 || chunk_header_size > chunk_size {
      raise BadHeader(off, chunk_header_size)
    }
    if off + chunk_size > size {
      raise Eof(off)
    }
    if chunk_type == 0x0001 {
      if global_pool is None {
        if chunk_header_size != 28 {
          raise BadHeader(off, chunk_header_size)
        }
        global_pool = Some(arsc_pool(data, off, chunk_size))
      }
    } else if chunk_type == 0x0200 {
      if packages.length() >= package_count {
        raise BadTable(
          off, "more RES_TABLE_PACKAGE_TYPE chunks than packageCount",
        )
      }
      packages.push(parse_package(data, off, chunk_size))
    } else {
      ()
    }
    off = off + chunk_size
  }
  let global_pool = match global_pool {
    Some(p) => p
    None => raise BadPool(12, "missing global RES_STRING_POOL_TYPE chunk")
  }
  { global_pool, packages, package_count, }
}

///|
///
fn parse_package(
  data : Bytes,
  off : Int32,
  csize : Int32,
) -> ResPackage raise ArscError {
  let limit = off + csize
  let header_size = r_u16(data, off + 2, limit)
  if header_size < 284 || header_size > csize {
    raise BadHeader(off, header_size)
  }
  let id = r_u32(data, off + 8, limit)
  let name = utf16z(data, off + 12, 128, limit)
  let type_strings_off = r_u32(data, off + 268, limit)
  let key_strings_off = r_u32(data, off + 276, limit)
  let type_id_offset = if header_size >= 288 {
    r_u32(data, off + 284, limit)
  } else {
    0
  }
  if type_id_offset < 0 || type_id_offset > 255 {
    raise BadTable(off + 284, "typeIdOffset out of range")
  }
  if type_strings_off <= 0 || key_strings_off <= 0 {
    raise BadTable(
      off, "inheriting package (typeStrings/keyStrings == 0) is unsupported",
    )
  }
  let type_pool_at = off + type_strings_off
  let key_pool_at = off + key_strings_off
  if type_pool_at < off + header_size || type_pool_at + 28 > limit {
    raise BadTable(off + 268, "typeStrings offset out of package chunk")
  }
  if key_pool_at < off + header_size || key_pool_at + 28 > limit {
    raise BadTable(off + 276, "keyStrings offset out of package chunk")
  }
  if r_u16(data, type_pool_at, limit) != 0x0001 {
    raise BadChunk(type_pool_at, r_u32u(data, type_pool_at, limit))
  }
  if r_u16(data, key_pool_at, limit) != 0x0001 {
    raise BadChunk(key_pool_at, r_u32u(data, key_pool_at, limit))
  }
  let type_pool_size = r_u32(data, type_pool_at + 4, limit)
  let key_pool_size = r_u32(data, key_pool_at + 4, limit)
  if type_pool_at + type_pool_size > limit {
    raise Eof(type_pool_at)
  }
  if key_pool_at + key_pool_size > limit {
    raise Eof(key_pool_at)
  }
  let type_pool = arsc_pool(data, type_pool_at, type_pool_size)
  let key_pool = arsc_pool(data, key_pool_at, key_pool_size)
  let types : Array[ResTypeSpec] = []
  let libraries : Array[ResLibrary] = []
  let mut p = off + header_size
  while p < limit {
    let child_type = r_u16(data, p, limit)
    let child_header_size = r_u16(data, p + 2, limit)
    let child_size = r_u32(data, p + 4, limit)
    if child_size < 8 {
      raise BadHeader(p, child_size)
    }
    if child_header_size < 8 || child_header_size > child_size {
      raise BadHeader(p, child_header_size)
    }
    if p + child_size > limit {
      raise Eof(p)
    }
    if p == type_pool_at || p == key_pool_at {
      ()
    } else if child_type == 0x0001 {
      ()
    } else if child_type == 0x0202 {
      let spec = parse_typespec(data, p, child_size, child_header_size)
      let mut seen = false
      for t in types {
        if t.id == spec.id {
          seen = true
        }
      }
      if !seen {
        types.push(spec)
      }
    } else if child_type == 0x0201 {
      parse_type_into(data, p, child_size, child_header_size, types, key_pool)
    } else if child_type == 0x0203 {
      parse_library(data, p, child_size, child_header_size, libraries)
    } else {
      ()
    }
    p = p + child_size
  }
  { id, name, type_id_offset, type_pool, key_pool, types, libraries, }
}

///|
fn parse_typespec(
  data : Bytes,
  off : Int32,
  csize : Int32,
  header_size : Int32,
) -> ResTypeSpec raise ArscError {
  let limit = off + csize
  if header_size < 16 {
    raise BadHeader(off, header_size)
  }
  let id = r_u8(data, off + 8, limit)
  if id == 0 {
    raise BadTable(off + 8, "RES_TABLE_TYPE_SPEC_TYPE with id 0")
  }
  let types_count = r_u16(data, off + 10, limit)
  let entry_count = r_u32(data, off + 12, limit)
  if entry_count < 0 || entry_count > 0xFFFF {
    raise BadTable(off + 12, "typeSpec entryCount out of range")
  }
  if entry_count * 4 > csize - header_size {
    raise BadTable(off, "typeSpec chunk too small for entry flags")
  }
  let spec_flags : Array[UInt32] = []
  let mut i = 0
  while i < entry_count {
    spec_flags.push(r_u32u(data, off + header_size + 4 * i, limit))
    i = i + 1
  }
  { id, types_count, entry_count, spec_flags, configs: [], }
}

///|
fn parse_type_into(
  data : Bytes,
  off : Int32,
  csize : Int32,
  header_size : Int32,
  types : Array[ResTypeSpec],
  key_pool : StringPool,
) -> Unit raise ArscError {
  let limit = off + csize
  if header_size < 24 {
    raise BadHeader(off, header_size)
  }
  let id = r_u8(data, off + 8, limit)
  if id == 0 {
    raise BadTable(off + 8, "RES_TABLE_TYPE_TYPE with id 0")
  }
  let flags = r_u8(data, off + 9, limit)
  let entry_count = r_u32(data, off + 12, limit)
  let entries_start = r_u32(data, off + 16, limit)
  if entry_count < 0 || entry_count > 0xFFFF {
    raise BadTable(off + 12, "type entryCount out of range")
  }
  let offsets_len = if (flags & 0x02) != 0 {
    entry_count * 2
  } else {
    entry_count * 4
  }
  if (entries_start & 3) != 0 {
    raise BadTable(off + 16, "entriesStart not 4-byte aligned")
  }
  if entries_start < header_size || entries_start > csize {
    raise BadTable(off + 16, "entriesStart outside type chunk")
  }
  if entries_start - header_size < offsets_len {
    raise BadTable(off, "entry offsets overlap entry data")
  }
  let config = parse_config(data, off + 20, off + header_size)
  let entries = parse_entries(
    data, off, csize, header_size, flags, entry_count, entries_start, limit, key_pool,
  )
  let cfg : ResTypeConfig = { id, flags, config, entries, }
  let mut i = 0
  while i < types.length() {
    if types.at(i).id == id {
      types.at(i).configs.push(cfg)
      return
    }
    i = i + 1
  }
  raise BadTable(
    off, "RES_TABLE_TYPE_TYPE without preceding RES_TABLE_TYPE_SPEC_TYPE",
  )
}

///|
fn parse_entries(
  data : Bytes,
  off : Int32,
  csize : Int32,
  header_size : Int32,
  flags : Int32,
  entry_count : Int32,
  entries_start : Int32,
  limit : Int32,
  key_pool : StringPool,
) -> Array[ResEntry?] raise ArscError {
  let entries : Array[ResEntry?] = []
  let sparse = (flags & 0x01) != 0
  let offset16 = (flags & 0x02) != 0
  if sparse {
    let mut max_idx = -1
    let mut i = 0
    while i < entry_count {
      let slot = off + header_size + 4 * i
      let idx = r_u16(data, slot, limit)
      ignore(r_u16(data, slot + 2, limit))
      if idx > max_idx {
        max_idx = idx
      }
      i = i + 1
    }
    let total = if max_idx + 1 > entry_count {
      max_idx + 1
    } else {
      entry_count
    }
    let mut j = 0
    while j < total {
      entries.push(None)
      j = j + 1
    }
    i = 0
    while i < entry_count {
      let slot = off + header_size + 4 * i
      let idx = r_u16(data, slot, limit)
      let entry_off = r_u16(data, slot + 2, limit) * 4
      let entry = parse_entry(
        data, off, csize, entries_start, entry_off, limit, key_pool,
      )
      entries[idx] = Some(entry)
      i = i + 1
    }
  } else {
    let mut i = 0
    while i < entry_count {
      let entry_off = if offset16 {
        let raw = r_u16(data, off + header_size + 2 * i, limit)
        if raw == 0xFFFF {
          entries.push(None)
          i = i + 1
          continue
        }
        raw * 4
      } else {
        let raw = r_u32(data, off + header_size + 4 * i, limit)
        if raw == -1 {
          entries.push(None)
          i = i + 1
          continue
        }
        if raw < 0 {
          raise BadTable(off + header_size + 4 * i, "negative entry offset")
        }
        raw
      }
      let entry = parse_entry(
        data, off, csize, entries_start, entry_off, limit, key_pool,
      )
      entries.push(Some(entry))
      i = i + 1
    }
  }
  entries
}

///|
fn parse_entry(
  data : Bytes,
  off : Int32,
  csize : Int32,
  entries_start : Int32,
  entry_off : Int32,
  limit : Int32,
  key_pool : StringPool,
) -> ResEntry raise ArscError {
  if (entry_off & 3) != 0 {
    raise BadTable(off, "entry offset not 4-byte aligned")
  }
  if entry_off > csize - 8 {
    raise BadTable(off, "entry offset beyond type chunk")
  }
  let e = off + entries_start + entry_off
  if e + 8 > limit {
    raise Eof(e)
  }
  let size = r_u16(data, e, limit)
  let flags = r_u16(data, e + 2, limit)
  if (flags & 0x0008) != 0 {
    let key = r_u16(data, e, limit)
    let data_type = r_u16(data, e + 2, limit) >> 8
    let value = r_u32u(data, e + 4, limit)
    return {
      key,
      key_name: pool_string(key_pool, key),
      flags,
      value: Simple({ data_type: res_data_type_of(data_type), data: value, }),
    }
  }
  if size < 8 {
    raise BadHeader(e, size)
  }
  if entry_off > csize - size {
    raise BadTable(e, "entry size beyond type chunk")
  }
  let key = r_u32(data, e + 4, limit)
  if (flags & 0x0001) != 0 {
    if size < 16 {
      raise BadHeader(e, size)
    }
    let parent = r_u32u(data, e + 8, limit)
    let count = r_u32(data, e + 12, limit)
    if count < 0 || count > (csize - entry_off - size) / 12 {
      raise BadTable(e + 12, "map count exceeds type chunk")
    }
    let maps : Array[ResMap] = []
    let mut i = 0
    while i < count {
      let m = e + size + 12 * i
      let name = r_u32u(data, m, limit)
      let value = parse_value(data, m + 4, limit)
      maps.push({ name, value, })
      i = i + 1
    }
    return {
      key,
      key_name: pool_string(key_pool, key),
      flags,
      value: Complex({ parent, maps, }),
    }
  }
  if entry_off > csize - size - 8 {
    raise BadTable(e, "no room for Res_value after entry")
  }
  let value = parse_value(data, e + size, limit)
  { key, key_name: pool_string(key_pool, key), flags, value: Simple(value), }
}

///|
fn parse_value(
  data : Bytes,
  off : Int32,
  limit : Int32,
) -> ResValue raise ArscError {
  let size = r_u16(data, off, limit)
  if size < 8 {
    raise BadHeader(off, size)
  }
  let data_type = r_u8(data, off + 3, limit)
  let raw = r_u32u(data, off + 4, limit)
  { data_type: res_data_type_of(data_type), data: raw, }
}

///|
fn parse_config(
  data : Bytes,
  off : Int32,
  limit : Int32,
) -> ResConfig raise ArscError {
  let size = r_u32(data, off, limit)
  if size < 4 || off + size > limit {
    raise BadHeader(off, size)
  }
  let end = off + size
  let mcc = if size >= 6 { r_u16(data, off + 4, end) } else { 0 }
  let mnc = if size >= 8 { r_u16(data, off + 6, end) } else { 0 }
  let language = if size >= 10 {
    unpack_locale(data, off + 8, end, false)
  } else {
    ""
  }
  let country = if size >= 12 {
    unpack_locale(data, off + 10, end, true)
  } else {
    ""
  }
  let orientation = if size >= 13 { r_u8(data, off + 12, end) } else { 0 }
  let touchscreen = if size >= 14 { r_u8(data, off + 13, end) } else { 0 }
  let density = if size >= 16 { r_u16(data, off + 14, end) } else { 0 }
  let keyboard = if size >= 17 { r_u8(data, off + 16, end) } else { 0 }
  let navigation = if size >= 18 { r_u8(data, off + 17, end) } else { 0 }
  let input_flags = if size >= 19 { r_u8(data, off + 18, end) } else { 0 }
  let screen_width = if size >= 22 { r_u16(data, off + 20, end) } else { 0 }
  let screen_height = if size >= 24 { r_u16(data, off + 22, end) } else { 0 }
  let sdk_version = if size >= 26 { r_u16(data, off + 24, end) } else { 0 }
  let screen_layout = if size >= 29 { r_u8(data, off + 28, end) } else { 0 }
  let ui_mode = if size >= 30 { r_u8(data, off + 29, end) } else { 0 }
  let smallest_screen_width_dp = if size >= 32 {
    r_u16(data, off + 30, end)
  } else {
    0
  }
  let screen_width_dp = if size >= 34 { r_u16(data, off + 32, end) } else { 0 }
  let screen_height_dp = if size >= 36 { r_u16(data, off + 34, end) } else { 0 }
  let locale_script = if size >= 40 { ascii4(data, off + 36, end) } else { "" }
  let color_mode = if size >= 50 { r_u8(data, off + 49, end) } else { 0 }
  let raw = Bytes::from_array(data[off:end].to_array())
  {
    size,
    mcc,
    mnc,
    language,
    country,
    orientation,
    touchscreen,
    density,
    keyboard,
    navigation,
    input_flags,
    screen_width,
    screen_height,
    sdk_version,
    screen_layout,
    ui_mode,
    smallest_screen_width_dp,
    screen_width_dp,
    screen_height_dp,
    locale_script,
    color_mode,
    raw,
  }
}

///|
fn schar(cp : Int32, at : Int32) -> Char raise ArscError {
  scalar_to_char(cp, at) catch {
    e => raise axml_err(e)
  }
}

///|
fn unpack_locale(
  data : Bytes,
  off : Int32,
  limit : Int32,
  is_region : Bool,
) -> String raise ArscError {
  let high = r_u8(data, off, limit)
  let low = r_u8(data, off + 1, limit)
  if (high & 0x80) == 0 {
    let builder = StringBuilder(capacity=2)
    if high != 0 {
      builder.write_char(schar(high, off))
      if low != 0 {
        builder.write_char(schar(low, off + 1))
      }
    }
    return builder.to_string()
  }
  let base = if is_region { 48 } else { 97 }
  let first = (low & 0x1F) + base - 1
  let second = (((low >> 5) | ((high & 0x03) << 3)) & 0x1F) + base - 1
  let third = ((high >> 2) & 0x1F) + base - 1
  let builder = StringBuilder(capacity=3)
  builder.write_char(schar(first, off))
  builder.write_char(schar(second, off))
  builder.write_char(schar(third, off))
  builder.to_string()
}

///|
fn ascii4(data : Bytes, off : Int32, limit : Int32) -> String raise ArscError {
  let builder = StringBuilder(capacity=4)
  let mut i = 0
  while i < 4 {
    let c = r_u8(data, off + i, limit)
    if c == 0 {
      break
    }
    builder.write_char(schar(c, off + i))
    i = i + 1
  }
  builder.to_string()
}

///|
fn parse_library(
  data : Bytes,
  off : Int32,
  csize : Int32,
  header_size : Int32,
  libraries : Array[ResLibrary],
) -> Unit raise ArscError {
  let limit = off + csize
  if header_size < 12 {
    raise BadHeader(off, header_size)
  }
  let count = r_u32(data, off + 8, limit)
  if count < 0 || count > (csize - header_size) / 260 {
    raise BadTable(off + 8, "library count exceeds chunk")
  }
  let mut i = 0
  while i < count {
    let e = off + header_size + 260 * i
    let package_id = r_u32(data, e, limit)
    let name = utf16z(data, e + 4, 128, limit)
    libraries.push({ package_id, name, })
    i = i + 1
  }
}
