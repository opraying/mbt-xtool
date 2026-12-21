///|
/// Apple Binary Property List (`bplist00`) codec, UTF-16 XML auto-detection,
/// CoreFoundation epoch date conversion, strict Base64 codec, and bounded
/// security limits.
///
/// Adapted from Han-Wentao/moonplist (Apache-2.0) and unified onto
/// `opraying/xtool/Plist`'s `PlistValue` AST.

///|
#derive(Eq, Debug)
pub(all) enum PlistFormat {
  Xml
  Binary
}

///|
#derive(Eq, Debug)
pub(all) struct PlistLimits {
  max_bytes : Int32
  max_objects : Int32
  max_depth : Int32
  max_items : Int32
}

///|
pub fn PlistLimits::default() -> PlistLimits {
  {
    max_bytes: 16 * 1024 * 1024,
    max_objects: 65536,
    max_depth: 128,
    max_items: 65536,
  }
}

///|
fn PlistLimits::check(self : PlistLimits) -> Unit raise PlistError {
  if self.max_bytes <= 0 ||
    self.max_objects <= 0 ||
    self.max_depth <= 0 ||
    self.max_items <= 0 {
    raise PlistError("PlistLimits fields must be positive")
  }
}

///|
#derive(Eq, Debug)
pub(all) struct BinaryPlistInfo {
  object_count : Int32
  root_id : Int32
  offset_table : Int32
  offset_width : Int32
  reference_width : Int32
}

///|
/// Detects whether `data` is an Apple Binary Property List (`bplist00`) or XML.
pub fn detect_plist_format(data : Bytes) -> PlistFormat {
  if data.has_prefix(b"bplist00"[:]) {
    Binary
  } else {
    Xml
  }
}

///|
/// Strict Base64 encoder used by XML `<data>` elements and binary-to-XML conversion.
pub fn encode_base64(data : Bytes) -> String {
  let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  let out = StringBuilder()
  let mut i = 0
  while i < data.length() {
    let a = data[i].to_int()
    let b = if i + 1 < data.length() { data[i + 1].to_int() } else { 0 }
    let c = if i + 2 < data.length() { data[i + 2].to_int() } else { 0 }
    out.write_char(alphabet[a >> 2].unsafe_to_char())
    out.write_char(alphabet[((a & 3) << 4) | (b >> 4)].unsafe_to_char())
    if i + 1 < data.length() {
      out.write_char(alphabet[((b & 15) << 2) | (c >> 6)].unsafe_to_char())
    } else {
      out.write_char('=')
    }
    if i + 2 < data.length() {
      out.write_char(alphabet[c & 63].unsafe_to_char())
    } else {
      out.write_char('=')
    }
    i += 3
  }
  out.to_string()
}

///|
fn base64_digit(c : Int32) -> Int32 {
  if c >= 65 && c <= 90 {
    c - 65
  } else if c >= 97 && c <= 122 {
    c - 71
  } else if c >= 48 && c <= 57 {
    c + 4
  } else if c == 43 {
    62
  } else if c == 47 {
    63
  } else {
    -1
  }
}

///|
/// Strict Base64 decoder (ignores ASCII whitespace per Apple XML plist `<data>`).
pub fn decode_base64(
  text : String,
  limits~ : PlistLimits = PlistLimits::default(),
) -> Bytes raise PlistError {
  limits.check()
  if text.length() > limits.max_bytes {
    raise PlistError("base64 input exceeds byte limit")
  }
  let chars : Array[Int32] = []
  for c in text {
    let n = c.to_int()
    if n != 32 && n != 9 && n != 10 && n != 13 {
      chars.push(n)
    }
  }
  if chars.length() % 4 != 0 {
    raise PlistError("invalid base64 length")
  }
  let out = @buffer.Buffer()
  let mut i = 0
  while i < chars.length() {
    let a = base64_digit(chars[i])
    let b = base64_digit(chars[i + 1])
    let c = base64_digit(chars[i + 2])
    let d = base64_digit(chars[i + 3])
    if a < 0 || b < 0 {
      raise PlistError("invalid base64 alphabet character")
    }
    let last = i + 4 == chars.length()
    if chars[i + 2] == 61 {
      if !last || chars[i + 3] != 61 || (b & 15) != 0 {
        raise PlistError("invalid base64 padding")
      }
      out.write_byte(((a << 2) | (b >> 4)).to_byte())
    } else if chars[i + 3] == 61 {
      if !last || c < 0 || (c & 3) != 0 {
        raise PlistError("invalid base64 padding")
      }
      out.write_byte(((a << 2) | (b >> 4)).to_byte())
      out.write_byte(((b << 4) | (c >> 2)).to_byte())
    } else {
      if c < 0 || d < 0 {
        raise PlistError("invalid base64 alphabet character")
      }
      out.write_byte(((a << 2) | (b >> 4)).to_byte())
      out.write_byte(((b << 4) | (c >> 2)).to_byte())
      out.write_byte(((c << 6) | d).to_byte())
    }
    i += 4
  }
  out.to_bytes()
}

///|
fn is_leap_year(year : Int32) -> Bool {
  year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
}

///|
fn month_days(year : Int32, month : Int32) -> Int32 {
  match month {
    2 => if is_leap_year(year) { 29 } else { 28 }
    4 | 6 | 9 | 11 => 30
    _ => 31
  }
}

///|
fn days_before_year(year : Int32) -> Int32 {
  let y = year - 1
  365 * y + y / 4 - y / 100 + y / 400
}

///|
fn decimal_field(
  text : String,
  start : Int32,
  size : Int32,
) -> Int32 raise PlistError {
  if start < 0 || size > text.length() - start {
    raise PlistError("date field truncated")
  }
  let mut n = 0
  for i = start; i < start + size; i = i + 1 {
    let c = text[i].to_int()
    if c < 48 || c > 57 {
      raise PlistError("date field is not decimal")
    }
    n = n * 10 + c - 48
  }
  n
}

///|
/// Parses UTC ISO-8601 `YYYY-MM-DDTHH:MM:SSZ` to CoreFoundation seconds since `2001-01-01T00:00:00Z`.
pub fn parse_plist_date(text : String) -> Double raise PlistError {
  if text.length() != 20 ||
    text[4] != 45 ||
    text[7] != 45 ||
    text[10] != 84 ||
    text[13] != 58 ||
    text[16] != 58 ||
    text[19] != 90 {
    raise PlistError("expected plist date YYYY-MM-DDTHH:MM:SSZ")
  }
  let y = decimal_field(text, 0, 4)
  let m = decimal_field(text, 5, 2)
  let d = decimal_field(text, 8, 2)
  let h = decimal_field(text, 11, 2)
  let minute = decimal_field(text, 14, 2)
  let second = decimal_field(text, 17, 2)
  if y < 1 ||
    m < 1 ||
    m > 12 ||
    d < 1 ||
    d > month_days(y, m) ||
    h > 23 ||
    minute > 59 ||
    second > 59 {
    raise PlistError("plist date component out of range")
  }
  let mut days = days_before_year(y) - days_before_year(2001) + d - 1
  for month = 1; month < m; month = month + 1 {
    days += month_days(y, month)
  }
  days.to_double() * 86400.0 + (h * 3600 + minute * 60 + second).to_double()
}

///|
fn zero_pad(n : Int32, width : Int32) -> String {
  let s = n.to_string()
  let out = StringBuilder()
  for _ in s.length()..<width {
    out.write_char('0')
  }
  out.write_string(s)
  out.to_string()
}

///|
/// Formats CoreFoundation seconds since `2001-01-01T00:00:00Z` to UTC `YYYY-MM-DDTHH:MM:SSZ`.
pub fn format_plist_date(seconds : Double) -> String raise PlistError {
  if seconds.is_nan() || seconds.is_inf() {
    raise PlistError("plist date must be finite")
  }
  let whole = seconds.floor()
  let absolute = whole + days_before_year(2001).to_double() * 86400.0
  if absolute < 0.0 || absolute >= days_before_year(10000).to_double() * 86400.0 {
    raise PlistError("plist date year must be 0001..9999")
  }
  let days = (absolute / 86400.0).floor().to_int()
  let within = (absolute - days.to_double() * 86400.0).to_int()
  let mut lo = 1
  let mut hi = 10000
  while lo + 1 < hi {
    let mid = (lo + hi) / 2
    if days_before_year(mid) <= days {
      lo = mid
    } else {
      hi = mid
    }
  }
  let mut remaining = days - days_before_year(lo)
  let mut month = 1
  while remaining >= month_days(lo, month) {
    remaining -= month_days(lo, month)
    month += 1
  }
  zero_pad(lo, 4) +
  "-" +
  zero_pad(month, 2) +
  "-" +
  zero_pad(remaining + 1, 2) +
  "T" +
  zero_pad(within / 3600, 2) +
  ":" +
  zero_pad(within / 60 % 60, 2) +
  ":" +
  zero_pad(within % 60, 2) +
  "Z"
}

///|
fn bp_read_uint(
  data : Bytes,
  pos : Int32,
  width : Int32,
  end : Int32,
) -> UInt64 raise PlistError {
  if pos < 0 ||
    width < 1 ||
    width > 8 ||
    end > data.length() ||
    pos > end ||
    width > end - pos {
    raise PlistError("truncated binary plist integer")
  }
  let mut n = 0UL
  for i = pos; i < pos + width; i = i + 1 {
    n = (n << 8) | data[i].to_uint64()
  }
  n
}

///|
fn bp_bounded_int(
  n : UInt64,
  bound : Int32,
  what : String,
) -> Int32 raise PlistError {
  if n > bound.to_uint64() {
    raise PlistError("binary plist limit exceeded: \{what}")
  }
  n.to_int()
}

///|
/// Validates a `bplist00` trailer and object offset table without decoding values.
pub fn inspect_binary_plist(
  data : Bytes,
  limits~ : PlistLimits = PlistLimits::default(),
) -> BinaryPlistInfo raise PlistError {
  limits.check()
  if data.length() > limits.max_bytes {
    raise PlistError("binary plist exceeds byte limit")
  }
  if data.length() < 41 || !data.has_prefix(b"bplist00"[:]) {
    raise PlistError("expected bplist00 header and 32-byte trailer")
  }
  let t = data.length() - 32
  let ow = data[t + 6].to_int()
  let rw = data[t + 7].to_int()
  if ow < 1 || ow > 8 || rw < 1 || rw > 8 {
    raise PlistError("invalid bplist00 offset/reference width")
  }
  let count = bp_bounded_int(
    bp_read_uint(data, t + 8, 8, data.length()),
    limits.max_objects,
    "object count",
  )
  if count == 0 {
    raise PlistError("empty bplist00 object table")
  }
  let root = bp_bounded_int(
    bp_read_uint(data, t + 16, 8, data.length()),
    count - 1,
    "root object id",
  )
  let table = bp_bounded_int(
    bp_read_uint(data, t + 24, 8, data.length()),
    t,
    "offset table position",
  )
  if table < 9 || count > (t - table) / ow || table + count * ow != t {
    raise PlistError("invalid bplist00 offset table size")
  }
  for i = 0; i < count; i = i + 1 {
    let off = bp_bounded_int(
      bp_read_uint(data, table + i * ow, ow, t),
      table - 1,
      "object offset",
    )
    if off < 8 {
      raise PlistError("bplist00 object offset overlaps header")
    }
  }
  {
    object_count: count,
    root_id: root,
    offset_table: table,
    offset_width: ow,
    reference_width: rw,
  }
}

///|
fn bp_length(
  data : Bytes,
  pos : Int32,
  nibble : Int32,
  end : Int32,
  limits : PlistLimits,
) -> (Int32, Int32) raise PlistError {
  if nibble < 15 {
    return (nibble, pos)
  }
  if pos >= end || data[pos].to_int() >> 4 != 1 {
    raise PlistError("bplist00 extended length requires integer marker")
  }
  let power = data[pos].to_int() & 15
  if power > 3 {
    raise PlistError("bplist00 extended length width too large")
  }
  let width = 1 << power
  let count = bp_bounded_int(
    bp_read_uint(data, pos + 1, width, end),
    limits.max_bytes,
    "object length",
  )
  (count, pos + 1 + width)
}

///|
fn bp_text(
  data : Bytes,
  pos : Int32,
  count : Int32,
  wide : Bool,
  end : Int32,
) -> String raise PlistError {
  let width = if wide { 2 } else { 1 }
  if pos > end || count > (end - pos) / width {
    raise PlistError("truncated bplist00 string")
  }
  let out = StringBuilder()
  let mut i = 0
  while i < count {
    let n = bp_read_uint(data, pos + i * width, width, end).to_int()
    if !wide && n > 127 {
      raise PlistError("non-ASCII byte in bplist00 ASCII string")
    }
    if n >= 0xD800 && n <= 0xDBFF {
      if i + 1 >= count {
        raise PlistError("unpaired UTF-16 high surrogate in bplist00")
      }
      let low = bp_read_uint(data, pos + (i + 1) * width, width, end).to_int()
      if low < 0xDC00 || low > 0xDFFF {
        raise PlistError("invalid UTF-16 surrogate pair in bplist00")
      }
      match (0x10000 + ((n - 0xD800) << 10) + low - 0xDC00).to_char() {
        Some(c) => out.write_char(c)
        None => raise PlistError("invalid Unicode scalar in bplist00")
      }
      i += 2
    } else {
      match n.to_char() {
        Some(c) => out.write_char(c)
        None => raise PlistError("unpaired UTF-16 low surrogate in bplist00")
      }
      i += 1
    }
  }
  out.to_string()
}

///|
fn bp_decode_scalar(
  data : Bytes,
  marker : Int32,
  pos : Int32,
  end : Int32,
  limits : PlistLimits,
) -> PlistValue raise PlistError {
  let kind = marker >> 4
  let low = marker & 15
  match kind {
    0 =>
      match low {
        8 => PBool(false)
        9 => PBool(true)
        _ => raise PlistError("unsupported bplist00 simple marker \{marker}")
      }
    1 => {
      if low > 4 {
        raise PlistError("bplist00 integer wider than 128 bits")
      }
      let width = 1 << low
      if width == 16 {
        if bp_read_uint(data, pos, 8, end) != 0UL {
          raise PlistError("bplist00 integer outside 64-bit range")
        }
        let n = bp_read_uint(data, pos + 8, 8, end)
        PInt(n.reinterpret_as_int64())
      } else {
        let n = bp_read_uint(data, pos, width, end)
        PInt(n.reinterpret_as_int64())
      }
    }
    2 =>
      if low == 2 {
        let f = Float::reinterpret_from_int(
          bp_read_uint(data, pos, 4, end).to_int(),
        ).to_double()
        PReal(f.to_string())
      } else if low == 3 {
        let d = bp_read_uint(data, pos, 8, end).reinterpret_as_double()
        PReal(d.to_string())
      } else {
        raise PlistError("bplist00 real must be 32 or 64 bits")
      }
    3 => {
      if low != 3 {
        raise PlistError("bplist00 date marker must be 0x33")
      }
      let d = bp_read_uint(data, pos, 8, end).reinterpret_as_double()
      PDate(format_plist_date(d))
    }
    4 | 5 | 6 => {
      let (count, start) = bp_length(data, pos, low, end, limits)
      if kind == 4 {
        if start > end || count > end - start {
          raise PlistError("truncated bplist00 data object")
        }
        let raw = Bytes::from_array(data[start:start + count].to_array()[:])
        PData(encode_base64(raw))
      } else {
        PString(bp_text(data, start, count, kind == 6, end))
      }
    }
    8 => {
      if low > 7 {
        raise PlistError("bplist00 UID wider than 64 bits")
      }
      let uid = bp_read_uint(data, pos, low + 1, end)
      PInt(uid.reinterpret_as_int64())
    }
    _ => raise PlistError("unsupported bplist00 object marker \{marker}")
  }
}

///|
/// Decodes an Apple Binary Property List (`bplist00`) into `PlistValue` with
/// bounded object/depth limits and cycle detection.
pub fn parse_binary_plist(
  data : Bytes,
  limits~ : PlistLimits = PlistLimits::default(),
) -> PlistValue raise PlistError {
  let info = inspect_binary_plist(data, limits~)
  let active = Array::make(info.object_count, false)
  let mut visits = 0
  fn decode(id : Int32, depth : Int32) -> PlistValue raise PlistError {
    if depth > limits.max_depth {
      raise PlistError("bplist00 nesting exceeds depth limit")
    }
    visits += 1
    if visits > limits.max_objects {
      raise PlistError("bplist00 expanded object count exceeds limit")
    }
    if id < 0 || id >= info.object_count {
      raise PlistError("bplist00 object reference out of range")
    }
    if active[id] {
      raise PlistError("cyclic bplist00 object graph detected")
    }
    let pos = bp_read_uint(
      data,
      info.offset_table + id * info.offset_width,
      info.offset_width,
      data.length() - 32,
    ).to_int()
    let marker = data[pos].to_int()
    let kind = marker >> 4
    if kind != 10 && kind != 13 {
      return bp_decode_scalar(data, marker, pos + 1, info.offset_table, limits)
    }
    active[id] = true
    let (count, start) = bp_length(
      data,
      pos + 1,
      marker & 15,
      info.offset_table,
      limits,
    )
    if count > limits.max_items {
      raise PlistError("bplist00 container item count exceeds limit")
    }
    let groups = if kind == 13 { 2 } else { 1 }
    if count > (info.offset_table - start) / info.reference_width / groups {
      raise PlistError("truncated bplist00 container references")
    }
    fn reference(index : Int32) -> Int32 raise PlistError {
      bp_bounded_int(
        bp_read_uint(
          data,
          start + index * info.reference_width,
          info.reference_width,
          info.offset_table,
        ),
        info.object_count - 1,
        "container reference",
      )
    }
    let result = if kind == 10 {
      let values : Array[PlistValue] = []
      for i = 0; i < count; i = i + 1 {
        values.push(decode(reference(i), depth + 1))
      }
      PArray(values)
    } else {
      let map : Map[String, PlistValue] = Map([])
      for i = 0; i < count; i = i + 1 {
        let key = match decode(reference(i), depth + 1) {
          PString(k) => k
          _ => raise PlistError("bplist00 dictionary key is not a string")
        }
        if map.contains(key) {
          raise PlistError("duplicate bplist00 dictionary key '\{key}'")
        }
        map[key] = decode(reference(count + i), depth + 1)
      }
      PDict(map)
    }
    active[id] = false
    result
  }
  decode(info.root_id, 0)
}

///|
fn bp_uint_width(n : UInt64) -> Int32 {
  if n <= 255UL {
    1
  } else if n <= 65535UL {
    2
  } else if n <= 4294967295UL {
    4
  } else {
    8
  }
}

///|
fn bp_write_uint(out : @buffer.Buffer, n : UInt64, width : Int32) -> Unit {
  for i = width - 1; i >= 0; i = i - 1 {
    out.write_byte((n >> (i * 8)).to_byte())
  }
}

///|
fn bp_width_power(width : Int32) -> Int32 {
  match width {
    1 => 0
    2 => 1
    4 => 2
    _ => 3
  }
}

///|
fn bp_write_length(out : @buffer.Buffer, kind : Int32, n : Int32) -> Unit {
  if n < 15 {
    out.write_byte((kind | n).to_byte())
  } else {
    out.write_byte((kind | 15).to_byte())
    let width = bp_uint_width(n.to_uint64())
    out.write_byte((0x10 | bp_width_power(width)).to_byte())
    bp_write_uint(out, n.to_uint64(), width)
  }
}

///|
fn parse_double_str(raw : String) -> Double raise PlistError {
  let s = raw.trim().to_owned()
  @string.parse_double(s[:]) catch {
    _ => raise PlistError("invalid plist <real> value '\{s}'")
  }
}

///|
fn bp_encode_scalar(
  out : @buffer.Buffer,
  value : PlistValue,
  limits : PlistLimits,
) -> Unit raise PlistError {
  match value {
    PBool(b) => out.write_byte(if b { b'\x09' } else { b'\x08' })
    PInt(n) => {
      let width = if n < 0L {
        8
      } else {
        bp_uint_width(n.reinterpret_as_uint64())
      }
      out.write_byte((0x10 | bp_width_power(width)).to_byte())
      bp_write_uint(out, n.reinterpret_as_uint64(), width)
    }
    PReal(s) => {
      let d = parse_double_str(s)
      out.write_byte(b'\x23')
      out.write_double_be(d)
    }
    PDate(s) => {
      let secs = parse_plist_date(s)
      out.write_byte(b'\x33')
      out.write_double_be(secs)
    }
    PData(b64) => {
      let raw = decode_base64(b64, limits~)
      bp_write_length(out, 0x40, raw.length())
      out.write_bytesview(raw[:])
    }
    PString(text) => {
      let ascii = text.all(c => c.to_int() < 128)
      bp_write_length(out, if ascii { 0x50 } else { 0x60 }, text.length())
      if ascii {
        for c in text {
          out.write_byte(c.to_int().to_byte())
        }
      } else {
        out.write_string_utf16be(text[:])
      }
    }
    PArray(_) | PDict(_) =>
      raise PlistError("container requires binary object table")
  }
}

///|
/// Encodes `PlistValue` as a deterministic Apple Binary Property List (`bplist00`).
pub fn encode_binary_plist(
  value : PlistValue,
  limits~ : PlistLimits = PlistLimits::default(),
) -> Bytes raise PlistError {
  limits.check()
  let objects : Array[(PlistValue, Array[Int32])] = []
  fn flatten(v : PlistValue, depth : Int32) -> Int32 raise PlistError {
    if depth > limits.max_depth {
      raise PlistError("plist nesting exceeds depth limit")
    }
    if objects.length() >= limits.max_objects {
      raise PlistError("bplist00 writer object count exceeds limit")
    }
    let id = objects.length()
    let refs : Array[Int32] = []
    objects.push((v, refs))
    match v {
      PArray(items) => {
        if items.length() > limits.max_items {
          raise PlistError("plist array exceeds item limit")
        }
        for item in items {
          refs.push(flatten(item, depth + 1))
        }
      }
      PDict(map) => {
        if map.length() > limits.max_items {
          raise PlistError("plist dict exceeds item limit")
        }
        let keys : Array[String] = map.keys().collect()
        keys.sort()
        for k in keys {
          refs.push(flatten(PString(k), depth + 1))
        }
        for k in keys {
          if map.get(k) is Some(entry_val) {
            refs.push(flatten(entry_val, depth + 1))
          }
        }
      }
      _ => ()
    }
    id
  }
  let root = flatten(value, 0)
  let rw = bp_uint_width(objects.length().to_uint64())
  let offsets : Array[Int32] = []
  let out = @buffer.Buffer()
  out.write_bytesview(b"bplist00"[:])
  for pair in objects {
    let (v, refs) = pair
    offsets.push(out.length())
    match v {
      PArray(items) => {
        bp_write_length(out, 0xA0, items.length())
        for id in refs {
          bp_write_uint(out, id.to_uint64(), rw)
        }
      }
      PDict(map) => {
        bp_write_length(out, 0xD0, map.length())
        for id in refs {
          bp_write_uint(out, id.to_uint64(), rw)
        }
      }
      _ => bp_encode_scalar(out, v, limits)
    }
    if out.length() > limits.max_bytes {
      raise PlistError("encoded bplist00 exceeds byte limit")
    }
  }
  let table = out.length()
  let ow = bp_uint_width(table.to_uint64())
  if offsets.length() > (limits.max_bytes - table - 32) / ow {
    raise PlistError("encoded bplist00 trailer exceeds byte limit")
  }
  for off in offsets {
    bp_write_uint(out, off.to_uint64(), ow)
  }
  for _ in 0..<6 {
    out.write_byte(b'\x00')
  }
  out.write_byte(ow.to_byte())
  out.write_byte(rw.to_byte())
  bp_write_uint(out, objects.length().to_uint64(), 8)
  bp_write_uint(out, root.to_uint64(), 8)
  bp_write_uint(out, table.to_uint64(), 8)
  if out.length() > limits.max_bytes {
    raise PlistError("encoded bplist00 exceeds byte limit")
  }
  out.to_bytes()
}

///|
fn decode_xml_bytes(data : Bytes) -> String raise PlistError {
  let n = data.length()
  let be = n >= 2 && data[0] == b'\xFE' && data[1] == b'\xFF'
  let le = n >= 2 && data[0] == b'\xFF' && data[1] == b'\xFE'
  let guessed_be = n >= 4 &&
    data[0] == b'\x00' &&
    data[1] == b'<' &&
    data[2] == b'\x00' &&
    data[3] != b'\x00'
  let guessed_le = n >= 4 &&
    data[0] == b'<' &&
    data[1] == b'\x00' &&
    data[2] != b'\x00' &&
    data[3] == b'\x00'
  if be || le || guessed_be || guessed_le {
    let start = if be || le { 2 } else { 0 }
    if (n - start) % 2 != 0 {
      raise PlistError("odd UTF-16 XML plist byte length")
    }
    if be || guessed_be {
      return bp_text(data, start, (n - start) / 2, true, n)
    }
    let out = @buffer.Buffer()
    for i = start; i < n; i = i + 2 {
      out.write_byte(data[i + 1])
      out.write_byte(data[i])
    }
    return bp_text(out.to_bytes(), 0, (n - start) / 2, true, n - start)
  }
  @utf8.decode(data[:]) catch {
    _ => raise PlistError("XML plist must be valid UTF-8 or UTF-16")
  }
}

///|
/// Auto-detects `bplist00` binary vs UTF-8/UTF-16 XML property list bytes and parses into `PlistValue`.
pub fn parse_plist_bytes(
  data : Bytes,
  limits~ : PlistLimits = PlistLimits::default(),
) -> PlistValue raise PlistError {
  limits.check()
  if data.length() > limits.max_bytes {
    raise PlistError("plist input exceeds byte limit")
  }
  match detect_plist_format(data) {
    Binary => parse_binary_plist(data, limits~)
    Xml => parse_plist(decode_xml_bytes(data))
  }
}

///|
/// Auto-detects binary vs XML plist bytes and asserts the root is a `<dict>`.
pub fn parse_plist_dict_bytes(
  data : Bytes,
  limits~ : PlistLimits = PlistLimits::default(),
) -> Map[String, PlistValue] raise PlistError {
  match parse_plist_bytes(data, limits~) {
    PDict(m) => m
    _ => raise PlistError("Expected top-level <dict> in plist")
  }
}
