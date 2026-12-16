///|
#derive(Debug)
pub(all) suberror CoreError {
  CoreError(String)
}

///|
pub impl Show for CoreError with fn output(self, logger) {
  let CoreError(msg) = self
  logger.write_string("CoreError(\{msg})")
}

///|
#derive(Debug)
pub(all) struct ExecOutput {
  exit_code : Int32
  stdout : String
  stderr : String
}

///|
extern "C" fn c_xtool_core_version() -> Bytes = "mbt_xtool_core_version"

///|
#borrow(buf)
extern "C" fn c_xtool_write_stderr(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Unit = "mbt_xtool_write_stderr"

///|
extern "C" fn c_xtool_stderr_is_tty() -> Int32 = "mbt_xtool_stderr_is_tty"

///|
extern "C" fn c_xtool_stdout_is_tty() -> Int32 = "mbt_xtool_stdout_is_tty"

///|

///|
#borrow(buf)
extern "C" fn c_xtool_file_size(buf : Bytes, off : Int32, len : Int32) -> Int64 = "mbt_xtool_file_size"

///|
extern "C" fn c_xtool_unique_token() -> Bytes = "mbt_xtool_unique_token"

///|
#borrow(buf)
extern "C" fn c_xtool_is_macho_file(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Int32 = "mbt_xtool_is_macho_file"

///|
#borrow(buf)
extern "C" fn c_xtool_spawn_bg(buf : Bytes, off : Int32, len : Int32) -> Int64 = "mbt_xtool_spawn_bg"

///|
extern "C" fn c_xtool_kill_pid(pid : Int64) -> Int32 = "mbt_xtool_kill_pid"

///|
/// Writes UTF-8 text directly to `stderr` (keeping `stdout` pipe-clean).
pub fn write_stderr(text : String) -> Unit {
  let bytes = @utf8.encode(text[:])
  c_xtool_write_stderr(bytes, 0, bytes.length())
}

///|
/// Returns true if `stderr` is attached to an interactive terminal (TTY).
pub fn stderr_is_tty() -> Bool {
  c_xtool_stderr_is_tty() != 0
}

///|
/// Returns true if `stdout` is attached to an interactive terminal (TTY).
pub fn stdout_is_tty() -> Bool {
  c_xtool_stdout_is_tty() != 0
}

///|
/// Returns monotonic clock timestamp in milliseconds for elapsed step timing.
pub fn monotonic_ms() -> Int64 {
  @async.now()
}

///|
/// Returns regular file size in bytes, or `-1` if missing or not a regular file.
pub fn file_size(path : String) -> Int64 {
  let bytes = @utf8.encode(path[:])
  c_xtool_file_size(bytes, 0, bytes.length())
}

///|
/// Returns a process- and concurrency-unique token (`"<pid>-<ms>-<seq>"`) safe
/// for atomic temporary file names across parallel tasks and processes.
pub fn unique_token() -> String {
  @utf8.decode_lossy(c_xtool_unique_token()[:])
}

///|
/// Returns true if `path` is a non-symlink regular file starting with a Thin or
/// Fat/Universal Mach-O header (reading at most 8 bytes).
pub fn is_macho_file(path : String) -> Bool {
  let bytes = @utf8.encode(path[:])
  c_xtool_is_macho_file(bytes, 0, bytes.length()) != 0
}

///|
fn push_u32_le(buf : Array[Byte], v : Int32) -> Unit {
  buf.push((v & 0xff).to_byte())
  buf.push(((v >> 8) & 0xff).to_byte())
  buf.push(((v >> 16) & 0xff).to_byte())
  buf.push(((v >> 24) & 0xff).to_byte())
}

///|
/// Spawns a background child process inheriting stdio in its own process group
/// and returns its OS PID (used by `mx dev` live restart).
pub fn spawn_bg(
  program : String,
  args : Array[String],
  cwd? : String,
) -> Int64 raise CoreError {
  if program.is_empty() {
    raise CoreError("spawn_bg: program must not be empty")
  }
  let all_args : Array[String] = [program]
  for a in args {
    all_args.push(a)
  }
  let buf : Array[Byte] = []
  push_u32_le(buf, all_args.length())
  let cwd_bytes = match cwd {
    Some(c) if !c.is_empty() => @utf8.encode(c[:])
    _ => b""
  }
  push_u32_le(buf, cwd_bytes.length())
  for b in cwd_bytes {
    buf.push(b)
  }
  for a in all_args {
    let ab = @utf8.encode(a[:])
    push_u32_le(buf, ab.length())
    for b in ab {
      buf.push(b)
    }
  }
  let packed = Bytes::from_array(buf[:])
  let pid = c_xtool_spawn_bg(packed, 0, packed.length())
  if pid <= 0L {
    raise CoreError("spawn_bg failed for '\{program}'")
  }
  pid
}

///|
/// Cleanly terminates and reaps a background process spawned via `spawn_bg`.
pub fn kill_pid(pid : Int64) -> Bool {
  if pid <= 0L {
    return false
  }
  c_xtool_kill_pid(pid) != 0
}

///|
#borrow(buf)
extern "C" fn c_xtool_sha256_file(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_sha256_file"

///|
#borrow(buf)
extern "C" fn c_xtool_zip_pack(buf : Bytes, off : Int32, len : Int32) -> Bytes = "mbt_xtool_zip_pack"

///|
#borrow(buf)
extern "C" fn c_xtool_deb_pack(buf : Bytes, off : Int32, len : Int32) -> Bytes = "mbt_xtool_deb_pack"

///|
#borrow(buf)
extern "C" fn c_xtool_targz_pack(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_targz_pack"

///|
#borrow(buf)
extern "C" fn c_xtool_fs_op(buf : Bytes, off : Int32, len : Int32) -> Bytes = "mbt_xtool_fs_op"

///|
#borrow(buf)
extern "C" fn c_xtool_read_bytes(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_read_bytes"

///|
#borrow(path_buf, data_buf)
extern "C" fn c_xtool_write_bytes(
  path_buf : Bytes,
  path_off : Int32,
  path_len : Int32,
  data_buf : Bytes,
  data_off : Int32,
  data_len : Int32,
) -> Bytes = "mbt_xtool_write_bytes"

///|
#borrow(buf)
extern "C" fn c_xtool_exec(buf : Bytes, off : Int32, len : Int32) -> Bytes = "mbt_xtool_exec"

///|
#borrow(buf)
extern "C" fn c_xtool_icon_generate(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_icon_generate"

///|
#borrow(buf)
extern "C" fn c_xtool_msix_pack(buf : Bytes, off : Int32, len : Int32) -> Bytes = "mbt_xtool_msix_pack"

///|
#borrow(buf)
extern "C" fn c_xtool_rpm_pack(buf : Bytes, off : Int32, len : Int32) -> Bytes = "mbt_xtool_rpm_pack"

///|
#borrow(buf)
extern "C" fn c_xtool_appimage_pack(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_appimage_pack"

///|
#borrow(buf)
extern "C" fn c_xtool_apple_sign(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_apple_sign"

///|
#borrow(buf)
extern "C" fn c_xtool_apple_verify_info(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_apple_verify_info"

///|
#borrow(buf)
extern "C" fn c_xtool_apple_notarize(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_apple_notarize"

///|
#borrow(buf)
extern "C" fn c_xtool_macho_lipo(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_macho_lipo"

///|
#borrow(buf)
extern "C" fn c_xtool_pack_dmg(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_pack_dmg"

///|
#borrow(buf)
extern "C" fn c_xtool_pack_pkg(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_pack_pkg"

///|
#borrow(buf)
extern "C" fn c_xtool_xip_extract(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_xip_extract"

///|
#borrow(buf)
extern "C" fn c_xtool_xwin_install(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_xwin_install"

///|
#borrow(buf)
extern "C" fn c_xtool_winappsdk_install(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_winappsdk_install"

///|
#borrow(buf)
extern "C" fn c_xtool_pe_embed_manifest(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_pe_embed_manifest"

///|
#borrow(buf)
extern "C" fn c_xtool_ios_devices(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_ios_devices"

///|
extern "C" fn c_xtool_js_capabilities() -> Bytes = "mbt_xtool_js_capabilities"

///|
#borrow(buf)
extern "C" fn c_xtool_js_optimize(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_js_optimize"

///|
#borrow(buf)
extern "C" fn c_xtool_js_bundle(buf : Bytes, off : Int32, len : Int32) -> Bytes = "mbt_xtool_js_bundle"

///|
#borrow(buf)
extern "C" fn c_xtool_css_process(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_css_process"

///|
fn call_json_checked(
  f : (Bytes, Int32, Int32) -> Bytes,
  payload : String,
) -> (String, Map[String, Json]) raise CoreError {
  let encoded = @utf8.encode(payload)
  let view = encoded[:]
  let resp = f(view.data(), view.start_offset(), view.length())
  if resp.length() == 0 {
    raise CoreError("empty response from xtool_core FFI")
  }
  let text = @utf8.decode_lossy(resp[:])
  let parsed = @json.parse(text) catch {
    err => raise CoreError("invalid JSON from xtool_core: \{err}")
  }
  guard parsed is Object(obj) else {
    raise CoreError("expected JSON object from xtool_core")
  }
  guard obj.get("ok") is Some(True) else {
    let err_msg = match obj.get("error") {
      Some(String(s)) => s
      _ => "unknown xtool_core error"
    }
    raise CoreError(err_msg)
  }
  (text, obj)
}

///|
fn call_json_ffi(
  f : (Bytes, Int32, Int32) -> Bytes,
  payload : String,
) -> Map[String, Json] raise CoreError {
  call_json_checked(f, payload).1
}

///|
fn call_json_raw_ffi(
  f : (Bytes, Int32, Int32) -> Bytes,
  payload : String,
) -> String raise CoreError {
  call_json_checked(f, payload).0
}

///|
fn get_string_field(
  obj : Map[String, Json],
  key : String,
) -> String raise CoreError {
  match obj.get(key) {
    Some(String(s)) => s
    _ => raise CoreError("missing string field '\{key}' in xtool_core response")
  }
}

///|
fn get_bool_field(
  obj : Map[String, Json],
  key : String,
) -> Bool raise CoreError {
  match obj.get(key) {
    Some(True) => true
    Some(False) => false
    _ => raise CoreError("missing bool field '\{key}' in xtool_core response")
  }
}

///|
fn get_int_field(
  obj : Map[String, Json],
  key : String,
) -> Int32 raise CoreError {
  match obj.get(key) {
    Some(Number(n, ..)) => n.to_int()
    _ => raise CoreError("missing number field '\{key}' in xtool_core response")
  }
}

///|
pub fn core_version() -> String {
  let bytes = c_xtool_core_version()
  @utf8.decode_lossy(bytes[:])
}

///|
pub fn sha256_file(path : String) -> String raise CoreError {
  let obj = call_json_ffi(c_xtool_sha256_file, path)
  get_string_field(obj, "sha256")
}

///|
pub fn zip_pack(spec_json : String) -> String raise CoreError {
  let obj = call_json_ffi(c_xtool_zip_pack, spec_json)
  get_string_field(obj, "out_path")
}

///|
pub fn deb_pack(spec_json : String) -> String raise CoreError {
  let obj = call_json_ffi(c_xtool_deb_pack, spec_json)
  get_string_field(obj, "out_path")
}

///|
pub fn targz_pack(spec_json : String) -> String raise CoreError {
  let obj = call_json_ffi(c_xtool_targz_pack, spec_json)
  get_string_field(obj, "out_path")
}

///|
pub fn icon_generate(spec_json : String) -> Array[String] raise CoreError {
  let obj = call_json_ffi(c_xtool_icon_generate, spec_json)
  guard obj.get("files") is Some(Array(items)) else {
    raise CoreError("missing files array in icon_generate response")
  }
  let out : Array[String] = []
  for item in items {
    if item is String(s) {
      out.push(s)
    }
  }
  out
}

///|
pub fn msix_pack(spec_json : String) -> String raise CoreError {
  let obj = call_json_ffi(c_xtool_msix_pack, spec_json)
  get_string_field(obj, "out_path")
}

///|
pub fn rpm_pack(spec_json : String) -> String raise CoreError {
  let obj = call_json_ffi(c_xtool_rpm_pack, spec_json)
  get_string_field(obj, "out_path")
}

///|
pub fn appimage_pack(spec_json : String) -> String raise CoreError {
  let obj = call_json_ffi(c_xtool_appimage_pack, spec_json)
  get_string_field(obj, "out_path")
}

///|
pub fn apple_sign(spec_json : String) -> String raise CoreError {
  call_json_raw_ffi(c_xtool_apple_sign, spec_json)
}

///|
pub fn apple_verify_info(path : String) -> String raise CoreError {
  let req = Json::object({ "path": Json::string(path) })
  call_json_raw_ffi(c_xtool_apple_verify_info, req.stringify())
}

///|
pub fn apple_notarize(spec_json : String) -> String raise CoreError {
  call_json_raw_ffi(c_xtool_apple_notarize, spec_json)
}

///|
pub fn macho_lipo(spec_json : String) -> String raise CoreError {
  call_json_raw_ffi(c_xtool_macho_lipo, spec_json)
}

///|
pub fn pack_dmg(spec_json : String) -> String raise CoreError {
  call_json_raw_ffi(c_xtool_pack_dmg, spec_json)
}

///|
pub fn pack_pkg(spec_json : String) -> String raise CoreError {
  call_json_raw_ffi(c_xtool_pack_pkg, spec_json)
}

///|
pub fn xip_extract(spec_json : String) -> String raise CoreError {
  call_json_raw_ffi(c_xtool_xip_extract, spec_json)
}

///|
pub fn xwin_install(spec_json : String) -> String raise CoreError {
  call_json_raw_ffi(c_xtool_xwin_install, spec_json)
}

///|
pub fn winappsdk_install(spec_json : String) -> String raise CoreError {
  call_json_raw_ffi(c_xtool_winappsdk_install, spec_json)
}

///|
pub fn pe_embed_manifest(spec_json : String) -> String raise CoreError {
  call_json_raw_ffi(c_xtool_pe_embed_manifest, spec_json)
}

///|
pub fn ios_devices() -> String raise CoreError {
  call_json_raw_ffi(c_xtool_ios_devices, "{}")
}

///|
pub fn fs_exists(path : String) -> Bool raise CoreError {
  let req = Json::object({
    "op": Json::string("exists"),
    "path": Json::string(path),
  })
  let obj = call_json_ffi(c_xtool_fs_op, req.stringify())
  get_bool_field(obj, "value")
}

///|
pub fn fs_is_dir(path : String) -> Bool raise CoreError {
  let req = Json::object({
    "op": Json::string("is_dir"),
    "path": Json::string(path),
  })
  let obj = call_json_ffi(c_xtool_fs_op, req.stringify())
  get_bool_field(obj, "value")
}

///|
pub fn fs_is_file(path : String) -> Bool raise CoreError {
  let req = Json::object({
    "op": Json::string("is_file"),
    "path": Json::string(path),
  })
  let obj = call_json_ffi(c_xtool_fs_op, req.stringify())
  get_bool_field(obj, "value")
}

///|
pub fn fs_is_symlink(path : String) -> Bool raise CoreError {
  let req = Json::object({
    "op": Json::string("is_symlink"),
    "path": Json::string(path),
  })
  let obj = call_json_ffi(c_xtool_fs_op, req.stringify())
  get_bool_field(obj, "value")
}

///|
pub fn fs_read_link(path : String) -> String raise CoreError {
  let req = Json::object({
    "op": Json::string("read_link"),
    "path": Json::string(path),
  })
  let obj = call_json_ffi(c_xtool_fs_op, req.stringify())
  get_string_field(obj, "text")
}

///|
pub fn fs_symlink(target : String, dst : String) -> Unit raise CoreError {
  let req = Json::object({
    "op": Json::string("symlink"),
    "target": Json::string(target),
    "dst": Json::string(dst),
  })
  call_json_ffi(c_xtool_fs_op, req.stringify()) |> ignore
}

///|
pub fn fs_mkdir_all(path : String) -> Unit raise CoreError {
  let req = Json::object({
    "op": Json::string("mkdir_all"),
    "path": Json::string(path),
  })
  call_json_ffi(c_xtool_fs_op, req.stringify()) |> ignore
}

///|
pub fn fs_remove_all(path : String) -> Unit raise CoreError {
  let req = Json::object({
    "op": Json::string("remove_all"),
    "path": Json::string(path),
  })
  call_json_ffi(c_xtool_fs_op, req.stringify()) |> ignore
}

///|
pub fn fs_read_text(path : String) -> String raise CoreError {
  let req = Json::object({
    "op": Json::string("read_text"),
    "path": Json::string(path),
  })
  let obj = call_json_ffi(c_xtool_fs_op, req.stringify())
  get_string_field(obj, "text")
}

///|
pub fn fs_read_bytes(path : String) -> Bytes raise CoreError {
  let encoded = @utf8.encode(path)
  let view = encoded[:]
  let resp = c_xtool_read_bytes(view.data(), view.start_offset(), view.length())
  if resp.length() == 0 {
    raise CoreError("empty response from xtool_read_bytes")
  }
  if resp[0] == b'\x01' {
    resp[1:].to_owned()
  } else {
    raise CoreError(@utf8.decode_lossy(resp[1:]))
  }
}

///|
pub fn fs_write_text(
  path : String,
  content : String,
  mode? : Int32,
) -> Unit raise CoreError {
  let fields : Map[String, Json] = {
    "op": Json::string("write_text"),
    "path": Json::string(path),
    "content": Json::string(content),
  }
  if mode is Some(m) {
    fields["mode"] = Json::number(m.to_double())
  }
  call_json_ffi(c_xtool_fs_op, Json::object(fields).stringify()) |> ignore
}

///|
pub fn fs_write_bytes(path : String, data : Bytes) -> Unit raise CoreError {
  let path_enc = @utf8.encode(path)
  let pv = path_enc[:]
  let dv = data[:]
  let resp = c_xtool_write_bytes(
    pv.data(),
    pv.start_offset(),
    pv.length(),
    dv.data(),
    dv.start_offset(),
    dv.length(),
  )
  if resp.length() == 0 {
    raise CoreError("empty response from xtool_write_bytes")
  }
  let parsed = @json.parse(@utf8.decode_lossy(resp[:])) catch {
    err => raise CoreError("invalid JSON from xtool_write_bytes: \{err}")
  }
  guard parsed is Object(obj) else {
    raise CoreError("expected JSON object from xtool_write_bytes")
  }
  guard obj.get("ok") is Some(True) else {
    let err_msg = match obj.get("error") {
      Some(String(s)) => s
      _ => "unknown write_bytes error"
    }
    raise CoreError(err_msg)
  }
}

///|
pub fn fs_copy_file(
  src : String,
  dst : String,
  mode? : Int32,
) -> Unit raise CoreError {
  let fields : Map[String, Json] = {
    "op": Json::string("copy_file"),
    "src": Json::string(src),
    "dst": Json::string(dst),
  }
  if mode is Some(m) {
    fields["mode"] = Json::number(m.to_double())
  }
  call_json_ffi(c_xtool_fs_op, Json::object(fields).stringify()) |> ignore
}

///|
pub fn fs_chmod(path : String, mode : Int32) -> Unit raise CoreError {
  let req = Json::object({
    "op": Json::string("chmod"),
    "path": Json::string(path),
    "mode": Json::number(mode.to_double()),
  })
  call_json_ffi(c_xtool_fs_op, req.stringify()) |> ignore
}

///|
pub fn fs_list_dir(path : String) -> Array[String] raise CoreError {
  let req = Json::object({
    "op": Json::string("list_dir"),
    "path": Json::string(path),
  })
  let obj = call_json_ffi(c_xtool_fs_op, req.stringify())
  guard obj.get("entries") is Some(Array(items)) else {
    raise CoreError("missing entries array in list_dir response")
  }
  let out : Array[String] = []
  for item in items {
    if item is String(s) {
      out.push(s)
    }
  }
  out
}

///|
#derive(Debug, Eq)
pub(all) struct ElfInspectInfo {
  is_elf : Bool
  is_shared : Bool
  machine : Int32
  has_native_activity_on_create : Bool
}

///|
pub fn fs_rename(src : String, dst : String) -> Unit raise CoreError {
  let req = Json::object({
    "op": Json::string("rename"),
    "src": Json::string(src),
    "dst": Json::string(dst),
  })
  call_json_ffi(c_xtool_fs_op, req.stringify()) |> ignore
}

///|
pub fn fs_extract_zip(
  zip_path : String,
  out_dir : String,
) -> Unit raise CoreError {
  let req = Json::object({
    "op": Json::string("extract_zip"),
    "zip_path": Json::string(zip_path),
    "out_dir": Json::string(out_dir),
  })
  call_json_ffi(c_xtool_fs_op, req.stringify()) |> ignore
}

///|
pub fn inspect_elf(path : String) -> ElfInspectInfo raise CoreError {
  let req = Json::object({
    "op": Json::string("inspect_elf"),
    "path": Json::string(path),
  })
  let obj = call_json_ffi(c_xtool_fs_op, req.stringify())
  {
    is_elf: get_bool_field(obj, "is_elf"),
    is_shared: get_bool_field(obj, "is_shared"),
    machine: get_int_field(obj, "machine").to_int(),
    has_native_activity_on_create: get_bool_field(
      obj, "has_native_activity_on_create",
    ),
  }
}

///|
pub fn exec(
  program : String,
  args : Array[String],
  cwd? : String,
  env? : Map[String, String],
) -> ExecOutput raise CoreError {
  let fields : Map[String, Json] = {
    "program": Json::string(program),
    "args": Json::array(args.map(fn(s) { Json::string(s) })),
  }
  if cwd is Some(c) {
    fields["cwd"] = Json::string(c)
  }
  if env is Some(e) {
    let env_obj : Map[String, Json] = Map([])
    for k, v in e {
      env_obj[k] = Json::string(v)
    }
    fields["env"] = Json::object(env_obj)
  }
  let obj = call_json_ffi(c_xtool_exec, Json::object(fields).stringify())
  {
    exit_code: get_int_field(obj, "exit_code"),
    stdout: get_string_field(obj, "stdout"),
    stderr: get_string_field(obj, "stderr"),
  }
}

///|
#derive(Debug, Eq)
pub(all) struct JsCapabilities {
  js_bundler : Bool
  css_bundler : Bool
  oxc_version : String
  rolldown_version : String
  lightningcss_version : String
  runtimes : Array[String]
  passes : Array[String]
}

///|
#derive(Debug, Eq)
pub(all) struct JsOptimizeStats {
  blit_rewritten : Int32
  oob_hoisted : Int32
  string_builder_rewritten : Int32
  bigint_divzero_pruned : Int32
  bigint_wraps_folded : Int32
  bigint_consts_hoisted : Int32
  esm_lowered : Bool
  minified : Bool
}

///|
#derive(Debug, Eq)
pub(all) struct JsOptimizeResult {
  runtime : String
  input_bytes : Int32
  output_bytes : Int32
  output_path : String?
  sourcemap_path : String?
  code : String?
  map : String?
  stats : JsOptimizeStats
}

///|
#derive(Debug, Eq)
pub(all) struct JsBundleChunk {
  file_name : String
  output_path : String?
  bytes : Int32
  is_lazy : Bool
}

///|
#derive(Debug, Eq)
pub(all) struct JsBakedAsset {
  id : String
  kind : String
  file : String
  ext : String
  derived_from : String
  width : Int32
  height : Int32
  bytes_len : Int32
  bytes_base64 : String?
}

///|
#derive(Debug, Eq)
pub(all) struct JsBundleResult {
  bytes : Int32
  output_path : String?
  sourcemap_path : String?
  code : String?
  map : String?
  css : String?
  chunks : Array[JsBundleChunk]
  assets : Array[JsBakedAsset]
  stats : JsOptimizeStats
  warnings : Array[String]
}

///|
#derive(Debug, Eq)
pub(all) struct CssProcessResult {
  input_bytes : Int32
  output_bytes : Int32
  output_path : String?
  sourcemap_path : String?
  code : String?
  map : String?
  warnings : Array[String]
}

///|
fn get_opt_string_field(obj : Map[String, Json], key : String) -> String? {
  match obj.get(key) {
    Some(String(s)) => Some(s)
    _ => None
  }
}

///|
fn get_string_array_field(
  obj : Map[String, Json],
  key : String,
) -> Array[String] {
  let out : Array[String] = []
  if obj.get(key) is Some(Array(items)) {
    for item in items {
      if item is String(s) {
        out.push(s)
      }
    }
  }
  out
}

///|
fn parse_js_optimize_stats(
  obj : Map[String, Json],
) -> JsOptimizeStats raise CoreError {
  guard obj.get("stats") is Some(Object(s)) else {
    raise CoreError("missing 'stats' object in xtool_core JS response")
  }
  {
    blit_rewritten: get_int_field(s, "blit_rewritten"),
    oob_hoisted: get_int_field(s, "oob_hoisted"),
    string_builder_rewritten: match s.get("string_builder_rewritten") {
      Some(Number(n, ..)) => n.to_int()
      _ => 0
    },
    bigint_divzero_pruned: get_int_field(s, "bigint_divzero_pruned"),
    bigint_wraps_folded: get_int_field(s, "bigint_wraps_folded"),
    bigint_consts_hoisted: get_int_field(s, "bigint_consts_hoisted"),
    esm_lowered: get_bool_field(s, "esm_lowered"),
    minified: get_bool_field(s, "minified"),
  }
}

///|
/// Queries compiled-in Oxc & Rolldown capabilities from `xtool_core`.
pub fn js_capabilities() -> JsCapabilities raise CoreError {
  let resp = c_xtool_js_capabilities()
  if resp.length() == 0 {
    raise CoreError("empty response from xtool_js_capabilities")
  }
  let text = @utf8.decode_lossy(resp[:])
  let parsed = @json.parse(text) catch {
    err => raise CoreError("invalid JSON from xtool_js_capabilities: \{err}")
  }
  guard parsed is Object(obj) else {
    raise CoreError("expected JSON object from xtool_js_capabilities")
  }
  {
    js_bundler: get_bool_field(obj, "js_bundler"),
    css_bundler: match obj.get("css_bundler") {
      Some(True) => true
      _ => false
    },
    oxc_version: get_opt_string_field(obj, "oxc_version").unwrap_or(""),
    rolldown_version: get_opt_string_field(obj, "rolldown_version").unwrap_or(
      "",
    ),
    lightningcss_version: get_opt_string_field(obj, "lightningcss_version").unwrap_or(
      "",
    ),
    runtimes: get_string_array_field(obj, "runtimes"),
    passes: get_string_array_field(obj, "passes"),
  }
}

///|
/// Runs the MoonBit-JS Oxc AST post-processing pipeline (`xtool_js_optimize`).
pub fn js_optimize(spec_json : String) -> JsOptimizeResult raise CoreError {
  let obj = call_json_ffi(c_xtool_js_optimize, spec_json)
  {
    runtime: get_string_field(obj, "runtime"),
    input_bytes: get_int_field(obj, "input_bytes"),
    output_bytes: get_int_field(obj, "output_bytes"),
    output_path: get_opt_string_field(obj, "output_path"),
    sourcemap_path: get_opt_string_field(obj, "sourcemap_path"),
    code: get_opt_string_field(obj, "code"),
    map: get_opt_string_field(obj, "map"),
    stats: parse_js_optimize_stats(obj),
  }
}

///|
fn parse_js_bundle_chunks(obj : Map[String, Json]) -> Array[JsBundleChunk] {
  let out : Array[JsBundleChunk] = []
  if obj.get("chunks") is Some(Array(items)) {
    for item in items {
      if item is Object(c) {
        let file_name = match c.get("file_name") {
          Some(String(s)) => s
          _ => continue
        }
        let bytes = match c.get("bytes") {
          Some(Number(n, ..)) => n.to_int()
          _ => 0
        }
        let is_lazy = match c.get("is_lazy") {
          Some(True) => true
          _ => false
        }
        out.push({
          file_name,
          output_path: get_opt_string_field(c, "output_path"),
          bytes,
          is_lazy,
        })
      }
    }
  }
  out
}

///|
fn parse_js_bundle_assets(obj : Map[String, Json]) -> Array[JsBakedAsset] {
  let out : Array[JsBakedAsset] = []
  if obj.get("assets") is Some(Array(items)) {
    for item in items {
      if item is Object(a) {
        let id = match a.get("id") {
          Some(String(s)) => s
          _ => continue
        }
        let kind = match a.get("kind") {
          Some(String(s)) => s
          _ => ""
        }
        let file = match a.get("file") {
          Some(String(s)) => s
          _ => ""
        }
        let ext = match a.get("ext") {
          Some(String(s)) => s
          _ => ""
        }
        let derived_from = match a.get("derived_from") {
          Some(String(s)) => s
          _ => ""
        }
        let width = match a.get("width") {
          Some(Number(n, ..)) => n.to_int()
          _ => 0
        }
        let height = match a.get("height") {
          Some(Number(n, ..)) => n.to_int()
          _ => 0
        }
        let bytes_len = match a.get("bytes_len") {
          Some(Number(n, ..)) => n.to_int()
          _ => 0
        }
        out.push({
          id,
          kind,
          file,
          ext,
          derived_from,
          width,
          height,
          bytes_len,
          bytes_base64: get_opt_string_field(a, "bytes_base64"),
        })
      }
    }
  }
  out
}

///|
/// Bundles a JS/TS entry with Rolldown + MoonBit-JS Oxc optimization (`xtool_js_bundle`).
pub fn js_bundle(spec_json : String) -> JsBundleResult raise CoreError {
  let obj = call_json_ffi(c_xtool_js_bundle, spec_json)
  {
    bytes: get_int_field(obj, "bytes"),
    output_path: get_opt_string_field(obj, "output_path"),
    sourcemap_path: get_opt_string_field(obj, "sourcemap_path"),
    code: get_opt_string_field(obj, "code"),
    map: get_opt_string_field(obj, "map"),
    css: get_opt_string_field(obj, "css"),
    chunks: parse_js_bundle_chunks(obj),
    assets: parse_js_bundle_assets(obj),
    stats: parse_js_optimize_stats(obj),
    warnings: get_string_array_field(obj, "warnings"),
  }
}

///|
/// Bundles, lowers, and minifies CSS via embedded Lightning CSS (`xtool_css_process`).
pub fn css_process(spec_json : String) -> CssProcessResult raise CoreError {
  let obj = call_json_ffi(c_xtool_css_process, spec_json)
  {
    input_bytes: get_int_field(obj, "input_bytes"),
    output_bytes: get_int_field(obj, "output_bytes"),
    output_path: get_opt_string_field(obj, "output_path"),
    sourcemap_path: get_opt_string_field(obj, "sourcemap_path"),
    code: get_opt_string_field(obj, "code"),
    map: get_opt_string_field(obj, "map"),
    warnings: get_string_array_field(obj, "warnings"),
  }
}
