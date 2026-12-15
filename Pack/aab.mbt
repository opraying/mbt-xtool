///|
/// Zero-Gradle, zero-bundletool Android App Bundle (`.aab`) packager.
/// Uses `aapt2 link --proto-format`, pure-MoonBit protobuf encoding for
/// `BundleConfig.pb` and `base/native.pb`, and JDK `jarsigner` for Google Play signing.

///|
fn pb_varint(out : Array[Byte], value : UInt64) -> Unit {
  let mut v = value
  while v >= 0x80UL {
    out.push(((v & 0x7FUL) | 0x80UL).to_byte())
    v = v >> 7
  }
  out.push(v.to_byte())
}

///|
fn pb_bytes(out : Array[Byte], field : Int32, data : Bytes) -> Unit {
  pb_varint(out, (field.to_uint64() << 3) | 2UL)
  pb_varint(out, data.length().to_uint64())
  for b in data {
    out.push(b)
  }
}

///|
fn pb_enum(out : Array[Byte], field : Int32, value : UInt64) -> Unit {
  pb_varint(out, field.to_uint64() << 3)
  pb_varint(out, value)
}

///|
fn str_to_ascii_bytes(s : String) -> Bytes {
  let out : Array[Byte] = []
  for ch in s {
    out.push((ch.to_int() & 0xFF).to_byte())
  }
  Bytes::from_array(out[:])
}

///|
/// Encodes Google Play `BundleConfig.pb` (`bundletool.version = "1.18.1"`,
/// plus `optimizations.uncompress_native_libraries { enabled: true, alignment: PAGE_ALIGNMENT_16K }`
/// so Google Play generates 16 KiB-aligned split APKs required on Android 15+).
pub fn encode_bundle_config_pb(
  uncompressed_globs~ : Array[String] = [],
) -> Bytes {
  let bundletool : Array[Byte] = []
  pb_bytes(bundletool, 2, str_to_ascii_bytes("1.18.1"))
  let config : Array[Byte] = []
  pb_bytes(config, 1, Bytes::from_array(bundletool[:]))
  // Field 2: Optimizations { field 2: UncompressNativeLibraries { enabled = true (1), alignment = PAGE_ALIGNMENT_16K (2) } }
  let uncomp_native : Array[Byte] = []
  pb_enum(uncomp_native, 1, 1UL)
  pb_enum(uncomp_native, 2, 2UL)
  let optimizations : Array[Byte] = []
  pb_bytes(optimizations, 2, Bytes::from_array(uncomp_native[:]))
  pb_bytes(config, 2, Bytes::from_array(optimizations[:]))
  if !uncompressed_globs.is_empty() {
    let comp : Array[Byte] = []
    for g in uncompressed_globs {
      pb_bytes(comp, 1, str_to_ascii_bytes(g))
    }
    pb_bytes(config, 3, Bytes::from_array(comp[:]))
  }
  Bytes::from_array(config[:])
}

///|
/// Encodes `base/native.pb` (`NativeLibraries` protobuf) mapping each ABI
/// directory (`lib/<abi>`) to its `AbiAlias` enum so Google Play generates
/// per-ABI splits automatically.
pub fn encode_native_pb(abis : Array[String]) -> Bytes raise PackError {
  let libs : Array[Byte] = []
  for abi in abis {
    let alias_id : UInt64 = match abi {
      "armeabi-v7a" => 2UL
      "arm64-v8a" => 3UL
      "x86" => 4UL
      "x86_64" => 5UL
      other => raise PackError("Unsupported Android AAB ABI '\{other}'")
    }
    let abi_msg : Array[Byte] = []
    pb_enum(abi_msg, 1, alias_id)
    let targeting : Array[Byte] = []
    pb_bytes(targeting, 1, Bytes::from_array(abi_msg[:]))
    let dir_msg : Array[Byte] = []
    pb_bytes(dir_msg, 1, str_to_ascii_bytes("lib/\{abi}"))
    pb_bytes(dir_msg, 2, Bytes::from_array(targeting[:]))
    pb_bytes(libs, 1, Bytes::from_array(dir_msg[:]))
  }
  Bytes::from_array(libs[:])
}

///|
fn collect_dir_files_rel(
  root : String,
  rel_prefix : String,
  out : Array[(String, String)],
) -> Unit raise PackError {
  let entries = @CoreFfi.fs_list_dir(root) catch {
    err => raise PackError("list_dir '\{root}': \{err}")
  }
  entries.sort()
  for name in entries {
    let full = join_path(root, name)
    let rel = if rel_prefix.is_empty() { name } else { "\{rel_prefix}/\{name}" }
    if (@CoreFfi.fs_is_dir(full) catch { _ => false }) {
      collect_dir_files_rel(full, rel, out)
    } else if (@CoreFfi.fs_is_file(full) catch { _ => false }) {
      out.push((full, rel))
    }
  }
}

///|
fn discover_jarsigner_bin(keytool_path : String) -> String {
  let exe = if is_windows_host() { "jarsigner.exe" } else { "jarsigner" }
  if keytool_path.contains("/") || keytool_path.contains("\\") {
    let norm = keytool_path.replace_all(old="\\", new="/")
    match norm.rev_find("/") {
      Some(i) => {
        let cand = join_path(norm.clamped_view(start=0, end=i).to_owned(), exe)
        if (@CoreFfi.fs_is_file(cand) catch { _ => false }) {
          return cand
        }
      }
      None => ()
    }
  }
  match find_in_path("jarsigner") {
    Some(p) => p
    None => exe
  }
}

///|
/// Packs and JAR-signs a Google Play-ready Android App Bundle (`.aab`)
/// without Gradle or `bundletool`.
pub fn pack_android_aab(spec : AndroidPackSpec) -> PackOutput raise PackError {
  pack_android_aab_with_options(spec)
}

///|
/// Packs and JAR-signs a single-ABI or multi-ABI Google Play Android App Bundle
/// (`.aab`) with optional custom `AndroidManifest.xml` XML AST merging.
pub fn pack_android_aab_with_options(
  spec : AndroidPackSpec,
  extra_abi_slices~ : Array[AndroidAbiSlice] = [],
  custom_manifest_xml~ : String? = None,
) -> PackOutput raise PackError {
  let (lib_slug, slices) = validate_android_pack_slices(spec, extra_abi_slices)
  let all_abis : Array[String] = []
  for s in slices {
    all_abis.push(s.abi)
  }
  let tools = discover_android_tools(spec)
  let aab_name = if spec.apk_name.trim().is_empty() {
    "\{lib_slug}.aab"
  } else if spec.apk_name.has_suffix(".aab") {
    validate_filename_segment(spec.apk_name, "Android aab_name")
  } else if spec.apk_name.has_suffix(".apk") {
    validate_filename_segment(
      spec.apk_name
      .clamped_view(start=0, end=spec.apk_name.length() - 4)
      .to_owned() +
      ".aab",
      "Android aab_name",
    )
  } else {
    validate_filename_segment("\{spec.apk_name}.aab", "Android aab_name")
  }

  @CoreFfi.fs_mkdir_all(spec.out_dir) catch {
    err => raise PackError("mkdir '\{spec.out_dir}': \{err}")
  }
  let stage_dir = join_path(spec.out_dir, ".aab-stage-\{lib_slug}")
  @CoreFfi.fs_remove_all(stage_dir) catch {
    _ => ()
  }
  @CoreFfi.fs_mkdir_all(stage_dir) catch {
    err => raise PackError("mkdir '\{stage_dir}': \{err}")
  }

  let mut resolved_res_dir = spec.res_dir
  if resolved_res_dir is None {
    if spec.icon_png is Some(png) && !png.is_empty() {
      let gen_res = join_path(stage_dir, "res")
      let _ = generate_icons(
        IconGenerateSpec::new(src_png=png, android_res_dir=Some(gen_res)),
      )
      resolved_res_dir = Some(gen_res)
    }
  }
  let effective_spec : AndroidPackSpec = { ..spec, res_dir: resolved_res_dir, }

  let manifest_xml = match custom_manifest_xml {
    Some(raw) if !raw.trim().is_empty() =>
      merge_android_manifest_xml(raw, effective_spec)
    _ => render_android_manifest(effective_spec)
  }
  let manifest_path = join_path(stage_dir, "AndroidManifest.xml")
  @CoreFfi.fs_write_text(manifest_path, manifest_xml, mode=420) catch {
    err => raise PackError("write AndroidManifest.xml: \{err}")
  }

  let proto_zip = join_path(stage_dir, "proto.zip")
  let link_args : Array[String] = [
    "link",
    "--proto-format",
    "-o",
    proto_zip,
    "--manifest",
    manifest_path,
    "-I",
    tools.android_jar,
  ]
  if resolved_res_dir is Some(rd) && !rd.is_empty() {
    let compiled_res = join_path(stage_dir, "compiled_res.zip")
    run_checked(tools.aapt2, ["compile", "--dir", rd, "-o", compiled_res])
    |> ignore
    link_args.push(compiled_res)
  }
  if spec.assets_dir is Some(ad) && !ad.is_empty() {
    link_args.push("-A")
    link_args.push(ad)
  }
  run_checked(tools.aapt2, link_args) |> ignore

  let proto_unpacked = join_path(stage_dir, "proto-unpacked")
  @CoreFfi.fs_extract_zip(proto_zip, proto_unpacked) catch {
    err => raise PackError("extract aapt2 proto archive: \{err}")
  }

  let zip_entries : Array[Json] = []

  // 1. BundleConfig.pb and base/native.pb
  let bundle_cfg_path = join_path(stage_dir, "BundleConfig.pb")
  @CoreFfi.fs_write_bytes(
    bundle_cfg_path,
    encode_bundle_config_pb(uncompressed_globs=[
      "**.mp3", "**.mp4", "**.ogg", "**.wav", "**.webm",
    ]),
  ) catch {
    err => raise PackError("write BundleConfig.pb: \{err}")
  }
  zip_entries.push(
    Json::object({
      "archive_path": Json::string("BundleConfig.pb"),
      "src_path": Json::string(bundle_cfg_path),
      "mode": Json::number(420.0),
      "store": Json::boolean(false),
      "align": Json::number(0.0),
    }),
  )

  let native_pb_path = join_path(stage_dir, "native.pb")
  @CoreFfi.fs_write_bytes(native_pb_path, encode_native_pb(all_abis)) catch {
    err => raise PackError("write native.pb: \{err}")
  }
  zip_entries.push(
    Json::object({
      "archive_path": Json::string("base/native.pb"),
      "src_path": Json::string(native_pb_path),
      "mode": Json::number(420.0),
      "store": Json::boolean(false),
      "align": Json::number(0.0),
    }),
  )

  // 2. Map proto-format linked outputs into AAB `base/` module layout
  let proto_files : Array[(String, String)] = []
  collect_dir_files_rel(proto_unpacked, "", proto_files)
  for pair in proto_files {
    let (src_full, rel) = pair
    let dst_rel = if rel == "AndroidManifest.xml" {
      "base/manifest/AndroidManifest.xml"
    } else {
      "base/\{rel}"
    }
    zip_entries.push(
      Json::object({
        "archive_path": Json::string(dst_rel),
        "src_path": Json::string(src_full),
        "mode": Json::number(420.0),
        "store": Json::boolean(false),
        "align": Json::number(0.0),
      }),
    )
  }

  // 3. DEX bytecode under base/dex/
  let dex_files : Array[String] = []
  if !spec.java_inputs.is_empty() {
    let dex_dir = join_path(stage_dir, "dex")
    @CoreFfi.fs_mkdir_all(dex_dir) catch {
      err => raise PackError("mkdir '\{dex_dir}': \{err}")
    }
    let d8_args : Array[String] = [
      "--lib",
      tools.android_jar,
      "--min-api",
      "\{spec.min_sdk}",
      "--output",
      dex_dir,
    ]
    for inp in spec.java_inputs {
      d8_args.push(inp)
    }
    let d8_bin = match tools.d8 {
      Some(b) => b
      None => raise PackError("Android 'd8' not found for Java/Kotlin inputs")
    }
    run_checked(d8_bin, d8_args) |> ignore
    let dex_names = @CoreFfi.fs_list_dir(dex_dir) catch {
      err => raise PackError("list_dir '\{dex_dir}': \{err}")
    }
    dex_names.sort_by(fn(a, b) {
      let da = parse_dex_order(a)
      let db = parse_dex_order(b)
      if da != db {
        da - db
      } else {
        lex_compare(a, b)
      }
    })
    for name in dex_names {
      if name.has_suffix(".dex") {
        dex_files.push(join_path(dex_dir, name))
      }
    }
  }
  for extra_dex in spec.dex_paths {
    dex_files.push(extra_dex)
  }
  for i, dex_path in dex_files {
    let dex_name = if i == 0 { "classes.dex" } else { "classes\{i + 1}.dex" }
    zip_entries.push(
      Json::object({
        "archive_path": Json::string("base/dex/\{dex_name}"),
        "src_path": Json::string(dex_path),
        "mode": Json::number(420.0),
        "store": Json::boolean(false),
        "align": Json::number(0.0),
      }),
    )
  }

  // 4. Native shared libraries under base/lib/<abi>/ (all ABI slices)
  for slice in slices {
    zip_entries.push(
      Json::object({
        "archive_path": Json::string("base/lib/\{slice.abi}/lib\{lib_slug}.so"),
        "src_path": Json::string(slice.native_lib_path),
        "mode": Json::number(493.0),
        "store": Json::boolean(false),
        "align": Json::number(0.0),
      }),
    )
    for extra_lib in slice.extra_native_libs {
      let (src, raw_name) = extra_lib
      let lib_name = validate_rel_path(raw_name)
      zip_entries.push(
        Json::object({
          "archive_path": Json::string("base/lib/\{slice.abi}/\{lib_name}"),
          "src_path": Json::string(src),
          "mode": Json::number(493.0),
          "store": Json::boolean(false),
          "align": Json::number(0.0),
        }),
      )
    }
  }

  let final_aab = join_path(spec.out_dir, aab_name)
  let _ = @CoreFfi.fs_remove_all(final_aab) catch { _ => () }
  let zip_spec = Json::object({
    "out_path": Json::string(final_aab),
    "entries": Json::array(zip_entries),
  })
  let _ = @CoreFfi.zip_pack(zip_spec.stringify()) catch {
    err => raise PackError("zip_pack AAB: \{err}")
  }

  // 5. JAR-sign the AAB via JDK jarsigner (Play Store upload signature)
  let ks_path = resolve_keystore(spec, tools.keytool)
  let jarsigner = discover_jarsigner_bin(tools.keytool)
  let sign_env : Map[String, String] = {
    "XTOOL_KS_PASS": spec.keystore_pass,
    "XTOOL_KEY_PASS": spec.key_pass,
  }
  // Let JDK jarsigner auto-select the signature algorithm matching the keystore key
  // (RSA -> SHA256withRSA, EC -> SHA256withECDSA) so modern ECDSA Play keys work.
  run_checked(
    jarsigner,
    [
      "-digestalg",
      "SHA-256",
      "-keystore",
      ks_path,
      "-storepass:env",
      "XTOOL_KS_PASS",
      "-keypass:env",
      "XTOOL_KEY_PASS",
      final_aab,
      spec.key_alias,
    ],
    env=sign_env,
  )
  |> ignore

  @CoreFfi.fs_remove_all(stage_dir) catch {
    _ => ()
  }

  let sha256 = @CoreFfi.sha256_file(final_aab) catch {
    err => raise PackError("sha256 '\{final_aab}': \{err}")
  }
  { artifact_path: final_aab, format: "android-aab", sha256, extra_files: [], }
}
