///|
/// `HOLTHBC1` single-file 16 KiB page-aligned executable trailer codec.
/// 100% byte-for-byte parity with Holt's `Assembler/trailer.mbt`.

///|
pub let holt_trailer_footer_size : Int32 = 48

///|
pub let holt_trailer_version : UInt64 = 1UL

///|
pub let holt_hbc_page_size : Int32 = 16384

///|
/// Structured algebraic error variants for `HOLTHBC1` single-file trailer inspection.
#derive(Eq, Debug)
pub(all) suberror TrailerError {
  InvalidSize(actual~ : Int32)
  InvalidMagic
  UnsupportedVersion(version~ : UInt64)
  SliceOutOfBounds(section~ : String)
  OverlappingSlices
  UnalignedHbc(offset~ : UInt64)
}

///|
pub impl Show for TrailerError with fn output(self, logger) {
  match self {
    InvalidSize(actual~) =>
      logger.write_string(
        "TrailerError: trailer footer must be 48 bytes (got \{actual})",
      )
    InvalidMagic => logger.write_string("TrailerError: missing HOLTHBC1 magic")
    UnsupportedVersion(version~) =>
      logger.write_string(
        "TrailerError: unsupported HOLTHBC1 version: \{version}",
      )
    SliceOutOfBounds(section~) =>
      logger.write_string("TrailerError: \{section} slice out of bounds")
    OverlappingSlices =>
      logger.write_string("TrailerError: manifest and hbc slices overlap")
    UnalignedHbc(offset~) =>
      logger.write_string(
        "TrailerError: hbc offset \{offset} is not 16 KiB page-aligned",
      )
  }
}

///|
#derive(Eq, Debug)
pub(all) struct TrailerFooter {
  version : UInt64
  manifest_offset : UInt64
  manifest_size : UInt64
  hbc_offset : UInt64
  hbc_size : UInt64
}

///|
fn write_bytes(buf : Array[Byte], src : Bytes) -> Unit {
  for b in src {
    buf.push(b)
  }
}

///|
fn write_u64_le(buf : Array[Byte], v : UInt64) -> Unit {
  for i = 0; i < 8; i = i + 1 {
    buf.push(((v >> (i * 8)) & 0xFFUL).to_byte())
  }
}

///|
fn align_up(n : Int64, align : Int64) -> Int64 {
  let rem = n % align
  if rem == 0L {
    n
  } else {
    n + (align - rem)
  }
}

///|
/// Pack `runner + manifest_json + 16KB-aligned hbc + 48B HOLTHBC1 footer` in memory.
pub fn pack_trailer_bytes(
  runner~ : Bytes,
  manifest_json~ : Bytes,
  hbc~ : Bytes,
) -> Bytes {
  let buf : Array[Byte] = []
  write_bytes(buf, runner)
  let man_off = buf.length()
  write_bytes(buf, manifest_json)
  let hbc_off : UInt64 = if hbc.length() > 0 {
    let aligned = align_up(
      buf.length().to_int64(),
      holt_hbc_page_size.to_int64(),
    )
    while buf.length().to_int64() < aligned {
      buf.push(b'\x00')
    }
    aligned.reinterpret_as_uint64()
  } else {
    buf.length().to_uint64()
  }
  write_bytes(buf, hbc)
  // 48-byte LE footer
  write_bytes(buf, b"HOLTHBC1")
  write_u64_le(buf, holt_trailer_version)
  write_u64_le(buf, man_off.to_uint64())
  write_u64_le(buf, manifest_json.length().to_uint64())
  write_u64_le(buf, hbc_off)
  write_u64_le(buf, hbc.length().to_uint64())
  Bytes::from_array(buf)
}

///|
fn parse_trailer_footer_view(
  footer : BytesView,
  total_file_size : UInt64,
  require_page_aligned~ : Bool = true,
) -> TrailerFooter raise TrailerError {
  if footer.length() != holt_trailer_footer_size {
    raise InvalidSize(actual=footer.length())
  }
  let (version, manifest_offset, manifest_size, hbc_offset, hbc_size) = match
    footer {
    [.. b"HOLTHBC1", u64le(v), u64le(moff), u64le(msz), u64le(hoff), u64le(hsz)] =>
      (v, moff, msz, hoff, hsz)
    _ => raise InvalidMagic
  }
  if version != holt_trailer_version {
    raise UnsupportedVersion(version~)
  }
  if total_file_size < holt_trailer_footer_size.to_uint64() {
    raise InvalidSize(actual=total_file_size.to_int())
  }
  let body_end = total_file_size - holt_trailer_footer_size.to_uint64()
  if manifest_offset > body_end || manifest_size > body_end - manifest_offset {
    raise SliceOutOfBounds(section="manifest")
  }
  if hbc_offset > body_end || hbc_size > body_end - hbc_offset {
    raise SliceOutOfBounds(section="hbc")
  }
  if manifest_size > 0UL && hbc_size > 0UL {
    let man_end = manifest_offset + manifest_size
    let hbc_end = hbc_offset + hbc_size
    if manifest_offset < hbc_end && hbc_offset < man_end {
      raise OverlappingSlices
    }
  }
  if require_page_aligned &&
    hbc_size > 0UL &&
    hbc_offset % holt_hbc_page_size.to_uint64() != 0UL {
    raise UnalignedHbc(offset=hbc_offset)
  }
  { version, manifest_offset, manifest_size, hbc_offset, hbc_size, }
}

///|
/// Inspect a complete packed buffer and return `(footer, manifest_bytes, hbc_bytes)`.
pub fn inspect_trailer_bytes(
  data : Bytes,
  require_page_aligned~ : Bool = true,
) -> (TrailerFooter, Bytes, Bytes) raise TrailerError {
  if data.length() < holt_trailer_footer_size {
    raise InvalidSize(actual=data.length())
  }
  let f = parse_trailer_footer_view(
    data[data.length() - holt_trailer_footer_size:],
    data.length().to_uint64(),
    require_page_aligned~,
  )
  let m_start = f.manifest_offset.to_int()
  let m_end = m_start + f.manifest_size.to_int()
  let h_start = f.hbc_offset.to_int()
  let h_end = h_start + f.hbc_size.to_int()
  (f, data[m_start:m_end].to_owned(), data[h_start:h_end].to_owned())
}

///|
/// Pack `runner_path` + `manifest_json` + `hbc_path` into `out_path` with a 16 KiB-aligned `HOLTHBC1` trailer.
pub fn pack_trailer_file(
  runner_path~ : String,
  manifest_json~ : String,
  hbc_path~ : String,
  out_path~ : String,
) -> TrailerFooter raise HoltError {
  let runner = @CoreFfi.fs_read_bytes(runner_path) catch {
    err => raise HoltError("read runner '\{runner_path}': \{err}")
  }
  let hbc = @CoreFfi.fs_read_bytes(hbc_path) catch {
    err => raise HoltError("read hbc '\{hbc_path}': \{err}")
  }
  let man_bytes = @utf8.encode(manifest_json)
  let packed = pack_trailer_bytes(runner~, manifest_json=man_bytes, hbc~)
  let (footer, _, _) = inspect_trailer_bytes(packed, require_page_aligned=true) catch {
    err => raise HoltError("verify packed trailer: \{err}")
  }
  let out_parent = parent_dir(out_path)
  if !out_parent.is_empty() {
    @CoreFfi.fs_mkdir_all(out_parent) catch {
      err => raise HoltError("mkdir '\{out_parent}': \{err}")
    }
  }
  @CoreFfi.fs_write_bytes(out_path, packed) catch {
    err => raise HoltError("write trailer output '\{out_path}': \{err}")
  }
  @CoreFfi.fs_chmod(out_path, 493) catch {
    err => raise HoltError("chmod '\{out_path}': \{err}")
  }
  footer
}

///|
/// Read and validate the `HOLTHBC1` trailer from a file on disk.
pub fn inspect_trailer_file(
  path : String,
  require_page_aligned~ : Bool = true,
) -> TrailerFooter raise HoltError {
  let data = @CoreFfi.fs_read_bytes(path) catch {
    err => raise HoltError("read trailer file '\{path}': \{err}")
  }
  let (footer, _, _) = inspect_trailer_bytes(data, require_page_aligned~) catch {
    err => raise HoltError("inspect trailer '\{path}': \{err}")
  }
  footer
}
