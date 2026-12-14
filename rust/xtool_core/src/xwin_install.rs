use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io::{self, Cursor, Read};
use std::path::{Path, PathBuf};
use std::time::Duration;

use cab::Cabinet;
use serde::{Deserialize, Serialize};
use zip::ZipArchive;

use crate::{ensure_parent_dir, return_err, return_json, sha256_hex_bytes, slice_from_raw};

#[derive(Deserialize)]
struct XwinInstallSpec {
    out_dir: String,
    #[serde(default = "default_xwin_arches")]
    arch: Vec<String>,
    #[serde(default)]
    accept_license: bool,
}

fn default_xwin_arches() -> Vec<String> {
    vec!["x86_64".to_string()]
}

#[derive(Debug, Serialize)]
struct XwinInstallResp {
    ok: bool,
    out_dir: String,
    arch: Vec<String>,
    crt_version: String,
    sdk_version: String,
    extracted_files: usize,
}

#[derive(Deserialize)]
struct VsChannelManifest {
    #[serde(rename = "channelItems", default)]
    channel_items: Vec<VsChannelItem>,
}

#[derive(Deserialize)]
struct VsChannelItem {
    #[serde(rename = "type", default)]
    kind: String,
    #[serde(default)]
    payloads: Vec<VsPayload>,
}

#[derive(Deserialize)]
struct VsPkgManifest {
    #[serde(default)]
    packages: Vec<VsPackage>,
}

#[derive(Deserialize)]
struct VsPackage {
    #[serde(default)]
    id: String,
    #[serde(default)]
    version: String,
    #[serde(default)]
    payloads: Vec<VsPayload>,
    #[serde(default)]
    dependencies: BTreeMap<String, serde_json::Value>,
}

#[derive(Clone, Deserialize)]
struct VsPayload {
    #[serde(rename = "fileName", default)]
    file_name: String,
    #[serde(default)]
    sha256: String,
    #[serde(default)]
    url: String,
}

/// Fetches and unpacks MSVC CRT + Windows SDK into `out_dir` using pure-Rust `reqwest` (`rustls`), `cab`, and `msi`.
/// Strictly rejects requests where `accept_license != true`.
#[no_mangle]
pub extern "C" fn xtool_xwin_install(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    crate::ffi_guard(out_len, || {
        let bytes = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let spec: XwinInstallSpec = match serde_json::from_slice(bytes) {
            Ok(s) => s,
            Err(e) => return return_err(&format!("invalid xwin_install JSON: {e}"), out_len),
        };
        match xwin_install_impl(&spec) {
            Ok(resp) => return_json(&resp, out_len),
            Err(e) => return_err(&e, out_len),
        }
    })
}

fn normalize_arch(raw: &str) -> Result<&'static str, String> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "x86_64" | "x64" | "amd64" => Ok("x64"),
        "x86" | "i686" => Ok("x86"),
        "aarch64" | "arm64" => Ok("arm64"),
        "arm" | "aarch" => Ok("arm"),
        other => Err(format!(
            "unsupported Windows target architecture '{other}' (expected x86_64, x86, aarch64, or arm)"
        )),
    }
}

fn sanitize_rel_subpath(raw: &str) -> Result<Option<String>, String> {
    let normalized = raw.replace('\\', "/");
    if normalized.contains('\0') {
        return Err("NUL byte in Windows SDK archive path".to_string());
    }
    let mut parts = Vec::new();
    for seg in normalized.trim_start_matches('/').split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            return Err(format!("path traversal '..' rejected in payload path '{raw}'"));
        }
        parts.push(seg);
    }
    if parts.is_empty() {
        Ok(None)
    } else {
        Ok(Some(parts.join("/")))
    }
}

fn download_bytes(
    client: &reqwest::blocking::Client,
    url: &str,
    expected_sha256: Option<&str>,
) -> Result<Vec<u8>, String> {
    let resp = client
        .get(url)
        .send()
        .map_err(|e| format!("xwin HTTP request '{url}' failed (offline or network error): {e}"))?;
    let status = resp.status();
    if !status.is_success() {
        return Err(format!("xwin HTTP {status} for '{url}'"));
    }
    let bytes = resp
        .bytes()
        .map_err(|e| format!("read response '{url}': {e}"))?
        .to_vec();
    if let Some(expected) = expected_sha256.filter(|s| !s.is_empty()) {
        let actual = sha256_hex_bytes(&bytes);
        if !actual.eq_ignore_ascii_case(expected) {
            return Err(format!(
                "SHA-256 mismatch for '{url}': expected {expected}, got {actual}"
            ));
        }
    }
    Ok(bytes)
}

fn unpack_vsix(data: &[u8], out_dir: &Path) -> Result<usize, String> {
    let mut archive =
        ZipArchive::new(Cursor::new(data)).map_err(|e| format!("open vsix zip: {e}"))?;
    let mut count = 0usize;
    for i in 0..archive.len() {
        let mut entry = archive
            .by_index(i)
            .map_err(|e| format!("read vsix entry #{i}: {e}"))?;
        if entry.is_dir() {
            continue;
        }
        let Some(rel) = sanitize_rel_subpath(entry.name())? else {
            continue;
        };
        let trimmed = rel.strip_prefix("Contents/").unwrap_or(&rel);
        if trimmed.is_empty() {
            continue;
        }
        let dest = out_dir.join(trimmed);
        ensure_parent_dir(&dest)?;
        let mut f = File::create(&dest).map_err(|e| format!("create '{}': {e}", dest.display()))?;
        io::copy(&mut entry, &mut f).map_err(|e| format!("write '{}': {e}", dest.display()))?;
        count += 1;
    }
    Ok(count)
}

fn unpack_cab(data: &[u8], out_dir: &Path) -> Result<usize, String> {
    let mut cabinet =
        Cabinet::new(Cursor::new(data)).map_err(|e| format!("open cab archive: {e}"))?;
    let file_names: Vec<String> = cabinet
        .folder_entries()
        .flat_map(|folder| folder.file_entries().map(|f| f.name().to_string()))
        .collect();
    let mut count = 0usize;
    for name in file_names {
        let Some(rel) = sanitize_rel_subpath(&name)? else {
            continue;
        };
        let dest = out_dir.join(&rel);
        ensure_parent_dir(&dest)?;
        let mut reader = cabinet
            .read_file(&name)
            .map_err(|e| format!("read cab entry '{name}': {e}"))?;
        let mut f = File::create(&dest).map_err(|e| format!("create '{}': {e}", dest.display()))?;
        io::copy(&mut reader, &mut f).map_err(|e| format!("write '{}': {e}", dest.display()))?;
        count += 1;
    }
    Ok(count)
}

fn unpack_msi_embedded_cabs(data: &[u8], out_dir: &Path) -> Result<usize, String> {
    let mut pkg = msi::Package::open(Cursor::new(data))
        .map_err(|e| format!("open msi package: {e}"))?;
    let stream_names: Vec<String> = pkg.streams().collect();
    let mut count = 0usize;
    for stream_name in stream_names {
        if stream_name.to_ascii_lowercase().ends_with(".cab") {
            let mut stream = pkg
                .read_stream(&stream_name)
                .map_err(|e| format!("read msi stream '{stream_name}': {e}"))?;
            let mut cab_bytes = Vec::new();
            stream
                .read_to_end(&mut cab_bytes)
                .map_err(|e| format!("read msi cab '{stream_name}': {e}"))?;
            count += unpack_cab(&cab_bytes, out_dir)?;
        }
    }
    Ok(count)
}

fn select_crt_version(pkgs: &[VsPackage]) -> Option<String> {
    let bt = pkgs
        .iter()
        .find(|p| p.id == "Microsoft.VisualStudio.Product.BuildTools")?;
    bt.dependencies
        .keys()
        .filter_map(|k| {
            k.strip_prefix("Microsoft.VisualStudio.Component.VC.")
                .and_then(|s| s.strip_suffix(".x86.x64"))
                .map(str::to_string)
        })
        .max()
}

fn xwin_install_impl(spec: &XwinInstallSpec) -> Result<XwinInstallResp, String> {
    if !spec.accept_license {
        return Err("Microsoft Windows SDK / MSVC CRT license not accepted: accept_license must be true (see https://aka.ms/vs/17/release/eula)".to_string());
    }
    if spec.out_dir.trim().is_empty() {
        return Err("out_dir must not be empty".to_string());
    }
    if spec.arch.is_empty() {
        return Err("arch list must not be empty".to_string());
    }

    let mut arches: BTreeSet<&'static str> = BTreeSet::new();
    for raw in &spec.arch {
        arches.insert(normalize_arch(raw)?);
    }

    let out_dir = PathBuf::from(&spec.out_dir);
    fs::create_dir_all(&out_dir)
        .map_err(|e| format!("create out_dir '{}': {e}", out_dir.display()))?;

    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(60))
        .user_agent("xtool_core/0.3")
        .build()
        .map_err(|e| format!("build HTTP client: {e}"))?;

    let channel_bytes = download_bytes(&client, "https://aka.ms/vs/17/release/channel", None)?;
    let channel: VsChannelManifest = serde_json::from_slice(&channel_bytes)
        .map_err(|e| format!("parse VS channel manifest: {e}"))?;
    let manifest_url = channel
        .channel_items
        .into_iter()
        .find(|c| c.kind == "Manifest" && !c.payloads.is_empty())
        .and_then(|c| c.payloads.into_iter().next())
        .map(|p| p.url)
        .ok_or_else(|| "VS channel manifest missing package manifest URL".to_string())?;

    let pkg_bytes = download_bytes(&client, &manifest_url, None)?;
    let pkg_manifest: VsPkgManifest = serde_json::from_slice(&pkg_bytes)
        .map_err(|e| format!("parse VS package manifest: {e}"))?;

    let crt_version = select_crt_version(&pkg_manifest.packages)
        .ok_or_else(|| "unable to locate MSVC CRT version in VS manifest".to_string())?;

    let crt_dir = out_dir.join("crt");
    let sdk_dir = out_dir.join("sdk");
    fs::create_dir_all(&crt_dir)
        .map_err(|e| format!("create '{}': {e}", crt_dir.display()))?;
    fs::create_dir_all(&sdk_dir)
        .map_err(|e| format!("create '{}': {e}", sdk_dir.display()))?;

    let mut extracted_files = 0usize;
    let crt_prefix = format!("Microsoft.VC.{crt_version}.CRT.");
    for pkg in &pkg_manifest.packages {
        if !pkg.id.starts_with(&crt_prefix) || !pkg.id.ends_with(".base") {
            continue;
        }
        let is_headers = pkg.id.contains(".Headers.");
        let matches_arch = arches.iter().any(|a| {
            pkg.id
                .to_ascii_lowercase()
                .contains(&format!(".{a}.desktop."))
        });
        if !is_headers && !matches_arch {
            continue;
        }
        for payload in &pkg.payloads {
            if payload.file_name.ends_with(".vsix") {
                let bytes = download_bytes(&client, &payload.url, Some(&payload.sha256))?;
                extracted_files += unpack_vsix(&bytes, &crt_dir)?;
            }
        }
    }

    let sdk_pkg = pkg_manifest
        .packages
        .iter()
        .filter(|p| p.id.starts_with("Win11SDK_10.0.") || p.id.starts_with("Win10SDK_10.0."))
        .max_by(|a, b| a.version.cmp(&b.version))
        .ok_or_else(|| "unable to locate Windows SDK package in VS manifest".to_string())?;
    let sdk_version = sdk_pkg.version.clone();

    let mut cab_payloads: BTreeMap<String, VsPayload> = BTreeMap::new();
    for payload in &sdk_pkg.payloads {
        let lower = payload.file_name.to_ascii_lowercase();
        if lower.ends_with(".cab") {
            cab_payloads.insert(payload.file_name.clone(), payload.clone());
        }
    }

    for payload in &sdk_pkg.payloads {
        let lower = payload.file_name.to_ascii_lowercase();
        if lower.ends_with(".msi")
            && (lower.contains("headers") || lower.contains("desktop") || lower.contains("ucrt"))
        {
            let bytes = download_bytes(&client, &payload.url, Some(&payload.sha256))?;
            extracted_files += unpack_msi_embedded_cabs(&bytes, &sdk_dir)?;
        }
    }
    for payload in cab_payloads.values() {
        let lower = payload.file_name.to_ascii_lowercase();
        if lower.contains("headers") || lower.contains("ucrt") || lower.contains("desktop") {
            let bytes = download_bytes(&client, &payload.url, Some(&payload.sha256))?;
            extracted_files += unpack_cab(&bytes, &sdk_dir)?;
        }
    }

    Ok(XwinInstallResp {
        ok: true,
        out_dir: spec.out_dir.clone(),
        arch: arches.into_iter().map(str::to_string).collect(),
        crt_version,
        sdk_version,
        extracted_files,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn xwin_rejects_when_license_not_accepted() {
        let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .join("scratchpad")
            .join("rust_unit_xwin");
        let err = xwin_install_impl(&XwinInstallSpec {
            out_dir: dir.to_string_lossy().into_owned(),
            arch: vec!["x86_64".to_string()],
            accept_license: false,
        })
        .unwrap_err();
        assert!(err.contains("accept_license"));
        assert!(!dir.exists());
    }
}
