///|
/// Serialized configuration read by the `MOON_CC`/`ar`/`ranlib` shim at build time.
#derive(Eq, Debug)
pub(all) struct ShimManifest {
  target_id : String
  dumpmachine : String
  cc_bin : String
  ar_bin : String
  cc_prefix_args : Array[String]
  common_flags : Array[String]
  compile_flags : Array[String]
  runtime_c_flags : Array[String]
  link_flags : Array[String]
  strip_flags : Array[String]
  strip_flag_pairs : Array[String]
  stub_libs : Array[String]
  ccache_bin : String
  compat_env_c_flags : Array[String]
  log_file : String
}

///|
pub impl Show for ShimManifest with fn output(self, logger) {
  logger.write_string("ShimManifest(")
  logger.write_string(self.target_id)
  logger.write_string(" -> ")
  logger.write_string(self.cc_bin)
  logger.write_string(")")
}

///|
fn json_str_array_field(obj : Map[String, Json], key : String) -> Array[String] {
  let out : Array[String] = []
  match obj.get(key) {
    Some(Array(items)) =>
      for item in items {
        if item is String(s) {
          out.push(s)
        }
      }
    _ => ()
  }
  out
}

///|
fn json_str_field(obj : Map[String, Json], key : String) -> String? {
  match obj.get(key) {
    Some(String(s)) => Some(s)
    _ => None
  }
}

///|
/// Serializes a `ShimManifest` to a JSON string.
pub fn shim_manifest_to_json(m : ShimManifest) -> String {
  let obj : Map[String, Json] = {
    "target_id": Json::string(m.target_id),
    "dumpmachine": Json::string(m.dumpmachine),
    "cc_bin": Json::string(m.cc_bin),
    "ar_bin": Json::string(m.ar_bin),
    "cc_prefix_args": Json::array(m.cc_prefix_args.map(Json::string)),
    "common_flags": Json::array(m.common_flags.map(Json::string)),
    "compile_flags": Json::array(m.compile_flags.map(Json::string)),
    "runtime_c_flags": Json::array(m.runtime_c_flags.map(Json::string)),
    "link_flags": Json::array(m.link_flags.map(Json::string)),
    "strip_flags": Json::array(m.strip_flags.map(Json::string)),
    "strip_flag_pairs": Json::array(m.strip_flag_pairs.map(Json::string)),
    "stub_libs": Json::array(m.stub_libs.map(Json::string)),
    "ccache_bin": Json::string(m.ccache_bin),
    "compat_env_c_flags": Json::array(m.compat_env_c_flags.map(Json::string)),
    "log_file": Json::string(m.log_file),
  }
  Json::object(obj).stringify(indent=2)
}

///|
/// Parses a `ShimManifest` from JSON text, returning `None` if invalid or missing required fields.
pub fn shim_manifest_from_json(raw : String) -> ShimManifest? {
  let parsed = @json.parse(raw) catch { _ => return None }
  guard parsed is Object(obj) else { return None }
  guard json_str_field(obj, "target_id") is Some(target_id) else { return None }
  guard json_str_field(obj, "cc_bin") is Some(cc_bin) && cc_bin.length() > 0 else {
    return None
  }
  Some({
    target_id,
    dumpmachine: json_str_field(obj, "dumpmachine").unwrap_or(""),
    cc_bin,
    ar_bin: json_str_field(obj, "ar_bin").unwrap_or("ar"),
    cc_prefix_args: json_str_array_field(obj, "cc_prefix_args"),
    common_flags: json_str_array_field(obj, "common_flags"),
    compile_flags: json_str_array_field(obj, "compile_flags"),
    runtime_c_flags: json_str_array_field(obj, "runtime_c_flags"),
    link_flags: json_str_array_field(obj, "link_flags"),
    strip_flags: json_str_array_field(obj, "strip_flags"),
    strip_flag_pairs: json_str_array_field(obj, "strip_flag_pairs"),
    stub_libs: json_str_array_field(obj, "stub_libs"),
    ccache_bin: json_str_field(obj, "ccache_bin").unwrap_or(""),
    compat_env_c_flags: json_str_array_field(obj, "compat_env_c_flags"),
    log_file: json_str_field(obj, "log_file").unwrap_or(""),
  })
}
