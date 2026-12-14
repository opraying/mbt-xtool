use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::{self, Cursor, Read};
use std::path::{Path, PathBuf};
use std::time::Duration;

use flate2::read::DeflateDecoder;
use reqwest::header::RANGE;
use serde::{Deserialize, Serialize};
use xml::reader::{EventReader, XmlEvent};
use zip::ZipArchive;

use crate::{ensure_parent_dir, return_err, return_json, slice_from_raw};

#[derive(Deserialize)]
struct WinAppSdkSpec {
    #[serde(default)]
    out_dir: String,
    #[serde(default = "default_version")]
    version: String,
    #[serde(default = "default_arch")]
    arch: String,
    #[serde(default)]
    accept_license: bool,
    #[serde(default)]
    source_path: Option<String>,
    #[serde(default = "default_mode")]
    mode: String,
}

fn default_version() -> String {
    "1.8".to_string()
}

fn default_arch() -> String {
    "x64".to_string()
}

fn default_mode() -> String {
    "install".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct ActivatableClassEntry {
    pub(crate) id: String,
    pub(crate) threading_model: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct InProcessServerEntry {
    pub(crate) path: String,
    pub(crate) classes: Vec<ActivatableClassEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct WinAppSdkMeta {
    ok: bool,
    nuget_version: String,
    package_name: String,
    package_version: String,
    publisher: String,
    arch: String,
    out_dir: String,
    extracted_files: usize,
    in_process_servers: Vec<InProcessServerEntry>,
}

#[derive(Deserialize)]
struct NuGetIndexResp {
    #[serde(default)]
    versions: Vec<String>,
}

struct CdEntryInfo {
    name: String,
    method: u16,
    crc32: u32,
    comp_size: u32,
    uncomp_size: u32,
    local_header_off: u64,
}

enum RangeFetchErr {
    MissingEntry(String),
    Fallback(String),
}

#[no_mangle]
pub extern "C" fn xtool_winappsdk_install(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    crate::ffi_guard(out_len, || {
        let bytes = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let spec: WinAppSdkSpec = match serde_json::from_slice(bytes) {
            Ok(s) => s,
            Err(e) => return return_err(&format!("invalid winappsdk JSON: {e}"), out_len),
        };
        match winappsdk_impl(&spec) {
            Ok(meta) => return_json(&meta, out_len),
            Err(e) => return_err(&e, out_len),
        }
    })
}

fn normalize_arch(raw: &str) -> Result<&'static str, String> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "x64" | "x86_64" | "amd64" => Ok("x64"),
        "arm64" | "aarch64" => Ok("arm64"),
        other => Err(format!(
            "unsupported Windows App SDK architecture '{other}' (expected x64 or arm64)"
        )),
    }
}

fn sanitize_rel_subpath(raw: &str) -> Result<Option<String>, String> {
    let normalized = raw.replace('\\', "/");
    if normalized.contains('\0') {
        return Err("NUL byte in archive path".to_string());
    }
    let mut parts = Vec::new();
    for seg in normalized.trim_start_matches('/').split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            return Err(format!("path traversal '..' rejected in entry '{raw}'"));
        }
        parts.push(seg);
    }
    if parts.is_empty() {
        Ok(None)
    } else {
        Ok(Some(parts.join("/")))
    }
}

fn should_skip_msix_metadata(rel: &str) -> bool {
    let low = rel.to_ascii_lowercase();
    matches!(
        low.as_str(),
        "appxsignature.p7x" | "appxblockmap.xml" | "[content_types].xml"
    ) || low == "appxmetadata"
        || low.starts_with("appxmetadata/")
}

fn compare_dotted_versions(a: &str, b: &str) -> std::cmp::Ordering {
    let pa: Vec<u64> = a.split('.').map(|s| s.parse::<u64>().unwrap_or(0)).collect();
    let pb: Vec<u64> = b.split('.').map(|s| s.parse::<u64>().unwrap_or(0)).collect();
    let max_len = pa.len().max(pb.len());
    for i in 0..max_len {
        let va = *pa.get(i).unwrap_or(&0);
        let vb = *pb.get(i).unwrap_or(&0);
        match va.cmp(&vb) {
            std::cmp::Ordering::Equal => continue,
            ord => return ord,
        }
    }
    a.cmp(b)
}

fn resolve_nuget_version(requested: &str, versions: &[String]) -> Result<String, String> {
    let req = requested.trim();
    if req.is_empty() {
        return Err("winappsdk version must not be empty".to_string());
    }
    if versions.iter().any(|v| v == req) {
        return Ok(req.to_string());
    }
    let prefix = if req.ends_with('.') {
        req.to_string()
    } else {
        format!("{req}.")
    };
    versions
        .iter()
        .filter(|v| !v.contains('-') && v.starts_with(&prefix))
        .max_by(|a, b| compare_dotted_versions(a, b))
        .cloned()
        .ok_or_else(|| {
            format!("no stable Microsoft.WindowsAppSDK.Runtime version found matching '{req}'")
        })
}

fn parse_le_u16(b: &[u8], off: usize) -> u16 {
    u16::from_le_bytes([b[off], b[off + 1]])
}

fn parse_le_u32(b: &[u8], off: usize) -> u32 {
    u32::from_le_bytes([b[off], b[off + 1], b[off + 2], b[off + 3]])
}

fn select_runtime_msix_name<'a, I>(names: I, arch: &str, major_minor: &str) -> Option<String>
where
    I: Iterator<Item = &'a str>,
{
    let arch_dir = format!("tools/msix/win10-{arch}/");
    let preferred = format!("{arch_dir}microsoft.windowsappruntime.{major_minor}.msix");
    let mut fallback: Option<String> = None;
    for raw in names {
        let norm = raw.replace('\\', "/");
        let low = norm.to_ascii_lowercase();
        if !low.starts_with(&arch_dir) || !low.ends_with(".msix") {
            continue;
        }
        if low == preferred {
            return Some(norm);
        }
        let file = low.strip_prefix(&arch_dir).unwrap_or("");
        if file.starts_with("microsoft.windowsappruntime.")
            && !file.contains(".ddlm.")
            && !file.contains(".singleton.")
            && !file.contains(".main.")
        {
            fallback = Some(norm);
        }
    }
    fallback
}

fn select_foundation_bootstrap_name<'a, I>(names: I, arch: &str) -> Option<String>
where
    I: Iterator<Item = &'a str>,
{
    let expected = format!("runtimes/win-{arch}/native/microsoft.windowsappruntime.bootstrap.dll");
    for raw in names {
        let norm = raw.replace('\\', "/");
        if norm.to_ascii_lowercase() == expected {
            return Some(norm);
        }
    }
    None
}

fn find_valid_eocd(tail: &[u8]) -> Option<(u64, u64)> {
    let mut search_end = tail.len();
    while search_end >= 22 {
        let slice = &tail[..search_end];
        let eocd_off = slice.windows(4).rposition(|w| w == b"PK\x05\x06")?;
        if eocd_off + 22 <= tail.len() {
            let comment_len = parse_le_u16(tail, eocd_off + 20) as usize;
            if eocd_off + 22 + comment_len == tail.len() {
                let cd_size = parse_le_u32(tail, eocd_off + 12) as u64;
                let cd_off = parse_le_u32(tail, eocd_off + 16) as u64;
                return Some((cd_size, cd_off));
            }
        }
        search_end = eocd_off.saturating_add(3);
    }
    None
}

fn parse_central_directory(cd: &[u8]) -> Result<Vec<CdEntryInfo>, String> {
    let mut entries = Vec::new();
    let mut pos = 0usize;
    while pos + 46 <= cd.len() {
        if &cd[pos..pos + 4] != b"PK\x01\x02" {
            return Err("invalid ZIP central directory header".to_string());
        }
        let method = parse_le_u16(cd, pos + 10);
        let crc32 = parse_le_u32(cd, pos + 16);
        let comp_size = parse_le_u32(cd, pos + 20);
        let uncomp_size = parse_le_u32(cd, pos + 24);
        let nlen = parse_le_u16(cd, pos + 28) as usize;
        let elen = parse_le_u16(cd, pos + 30) as usize;
        let clen = parse_le_u16(cd, pos + 32) as usize;
        let local_header_off = parse_le_u32(cd, pos + 42) as u64;
        if pos + 46 + nlen + elen + clen > cd.len() {
            return Err("truncated ZIP central directory entry".to_string());
        }
        let name = String::from_utf8_lossy(&cd[pos + 46..pos + 46 + nlen]).into_owned();
        entries.push(CdEntryInfo {
            name,
            method,
            crc32,
            comp_size,
            uncomp_size,
            local_header_off,
        });
        pos += 46 + nlen + elen + clen;
    }
    Ok(entries)
}

fn try_fetch_zip_entry_via_range<F>(
    client: &reqwest::blocking::Client,
    nupkg_url: &str,
    select_fn: &F,
    missing_label: &str,
) -> Result<Vec<u8>, RangeFetchErr>
where
    F: Fn(&[&str]) -> Option<String>,
{
    let head_resp = client
        .head(nupkg_url)
        .send()
        .and_then(|r| r.error_for_status())
        .map_err(|e| RangeFetchErr::Fallback(format!("HEAD failed: {e}")))?;
    let total_len = head_resp
        .headers()
        .get(reqwest::header::CONTENT_LENGTH)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.parse::<u64>().ok())
        .ok_or_else(|| RangeFetchErr::Fallback("HEAD missing Content-Length".to_string()))?;

    if total_len < 22 || total_len > u32::MAX as u64 {
        return Err(RangeFetchErr::Fallback(
            "archive size incompatible with standard EOCD range fetch".to_string(),
        ));
    }
    let tail_window = total_len.min(65536);
    let tail_start = total_len - tail_window;
    let tail_resp = client
        .get(nupkg_url)
        .header(RANGE, format!("bytes={tail_start}-{}", total_len - 1))
        .send()
        .map_err(|e| RangeFetchErr::Fallback(format!("Range tail failed: {e}")))?;
    if tail_resp.status() != reqwest::StatusCode::PARTIAL_CONTENT {
        return Err(RangeFetchErr::Fallback(format!(
            "Range tail returned HTTP {}",
            tail_resp.status()
        )));
    }
    let tail = tail_resp
        .bytes()
        .map_err(|e| RangeFetchErr::Fallback(format!("read tail: {e}")))?;
    let (cd_size, cd_off) = find_valid_eocd(&tail)
        .ok_or_else(|| RangeFetchErr::Fallback("valid EOCD not found in tail".to_string()))?;
    if cd_size == 0
        || cd_size == u32::MAX as u64
        || cd_off == u32::MAX as u64
        || cd_off.saturating_add(cd_size) > total_len
    {
        return Err(RangeFetchErr::Fallback(
            "ZIP64 or out-of-bounds central directory".to_string(),
        ));
    }

    let cd_resp = client
        .get(nupkg_url)
        .header(RANGE, format!("bytes={cd_off}-{}", cd_off + cd_size - 1))
        .send()
        .map_err(|e| RangeFetchErr::Fallback(format!("Range CD failed: {e}")))?;
    if cd_resp.status() != reqwest::StatusCode::PARTIAL_CONTENT {
        return Err(RangeFetchErr::Fallback(format!(
            "Range CD returned HTTP {}",
            cd_resp.status()
        )));
    }
    let cd_bytes = cd_resp
        .bytes()
        .map_err(|e| RangeFetchErr::Fallback(format!("read CD: {e}")))?;
    let entries = parse_central_directory(&cd_bytes).map_err(RangeFetchErr::Fallback)?;
    let name_refs: Vec<&str> = entries.iter().map(|e| e.name.as_str()).collect();
    let target_name =
        select_fn(&name_refs).ok_or_else(|| RangeFetchErr::MissingEntry(missing_label.to_string()))?;
    let entry = entries
        .iter()
        .find(|e| e.name == target_name)
        .ok_or_else(|| RangeFetchErr::MissingEntry(missing_label.to_string()))?;

    if entry.comp_size == u32::MAX
        || entry.uncomp_size == u32::MAX
        || entry.local_header_off == u32::MAX as u64
    {
        return Err(RangeFetchErr::Fallback("ZIP64 entry requires full download".to_string()));
    }

    let fetch_end = entry
        .local_header_off
        .saturating_add(4096)
        .saturating_add(entry.comp_size as u64)
        .min(total_len - 1);
    let chunk_resp = client
        .get(nupkg_url)
        .header(RANGE, format!("bytes={}-{fetch_end}", entry.local_header_off))
        .send()
        .map_err(|e| RangeFetchErr::Fallback(format!("Range entry failed: {e}")))?;
    if chunk_resp.status() != reqwest::StatusCode::PARTIAL_CONTENT {
        return Err(RangeFetchErr::Fallback(format!(
            "Range entry returned HTTP {}",
            chunk_resp.status()
        )));
    }
    let chunk = chunk_resp
        .bytes()
        .map_err(|e| RangeFetchErr::Fallback(format!("read entry chunk: {e}")))?;
    if chunk.len() < 30 || &chunk[0..4] != b"PK\x03\x04" {
        return Err(RangeFetchErr::Fallback(
            "invalid ZIP local file header in range response".to_string(),
        ));
    }
    let lfh_nlen = parse_le_u16(&chunk, 26) as usize;
    let lfh_elen = parse_le_u16(&chunk, 28) as usize;
    let data_start = 30usize.saturating_add(lfh_nlen).saturating_add(lfh_elen);
    let data_end = data_start.saturating_add(entry.comp_size as usize);
    if data_end > chunk.len() {
        return Err(RangeFetchErr::Fallback(
            "truncated ZIP payload in range response".to_string(),
        ));
    }
    let compressed = &chunk[data_start..data_end];
    let decoded = match entry.method {
        0 => compressed.to_vec(),
        8 => {
            let mut decoder = DeflateDecoder::new(compressed);
            let mut out = Vec::with_capacity(entry.uncomp_size as usize);
            decoder
                .read_to_end(&mut out)
                .map_err(|e| RangeFetchErr::Fallback(format!("deflate entry: {e}")))?;
            out
        }
        other => {
            return Err(RangeFetchErr::Fallback(format!(
                "unsupported ZIP compression method {other}"
            )))
        }
    };
    if decoded.len() != entry.uncomp_size as usize {
        return Err(RangeFetchErr::Fallback(format!(
            "uncompressed size mismatch: expected {}, got {}",
            entry.uncomp_size,
            decoded.len()
        )));
    }
    if crate::ieee_crc32(&decoded) != entry.crc32 {
        return Err(RangeFetchErr::Fallback(format!(
            "CRC-32 mismatch for '{target_name}'"
        )));
    }
    Ok(decoded)
}

fn fetch_zip_entry_from_nuget<F>(
    client: &reqwest::blocking::Client,
    base_url: &str,
    pkg_id: &str,
    requested_version: &str,
    select_fn: F,
    missing_label: &str,
) -> Result<(String, Vec<u8>), String>
where
    F: Fn(&[&str]) -> Option<String>,
{
    let base = base_url.trim_end_matches('/');
    let index_url = format!("{base}/{pkg_id}/index.json");
    let index_bytes = client
        .get(&index_url)
        .send()
        .map_err(|e| format!("NuGet index '{index_url}' request failed: {e}"))?
        .error_for_status()
        .map_err(|e| format!("NuGet index '{index_url}' HTTP error: {e}"))?
        .bytes()
        .map_err(|e| format!("read NuGet index: {e}"))?;
    let index: NuGetIndexResp =
        serde_json::from_slice(&index_bytes).map_err(|e| format!("parse NuGet index: {e}"))?;
    let resolved_ver = resolve_nuget_version(requested_version, &index.versions)?;
    let nupkg_url = format!("{base}/{pkg_id}/{resolved_ver}/{pkg_id}.{resolved_ver}.nupkg");

    match try_fetch_zip_entry_via_range(client, &nupkg_url, &select_fn, missing_label) {
        Ok(bytes) => return Ok((resolved_ver, bytes)),
        Err(RangeFetchErr::MissingEntry(msg)) => {
            return Err(format!("{msg} in {pkg_id} {resolved_ver}"));
        }
        Err(RangeFetchErr::Fallback(_reason)) => {}
    }

    // Automatic fallback when HTTP Range / HEAD / CRC-32 / ZIP64 requires full archive
    let nupkg_bytes = client
        .get(&nupkg_url)
        .send()
        .and_then(|r| r.error_for_status())
        .map_err(|e| format!("download '{nupkg_url}' failed: {e}"))?
        .bytes()
        .map_err(|e| format!("read '{nupkg_url}': {e}"))?;
    let bytes = extract_entry_from_nupkg_bytes(&nupkg_bytes, &select_fn, missing_label, &resolved_ver)?;
    Ok((resolved_ver, bytes))
}

fn fetch_msix_from_nuget_base(
    client: &reqwest::blocking::Client,
    base_url: &str,
    version: &str,
    arch: &str,
) -> Result<(String, Vec<u8>), String> {
    let mut ver_parts = version.trim().split('.');
    let major = ver_parts.next().unwrap_or("1");
    let minor = ver_parts.next().unwrap_or("8");
    let major_minor = format!("{major}.{minor}");
    let label = format!("runtime MSIX for win10-{arch}");
    fetch_zip_entry_from_nuget(
        client,
        base_url,
        "microsoft.windowsappsdk.runtime",
        version,
        |names| select_runtime_msix_name(names.iter().copied(), arch, &major_minor),
        &label,
    )
}

fn fetch_bootstrap_dll_from_nuget_base(
    client: &reqwest::blocking::Client,
    base_url: &str,
    version: &str,
    arch: &str,
) -> Result<Vec<u8>, String> {
    let label = format!("Microsoft.WindowsAppRuntime.Bootstrap.dll for win-{arch}");
    let (_, bytes) = fetch_zip_entry_from_nuget(
        client,
        base_url,
        "microsoft.windowsappsdk.foundation",
        version,
        |names| select_foundation_bootstrap_name(names.iter().copied(), arch),
        &label,
    )?;
    Ok(bytes)
}

fn extract_entry_from_nupkg_bytes<F>(
    nupkg_bytes: &[u8],
    select_fn: &F,
    missing_label: &str,
    resolved_ver: &str,
) -> Result<Vec<u8>, String>
where
    F: Fn(&[&str]) -> Option<String>,
{
    let mut archive = ZipArchive::new(Cursor::new(nupkg_bytes))
        .map_err(|e| format!("open nupkg zip: {e}"))?;
    let names: Vec<String> = (0..archive.len())
        .filter_map(|i| archive.by_index(i).ok().map(|e| e.name().to_string()))
        .collect();
    let refs: Vec<&str> = names.iter().map(String::as_str).collect();
    let target_name = select_fn(&refs)
        .ok_or_else(|| format!("{missing_label} not found inside package {resolved_ver}"))?;
    let mut entry = archive
        .by_name(&target_name)
        .map_err(|e| format!("open '{target_name}' in nupkg: {e}"))?;
    let mut out = Vec::new();
    entry
        .read_to_end(&mut out)
        .map_err(|e| format!("read '{target_name}': {e}"))?;
    Ok(out)
}

fn extract_msix_from_nupkg_bytes(
    nupkg_bytes: &[u8],
    arch: &str,
    major_minor: &str,
    resolved_ver: &str,
) -> Result<Vec<u8>, String> {
    let label = format!("runtime MSIX for win10-{arch}");
    extract_entry_from_nupkg_bytes(
        nupkg_bytes,
        &|names| select_runtime_msix_name(names.iter().copied(), arch, major_minor),
        &label,
        resolved_ver,
    )
}

fn unpack_msix_bytes(msix_bytes: &[u8], out_dir: &Path) -> Result<usize, String> {
    if out_dir.exists() {
        fs::remove_dir_all(out_dir)
            .map_err(|e| format!("clean '{}': {e}", out_dir.display()))?;
    }
    fs::create_dir_all(out_dir)
        .map_err(|e| format!("create '{}': {e}", out_dir.display()))?;
    let mut archive =
        ZipArchive::new(Cursor::new(msix_bytes)).map_err(|e| format!("open msix zip: {e}"))?;
    let mut count = 0usize;
    for i in 0..archive.len() {
        let mut entry = archive
            .by_index(i)
            .map_err(|e| format!("read msix entry #{i}: {e}"))?;
        if entry.is_dir() {
            continue;
        }
        let Some(rel) = sanitize_rel_subpath(entry.name())? else {
            continue;
        };
        if should_skip_msix_metadata(&rel) {
            continue;
        }
        let dest = out_dir.join(&rel);
        ensure_parent_dir(&dest)?;
        let mut out_f =
            File::create(&dest).map_err(|e| format!("create '{}': {e}", dest.display()))?;
        io::copy(&mut entry, &mut out_f)
            .map_err(|e| format!("write '{}': {e}", dest.display()))?;
        count += 1;
    }
    Ok(count)
}

fn copy_dir_recursive_filtered(src: &Path, dst: &Path, is_root: bool) -> Result<usize, String> {
    fs::create_dir_all(dst).map_err(|e| format!("create '{}': {e}", dst.display()))?;
    let mut count = 0usize;
    let rd = fs::read_dir(src).map_err(|e| format!("read_dir '{}': {e}", src.display()))?;
    for entry in rd.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if is_root && should_skip_msix_metadata(&name) {
            continue;
        }
        let src_p = entry.path();
        let dst_p = dst.join(&name);
        let ft = entry
            .file_type()
            .map_err(|e| format!("stat '{}': {e}", src_p.display()))?;
        if ft.is_dir() {
            count += copy_dir_recursive_filtered(&src_p, &dst_p, false)?;
        } else if ft.is_file() {
            fs::copy(&src_p, &dst_p).map_err(|e| {
                format!("copy '{}' -> '{}': {e}", src_p.display(), dst_p.display())
            })?;
            count += 1;
        }
    }
    Ok(count)
}

pub(crate) fn parse_appx_manifest_xml(
    xml_bytes: &[u8],
) -> Result<(String, String, String, String, Vec<InProcessServerEntry>), String> {
    let parser = EventReader::new(Cursor::new(xml_bytes));
    let mut pkg_name = String::new();
    let mut pkg_version = String::new();
    let mut publisher = String::new();
    let mut arch = String::new();

    let mut in_inproc_ext = false;
    let mut ext_depth = 0usize;
    let mut in_inproc_server = false;
    let mut in_path_elem = false;
    let mut cur_path = String::new();
    let mut cur_classes: Vec<ActivatableClassEntry> = Vec::new();

    let mut server_order: Vec<String> = Vec::new();
    let mut by_path: BTreeMap<String, Vec<ActivatableClassEntry>> = BTreeMap::new();

    for ev in parser {
        match ev.map_err(|e| format!("parse AppxManifest.xml: {e}"))? {
            XmlEvent::StartElement {
                name, attributes, ..
            } => {
                let local = name.local_name.as_str();
                if local == "Identity" && pkg_name.is_empty() {
                    for attr in &attributes {
                        match attr.name.local_name.as_str() {
                            "Name" => pkg_name = attr.value.clone(),
                            "Version" => pkg_version = attr.value.clone(),
                            "Publisher" => publisher = attr.value.clone(),
                            "ProcessorArchitecture" => arch = attr.value.clone(),
                            _ => {}
                        }
                    }
                } else if local == "Extension" {
                    let is_inproc = attributes.iter().any(|a| {
                        a.name.local_name == "Category"
                            && a.value == "windows.activatableClass.inProcessServer"
                    });
                    if is_inproc {
                        in_inproc_ext = true;
                        ext_depth = 1;
                    } else if in_inproc_ext {
                        ext_depth += 1;
                    }
                } else if in_inproc_ext {
                    ext_depth += 1;
                    match local {
                        "InProcessServer" => {
                            in_inproc_server = true;
                            cur_path.clear();
                            cur_classes.clear();
                        }
                        "Path" if in_inproc_server => {
                            in_path_elem = true;
                        }
                        "ActivatableClass" if in_inproc_server => {
                            let mut cid = String::new();
                            let mut tm = "both".to_string();
                            for attr in &attributes {
                                match attr.name.local_name.as_str() {
                                    "ActivatableClassId" => cid = attr.value.clone(),
                                    "ThreadingModel" => tm = attr.value.to_ascii_lowercase(),
                                    _ => {}
                                }
                            }
                            if !cid.is_empty() {
                                cur_classes.push(ActivatableClassEntry {
                                    id: cid,
                                    threading_model: tm,
                                });
                            }
                        }
                        _ => {}
                    }
                }
            }
            XmlEvent::Characters(s) | XmlEvent::CData(s) => {
                if in_path_elem {
                    cur_path.push_str(&s);
                }
            }
            XmlEvent::EndElement { name } => {
                let local = name.local_name.as_str();
                if in_inproc_ext {
                    if local == "Path" && in_path_elem {
                        in_path_elem = false;
                    } else if local == "InProcessServer" && in_inproc_server {
                        in_inproc_server = false;
                        let p = cur_path.trim().to_string();
                        if !p.is_empty() && !cur_classes.is_empty() {
                            if !by_path.contains_key(&p) {
                                server_order.push(p.clone());
                            }
                            by_path
                                .entry(p)
                                .or_default()
                                .extend(cur_classes.drain(..));
                        }
                    }
                    ext_depth = ext_depth.saturating_sub(1);
                    if ext_depth == 0 {
                        in_inproc_ext = false;
                    }
                }
            }
            _ => {}
        }
    }

    if pkg_name.is_empty() || pkg_version.is_empty() {
        return Err("AppxManifest.xml missing <Identity Name/Version>".to_string());
    }

    let servers = server_order
        .into_iter()
        .filter_map(|p| {
            by_path
                .remove(&p)
                .map(|classes| InProcessServerEntry { path: p, classes })
        })
        .collect();
    Ok((pkg_name, pkg_version, publisher, arch, servers))
}

fn find_appx_manifest_case_insensitive(dir: &Path) -> Option<PathBuf> {
    let exact = dir.join("AppxManifest.xml");
    if exact.is_file() {
        return Some(exact);
    }
    for entry in fs::read_dir(dir).ok()?.flatten() {
        if entry
            .file_name()
            .to_string_lossy()
            .eq_ignore_ascii_case("appxmanifest.xml")
            && entry.path().is_file()
        {
            return Some(entry.path());
        }
    }
    None
}

fn winappsdk_impl_with_base(
    spec: &WinAppSdkSpec,
    nuget_base: &str,
) -> Result<WinAppSdkMeta, String> {
    let mode = spec.mode.trim().to_ascii_lowercase();
    if mode == "inspect" {
        let dir_str = spec
            .source_path
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(&spec.out_dir);
        let dir = Path::new(dir_str);
        let manifest_path = find_appx_manifest_case_insensitive(dir).ok_or_else(|| {
            format!(
                "AppxManifest.xml not found under Windows App Runtime dir '{}'",
                dir.display()
            )
        })?;
        let xml_bytes = fs::read(&manifest_path)
            .map_err(|e| format!("read '{}': {e}", manifest_path.display()))?;
        let (pkg_name, pkg_ver, publisher, arch, servers) =
            parse_appx_manifest_xml(&xml_bytes)?;
        return Ok(WinAppSdkMeta {
            ok: true,
            nuget_version: String::new(),
            package_name: pkg_name,
            package_version: pkg_ver,
            publisher,
            arch,
            out_dir: dir.to_string_lossy().into_owned(),
            extracted_files: 0,
            in_process_servers: servers,
        });
    }

    if !spec.accept_license {
        return Err("Microsoft Windows App SDK license not accepted: accept_license must be true (--accept-ms-license; see Microsoft.WindowsAppSDK.Runtime license terms)".to_string());
    }
    if spec.out_dir.trim().is_empty() {
        return Err("out_dir must not be empty".to_string());
    }
    let arch = normalize_arch(&spec.arch)?;
    let out_dir = PathBuf::from(&spec.out_dir);
    let out_parent = out_dir.parent().unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(out_parent)
        .map_err(|e| format!("mkdir '{}': {e}", out_parent.display()))?;
    let tmp_name = format!(
        ".winappsdk_tmp_{}",
        out_dir
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("rt")
    );
    let tmp_dir = out_parent.join(format!("{tmp_name}.{}", std::process::id()));
    if tmp_dir.exists() {
        let _ = fs::remove_dir_all(&tmp_dir);
    }

    let res = (|| -> Result<WinAppSdkMeta, String> {
        let (nuget_version, mut extracted_files) = match spec
            .source_path
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(src_str) => {
                let src = Path::new(src_str);
                if src.is_dir() {
                    let n = copy_dir_recursive_filtered(src, &tmp_dir, true)?;
                    (spec.version.clone(), n)
                } else if src.is_file() {
                    let bytes =
                        fs::read(src).map_err(|e| format!("read '{}': {e}", src.display()))?;
                    let low = src_str.to_ascii_lowercase();
                    if low.ends_with(".nupkg") {
                        let mut parts = spec.version.split('.');
                        let mm = format!(
                            "{}.{}",
                            parts.next().unwrap_or("1"),
                            parts.next().unwrap_or("8")
                        );
                        let msix =
                            extract_msix_from_nupkg_bytes(&bytes, arch, &mm, &spec.version)?;
                        let n = unpack_msix_bytes(&msix, &tmp_dir)?;
                        (spec.version.clone(), n)
                    } else {
                        let n = unpack_msix_bytes(&bytes, &tmp_dir)?;
                        (spec.version.clone(), n)
                    }
                } else {
                    return Err(format!("winappsdk source_path not found: '{src_str}'"));
                }
            }
            None => {
                let client = reqwest::blocking::Client::builder()
                    .timeout(Duration::from_secs(120))
                    .user_agent("xtool_core/0.3")
                    .build()
                    .map_err(|e| format!("build HTTP client: {e}"))?;
                let (ver, msix_bytes) =
                    fetch_msix_from_nuget_base(&client, nuget_base, &spec.version, arch)?;
                let n = unpack_msix_bytes(&msix_bytes, &tmp_dir)?;
                // Best-effort companion fetch of Bootstrap.dll (0.4 MB) for framework-bootstrap mode
                let mm = {
                    let mut p = ver.split('.');
                    format!("{}.{}", p.next().unwrap_or("1"), p.next().unwrap_or("8"))
                };
                if let Ok(bootstrap_bytes) =
                    fetch_bootstrap_dll_from_nuget_base(&client, nuget_base, &mm, arch)
                {
                    let dst_bs = tmp_dir.join("Microsoft.WindowsAppRuntime.Bootstrap.dll");
                    if fs::write(&dst_bs, bootstrap_bytes).is_ok() {
                        crate::set_unix_mode(&dst_bs, 0o755)?;
                    }
                }
                (ver, n)
            }
        };

        if tmp_dir.join("Microsoft.WindowsAppRuntime.Bootstrap.dll").is_file() {
            extracted_files += 1;
        }

        let manifest_path = find_appx_manifest_case_insensitive(&tmp_dir).ok_or_else(|| {
            format!(
                "extracted Windows App SDK under '{}' is missing AppxManifest.xml",
                tmp_dir.display()
            )
        })?;
        let xml_bytes = fs::read(&manifest_path)
            .map_err(|e| format!("read '{}': {e}", manifest_path.display()))?;
        let (pkg_name, pkg_ver, publisher, manifest_arch, servers) =
            parse_appx_manifest_xml(&xml_bytes)?;

        let meta = WinAppSdkMeta {
            ok: true,
            nuget_version,
            package_name: pkg_name,
            package_version: pkg_ver,
            publisher,
            arch: if manifest_arch.is_empty() {
                arch.to_string()
            } else {
                manifest_arch
            },
            out_dir: out_dir.to_string_lossy().into_owned(),
            extracted_files,
            in_process_servers: servers,
        };

        let meta_bytes = serde_json::to_vec_pretty(&meta)
            .map_err(|e| format!("serialize winappsdk-meta.json: {e}"))?;
        fs::write(tmp_dir.join("winappsdk-meta.json"), meta_bytes)
            .map_err(|e| format!("write winappsdk-meta.json: {e}"))?;

        if out_dir.exists() {
            fs::remove_dir_all(&out_dir)
                .map_err(|e| format!("remove previous '{}': {e}", out_dir.display()))?;
        }
        fs::rename(&tmp_dir, &out_dir)
            .map_err(|e| format!("commit '{}': {e}", out_dir.display()))?;

        Ok(meta)
    })();

    if res.is_err() {
        let _ = fs::remove_dir_all(&tmp_dir);
    }
    res
}

fn winappsdk_impl(spec: &WinAppSdkSpec) -> Result<WinAppSdkMeta, String> {
    winappsdk_impl_with_base(spec, "https://api.nuget.org/v3-flatcontainer")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use zip::write::SimpleFileOptions;
    use zip::{CompressionMethod, ZipWriter};

    const SAMPLE_APPX_MANIFEST: &str = r#"<?xml version="1.0" encoding="utf-8"?>
<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10">
  <Identity Name="Microsoft.WindowsAppRuntime.1.8" Publisher="CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US" Version="8000.994.2142.0" ProcessorArchitecture="x64" />
  <Extensions>
    <Extension Category="windows.activatableClass.inProcessServer">
      <InProcessServer>
        <Path>Microsoft.ui.xaml.dll</Path>
        <ActivatableClass ActivatableClassId="Microsoft.UI.Xaml.Application" ThreadingModel="both" />
        <ActivatableClass ActivatableClassId="Microsoft.UI.Xaml.Controls.Button" ThreadingModel="Both" />
      </InProcessServer>
    </Extension>
    <Extension Category="windows.activatableClass.inProcessServer">
      <InProcessServer>
        <Path>onnxruntime.dll</Path>
        <ActivatableClass ActivatableClassId="Microsoft.Windows.AI.MachineLearning.ExecutionProvider" ThreadingModel="both" />
      </InProcessServer>
    </Extension>
  </Extensions>
</Package>"#;

    #[test]
    fn winappsdk_rejects_unaccepted_license() {
        let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .join("scratchpad")
            .join("rust_unit_winappsdk_lic");
        let err = winappsdk_impl(&WinAppSdkSpec {
            out_dir: dir.to_string_lossy().into_owned(),
            version: "1.8".to_string(),
            arch: "x64".to_string(),
            accept_license: false,
            source_path: None,
            mode: "install".to_string(),
        })
        .unwrap_err();
        assert!(err.contains("accept_license"));
    }

    #[test]
    fn winappsdk_unpacks_local_msix_and_inspects_manifest() {
        let base = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .join("scratchpad")
            .join("rust_unit_winappsdk_msix");
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(&base).unwrap();

        let msix_path = base.join("runtime.msix");
        {
            let f = File::create(&msix_path).unwrap();
            let mut w = ZipWriter::new(f);
            let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
            w.start_file("AppxManifest.xml", opts).unwrap();
            w.write_all(SAMPLE_APPX_MANIFEST.as_bytes()).unwrap();
            w.start_file("AppxSignature.p7x", opts).unwrap();
            w.write_all(b"SIG").unwrap();
            w.start_file("Microsoft.WindowsAppRuntime.dll", opts).unwrap();
            w.write_all(b"MZ_RUNTIME").unwrap();
            w.start_file("Microsoft.ui.xaml.dll", opts).unwrap();
            w.write_all(b"MZ_XAML").unwrap();
            w.start_file("onnxruntime.dll", opts).unwrap();
            w.write_all(b"MZ_ORT").unwrap();
            w.start_file("Microsoft.UI.Xaml/Themes/generic.xbf", opts).unwrap();
            w.write_all(b"XBF").unwrap();
            w.finish().unwrap();
        }

        let out_dir = base.join("rt");
        let meta = winappsdk_impl(&WinAppSdkSpec {
            out_dir: out_dir.to_string_lossy().into_owned(),
            version: "1.8".to_string(),
            arch: "x64".to_string(),
            accept_license: true,
            source_path: Some(msix_path.to_string_lossy().into_owned()),
            mode: "install".to_string(),
        })
        .unwrap();

        assert_eq!(meta.package_name, "Microsoft.WindowsAppRuntime.1.8");
        assert_eq!(meta.package_version, "8000.994.2142.0");
        assert_eq!(meta.in_process_servers.len(), 2);
        assert_eq!(meta.in_process_servers[0].path, "Microsoft.ui.xaml.dll");
        assert_eq!(meta.in_process_servers[0].classes[1].threading_model, "both");
        assert!(!out_dir.join("AppxSignature.p7x").exists());
        assert!(out_dir.join("Microsoft.WindowsAppRuntime.dll").is_file());
        assert!(out_dir.join("Microsoft.UI.Xaml/Themes/generic.xbf").is_file());
        assert!(out_dir.join("winappsdk-meta.json").is_file());

        let inspected = winappsdk_impl(&WinAppSdkSpec {
            out_dir: out_dir.to_string_lossy().into_owned(),
            version: "1.8".to_string(),
            arch: "x64".to_string(),
            accept_license: false,
            source_path: None,
            mode: "inspect".to_string(),
        })
        .unwrap();
        assert_eq!(inspected.package_version, "8000.994.2142.0");
        assert_eq!(inspected.in_process_servers.len(), 2);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn select_nuget_version_picks_highest_stable_1_8() {
        let versions = vec![
            "1.7.250401001".to_string(),
            "1.8.250907003".to_string(),
            "1.8.260921001".to_string(),
            "1.8.261001001-experimental1".to_string(),
            "2.0.0".to_string(),
        ];
        assert_eq!(
            resolve_nuget_version("1.8", &versions).unwrap(),
            "1.8.260921001"
        );
        assert_eq!(
            resolve_nuget_version("1.8.250907003", &versions).unwrap(),
            "1.8.250907003"
        );
    }

    #[test]
    fn winappsdk_range_head_405_falls_back_to_full_nupkg_and_rejects_bad_crc() {
        use std::io::BufRead;
        use std::net::TcpListener;

        let base = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .join("scratchpad")
            .join("rust_unit_winappsdk_http");
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(&base).unwrap();

        let msix_bytes = {
            let mut cur = Cursor::new(Vec::new());
            {
                let mut w = ZipWriter::new(&mut cur);
                let opts =
                    SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
                w.start_file("AppxManifest.xml", opts).unwrap();
                w.write_all(SAMPLE_APPX_MANIFEST.as_bytes()).unwrap();
                w.start_file("Microsoft.WindowsAppRuntime.dll", opts)
                    .unwrap();
                w.write_all(b"MZ_RT_HTTP").unwrap();
                w.start_file("resources.pri", opts).unwrap();
                w.write_all(b"PRI_HTTP").unwrap();
                w.finish().unwrap();
            }
            cur.into_inner()
        };

        let nupkg_bytes = {
            let mut cur = Cursor::new(Vec::new());
            {
                let mut w = ZipWriter::new(&mut cur);
                let opts =
                    SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
                w.set_comment("comment with fake PK\x05\x06 bytes inside");
                w.start_file("tools/MSIX/win10-x64/Microsoft.WindowsAppRuntime.1.8.msix", opts)
                    .unwrap();
                w.write_all(&msix_bytes).unwrap();
                w.finish().unwrap();
            }
            cur.into_inner()
        };

        // Also test EOCD comment validation
        assert!(find_valid_eocd(&nupkg_bytes).is_some());

        let stop_flag = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let stop_clone = stop_flag.clone();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let addr = listener.local_addr().unwrap();
        let nupkg_clone = nupkg_bytes.clone();
        let handle = std::thread::spawn(move || {
            while !stop_clone.load(std::sync::atomic::Ordering::Relaxed) {
                let stream = match listener.accept() {
                    Ok((s, _)) => s,
                    Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(5));
                        continue;
                    }
                    Err(_) => break,
                };
                let _ = stream.set_nonblocking(false);
                let mut stream = stream;
                let mut reader = std::io::BufReader::new(stream.try_clone().unwrap());
                let mut req_line = String::new();
                if reader.read_line(&mut req_line).is_err() || req_line.is_empty() {
                    continue;
                }
                loop {
                    let mut line = String::new();
                    if reader.read_line(&mut line).is_err() || line == "\r\n" || line.is_empty() {
                        break;
                    }
                }
                if req_line.starts_with("HEAD ") {
                    let _ = stream.write_all(
                        b"HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                    );
                } else if req_line.contains("microsoft.windowsappsdk.runtime/index.json") {
                    let body = br#"{"versions":["1.8.260921001"]}"#;
                    let hdr = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    let _ = stream.write_all(hdr.as_bytes());
                    let _ = stream.write_all(body);
                } else if req_line.contains(".nupkg") {
                    let hdr = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        nupkg_clone.len()
                    );
                    let _ = stream.write_all(hdr.as_bytes());
                    let _ = stream.write_all(&nupkg_clone);
                } else {
                    let _ = stream.write_all(
                        b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                    );
                }
            }
        });

        let out_dir = base.join("rt");
        let meta = winappsdk_impl_with_base(
            &WinAppSdkSpec {
                out_dir: out_dir.to_string_lossy().into_owned(),
                version: "1.8".to_string(),
                arch: "x64".to_string(),
                accept_license: true,
                source_path: None,
                mode: "install".to_string(),
            },
            &format!("http://{addr}"),
        )
        .unwrap();
        stop_flag.store(true, std::sync::atomic::Ordering::Relaxed);
        let _ = handle.join();
        assert_eq!(meta.nuget_version, "1.8.260921001");
        assert!(out_dir.join("winappsdk-meta.json").is_file());
        assert!(out_dir.join("resources.pri").is_file());

        // Test corrupted payload in Range response triggers CRC-32 mismatch & Fallback
        let mut corrupt_nupkg = nupkg_bytes.clone();
        let data_pos = corrupt_nupkg
            .windows(4)
            .position(|w| w == b"PK\x03\x04")
            .unwrap();
        let cd_pos = corrupt_nupkg
            .windows(4)
            .position(|w| w == b"PK\x01\x02")
            .unwrap();
        // Flip a byte inside the compressed file payload
        let flip_idx = data_pos + 90;
        if flip_idx < cd_pos {
            corrupt_nupkg[flip_idx] ^= 0x5A;
        }
        let bad_stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let bad_stop_clone = bad_stop.clone();
        let bad_listener = TcpListener::bind("127.0.0.1:0").unwrap();
        bad_listener.set_nonblocking(true).unwrap();
        let bad_addr = bad_listener.local_addr().unwrap();
        let corrupt_clone = corrupt_nupkg.clone();
        let bad_handle = std::thread::spawn(move || {
            while !bad_stop_clone.load(std::sync::atomic::Ordering::Relaxed) {
                let stream = match bad_listener.accept() {
                    Ok((s, _)) => s,
                    Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(5));
                        continue;
                    }
                    Err(_) => break,
                };
                let _ = stream.set_nonblocking(false);
                let mut stream = stream;
                let mut reader = std::io::BufReader::new(stream.try_clone().unwrap());
                let mut req_line = String::new();
                if reader.read_line(&mut req_line).is_err() || req_line.is_empty() {
                    continue;
                }
                let mut range_hdr: Option<String> = None;
                loop {
                    let mut line = String::new();
                    if reader.read_line(&mut line).is_err() || line == "\r\n" || line.is_empty() {
                        break;
                    }
                    if line.to_ascii_lowercase().starts_with("range:") {
                        range_hdr = Some(line[6..].trim().to_string());
                    }
                }
                if req_line.starts_with("HEAD ") {
                    let hdr = format!(
                        "HTTP/1.1 200 OK\r\nAccept-Ranges: bytes\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        corrupt_clone.len()
                    );
                    let _ = stream.write_all(hdr.as_bytes());
                } else if let Some(rh) = range_hdr {
                    let spec = rh.strip_prefix("bytes=").unwrap_or("");
                    let mut sp = spec.split('-');
                    let s: usize = sp.next().unwrap_or("0").parse().unwrap_or(0);
                    let e: usize = sp
                        .next()
                        .unwrap_or("0")
                        .parse()
                        .unwrap_or(corrupt_clone.len() - 1)
                        .min(corrupt_clone.len() - 1);
                    let slice = &corrupt_clone[s..=e];
                    let hdr = format!(
                        "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {s}-{e}/{}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        corrupt_clone.len(),
                        slice.len()
                    );
                    let _ = stream.write_all(hdr.as_bytes());
                    let _ = stream.write_all(slice);
                } else {
                    let _ = stream.write_all(
                        b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                    );
                }
            }
        });
        let client = reqwest::blocking::Client::builder()
            .timeout(Duration::from_secs(10))
            .build()
            .unwrap();
        let bad_range_res = try_fetch_zip_entry_via_range(
            &client,
            &format!("http://{bad_addr}/bad.nupkg"),
            &|names| select_runtime_msix_name(names.iter().copied(), "x64", "1.8"),
            "runtime MSIX",
        );
        bad_stop.store(true, std::sync::atomic::Ordering::Relaxed);
        let _ = bad_handle.join();
        assert!(matches!(bad_range_res, Err(RangeFetchErr::Fallback(_))));

        let _ = fs::remove_dir_all(&base);
    }
}
