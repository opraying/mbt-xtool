///|
/// Unified cross-platform artifact and configuration inspector (`mx inspect`).
/// Inspects `.app` bundles, `.apk`/`.aab`/`.msix`/`.zip`/`.deb`/`.tar.gz` packages,
/// XML and binary `bplist00` property lists, `.desktop` files, XML manifests, and
/// native ELF / Mach-O / PE executables.

///|
/// Structured inspection summary returned by `inspect_artifact`.
#derive(Eq, Debug)
pub(all) struct InspectReport {
  path : String
  kind : String
  ok : Bool
  fields : Array[(String, String)]
  warnings : Array[String]
}

///|
/// Renders `InspectReport` in human-readable terminal format.
pub fn InspectReport::to_text(self : InspectReport) -> String {
  let sb = StringBuilder()
  let status = if self.ok { "ok" } else { "error" }
  sb.write_string("mx inspect [\{self.kind}] (\{status}): \{self.path}\n")
  for pair in self.fields {
    sb.write_string("  \{pair.0}: \{pair.1}\n")
  }
  for w in self.warnings {
    sb.write_string("  [WARN] \{w}\n")
  }
  sb.to_string()
}

///|
/// Serializes `InspectReport` as indented JSON.
pub fn InspectReport::to_json(self : InspectReport) -> String {
  let field_obj : Map[String, Json] = Map([])
  for pair in self.fields {
    field_obj[pair.0] = Json::string(pair.1)
  }
  let warns : Array[Json] = []
  for w in self.warnings {
    warns.push(Json::string(w))
  }
  Json::object({
    "path": Json::string(self.path),
    "kind": Json::string(self.kind),
    "ok": Json::boolean(self.ok),
    "fields": Json::object(field_obj),
    "warnings": Json::array(warns),
  }).stringify(indent=2)
}

///|
fn trim_trailing_slash(p : String) -> String {
  let mut s = p.trim().to_owned()
  while s.length() > 1 && (s.has_suffix("/") || s.has_suffix("\\")) {
    s = s.clamped_view(start=0, end=s.length() - 1).to_owned()
  }
  s
}

///|

///|
fn read_u16_le_inspect(data : Bytes, off : Int32) -> Int32 {
  data[off].to_int() | (data[off + 1].to_int() << 8)
}

///|
fn read_u32_le_inspect(data : Bytes, off : Int32) -> Int32 {
  data[off].to_int() |
  (data[off + 1].to_int() << 8) |
  (data[off + 2].to_int() << 16) |
  (data[off + 3].to_int() << 24)
}

///|
fn read_u16_be_inspect(data : Bytes, off : Int32) -> Int32 {
  if off < 0 || off > data.length() - 2 {
    return -1
  }
  (data[off].to_int() << 8) | data[off + 1].to_int()
}

///|
fn read_u32_be_inspect(data : Bytes, off : Int32) -> Int64 {
  if off < 0 || off > data.length() - 4 {
    return -1L
  }
  (data[off].to_int().to_int64() << 24) |
  (data[off + 1].to_int().to_int64() << 16) |
  (data[off + 2].to_int().to_int64() << 8) |
  data[off + 3].to_int().to_int64()
}

///|
fn read_u64_be_inspect(data : Bytes, off : Int32) -> Int64 {
  if off < 0 || off > data.length() - 8 {
    return -1L
  }
  let mut acc = 0L
  for i = 0; i < 8; i = i + 1 {
    acc = (acc << 8) | data[off + i].to_int().to_int64()
  }
  acc
}

///|
fn is_pe_bytes(data : Bytes) -> Bool {
  if data.length() < 0x80 || data[0] != b'M' || data[1] != b'Z' {
    return false
  }
  let lfanew = read_u32_le_inspect(data, 60)
  lfanew >= 64 &&
  lfanew <= data.length() - 24 &&
  data[lfanew] == b'P' &&
  data[lfanew + 1] == b'E' &&
  data[lfanew + 2] == b'\x00' &&
  data[lfanew + 3] == b'\x00'
}

///|
fn extract_ascii_text(data : Bytes, start : Int32, end : Int32) -> String {
  let sb = StringBuilder()
  let lo = if start < 0 { 0 } else { start }
  let hi = if end < data.length() { end } else { data.length() }
  for i = lo; i < hi; i = i + 1 {
    let b = data[i].to_int()
    if (b >= 32 && b <= 126) || b == 10 || b == 13 || b == 9 {
      sb.write_char(Int32::unsafe_to_char(b))
    }
  }
  sb.to_string()
}

///|
fn parse_manifest_file_names(xml_text : String) -> Array[String] {
  let out : Array[String] = []
  let marker = "<file name=\""
  let mlen = marker.length()
  let n = xml_text.length()
  let mut i = 0
  while i + mlen <= n {
    if xml_text.clamped_view(start=i, end=i + mlen).to_owned() == marker {
      let val_start = i + mlen
      let mut j = val_start
      while j < n && xml_text[j].to_int() != '"'.to_int() {
        j += 1
      }
      if j > val_start && j < n {
        out.push(xml_text.clamped_view(start=val_start, end=j).to_owned())
      }
      i = j + 1
    } else {
      i += 1
    }
  }
  out
}

///|
fn inspect_pe_bytes(path : String, raw : Bytes) -> InspectReport {
  let n = raw.length()
  let lfanew = read_u32_le_inspect(raw, 60)
  if lfanew < 64 || lfanew > n - 24 {
    return {
      path,
      kind: "pe",
      ok: false,
      fields: [],
      warnings: ["Invalid PE header offset"],
    }
  }
  let coff = lfanew + 4
  let machine = read_u16_le_inspect(raw, coff)
  let num_sec = read_u16_le_inspect(raw, coff + 2)
  let opt_size = read_u16_le_inspect(raw, coff + 16)
  let opt = coff + 20
  let machine_name = match machine {
    0x8664 => "x86_64"
    0xaa64 => "arm64"
    0x014c => "x86"
    _ => "0x\{machine}"
  }
  let opt_magic = if opt_size >= 2 && opt <= n - 2 {
    read_u16_le_inspect(raw, opt)
  } else {
    0
  }
  let subsys = if opt_size >= 70 && opt <= n - 70 {
    read_u16_le_inspect(raw, opt + 68)
  } else {
    0
  }
  let subsys_name = match subsys {
    2 => "WINDOWS_GUI"
    3 => "WINDOWS_CUI"
    _ => "subsystem(\{subsys})"
  }
  let rsrc_dd_rel = if opt_magic == 0x020b {
    112 + 16
  } else if opt_magic == 0x010b {
    96 + 16
  } else {
    -1
  }
  let rsrc_rva = if rsrc_dd_rel >= 0 &&
    opt_size >= rsrc_dd_rel + 8 &&
    opt <= n - rsrc_dd_rel - 8 {
    read_u32_le_inspect(raw, opt + rsrc_dd_rel)
  } else {
    0
  }
  let mut rsrc_ptr = 0
  let mut rsrc_len = 0
  if opt_size >= 0 && opt <= n - opt_size {
    let sec_off = opt + opt_size
    for s = 0; s < num_sec; s = s + 1 {
      let so64 = sec_off.to_int64() + s.to_int64() * 40L
      if so64 > n.to_int64() - 40L {
        break
      }
      let so = so64.to_int()
      let name = extract_ascii_text(raw, so, so + 8)
      let vsize = read_u32_le_inspect(raw, so + 8)
      let va = read_u32_le_inspect(raw, so + 12)
      let rsz = read_u32_le_inspect(raw, so + 16)
      let rptr = read_u32_le_inspect(raw, so + 20)
      let rva_matches = rsrc_rva > 0 &&
        va >= 0 &&
        rsrc_rva >= va &&
        (
          rsrc_rva == va ||
          (vsize > 0 && rsrc_rva.to_int64() - va.to_int64() < vsize.to_int64())
        )
      if rva_matches || name.has_prefix(".rsrc") {
        let delta64 = if rva_matches {
          rsrc_rva.to_int64() - va.to_int64()
        } else {
          0L
        }
        let start64 = rptr.to_int64() + delta64
        if rptr >= 0 && start64 >= 0L && start64 < n.to_int64() {
          rsrc_ptr = start64.to_int()
          let max_avail = n - rsrc_ptr
          rsrc_len = if rsz > 0 && rsz < max_avail { rsz } else { max_avail }
        }
        break
      }
    }
  }
  let fields : Array[(String, String)] = [
    ("machine", machine_name),
    ("sections", "\{num_sec}"),
    ("subsystem", subsys_name),
  ]
  let warnings : Array[String] = []
  if rsrc_ptr > 0 && rsrc_len > 0 && rsrc_ptr <= n - rsrc_len {
    let rsrc_txt = extract_ascii_text(raw, rsrc_ptr, rsrc_ptr + rsrc_len)
    let has_manifest = rsrc_txt.contains("<assembly")
    fields.push(("rt_manifest", if has_manifest { "present" } else { "none" }))
    if has_manifest {
      let file_names = parse_manifest_file_names(rsrc_txt)
      fields.push(("winrt_manifest_files", "\{file_names.length()}"))
      let mut has_rt = false
      let mut has_xaml = false
      for fname in file_names {
        let low = fname.to_lower()
        if low == "microsoft.windowsappruntime.dll" ||
          low.has_suffix("\\microsoft.windowsappruntime.dll") {
          has_rt = true
        }
        if low == "microsoft.ui.xaml.dll" ||
          low.has_suffix("\\microsoft.ui.xaml.dll") {
          has_xaml = true
        }
      }
      if has_rt && !has_xaml {
        warnings.push(
          "Embedded WinRT RT_MANIFEST references Microsoft.WindowsAppRuntime.dll but omits Microsoft.UI.Xaml.dll (causes REGDB_E_CLASSNOTREG 0x80040154 on launch)",
        )
      }
    }
  } else {
    fields.push(("rt_manifest", "none"))
  }
  { path, kind: "pe", ok: true, fields, warnings, }
}

///|
fn zip_range_slice(
  raw : Bytes,
  range : @zip.ReadRange,
) -> BytesView raise XtoolError {
  let len = range.length()
  let off_u = range.offset()
  let total_u = raw.length().to_uint64()
  if len < 0 || off_u > total_u || len.to_uint64() > total_u - off_u {
    raise XtoolError("zip read range out of bounds")
  }
  let offset = off_u.to_int()
  raw[offset:offset + len]
}

///|
fn drive_zip_directory(
  raw : Bytes,
  kind : String,
  path : String,
) -> @zip.Directory raise XtoolError {
  let reader = @zip.DirectoryReader(
    raw.length().to_uint64(),
    limits=@zip.DirectoryLimits(
      max_directory_bytes=64UL * 1024UL * 1024UL,
      max_entries=200000UL,
    ),
  )
  for input = (b"" : BytesView) {
    let step = reader.advance(input) catch {
      err => raise XtoolError("read \{kind} directory '\{path}': \{err}")
    }
    match step {
      NeedRead(range) => continue zip_range_slice(raw, range)
      Done(dir) => break dir
    }
  }
}

///|
fn read_zip_entry_bytes(
  raw : Bytes,
  directory : @zip.Directory,
  idx : Int32,
  entry_name : String,
) -> Bytes raise XtoolError {
  let reader = directory.open_entry(
    idx,
    limits=@zip.EntryReadLimits(max_output_bytes=256UL * 1024UL * 1024UL),
  ) catch {
    err => raise XtoolError("open zip entry '\{entry_name}': \{err}")
  }
  let buf = FixedArray::make(65536, b'\x00')
  let out = buf.mut_view(start=0, end=65536)
  let decoded = @buffer.Buffer()
  for input = (b"" : BytesView) {
    let step = reader.step(input, out) catch {
      err => raise XtoolError("decompress zip entry '\{entry_name}': \{err}")
    }
    let produced = reader.last_produced()
    if produced > 0 {
      decoded.write_bytesview(Bytes::from_array(out[:produced]))
    }
    match step {
      NeedRead(range) => continue zip_range_slice(raw, range)
      NeedMoreOutput => continue b""
      Done => break decoded.to_bytes()
    }
  }
}

///|
fn inspect_zip_archive(
  path : String,
  kind : String,
) -> InspectReport raise XtoolError {
  let raw = @CoreFfi.fs_read_bytes(path) catch {
    err => raise XtoolError("read \{kind} '\{path}': \{err}")
  }
  let directory = drive_zip_directory(raw, kind, path)
  let entries = directory.entries()
  let mut file_count = 0
  let mut has_winrt_dll = false
  let mut has_resources_pri = false
  let mut has_appx_manifest = false
  let mut app_exe_idx = -1
  let mut app_exe_rel = ""
  for idx = 0; idx < entries.length(); idx = idx + 1 {
    let entry = entries[idx]
    let rel = entry.name().replace_all(old="\\", new="/")
    if entry.is_directory() || rel.has_suffix("/") || rel.is_empty() {
      continue
    }
    file_count += 1
    let low = rel.to_lower()
    if low == "microsoft.windowsappruntime.dll" ||
      low.has_suffix("/microsoft.windowsappruntime.dll") {
      has_winrt_dll = true
    }
    if low == "resources.pri" || low.has_suffix("/resources.pri") {
      has_resources_pri = true
    }
    if low == "appxmanifest.xml" {
      has_appx_manifest = true
    }
    let base = match low.rev_find("/") {
      Some(i) => low.clamped_view(start=i + 1, end=low.length()).to_owned()
      None => low
    }
    if base.has_suffix(".exe") &&
      base != "deploymentagent.exe" &&
      base != "restartagent.exe" &&
      app_exe_idx < 0 {
      app_exe_idx = idx
      app_exe_rel = rel
    }
  }
  let fields : Array[(String, String)] = [("file_count", "\{file_count}")]
  let warnings : Array[String] = []
  if !app_exe_rel.is_empty() {
    fields.push(("executable", app_exe_rel))
  }
  if has_appx_manifest {
    fields.push(("appx_manifest", "present"))
  }
  if has_winrt_dll {
    fields.push(("winappsdk_runtime", "self-contained"))
    fields.push(
      ("resources_pri", if has_resources_pri { "present" } else { "missing" }),
    )
    if !has_resources_pri {
      warnings.push(
        "WinAppSDK self-contained archive has Microsoft.WindowsAppRuntime.dll without resources.pri",
      )
    }
  }
  if app_exe_idx >= 0 {
    let exe_bytes = read_zip_entry_bytes(
      raw, directory, app_exe_idx, app_exe_rel,
    )
    if is_pe_bytes(exe_bytes) {
      let pe = inspect_pe_bytes(app_exe_rel, exe_bytes)
      for kv in pe.fields {
        fields.push(("pe_\{kv.0}", kv.1))
      }
      for w in pe.warnings {
        warnings.push(w)
      }
    }
  }
  { path, kind, ok: file_count > 0, fields, warnings, }
}

///|
fn parse_ar_decimal(data : Bytes, start : Int32, end : Int32) -> Int64 {
  let s = extract_ascii_text(data, start, end).trim().to_owned()
  if s.is_empty() {
    return -1L
  }
  let mut acc = 0L
  for i = 0; i < s.length(); i = i + 1 {
    let ch = s[i].to_int()
    if ch < '0'.to_int() || ch > '9'.to_int() {
      return -1L
    }
    if acc > 1000000000000L {
      return -1L
    }
    acc = acc * 10L + (ch - '0'.to_int()).to_int64()
  }
  acc
}

///|
fn inspect_deb_archive(
  path : String,
  raw : Bytes,
) -> InspectReport raise XtoolError {
  if raw.length() < 8 || extract_ascii_text(raw, 0, 7) != "!<arch>" {
    raise XtoolError("Invalid .deb ar archive header: '\{path}'")
  }
  let members : Array[String] = []
  let total = raw.length().to_int64()
  let mut off = 8L
  while off <= total - 60L {
    let off_i = off.to_int()
    let raw_name = extract_ascii_text(raw, off_i, off_i + 16).trim().to_owned()
    let name = if raw_name.has_suffix("/") && raw_name.length() > 1 {
      raw_name.clamped_view(start=0, end=raw_name.length() - 1).to_owned()
    } else {
      raw_name
    }
    let size = parse_ar_decimal(raw, off_i + 48, off_i + 58)
    if size < 0L {
      break
    }
    if !name.is_empty() {
      members.push(name)
    }
    let padded = size + size % 2L
    if padded < 0L || padded > total - off - 60L {
      break
    }
    let next_off = off + 60L + padded
    if next_off <= off {
      break
    }
    off = next_off
  }
  let has_deb_bin = members.iter().any(fn(m) { m == "debian-binary" })
  let has_control = members.iter().any(fn(m) { m.has_prefix("control.tar") })
  let has_data = members.iter().any(fn(m) { m.has_prefix("data.tar") })
  let warnings : Array[String] = []
  if !has_deb_bin || !has_control || !has_data {
    warnings.push(
      "Incomplete .deb structure (expected debian-binary, control.tar.*, data.tar.*)",
    )
  }
  let fields : Array[(String, String)] = [
    ("ar_members", members.join(", ")),
    ("debian_binary", if has_deb_bin { "present" } else { "missing" }),
    ("control_archive", if has_control { "present" } else { "missing" }),
    ("data_archive", if has_data { "present" } else { "missing" }),
  ]
  {
    path,
    kind: "deb",
    ok: has_deb_bin && has_control && has_data,
    fields,
    warnings,
  }
}

///|
fn tar_is_zero_block(data : Bytes, off : Int32) -> Bool {
  for i = 0; i < 512; i = i + 1 {
    if data[off + i] != b'\x00' {
      return false
    }
  }
  true
}

///|
fn tar_read_cstr(data : Bytes, start : Int32, len : Int32) -> String {
  if start < 0 || len <= 0 || start >= data.length() {
    return ""
  }
  let avail = data.length() - start
  let hi = start + (if len < avail { len } else { avail })
  let mut end = start
  while end < hi && data[end] != b'\x00' {
    end = end + 1
  }
  if end <= start {
    ""
  } else {
    @utf8.decode_lossy(data[start:end])
  }
}

///|
fn tar_parse_octal(data : Bytes, start : Int32, len : Int32) -> Int64 {
  let hi = if start + len < data.length() { start + len } else { data.length() }
  let mut i = start
  while i < hi && (data[i] == b' ' || data[i] == b'\x00') {
    i = i + 1
  }
  let mut acc = 0L
  while i < hi {
    let b = data[i].to_int()
    if b == 0 || b == ' '.to_int() {
      break
    }
    if b < '0'.to_int() || b > '7'.to_int() {
      return -1L
    }
    acc = (acc << 3) | (b - '0'.to_int()).to_int64()
    i = i + 1
  }
  acc
}

///|
fn parse_pax_path(data : Bytes, start : Int32, size : Int32) -> String {
  if start < 0 || size <= 0 || start > data.length() - size {
    return ""
  }
  let limit = start + size
  let mut pos = start
  let mut path_val = ""
  while pos < limit {
    let mut sp = pos
    let mut rec_len = 0
    while sp < limit && data[sp] >= b'0' && data[sp] <= b'9' {
      rec_len = rec_len * 10 + (data[sp].to_int() - '0'.to_int())
      sp = sp + 1
      if rec_len > limit - pos {
        break
      }
    }
    if sp == pos || sp >= limit || data[sp] != b' ' || rec_len <= sp - pos + 1 {
      break
    }
    let rec_end = pos + rec_len
    if rec_end > limit {
      break
    }
    let kv_start = sp + 1
    let kv_end = if data[rec_end - 1] == b'\n' { rec_end - 1 } else { rec_end }
    if kv_end > kv_start {
      let kv = @utf8.decode_lossy(data[kv_start:kv_end])
      if kv.has_prefix("path=") {
        path_val = kv.clamped_view(start=5, end=kv.length()).to_owned()
      }
    }
    pos = rec_end
  }
  path_val
}

///|
fn inspect_targz_archive(path : String) -> InspectReport raise XtoolError {
  let raw = @CoreFfi.fs_read_bytes(path) catch {
    err => raise XtoolError("read archive '\{path}': \{err}")
  }
  let tar_bytes = @gzip.decompress(raw[:], max_output_bytes=512 * 1024 * 1024) catch {
    err => raise XtoolError("decompress archive '\{path}': \{err}")
  }
  let entries : Array[String] = []
  let bins : Array[String] = []
  let mut has_desktop = false
  let mut has_web_index = false
  let mut pending_long_name = ""
  let mut pending_pax_path = ""
  let total = tar_bytes.length().to_int64()
  let mut off = 0L
  while off <= total - 512L {
    let off_i = off.to_int()
    if tar_is_zero_block(tar_bytes, off_i) {
      break
    }
    let size64 = tar_parse_octal(tar_bytes, off_i + 124, 12)
    if size64 < 0L {
      break
    }
    let typeflag = tar_bytes[off_i + 156]
    let payload_off = off + 512L
    let padded = (size64 + 511L) / 512L * 512L
    if padded < 0L || padded > total - payload_off {
      // Truncated tar payload or huge header; advance safely out of loop.
      let next_off = payload_off + padded
      if next_off <= off || typeflag == b'L' || typeflag == b'x' {
        break
      }
      off = total
      continue
    }
    let next_off = payload_off + padded
    if next_off <= off {
      break
    }
    if typeflag == b'L' {
      if size64 > 0L &&
        size64 <= 16L * 1024L * 1024L &&
        size64 <= total - payload_off {
        pending_long_name = tar_read_cstr(
          tar_bytes,
          payload_off.to_int(),
          size64.to_int(),
        )
      }
      off = next_off
      continue
    }
    if typeflag == b'x' {
      if size64 > 0L &&
        size64 <= 16L * 1024L * 1024L &&
        size64 <= total - payload_off {
        let p = parse_pax_path(tar_bytes, payload_off.to_int(), size64.to_int())
        if !p.is_empty() {
          pending_pax_path = p
        }
      }
      off = next_off
      continue
    }
    if typeflag == b'g' {
      off = next_off
      continue
    }
    let line = if !pending_pax_path.is_empty() {
      let s = pending_pax_path
      pending_pax_path = ""
      pending_long_name = ""
      s
    } else if !pending_long_name.is_empty() {
      let s = pending_long_name
      pending_long_name = ""
      s
    } else {
      let name = tar_read_cstr(tar_bytes, off_i, 100)
      let prefix = tar_read_cstr(tar_bytes, off_i + 345, 155)
      if !prefix.is_empty() && !name.is_empty() {
        "\{prefix}/\{name}"
      } else {
        name
      }
    }
    if !line.is_empty() {
      entries.push(line)
      if line.has_suffix(".desktop") {
        has_desktop = true
      }
      if line == "index.html" || line == "./index.html" {
        has_web_index = true
      }
      if !line.has_suffix("/") &&
        (line.contains("/bin/") || line.has_prefix("bin/")) {
        bins.push(line)
      }
    }
    off = next_off
  }
  let fields : Array[(String, String)] = [
    ("entry_count", "\{entries.length()}"),
    ("has_desktop", if has_desktop { "true" } else { "false" }),
    ("has_web_index", if has_web_index { "true" } else { "false" }),
  ]
  if !bins.is_empty() {
    fields.push(("binaries", bins.join(", ")))
  }
  { path, kind: "targz", ok: entries.length() > 0, fields, warnings: [], }
}

///|
fn is_axml_bytes(data : Bytes) -> Bool {
  data.length() >= 8 &&
  data[0] == b'\x03' &&
  data[1] == b'\x00' &&
  data[2] == b'\x08' &&
  data[3] == b'\x00'
}

///|
fn plist_str_field(
  dict : Map[String, @Plist.PlistValue],
  key : String,
) -> String {
  match dict.get(key) {
    Some(PString(s)) => s
    Some(PInt(n)) => "\{n}"
    Some(PBool(b)) => if b { "true" } else { "false" }
    _ => ""
  }
}

///|
fn inspect_apple_bundle(path : String) -> InspectReport raise XtoolError {
  let mac_plist = join_path(path, "Contents/Info.plist")
  let ios_plist = join_path(path, "Info.plist")
  let is_macos = @CoreFfi.fs_is_file(mac_plist) catch { _ => false }
  let plist_path = if is_macos { mac_plist } else { ios_plist }
  if !(@CoreFfi.fs_is_file(plist_path) catch { _ => false }) {
    raise XtoolError("No Info.plist found inside bundle '\{path}'")
  }
  let raw = @CoreFfi.fs_read_bytes(plist_path) catch {
    err => raise XtoolError("read Info.plist '\{plist_path}': \{err}")
  }
  let fmt = match @Plist.detect_plist_format(raw) {
    Binary => "bplist00"
    Xml => "XML"
  }
  let dict = @Plist.parse_plist_dict_bytes(raw) catch {
    err => raise XtoolError("parse Info.plist '\{plist_path}': \{err}")
  }
  let fields : Array[(String, String)] = []
  let warnings : Array[String] = []
  fields.push(("layout", if is_macos { "macOS (.app)" } else { "iOS (.app)" }))
  fields.push(("plist_format", fmt))
  let bid = plist_str_field(dict, "CFBundleIdentifier")
  if !bid.is_empty() {
    fields.push(("bundle_id", bid))
  }
  let ver = plist_str_field(dict, "CFBundleShortVersionString")
  let build = plist_str_field(dict, "CFBundleVersion")
  if !ver.is_empty() {
    fields.push(
      ("version", if build.is_empty() { ver } else { "\{ver} (\{build})" }),
    )
  }
  let exec_name = plist_str_field(dict, "CFBundleExecutable")
  if !exec_name.is_empty() {
    fields.push(("executable", exec_name))
  } else {
    warnings.push("Info.plist is missing CFBundleExecutable")
  }
  let min_os = if is_macos {
    plist_str_field(dict, "LSMinimumSystemVersion")
  } else {
    plist_str_field(dict, "MinimumOSVersion")
  }
  if !min_os.is_empty() {
    fields.push(("min_os", min_os))
  }
  if !is_macos {
    if dict.contains("UIApplicationSceneManifest") {
      fields.push(("scene_manifest", "present"))
    } else {
      warnings.push("iOS Info.plist has no UIApplicationSceneManifest")
    }
  }
  if !exec_name.is_empty() {
    let bin_path = if is_macos {
      join_path(join_path(path, "Contents/MacOS"), exec_name)
    } else {
      join_path(path, exec_name)
    }
    if (@CoreFfi.fs_is_file(bin_path) catch { _ => false }) {
      match (Ok(@Sign.verify_apple(bin_path)) catch { _ => Err(()) }) {
        Ok(sig) => {
          if !sig.platform.is_empty() {
            fields.push(("macho_platform", sig.platform))
          }
          if !sig.minos.is_empty() {
            fields.push(("macho_minos", sig.minos))
          }
          fields.push(("signed", if sig.signed { "true" } else { "false" }))
          if !sig.identifier.is_empty() {
            fields.push(("signature_id", sig.identifier))
          }
        }
        Err(_) => ()
      }
    } else {
      warnings.push("Declared executable '\{bin_path}' does not exist")
    }
  }
  { path, kind: "apple-bundle", ok: true, fields, warnings, }
}

///|
fn read_apk_manifest_and_arsc(
  path : String,
) -> (Bytes, Bytes?, Array[String]) raise XtoolError {
  let raw = @CoreFfi.fs_read_bytes(path) catch {
    err => raise XtoolError("read APK '\{path}': \{err}")
  }
  let directory = drive_zip_directory(raw, "apk", path)
  let entries = directory.entries()
  let mut manifest_idx = -1
  let mut arsc_idx = -1
  let abis : Array[String] = []
  for idx = 0; idx < entries.length(); idx = idx + 1 {
    let entry = entries[idx]
    if entry.is_directory() {
      continue
    }
    let rel = entry.name().replace_all(old="\\", new="/")
    if rel == "AndroidManifest.xml" {
      manifest_idx = idx
    } else if rel == "resources.arsc" {
      arsc_idx = idx
    } else if rel.has_prefix("lib/") {
      let rest = rel.clamped_view(start=4, end=rel.length()).to_owned()
      if rest.find("/") is Some(slash) && slash > 0 {
        let abi = rest.clamped_view(start=0, end=slash).to_owned()
        if !abis.contains(abi) {
          abis.push(abi)
        }
      }
    }
  }
  abis.sort()
  let axml_bytes = if manifest_idx >= 0 {
    read_zip_entry_bytes(raw, directory, manifest_idx, "AndroidManifest.xml")
  } else {
    b""
  }
  let arsc_bytes : Bytes? = if arsc_idx >= 0 {
    Some(read_zip_entry_bytes(raw, directory, arsc_idx, "resources.arsc")) catch {
      _ => None
    }
  } else {
    None
  }
  (axml_bytes, arsc_bytes, abis)
}

///|
fn inspect_apk_file(path : String) -> InspectReport raise XtoolError {
  let (axml_bytes, arsc_bytes, abis) = read_apk_manifest_and_arsc(path)
  if axml_bytes.is_empty() {
    raise XtoolError(
      "read AndroidManifest.xml from APK '\{path}': missing entry",
    )
  }
  let sum = @Axml.inspect_android_manifest(axml_bytes, arsc_bytes~) catch {
    err => raise XtoolError("decode binary AndroidManifest.xml: \{err}")
  }
  let fields : Array[(String, String)] = []
  let warnings : Array[String] = []
  fields.push(("package_id", sum.package_id))
  if !sum.version_name.is_empty() {
    let vc = match sum.version_code {
      Some(v) => " (\{v})"
      None => ""
    }
    fields.push(("version", "\{sum.version_name}\{vc}"))
  }
  if sum.min_sdk is Some(v) {
    fields.push(("min_sdk", "\{v}"))
  }
  if sum.target_sdk is Some(v) {
    fields.push(("target_sdk", "\{v}"))
  }
  fields.push(
    ("has_main_launcher", if sum.has_main_launcher { "true" } else { "false" }),
  )
  if !sum.has_main_launcher {
    warnings.push("No MAIN+LAUNCHER activity found in AndroidManifest.xml")
  }
  if sum.supports_rtl is Some(rtl) {
    fields.push(("supports_rtl", if rtl { "true" } else { "false" }))
  }
  if !sum.activities.is_empty() {
    fields.push(("activities", sum.activities.join(", ")))
  }
  if !sum.permissions.is_empty() {
    fields.push(("permissions", sum.permissions.join(", ")))
  }
  if !abis.is_empty() {
    fields.push(("native_abis", abis.join(", ")))
  }
  { path, kind: "apk", ok: true, fields, warnings, }
}

///|
fn inspect_plist_file(
  path : String,
  raw : Bytes,
) -> InspectReport raise XtoolError {
  let fmt = match @Plist.detect_plist_format(raw) {
    Binary => "bplist00"
    Xml => "XML"
  }
  let val = @Plist.parse_plist_bytes(raw) catch {
    err => raise XtoolError("parse \{fmt} plist '\{path}': \{err}")
  }
  let fields : Array[(String, String)] = []
  fields.push(("format", fmt))
  fields.push(("bytes", "\{raw.length()}"))
  match val {
    PDict(m) => {
      let keys : Array[String] = m.keys().collect()
      keys.sort()
      fields.push(("root", "dict (\{keys.length()} keys)"))
      if !keys.is_empty() {
        fields.push(("keys", keys.join(", ")))
      }
      let bid = plist_str_field(m, "CFBundleIdentifier")
      if !bid.is_empty() {
        fields.push(("CFBundleIdentifier", bid))
      }
      let exec = plist_str_field(m, "CFBundleExecutable")
      if !exec.is_empty() {
        fields.push(("CFBundleExecutable", exec))
      }
    }
    PArray(items) => fields.push(("root", "array (\{items.length()} items)"))
    PString(s) => fields.push(("root", "string ('\{s}')"))
    PInt(n) => fields.push(("root", "integer (\{n})"))
    PReal(r) => fields.push(("root", "real (\{r})"))
    PBool(b) => fields.push(("root", "bool (\{b})"))
    PDate(d) => fields.push(("root", "date (\{d})"))
    PData(d) => fields.push(("root", "data (\{d.length()} base64 chars)"))
  }
  { path, kind: "plist", ok: true, fields, warnings: [], }
}

///|
/// Inspects any supported bundle, package, config file, or native binary and
/// returns a structured `InspectReport`.
pub fn inspect_artifact(path : String) -> InspectReport raise XtoolError {
  let clean = trim_trailing_slash(path)
  if clean.is_empty() {
    raise XtoolError("inspect_artifact requires a non-empty path")
  }
  let is_dir = @CoreFfi.fs_is_dir(clean) catch { _ => false }
  if is_dir {
    if clean.has_suffix(".app") {
      return inspect_apple_bundle(clean)
    }
    raise XtoolError(
      "Directory '\{clean}' is not a recognized bundle (.app); pass a file or .app bundle",
    )
  }
  if !(@CoreFfi.fs_is_file(clean) catch { _ => false }) {
    raise XtoolError("Path not found: '\{clean}'")
  }
  let lower = clean.to_lower()
  if lower.has_suffix(".apk") {
    return inspect_apk_file(clean)
  }
  if lower.has_suffix(".ipa") {
    return inspect_ipa_file(clean)
  }
  if lower.has_suffix(".zip") {
    return inspect_zip_archive(clean, "zip")
  }
  if lower.has_suffix(".msix") {
    return inspect_zip_archive(clean, "msix")
  }
  if lower.has_suffix(".tar.gz") || lower.has_suffix(".tgz") {
    return inspect_targz_archive(clean)
  }
  if lower.has_suffix(".aab") {
    let raw = @CoreFfi.fs_read_bytes(clean) catch {
      err => raise XtoolError("read AAB '\{clean}': \{err}")
    }
    let directory = drive_zip_directory(raw, "aab", clean)
    let mut has_cfg = false
    let mut has_native_pb = false
    let mut has_manifest = false
    let mut has_res_pb = false
    let mut has_dex = false
    let mut jar_signed = false
    let abis : Array[String] = []
    for entry in directory.entries() {
      if entry.is_directory() {
        continue
      }
      let rel = entry.name().replace_all(old="\\", new="/")
      if rel == "BundleConfig.pb" {
        has_cfg = true
      } else if rel == "base/native.pb" {
        has_native_pb = true
      } else if rel == "base/manifest/AndroidManifest.xml" {
        has_manifest = true
      } else if rel == "base/resources.pb" {
        has_res_pb = true
      } else if rel == "base/dex/classes.dex" {
        has_dex = true
      } else if rel.has_prefix("base/lib/") {
        let rest = rel.clamped_view(start=9, end=rel.length()).to_owned()
        if rest.find("/") is Some(slash) && slash > 0 {
          let abi = rest.clamped_view(start=0, end=slash).to_owned()
          if !abis.contains(abi) {
            abis.push(abi)
          }
        }
      } else if rel.has_prefix("META-INF/") {
        let u = rel.to_upper()
        if u.has_suffix(".RSA") || u.has_suffix(".EC") || u.has_suffix(".DSA") {
          jar_signed = true
        }
      }
    }
    abis.sort()
    let warnings : Array[String] = []
    if !has_cfg {
      warnings.push("Missing BundleConfig.pb")
    }
    if !has_manifest {
      warnings.push("Missing base/manifest/AndroidManifest.xml")
    }
    if !jar_signed {
      warnings.push("AAB is unsigned (Google Play requires JAR signing)")
    }
    let fields : Array[(String, String)] = [
      ("bundle_config_pb", if has_cfg { "present" } else { "missing" }),
      ("native_pb", if has_native_pb { "present" } else { "missing" }),
      ("manifest_proto", if has_manifest { "present" } else { "missing" }),
      ("resources_pb", if has_res_pb { "present" } else { "missing" }),
      ("classes_dex", if has_dex { "present" } else { "missing" }),
      ("native_abis", abis.join(", ")),
      ("jar_signed", if jar_signed { "true" } else { "false" }),
    ]
    return {
      path: clean,
      kind: "aab",
      ok: has_cfg && has_manifest,
      fields,
      warnings,
    }
  }
  let raw = @CoreFfi.fs_read_bytes(clean) catch {
    err => raise XtoolError("read '\{clean}': \{err}")
  }
  if lower.has_suffix(".deb") {
    return inspect_deb_archive(clean, raw)
  }
  if lower.has_suffix(".rpm") {
    return inspect_rpm_archive(clean, raw)
  }
  if lower.has_suffix(".appimage") {
    return inspect_appimage_file(clean, raw)
  }
  if lower.has_suffix(".dmg") {
    return inspect_dmg_file(clean, raw)
  }
  if lower.has_suffix(".pkg") {
    return inspect_pkg_file(clean, raw)
  }
  if lower.has_suffix(".mobileprovision") ||
    lower.has_suffix(".provisionprofile") {
    let prof = @Plist.parse_mobileprovision(raw) catch {
      err => raise XtoolError("parse provisioning profile '\{clean}': \{err}")
    }
    let kind_label = if prof.is_app_store() {
      "App Store / TestFlight"
    } else if prof.provisions_all_devices {
      "Enterprise (In-House)"
    } else {
      "Development / Ad-Hoc (\{prof.provisioned_devices.length()} devices)"
    }
    let fields : Array[(String, String)] = [
      ("name", prof.name),
      ("uuid", prof.uuid),
      ("team", prof.team_name),
      ("team_ids", prof.team_ids.join(", ")),
      ("app_id_pattern", prof.app_id_pattern),
      ("distribution", kind_label),
      ("expiration", prof.expiration_date),
      ("entitlements_count", "\{prof.entitlements.length()}"),
    ]
    return {
      path: clean,
      kind: "mobileprovision",
      ok: true,
      fields,
      warnings: [],
    }
  }
  if lower.has_suffix(".plist") ||
    lower.has_suffix(".entitlements") ||
    @Plist.detect_plist_format(raw) == Binary {
    return inspect_plist_file(clean, raw)
  }
  if is_axml_bytes(raw) {
    let sum = @Axml.inspect_android_manifest(raw) catch {
      err => raise XtoolError("decode binary AXML '\{clean}': \{err}")
    }
    let fields : Array[(String, String)] = [
      ("package_id", sum.package_id),
      (
        "has_main_launcher",
        if sum.has_main_launcher {
          "true"
        } else {
          "false"
        },
      ),
      ("permissions", sum.permissions.join(", ")),
    ]
    if sum.min_sdk is Some(v) {
      fields.push(("min_sdk", "\{v}"))
    }
    if sum.target_sdk is Some(v) {
      fields.push(("target_sdk", "\{v}"))
    }
    return { path: clean, kind: "axml", ok: true, fields, warnings: [], }
  }
  if lower.has_suffix(".desktop") {
    let txt = @CoreFfi.fs_read_text(clean) catch {
      err => raise XtoolError("read desktop file '\{clean}': \{err}")
    }
    let df = @Desktop.parse_desktop(txt) catch {
      err => raise XtoolError("parse desktop file '\{clean}': \{err}")
    }
    let fields : Array[(String, String)] = []
    let sec_names : Array[String] = []
    for s in df.sections {
      sec_names.push(s.name)
    }
    fields.push(("sections", sec_names.join(", ")))
    for key in ["Name", "Exec", "Categories", "StartupWMClass"] {
      if df.get("Desktop Entry", key) is Some(v) {
        fields.push((key, v))
      }
    }
    return { path: clean, kind: "desktop", ok: true, fields, warnings: [], }
  }
  if lower.has_suffix(".xml") || lower.has_suffix(".manifest") {
    let txt = @CoreFfi.fs_read_text(clean) catch {
      err => raise XtoolError("read XML '\{clean}': \{err}")
    }
    let doc = @Xml.parse_xml(txt) catch {
      err => raise XtoolError("parse XML '\{clean}': \{err}")
    }
    let fields : Array[(String, String)] = [
      ("root", doc.root.name),
      ("attributes", "\{doc.root.attrs.length()}"),
      ("child_elements", "\{doc.root.child_elements().length()}"),
    ]
    return { path: clean, kind: "xml", ok: true, fields, warnings: [], }
  }
  match (Ok(@CoreFfi.inspect_elf(clean)) catch { _ => Err(()) }) {
    Ok(elf) if elf.is_elf => {
      let needed = @Pack.inspect_elf_needed_libs(clean)
      let deps = @Pack.infer_deb_depends_from_elf(clean, [])
      let fields : Array[(String, String)] = [
        ("e_machine", "\{elf.machine}"),
        ("type", if elf.is_shared { "ET_DYN (shared)" } else { "ET_EXEC" }),
        ("dt_needed_count", "\{needed.length()}"),
      ]
      if !needed.is_empty() {
        fields.push(("dt_needed", needed.join(", ")))
      }
      if @Pack.inspect_elf_max_glibc(clean) is Some(g) {
        fields.push(("max_glibc", "GLIBC_\{g}"))
      }
      if !deps.is_empty() {
        fields.push(("inferred_deb_depends", deps))
      }
      return { path: clean, kind: "elf", ok: true, fields, warnings: [], }
    }
    _ => ()
  }
  match (Ok(@Sign.verify_apple(clean)) catch { _ => Err(()) }) {
    Ok(sig) if !sig.platform.is_empty() || sig.signed => {
      let fields : Array[(String, String)] = [
        ("platform", sig.platform),
        ("min_os", sig.minos),
        ("signed", if sig.signed { "true" } else { "false" }),
      ]
      if !sig.identifier.is_empty() {
        fields.push(("identifier", sig.identifier))
      }
      return { path: clean, kind: "macho", ok: true, fields, warnings: [], }
    }
    _ => ()
  }
  if is_pe_bytes(raw) {
    return inspect_pe_bytes(clean, raw)
  }
  raise XtoolError(
    "Unrecognized artifact format for '\{clean}' (supported: .app, .apk, .aab, .zip, .msix, .deb, .rpm, .AppImage, .dmg, .pkg, .ipa, .tar.gz, .mobileprovision, .plist/.entitlements, .desktop, .xml/.manifest, AXML, ELF, Mach-O, PE)",
  )
}

///|
fn inspect_rpm_archive(
  path : String,
  raw : Bytes,
) -> InspectReport raise XtoolError {
  if raw.length() < 96 ||
    raw[0] != b'\xed' ||
    raw[1] != b'\xab' ||
    raw[2] != b'\xee' ||
    raw[3] != b'\xdb' {
    raise XtoolError("Invalid .rpm lead magic header: '\{path}'")
  }
  let major = raw[4].to_int()
  let minor = raw[5].to_int()
  let rpm_type = read_u16_be_inspect(raw, 6)
  let arch_num = read_u16_be_inspect(raw, 8)
  let lead_name = tar_read_cstr(raw, 10, 66)
  let has_sig_header = raw.length() >= 104 &&
    raw[96] == b'\x8e' &&
    raw[97] == b'\xad' &&
    raw[98] == b'\xe8' &&
    raw[99] == b'\x01'
  let type_label = match rpm_type {
    0 => "binary"
    1 => "source"
    _ => "unknown(\{rpm_type})"
  }
  let warnings : Array[String] = []
  if !has_sig_header {
    warnings.push(
      "RPM is missing signature header magic (0x8eade801 at offset 96)",
    )
  }
  let fields : Array[(String, String)] = [
    ("rpm_version", "\{major}.\{minor}"),
    ("type", type_label),
    ("arch_num", "\{arch_num}"),
    ("name", lead_name),
    ("signature_header", if has_sig_header { "present" } else { "missing" }),
  ]
  { path, kind: "rpm", ok: has_sig_header, fields, warnings, }
}

///|
fn inspect_appimage_file(
  path : String,
  raw : Bytes,
) -> InspectReport raise XtoolError {
  let has_elf = raw.length() >= 16 &&
    raw[0] == b'\x7f' &&
    raw[1] == b'E' &&
    raw[2] == b'L' &&
    raw[3] == b'F'
  let type2_magic = has_elf &&
    raw[8] == b'A' &&
    raw[9] == b'I' &&
    raw[10] == b'\x02'
  let max_scan = if raw.length() < 2 * 1024 * 1024 {
    raw.length()
  } else {
    2 * 1024 * 1024
  }
  let mut sqfs_off = -1
  let mut i = 0
  while i <= max_scan - 4 {
    if raw[i] == b'h' &&
      raw[i + 1] == b's' &&
      raw[i + 2] == b'q' &&
      raw[i + 3] == b's' {
      sqfs_off = i
      break
    }
    i += 1
  }
  if !has_elf && sqfs_off < 0 {
    raise XtoolError(
      "Invalid .AppImage header (no ELF or SquashFS magic): '\{path}'",
    )
  }
  let warnings : Array[String] = []
  if sqfs_off < 0 {
    warnings.push(
      "AppImage ELF runtime has no embedded SquashFS (hsqs) filesystem",
    )
  }
  let fields : Array[(String, String)] = [
    ("has_elf_runtime", if has_elf { "true" } else { "false" }),
    ("type2_magic", if type2_magic { "true" } else { "false" }),
    ("squashfs_offset", if sqfs_off >= 0 { "\{sqfs_off}" } else { "missing" }),
  ]
  { path, kind: "appimage", ok: sqfs_off >= 0, fields, warnings, }
}

///|
fn inspect_dmg_file(
  path : String,
  raw : Bytes,
) -> InspectReport raise XtoolError {
  if raw.length() < 512 {
    raise XtoolError(
      "Invalid .dmg UDIF koly trailer (file < 512 bytes): '\{path}'",
    )
  }
  let t = raw.length() - 512
  if raw[t] != b'k' ||
    raw[t + 1] != b'o' ||
    raw[t + 2] != b'l' ||
    raw[t + 3] != b'y' {
    raise XtoolError("Invalid .dmg UDIF koly trailer: '\{path}'")
  }
  let version = read_u32_be_inspect(raw, t + 4)
  let data_fork_bytes = read_u64_be_inspect(raw, t + 32)
  let xml_off = read_u64_be_inspect(raw, t + 216)
  let xml_len = read_u64_be_inspect(raw, t + 224)
  let t64 = t.to_int64()
  let xml_valid = xml_off >= 0L &&
    xml_len > 0L &&
    xml_len <= t64 &&
    xml_off <= t64 - xml_len
  let warnings : Array[String] = []
  if !xml_valid {
    warnings.push("DMG koly XML plist offset/length is out of bounds")
  }
  let fields : Array[(String, String)] = [
    ("udif_version", "\{version}"),
    ("data_fork_bytes", "\{data_fork_bytes}"),
    ("xml_plist_offset", "\{xml_off}"),
    ("xml_plist_bytes", "\{xml_len}"),
  ]
  { path, kind: "dmg", ok: xml_valid, fields, warnings, }
}

///|
fn inspect_ipa_file(path : String) -> InspectReport raise XtoolError {
  let raw = @CoreFfi.fs_read_bytes(path) catch {
    err => raise XtoolError("read IPA '\{path}': \{err}")
  }
  let directory = drive_zip_directory(raw, "ipa", path)
  let entries = directory.entries()
  let entry_rels : Array[String] = []
  let mut app_prefix = ""
  let mut app_bundle = ""
  let mut info_idx = -1
  let mut mp_idx = -1
  for idx = 0; idx < entries.length(); idx = idx + 1 {
    let entry = entries[idx]
    if entry.is_directory() {
      continue
    }
    let rel = entry.name().replace_all(old="\\", new="/")
    if rel.is_empty() || rel.has_suffix("/") {
      continue
    }
    entry_rels.push(rel)
    if info_idx < 0 &&
      rel.has_prefix("Payload/") &&
      rel.has_suffix(".app/Info.plist") {
      let inner = rel.clamped_view(start=8, end=rel.length() - 11).to_owned()
      if !inner.is_empty() && !inner.contains("/") {
        app_bundle = inner
        app_prefix = "Payload/\{inner}/"
        info_idx = idx
      }
    }
  }
  if info_idx < 0 {
    return {
      path,
      kind: "ipa",
      ok: false,
      fields: [("file_count", "\{entry_rels.length()}")],
      warnings: ["IPA is missing Payload/*.app/Info.plist"],
    }
  }
  let mp_target = "\{app_prefix}embedded.mobileprovision"
  for idx = 0; idx < entries.length(); idx = idx + 1 {
    let rel = entries[idx].name().replace_all(old="\\", new="/")
    if rel == mp_target {
      mp_idx = idx
      break
    }
  }
  let plist_bytes = read_zip_entry_bytes(
    raw,
    directory,
    info_idx,
    "\{app_prefix}Info.plist",
  )
  let pval = @Plist.parse_plist_bytes(plist_bytes) catch {
    err => raise XtoolError("parse IPA Info.plist in '\{path}': \{err}")
  }
  let fields : Array[(String, String)] = [
    ("bundle", app_bundle),
    ("file_count", "\{entry_rels.length()}"),
  ]
  let warnings : Array[String] = []
  guard pval is PDict(m) else {
    raise XtoolError("IPA Info.plist root is not a dict: '\{path}'")
  }
  let bid = plist_str_field(m, "CFBundleIdentifier")
  if !bid.is_empty() {
    fields.push(("CFBundleIdentifier", bid))
  }
  let short_ver = plist_str_field(m, "CFBundleShortVersionString")
  if !short_ver.is_empty() {
    fields.push(("CFBundleShortVersionString", short_ver))
  }
  let min_os = plist_str_field(m, "MinimumOSVersion")
  if !min_os.is_empty() {
    fields.push(("MinimumOSVersion", min_os))
  }
  let exec_name = plist_str_field(m, "CFBundleExecutable")
  if exec_name.is_empty() {
    warnings.push("Info.plist is missing CFBundleExecutable")
  } else {
    fields.push(("executable", exec_name))
    let bin_rel = "\{app_prefix}\{exec_name}"
    if !entry_rels.contains(bin_rel) {
      warnings.push("Declared executable '\{bin_rel}' does not exist in IPA")
    }
  }
  if mp_idx >= 0 {
    let mp_bytes = read_zip_entry_bytes(raw, directory, mp_idx, mp_target) catch {
      _ => b""
    }
    if !mp_bytes.is_empty() {
      if (Ok(@Plist.parse_mobileprovision(mp_bytes)) catch { e => Err(e) })
        is Ok(prof) {
        fields.push(
          ("provisioning_profile", "\{prof.name} (\{prof.team_name})"),
        )
      }
    }
  }
  { path, kind: "ipa", ok: warnings.is_empty(), fields, warnings, }
}

///|
fn inspect_pkg_file(
  path : String,
  raw : Bytes,
) -> InspectReport raise XtoolError {
  if raw.length() < 28 ||
    raw[0] != b'x' ||
    raw[1] != b'a' ||
    raw[2] != b'r' ||
    raw[3] != b'!' {
    raise XtoolError("Invalid .pkg XAR header: '\{path}'")
  }
  let hdr_size = read_u16_be_inspect(raw, 4)
  let version = read_u16_be_inspect(raw, 6)
  let toc_comp = read_u64_be_inspect(raw, 8)
  let _toc_uncomp = read_u64_be_inspect(raw, 16)
  let cksum_alg = read_u32_be_inspect(raw, 24)
  let total = raw.length().to_int64()
  if hdr_size < 28 ||
    toc_comp <= 0L ||
    toc_comp > 16L * 1024L * 1024L ||
    hdr_size.to_int64() > total - toc_comp {
    raise XtoolError("Invalid .pkg XAR TOC bounds: '\{path}'")
  }
  let toc_bytes = @zlib.decompress(
    raw[hdr_size:hdr_size + toc_comp.to_int()],
    max_output_bytes=16 * 1024 * 1024,
  ) catch {
    err => raise XtoolError("decompress .pkg XAR TOC '\{path}': \{err}")
  }
  let toc_xml = @utf8.decode_lossy(toc_bytes[:])
  let has_xar_toc = toc_xml.contains("<xar")
  let has_pkg_meta = toc_xml.contains("Distribution") ||
    toc_xml.contains("PackageInfo") ||
    toc_xml.contains("<pkg-ref")
  let signed = toc_xml.contains("<signature") ||
    toc_xml.contains("<x-signature")
  let cksum_name = match cksum_alg {
    0L => "none"
    1L => "sha1"
    2L => "md5"
    3L => "sha256"
    4L => "sha512"
    _ => "\{cksum_alg}"
  }
  let warnings : Array[String] = []
  if !has_xar_toc {
    warnings.push("XAR TOC XML does not contain <xar root element")
  }
  let fields : Array[(String, String)] = [
    ("xar_version", "\{version}"),
    ("checksum_alg", cksum_name),
    ("toc_bytes", "\{toc_bytes.length()}"),
    ("signed", if signed { "true" } else { "false" }),
    ("has_installer_meta", if has_pkg_meta { "true" } else { "false" }),
  ]
  { path, kind: "pkg", ok: has_xar_toc, fields, warnings, }
}

///|
/// Converts an Apple property list file between XML and binary `bplist00` format
/// across all desktop hosts (no macOS `plutil` required).
pub fn convert_plist_file(
  src_path : String,
  dst_path : String,
  to_binary : Bool,
) -> Unit raise XtoolError {
  let raw = @CoreFfi.fs_read_bytes(src_path) catch {
    err => raise XtoolError("read plist '\{src_path}': \{err}")
  }
  let val = @Plist.parse_plist_bytes(raw) catch {
    err => raise XtoolError("parse plist '\{src_path}': \{err}")
  }
  if to_binary {
    let out = @Plist.encode_binary_plist(val) catch {
      err => raise XtoolError("encode bplist00: \{err}")
    }
    @CoreFfi.fs_write_bytes(dst_path, out) catch {
      err => raise XtoolError("write '\{dst_path}': \{err}")
    }
  } else {
    let xml = @Plist.render_plist(val)
    @CoreFfi.fs_write_text(dst_path, xml) catch {
      err => raise XtoolError("write '\{dst_path}': \{err}")
    }
  }
}
