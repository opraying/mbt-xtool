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
    comp_size: u32,
    uncomp_size: u32,
    local_header_off: u64,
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

fn parse_central_directory(cd: &[u8]) -> Result<Vec<CdEntryInfo>, String> {
    let mut entries = Vec::new();
    let mut pos = 0usize;
    while pos + 46 <= cd.len() {
        if &cd[pos..pos + 4] != b"PK\x01\x02" {
            return Err("invalid ZIP central directory header".to_string());
        }
        let method = parse_le_u16(cd, pos + 10);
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
            comp_size,
            uncomp_size,
            local_header_off,
        });
        pos += 46 + nlen + elen + clen;
    }
    Ok(entries)
}

fn fetch_msix_from_nuget(
    client: &reqwest::blocking::Client,
    version: &str,
    arch: &str,
) -> Result<(String, Vec<u8>), String> {
    let index_bytes = client
        .get("https://api.nuget.org/v3-flatcontainer/microsoft.windowsappsdk.runtime/index.json")
        .send()
        .map_err(|e| format!("NuGet index request failed: {e}"))?
        .error_for_status()
        .map_err(|e| format!("NuGet index HTTP error: {e}"))?
        .bytes()
        .map_err(|e| format!("read NuGet index: {e}"))?;
    let index: NuGetIndexResp =
        serde_json::from_slice(&index_bytes).map_err(|e| format!("parse NuGet index: {e}"))?;
    let resolved_ver = resolve_nuget_version(version, &index.versions)?;

    let mut ver_parts = resolved_ver.split('.');
    let major = ver_parts.next().unwrap_or("1");
    let minor = ver_parts.next().unwrap_or("8");
    let major_minor = format!("{major}.{minor}");

    let nupkg_url = format!(
        "https://api.nuget.org/v3-flatcontainer/microsoft.windowsappsdk.runtime/{resolved_ver}/microsoft.windowsappsdk.runtime.{resolved_ver}.nupkg"
    );

    let head_resp = client
        .head(&nupkg_url)
        .send()
        .map_err(|e| format!("HEAD '{nupkg_url}' failed: {e}"))?
        .error_for_status()
        .map_err(|e| format!("HEAD '{nupkg_url}' HTTP error: {e}"))?;
    let total_len = head_resp
        .headers()
        .get(reqwest::header::CONTENT_LENGTH)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.parse::<u64>().ok())
        .unwrap_or(0);

    if total_len > 65536 {
        let tail_start = total_len - 65536;
        let tail_resp = client
            .get(&nupkg_url)
            .header(RANGE, format!("bytes={tail_start}-{}", total_len - 1))
            .send()
            .map_err(|e| format!("Range tail request failed: {e}"))?;
        if tail_resp.status() == reqwest::StatusCode::PARTIAL_CONTENT {
            let tail = tail_resp
                .bytes()
                .map_err(|e| format!("read nupkg tail: {e}"))?;
            if let Some(eocd_off) = tail.windows(4).rposition(|w| w == b"PK\x05\x06") {
                if eocd_off + 22 <= tail.len() {
                    let cd_size = parse_le_u32(&tail, eocd_off + 12) as u64;
                    let cd_off = parse_le_u32(&tail, eocd_off + 16) as u64;
                    if cd_size > 0 && cd_off + cd_size <= total_len {
                        let cd_bytes = client
                            .get(&nupkg_url)
                            .header(RANGE, format!("bytes={cd_off}-{}", cd_off + cd_size - 1))
                            .send()
                            .and_then(|r| r.error_for_status())
                            .map_err(|e| format!("Range central dir failed: {e}"))?
                            .bytes()
                            .map_err(|e| format!("read central dir: {e}"))?;
                        let entries = parse_central_directory(&cd_bytes)?;
                        let target_name = select_runtime_msix_name(
                            entries.iter().map(|e| e.name.as_str()),
                            arch,
                            &major_minor,
                        )
                        .ok_or_else(|| {
                            format!(
                                "runtime MSIX for win10-{arch} not found inside Microsoft.WindowsAppSDK.Runtime {resolved_ver}"
                            )
                        })?;
                        let entry = entries
                            .iter()
                            .find(|e| e.name == target_name)
                            .ok_or_else(|| "selected MSIX entry missing".to_string())?;
                        // Over-fetch local header + variable name/extra + compressed payload in 1 request
                        let fetch_end = (entry.local_header_off
                            + 2048
                            + entry.comp_size as u64)
                            .min(total_len - 1);
                        let chunk = client
                            .get(&nupkg_url)
                            .header(RANGE, format!("bytes={}-{fetch_end}", entry.local_header_off))
                            .send()
                            .and_then(|r| r.error_for_status())
                            .map_err(|e| format!("Range MSIX payload failed: {e}"))?
                            .bytes()
                            .map_err(|e| format!("read MSIX payload chunk: {e}"))?;
                        if chunk.len() < 30 || &chunk[0..4] != b"PK\x03\x04" {
                            return Err("invalid ZIP local file header in NuGet range response".to_string());
                        }
                        let lfh_nlen = parse_le_u16(&chunk, 26) as usize;
                        let lfh_elen = parse_le_u16(&chunk, 28) as usize;
                        let data_start = 30 + lfh_nlen + lfh_elen;
                        let data_end = data_start + entry.comp_size as usize;
                        if data_end > chunk.len() {
                            return Err("truncated ZIP payload in NuGet range response".to_string());
                        }
                        let compressed = &chunk[data_start..data_end];
                        let msix_bytes = match entry.method {
                            0 => compressed.to_vec(),
                            8 => {
                                let mut decoder = DeflateDecoder::new(compressed);
                                let mut out = Vec::with_capacity(entry.uncomp_size as usize);
                                decoder
                                    .read_to_end(&mut out)
                                    .map_err(|e| format!("deflate MSIX entry: {e}"))?;
                                out
                            }
                            other => {
                                return Err(format!(
                                    "unsupported ZIP compression method {other} in NuGet package"
                                ))
                            }
                        };
                        return Ok((resolved_ver, msix_bytes));
                    }
                }
            }
        }
    }

    // Fallback when HTTP Range is not supported
    let nupkg_bytes = client
        .get(&nupkg_url)
        .send()
        .and_then(|r| r.error_for_status())
        .map_err(|e| format!("download '{nupkg_url}' failed: {e}"))?
        .bytes()
        .map_err(|e| format!("read '{nupkg_url}': {e}"))?;
    let msix_bytes = extract_msix_from_nupkg_bytes(&nupkg_bytes, arch, &major_minor, &resolved_ver)?;
    Ok((resolved_ver, msix_bytes))
}

fn extract_msix_from_nupkg_bytes(
    nupkg_bytes: &[u8],
    arch: &str,
    major_minor: &str,
    resolved_ver: &str,
) -> Result<Vec<u8>, String> {
    let mut archive = ZipArchive::new(Cursor::new(nupkg_bytes))
        .map_err(|e| format!("open nupkg zip: {e}"))?;
    let names: Vec<String> = (0..archive.len())
        .filter_map(|i| archive.by_index(i).ok().map(|e| e.name().to_string()))
        .collect();
    let target_name = select_runtime_msix_name(
        names.iter().map(String::as_str),
        arch,
        major_minor,
    )
    .ok_or_else(|| {
        format!(
            "runtime MSIX for win10-{arch} not found inside Microsoft.WindowsAppSDK.Runtime {resolved_ver}"
        )
    })?;
    let mut entry = archive
        .by_name(&target_name)
        .map_err(|e| format!("open '{target_name}' in nupkg: {e}"))?;
    let mut out = Vec::new();
    entry
        .read_to_end(&mut out)
        .map_err(|e| format!("read '{target_name}': {e}"))?;
    Ok(out)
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

fn winappsdk_impl(spec: &WinAppSdkSpec) -> Result<WinAppSdkMeta, String> {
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

    let (nuget_version, extracted_files) = match spec
        .source_path
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        Some(src_str) => {
            let src = Path::new(src_str);
            if src.is_dir() {
                if out_dir.exists() {
                    fs::remove_dir_all(&out_dir)
                        .map_err(|e| format!("clean '{}': {e}", out_dir.display()))?;
                }
                let n = copy_dir_recursive_filtered(src, &out_dir, true)?;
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
                    let n = unpack_msix_bytes(&msix, &out_dir)?;
                    (spec.version.clone(), n)
                } else {
                    let n = unpack_msix_bytes(&bytes, &out_dir)?;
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
            let (ver, msix_bytes) = fetch_msix_from_nuget(&client, &spec.version, arch)?;
            let n = unpack_msix_bytes(&msix_bytes, &out_dir)?;
            (ver, n)
        }
    };

    let manifest_path = find_appx_manifest_case_insensitive(&out_dir).ok_or_else(|| {
        format!(
            "extracted Windows App SDK under '{}' is missing AppxManifest.xml",
            out_dir.display()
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
    fs::write(out_dir.join("winappsdk-meta.json"), meta_bytes)
        .map_err(|e| format!("write winappsdk-meta.json: {e}"))?;

    Ok(meta)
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
}
