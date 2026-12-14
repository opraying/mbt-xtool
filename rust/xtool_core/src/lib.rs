use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io::{self, BufReader, Cursor, Read, Write};
use std::os::raw::c_char;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::ptr;
use std::slice;

use flate2::write::GzEncoder;
use flate2::{Compression, GzBuilder};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, DateTime, ZipArchive, ZipWriter};

// ---------------------------------------------------------------------------
// ABI memory & slice helpers
// ---------------------------------------------------------------------------

unsafe fn slice_from_raw<'a>(ptr: *const u8, len: usize) -> Result<&'a [u8], &'static str> {
    if len == 0 {
        return Ok(&[]);
    }
    if ptr.is_null() {
        return Err("null input pointer with non-zero length");
    }
    Ok(unsafe { slice::from_raw_parts(ptr, len) })
}

fn into_raw_bytes(bytes: Vec<u8>, out_len: *mut usize) -> *mut u8 {
    if out_len.is_null() {
        return ptr::null_mut();
    }
    let boxed: Box<[u8]> = bytes.into_boxed_slice();
    let total_len = boxed.len();
    let raw_slice = Box::into_raw(boxed);
    unsafe {
        *out_len = total_len;
    }
    raw_slice as *mut u8
}

fn return_json<T: Serialize>(value: &T, out_len: *mut usize) -> *mut u8 {
    let json = serde_json::to_vec(value)
        .unwrap_or_else(|e| format!(r#"{{"ok":false,"error":"json serialize error: {e}"}}"#).into_bytes());
    into_raw_bytes(json, out_len)
}

#[derive(Serialize)]
struct ErrorResp<'a> {
    ok: bool,
    error: &'a str,
}

fn return_err(msg: &str, out_len: *mut usize) -> *mut u8 {
    return_json(&ErrorResp { ok: false, error: msg }, out_len)
}

/// Returns a null-terminated static C string identifying the crate version.
#[no_mangle]
pub extern "C" fn xtool_core_version() -> *const c_char {
    c"xtool_core/0.1.0".as_ptr()
}

/// Frees a buffer previously returned by any `xtool_*` function.
#[no_mangle]
pub extern "C" fn xtool_core_free(ptr: *mut u8, len: usize) {
    if ptr.is_null() {
        return;
    }
    unsafe {
        let slice_ptr = ptr::slice_from_raw_parts_mut(ptr, len);
        drop(Box::from_raw(slice_ptr));
    }
}

// ---------------------------------------------------------------------------
// SHA-256
// ---------------------------------------------------------------------------

#[derive(Serialize)]
struct Sha256OkResp {
    ok: bool,
    sha256: String,
}

/// Computes lowercase hex SHA-256 of the file at `path_ptr[..path_len]`.
#[no_mangle]
pub extern "C" fn xtool_sha256_file(
    path_ptr: *const u8,
    path_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    if out_len.is_null() {
        return ptr::null_mut();
    }
    let bytes = match unsafe { slice_from_raw(path_ptr, path_len) } {
        Ok(b) => b,
        Err(e) => return return_err(e, out_len),
    };
    let path_str = match std::str::from_utf8(bytes) {
        Ok(s) if !s.is_empty() => s,
        Ok(_) => return return_err("empty path", out_len),
        Err(e) => return return_err(&format!("invalid UTF-8 path: {e}"), out_len),
    };
    match sha256_file_impl(Path::new(path_str)) {
        Ok(hex) => return_json(&Sha256OkResp { ok: true, sha256: hex }, out_len),
        Err(e) => return_err(&e, out_len),
    }
}

fn sha256_file_impl(path: &Path) -> Result<String, String> {
    let file = File::open(path).map_err(|e| format!("open '{}': {e}", path.display()))?;
    let mut reader = BufReader::new(file);
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 65536];
    loop {
        let n = reader
            .read(&mut buf)
            .map_err(|e| format!("read '{}': {e}", path.display()))?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    let digest = hasher.finalize();
    Ok(hex_lower(&digest))
}

fn hex_lower(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

// ---------------------------------------------------------------------------
// Base64 & MD5 helpers (dependency-free)
// ---------------------------------------------------------------------------

fn decode_base64(input: &str) -> Result<Vec<u8>, String> {
    let mut out = Vec::with_capacity(input.len() * 3 / 4);
    let mut buf: u32 = 0;
    let mut bits: u8 = 0;
    let mut pad = 0usize;

    for b in input.bytes() {
        if b.is_ascii_whitespace() {
            continue;
        }
        if b == b'=' {
            pad += 1;
            continue;
        }
        if pad > 0 {
            return Err("invalid base64 padding".to_string());
        }
        let val = match b {
            b'A'..=b'Z' => b - b'A',
            b'a'..=b'z' => b - b'a' + 26,
            b'0'..=b'9' => b - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => return Err(format!("invalid base64 byte: 0x{b:02x}")),
        };
        buf = (buf << 6) | (val as u32);
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push(((buf >> bits) & 0xff) as u8);
        }
    }
    if pad > 2 {
        return Err("invalid base64 padding count".to_string());
    }
    Ok(out)
}

fn md5_hex(data: &[u8]) -> String {
    const S: [u32; 64] = [
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
        5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
        4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
        6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
    ];
    const K: [u32; 64] = [
        0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee,
        0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
        0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be,
        0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
        0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa,
        0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
        0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed,
        0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
        0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c,
        0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
        0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05,
        0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
        0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039,
        0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
        0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1,
        0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
    ];

    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut msg = Vec::with_capacity(data.len() + 72);
    msg.extend_from_slice(data);
    msg.push(0x80);
    while msg.len() % 64 != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_le_bytes());

    let mut a0: u32 = 0x67452301;
    let mut b0: u32 = 0xefcdab89;
    let mut c0: u32 = 0x98badcfe;
    let mut d0: u32 = 0x10325476;

    for chunk in msg.chunks_exact(64) {
        let mut m = [0u32; 16];
        for (i, w) in m.iter_mut().enumerate() {
            let off = i * 4;
            *w = u32::from_le_bytes([chunk[off], chunk[off + 1], chunk[off + 2], chunk[off + 3]]);
        }
        let mut a = a0;
        let mut b = b0;
        let mut c = c0;
        let mut d = d0;
        for i in 0..64 {
            let (f, g) = match i {
                0..=15 => ((b & c) | ((!b) & d), i),
                16..=31 => ((d & b) | ((!d) & c), (5 * i + 1) % 16),
                32..=47 => (b ^ c ^ d, (3 * i + 5) % 16),
                _ => (c ^ (b | (!d)), (7 * i) % 16),
            };
            let temp = d;
            d = c;
            c = b;
            let x = a.wrapping_add(f).wrapping_add(K[i]).wrapping_add(m[g]);
            b = b.wrapping_add(x.rotate_left(S[i]));
            a = temp;
        }
        a0 = a0.wrapping_add(a);
        b0 = b0.wrapping_add(b);
        c0 = c0.wrapping_add(c);
        d0 = d0.wrapping_add(d);
    }

    let mut digest = [0u8; 16];
    digest[0..4].copy_from_slice(&a0.to_le_bytes());
    digest[4..8].copy_from_slice(&b0.to_le_bytes());
    digest[8..12].copy_from_slice(&c0.to_le_bytes());
    digest[12..16].copy_from_slice(&d0.to_le_bytes());
    hex_lower(&digest)
}

// ---------------------------------------------------------------------------
// Shared content loader & path helpers
// ---------------------------------------------------------------------------

fn ensure_parent_dir(path: &Path) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("create_dir_all '{}': {e}", parent.display()))?;
        }
    }
    Ok(())
}

fn load_entry_bytes(
    src_path: Option<&str>,
    content_b64: Option<&str>,
    content_utf8: Option<&str>,
) -> Result<Vec<u8>, String> {
    let count = usize::from(src_path.is_some())
        + usize::from(content_b64.is_some())
        + usize::from(content_utf8.is_some());
    if count > 1 {
        return Err("entry must specify at most one of src_path, content_b64, content_utf8".to_string());
    }
    if let Some(p) = src_path {
        fs::read(p).map_err(|e| format!("read '{p}': {e}"))
    } else if let Some(b64) = content_b64 {
        decode_base64(b64)
    } else if let Some(text) = content_utf8 {
        Ok(text.as_bytes().to_vec())
    } else {
        Ok(Vec::new())
    }
}

fn fixed_zip_datetime() -> DateTime {
    DateTime::from_date_and_time(2024, 1, 1, 0, 0, 0).unwrap_or_default()
}

// ---------------------------------------------------------------------------
// ZIP packager (deterministic + exact alignment)
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct ZipEntrySpec {
    archive_path: String,
    #[serde(default)]
    src_path: Option<String>,
    #[serde(default)]
    content_b64: Option<String>,
    #[serde(default)]
    content_utf8: Option<String>,
    #[serde(default)]
    mode: Option<u32>,
    #[serde(default)]
    store: bool,
    #[serde(default)]
    align: u32,
}

#[derive(Deserialize)]
struct ZipPackSpec {
    out_path: String,
    #[serde(default)]
    merge_zips: Vec<String>,
    #[serde(default)]
    entries: Vec<ZipEntrySpec>,
}

#[derive(Serialize)]
struct OutPathOkResp {
    ok: bool,
    out_path: String,
}

#[no_mangle]
pub extern "C" fn xtool_zip_pack(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    if out_len.is_null() {
        return ptr::null_mut();
    }
    let bytes = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
        Ok(b) => b,
        Err(e) => return return_err(e, out_len),
    };
    let spec: ZipPackSpec = match serde_json::from_slice(bytes) {
        Ok(s) => s,
        Err(e) => return return_err(&format!("invalid zip spec JSON: {e}"), out_len),
    };
    match zip_pack_impl(spec) {
        Ok(out_path) => return_json(&OutPathOkResp { ok: true, out_path }, out_len),
        Err(e) => return_err(&e, out_len),
    }
}

fn zip_pack_impl(spec: ZipPackSpec) -> Result<String, String> {
    if spec.out_path.is_empty() {
        return Err("out_path must not be empty".to_string());
    }
    let out_path = PathBuf::from(&spec.out_path);
    ensure_parent_dir(&out_path)?;

    let override_names: BTreeSet<String> = spec
        .entries
        .iter()
        .map(|e| e.archive_path.trim_start_matches('/').to_string())
        .collect();

    let mut buffer = Cursor::new(Vec::new());
    {
        let mut writer = ZipWriter::new(&mut buffer);
        let fixed_dt = fixed_zip_datetime();

        for merge_path in &spec.merge_zips {
            let src_file =
                File::open(merge_path).map_err(|e| format!("open merge zip '{merge_path}': {e}"))?;
            let mut archive = ZipArchive::new(BufReader::new(src_file))
                .map_err(|e| format!("parse merge zip '{merge_path}': {e}"))?;
            for idx in 0..archive.len() {
                let mut entry = archive
                    .by_index(idx)
                    .map_err(|e| format!("read merge zip entry {idx}: {e}"))?;
                let name = entry.name().trim_start_matches('/').to_string();
                if name.is_empty() || entry.is_dir() || override_names.contains(&name) {
                    continue;
                }
                let mut data = Vec::new();
                entry
                    .read_to_end(&mut data)
                    .map_err(|e| format!("read merge zip '{name}': {e}"))?;
                let is_stored = entry.compression() == CompressionMethod::Stored
                    || name == "resources.arsc";
                let mut opts = SimpleFileOptions::default()
                    .last_modified_time(fixed_dt)
                    .unix_permissions(entry.unix_mode().unwrap_or(0o644) & 0o777);
                if is_stored {
                    opts = opts.compression_method(CompressionMethod::Stored);
                    if name.ends_with(".so") {
                        opts = opts.with_alignment(16384);
                    } else if name == "resources.arsc" {
                        opts = opts.with_alignment(4);
                    }
                } else {
                    opts = opts.compression_method(CompressionMethod::Deflated);
                }
                writer
                    .start_file(&name, opts)
                    .map_err(|e| format!("zip start_file '{name}': {e}"))?;
                writer
                    .write_all(&data)
                    .map_err(|e| format!("zip write '{name}': {e}"))?;
            }
        }

        for entry in &spec.entries {
            let name = entry.archive_path.trim_start_matches('/');
            if name.is_empty() {
                return Err("archive_path must not be empty".to_string());
            }
            if entry.align > u16::MAX as u32 {
                return Err(format!("align {} exceeds u16::MAX (65535)", entry.align));
            }
            let data = load_entry_bytes(
                entry.src_path.as_deref(),
                entry.content_b64.as_deref(),
                entry.content_utf8.as_deref(),
            )?;
            let mode = entry.mode.unwrap_or(0o644) & 0o777;
            let method = if entry.store {
                CompressionMethod::Stored
            } else {
                CompressionMethod::Deflated
            };
            let mut opts = SimpleFileOptions::default()
                .compression_method(method)
                .last_modified_time(fixed_dt)
                .unix_permissions(mode);
            if entry.align > 1 {
                opts = opts.with_alignment(entry.align as u16);
            }
            writer
                .start_file(name, opts)
                .map_err(|e| format!("zip start_file '{name}': {e}"))?;
            writer
                .write_all(&data)
                .map_err(|e| format!("zip write '{name}': {e}"))?;
        }

        writer
            .finish()
            .map_err(|e| format!("zip finish: {e}"))?;
    }

    fs::write(&out_path, buffer.into_inner())
        .map_err(|e| format!("write '{}': {e}", out_path.display()))?;
    Ok(spec.out_path)
}

// ---------------------------------------------------------------------------
// Zero-Docker .deb packager (ar + control.tar.gz + data.tar.gz)
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct DebEntrySpec {
    deb_path: String,
    #[serde(default)]
    src_path: Option<String>,
    #[serde(default)]
    content_utf8: Option<String>,
    #[serde(default)]
    content_b64: Option<String>,
    #[serde(default)]
    mode: Option<u32>,
}

#[derive(Deserialize)]
struct DebPackSpec {
    out_path: String,
    package: String,
    version: String,
    arch: String,
    #[serde(default = "default_maintainer")]
    maintainer: String,
    #[serde(default)]
    depends: String,
    #[serde(default = "default_description")]
    description: String,
    #[serde(default)]
    entries: Vec<DebEntrySpec>,
}

fn default_maintainer() -> String {
    "Unknown <unknown@example.com>".to_string()
}

fn default_description() -> String {
    "MoonBit application".to_string()
}

#[no_mangle]
pub extern "C" fn xtool_deb_pack(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    if out_len.is_null() {
        return ptr::null_mut();
    }
    let bytes = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
        Ok(b) => b,
        Err(e) => return return_err(e, out_len),
    };
    let spec: DebPackSpec = match serde_json::from_slice(bytes) {
        Ok(s) => s,
        Err(e) => return return_err(&format!("invalid deb spec JSON: {e}"), out_len),
    };
    match deb_pack_impl(spec) {
        Ok(out_path) => return_json(&OutPathOkResp { ok: true, out_path }, out_len),
        Err(e) => return_err(&e, out_len),
    }
}

fn normalize_rel_path(p: &str) -> Result<String, String> {
    let trimmed = p.trim().trim_start_matches("./").trim_start_matches('/');
    if trimmed.is_empty() {
        return Err("archive entry path must not be empty".to_string());
    }
    for seg in trimmed.split('/') {
        if seg.is_empty() || seg == "." || seg == ".." {
            return Err(format!("invalid archive entry path '{p}'"));
        }
    }
    Ok(trimmed.to_string())
}

fn append_tar_dir(builder: &mut tar::Builder<GzEncoder<Vec<u8>>>, path: &str) -> Result<(), String> {
    let mut header = tar::Header::new_gnu();
    header.set_entry_type(tar::EntryType::Directory);
    header.set_mode(0o755);
    header.set_size(0);
    header.set_mtime(0);
    header.set_uid(0);
    header.set_gid(0);
    header.set_username("root").ok();
    header.set_groupname("root").ok();
    builder
        .append_data(&mut header, path, io::empty())
        .map_err(|e| format!("tar dir '{path}': {e}"))
}

fn append_tar_file(
    builder: &mut tar::Builder<GzEncoder<Vec<u8>>>,
    path: &str,
    data: &[u8],
    mode: u32,
) -> Result<(), String> {
    let mut header = tar::Header::new_gnu();
    header.set_entry_type(tar::EntryType::Regular);
    header.set_mode(mode & 0o7777);
    header.set_size(data.len() as u64);
    header.set_mtime(0);
    header.set_uid(0);
    header.set_gid(0);
    header.set_username("root").ok();
    header.set_groupname("root").ok();
    builder
        .append_data(&mut header, path, data)
        .map_err(|e| format!("tar file '{path}': {e}"))
}

fn build_deterministic_targz<F>(write_fn: F) -> Result<Vec<u8>, String>
where
    F: FnOnce(&mut tar::Builder<GzEncoder<Vec<u8>>>) -> Result<(), String>,
{
    let gz = GzBuilder::new()
        .mtime(0)
        .write(Vec::new(), Compression::default());
    let mut builder = tar::Builder::new(gz);
    builder.mode(tar::HeaderMode::Deterministic);
    write_fn(&mut builder)?;
    let gz = builder
        .into_inner()
        .map_err(|e| format!("tar finish: {e}"))?;
    gz.finish().map_err(|e| format!("gzip finish: {e}"))
}

fn deb_pack_impl(spec: DebPackSpec) -> Result<String, String> {
    if spec.out_path.is_empty() {
        return Err("out_path must not be empty".to_string());
    }
    if spec.package.is_empty() {
        return Err("package must not be empty".to_string());
    }
    if spec.version.is_empty() {
        return Err("version must not be empty".to_string());
    }
    if spec.arch.is_empty() {
        return Err("arch must not be empty".to_string());
    }

    let out_path = PathBuf::from(&spec.out_path);
    ensure_parent_dir(&out_path)?;

    let mut files: BTreeMap<String, (Vec<u8>, u32)> = BTreeMap::new();
    let mut total_bytes: u64 = 0;

    for entry in &spec.entries {
        let rel = normalize_rel_path(&entry.deb_path)?;
        let data = load_entry_bytes(
            entry.src_path.as_deref(),
            entry.content_b64.as_deref(),
            entry.content_utf8.as_deref(),
        )?;
        let mode = entry.mode.unwrap_or(0o644) & 0o7777;
        total_bytes = total_bytes.saturating_add(data.len() as u64);
        files.insert(rel, (data, mode));
    }

    let mut md5sums = String::new();
    for (rel, (data, _)) in &files {
        md5sums.push_str(&md5_hex(data));
        md5sums.push_str("  ");
        md5sums.push_str(rel);
        md5sums.push('\n');
    }

    let installed_kib = ((total_bytes + 1023) / 1024).max(1);
    let mut desc_lines = spec.description.lines();
    let first_desc = desc_lines.next().unwrap_or("MoonBit application");
    let mut desc_formatted = first_desc.to_string();
    for line in desc_lines {
        desc_formatted.push('\n');
        if line.trim().is_empty() {
            desc_formatted.push_str(" .");
        } else {
            desc_formatted.push(' ');
            desc_formatted.push_str(line);
        }
    }

    let mut control = format!(
        "Package: {}\nVersion: {}\nArchitecture: {}\nMaintainer: {}\nInstalled-Size: {}\n",
        spec.package, spec.version, spec.arch, spec.maintainer, installed_kib
    );
    if !spec.depends.trim().is_empty() {
        control.push_str(&format!("Depends: {}\n", spec.depends.trim()));
    }
    control.push_str("Section: misc\nPriority: optional\n");
    control.push_str(&format!("Description: {desc_formatted}\n"));

    let control_targz = build_deterministic_targz(|builder| {
        append_tar_dir(builder, "./")?;
        append_tar_file(builder, "./control", control.as_bytes(), 0o644)?;
        append_tar_file(builder, "./md5sums", md5sums.as_bytes(), 0o644)?;
        Ok(())
    })?;

    let data_targz = build_deterministic_targz(|builder| {
        let mut dirs: BTreeSet<String> = BTreeSet::new();
        dirs.insert("./".to_string());
        for rel in files.keys() {
            let parts: Vec<&str> = rel.split('/').collect();
            let mut acc = String::from(".");
            for seg in &parts[..parts.len().saturating_sub(1)] {
                acc.push('/');
                acc.push_str(seg);
                dirs.insert(format!("{acc}/"));
            }
        }
        for d in &dirs {
            append_tar_dir(builder, d)?;
        }
        for (rel, (data, mode)) in &files {
            append_tar_file(builder, &format!("./{rel}"), data, *mode)?;
        }
        Ok(())
    })?;

    let mut ar_buf = Vec::new();
    {
        let mut ar_builder = ar::Builder::new(&mut ar_buf);
        let debian_binary = b"2.0\n";
        let mut hdr_bin = ar::Header::new(b"debian-binary".to_vec(), debian_binary.len() as u64);
        hdr_bin.set_mode(0o100644);
        hdr_bin.set_mtime(0);
        hdr_bin.set_uid(0);
        hdr_bin.set_gid(0);
        ar_builder
            .append(&hdr_bin, &debian_binary[..])
            .map_err(|e| format!("ar append debian-binary: {e}"))?;

        let mut hdr_ctl = ar::Header::new(b"control.tar.gz".to_vec(), control_targz.len() as u64);
        hdr_ctl.set_mode(0o100644);
        hdr_ctl.set_mtime(0);
        hdr_ctl.set_uid(0);
        hdr_ctl.set_gid(0);
        ar_builder
            .append(&hdr_ctl, &control_targz[..])
            .map_err(|e| format!("ar append control.tar.gz: {e}"))?;

        let mut hdr_data = ar::Header::new(b"data.tar.gz".to_vec(), data_targz.len() as u64);
        hdr_data.set_mode(0o100644);
        hdr_data.set_mtime(0);
        hdr_data.set_uid(0);
        hdr_data.set_gid(0);
        ar_builder
            .append(&hdr_data, &data_targz[..])
            .map_err(|e| format!("ar append data.tar.gz: {e}"))?;
    }

    fs::write(&out_path, ar_buf).map_err(|e| format!("write '{}': {e}", out_path.display()))?;
    Ok(spec.out_path)
}

// ---------------------------------------------------------------------------
// Deterministic .tar.gz packager
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct TarEntrySpec {
    archive_path: String,
    #[serde(default)]
    src_path: Option<String>,
    #[serde(default)]
    content_utf8: Option<String>,
    #[serde(default)]
    content_b64: Option<String>,
    #[serde(default)]
    mode: Option<u32>,
}

#[derive(Deserialize)]
struct TarGzPackSpec {
    out_path: String,
    #[serde(default)]
    entries: Vec<TarEntrySpec>,
}

#[no_mangle]
pub extern "C" fn xtool_targz_pack(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    if out_len.is_null() {
        return ptr::null_mut();
    }
    let bytes = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
        Ok(b) => b,
        Err(e) => return return_err(e, out_len),
    };
    let spec: TarGzPackSpec = match serde_json::from_slice(bytes) {
        Ok(s) => s,
        Err(e) => return return_err(&format!("invalid targz spec JSON: {e}"), out_len),
    };
    match targz_pack_impl(spec) {
        Ok(out_path) => return_json(&OutPathOkResp { ok: true, out_path }, out_len),
        Err(e) => return_err(&e, out_len),
    }
}

fn targz_pack_impl(spec: TarGzPackSpec) -> Result<String, String> {
    if spec.out_path.is_empty() {
        return Err("out_path must not be empty".to_string());
    }
    let out_path = PathBuf::from(&spec.out_path);
    ensure_parent_dir(&out_path)?;

    let mut files: BTreeMap<String, (Vec<u8>, u32)> = BTreeMap::new();
    for entry in &spec.entries {
        let rel = normalize_rel_path(&entry.archive_path)?;
        let data = load_entry_bytes(
            entry.src_path.as_deref(),
            entry.content_b64.as_deref(),
            entry.content_utf8.as_deref(),
        )?;
        let mode = entry.mode.unwrap_or(0o644) & 0o7777;
        files.insert(rel, (data, mode));
    }

    let targz = build_deterministic_targz(|builder| {
        let mut dirs: BTreeSet<String> = BTreeSet::new();
        for rel in files.keys() {
            let parts: Vec<&str> = rel.split('/').collect();
            let mut acc = String::new();
            for seg in &parts[..parts.len().saturating_sub(1)] {
                if !acc.is_empty() {
                    acc.push('/');
                }
                acc.push_str(seg);
                dirs.insert(format!("{acc}/"));
            }
        }
        for d in &dirs {
            append_tar_dir(builder, d)?;
        }
        for (rel, (data, mode)) in &files {
            append_tar_file(builder, rel, data, *mode)?;
        }
        Ok(())
    })?;

    fs::write(&out_path, targz).map_err(|e| format!("write '{}': {e}", out_path.display()))?;
    Ok(spec.out_path)
}

// ---------------------------------------------------------------------------
// Filesystem & Process helpers for pure-MoonBit Pack/
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum FsOpReq {
    Exists { path: String },
    IsDir { path: String },
    IsFile { path: String },
    MkdirAll { path: String },
    RemoveAll { path: String },
    ReadText { path: String },
    WriteText {
        path: String,
        content: String,
        #[serde(default)]
        mode: Option<u32>,
    },
    CopyFile {
        src: String,
        dst: String,
        #[serde(default)]
        mode: Option<u32>,
    },
    Chmod { path: String, mode: u32 },
    ListDir { path: String },
}

#[derive(Serialize)]
struct BoolResp {
    ok: bool,
    value: bool,
}

#[derive(Serialize)]
struct OkResp {
    ok: bool,
}

#[derive(Serialize)]
struct TextResp {
    ok: bool,
    text: String,
}

#[derive(Serialize)]
struct ListDirResp {
    ok: bool,
    entries: Vec<String>,
}

#[no_mangle]
pub extern "C" fn xtool_fs_op(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    if out_len.is_null() {
        return ptr::null_mut();
    }
    let bytes = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
        Ok(b) => b,
        Err(e) => return return_err(e, out_len),
    };
    let req: FsOpReq = match serde_json::from_slice(bytes) {
        Ok(r) => r,
        Err(e) => return return_err(&format!("invalid fs_op JSON: {e}"), out_len),
    };
    match req {
        FsOpReq::Exists { path } => {
            return_json(&BoolResp { ok: true, value: Path::new(&path).exists() }, out_len)
        }
        FsOpReq::IsDir { path } => {
            return_json(&BoolResp { ok: true, value: Path::new(&path).is_dir() }, out_len)
        }
        FsOpReq::IsFile { path } => {
            return_json(&BoolResp { ok: true, value: Path::new(&path).is_file() }, out_len)
        }
        FsOpReq::MkdirAll { path } => match fs::create_dir_all(&path) {
            Ok(()) => return_json(&OkResp { ok: true }, out_len),
            Err(e) => return_err(&format!("mkdir_all '{path}': {e}"), out_len),
        },
        FsOpReq::RemoveAll { path } => {
            let p = Path::new(&path);
            let res = if !p.exists() {
                Ok(())
            } else if p.is_dir() {
                fs::remove_dir_all(p)
            } else {
                fs::remove_file(p)
            };
            match res {
                Ok(()) => return_json(&OkResp { ok: true }, out_len),
                Err(e) => return_err(&format!("remove_all '{path}': {e}"), out_len),
            }
        }
        FsOpReq::ReadText { path } => match fs::read_to_string(&path) {
            Ok(text) => return_json(&TextResp { ok: true, text }, out_len),
            Err(e) => return_err(&format!("read_text '{path}': {e}"), out_len),
        },
        FsOpReq::WriteText { path, content, mode } => {
            let p = Path::new(&path);
            if let Err(e) = ensure_parent_dir(p) {
                return return_err(&e, out_len);
            }
            if let Err(e) = fs::write(p, content.as_bytes()) {
                return return_err(&format!("write_text '{path}': {e}"), out_len);
            }
            if let Some(m) = mode {
                if let Err(e) = set_unix_mode(p, m) {
                    return return_err(&e, out_len);
                }
            }
            return_json(&OkResp { ok: true }, out_len)
        }
        FsOpReq::CopyFile { src, dst, mode } => {
            let dst_p = Path::new(&dst);
            if let Err(e) = ensure_parent_dir(dst_p) {
                return return_err(&e, out_len);
            }
            if let Err(e) = fs::copy(&src, dst_p) {
                return return_err(&format!("copy_file '{src}' -> '{dst}': {e}"), out_len);
            }
            if let Some(m) = mode {
                if let Err(e) = set_unix_mode(dst_p, m) {
                    return return_err(&e, out_len);
                }
            }
            return_json(&OkResp { ok: true }, out_len)
        }
        FsOpReq::Chmod { path, mode } => match set_unix_mode(Path::new(&path), mode) {
            Ok(()) => return_json(&OkResp { ok: true }, out_len),
            Err(e) => return_err(&e, out_len),
        },
        FsOpReq::ListDir { path } => match fs::read_dir(&path) {
            Ok(rd) => {
                let mut entries = Vec::new();
                for item in rd.flatten() {
                    if let Some(name) = item.file_name().to_str() {
                        entries.push(name.to_string());
                    }
                }
                entries.sort();
                return_json(&ListDirResp { ok: true, entries }, out_len)
            }
            Err(e) => return_err(&format!("list_dir '{path}': {e}"), out_len),
        },
    }
}

#[cfg(unix)]
fn set_unix_mode(path: &Path, mode: u32) -> Result<(), String> {
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(path, fs::Permissions::from_mode(mode & 0o7777))
        .map_err(|e| format!("chmod '{}': {e}", path.display()))
}

#[cfg(not(unix))]
fn set_unix_mode(_path: &Path, _mode: u32) -> Result<(), String> {
    Ok(())
}

/// Reads raw file bytes; prefixes with 0x01 on success or 0x00 + UTF-8 error on failure.
#[no_mangle]
pub extern "C" fn xtool_read_bytes(
    path_ptr: *const u8,
    path_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    if out_len.is_null() {
        return ptr::null_mut();
    }
    let bytes = match unsafe { slice_from_raw(path_ptr, path_len) } {
        Ok(b) => b,
        Err(e) => {
            let mut v = vec![0u8];
            v.extend_from_slice(e.as_bytes());
            return into_raw_bytes(v, out_len);
        }
    };
    let path_str = match std::str::from_utf8(bytes) {
        Ok(s) if !s.is_empty() => s,
        Ok(_) => {
            let mut v = vec![0u8];
            v.extend_from_slice(b"empty path");
            return into_raw_bytes(v, out_len);
        }
        Err(e) => {
            let mut v = vec![0u8];
            v.extend_from_slice(format!("invalid UTF-8 path: {e}").as_bytes());
            return into_raw_bytes(v, out_len);
        }
    };
    match fs::read(path_str) {
        Ok(data) => {
            let mut v = Vec::with_capacity(1 + data.len());
            v.push(1u8);
            v.extend_from_slice(&data);
            into_raw_bytes(v, out_len)
        }
        Err(e) => {
            let mut v = vec![0u8];
            v.extend_from_slice(format!("read '{path_str}': {e}").as_bytes());
            into_raw_bytes(v, out_len)
        }
    }
}

/// Writes raw file bytes; returns JSON `{"ok":true}` or `{"ok":false,"error":"..."}`.
#[no_mangle]
pub extern "C" fn xtool_write_bytes(
    path_ptr: *const u8,
    path_len: usize,
    data_ptr: *const u8,
    data_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    if out_len.is_null() {
        return ptr::null_mut();
    }
    let path_bytes = match unsafe { slice_from_raw(path_ptr, path_len) } {
        Ok(b) => b,
        Err(e) => return return_err(e, out_len),
    };
    let data = match unsafe { slice_from_raw(data_ptr, data_len) } {
        Ok(b) => b,
        Err(e) => return return_err(e, out_len),
    };
    let path_str = match std::str::from_utf8(path_bytes) {
        Ok(s) if !s.is_empty() => s,
        Ok(_) => return return_err("empty path", out_len),
        Err(e) => return return_err(&format!("invalid UTF-8 path: {e}"), out_len),
    };
    let p = Path::new(path_str);
    if let Err(e) = ensure_parent_dir(p) {
        return return_err(&e, out_len);
    }
    match fs::write(p, data) {
        Ok(()) => return_json(&OkResp { ok: true }, out_len),
        Err(e) => return_err(&format!("write '{path_str}': {e}"), out_len),
    }
}

#[derive(Deserialize)]
struct ExecReq {
    program: String,
    #[serde(default)]
    args: Vec<String>,
    #[serde(default)]
    cwd: Option<String>,
    #[serde(default)]
    env: Option<BTreeMap<String, String>>,
}

#[derive(Serialize)]
struct ExecResp {
    ok: bool,
    exit_code: i32,
    stdout: String,
    stderr: String,
}

#[no_mangle]
pub extern "C" fn xtool_exec(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    if out_len.is_null() {
        return ptr::null_mut();
    }
    let bytes = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
        Ok(b) => b,
        Err(e) => return return_err(e, out_len),
    };
    let req: ExecReq = match serde_json::from_slice(bytes) {
        Ok(r) => r,
        Err(e) => return return_err(&format!("invalid exec JSON: {e}"), out_len),
    };
    if req.program.is_empty() {
        return return_err("program must not be empty", out_len);
    }
    let mut cmd = Command::new(&req.program);
    cmd.args(&req.args);
    if let Some(cwd) = &req.cwd {
        if !cwd.is_empty() {
            cmd.current_dir(cwd);
        }
    }
    if let Some(env_map) = &req.env {
        for (k, v) in env_map {
            cmd.env(k, v);
        }
    }
    match cmd.output() {
        Ok(out) => {
            let exit_code = out.status.code().unwrap_or(-1);
            let stdout = String::from_utf8_lossy(&out.stdout).into_owned();
            let stderr = String::from_utf8_lossy(&out.stderr).into_owned();
            return_json(
                &ExecResp {
                    ok: true,
                    exit_code,
                    stdout,
                    stderr,
                },
                out_len,
            )
        }
        Err(e) => return_err(&format!("spawn '{}': {e}", req.program), out_len),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn md5_rfc1321_vectors() {
        assert_eq!(md5_hex(b""), "d41d8cd98f00b204e9800998ecf8427e");
        assert_eq!(md5_hex(b"abc"), "900150983cd24fb0d6963f7d28e17f72");
        assert_eq!(
            md5_hex(b"message digest"),
            "f96b697d7cb7938d525a2f31aaf161d0"
        );
    }

    #[test]
    fn base64_roundtrip() {
        assert_eq!(decode_base64("aGVsbG8=").unwrap(), b"hello");
        assert_eq!(decode_base64("YWJjZA==").unwrap(), b"abcd");
        assert_eq!(decode_base64("").unwrap(), b"");
    }

    #[test]
    fn zip_16kb_alignment() {
        let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .join("scratchpad")
            .join("rust_unit_zip");
        fs::create_dir_all(&dir).unwrap();
        let zip_path = dir.join("test_align.zip");
        let spec = ZipPackSpec {
            out_path: zip_path.to_string_lossy().into_owned(),
            merge_zips: vec![],
            entries: vec![
                ZipEntrySpec {
                    archive_path: "AndroidManifest.xml".to_string(),
                    src_path: None,
                    content_b64: None,
                    content_utf8: Some("manifest".to_string()),
                    mode: Some(0o644),
                    store: false,
                    align: 0,
                },
                ZipEntrySpec {
                    archive_path: "lib/arm64-v8a/libhello.so".to_string(),
                    src_path: None,
                    content_b64: None,
                    content_utf8: Some("\x7fELFhello".to_string()),
                    mode: Some(0o755),
                    store: true,
                    align: 16384,
                },
            ],
        };
        zip_pack_impl(spec).unwrap();
        let f = File::open(&zip_path).unwrap();
        let mut archive = ZipArchive::new(f).unwrap();
        let so = archive.by_name("lib/arm64-v8a/libhello.so").unwrap();
        assert_eq!(so.compression(), CompressionMethod::Stored);
        assert_eq!(so.data_start() % 16384, 0);
        assert_eq!(so.unix_mode(), Some(0o100755));
        let _ = fs::remove_dir_all(&dir);
    }
}
