use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io::{self, BufReader, Cursor, Read, Write};
use std::os::raw::c_char;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::ptr;
use std::slice;

use flate2::write::GzEncoder;
use flate2::{Compress, Compression, FlushCompress, GzBuilder};
use image::imageops::FilterType;
use image::{DynamicImage, ImageFormat};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, DateTime, ZipArchive, ZipWriter};

mod apple_pack;
mod apple_sign;
mod crypto_net;
mod ios_devices;
mod js;
mod pe_manifest;
mod winappsdk;
mod xip_extract;
mod xwin_install;

pub use apple_pack::{xtool_macho_lipo, xtool_pack_dmg, xtool_pack_pkg};
pub use apple_sign::{xtool_apple_notarize, xtool_apple_sign, xtool_apple_verify_info};
pub use crypto_net::{
    xtool_crypto_ed25519_keygen, xtool_crypto_ed25519_sign, xtool_crypto_ed25519_verify,
    xtool_crypto_es256_sign, xtool_crypto_es256_verify, xtool_crypto_p256_keygen,
    xtool_gzip_compress, xtool_http_request, xtool_md5_hex, xtool_sha1_bytes,
    xtool_udp_discover_recv, xtool_udp_send_to,
};
pub use ios_devices::xtool_ios_devices;
pub use js::{xtool_css_process, xtool_js_bundle, xtool_js_capabilities, xtool_js_optimize};
pub use pe_manifest::xtool_pe_embed_manifest;
pub use winappsdk::xtool_winappsdk_install;
pub use xip_extract::xtool_xip_extract;
pub use xwin_install::xtool_xwin_install;

// ---------------------------------------------------------------------------
// ABI memory & slice helpers
// ---------------------------------------------------------------------------

pub(crate) unsafe fn slice_from_raw<'a>(ptr: *const u8, len: usize) -> Result<&'a [u8], &'static str> {
    if len == 0 {
        return Ok(&[]);
    }
    if ptr.is_null() {
        return Err("null input pointer with non-zero length");
    }
    Ok(unsafe { slice::from_raw_parts(ptr, len) })
}

pub(crate) fn into_raw_bytes(bytes: Vec<u8>, out_len: *mut usize) -> *mut u8 {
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

pub(crate) fn return_json<T: Serialize>(value: &T, out_len: *mut usize) -> *mut u8 {
    let json = serde_json::to_vec(value).unwrap_or_else(|e| {
        serde_json::json!({
            "ok": false,
            "error": format!("json serialize error: {e}")
        })
        .to_string()
        .into_bytes()
    });
    into_raw_bytes(json, out_len)
}

#[derive(Serialize)]
struct ErrorResp<'a> {
    ok: bool,
    error: &'a str,
}

pub(crate) fn return_err(msg: &str, out_len: *mut usize) -> *mut u8 {
    return_json(&ErrorResp { ok: false, error: msg }, out_len)
}

fn panic_payload_string(payload: Box<dyn std::any::Any + Send>) -> String {
    if let Some(s) = payload.downcast_ref::<&str>() {
        (*s).to_string()
    } else if let Some(s) = payload.downcast_ref::<String>() {
        s.clone()
    } else {
        "unknown panic".to_string()
    }
}

pub(crate) fn ffi_guard<F: FnOnce() -> *mut u8>(out_len: *mut usize, f: F) -> *mut u8 {
    if out_len.is_null() {
        return ptr::null_mut();
    }
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)) {
        Ok(p) => p,
        Err(payload) => return_err(
            &format!("internal panic in xtool_core: {}", panic_payload_string(payload)),
            out_len,
        ),
    }
}

pub(crate) fn ffi_guard_bin<F: FnOnce() -> *mut u8>(out_len: *mut usize, f: F) -> *mut u8 {
    if out_len.is_null() {
        return ptr::null_mut();
    }
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)) {
        Ok(p) => p,
        Err(payload) => {
            let mut v = vec![0u8];
            v.extend_from_slice(
                format!("internal panic in xtool_core: {}", panic_payload_string(payload)).as_bytes(),
            );
            into_raw_bytes(v, out_len)
        }
    }
}

/// Returns a null-terminated static C string identifying the crate version.
#[no_mangle]
pub extern "C" fn xtool_core_version() -> *const c_char {
    concat!("xtool_core/", env!("CARGO_PKG_VERSION"), "\0").as_ptr() as *const c_char
}

/// Frees a buffer previously returned by any `xtool_*` function.
#[no_mangle]
pub extern "C" fn xtool_core_free(ptr: *mut u8, len: usize) {
    if ptr.is_null() {
        return;
    }
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| unsafe {
        let slice_ptr = ptr::slice_from_raw_parts_mut(ptr, len);
        drop(Box::from_raw(slice_ptr));
    }));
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
    ffi_guard(out_len, || {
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
    })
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

pub(crate) fn sha256_hex_bytes(data: &[u8]) -> String {
    hex_lower(&Sha256::digest(data))
}

fn encode_base64(input: &[u8]) -> String {
    const TABLE: &[u8; 64] =
        b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(((input.len() + 2) / 3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((n >> 18) & 0x3f) as usize] as char);
        out.push(TABLE[((n >> 12) & 0x3f) as usize] as char);
        out.push(if chunk.len() > 1 {
            TABLE[((n >> 6) & 0x3f) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TABLE[(n & 0x3f) as usize] as char
        } else {
            '='
        });
    }
    out
}

fn xml_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            _ => out.push(ch),
        }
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

pub(crate) fn md5_hex(data: &[u8]) -> String {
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

pub(crate) fn ensure_parent_dir(path: &Path) -> Result<(), String> {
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
    #[serde(default)]
    symlink_target: Option<String>,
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

#[derive(Serialize)]
struct OutPathShaResp {
    ok: bool,
    out_path: String,
    sha256: String,
}

#[no_mangle]
pub extern "C" fn xtool_zip_pack(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    ffi_guard(out_len, || {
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
    })
}

fn zip_pack_impl(spec: ZipPackSpec) -> Result<String, String> {
    if spec.out_path.is_empty() {
        return Err("out_path must not be empty".to_string());
    }
    let out_path = PathBuf::from(&spec.out_path);
    ensure_parent_dir(&out_path)?;

    let mut override_names: BTreeSet<String> = BTreeSet::new();
    let mut validated_entries: Vec<(&ZipEntrySpec, String)> = Vec::with_capacity(spec.entries.len());
    for entry in &spec.entries {
        let clean = normalize_rel_path(&entry.archive_path)?;
        override_names.insert(clean.clone());
        validated_entries.push((entry, clean));
    }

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
                if entry.is_dir() {
                    continue;
                }
                let name = normalize_rel_path(entry.name())?;
                if override_names.contains(&name) {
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

        for (entry, name) in validated_entries {
            if let Some(ref link_target) = entry.symlink_target {
                let opts = SimpleFileOptions::default()
                    .compression_method(CompressionMethod::Stored)
                    .last_modified_time(fixed_dt);
                writer
                    .add_symlink(&name, link_target, opts)
                    .map_err(|e| format!("zip add_symlink '{name}': {e}"))?;
                continue;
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
                .start_file(&name, opts)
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
    ffi_guard(out_len, || {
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
    })
}

fn normalize_rel_path(p: &str) -> Result<String, String> {
    if p.contains('\0') || p.contains('\\') {
        return Err(format!("invalid character in archive entry path '{p}'"));
    }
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

fn validate_single_line_control_field(value: &str, field: &str) -> Result<(), String> {
    if value.contains('\n') || value.contains('\r') || value.contains('\0') {
        return Err(format!("deb {field} must not contain newlines or NUL"));
    }
    Ok(())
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
    validate_single_line_control_field(&spec.package, "package")?;
    validate_single_line_control_field(&spec.version, "version")?;
    validate_single_line_control_field(&spec.arch, "arch")?;
    validate_single_line_control_field(&spec.maintainer, "maintainer")?;
    validate_single_line_control_field(&spec.depends, "depends")?;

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
    ffi_guard(out_len, || {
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
    })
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
    IsSymlink { path: String },
    ReadLink { path: String },
    Symlink { target: String, dst: String },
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
    Rename { src: String, dst: String },
    InspectElf { path: String },
    ExtractZip { zip_path: String, out_dir: String },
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

#[derive(Serialize)]
struct InspectElfResp {
    ok: bool,
    is_elf: bool,
    is_shared: bool,
    machine: u16,
    has_native_activity_on_create: bool,
}

#[no_mangle]
pub extern "C" fn xtool_fs_op(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    ffi_guard(out_len, || {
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
            FsOpReq::IsSymlink { path } => {
                let is_sym = fs::symlink_metadata(&path)
                    .map(|m| m.file_type().is_symlink())
                    .unwrap_or(false);
                return_json(&BoolResp { ok: true, value: is_sym }, out_len)
            }
            FsOpReq::ReadLink { path } => match fs::read_link(&path) {
                Ok(target) => return_json(
                    &TextResp {
                        ok: true,
                        text: target.to_string_lossy().to_string(),
                    },
                    out_len,
                ),
                Err(e) => return_err(&format!("read_link '{path}': {e}"), out_len),
            },
            FsOpReq::Symlink { target, dst } => {
                let dst_p = Path::new(&dst);
                if let Err(e) = ensure_parent_dir(dst_p) {
                    return return_err(&e, out_len);
                }
                if fs::symlink_metadata(dst_p).is_ok() {
                    let _ = fs::remove_file(dst_p);
                }
                #[cfg(unix)]
                let res = std::os::unix::fs::symlink(&target, dst_p);
                #[cfg(windows)]
                let res = {
                    let target_p = dst_p
                        .parent()
                        .map(|p| p.join(&target))
                        .unwrap_or_else(|| PathBuf::from(&target));
                    if target_p.is_dir() {
                        std::os::windows::fs::symlink_dir(&target, dst_p)
                    } else {
                        std::os::windows::fs::symlink_file(&target, dst_p)
                    }
                };
                match res {
                    Ok(()) => return_json(&OkResp { ok: true }, out_len),
                    Err(e) => return_err(&format!("symlink '{target}' -> '{dst}': {e}"), out_len),
                }
            }
            FsOpReq::MkdirAll { path } => match fs::create_dir_all(&path) {
                Ok(()) => return_json(&OkResp { ok: true }, out_len),
                Err(e) => return_err(&format!("mkdir_all '{path}': {e}"), out_len),
            },
            FsOpReq::RemoveAll { path } => {
                let p = Path::new(&path);
                let res = match fs::symlink_metadata(p) {
                    Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
                    Err(e) => Err(e),
                    Ok(meta) if meta.file_type().is_dir() => fs::remove_dir_all(p),
                    Ok(_) => fs::remove_file(p),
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
            #[cfg(unix)]
            let write_res: io::Result<()> = if let Some(m) = mode {
                use std::os::unix::fs::OpenOptionsExt;
                fs::OpenOptions::new()
                    .write(true)
                    .create(true)
                    .truncate(true)
                    .mode(m & 0o7777)
                    .open(p)
                    .and_then(|mut f| f.write_all(content.as_bytes()))
            } else {
                fs::write(p, content.as_bytes())
            };
            #[cfg(not(unix))]
            let write_res: io::Result<()> = fs::write(p, content.as_bytes());
            if let Err(e) = write_res {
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
            let src_p = Path::new(&src);
            let dst_p = Path::new(&dst);
            if let Ok(meta) = fs::symlink_metadata(dst_p) {
                if meta.file_type().is_symlink() {
                    let _ = fs::remove_file(dst_p);
                }
            }
            if let (Ok(cs), Ok(cd)) = (fs::canonicalize(src_p), fs::canonicalize(dst_p)) {
                if cs == cd {
                    return return_json(&OkResp { ok: true }, out_len);
                }
            }
            if let Err(e) = ensure_parent_dir(dst_p) {
                return return_err(&e, out_len);
            }
            if let Err(e) = fs::copy(src_p, dst_p) {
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
        FsOpReq::Rename { src, dst } => {
            let src_p = Path::new(&src);
            let dst_p = Path::new(&dst);
            if let Err(e) = ensure_parent_dir(dst_p) {
                return return_err(&e, out_len);
            }
            match fs::rename(src_p, dst_p) {
                Ok(()) => return_json(&OkResp { ok: true }, out_len),
                Err(_) => {
                    let _ = fs::remove_file(dst_p);
                    match fs::rename(src_p, dst_p) {
                        Ok(()) => return_json(&OkResp { ok: true }, out_len),
                        Err(e) => return_err(&format!("rename '{src}' -> '{dst}': {e}"), out_len),
                    }
                }
            }
        }
        FsOpReq::InspectElf { path } => match inspect_elf_file(Path::new(&path)) {
            Ok(resp) => return_json(&resp, out_len),
            Err(e) => return_err(&e, out_len),
        },
        FsOpReq::ExtractZip { zip_path, out_dir } => {
            match extract_zip_safe(Path::new(&zip_path), Path::new(&out_dir)) {
                Ok(()) => return_json(&OkResp { ok: true }, out_len),
                Err(e) => return_err(&e, out_len),
            }
        }
    }
    })
}

pub(crate) fn ieee_crc32(data: &[u8]) -> u32 {
    let mut crc: u32 = 0xFFFF_FFFF;
    for &b in data {
        crc ^= b as u32;
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
        }
    }
    !crc
}

fn inspect_elf_file(path: &Path) -> Result<InspectElfResp, String> {
    let bytes = fs::read(path).map_err(|e| format!("read ELF '{}': {e}", path.display()))?;
    // Ignore tiny synthetic text stubs like "\x7fELF_FAKE_SO" that lack a real ELF32/ELF64 EI_CLASS header
    if bytes.len() < 52 || &bytes[0..4] != b"\x7fELF" || (bytes[4] != 1 && bytes[4] != 2) {
        return Ok(InspectElfResp {
            ok: true,
            is_elf: false,
            is_shared: false,
            machine: 0,
            has_native_activity_on_create: false,
        });
    }
    let elf = goblin::elf::Elf::parse(&bytes)
        .map_err(|e| format!("parse ELF '{}': {e}", path.display()))?;
    let has_native_activity_on_create = elf.dynsyms.iter().any(|sym| {
        !sym.is_import()
            && sym.st_shndx != 0
            && elf
                .dynstrtab
                .get_at(sym.st_name)
                .map(|n| n == "ANativeActivity_onCreate")
                .unwrap_or(false)
    });
    Ok(InspectElfResp {
        ok: true,
        is_elf: true,
        is_shared: elf.header.e_type == goblin::elf::header::ET_DYN,
        machine: elf.header.e_machine,
        has_native_activity_on_create,
    })
}

fn extract_zip_safe(zip_path: &Path, out_dir: &Path) -> Result<(), String> {
    let f = File::open(zip_path)
        .map_err(|e| format!("open zip '{}': {e}", zip_path.display()))?;
    let mut archive = ZipArchive::new(BufReader::new(f))
        .map_err(|e| format!("parse zip '{}': {e}", zip_path.display()))?;
    fs::create_dir_all(out_dir)
        .map_err(|e| format!("mkdir '{}': {e}", out_dir.display()))?;
    for i in 0..archive.len() {
        let mut entry = archive
            .by_index(i)
            .map_err(|e| format!("read zip entry {i}: {e}"))?;
        let raw_name = entry.name().replace('\\', "/");
        let trimmed = raw_name.trim_end_matches('/');
        if trimmed.is_empty() {
            continue;
        }
        let rel = normalize_rel_path(trimmed)?;
        let dst = out_dir.join(&rel);
        if entry.is_dir() {
            fs::create_dir_all(&dst)
                .map_err(|e| format!("mkdir '{}': {e}", dst.display()))?;
            continue;
        }
        ensure_parent_dir(&dst)?;
        let mut buf = Vec::new();
        entry
            .read_to_end(&mut buf)
            .map_err(|e| format!("extract '{rel}': {e}"))?;
        fs::write(&dst, &buf).map_err(|e| format!("write '{}': {e}", dst.display()))?;
        if let Some(mode) = entry.unix_mode() {
            if mode & 0o111 != 0 {
                set_unix_mode(&dst, 0o755)?;
            }
        }
    }
    Ok(())
}

#[cfg(unix)]
pub(crate) fn set_unix_mode(path: &Path, mode: u32) -> Result<(), String> {
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(path, fs::Permissions::from_mode(mode & 0o7777))
        .map_err(|e| format!("chmod '{}': {e}", path.display()))
}

#[cfg(not(unix))]
pub(crate) fn set_unix_mode(_path: &Path, _mode: u32) -> Result<(), String> {
    Ok(())
}

/// Reads raw file bytes; prefixes with 0x01 on success or 0x00 + UTF-8 error on failure.
#[no_mangle]
pub extern "C" fn xtool_read_bytes(
    path_ptr: *const u8,
    path_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    ffi_guard_bin(out_len, || {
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
    })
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
    ffi_guard(out_len, || {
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
    })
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
    ffi_guard(out_len, || {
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
    })
}

// ---------------------------------------------------------------------------
// Cross-platform app icon generator (.ico, .icns, Android, Web, iOS)
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct IconGenerateSpec {
    src_png: String,
    #[serde(default)]
    ico_path: Option<String>,
    #[serde(default)]
    icns_path: Option<String>,
    #[serde(default)]
    android_res_dir: Option<String>,
    #[serde(default)]
    web_dir: Option<String>,
    #[serde(default)]
    ios_icon_dir: Option<String>,
    #[serde(default)]
    msix_icon_dir: Option<String>,
    #[serde(default)]
    linux_icon_256_path: Option<String>,
}

#[derive(Serialize)]
struct IconGenerateResp {
    ok: bool,
    files: Vec<String>,
}

#[no_mangle]
pub extern "C" fn xtool_icon_generate(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    ffi_guard(out_len, || {
        let bytes = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let spec: IconGenerateSpec = match serde_json::from_slice(bytes) {
            Ok(s) => s,
            Err(e) => return return_err(&format!("invalid icon spec JSON: {e}"), out_len),
        };
        match icon_generate_impl(spec) {
            Ok(files) => return_json(&IconGenerateResp { ok: true, files }, out_len),
            Err(e) => return_err(&e, out_len),
        }
    })
}

fn render_png_size(
    src_rgba: &image::RgbaImage,
    size: u32,
    cache: &mut BTreeMap<u32, Vec<u8>>,
) -> Result<Vec<u8>, String> {
    if let Some(existing) = cache.get(&size) {
        return Ok(existing.clone());
    }
    let resized = image::imageops::resize(src_rgba, size, size, FilterType::Lanczos3);
    let mut png_bytes = Vec::new();
    DynamicImage::ImageRgba8(resized)
        .write_to(&mut Cursor::new(&mut png_bytes), ImageFormat::Png)
        .map_err(|e| format!("encode PNG {size}x{size}: {e}"))?;
    cache.insert(size, png_bytes.clone());
    Ok(png_bytes)
}

fn build_ico_bytes(
    src_rgba: &image::RgbaImage,
    sizes: &[u32],
    cache: &mut BTreeMap<u32, Vec<u8>>,
) -> Result<Vec<u8>, String> {
    let mut frames = Vec::with_capacity(sizes.len());
    for &sz in sizes {
        let png = render_png_size(src_rgba, sz, cache)?;
        frames.push((sz, png));
    }

    let mut out = Vec::new();
    // ICONDIR: reserved(2)=0, type(2)=1 (ICO), count(2)
    out.extend_from_slice(&[0u8, 0u8, 1u8, 0u8]);
    out.extend_from_slice(&(frames.len() as u16).to_le_bytes());

    let mut offset: usize = 6 + frames.len() * 16;
    for (sz, png) in &frames {
        let dim = if *sz >= 256 { 0u8 } else { *sz as u8 };
        out.push(dim); // bWidth
        out.push(dim); // bHeight
        out.push(0); // bColorCount
        out.push(0); // bReserved
        out.extend_from_slice(&1u16.to_le_bytes()); // wPlanes
        out.extend_from_slice(&32u16.to_le_bytes()); // wBitCount
        out.extend_from_slice(&(png.len() as u32).to_le_bytes()); // dwBytesInRes
        out.extend_from_slice(&(offset as u32).to_le_bytes()); // dwImageOffset
        offset += png.len();
    }
    for (_, png) in &frames {
        out.extend_from_slice(png);
    }
    Ok(out)
}

fn build_icns_bytes(
    src_rgba: &image::RgbaImage,
    cache: &mut BTreeMap<u32, Vec<u8>>,
) -> Result<Vec<u8>, String> {
    const CHUNKS: &[(&[u8; 4], u32)] = &[
        (b"icp4", 16),
        (b"icp5", 32),
        (b"icp6", 64),
        (b"ic07", 128),
        (b"ic08", 256),
        (b"ic09", 512),
        (b"ic10", 1024),
    ];
    let mut body = Vec::new();
    for &(tag, sz) in CHUNKS {
        let png = render_png_size(src_rgba, sz, cache)?;
        let chunk_len = (8 + png.len()) as u32;
        body.extend_from_slice(tag);
        body.extend_from_slice(&chunk_len.to_be_bytes());
        body.extend_from_slice(&png);
    }
    let total_len = (8 + body.len()) as u32;
    let mut out = Vec::with_capacity(total_len as usize);
    out.extend_from_slice(b"icns");
    out.extend_from_slice(&total_len.to_be_bytes());
    out.extend_from_slice(&body);
    Ok(out)
}

fn write_icon_file(path: &Path, data: &[u8], files: &mut Vec<String>) -> Result<(), String> {
    ensure_parent_dir(path)?;
    fs::write(path, data).map_err(|e| format!("write '{}': {e}", path.display()))?;
    files.push(path.to_string_lossy().into_owned());
    Ok(())
}

fn icon_generate_impl(spec: IconGenerateSpec) -> Result<Vec<String>, String> {
    if spec.src_png.is_empty() {
        return Err("src_png must not be empty".to_string());
    }
    let raw = fs::read(&spec.src_png).map_err(|e| format!("read '{}': {e}", spec.src_png))?;
    let img = image::load_from_memory_with_format(&raw, ImageFormat::Png)
        .map_err(|e| format!("decode PNG '{}': {e}", spec.src_png))?;
    let src_rgba = img.to_rgba8();

    let mut cache: BTreeMap<u32, Vec<u8>> = BTreeMap::new();
    let mut files = Vec::new();

    if let Some(ico_path) = spec.ico_path.as_deref().filter(|s| !s.is_empty()) {
        let bytes = build_ico_bytes(&src_rgba, &[16, 24, 32, 48, 64, 128, 256], &mut cache)?;
        write_icon_file(Path::new(ico_path), &bytes, &mut files)?;
    }

    if let Some(icns_path) = spec.icns_path.as_deref().filter(|s| !s.is_empty()) {
        let bytes = build_icns_bytes(&src_rgba, &mut cache)?;
        write_icon_file(Path::new(icns_path), &bytes, &mut files)?;
    }

    if let Some(android_dir) = spec.android_res_dir.as_deref().filter(|s| !s.is_empty()) {
        const ANDROID_SIZES: &[(&str, u32)] = &[
            ("mipmap-mdpi/ic_launcher.png", 48),
            ("mipmap-hdpi/ic_launcher.png", 72),
            ("mipmap-xhdpi/ic_launcher.png", 96),
            ("mipmap-xxhdpi/ic_launcher.png", 144),
            ("mipmap-xxxhdpi/ic_launcher.png", 192),
        ];
        let base = Path::new(android_dir);
        for &(rel, sz) in ANDROID_SIZES {
            let png = render_png_size(&src_rgba, sz, &mut cache)?;
            write_icon_file(&base.join(rel), &png, &mut files)?;
        }
    }

    if let Some(web_dir) = spec.web_dir.as_deref().filter(|s| !s.is_empty()) {
        let base = Path::new(web_dir);
        let favicon = build_ico_bytes(&src_rgba, &[16, 32, 48], &mut cache)?;
        write_icon_file(&base.join("favicon.ico"), &favicon, &mut files)?;
        for &(name, sz) in &[
            ("apple-touch-icon.png", 180u32),
            ("icon-192.png", 192u32),
            ("icon-512.png", 512u32),
        ] {
            let png = render_png_size(&src_rgba, sz, &mut cache)?;
            write_icon_file(&base.join(name), &png, &mut files)?;
        }
    }

    if let Some(ios_dir) = spec.ios_icon_dir.as_deref().filter(|s| !s.is_empty()) {
        const IOS_SIZES: &[(&str, u32)] = &[
            ("AppIcon-60x60@2x.png", 120),
            ("AppIcon-60x60@3x.png", 180),
            ("AppIcon-76x76@2x.png", 152),
            ("AppIcon-83.5x83.5@2x.png", 167),
            ("AppIcon-1024x1024.png", 1024),
        ];
        let base = Path::new(ios_dir);
        for &(name, sz) in IOS_SIZES {
            let png = render_png_size(&src_rgba, sz, &mut cache)?;
            write_icon_file(&base.join(name), &png, &mut files)?;
        }
    }

    if let Some(msix_dir) = spec.msix_icon_dir.as_deref().filter(|s| !s.is_empty()) {
        const MSIX_SIZES: &[(&str, u32)] = &[
            ("StoreLogo.png", 50),
            ("Square44x44Logo.png", 44),
            ("Square150x150Logo.png", 150),
        ];
        let base = Path::new(msix_dir);
        for &(name, sz) in MSIX_SIZES {
            let png = render_png_size(&src_rgba, sz, &mut cache)?;
            write_icon_file(&base.join(name), &png, &mut files)?;
        }
    }

    if let Some(linux_path) = spec
        .linux_icon_256_path
        .as_deref()
        .filter(|s| !s.is_empty())
    {
        let png = render_png_size(&src_rgba, 256, &mut cache)?;
        write_icon_file(Path::new(linux_path), &png, &mut files)?;
    }

    Ok(files)
}

// ---------------------------------------------------------------------------
// Zero-SDK Windows MSIX packager (AppxManifest + AppxBlockMap + Content_Types)
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct MsixEntrySpec {
    msix_path: String,
    #[serde(default)]
    src_path: Option<String>,
    #[serde(default)]
    content_utf8: Option<String>,
    #[serde(default)]
    content_b64: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
struct MsixPackageDep {
    name: String,
    min_version: String,
    #[serde(default)]
    publisher: String,
}

#[derive(Deserialize)]
struct MsixPackSpec {
    out_path: String,
    identity_name: String,
    publisher: String,
    version: String,
    arch: String,
    #[serde(default)]
    display_name: String,
    #[serde(default)]
    publisher_display_name: String,
    #[serde(default)]
    description: String,
    executable: String,
    #[serde(default)]
    capabilities: Vec<String>,
    #[serde(default)]
    min_os: String,
    #[serde(default)]
    max_version_tested: String,
    #[serde(default)]
    package_dependencies: Vec<MsixPackageDep>,
    #[serde(default)]
    entries: Vec<MsixEntrySpec>,
}

#[no_mangle]
pub extern "C" fn xtool_msix_pack(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    ffi_guard(out_len, || {
        let bytes = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let spec: MsixPackSpec = match serde_json::from_slice(bytes) {
            Ok(s) => s,
            Err(e) => return return_err(&format!("invalid msix spec JSON: {e}"), out_len),
        };
        match msix_pack_impl(spec) {
            Ok((out_path, sha256)) => {
                return_json(&OutPathShaResp { ok: true, out_path, sha256 }, out_len)
            }
            Err(e) => return_err(&e, out_len),
        }
    })
}

fn normalize_msix_version(version: &str) -> Result<String, String> {
    let base = version.trim().split(&['-', '+'][..]).next().unwrap_or("");
    if base.is_empty() {
        return Err("version must not be empty".to_string());
    }
    let raw_parts: Vec<&str> = base.split('.').collect();
    if raw_parts.is_empty() || raw_parts.len() > 4 {
        return Err(format!("invalid MSIX version '{version}'"));
    }
    let mut parts = [0u16; 4];
    for (idx, part) in raw_parts.iter().enumerate() {
        parts[idx] = part
            .parse::<u16>()
            .map_err(|_| format!("invalid MSIX version component '{part}' in '{version}'"))?;
    }
    Ok(format!("{}.{}.{}.{}", parts[0], parts[1], parts[2], parts[3]))
}

fn normalize_msix_arch(arch: &str) -> Result<&'static str, String> {
    match arch.trim() {
        "x64" | "x86_64" | "amd64" => Ok("x64"),
        "arm64" | "aarch64" => Ok("arm64"),
        "x86" | "i686" => Ok("x86"),
        "neutral" => Ok("neutral"),
        other => Err(format!("unsupported MSIX arch '{other}'")),
    }
}

fn msix_content_type_for_ext(ext: &str) -> &'static str {
    match ext {
        "xml" => "application/xml",
        "png" => "image/png",
        "ico" => "image/x-icon",
        "exe" | "dll" => "application/x-msdownload",
        "json" => "application/json",
        "txt" | "md" => "text/plain",
        _ => "application/octet-stream",
    }
}

fn build_appx_manifest(
    spec: &MsixPackSpec,
    version_4part: &str,
    arch: &str,
) -> String {
    let display_name = if spec.display_name.is_empty() {
        &spec.identity_name
    } else {
        &spec.display_name
    };
    let pub_display = if spec.publisher_display_name.is_empty() {
        &spec.publisher
    } else {
        &spec.publisher_display_name
    };
    let description = if spec.description.is_empty() {
        display_name
    } else {
        &spec.description
    };
    let exe = spec.executable.trim_start_matches(&['/', '\\'][..]).replace('/', "\\");

    let mut base_caps: BTreeSet<String> = BTreeSet::new();
    let mut uap_caps: BTreeSet<String> = BTreeSet::new();
    let mut rescap_caps: BTreeSet<String> = BTreeSet::new();
    let mut device_caps: BTreeSet<String> = BTreeSet::new();

    for cap in &spec.capabilities {
        let c = cap.trim();
        if c.is_empty() {
            continue;
        }
        // Ignore capabilities invalid in MSIX CT_Capabilities XSD
        if matches!(c, "toastNotifications" | "graphicsCapture") {
            continue;
        }
        if let Some(rest) = c.strip_prefix("rescap:") {
            if !rest.is_empty() {
                rescap_caps.insert(rest.to_string());
            }
        } else if let Some(rest) = c.strip_prefix("uap:") {
            if !rest.is_empty() {
                uap_caps.insert(rest.to_string());
            }
        } else if let Some(rest) = c.strip_prefix("device:") {
            if !rest.is_empty() {
                device_caps.insert(rest.to_string());
            }
        } else if matches!(
            c,
            "runFullTrust"
                | "allowElevation"
                | "broadFileSystemAccess"
                | "packageManagement"
                | "packageQuery"
                | "confirmAppClose"
                | "unvirtualizedResources"
        ) {
            rescap_caps.insert(c.to_string());
        } else if matches!(
            c,
            "documentsLibrary"
                | "picturesLibrary"
                | "videosLibrary"
                | "musicLibrary"
                | "removableStorage"
                | "appointments"
                | "contacts"
        ) {
            uap_caps.insert(c.to_string());
        } else if matches!(
            c,
            "webcam"
                | "microphone"
                | "location"
                | "bluetooth"
                | "proximity"
                | "humaninterfacedevice"
                | "usb"
                | "serialcommunication"
                | "pointOfService"
        ) {
            device_caps.insert(c.to_string());
        } else {
            base_caps.insert(c.to_string());
        }
    }

    // Microsoft MSIX XSD requires strict element order:
    // <Capability> -> <uap:Capability> -> <rescap:Capability> -> <DeviceCapability>
    let mut caps_xml = String::new();
    for c in &base_caps {
        caps_xml.push_str(&format!("    <Capability Name=\"{}\" />\n", xml_escape(c)));
    }
    for c in &uap_caps {
        caps_xml.push_str(&format!(
            "    <uap:Capability Name=\"{}\" />\n",
            xml_escape(c)
        ));
    }
    for c in &rescap_caps {
        caps_xml.push_str(&format!(
            "    <rescap:Capability Name=\"{}\" />\n",
            xml_escape(c)
        ));
    }
    for c in &device_caps {
        caps_xml.push_str(&format!(
            "    <DeviceCapability Name=\"{}\" />\n",
            xml_escape(c)
        ));
    }

    let capabilities_block = if caps_xml.is_empty() {
        "  <Capabilities />\n".to_string()
    } else {
        format!("  <Capabilities>\n{caps_xml}  </Capabilities>\n")
    };

    let min_os_4part = if spec.min_os.trim().is_empty() {
        "10.0.17763.0".to_string()
    } else {
        normalize_msix_version(&spec.min_os).unwrap_or_else(|_| "10.0.17763.0".to_string())
    };
    let max_ver_4part = if spec.max_version_tested.trim().is_empty() {
        "10.0.26100.0".to_string()
    } else {
        normalize_msix_version(&spec.max_version_tested)
            .unwrap_or_else(|_| "10.0.26100.0".to_string())
    };
    let mut pkg_deps_xml = String::new();
    for dep in &spec.package_dependencies {
        if dep.name.trim().is_empty() || dep.min_version.trim().is_empty() {
            continue;
        }
        let dep_ver = normalize_msix_version(&dep.min_version)
            .unwrap_or_else(|_| dep.min_version.trim().to_string());
        if dep.publisher.trim().is_empty() {
            pkg_deps_xml.push_str(&format!(
                "\n    <PackageDependency Name=\"{}\" MinVersion=\"{}\" />",
                xml_escape(dep.name.trim()),
                xml_escape(&dep_ver),
            ));
        } else {
            pkg_deps_xml.push_str(&format!(
                "\n    <PackageDependency Name=\"{}\" MinVersion=\"{}\" Publisher=\"{}\" />",
                xml_escape(dep.name.trim()),
                xml_escape(&dep_ver),
                xml_escape(dep.publisher.trim()),
            ));
        }
    }

    format!(
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n\
<Package\n\
  xmlns=\"http://schemas.microsoft.com/appx/manifest/foundation/windows10\"\n\
  xmlns:uap=\"http://schemas.microsoft.com/appx/manifest/uap/windows10\"\n\
  xmlns:rescap=\"http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities\"\n\
  IgnorableNamespaces=\"uap rescap\">\n\
  <Identity\n\
    Name=\"{identity_name}\"\n\
    Publisher=\"{publisher}\"\n\
    Version=\"{version_4part}\"\n\
    ProcessorArchitecture=\"{arch}\" />\n\
  <Properties>\n\
    <DisplayName>{display_name}</DisplayName>\n\
    <PublisherDisplayName>{pub_display}</PublisherDisplayName>\n\
    <Logo>Assets\\StoreLogo.png</Logo>\n\
  </Properties>\n\
  <Dependencies>\n\
    <TargetDeviceFamily Name=\"Windows.Desktop\" MinVersion=\"{min_os_4part}\" MaxVersionTested=\"{max_ver_4part}\" />{pkg_deps_xml}\n\
  </Dependencies>\n\
  <Resources>\n\
    <Resource Language=\"en-us\" />\n\
  </Resources>\n\
  <Applications>\n\
    <Application Id=\"App\" Executable=\"{exe}\" EntryPoint=\"Windows.FullTrustApplication\">\n\
      <uap:VisualElements\n\
        DisplayName=\"{display_name}\"\n\
        Description=\"{description}\"\n\
        BackgroundColor=\"transparent\"\n\
        Square150x150Logo=\"Assets\\Square150x150Logo.png\"\n\
        Square44x44Logo=\"Assets\\Square44x44Logo.png\" />\n\
    </Application>\n\
  </Applications>\n\
{capabilities_block}</Package>\n",
        identity_name = xml_escape(&spec.identity_name),
        publisher = xml_escape(&spec.publisher),
        version_4part = xml_escape(version_4part),
        arch = xml_escape(arch),
        display_name = xml_escape(display_name),
        pub_display = xml_escape(pub_display),
        min_os_4part = xml_escape(&min_os_4part),
        max_ver_4part = xml_escape(&max_ver_4part),
        pkg_deps_xml = pkg_deps_xml,
        exe = xml_escape(&exe),
        description = xml_escape(description),
        capabilities_block = capabilities_block,
    )
}

struct CompressedMsixEntry {
    raw_data_len: usize,
    compressed_stream: Vec<u8>,
    crc32: u32,
    method: u16, // 8 = Deflate, 0 = Stored
    blocks: Vec<(String, usize)>,
}

fn deflate_msix_64k_blocks(data: &[u8]) -> Result<CompressedMsixEntry, String> {
    const BLOCK_SIZE: usize = 65536;
    if data.is_empty() {
        return Ok(CompressedMsixEntry {
            raw_data_len: 0,
            compressed_stream: Vec::new(),
            crc32: 0,
            method: 0,
            blocks: Vec::new(),
        });
    }

    let crc32 = ieee_crc32(data);
    let mut comp = Compress::new(Compression::default(), false);
    let mut stream = Vec::new();
    let mut blocks = Vec::new();
    let chunks: Vec<&[u8]> = data.chunks(BLOCK_SIZE).collect();

    for (idx, chunk) in chunks.iter().enumerate() {
        let hash_b64 = encode_base64(&Sha256::digest(chunk));
        let is_last = idx + 1 == chunks.len();
        let flush = if is_last {
            FlushCompress::Finish
        } else {
            FlushCompress::Sync
        };

        let start_out = stream.len();
        let start_in_total = comp.total_in();
        let mut consumed = 0usize;
        let mut temp = [0u8; 32768];
        loop {
            let before_in = comp.total_in();
            let before_out = comp.total_out();
            let status = comp
                .compress(&chunk[consumed..], &mut temp, flush)
                .map_err(|e| format!("deflate MSIX 64KB block: {e}"))?;
            consumed += (comp.total_in() - before_in) as usize;
            let produced = (comp.total_out() - before_out) as usize;
            if produced > 0 {
                stream.extend_from_slice(&temp[..produced]);
            }
            match status {
                flate2::Status::StreamEnd => break,
                flate2::Status::Ok => {
                    if !is_last && consumed == chunk.len() && produced == 0 {
                        break;
                    }
                    if consumed == chunk.len() && produced == 0 {
                        if is_last {
                            continue;
                        }
                        break;
                    }
                }
                flate2::Status::BufError => {
                    if !is_last && consumed == chunk.len() && produced == 0 {
                        break;
                    }
                    if is_last && produced == 0 && consumed == chunk.len() {
                        break;
                    }
                }
            }
        }
        let _ = start_in_total;
        let block_compressed_len = stream.len() - start_out;
        blocks.push((hash_b64, block_compressed_len));
    }

    Ok(CompressedMsixEntry {
        raw_data_len: data.len(),
        compressed_stream: stream,
        crc32,
        method: 8,
        blocks,
    })
}

fn build_appx_blockmap(entries: &BTreeMap<String, CompressedMsixEntry>) -> String {
    let mut xml = String::from(
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n\
<BlockMap xmlns=\"http://schemas.microsoft.com/appx/2010/blockmap\" HashMethod=\"http://www.w3.org/2001/04/xmlenc#sha256\">\n",
    );
    for (zip_path, entry) in entries {
        let win_name = zip_path.replace('/', "\\");
        let lfh_size = 30 + zip_path.len();
        if entry.raw_data_len == 0 {
            xml.push_str(&format!(
                "  <File Name=\"{}\" Size=\"0\" LfhSize=\"{lfh_size}\" />\n",
                xml_escape(&win_name)
            ));
            continue;
        }
        xml.push_str(&format!(
            "  <File Name=\"{}\" Size=\"{}\" LfhSize=\"{lfh_size}\">\n",
            xml_escape(&win_name),
            entry.raw_data_len
        ));
        for (hash_b64, comp_len) in &entry.blocks {
            if entry.method == 8 {
                xml.push_str(&format!(
                    "    <Block Hash=\"{hash_b64}\" Size=\"{comp_len}\" />\n"
                ));
            } else {
                xml.push_str(&format!("    <Block Hash=\"{hash_b64}\" />\n"));
            }
        }
        xml.push_str("  </File>\n");
    }
    xml.push_str("</BlockMap>\n");
    xml
}

fn write_msix_zip_deterministic(files: &BTreeMap<String, CompressedMsixEntry>) -> Vec<u8> {
    // DOS time for 1980-01-01 00:00:00 (time=0, date=0x0021)
    let dos_time: u16 = 0;
    let dos_date: u16 = 0x0021;
    let mut out = Vec::new();
    let mut cd = Vec::new();
    let mut count: u16 = 0;

    for (name, entry) in files {
        let name_bytes = name.as_bytes();
        let lfh_offset = out.len() as u32;
        let payload = &entry.compressed_stream;
        let comp_size = payload.len() as u32;
        let uncomp_size = entry.raw_data_len as u32;

        // Local File Header (exact 30 + name.len(), elen = 0 matching LfhSize)
        out.extend_from_slice(b"PK\x03\x04");
        out.extend_from_slice(&20u16.to_le_bytes()); // version needed
        out.extend_from_slice(&0u16.to_le_bytes()); // general purpose flag
        out.extend_from_slice(&entry.method.to_le_bytes());
        out.extend_from_slice(&dos_time.to_le_bytes());
        out.extend_from_slice(&dos_date.to_le_bytes());
        out.extend_from_slice(&entry.crc32.to_le_bytes());
        out.extend_from_slice(&comp_size.to_le_bytes());
        out.extend_from_slice(&uncomp_size.to_le_bytes());
        out.extend_from_slice(&(name_bytes.len() as u16).to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes()); // extra len = 0
        out.extend_from_slice(name_bytes);
        out.extend_from_slice(payload);

        // Central Directory Header
        cd.extend_from_slice(b"PK\x01\x02");
        cd.extend_from_slice(&0x031Eu16.to_le_bytes()); // version made by: Unix, 3.0
        cd.extend_from_slice(&20u16.to_le_bytes()); // version needed
        cd.extend_from_slice(&0u16.to_le_bytes()); // flag
        cd.extend_from_slice(&entry.method.to_le_bytes());
        cd.extend_from_slice(&dos_time.to_le_bytes());
        cd.extend_from_slice(&dos_date.to_le_bytes());
        cd.extend_from_slice(&entry.crc32.to_le_bytes());
        cd.extend_from_slice(&comp_size.to_le_bytes());
        cd.extend_from_slice(&uncomp_size.to_le_bytes());
        cd.extend_from_slice(&(name_bytes.len() as u16).to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes()); // extra len
        cd.extend_from_slice(&0u16.to_le_bytes()); // comment len
        cd.extend_from_slice(&0u16.to_le_bytes()); // disk number
        cd.extend_from_slice(&0u16.to_le_bytes()); // internal attrs
        cd.extend_from_slice(&((0o100644u32) << 16).to_le_bytes()); // external attrs
        cd.extend_from_slice(&lfh_offset.to_le_bytes());
        cd.extend_from_slice(name_bytes);

        count = count.wrapping_add(1);
    }

    let cd_offset = out.len() as u32;
    let cd_size = cd.len() as u32;
    out.extend_from_slice(&cd);

    // End of Central Directory
    out.extend_from_slice(b"PK\x05\x06");
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&count.to_le_bytes());
    out.extend_from_slice(&count.to_le_bytes());
    out.extend_from_slice(&cd_size.to_le_bytes());
    out.extend_from_slice(&cd_offset.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out
}

fn build_content_types(files: &BTreeMap<String, Vec<u8>>) -> String {
    let mut exts: BTreeSet<String> = BTreeSet::new();
    let mut no_ext_paths: BTreeSet<String> = BTreeSet::new();
    exts.insert("xml".to_string());

    for path in files.keys() {
        let file_name = path.rsplit('/').next().unwrap_or(path);
        if let Some((_, ext)) = file_name.rsplit_once('.') {
            if !ext.is_empty() {
                exts.insert(ext.to_ascii_lowercase());
                continue;
            }
        }
        no_ext_paths.insert(path.clone());
    }

    let mut xml = String::from(
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n\
<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\">\n",
    );
    for ext in &exts {
        xml.push_str(&format!(
            "  <Default Extension=\"{}\" ContentType=\"{}\" />\n",
            xml_escape(ext),
            msix_content_type_for_ext(ext)
        ));
    }
    for path in &no_ext_paths {
        xml.push_str(&format!(
            "  <Override PartName=\"/{}\" ContentType=\"application/octet-stream\" />\n",
            xml_escape(path)
        ));
    }
    xml.push_str(
        "  <Override PartName=\"/AppxBlockMap.xml\" ContentType=\"application/vnd.ms-appx.blockmap+xml\" />\n\
  <Override PartName=\"/AppxManifest.xml\" ContentType=\"application/vnd.ms-appx.manifest+xml\" />\n\
</Types>\n",
    );
    xml
}

fn msix_pack_impl(spec: MsixPackSpec) -> Result<(String, String), String> {
    if spec.out_path.is_empty() {
        return Err("out_path must not be empty".to_string());
    }
    if spec.identity_name.trim().is_empty() {
        return Err("identity_name must not be empty".to_string());
    }
    if spec.publisher.trim().is_empty() {
        return Err("publisher must not be empty".to_string());
    }
    if spec.executable.trim().is_empty() {
        return Err("executable must not be empty".to_string());
    }
    let version_4part = normalize_msix_version(&spec.version)?;
    let arch = normalize_msix_arch(&spec.arch)?;

    let out_path = PathBuf::from(&spec.out_path);
    ensure_parent_dir(&out_path)?;

    let mut payload_and_manifest: BTreeMap<String, Vec<u8>> = BTreeMap::new();
    for entry in &spec.entries {
        let normalized_input = entry.msix_path.replace('\\', "/");
        let rel = normalize_rel_path(&normalized_input)?;
        if matches!(
            rel.as_str(),
            "AppxManifest.xml" | "AppxBlockMap.xml" | "[Content_Types].xml"
        ) {
            return Err(format!("msix entry '{rel}' conflicts with generated MSIX metadata"));
        }
        let data = load_entry_bytes(
            entry.src_path.as_deref(),
            entry.content_b64.as_deref(),
            entry.content_utf8.as_deref(),
        )?;
        payload_and_manifest.insert(rel, data);
    }

    let placeholder_logos = [
        ("Assets/StoreLogo.png", 50u32),
        ("Assets/Square44x44Logo.png", 44u32),
        ("Assets/Square150x150Logo.png", 150u32),
    ];
    for &(asset_path, sz) in &placeholder_logos {
        if !payload_and_manifest.contains_key(asset_path) {
            let img = image::RgbaImage::from_pixel(sz, sz, image::Rgba([32, 80, 160, 255]));
            let mut png_bytes = Vec::new();
            DynamicImage::ImageRgba8(img)
                .write_to(&mut Cursor::new(&mut png_bytes), ImageFormat::Png)
                .map_err(|e| format!("encode default {asset_path}: {e}"))?;
            payload_and_manifest.insert(asset_path.to_string(), png_bytes);
        }
    }

    let manifest_xml = build_appx_manifest(&spec, &version_4part, arch);
    payload_and_manifest.insert("AppxManifest.xml".to_string(), manifest_xml.into_bytes());

    let content_types_xml = build_content_types(&payload_and_manifest);

    let mut compressed_files: BTreeMap<String, CompressedMsixEntry> = BTreeMap::new();
    for (name, data) in &payload_and_manifest {
        compressed_files.insert(name.clone(), deflate_msix_64k_blocks(data)?);
    }

    let blockmap_xml = build_appx_blockmap(&compressed_files);
    compressed_files.insert(
        "AppxBlockMap.xml".to_string(),
        deflate_msix_64k_blocks(blockmap_xml.as_bytes())?,
    );
    compressed_files.insert(
        "[Content_Types].xml".to_string(),
        deflate_msix_64k_blocks(content_types_xml.as_bytes())?,
    );

    let zip_bytes = write_msix_zip_deterministic(&compressed_files);
    let sha256 = sha256_hex_bytes(&zip_bytes);
    fs::write(&out_path, &zip_bytes)
        .map_err(|e| format!("write '{}': {e}", out_path.display()))?;
    Ok((spec.out_path, sha256))
}

// ---------------------------------------------------------------------------
// Zero-Docker .rpm packager (pure-Rust rpm crate, gzip payload)
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct RpmEntrySpec {
    rpm_path: String,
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
struct RpmPackSpec {
    out_path: String,
    name: String,
    version: String,
    #[serde(default = "default_rpm_release")]
    release: String,
    arch: String,
    summary: String,
    #[serde(default = "default_rpm_license")]
    license: String,
    #[serde(default)]
    requires: Vec<String>,
    #[serde(default)]
    entries: Vec<RpmEntrySpec>,
}

fn default_rpm_release() -> String {
    "1".to_string()
}

fn default_rpm_license() -> String {
    "MIT".to_string()
}

#[no_mangle]
pub extern "C" fn xtool_rpm_pack(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    ffi_guard(out_len, || {
        let bytes = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let spec: RpmPackSpec = match serde_json::from_slice(bytes) {
            Ok(s) => s,
            Err(e) => return return_err(&format!("invalid rpm spec JSON: {e}"), out_len),
        };
        match rpm_pack_impl(spec) {
            Ok((out_path, sha256)) => {
                return_json(&OutPathShaResp { ok: true, out_path, sha256 }, out_len)
            }
            Err(e) => return_err(&e, out_len),
        }
    })
}

fn rpm_pack_impl(spec: RpmPackSpec) -> Result<(String, String), String> {
    if spec.out_path.is_empty() {
        return Err("out_path must not be empty".to_string());
    }
    if spec.name.is_empty() {
        return Err("name must not be empty".to_string());
    }
    if spec.version.is_empty() {
        return Err("version must not be empty".to_string());
    }
    if spec.arch.is_empty() {
        return Err("arch must not be empty".to_string());
    }
    if spec.summary.is_empty() {
        return Err("summary must not be empty".to_string());
    }

    let out_path = PathBuf::from(&spec.out_path);
    ensure_parent_dir(&out_path)?;

    let mut files: BTreeMap<String, (Vec<u8>, u16)> = BTreeMap::new();
    for entry in &spec.entries {
        let rel = normalize_rel_path(&entry.rpm_path)?;
        let data = load_entry_bytes(
            entry.src_path.as_deref(),
            entry.content_b64.as_deref(),
            entry.content_utf8.as_deref(),
        )?;
        let perms = (entry.mode.unwrap_or(0o644) & 0o7777) as u16;
        files.insert(format!("/{rel}"), (data, perms));
    }

    let build_config = rpm::BuildConfig::v4()
        .compression(rpm::CompressionType::Gzip)
        .source_date(1_704_067_200u32);

    let mut builder = rpm::PackageBuilder::new(
        &spec.name,
        &spec.version,
        &spec.license,
        &spec.arch,
        &spec.summary,
    );
    builder.using_config(build_config).release(&spec.release);

    for req in &spec.requires {
        let trimmed = req.trim();
        if !trimmed.is_empty() {
            builder.requires(rpm::Dependency::any(trimmed));
        }
    }

    for (dest, (data, perms)) in files {
        builder
            .with_file_contents(data, rpm::FileOptions::new(dest).permissions(perms))
            .map_err(|e| format!("rpm add file: {e}"))?;
    }

    let pkg = builder.build().map_err(|e| format!("rpm build: {e}"))?;
    let mut rpm_bytes = Vec::new();
    pkg.write(&mut rpm_bytes)
        .map_err(|e| format!("rpm serialize: {e}"))?;

    let sha256 = sha256_hex_bytes(&rpm_bytes);
    fs::write(&out_path, &rpm_bytes)
        .map_err(|e| format!("write '{}': {e}", out_path.display()))?;
    Ok((spec.out_path, sha256))
}

// ---------------------------------------------------------------------------
// Zero-Docker Linux AppImage / SquashFS v4 packager (pure-Rust backhand)
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct AppImageEntrySpec {
    path: String,
    #[serde(default)]
    src_path: Option<String>,
    #[serde(default)]
    content_utf8: Option<String>,
    #[serde(default)]
    content_b64: Option<String>,
    #[serde(default)]
    mode: Option<u32>,
    #[serde(default)]
    symlink_target: Option<String>,
}

#[derive(Deserialize)]
struct AppImagePackSpec {
    out_path: String,
    #[serde(default)]
    runtime_path: Option<String>,
    #[serde(default)]
    entries: Vec<AppImageEntrySpec>,
}

#[derive(Serialize)]
struct AppImageOkResp {
    ok: bool,
    out_path: String,
    sha256: String,
    has_runtime: bool,
}

#[no_mangle]
pub extern "C" fn xtool_appimage_pack(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    ffi_guard(out_len, || {
        let bytes = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let spec: AppImagePackSpec = match serde_json::from_slice(bytes) {
            Ok(s) => s,
            Err(e) => return return_err(&format!("invalid appimage spec JSON: {e}"), out_len),
        };
        match appimage_pack_impl(spec) {
            Ok((out_path, sha256, has_runtime)) => return_json(
                &AppImageOkResp {
                    ok: true,
                    out_path,
                    sha256,
                    has_runtime,
                },
                out_len,
            ),
            Err(e) => return_err(&e, out_len),
        }
    })
}

enum AppImageNodeData {
    File(Vec<u8>, u16),
    Symlink(String, u16),
}

fn appimage_pack_impl(spec: AppImagePackSpec) -> Result<(String, String, bool), String> {
    if spec.out_path.is_empty() {
        return Err("out_path must not be empty".to_string());
    }
    let out_path = PathBuf::from(&spec.out_path);
    ensure_parent_dir(&out_path)?;

    let mut nodes: BTreeMap<String, AppImageNodeData> = BTreeMap::new();
    for entry in &spec.entries {
        let rel = normalize_rel_path(&entry.path)?;
        if let Some(target) = entry.symlink_target.as_deref().filter(|s| !s.is_empty()) {
            let mode = (entry.mode.unwrap_or(0o777) & 0o7777) as u16;
            nodes.insert(rel, AppImageNodeData::Symlink(target.to_string(), mode));
        } else {
            let data = load_entry_bytes(
                entry.src_path.as_deref(),
                entry.content_b64.as_deref(),
                entry.content_utf8.as_deref(),
            )?;
            let mode = (entry.mode.unwrap_or(0o644) & 0o7777) as u16;
            nodes.insert(rel, AppImageNodeData::File(data, mode));
        }
    }

    let mut fs_writer = backhand::FilesystemWriter::default();
    fs_writer.set_time(0);
    fs_writer.set_only_root_id();
    fs_writer.set_root_mode(0o755);
    fs_writer.set_kind(
        backhand::kind::Kind::from_const(backhand::kind::LE_V4_0)
            .map_err(|e| format!("squashfs kind: {e}"))?,
    );
    fs_writer.set_compressor(
        backhand::FilesystemCompressor::new(backhand::compression::Compressor::Gzip, None)
            .map_err(|e| format!("squashfs compressor: {e}"))?,
    );

    let dir_header = backhand::NodeHeader::new(0o755, 0, 0, 0);
    for (rel, node) in nodes {
        if let Some(parent) = Path::new(&rel).parent() {
            if !parent.as_os_str().is_empty() {
                fs_writer
                    .push_dir_all(parent, dir_header)
                    .map_err(|e| format!("squashfs mkdir '{}': {e}", parent.display()))?;
            }
        }
        match node {
            AppImageNodeData::File(data, mode) => {
                let header = backhand::NodeHeader::new(mode, 0, 0, 0);
                fs_writer
                    .push_file(Cursor::new(data), &rel, header)
                    .map_err(|e| format!("squashfs push_file '{rel}': {e}"))?;
            }
            AppImageNodeData::Symlink(target, mode) => {
                let header = backhand::NodeHeader::new(mode, 0, 0, 0);
                fs_writer
                    .push_symlink(target, &rel, header)
                    .map_err(|e| format!("squashfs push_symlink '{rel}': {e}"))?;
            }
        }
    }

    let mut squash_cursor = Cursor::new(Vec::new());
    fs_writer
        .write(&mut squash_cursor)
        .map_err(|e| format!("squashfs write: {e}"))?;
    let squash_bytes = squash_cursor.into_inner();

    let mut out_bytes = Vec::new();
    let has_runtime = match spec.runtime_path.as_deref() {
        Some(rp) if !rp.is_empty() => {
            let rt = fs::read(rp).map_err(|e| format!("read runtime '{rp}': {e}"))?;
            out_bytes.extend_from_slice(&rt);
            true
        }
        _ => false,
    };
    out_bytes.extend_from_slice(&squash_bytes);

    let sha256 = sha256_hex_bytes(&out_bytes);
    fs::write(&out_path, &out_bytes)
        .map_err(|e| format!("write '{}': {e}", out_path.display()))?;
    if has_runtime {
        set_unix_mode(&out_path, 0o755)?;
    }
    Ok((spec.out_path, sha256, has_runtime))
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
                    symlink_target: None,
                },
                ZipEntrySpec {
                    archive_path: "lib/arm64-v8a/libhello.so".to_string(),
                    src_path: None,
                    content_b64: None,
                    content_utf8: Some("\x7fELFhello".to_string()),
                    mode: Some(0o755),
                    store: true,
                    align: 16384,
                    symlink_target: None,
                },
                ZipEntrySpec {
                    archive_path: "Frameworks/Foo.framework/Versions/Current".to_string(),
                    src_path: None,
                    content_b64: None,
                    content_utf8: None,
                    mode: None,
                    store: true,
                    align: 0,
                    symlink_target: Some("A".to_string()),
                },
            ],
        };
        zip_pack_impl(spec).unwrap();
        let f = File::open(&zip_path).unwrap();
        let mut archive = ZipArchive::new(f).unwrap();
        {
            let so = archive.by_name("lib/arm64-v8a/libhello.so").unwrap();
            assert_eq!(so.compression(), CompressionMethod::Stored);
            assert_eq!(so.data_start() % 16384, 0);
            assert_eq!(so.unix_mode(), Some(0o100755));
        }
        {
            let mut sym = archive
                .by_name("Frameworks/Foo.framework/Versions/Current")
                .unwrap();
            assert_eq!(sym.unix_mode(), Some(0o120777));
            let mut target = String::new();
            sym.read_to_string(&mut target).unwrap();
            assert_eq!(target, "A");
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn icon_generate_ico_icns_and_dirs() {
        let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .join("scratchpad")
            .join("rust_unit_icons");
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();

        let src_png = dir.join("src.png");
        let img = image::RgbaImage::from_pixel(64, 64, image::Rgba([20, 120, 220, 255]));
        DynamicImage::ImageRgba8(img)
            .save_with_format(&src_png, ImageFormat::Png)
            .unwrap();

        let ico_path = dir.join("app.ico");
        let icns_path = dir.join("app.icns");
        let android_dir = dir.join("android_res");
        let web_dir = dir.join("web");
        let ios_dir = dir.join("ios");
        let msix_dir = dir.join("msix");
        let linux_256_path = dir.join("linux_256.png");

        let files = icon_generate_impl(IconGenerateSpec {
            src_png: src_png.to_string_lossy().into_owned(),
            ico_path: Some(ico_path.to_string_lossy().into_owned()),
            icns_path: Some(icns_path.to_string_lossy().into_owned()),
            android_res_dir: Some(android_dir.to_string_lossy().into_owned()),
            web_dir: Some(web_dir.to_string_lossy().into_owned()),
            ios_icon_dir: Some(ios_dir.to_string_lossy().into_owned()),
            msix_icon_dir: Some(msix_dir.to_string_lossy().into_owned()),
            linux_icon_256_path: Some(linux_256_path.to_string_lossy().into_owned()),
        })
        .unwrap();

        assert_eq!(files.len(), 1 + 1 + 5 + 4 + 5 + 3 + 1);
        let linux_img = image::open(&linux_256_path).unwrap();
        assert_eq!((linux_img.width(), linux_img.height()), (256, 256));
        let ico_bytes = fs::read(&ico_path).unwrap();
        assert_eq!(&ico_bytes[0..4], &[0, 0, 1, 0]);
        assert_eq!(u16::from_le_bytes([ico_bytes[4], ico_bytes[5]]), 7);

        let icns_bytes = fs::read(&icns_path).unwrap();
        assert_eq!(&icns_bytes[0..4], b"icns");
        let total_len = u32::from_be_bytes([
            icns_bytes[4],
            icns_bytes[5],
            icns_bytes[6],
            icns_bytes[7],
        ]) as usize;
        assert_eq!(total_len, icns_bytes.len());

        assert!(android_dir.join("mipmap-xxxhdpi/ic_launcher.png").is_file());
        assert!(web_dir.join("favicon.ico").is_file());
        assert!(ios_dir.join("AppIcon-83.5x83.5@2x.png").is_file());
        assert!(ios_dir.join("AppIcon-1024x1024.png").is_file());
        assert!(msix_dir.join("StoreLogo.png").is_file());
        assert!(msix_dir.join("Square44x44Logo.png").is_file());
        assert!(msix_dir.join("Square150x150Logo.png").is_file());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn msix_pack_builds_valid_manifest_and_64kb_blockmap() {
        let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .join("scratchpad")
            .join("rust_unit_msix");
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();

        let msix_path = dir.join("app.msix");
        let payload_70kb = vec![b'A'; 70_000];
        let payload_b64 = encode_base64(&payload_70kb);

        let (out, sha) = msix_pack_impl(MsixPackSpec {
            out_path: msix_path.to_string_lossy().into_owned(),
            identity_name: "com.example.Demo".to_string(),
            publisher: "CN=Example".to_string(),
            version: "0.1.0".to_string(),
            arch: "x64".to_string(),
            display_name: "Demo App".to_string(),
            publisher_display_name: "Example Inc".to_string(),
            description: "Demo MSIX".to_string(),
            executable: "bin/demo.exe".to_string(),
            capabilities: vec![
                "runFullTrust".to_string(),
                "internetClient".to_string(),
                "uap:documentsLibrary".to_string(),
                "device:webcam".to_string(),
                "device:microphone".to_string(),
                "device:bluetooth".to_string(),
                "device:location".to_string(),
                "device:proximity".to_string(),
                "toastNotifications".to_string(),
            ],
            min_os: "10.0.19041".to_string(),
            max_version_tested: String::new(),
            package_dependencies: vec![MsixPackageDep {
                name: "Microsoft.WindowsAppRuntime.1.8".to_string(),
                min_version: "8000.994.2142.0".to_string(),
                publisher: "CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US".to_string(),
            }],
            entries: vec![MsixEntrySpec {
                msix_path: "bin/demo.exe".to_string(),
                src_path: None,
                content_utf8: None,
                content_b64: Some(payload_b64),
            }],
        })
        .unwrap();
        assert_eq!(out, msix_path.to_string_lossy());
        assert_eq!(sha.len(), 64);

        let f = File::open(&msix_path).unwrap();
        let mut archive = ZipArchive::new(f).unwrap();

        // Verify LfhSize formula matches zip crate output
        {
            let entry = archive.by_name("bin/demo.exe").unwrap();
            let actual_lfh = entry.data_start() - entry.header_start();
            assert_eq!(actual_lfh, 30 + "bin/demo.exe".len() as u64);
        }

        let mut manifest = String::new();
        archive
            .by_name("AppxManifest.xml")
            .unwrap()
            .read_to_string(&mut manifest)
            .unwrap();
        assert!(manifest.contains("Version=\"0.1.0.0\""));
        assert!(manifest.contains("Executable=\"bin\\demo.exe\""));
        assert!(!manifest.contains("toastNotifications"));
        let idx_base = manifest.find("<Capability Name=\"internetClient\" />").unwrap();
        let idx_uap = manifest.find("<uap:Capability Name=\"documentsLibrary\" />").unwrap();
        let idx_res = manifest.find("<rescap:Capability Name=\"runFullTrust\" />").unwrap();
        let idx_dev = manifest.find("<DeviceCapability Name=\"webcam\" />").unwrap();
        assert!(idx_base < idx_uap && idx_uap < idx_res && idx_res < idx_dev);
        assert!(manifest.contains("<DeviceCapability Name=\"microphone\" />"));
        assert!(manifest.contains("<DeviceCapability Name=\"bluetooth\" />"));
        assert!(manifest.contains("<DeviceCapability Name=\"location\" />"));
        assert!(manifest.contains("<DeviceCapability Name=\"proximity\" />"));
        assert!(manifest.contains("<TargetDeviceFamily Name=\"Windows.Desktop\" MinVersion=\"10.0.19041.0\" MaxVersionTested=\"10.0.26100.0\" />"));
        assert!(manifest.contains("<PackageDependency Name=\"Microsoft.WindowsAppRuntime.1.8\" MinVersion=\"8000.994.2142.0\" Publisher=\"CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US\" />"));

        let mut blockmap = String::new();
        archive
            .by_name("AppxBlockMap.xml")
            .unwrap()
            .read_to_string(&mut blockmap)
            .unwrap();
        let expected_b1 = encode_base64(&Sha256::digest(&payload_70kb[..65536]));
        let expected_b2 = encode_base64(&Sha256::digest(&payload_70kb[65536..]));
        assert!(blockmap.contains(&format!("Hash=\"{expected_b1}\" Size=\"")));
        assert!(blockmap.contains(&format!("Hash=\"{expected_b2}\" Size=\"")));
        assert!(archive.by_name("Assets/StoreLogo.png").is_ok());
        assert!(archive.by_name("Assets/Square44x44Logo.png").is_ok());
        assert!(archive.by_name("Assets/Square150x150Logo.png").is_ok());
        {
            let mut demo_entry = archive.by_name("bin/demo.exe").unwrap();
            assert_eq!(demo_entry.compression(), CompressionMethod::Deflated);
            let mut roundtrip = Vec::new();
            demo_entry.read_to_end(&mut roundtrip).unwrap();
            assert_eq!(roundtrip, payload_70kb);
        }
        // Deflated 70KB constant 'A' payload compresses well below raw 70KB
        assert!(fs::metadata(&msix_path).unwrap().len() < 20_000);

        let mut ctypes = String::new();
        archive
            .by_name("[Content_Types].xml")
            .unwrap()
            .read_to_string(&mut ctypes)
            .unwrap();
        assert!(ctypes.contains("PartName=\"/AppxManifest.xml\""));
        assert!(ctypes.contains("PartName=\"/AppxBlockMap.xml\""));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn rpm_pack_builds_parseable_rpm() {
        let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .join("scratchpad")
            .join("rust_unit_rpm");
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();

        let rpm_path = dir.join("demo.rpm");
        let (out, sha) = rpm_pack_impl(RpmPackSpec {
            out_path: rpm_path.to_string_lossy().into_owned(),
            name: "demo".to_string(),
            version: "1.0.0".to_string(),
            release: "1".to_string(),
            arch: "x86_64".to_string(),
            summary: "Demo RPM".to_string(),
            license: "Apache-2.0".to_string(),
            requires: vec!["glibc".to_string()],
            entries: vec![RpmEntrySpec {
                rpm_path: "/usr/bin/demo".to_string(),
                src_path: None,
                content_utf8: Some("#!/bin/sh\necho ok\n".to_string()),
                content_b64: None,
                mode: Some(0o755),
            }],
        })
        .unwrap();
        assert_eq!(out, rpm_path.to_string_lossy());
        assert_eq!(sha.len(), 64);

        let raw = fs::read(&rpm_path).unwrap();
        assert_eq!(&raw[0..4], &[0xed, 0xab, 0xee, 0xdb]);
        let parsed = rpm::Package::open(&rpm_path).unwrap();
        assert_eq!(parsed.metadata.get_name().unwrap(), "demo");
        assert_eq!(parsed.metadata.get_version().unwrap(), "1.0.0");

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn appimage_pack_builds_squashfs_and_runtime_bundle() {
        let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .join("scratchpad")
            .join("rust_unit_appimage");
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();

        let squash_path = dir.join("demo.squashfs");
        let (out, sha, has_rt) = appimage_pack_impl(AppImagePackSpec {
            out_path: squash_path.to_string_lossy().into_owned(),
            runtime_path: None,
            entries: vec![
                AppImageEntrySpec {
                    path: "AppRun".to_string(),
                    src_path: None,
                    content_utf8: Some("#!/bin/sh\nexec \"$APPDIR/usr/bin/demo\"\n".to_string()),
                    content_b64: None,
                    mode: Some(0o755),
                    symlink_target: None,
                },
                AppImageEntrySpec {
                    path: "usr/bin/demo".to_string(),
                    src_path: None,
                    content_utf8: Some("ELF_DEMO".to_string()),
                    content_b64: None,
                    mode: Some(0o755),
                    symlink_target: None,
                },
                AppImageEntrySpec {
                    path: "usr/bin/demo-link".to_string(),
                    src_path: None,
                    content_utf8: None,
                    content_b64: None,
                    mode: Some(0o777),
                    symlink_target: Some("demo".to_string()),
                },
            ],
        })
        .unwrap();
        assert_eq!(out, squash_path.to_string_lossy());
        assert_eq!(sha.len(), 64);
        assert!(!has_rt);

        let raw = fs::read(&squash_path).unwrap();
        assert_eq!(&raw[0..4], b"hsqs");

        let rt_path = dir.join("fake_runtime");
        fs::write(&rt_path, b"\x7fELFRUNTIME").unwrap();
        let appimage_path = dir.join("demo.AppImage");
        let (_, _, has_rt2) = appimage_pack_impl(AppImagePackSpec {
            out_path: appimage_path.to_string_lossy().into_owned(),
            runtime_path: Some(rt_path.to_string_lossy().into_owned()),
            entries: vec![AppImageEntrySpec {
                path: "AppRun".to_string(),
                src_path: None,
                content_utf8: Some("#!/bin/sh\n".to_string()),
                content_b64: None,
                mode: Some(0o755),
                symlink_target: None,
            }],
        })
        .unwrap();
        assert!(has_rt2);
        let img_bytes = fs::read(&appimage_path).unwrap();
        assert!(img_bytes.starts_with(b"\x7fELFRUNTIMEhsqs"));

        let _ = fs::remove_dir_all(&dir);
    }
}
