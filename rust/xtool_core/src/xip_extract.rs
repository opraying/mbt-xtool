use std::collections::BTreeSet;
use std::fs::{self, File};
use std::io::{self, BufReader, Cursor, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use flate2::read::{GzDecoder, ZlibDecoder};
use serde::{Deserialize, Serialize};
use xml::reader::{EventReader, XmlEvent};

use crate::{ensure_parent_dir, return_err, return_json, set_unix_mode, slice_from_raw};

#[derive(Deserialize)]
struct XipExtractSpec {
    xip_path: String,
    out_dir: String,
    #[serde(default = "default_slim_true")]
    slim: bool,
}

fn default_slim_true() -> bool {
    true
}

#[derive(Serialize)]
struct XipExtractResp {
    ok: bool,
    out_dir: String,
    extracted_files: usize,
    sdk_paths: Vec<String>,
}

/// Extracts an Apple `Xcode.xip` (`XAR` -> `PBZX` -> `CPIO`) archive into `out_dir`.
/// When `slim` is true, extracts only `*.sdk/{SDKSettings.json,usr/include/**,usr/lib/**/*.tbd,System/Library/Frameworks/**/*.framework/{Headers/**,Modules/**,*.tbd}}`.
#[no_mangle]
pub extern "C" fn xtool_xip_extract(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    crate::ffi_guard(out_len, || {
        let bytes = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let spec: XipExtractSpec = match serde_json::from_slice(bytes) {
            Ok(s) => s,
            Err(e) => return return_err(&format!("invalid xip_extract JSON: {e}"), out_len),
        };
        match xip_extract_impl(&spec) {
            Ok((extracted_files, sdk_paths)) => return_json(
                &XipExtractResp {
                    ok: true,
                    out_dir: spec.out_dir,
                    extracted_files,
                    sdk_paths,
                },
                out_len,
            ),
            Err(e) => return_err(&e, out_len),
        }
    })
}

#[derive(Default)]
struct XarFileNode {
    name: String,
    data_offset: Option<u64>,
    data_length: Option<u64>,
    encoding_style: Option<String>,
    in_data: bool,
}

fn parse_xar_content_entry(toc_xml: &[u8]) -> Result<(u64, u64, bool), String> {
    let parser = EventReader::new(Cursor::new(toc_xml));
    let mut stack: Vec<String> = Vec::new();
    let mut file_stack: Vec<XarFileNode> = Vec::new();
    let mut text_buf = String::new();

    for ev in parser {
        let ev = ev.map_err(|e| format!("parse XAR TOC XML: {e}"))?;
        match ev {
            XmlEvent::StartElement { name, attributes, .. } => {
                let local = name.local_name.clone();
                if local == "file" {
                    file_stack.push(XarFileNode::default());
                } else if local == "data" {
                    if let Some(cur) = file_stack.last_mut() {
                        if stack.last().map(String::as_str) == Some("file") {
                            cur.in_data = true;
                        }
                    }
                } else if local == "encoding" {
                    if let Some(cur) = file_stack.last_mut() {
                        if cur.in_data {
                            for attr in attributes {
                                if attr.name.local_name == "style" {
                                    cur.encoding_style = Some(attr.value);
                                }
                            }
                        }
                    }
                }
                stack.push(local);
                text_buf.clear();
            }
            XmlEvent::Characters(s) | XmlEvent::CData(s) => {
                text_buf.push_str(&s);
            }
            XmlEvent::EndElement { name } => {
                let local = name.local_name;
                let trimmed = text_buf.trim();
                if let Some(cur) = file_stack.last_mut() {
                    let parent = stack
                        .len()
                        .checked_sub(2)
                        .and_then(|i| stack.get(i))
                        .map(String::as_str);
                    if local == "name" && parent == Some("file") {
                        cur.name = trimmed.to_string();
                    } else if cur.in_data && parent == Some("data") {
                        if local == "offset" {
                            cur.data_offset = Some(
                                trimmed
                                    .parse::<u64>()
                                    .map_err(|e| format!("invalid XAR data offset '{trimmed}': {e}"))?,
                            );
                        } else if local == "length" {
                            cur.data_length = Some(
                                trimmed
                                    .parse::<u64>()
                                    .map_err(|e| format!("invalid XAR data length '{trimmed}': {e}"))?,
                            );
                        }
                    }
                    if local == "data" && parent == Some("file") {
                        cur.in_data = false;
                    }
                }
                if local == "file" {
                    if let Some(finished) = file_stack.pop() {
                        if finished.name == "Content" {
                            let off = finished
                                .data_offset
                                .ok_or_else(|| "XAR Content entry missing <offset>".to_string())?;
                            let len = finished
                                .data_length
                                .ok_or_else(|| "XAR Content entry missing <length>".to_string())?;
                            let is_gzip = finished
                                .encoding_style
                                .as_deref()
                                .map(|s| s.contains("gzip"))
                                .unwrap_or(false);
                            return Ok((off, len, is_gzip));
                        }
                    }
                }
                stack.pop();
                text_buf.clear();
            }
            _ => {}
        }
    }

    Err("XAR TOC does not contain a 'Content' entry".to_string())
}

struct PbzxReader<R: Read> {
    inner: R,
    buf: Vec<u8>,
    pos: usize,
    eof: bool,
}

impl<R: Read> PbzxReader<R> {
    fn new(mut inner: R) -> Result<Self, String> {
        let mut magic = [0u8; 4];
        inner
            .read_exact(&mut magic)
            .map_err(|e| format!("read PBZX magic: {e}"))?;
        if &magic != b"pbzx" {
            return Err(format!("invalid PBZX magic: {:?}", magic));
        }
        let mut flags = [0u8; 8];
        inner
            .read_exact(&mut flags)
            .map_err(|e| format!("read PBZX flags: {e}"))?;
        Ok(Self {
            inner,
            buf: Vec::new(),
            pos: 0,
            eof: false,
        })
    }

    fn refill(&mut self) -> io::Result<bool> {
        loop {
            if self.eof {
                return Ok(false);
            }
            let mut u_buf = [0u8; 8];
            match read_exact_or_eof(&mut self.inner, &mut u_buf)? {
                false => {
                    self.eof = true;
                    return Ok(false);
                }
                true => {}
            }
            let mut c_buf = [0u8; 8];
            self.inner.read_exact(&mut c_buf)?;
            let uncompressed_size = u64::from_be_bytes(u_buf);
            let compressed_size = u64::from_be_bytes(c_buf);

            const MAX_CHUNK: u64 = 256 * 1024 * 1024;
            if compressed_size > MAX_CHUNK || uncompressed_size > MAX_CHUNK {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!(
                        "PBZX chunk size exceeds limit: c={compressed_size} u={uncompressed_size}"
                    ),
                ));
            }

            let mut chunk = vec![0u8; compressed_size as usize];
            self.inner.read_exact(&mut chunk)?;

            const XZ_MAGIC: [u8; 6] = [0xfd, b'7', b'z', b'X', b'Z', 0x00];
            let is_xz = compressed_size < uncompressed_size
                || (chunk.len() >= 6 && chunk[..6] == XZ_MAGIC);

            self.buf.clear();
            self.pos = 0;
            if is_xz {
                let mut cursor = Cursor::new(&chunk);
                let mut tmp = Vec::new();
                lzma_rs::xz_decompress(&mut cursor, &mut tmp).map_err(|e| {
                    io::Error::new(io::ErrorKind::InvalidData, format!("PBZX XZ decode: {e}"))
                })?;
                if (tmp.len() as u64) > MAX_CHUNK {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "decompressed PBZX chunk exceeds 256 MiB limit",
                    ));
                }
                self.buf = tmp;
            } else {
                self.buf = chunk;
            }
            if !self.buf.is_empty() {
                return Ok(true);
            }
        }
    }
}

impl<R: Read> Read for PbzxReader<R> {
    fn read(&mut self, dst: &mut [u8]) -> io::Result<usize> {
        if dst.is_empty() {
            return Ok(0);
        }
        while self.pos >= self.buf.len() {
            if !self.refill()? {
                return Ok(0);
            }
        }
        let avail = &self.buf[self.pos..];
        let n = avail.len().min(dst.len());
        dst[..n].copy_from_slice(&avail[..n]);
        self.pos += n;
        Ok(n)
    }
}

fn read_exact_or_eof<R: Read>(r: &mut R, buf: &mut [u8]) -> io::Result<bool> {
    let mut filled = 0usize;
    while filled < buf.len() {
        let n = r.read(&mut buf[filled..])?;
        if n == 0 {
            if filled == 0 {
                return Ok(false);
            }
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "unexpected EOF inside PBZX chunk header",
            ));
        }
        filled += n;
    }
    Ok(true)
}

fn sanitize_cpio_path(raw: &str) -> Result<Option<String>, String> {
    if raw.contains('\0') || raw.contains('\\') {
        return Err(format!("invalid character in archive path '{raw}'"));
    }
    let stripped = raw.trim_start_matches('/');
    let mut parts: Vec<&str> = Vec::new();
    for seg in stripped.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            return Err(format!("path traversal '..' rejected in archive path '{raw}'"));
        }
        parts.push(seg);
    }
    if parts.is_empty() {
        Ok(None)
    } else {
        Ok(Some(parts.join("/")))
    }
}

/// Returns `Some(sdk_rel_path)` if `rel` belongs to a `*.sdk` tree and matches the slim sysroot filter.
fn match_slim_sdk(rel: &str) -> Option<(String, bool)> {
    let segs: Vec<&str> = rel.split('/').collect();
    let sdk_idx = segs.iter().position(|s| s.ends_with(".sdk"))?;
    let sdk_rel = segs[..=sdk_idx].join("/");
    let inner_segs = &segs[sdk_idx + 1..];
    if inner_segs.is_empty() {
        return Some((sdk_rel, false));
    }
    let sub = inner_segs.join("/");
    let keep = if sub == "SDKSettings.json" || sub.starts_with("usr/include/") {
        true
    } else if sub.starts_with("usr/lib/") && sub.ends_with(".tbd") {
        true
    } else if let Some(fw_rest) = sub.strip_prefix("System/Library/Frameworks/") {
        if let Some(fw_idx) = fw_rest.split('/').position(|s| s.ends_with(".framework")) {
            let fw_inner: Vec<&str> = fw_rest.split('/').skip(fw_idx + 1).collect();
            match fw_inner.as_slice() {
                ["Headers", ..] | ["Modules", ..] => true,
                [single] if single.ends_with(".tbd") => true,
                ["Versions", "Current"] => true,
                ["Versions", _, "Headers", ..] | ["Versions", _, "Modules", ..] => true,
                ["Versions", _, single] if single.ends_with(".tbd") => true,
                _ => false,
            }
        } else {
            false
        }
    } else {
        false
    };
    Some((sdk_rel, keep))
}

fn find_sdk_rel(rel: &str) -> Option<String> {
    let segs: Vec<&str> = rel.split('/').collect();
    let sdk_idx = segs.iter().position(|s| s.ends_with(".sdk"))?;
    Some(segs[..=sdk_idx].join("/"))
}

fn parse_octal(bytes: &[u8]) -> Result<u64, String> {
    let s = std::str::from_utf8(bytes)
        .map_err(|e| format!("invalid octal header UTF-8: {e}"))?
        .trim();
    if s.is_empty() {
        return Ok(0);
    }
    u64::from_str_radix(s, 8).map_err(|e| format!("invalid octal '{s}': {e}"))
}

fn parse_hex(bytes: &[u8]) -> Result<u64, String> {
    let s = std::str::from_utf8(bytes)
        .map_err(|e| format!("invalid hex header UTF-8: {e}"))?
        .trim();
    if s.is_empty() {
        return Ok(0);
    }
    u64::from_str_radix(s, 16).map_err(|e| format!("invalid hex '{s}': {e}"))
}

fn discard_exact<R: Read>(r: &mut R, mut n: u64) -> Result<(), String> {
    let mut buf = [0u8; 8192];
    while n > 0 {
        let to_read = (n as usize).min(buf.len());
        r.read_exact(&mut buf[..to_read])
            .map_err(|e| format!("skip cpio bytes: {e}"))?;
        n -= to_read as u64;
    }
    Ok(())
}

#[cfg(unix)]
fn create_symlink(target: &str, dest: &Path) -> Result<(), String> {
    if dest.exists() || dest.symlink_metadata().is_ok() {
        let _ = fs::remove_file(dest);
    }
    std::os::unix::fs::symlink(target, dest)
        .map_err(|e| format!("symlink '{}' -> '{target}': {e}", dest.display()))
}

#[cfg(not(unix))]
fn create_symlink(target: &str, dest: &Path) -> Result<(), String> {
    // Non-Unix platforms materialize pending symlinks in a post-CPIO pass
    let _ = (target, dest);
    Ok(())
}

fn copy_dir_recursive_bounded(src: &Path, dst: &Path, depth: usize) -> Result<(), String> {
    if depth > 16 {
        return Err(format!("symlink directory copy exceeded depth limit at '{}'", src.display()));
    }
    fs::create_dir_all(dst).map_err(|e| format!("mkdir '{}': {e}", dst.display()))?;
    for entry in fs::read_dir(src).map_err(|e| format!("readdir '{}': {e}", src.display()))? {
        let entry = entry.map_err(|e| format!("readdir entry: {e}"))?;
        let sp = entry.path();
        let dp = dst.join(entry.file_name());
        if sp.is_dir() {
            copy_dir_recursive_bounded(&sp, &dp, depth + 1)?;
        } else if sp.is_file() {
            fs::copy(&sp, &dp).map_err(|e| format!("copy '{}' -> '{}': {e}", sp.display(), dp.display()))?;
        }
    }
    Ok(())
}

#[allow(dead_code)]
fn materialize_pending_symlinks(pending: &[(PathBuf, String)]) -> Result<(), String> {
    if pending.is_empty() {
        return Ok(());
    }
    let mut remaining: Vec<(PathBuf, String)> = pending.to_vec();
    for _pass in 0..4 {
        if remaining.is_empty() {
            break;
        }
        let mut next = Vec::new();
        let mut progress = false;
        for (dest, target) in remaining {
            let parent = dest.parent().unwrap_or_else(|| Path::new("."));
            let resolved = parent.join(&target);
            if resolved.is_dir() {
                if let Some(p) = dest.parent() {
                    let _ = fs::create_dir_all(p);
                }
                copy_dir_recursive_bounded(&resolved, &dest, 0)?;
                progress = true;
            } else if resolved.is_file() {
                if let Some(p) = dest.parent() {
                    let _ = fs::create_dir_all(p);
                }
                fs::copy(&resolved, &dest).map_err(|e| {
                    format!("copy symlink target '{}' -> '{}': {e}", resolved.display(), dest.display())
                })?;
                progress = true;
            } else {
                next.push((dest, target));
            }
        }
        remaining = next;
        if !progress {
            break;
        }
    }
    Ok(())
}

fn validate_symlink_target(out_dir: &Path, rel: &str, target: &str) -> Result<(), String> {
    if target.contains('\0') || target.contains('\\') {
        return Err(format!("unsafe character in symlink target '{target}'"));
    }
    if target.starts_with('/') {
        return Err(format!("absolute symlink target rejected: '{target}'"));
    }
    let mut stack: Vec<String> = Vec::new();
    let rel_parts: Vec<&str> = rel.split('/').collect();
    for seg in &rel_parts[..rel_parts.len().saturating_sub(1)] {
        if !seg.is_empty() && *seg != "." {
            stack.push((*seg).to_string());
        }
    }
    for seg in target.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            if stack.pop().is_none() {
                return Err(format!(
                    "symlink target '{target}' escapes extraction root '{}'",
                    out_dir.display()
                ));
            }
        } else {
            stack.push(seg.to_string());
        }
    }
    Ok(())
}

fn check_no_symlink_ancestors(out_dir: &Path, rel: &str) -> Result<(), String> {
    let mut cur = out_dir.to_path_buf();
    let parts: Vec<&str> = rel.split('/').collect();
    for seg in &parts[..parts.len().saturating_sub(1)] {
        cur.push(seg);
        if let Ok(meta) = fs::symlink_metadata(&cur) {
            if meta.file_type().is_symlink() {
                return Err(format!(
                    "refusing to traverse pre-existing symlink directory '{}' while extracting '{rel}'",
                    cur.display()
                ));
            }
        }
    }
    Ok(())
}

fn extract_cpio_stream<R: Read>(
    mut reader: R,
    out_dir: &Path,
    slim: bool,
) -> Result<(usize, Vec<String>), String> {
    let mut extracted_files = 0usize;
    let mut sdk_dirs: BTreeSet<String> = BTreeSet::new();
    let mut _pending_symlinks: Vec<(PathBuf, String)> = Vec::new();

    loop {
        let mut magic = [0u8; 6];
        match read_exact_or_eof(&mut reader, &mut magic)
            .map_err(|e| format!("read cpio magic: {e}"))?
        {
            false => break,
            true => {}
        }

        let (mode, namesize, filesize, pad4) = if &magic == b"070707" {
            let mut rest = [0u8; 70];
            reader
                .read_exact(&mut rest)
                .map_err(|e| format!("read cpio 070707 header: {e}"))?;
            let mode = parse_octal(&rest[12..18])? as u32;
            let namesize = parse_octal(&rest[53..59])? as usize;
            let filesize = parse_octal(&rest[59..70])?;
            (mode, namesize, filesize, false)
        } else if &magic == b"070701" || &magic == b"070702" {
            let mut rest = [0u8; 104];
            reader
                .read_exact(&mut rest)
                .map_err(|e| format!("read cpio 070701 header: {e}"))?;
            let mode = parse_hex(&rest[8..16])? as u32;
            let filesize = parse_hex(&rest[48..56])?;
            let namesize = parse_hex(&rest[88..96])? as usize;
            (mode, namesize, filesize, true)
        } else {
            return Err(format!(
                "unsupported cpio header magic: {:?}",
                String::from_utf8_lossy(&magic)
            ));
        };

        if namesize == 0 || namesize > 65536 {
            return Err(format!("invalid cpio namesize: {namesize}"));
        }
        let mut name_buf = vec![0u8; namesize];
        reader
            .read_exact(&mut name_buf)
            .map_err(|e| format!("read cpio name: {e}"))?;
        if pad4 {
            let header_plus_name = 110 + namesize;
            let rem = header_plus_name % 4;
            if rem != 0 {
                discard_exact(&mut reader, (4 - rem) as u64)?;
            }
        }

        let raw_name = String::from_utf8_lossy(
            name_buf.strip_suffix(&[0]).unwrap_or(&name_buf),
        )
        .into_owned();
        if raw_name == "TRAILER!!!" {
            break;
        }

        let sanitized = sanitize_cpio_path(&raw_name)?;
        let file_type = mode & 0o170000;
        let is_dir = file_type == 0o040000;
        let is_symlink = file_type == 0o120000;
        let is_reg = file_type == 0o100000 || file_type == 0;

        let should_extract = match sanitized.as_deref() {
            None => false,
            Some(rel) => {
                if slim {
                    if let Some((sdk_rel, keep)) = match_slim_sdk(rel) {
                        if keep {
                            sdk_dirs.insert(out_dir.join(&sdk_rel).to_string_lossy().into_owned());
                        }
                        keep
                    } else {
                        false
                    }
                } else {
                    if let Some(sdk_rel) = find_sdk_rel(rel) {
                        sdk_dirs.insert(out_dir.join(&sdk_rel).to_string_lossy().into_owned());
                    }
                    true
                }
            }
        };

        if should_extract {
            let rel = sanitized.expect("should_extract implies Some(rel)");
            let dest = out_dir.join(&rel);
            check_no_symlink_ancestors(out_dir, &rel)?;
            if is_dir {
                fs::create_dir_all(&dest)
                    .map_err(|e| format!("mkdir '{}': {e}", dest.display()))?;
                discard_exact(&mut reader, filesize)?;
            } else if is_symlink {
                if filesize > 65536 {
                    return Err(format!("symlink target too large: {filesize}"));
                }
                let mut target_buf = vec![0u8; filesize as usize];
                reader
                    .read_exact(&mut target_buf)
                    .map_err(|e| format!("read symlink target: {e}"))?;
                let target = String::from_utf8(target_buf)
                    .map_err(|e| format!("invalid UTF-8 symlink target: {e}"))?;
                validate_symlink_target(out_dir, &rel, &target)?;
                ensure_parent_dir(&dest)?;
                #[cfg(unix)]
                {
                    create_symlink(&target, &dest)?;
                }
                #[cfg(not(unix))]
                {
                    let _ = create_symlink(&target, &dest);
                    _pending_symlinks.push((dest, target));
                }
                extracted_files += 1;
            } else if is_reg {
                ensure_parent_dir(&dest)?;
                if rel.ends_with(".tbd") && filesize <= 16 * 1024 * 1024 {
                    let mut buf = Vec::with_capacity(filesize as usize);
                    (&mut reader)
                        .take(filesize)
                        .read_to_end(&mut buf)
                        .map_err(|e| format!("read tbd '{}': {e}", dest.display()))?;
                    if let Some(patched) = normalize_tbd_targets_bytes(&buf) {
                        fs::write(&dest, patched.as_bytes())
                            .map_err(|e| format!("write '{}': {e}", dest.display()))?;
                    } else {
                        fs::write(&dest, &buf)
                            .map_err(|e| format!("write '{}': {e}", dest.display()))?;
                    }
                } else {
                    let mut out_file = File::create(&dest)
                        .map_err(|e| format!("create '{}': {e}", dest.display()))?;
                    let mut limited = (&mut reader).take(filesize);
                    io::copy(&mut limited, &mut out_file)
                        .map_err(|e| format!("write '{}': {e}", dest.display()))?;
                }
                if mode & 0o7777 != 0 {
                    set_unix_mode(&dest, mode & 0o7777)?;
                }
                extracted_files += 1;
            } else {
                discard_exact(&mut reader, filesize)?;
            }
        } else {
            discard_exact(&mut reader, filesize)?;
        }

        if pad4 {
            let rem = (filesize % 4) as usize;
            if rem != 0 {
                discard_exact(&mut reader, (4 - rem) as u64)?;
            }
        }
    }

    #[cfg(not(unix))]
    materialize_pending_symlinks(&_pending_symlinks)?;

    Ok((extracted_files, sdk_dirs.into_iter().collect()))
}

/// Normalizes Xcode 27+ beta `.tbd` `arm64e.x1-*` target slices so LLVM `ld64.lld`
/// can link against standard Darwin slices across TBD v4 YAML (inline or multiline) and TBD v5 JSON.
fn normalize_tbd_targets_bytes(raw: &[u8]) -> Option<String> {
    if raw.contains(&0) {
        return None;
    }
    let txt = std::str::from_utf8(raw).ok()?;
    if !txt.contains("arm64e.x1-") {
        return None;
    }

    // Handle TBD v5 JSON (`{ "tapi_tbd_version": 5, "main_library": { "target_info": [ ... ] } }`)
    if txt.trim_start().starts_with('{') {
        let replaced = txt.replace("arm64e.x1-", "arm64-");
        if let Ok(mut json_val) = serde_json::from_str::<serde_json::Value>(&replaced) {
            fn dedup_target_arrays(v: &mut serde_json::Value) {
                match v {
                    serde_json::Value::Array(arr) => {
                        let all_strings = !arr.is_empty() && arr.iter().all(|x| x.is_string());
                        let all_target_objs = !arr.is_empty()
                            && arr
                                .iter()
                                .all(|x| x.as_object().and_then(|o| o.get("target")).is_some());
                        if all_strings {
                            let mut seen = Vec::with_capacity(arr.len());
                            for item in arr.drain(..) {
                                if !seen.contains(&item) {
                                    seen.push(item);
                                }
                            }
                            *arr = seen;
                        } else if all_target_objs {
                            let mut seen_objs: Vec<serde_json::Value> = Vec::with_capacity(arr.len());
                            for mut item in arr.drain(..) {
                                dedup_target_arrays(&mut item);
                                if !seen_objs.contains(&item) {
                                    seen_objs.push(item);
                                }
                            }
                            *arr = seen_objs;
                        } else {
                            for item in arr.iter_mut() {
                                dedup_target_arrays(item);
                            }
                        }
                    }
                    serde_json::Value::Object(map) => {
                        for (_, val) in map.iter_mut() {
                            dedup_target_arrays(val);
                        }
                    }
                    _ => {}
                }
            }
            dedup_target_arrays(&mut json_val);
            if let Ok(serialized) = serde_json::to_string_pretty(&json_val) {
                if serialized != txt {
                    return Some(serialized);
                }
            }
        }
        return if replaced != txt { Some(replaced) } else { None };
    }

    // YAML TBD (v1..v4): replace all `arm64e.x1-<platform>` with `arm64-<platform>`
    let replaced = txt.replace("arm64e.x1-", "arm64-");
    let mut out = String::with_capacity(replaced.len() + 64);
    let mut in_dash_targets = false;
    let mut dash_indent: usize = 0;
    let mut seen_dash: Vec<String> = Vec::new();
    let mut bracket_buf: Option<(String, String)> = None;

    for segment in replaced.split_inclusive('\n') {
        if let Some((prefix, mut acc)) = bracket_buf.take() {
            acc.push_str(segment);
            if let Some(close_rel) = acc.find(']') {
                let mid = &acc[..close_rel];
                let post = &acc[close_rel..];
                let mut dedup: Vec<String> = Vec::new();
                for tok in mid.split(',').map(str::trim).filter(|s| !s.is_empty()) {
                    let ts = tok.to_string();
                    if !dedup.contains(&ts) {
                        dedup.push(ts);
                    }
                }
                out.push_str(&prefix);
                out.push(' ');
                out.push_str(&dedup.join(", "));
                out.push(' ');
                out.push_str(post);
            } else {
                bracket_buf = Some((prefix, acc));
            }
            continue;
        }

        let trimmed = segment.trim_start();
        let indent = segment.len() - trimmed.len();

        // Single-line or multiline `targets: [ ... ]`
        if trimmed.starts_with("targets:") || trimmed.starts_with("- targets:") {
            in_dash_targets = false;
            seen_dash.clear();
            if let Some(open) = segment.find('[') {
                if let Some(close) = segment.rfind(']') {
                    if close > open {
                        let pre = &segment[..=open];
                        let mid = &segment[open + 1..close];
                        let post = &segment[close..];
                        let mut dedup: Vec<String> = Vec::new();
                        for tok in mid.split(',').map(str::trim).filter(|s| !s.is_empty()) {
                            let ts = tok.to_string();
                            if !dedup.contains(&ts) {
                                dedup.push(ts);
                            }
                        }
                        out.push_str(pre);
                        out.push(' ');
                        out.push_str(&dedup.join(", "));
                        out.push(' ');
                        out.push_str(post);
                        continue;
                    }
                } else {
                    let pre = segment[..=open].to_string();
                    let rest = segment[open + 1..].to_string();
                    bracket_buf = Some((pre, rest));
                    continue;
                }
            } else if trimmed
                .trim_end()
                .strip_prefix("targets:")
                .or_else(|| trimmed.trim_end().strip_prefix("- targets:"))
                .map(|r| r.trim().is_empty())
                .unwrap_or(false)
            {
                in_dash_targets = true;
                dash_indent = indent;
                seen_dash.clear();
            }
            out.push_str(segment);
            continue;
        }

        if in_dash_targets {
            if trimmed.starts_with('-') && indent >= dash_indent {
                let item = trimmed[1..].trim().to_string();
                if seen_dash.contains(&item) {
                    continue;
                }
                seen_dash.push(item);
            } else if !trimmed.trim().is_empty() {
                in_dash_targets = false;
                seen_dash.clear();
            }
        }

        out.push_str(segment);
    }

    if let Some((prefix, acc)) = bracket_buf {
        out.push_str(&prefix);
        out.push_str(&acc);
    }

    if out != txt {
        Some(out)
    } else {
        None
    }
}

fn xip_extract_impl(spec: &XipExtractSpec) -> Result<(usize, Vec<String>), String> {
    if spec.xip_path.trim().is_empty() {
        return Err("xip_path must not be empty".to_string());
    }
    if spec.out_dir.trim().is_empty() {
        return Err("out_dir must not be empty".to_string());
    }
    let mut file = BufReader::new(
        File::open(&spec.xip_path)
            .map_err(|e| format!("open xip '{}': {e}", spec.xip_path))?,
    );
    let out_dir = PathBuf::from(&spec.out_dir);
    fs::create_dir_all(&out_dir)
        .map_err(|e| format!("create out_dir '{}': {e}", out_dir.display()))?;

    let mut hdr = [0u8; 28];
    file.read_exact(&mut hdr)
        .map_err(|e| format!("read XAR header: {e}"))?;
    if &hdr[0..4] != b"xar!" {
        return Err("invalid XAR magic (expected 'xar!')".to_string());
    }
    let header_size = u16::from_be_bytes([hdr[4], hdr[5]]);
    if header_size < 28 {
        return Err(format!("invalid XAR header size: {header_size}"));
    }
    let toc_len_compressed = u64::from_be_bytes(hdr[8..16].try_into().expect("8 bytes"));
    let toc_len_uncompressed = u64::from_be_bytes(hdr[16..24].try_into().expect("8 bytes"));
    if toc_len_compressed > 64 * 1024 * 1024 || toc_len_uncompressed > 256 * 1024 * 1024 {
        return Err("XAR TOC size exceeds safety limit".to_string());
    }

    file.seek(SeekFrom::Start(header_size as u64))
        .map_err(|e| format!("seek XAR TOC: {e}"))?;
    let mut toc_compressed = vec![0u8; toc_len_compressed as usize];
    file.read_exact(&mut toc_compressed)
        .map_err(|e| format!("read XAR TOC: {e}"))?;

    let mut toc_xml = Vec::with_capacity(toc_len_uncompressed as usize);
    const MAX_TOC_UNCOMPRESSED: u64 = 256 * 1024 * 1024;
    ZlibDecoder::new(Cursor::new(&toc_compressed))
        .take(MAX_TOC_UNCOMPRESSED + 1)
        .read_to_end(&mut toc_xml)
        .map_err(|e| format!("decompress XAR TOC: {e}"))?;
    if (toc_xml.len() as u64) > MAX_TOC_UNCOMPRESSED {
        return Err("decompressed XAR TOC exceeds 256 MiB safety limit".to_string());
    }

    let (content_rel_off, content_len, is_gzip) = parse_xar_content_entry(&toc_xml)?;
    let heap_start = (header_size as u64) + toc_len_compressed;
    let content_abs_off = heap_start
        .checked_add(content_rel_off)
        .ok_or_else(|| "XAR Content offset overflow".to_string())?;
    file.seek(SeekFrom::Start(content_abs_off))
        .map_err(|e| format!("seek XAR Content: {e}"))?;

    let content_reader = file.take(content_len);
    if is_gzip {
        let gz = GzDecoder::new(content_reader);
        let pbzx = PbzxReader::new(gz)?;
        extract_cpio_stream(pbzx, &out_dir, spec.slim)
    } else {
        let pbzx = PbzxReader::new(content_reader)?;
        extract_cpio_stream(pbzx, &out_dir, spec.slim)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::write::ZlibEncoder;
    use flate2::Compression;
    use std::io::Write;

    fn push_cpio_odc_entry(out: &mut Vec<u8>, path: &str, mode: u32, data: &[u8]) {
        let name_with_nul = format!("{path}\0");
        let hdr = format!(
            "070707{:06o}{:06o}{:06o}{:06o}{:06o}{:06o}{:06o}{:011o}{:06o}{:011o}",
            0u32,
            1u32,
            mode,
            0u32,
            0u32,
            1u32,
            0u32,
            0u64,
            name_with_nul.len(),
            data.len() as u64,
        );
        assert_eq!(hdr.len(), 76);
        out.extend_from_slice(hdr.as_bytes());
        out.extend_from_slice(name_with_nul.as_bytes());
        out.extend_from_slice(data);
    }

    fn build_synthetic_xip(cpio_bytes: &[u8], use_xz: bool) -> Vec<u8> {
        let mut pbzx = Vec::new();
        pbzx.extend_from_slice(b"pbzx");
        pbzx.extend_from_slice(&0x0100_0000u64.to_be_bytes());
        let chunk_payload = if use_xz {
            let mut xz_out = Vec::new();
            lzma_rs::xz_compress(&mut Cursor::new(cpio_bytes), &mut xz_out).unwrap();
            xz_out
        } else {
            cpio_bytes.to_vec()
        };
        pbzx.extend_from_slice(&(cpio_bytes.len() as u64).to_be_bytes());
        pbzx.extend_from_slice(&(chunk_payload.len() as u64).to_be_bytes());
        pbzx.extend_from_slice(&chunk_payload);

        let toc_xml = format!(
            r#"<?xml version="1.0" encoding="UTF-8"?>
<xar><toc><file id="1"><name>Content</name><type>file</type><data><length>{}</length><offset>0</offset><size>{}</size><encoding style="application/octet-stream"/></data></file></toc></xar>"#,
            pbzx.len(),
            pbzx.len()
        );
        let mut z = ZlibEncoder::new(Vec::new(), Compression::default());
        z.write_all(toc_xml.as_bytes()).unwrap();
        let toc_comp = z.finish().unwrap();

        let mut xar = Vec::new();
        xar.extend_from_slice(b"xar!");
        xar.extend_from_slice(&28u16.to_be_bytes());
        xar.extend_from_slice(&1u16.to_be_bytes());
        xar.extend_from_slice(&(toc_comp.len() as u64).to_be_bytes());
        xar.extend_from_slice(&(toc_xml.len() as u64).to_be_bytes());
        xar.extend_from_slice(&1u32.to_be_bytes());
        xar.extend_from_slice(&toc_comp);
        xar.extend_from_slice(&pbzx);
        xar
    }

    #[test]
    fn xip_extract_slim_and_rejects_traversal() {
        let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .join("scratchpad")
            .join("rust_unit_xip");
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();

        let mut cpio = Vec::new();
        push_cpio_odc_entry(
            &mut cpio,
            "./Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk/SDKSettings.json",
            0o100644,
            br#"{"CanonicalName":"iphoneos18.0"}"#,
        );
        push_cpio_odc_entry(
            &mut cpio,
            "./Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk/usr/lib/libSystem.B.tbd",
            0o100644,
            b"--- !tapi-tbd\n",
        );
        push_cpio_odc_entry(
            &mut cpio,
            "./Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk/System/Library/Frameworks/UIKit.framework/Headers/UIKit.h",
            0o100644,
            b"// UIKit\n",
        );
        push_cpio_odc_entry(
            &mut cpio,
            "./Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk/System/Library/Frameworks/Cocoa.framework/Versions/A/Headers/Cocoa.h",
            0o100644,
            b"// Cocoa\n",
        );
        push_cpio_odc_entry(
            &mut cpio,
            "./Xcode.app/Contents/MacOS/Xcode",
            0o100755,
            b"HUGE_IDE_BINARY_SHOULD_BE_SKIPPED",
        );
        push_cpio_odc_entry(&mut cpio, "TRAILER!!!", 0o100644, &[]);

        let xip_path = dir.join("Xcode_test.xip");
        fs::write(&xip_path, build_synthetic_xip(&cpio, true)).unwrap();

        let out_dir = dir.join("out");
        let (count, sdks) = xip_extract_impl(&XipExtractSpec {
            xip_path: xip_path.to_string_lossy().into_owned(),
            out_dir: out_dir.to_string_lossy().into_owned(),
            slim: true,
        })
        .unwrap();

        assert_eq!(count, 4);
        assert_eq!(sdks.len(), 2);
        assert!(sdks.iter().any(|s| s.ends_with("iPhoneOS.sdk")));
        assert!(sdks.iter().any(|s| s.ends_with("MacOSX.sdk")));
        assert!(out_dir
            .join("Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk/SDKSettings.json")
            .is_file());
        assert!(out_dir
            .join("Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk/System/Library/Frameworks/Cocoa.framework/Versions/A/Headers/Cocoa.h")
            .is_file());
        assert!(out_dir
            .join("Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk/usr/lib/libSystem.B.tbd")
            .is_file());
        assert!(!out_dir.join("Xcode.app/Contents/MacOS/Xcode").exists());

        // Path traversal must be rejected
        let mut bad_cpio = Vec::new();
        push_cpio_odc_entry(&mut bad_cpio, "../escape.txt", 0o100644, b"evil");
        push_cpio_odc_entry(&mut bad_cpio, "TRAILER!!!", 0o100644, &[]);
        let bad_xip = dir.join("bad.xip");
        fs::write(&bad_xip, build_synthetic_xip(&bad_cpio, false)).unwrap();
        let err = xip_extract_impl(&XipExtractSpec {
            xip_path: bad_xip.to_string_lossy().into_owned(),
            out_dir: dir.join("bad_out").to_string_lossy().into_owned(),
            slim: true,
        })
        .unwrap_err();
        assert!(err.contains(".."));

        // Relative symlink escaping out_dir must also be rejected
        let mut bad_sym_cpio = Vec::new();
        push_cpio_odc_entry(&mut bad_sym_cpio, "sub/escape_link", 0o120777, b"../../outside");
        push_cpio_odc_entry(&mut bad_sym_cpio, "TRAILER!!!", 0o100644, &[]);
        let bad_sym_xip = dir.join("bad_sym.xip");
        fs::write(&bad_sym_xip, build_synthetic_xip(&bad_sym_cpio, false)).unwrap();
        let sym_err = xip_extract_impl(&XipExtractSpec {
            xip_path: bad_sym_xip.to_string_lossy().into_owned(),
            out_dir: dir.join("bad_sym_out").to_string_lossy().into_owned(),
            slim: false,
        })
        .unwrap_err();
        assert!(sym_err.contains("escapes extraction root"));

        // Verify two-hop symlink materialization helper (used on Windows for .framework/Headers)
        let mat_root = dir.join("mat_fw");
        let hdr_dir = mat_root.join("Versions/A/Headers");
        fs::create_dir_all(&hdr_dir).unwrap();
        fs::write(hdr_dir.join("Cocoa.h"), b"// Cocoa\n").unwrap();
        let pending = vec![
            (mat_root.join("Headers"), "Versions/Current/Headers".to_string()),
            (mat_root.join("Versions/Current"), "A".to_string()),
        ];
        materialize_pending_symlinks(&pending).unwrap();
        assert!(mat_root.join("Headers/Cocoa.h").is_file());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn normalize_tbd_replaces_arm64e_x1_for_lld() {
        let input = "--- !tapi-tbd\ntbd-version:     4\ntargets:         [ arm64e-ios, arm64e.x1-ios ]\nreexported-libraries:\n  - targets:         [ arm64-macos, arm64e-macos, arm64e.x1-macos, arm64-maccatalyst, arm64e.x1-maccatalyst ]\n";
        let normalized = normalize_tbd_targets_bytes(input.as_bytes()).expect("should normalize");
        assert!(normalized.contains("[ arm64e-ios, arm64-ios ]"));
        assert!(normalized.contains("arm64-macos, arm64e-macos, arm64-maccatalyst ]"));
        assert!(!normalized.contains("arm64e.x1"));

        // Multiline YAML targets list
        let multiline = "--- !tapi-tbd\ntbd-version: 4\ntargets:\n  - arm64-tvos\n  - arm64e.x1-tvos\n  - arm64e.x1-watchos\n";
        let norm_multi =
            normalize_tbd_targets_bytes(multiline.as_bytes()).expect("should normalize multiline");
        assert_eq!(norm_multi.matches("- arm64-tvos").count(), 1);
        assert!(norm_multi.contains("- arm64-watchos"));
        assert!(!norm_multi.contains("arm64e.x1"));

        // Multiline YAML bracket targets list
        let multi_bracket = "--- !tapi-tbd\ntbd-version: 4\ntargets: [\n  arm64-ios, arm64e.x1-ios,\n  arm64-maccatalyst, arm64e.x1-maccatalyst ]\n";
        let norm_bracket = normalize_tbd_targets_bytes(multi_bracket.as_bytes())
            .expect("should normalize multiline bracket");
        assert_eq!(norm_bracket.matches("arm64-ios").count(), 1);
        assert_eq!(norm_bracket.matches("arm64-maccatalyst").count(), 1);

        // TBD v5 JSON (both target_info objects and targets arrays)
        let tbd_v5 = r#"{"tapi_tbd_version":5,"main_library":{"target_info":[{"target":"arm64-ios"},{"target":"arm64e.x1-ios"}],"targets":["arm64-ios","arm64e.x1-ios","arm64e.x1-maccatalyst"]}}"#;
        let norm_v5 =
            normalize_tbd_targets_bytes(tbd_v5.as_bytes()).expect("should normalize TBD v5 JSON");
        assert!(!norm_v5.contains("arm64e.x1"));
        assert!(norm_v5.contains("arm64-maccatalyst"));
        let v5_val: serde_json::Value = serde_json::from_str(&norm_v5).unwrap();
        let ti = v5_val.pointer("/main_library/target_info").unwrap().as_array().unwrap();
        assert_eq!(ti.len(), 1);

        let normal = "--- !tapi-tbd\ntargets: [ arm64-macos, arm64e-macos ]\n";
        assert!(normalize_tbd_targets_bytes(normal.as_bytes()).is_none());
    }
}
