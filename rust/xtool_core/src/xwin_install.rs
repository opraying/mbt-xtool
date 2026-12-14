use std::collections::BTreeSet;
use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use serde::{Deserialize, Serialize};

use crate::{return_err, return_json, slice_from_raw};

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

/// Installs MSVC CRT + Windows SDK into `out_dir` by delegating to the `xwin` CLI.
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
            Err(e) => return return_err(&e, out_len),
        }
    })
}

fn normalize_arch(raw: &str) -> Result<&'static str, String> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "x86_64" | "x64" | "amd64" => Ok("x86_64"),
        "x86" | "i686" => Ok("x86"),
        "aarch64" | "arm64" => Ok("aarch64"),
        "arm" | "aarch" => Ok("arm"),
        other => Err(format!(
            "unsupported Windows target architecture '{other}' (expected x86_64, x86, aarch64, or arm)"
        )),
    }
}

fn resolve_xwin_bin(explicit: Option<&str>, path_env: Option<&std::ffi::OsStr>) -> Option<PathBuf> {
    if let Some(raw) = explicit.map(str::trim).filter(|s| !s.is_empty()) {
        let cand = PathBuf::from(raw);
        if cand.is_file() {
            return Some(cand);
        }
        return None;
    }
    let bin_name = if cfg!(windows) { "xwin.exe" } else { "xwin" };
    let path_os = path_env?;
    for dir in env::split_paths(path_os) {
        let cand = dir.join(bin_name);
        if cand.is_file() {
            return Some(cand);
        }
    }
    None
}

fn count_files_in_dir(dir: &Path) -> usize {
    let Ok(entries) = fs::read_dir(dir) else {
        return 0;
    };
    let mut total = 0usize;
    for entry in entries.flatten() {
        let p = entry.path();
        if let Ok(ft) = entry.file_type() {
            if ft.is_file() {
                total += 1;
            } else if ft.is_dir() {
                total += count_files_in_dir(&p);
            }
        }
    }
    total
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

    let xwin_env = env::var("XWIN_BIN").ok();
    let path_env = env::var_os("PATH");
    let xwin_bin = resolve_xwin_bin(xwin_env.as_deref(), path_env.as_deref()).ok_or_else(|| {
        "xwin CLI not found in PATH (set XWIN_BIN or install via `cargo install --locked xwin`). Note: Windows cross-compilation still works without xwin via `zig cc` MinGW fallback.".to_string()
    })?;

    let out_dir = PathBuf::from(&spec.out_dir);
    let cache_dir = out_dir.join(".xwin-cache");
    fs::create_dir_all(&cache_dir)
        .map_err(|e| format!("create '{}': {e}", cache_dir.display()))?;

    let arch_arg: Vec<&str> = arches.iter().copied().collect();
    let arch_csv = arch_arg.join(",");
    let output = Command::new(&xwin_bin)
        .arg("--accept-license")
        .arg("--arch")
        .arg(&arch_csv)
        .arg("--cache-dir")
        .arg(&cache_dir)
        .arg("splat")
        .arg("--output")
        .arg(&out_dir)
        .output()
        .map_err(|e| format!("failed to run xwin '{}': {e}", xwin_bin.display()))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        let stdout = String::from_utf8_lossy(&output.stdout);
        return Err(format!(
            "xwin splat failed (exit {:?}): {}{}",
            output.status.code(),
            stderr.trim(),
            if stdout.trim().is_empty() {
                String::new()
            } else {
                format!("\n{}", stdout.trim())
            }
        ));
    }

    let crt_inc = out_dir.join("crt").join("include");
    let sdk_ucrt = out_dir.join("sdk").join("include").join("ucrt");
    if !crt_inc.is_dir() || !sdk_ucrt.is_dir() {
        return Err(format!(
            "xwin splat completed but expected sysroot directories are missing under '{}' (expected crt/include and sdk/include/ucrt)",
            out_dir.display()
        ));
    }

    let extracted_files =
        count_files_in_dir(&out_dir.join("crt")) + count_files_in_dir(&out_dir.join("sdk"));

    Ok(XwinInstallResp {
        ok: true,
        out_dir: spec.out_dir.clone(),
        arch: arches.into_iter().map(str::to_string).collect(),
        crt_version: "xwin-splat".to_string(),
        sdk_version: "xwin-splat".to_string(),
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

    #[test]
    fn xwin_fails_closed_when_binary_missing() {
        assert!(resolve_xwin_bin(Some("/nonexistent/bin/xwin"), None).is_none());
        assert!(resolve_xwin_bin(None, Some(std::ffi::OsStr::new("/nonexistent/bin"))).is_none());
    }
}
