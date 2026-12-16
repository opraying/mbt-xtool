use std::fs;
use std::path::{Path, PathBuf};

use apple_codesign::cryptography::{parse_pfx_data, InMemoryPrivateKey};
use apple_codesign::embedded_signature::CodeSigningSlot;
use apple_codesign::{
    CodeSignatureFlags, MachFile, SettingsScope, SigningSettings, UnifiedSigner,
};
use serde::{Deserialize, Serialize};
use x509_certificate::CapturedX509Certificate;

use crate::{return_err, return_json, slice_from_raw};

#[derive(Deserialize)]
struct AppleSignSpec {
    path: String,
    identity: String,
    #[serde(default)]
    p12_path: Option<String>,
    #[serde(default)]
    p12_password: Option<String>,
    #[serde(default)]
    cert_pem_path: Option<String>,
    #[serde(default)]
    key_pem_path: Option<String>,
    #[serde(default)]
    entitlements_path: Option<String>,
    #[serde(default)]
    identifier: Option<String>,
    #[serde(default)]
    hardened_runtime: bool,
    #[serde(default)]
    timestamp_url: Option<String>,
}

#[derive(Serialize)]
struct AppleSignResp {
    ok: bool,
    path: String,
    mode: String,
}

#[derive(Deserialize)]
struct AppleVerifySpec {
    path: String,
}

#[derive(Serialize)]
struct AppleVerifyResp {
    ok: bool,
    signed: bool,
    identifier: String,
    team_id: String,
    has_der_entitlements: bool,
    platform: String,
    minos: String,
    sdk: String,
    sdk_warning: String,
    arches: Vec<String>,
}

/// Signs a Mach-O executable or `.app` bundle cross-platform using `apple-codesign`.
#[no_mangle]
pub extern "C" fn xtool_apple_sign(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    crate::ffi_guard(out_len, || {
        let bytes = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let spec: AppleSignSpec = match serde_json::from_slice(bytes) {
            Ok(s) => s,
            Err(e) => return return_err(&format!("invalid apple_sign JSON: {e}"), out_len),
        };
        match apple_sign_impl(&spec) {
            Ok(()) => return_json(
                &AppleSignResp {
                    ok: true,
                    path: spec.path,
                    mode: spec.identity,
                },
                out_len,
            ),
            Err(e) => return_err(&e, out_len),
        }
    })
}

/// Inspects a Mach-O binary or `.app` bundle signature and `LC_BUILD_VERSION` metadata.
#[no_mangle]
pub extern "C" fn xtool_apple_verify_info(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    crate::ffi_guard(out_len, || {
        let bytes = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let spec: AppleVerifySpec = match serde_json::from_slice(bytes) {
            Ok(s) => s,
            Err(e) => return return_err(&format!("invalid apple_verify_info JSON: {e}"), out_len),
        };
        match apple_verify_info_impl(Path::new(&spec.path)) {
            Ok(resp) => return_json(&resp, out_len),
            Err(e) => return_err(&e, out_len),
        }
    })
}

pub(crate) fn load_pem_identity(
    cert_pem_path: &str,
    key_pem_path: &str,
) -> Result<(Vec<CapturedX509Certificate>, InMemoryPrivateKey), String> {
    let cert_bytes =
        fs::read(cert_pem_path).map_err(|e| format!("read cert_pem '{cert_pem_path}': {e}"))?;
    let key_bytes =
        fs::read(key_pem_path).map_err(|e| format!("read key_pem '{key_pem_path}': {e}"))?;

    let mut certs = Vec::new();
    for block in
        pem::parse_many(&cert_bytes).map_err(|e| format!("parse cert_pem '{cert_pem_path}': {e}"))?
    {
        if block.tag() == "CERTIFICATE" {
            let cert = CapturedX509Certificate::from_der(block.contents())
                .map_err(|e| format!("parse X.509 certificate in '{cert_pem_path}': {e}"))?;
            certs.push(cert);
        }
    }
    if certs.is_empty() {
        return Err(format!("no CERTIFICATE block found in '{cert_pem_path}'"));
    }

    let mut private_key: Option<InMemoryPrivateKey> = None;
    for block in
        pem::parse_many(&key_bytes).map_err(|e| format!("parse key_pem '{key_pem_path}': {e}"))?
    {
        match block.tag() {
            "PRIVATE KEY" => {
                private_key = Some(
                    InMemoryPrivateKey::from_pkcs8_der(block.contents())
                        .map_err(|e| format!("parse PKCS#8 private key: {e}"))?,
                );
                break;
            }
            "RSA PRIVATE KEY" => {
                private_key = Some(
                    InMemoryPrivateKey::from_pkcs1_der(block.contents())
                        .map_err(|e| format!("parse PKCS#1 RSA private key: {e}"))?,
                );
                break;
            }
            _ => {}
        }
    }
    let key = private_key.ok_or_else(|| {
        format!("no PRIVATE KEY or RSA PRIVATE KEY block found in '{key_pem_path}'")
    })?;
    Ok((certs, key))
}

fn apple_sign_impl(spec: &AppleSignSpec) -> Result<(), String> {
    if spec.path.trim().is_empty() {
        return Err("path must not be empty".to_string());
    }
    let target_path = Path::new(&spec.path);
    if !target_path.exists() {
        return Err(format!("signing target does not exist: '{}'", spec.path));
    }

    // Keep owned key outside SigningSettings because SigningSettings borrows &dyn KeyInfoSigner.
    let owned_key: Option<InMemoryPrivateKey>;
    let mut settings = SigningSettings::default();

    match spec.identity.as_str() {
        "adhoc" => {}
        "p12" => {
            let p12_path = spec
                .p12_path
                .as_deref()
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "p12_path is required when identity is 'p12'".to_string())?;
            let p12_bytes =
                fs::read(p12_path).map_err(|e| format!("read p12 '{p12_path}': {e}"))?;
            let password = spec.p12_password.as_deref().unwrap_or("");
            let (cert, key) = parse_pfx_data(&p12_bytes, password)
                .map_err(|e| format!("parse p12 '{p12_path}': {e}"))?;
            owned_key = Some(key);
            settings.set_signing_key(
                owned_key.as_ref().expect("owned_key was just set"),
                cert,
            );
            settings.chain_apple_certificates();
            settings.set_team_id_from_signing_certificate();
        }
        "pem" => {
            let cert_path = spec
                .cert_pem_path
                .as_deref()
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "cert_pem_path is required when identity is 'pem'".to_string())?;
            let key_path = spec
                .key_pem_path
                .as_deref()
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "key_pem_path is required when identity is 'pem'".to_string())?;
            let (certs, key) = load_pem_identity(cert_path, key_path)?;
            owned_key = Some(key);
            let mut cert_iter = certs.into_iter();
            let leaf = cert_iter.next().expect("non-empty certs checked");
            settings.set_signing_key(
                owned_key.as_ref().expect("owned_key was just set"),
                leaf,
            );
            for chain_cert in cert_iter {
                settings.chain_certificate(chain_cert);
            }
            settings.chain_apple_certificates();
            settings.set_team_id_from_signing_certificate();
        }
        other => {
            return Err(format!(
                "unsupported identity '{other}': expected 'adhoc', 'p12', or 'pem'"
            ));
        }
    }

    if let Some(ent_path) = spec.entitlements_path.as_deref().filter(|s| !s.is_empty()) {
        let ent_xml = fs::read_to_string(ent_path)
            .map_err(|e| format!("read entitlements '{ent_path}': {e}"))?;
        settings
            .set_entitlements_xml(SettingsScope::Main, ent_xml)
            .map_err(|e| format!("invalid entitlements plist '{ent_path}': {e}"))?;
    }

    if let Some(id) = spec.identifier.as_deref().filter(|s| !s.is_empty()) {
        settings.set_binary_identifier(SettingsScope::Main, id);
    }

    if spec.hardened_runtime {
        settings.add_code_signature_flags(SettingsScope::Main, CodeSignatureFlags::RUNTIME);
    }

    let explicit_ts = spec.timestamp_url.as_deref().map(str::trim).unwrap_or("");
    let resolved_ts: Option<&str> =
        if explicit_ts.eq_ignore_ascii_case("none") || explicit_ts.eq_ignore_ascii_case("off") {
            None
        } else if !explicit_ts.is_empty() {
            Some(explicit_ts)
        } else if matches!(spec.identity.as_str(), "p12" | "pem") {
            Some("http://timestamp.apple.com/ts01")
        } else {
            None
        };
    if let Some(ts_url) = resolved_ts {
        settings
            .set_time_stamp_url(ts_url)
            .map_err(|e| format!("invalid timestamp_url '{ts_url}': {e}"))?;
    }

    let signer = UnifiedSigner::new(settings);
    signer
        .sign_path_in_place(target_path)
        .map_err(|e| format!("apple codesign '{}': {e}", target_path.display()))?;
    Ok(())
}

fn resolve_macho_path(path: &Path) -> Result<PathBuf, String> {
    if !path.is_dir() {
        return Ok(path.to_path_buf());
    }
    let (plist_path, exe_dir) = if path.join("Contents/Info.plist").is_file() {
        (path.join("Contents/Info.plist"), path.join("Contents/MacOS"))
    } else if path.join("Info.plist").is_file() {
        (path.join("Info.plist"), path.to_path_buf())
    } else {
        return Err(format!(
            "directory '{}' is not a valid .app bundle (missing Info.plist)",
            path.display()
        ));
    };

    let plist_val = plist::Value::from_file(&plist_path)
        .map_err(|e| format!("parse '{}': {e}", plist_path.display()))?;
    let exe_name = plist_val
        .as_dictionary()
        .and_then(|d| d.get("CFBundleExecutable"))
        .and_then(|v| v.as_string())
        .filter(|s| !s.is_empty())
        .ok_or_else(|| {
            format!(
                "missing CFBundleExecutable in '{}'",
                plist_path.display()
            )
        })?;
    if exe_name == "."
        || exe_name == ".."
        || exe_name.contains('/')
        || exe_name.contains('\\')
        || exe_name.contains('\0')
    {
        return Err(format!("unsafe CFBundleExecutable '{exe_name}'"));
    }
    let exe_path = exe_dir.join(exe_name);
    if !exe_path.is_file() {
        return Err(format!(
            "bundle executable '{}' not found",
            exe_path.display()
        ));
    }
    Ok(exe_path)
}

fn check_sdk_warning(minos: &semver::Version, sdk: &semver::Version) -> String {
    let zero = semver::Version::new(0, 0, 0);
    if *sdk == zero {
        "LC_BUILD_VERSION sdk is 0.0.0 (missing/uninitialized SDK version; Apple validation may reject — see xtool Issue #351)".to_string()
    } else if sdk == minos {
        format!(
            "LC_BUILD_VERSION sdk ({sdk}) equals minos ({minos}); verify linker -platform_version passed the real SDK version (xtool Issue #351)"
        )
    } else if sdk < minos {
        format!(
            "LC_BUILD_VERSION sdk ({sdk}) is older than minos ({minos}); verify linker -platform_version passed the real SDK version (xtool Issue #351)"
        )
    } else {
        String::new()
    }
}

fn apple_verify_info_impl(path: &Path) -> Result<AppleVerifyResp, String> {
    if path.as_os_str().is_empty() {
        return Err("path must not be empty".to_string());
    }
    let bin_path = resolve_macho_path(path)?;
    let data = fs::read(&bin_path)
        .map_err(|e| format!("read Mach-O '{}': {e}", bin_path.display()))?;
    let mach = MachFile::parse(&data)
        .map_err(|e| format!("parse Mach-O '{}': {e}", bin_path.display()))?;
    let primary = mach
        .nth_macho(0)
        .map_err(|e| format!("no Mach-O slice in '{}': {e}", bin_path.display()))?;

    let (signed, identifier, team_id, has_der_entitlements) = match primary
        .code_signature()
        .map_err(|e| format!("parse code signature '{}': {e}", bin_path.display()))?
    {
        Some(sig) => {
            let cd = sig
                .preferred_code_directory()
                .map_err(|e| format!("parse CodeDirectory '{}': {e}", bin_path.display()))?;
            let ident = cd.ident.into_owned();
            let team = cd.team_name.map(|t| t.into_owned()).unwrap_or_default();
            let has_der = sig.find_slot(CodeSigningSlot::EntitlementsDer).is_some();
            (true, ident, team, has_der)
        }
        None => (false, String::new(), String::new(), false),
    };

    for slice in mach.iter_macho().skip(1) {
        let slice_sig = slice
            .code_signature()
            .map_err(|e| format!("parse code signature slice '{}': {e}", bin_path.display()))?;
        if signed && slice_sig.is_none() {
            return Err(format!(
                "universal Mach-O '{}' has an unsigned architecture slice",
                bin_path.display()
            ));
        }
        if let Some(s) = slice_sig {
            s.preferred_code_directory()
                .map_err(|e| format!("parse slice CodeDirectory '{}': {e}", bin_path.display()))?;
        }
    }

    let (platform, minos, sdk) = match primary
        .find_targeting()
        .map_err(|e| format!("parse Mach-O targeting '{}': {e}", bin_path.display()))?
    {
        Some(t) => (
            t.platform.to_string(),
            t.minimum_os_version.to_string(),
            t.sdk_version.to_string(),
        ),
        None => (String::new(), String::new(), String::new()),
    };

    let mut sdk_warning = String::new();
    let mut arches: Vec<String> = Vec::new();
    for slice in mach.iter_macho() {
        let ct = slice.macho.header.cputype;
        let arch_name = match ct {
            0x0100_000c => "arm64".to_string(),
            0x0100_0007 => "x86_64".to_string(),
            0x0000_000c => "arm".to_string(),
            0x0000_0007 => "i386".to_string(),
            other => format!("0x{other:x}"),
        };
        if !arches.contains(&arch_name) {
            arches.push(arch_name);
        }
        if sdk_warning.is_empty() {
            if let Ok(Some(t)) = slice.find_targeting() {
                let warn = check_sdk_warning(&t.minimum_os_version, &t.sdk_version);
                if !warn.is_empty() {
                    sdk_warning = warn;
                }
            }
        }
    }

    Ok(AppleVerifyResp {
        ok: true,
        signed,
        identifier,
        team_id,
        has_der_entitlements,
        platform,
        minos,
        sdk,
        sdk_warning,
        arches,
    })
}

// ---------------------------------------------------------------------------
// Cross-platform Apple Notary v2 + S3 SigV4 + Ticket Stapler
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct AppleNotarizeSpec {
    artifact_path: String,
    key_path: String,
    key_id: String,
    issuer_id: String,
    #[serde(default = "default_true")]
    staple: bool,
    #[serde(default = "default_wait_secs")]
    wait_seconds: u64,
}

fn default_true() -> bool {
    true
}

fn default_wait_secs() -> u64 {
    900
}

#[derive(Serialize)]
struct AppleNotarizeResp {
    ok: bool,
    submission_id: String,
    status: String,
    stapled: bool,
    log_summary: String,
}

fn civil_from_unix_seconds(secs: u64) -> (i64, u32, u32, u32, u32, u32) {
    let sec = (secs % 60) as u32;
    let total_min = secs / 60;
    let min = (total_min % 60) as u32;
    let total_hrs = total_min / 60;
    let hour = (total_hrs % 24) as u32;
    let days = (total_hrs / 24) as i64;
    // Howard Hinnant civil-from-days algorithm (epoch 1970-01-01)
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    let year = if m <= 2 { y + 1 } else { y };
    (year, m, d, hour, min, sec)
}

fn sign_appstore_connect_jwt(
    key_pem: &str,
    key_id: &str,
    issuer_id: &str,
    now_secs: u64,
) -> Result<String, String> {
    use base64::engine::general_purpose::URL_SAFE_NO_PAD;
    use base64::Engine;
    use p256::ecdsa::signature::Signer;
    use p256::ecdsa::{Signature, SigningKey};
    use p256::pkcs8::DecodePrivateKey;

    let signing_key = SigningKey::from_pkcs8_pem(key_pem.trim())
        .map_err(|e| format!("parse App Store Connect ES256 .p8 key: {e}"))?;
    let header = serde_json::json!({
        "alg": "ES256",
        "kid": key_id,
        "typ": "JWT",
    });
    let claims = serde_json::json!({
        "iss": issuer_id,
        "iat": now_secs,
        "exp": now_secs + 900,
        "aud": "appstoreconnect-v1",
    });
    let header_b64 = URL_SAFE_NO_PAD.encode(header.to_string().as_bytes());
    let claims_b64 = URL_SAFE_NO_PAD.encode(claims.to_string().as_bytes());
    let signing_input = format!("{header_b64}.{claims_b64}");
    let sig: Signature = signing_key.sign(signing_input.as_bytes());
    let sig_b64 = URL_SAFE_NO_PAD.encode(sig.to_bytes());
    Ok(format!("{signing_input}.{sig_b64}"))
}

fn lower_hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn aws_uri_encode_path(key: &str) -> String {
    let mut out = String::with_capacity(key.len() + 8);
    if !key.starts_with('/') {
        out.push('/');
    }
    for b in key.as_bytes() {
        let ch = *b as char;
        if ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_' | '.' | '~' | '/') {
            out.push(ch);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

fn build_s3_sigv4_headers(
    host: &str,
    object_key: &str,
    payload_sha256: &str,
    access_key: &str,
    secret_key: &str,
    session_token: &str,
    region: &str,
    now_secs: u64,
) -> (String, String) {
    use ring::hmac;
    use sha2::{Digest, Sha256};

    let (y, m, d, hh, mm, ss) = civil_from_unix_seconds(now_secs);
    let datestamp = format!("{y:04}{m:02}{d:02}");
    let amz_date = format!("{datestamp}T{hh:02}{mm:02}{ss:02}Z");
    let canonical_uri = aws_uri_encode_path(object_key);
    let canonical_headers = format!(
        "host:{host}\nx-amz-content-sha256:{payload_sha256}\nx-amz-date:{amz_date}\nx-amz-security-token:{session_token}\n"
    );
    let signed_headers = "host;x-amz-content-sha256;x-amz-date;x-amz-security-token";
    let canonical_request = format!(
        "PUT\n{canonical_uri}\n\n{canonical_headers}\n{signed_headers}\n{payload_sha256}"
    );
    let req_hash = lower_hex(&Sha256::digest(canonical_request.as_bytes()));
    let scope = format!("{datestamp}/{region}/s3/aws4_request");
    let string_to_sign = format!("AWS4-HMAC-SHA256\n{amz_date}\n{scope}\n{req_hash}");

    let hmac_sign = |key_bytes: &[u8], msg: &[u8]| -> Vec<u8> {
        let k = hmac::Key::new(hmac::HMAC_SHA256, key_bytes);
        hmac::sign(&k, msg).as_ref().to_vec()
    };
    let k_date = hmac_sign(format!("AWS4{secret_key}").as_bytes(), datestamp.as_bytes());
    let k_region = hmac_sign(&k_date, region.as_bytes());
    let k_service = hmac_sign(&k_region, b"s3");
    let k_signing = hmac_sign(&k_service, b"aws4_request");
    let sig = lower_hex(&hmac_sign(&k_signing, string_to_sign.as_bytes()));

    let authorization = format!(
        "AWS4-HMAC-SHA256 Credential={access_key}/{scope}, SignedHeaders={signed_headers}, Signature={sig}"
    );
    (amz_date, authorization)
}

fn zip_bundle_dir_in_memory(bundle_dir: &Path) -> Result<Vec<u8>, String> {
    use std::io::{Cursor, Write};
    use zip::write::SimpleFileOptions;
    use zip::{CompressionMethod, ZipWriter};

    let root_name = bundle_dir
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(|| format!("invalid bundle directory '{}'", bundle_dir.display()))?;
    let mut zf = ZipWriter::new(Cursor::new(Vec::new()));

    fn add_rec(
        disk: &Path,
        zip_rel: &str,
        zf: &mut ZipWriter<Cursor<Vec<u8>>>,
    ) -> Result<(), String> {
        let meta = fs::symlink_metadata(disk)
            .map_err(|e| format!("stat '{}': {e}", disk.display()))?;
        let ft = meta.file_type();
        if ft.is_symlink() {
            let target = fs::read_link(disk)
                .map_err(|e| format!("read_link '{}': {e}", disk.display()))?;
            let target_s = target.to_string_lossy().replace('\\', "/");
            let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
            zf.add_symlink(zip_rel, &target_s, opts)
                .map_err(|e| format!("zip add_symlink '{zip_rel}': {e}"))?;
            return Ok(());
        }
        if ft.is_file() {
            let bytes = fs::read(disk).map_err(|e| format!("read '{}': {e}", disk.display()))?;
            #[cfg(unix)]
            let is_exec = {
                use std::os::unix::fs::PermissionsExt;
                (meta.permissions().mode() & 0o111) != 0
            };
            #[cfg(not(unix))]
            let is_exec =
                zip_rel.contains("/Contents/MacOS/") || crate::apple_pack::is_macho_header(&bytes);
            let opts = SimpleFileOptions::default()
                .compression_method(CompressionMethod::Deflated)
                .unix_permissions(if is_exec { 0o755 } else { 0o644 });
            zf.start_file(zip_rel, opts)
                .map_err(|e| format!("zip start_file '{zip_rel}': {e}"))?;
            zf.write_all(&bytes)
                .map_err(|e| format!("zip write '{zip_rel}': {e}"))?;
            return Ok(());
        }
        if ft.is_dir() {
            let mut entries = Vec::new();
            for item in fs::read_dir(disk)
                .map_err(|e| format!("read_dir '{}': {e}", disk.display()))?
            {
                let item = item.map_err(|e| format!("read_dir entry: {e}"))?;
                entries.push(item.path());
            }
            entries.sort();
            for child in entries {
                let cname = child
                    .file_name()
                    .and_then(|s| s.to_str())
                    .ok_or_else(|| format!("non-UTF-8 path '{}'", child.display()))?;
                let child_zip = format!("{zip_rel}/{cname}");
                add_rec(&child, &child_zip, zf)?;
            }
        }
        Ok(())
    }

    add_rec(bundle_dir, root_name, &mut zf)?;
    let cursor = zf.finish().map_err(|e| format!("finish zip: {e}"))?;
    Ok(cursor.into_inner())
}

#[no_mangle]
pub extern "C" fn xtool_apple_notarize(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    crate::ffi_guard(out_len, || {
        let bytes = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let spec: AppleNotarizeSpec = match serde_json::from_slice(bytes) {
            Ok(s) => s,
            Err(e) => return return_err(&format!("invalid apple_notarize JSON: {e}"), out_len),
        };
        match apple_notarize_impl(&spec) {
            Ok(resp) => return_json(&resp, out_len),
            Err(e) => return return_err(&e, out_len),
        }
    })
}

fn now_unix_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn notarize_get_with_retry(
    client: &reqwest::blocking::Client,
    url: &str,
    bearer_jwt: Option<&str>,
) -> Result<(u16, String), String> {
    use std::time::Duration;
    const BACKOFFS_SECS: [u64; 4] = [1, 2, 4, 8];
    let mut attempt = 0usize;
    loop {
        let mut req = client.get(url);
        if let Some(tok) = bearer_jwt {
            req = req.bearer_auth(tok);
        }
        match req.send() {
            Ok(resp) => {
                let code = resp.status().as_u16();
                let body = resp.text().unwrap_or_default();
                if (code == 429 || code >= 500) && attempt < BACKOFFS_SECS.len() {
                    std::thread::sleep(Duration::from_secs(BACKOFFS_SECS[attempt]));
                    attempt += 1;
                    continue;
                }
                return Ok((code, body));
            }
            Err(e) => {
                if attempt < BACKOFFS_SECS.len() {
                    std::thread::sleep(Duration::from_secs(BACKOFFS_SECS[attempt]));
                    attempt += 1;
                    continue;
                }
                return Err(format!("GET '{url}' failed: {e}"));
            }
        }
    }
}

fn apple_notarize_impl(spec: &AppleNotarizeSpec) -> Result<AppleNotarizeResp, String> {
    use sha2::{Digest, Sha256};
    use std::time::{Duration, Instant};

    let artifact_str = spec.artifact_path.trim();
    if artifact_str.is_empty() {
        return Err("apple_notarize requires artifact_path".to_string());
    }
    let artifact = Path::new(artifact_str);
    if !artifact.exists() {
        return Err(format!("notarize target does not exist: '{artifact_str}'"));
    }
    let key_pem = fs::read_to_string(spec.key_path.trim())
        .map_err(|e| format!("read notary API key '{}': {e}", spec.key_path))?;
    let key_id = spec.key_id.trim();
    let issuer_id = spec.issuer_id.trim();
    if key_id.is_empty() || issuer_id.is_empty() {
        return Err("apple_notarize requires key_id and issuer_id".to_string());
    }

    let (upload_name, upload_bytes) = if artifact.is_dir() {
        let base = artifact
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("app");
        (format!("{base}.zip"), zip_bundle_dir_in_memory(artifact)?)
    } else {
        let base = artifact
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("artifact");
        let data = fs::read(artifact).map_err(|e| format!("read '{artifact_str}': {e}"))?;
        (base.to_string(), data)
    };

    let payload_sha256 = lower_hex(&Sha256::digest(&upload_bytes));
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(300))
        .build()
        .map_err(|e| format!("build HTTP client: {e}"))?;

    let mut jwt = sign_appstore_connect_jwt(&key_pem, key_id, issuer_id, now_unix_secs())?;
    let mut jwt_issued_at = Instant::now();

    let create_url = "https://appstoreconnect.apple.com/notary/v2/submissions";
    let create_body = serde_json::json!({
        "sha256": payload_sha256,
        "submissionName": upload_name,
    });
    let create_resp = client
        .post(create_url)
        .bearer_auth(&jwt)
        .json(&create_body)
        .send()
        .map_err(|e| format!("Notary v2 create submission failed: {e}"))?;
    let create_status = create_resp.status();
    let create_text = create_resp
        .text()
        .map_err(|e| format!("read Notary v2 create submission body: {e}"))?;
    if !create_status.is_success() {
        return Err(format!(
            "Apple Notary v2 create submission HTTP {create_status}: {create_text}"
        ));
    }
    let create_json: serde_json::Value = serde_json::from_str(&create_text)
        .map_err(|e| format!("parse Notary v2 create response: {e}"))?;
    let submission_id = create_json
        .pointer("/data/id")
        .and_then(|v| v.as_str())
        .ok_or_else(|| "Notary v2 response missing data.id".to_string())?
        .to_string();
    let attrs = create_json
        .pointer("/data/attributes")
        .and_then(|v| v.as_object())
        .ok_or_else(|| "Notary v2 response missing data.attributes".to_string())?;
    let aws_ak = attrs
        .get("awsAccessKeyId")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let aws_sk = attrs
        .get("awsSecretAccessKey")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let aws_tok = attrs
        .get("awsSessionToken")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let bucket = attrs.get("bucket").and_then(|v| v.as_str()).unwrap_or("");
    let object_key = attrs.get("object").and_then(|v| v.as_str()).unwrap_or("");
    if aws_ak.is_empty() || aws_sk.is_empty() || bucket.is_empty() || object_key.is_empty() {
        return Err("Notary v2 response missing S3 upload credentials/location".to_string());
    }

    let s3_host = format!("{bucket}.s3.us-west-2.amazonaws.com");
    let encoded_path = aws_uri_encode_path(object_key);
    let s3_url = format!("https://{s3_host}{encoded_path}");
    let (amz_date, authorization) = build_s3_sigv4_headers(
        &s3_host,
        object_key,
        &payload_sha256,
        aws_ak,
        aws_sk,
        aws_tok,
        "us-west-2",
        now_unix_secs(),
    );
    let put_resp = client
        .put(&s3_url)
        .header("host", &s3_host)
        .header("x-amz-date", &amz_date)
        .header("x-amz-content-sha256", &payload_sha256)
        .header("x-amz-security-token", aws_tok)
        .header("authorization", &authorization)
        .body(upload_bytes)
        .send()
        .map_err(|e| format!("Notary S3 upload failed: {e}"))?;
    let put_status = put_resp.status();
    if !put_status.is_success() {
        let err_body = put_resp.text().unwrap_or_default();
        return Err(format!("Notary S3 upload HTTP {put_status}: {err_body}"));
    }

    let poll_url = format!("{create_url}/{submission_id}");
    let wait_limit = Duration::from_secs(spec.wait_seconds.max(10));
    let start = Instant::now();
    let final_status: String;
    loop {
        if jwt_issued_at.elapsed() > Duration::from_secs(600) {
            jwt = sign_appstore_connect_jwt(&key_pem, key_id, issuer_id, now_unix_secs())?;
            jwt_issued_at = Instant::now();
        }
        let (st, body) = notarize_get_with_retry(&client, &poll_url, Some(&jwt))
            .map_err(|e| format!("Notary status poll failed: {e}"))?;
        if !(200..300).contains(&st) {
            return Err(format!("Notary status poll HTTP {st}: {body}"));
        }
        let parsed: serde_json::Value =
            serde_json::from_str(&body).map_err(|e| format!("parse Notary status: {e}"))?;
        let status_str = parsed
            .pointer("/data/attributes/status")
            .and_then(|v| v.as_str())
            .unwrap_or("Unknown")
            .to_string();
        if status_str != "In Progress" {
            final_status = status_str;
            break;
        }
        if start.elapsed() >= wait_limit {
            return Err(format!(
                "Apple notarization timed out after {}s (submission_id={submission_id})",
                wait_limit.as_secs()
            ));
        }
        std::thread::sleep(Duration::from_secs(5));
    }

    if final_status != "Accepted" {
        let log_url = format!("{create_url}/{submission_id}/logs");
        let mut log_detail = String::new();
        if let Ok((200..=299, log_body)) = notarize_get_with_retry(&client, &log_url, Some(&jwt)) {
            if let Ok(lj) = serde_json::from_str::<serde_json::Value>(&log_body) {
                if let Some(dev_url) = lj.pointer("/data/attributes/developerLogUrl").and_then(|v| v.as_str()) {
                    if let Ok((200..=299, dev_body)) = notarize_get_with_retry(&client, dev_url, None) {
                        log_detail = dev_body;
                    }
                }
            }
        }
        return Err(format!(
            "Apple notarization rejected (id={submission_id}, status={final_status}): {log_detail}"
        ));
    }

    let low = artifact_str.to_ascii_lowercase();
    let is_staplable = low.ends_with(".app") || low.ends_with(".dmg") || low.ends_with(".pkg");
    let mut stapled = false;
    if spec.staple && is_staplable {
        let stapler = apple_codesign::stapling::Stapler::new()
            .map_err(|e| format!("init Stapler: {e}"))?;
        stapler
            .staple_path(artifact)
            .map_err(|e| format!("staple '{artifact_str}': {e}"))?;
        stapled = true;
    }

    Ok(AppleNotarizeResp {
        ok: true,
        submission_id,
        status: final_status,
        stapled,
        log_summary: "Accepted".to_string(),
    })
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub(crate) fn build_minimal_macho_arch(cputype: u32, cpusubtype: u32) -> Vec<u8> {
        build_minimal_macho_with_arch(cputype, cpusubtype, (16, 0, 0), (18, 0, 0))
    }

    /// Build a minimal valid 64-bit Mach-O executable with LC_BUILD_VERSION and __TEXT/__LINKEDIT.
    fn build_minimal_macho(minos: (u16, u8, u8), sdk: (u16, u8, u8)) -> Vec<u8> {
        build_minimal_macho_with_arch(0x0100_000c, 0, minos, sdk)
    }

    fn build_minimal_macho_with_arch(
        cputype: u32,
        cpusubtype: u32,
        minos: (u16, u8, u8),
        sdk: (u16, u8, u8),
    ) -> Vec<u8> {
        let mut buf = vec![0u8; 0x8000];
        let minos_u32 = ((minos.0 as u32) << 16) | ((minos.1 as u32) << 8) | (minos.2 as u32);
        let sdk_u32 = ((sdk.0 as u32) << 16) | ((sdk.1 as u32) << 8) | (sdk.2 as u32);

        // mach_header_64 (32 bytes)
        let mut off = 0usize;
        let write_u32 = |b: &mut [u8], o: &mut usize, v: u32| {
            b[*o..*o + 4].copy_from_slice(&v.to_le_bytes());
            *o += 4;
        };
        let write_u64 = |b: &mut [u8], o: &mut usize, v: u64| {
            b[*o..*o + 8].copy_from_slice(&v.to_le_bytes());
            *o += 8;
        };
        let write_name16 = |b: &mut [u8], o: &mut usize, name: &str| {
            let bytes = name.as_bytes();
            let n = bytes.len().min(16);
            b[*o..*o + n].copy_from_slice(&bytes[..n]);
            *o += 16;
        };

        // Load commands:
        // 1. LC_SEGMENT_64 __PAGEZERO (72)
        // 2. LC_SEGMENT_64 __TEXT + 1 section __text (72 + 80 = 152)
        // 3. LC_SEGMENT_64 __LINKEDIT (72)
        // 4. LC_BUILD_VERSION (24)
        let sizeofcmds = (72 + 152 + 72 + 24) as u32;

        write_u32(&mut buf, &mut off, 0xfeed_facf); // MH_MAGIC_64
        write_u32(&mut buf, &mut off, cputype);
        write_u32(&mut buf, &mut off, cpusubtype);
        write_u32(&mut buf, &mut off, 2); // MH_EXECUTE
        write_u32(&mut buf, &mut off, 4); // ncmds
        write_u32(&mut buf, &mut off, sizeofcmds);
        write_u32(&mut buf, &mut off, 0x0020_0085); // MH_NOUNDEFS | MH_DYLDLINK | MH_TWOLEVEL | MH_PIE
        write_u32(&mut buf, &mut off, 0); // reserved

        // 1. __PAGEZERO
        write_u32(&mut buf, &mut off, 0x19); // LC_SEGMENT_64
        write_u32(&mut buf, &mut off, 72);
        write_name16(&mut buf, &mut off, "__PAGEZERO");
        write_u64(&mut buf, &mut off, 0);
        write_u64(&mut buf, &mut off, 0x1_0000_0000);
        write_u64(&mut buf, &mut off, 0);
        write_u64(&mut buf, &mut off, 0);
        write_u32(&mut buf, &mut off, 0);
        write_u32(&mut buf, &mut off, 0);
        write_u32(&mut buf, &mut off, 0);
        write_u32(&mut buf, &mut off, 0);

        // 2. __TEXT
        write_u32(&mut buf, &mut off, 0x19); // LC_SEGMENT_64
        write_u32(&mut buf, &mut off, 152);
        write_name16(&mut buf, &mut off, "__TEXT");
        write_u64(&mut buf, &mut off, 0x1_0000_0000);
        write_u64(&mut buf, &mut off, 0x4000);
        write_u64(&mut buf, &mut off, 0);
        write_u64(&mut buf, &mut off, 0x4000);
        write_u32(&mut buf, &mut off, 5); // r-x
        write_u32(&mut buf, &mut off, 5);
        write_u32(&mut buf, &mut off, 1); // nsects
        write_u32(&mut buf, &mut off, 0);
        // section __text
        write_name16(&mut buf, &mut off, "__text");
        write_name16(&mut buf, &mut off, "__TEXT");
        write_u64(&mut buf, &mut off, 0x1_0000_1000);
        write_u64(&mut buf, &mut off, 4);
        write_u32(&mut buf, &mut off, 0x1000); // offset
        write_u32(&mut buf, &mut off, 2); // align
        write_u32(&mut buf, &mut off, 0);
        write_u32(&mut buf, &mut off, 0);
        write_u32(&mut buf, &mut off, 0x8000_0400); // S_ATTR_PURE_INSTRUCTIONS | S_ATTR_SOME_INSTRUCTIONS
        write_u32(&mut buf, &mut off, 0);
        write_u32(&mut buf, &mut off, 0);
        write_u32(&mut buf, &mut off, 0);

        // 3. __LINKEDIT
        write_u32(&mut buf, &mut off, 0x19); // LC_SEGMENT_64
        write_u32(&mut buf, &mut off, 72);
        write_name16(&mut buf, &mut off, "__LINKEDIT");
        write_u64(&mut buf, &mut off, 0x1_0000_4000);
        write_u64(&mut buf, &mut off, 0x4000);
        write_u64(&mut buf, &mut off, 0x4000);
        write_u64(&mut buf, &mut off, 0x4000);
        write_u32(&mut buf, &mut off, 1);
        write_u32(&mut buf, &mut off, 1);
        write_u32(&mut buf, &mut off, 0);
        write_u32(&mut buf, &mut off, 0);

        // 4. LC_BUILD_VERSION
        write_u32(&mut buf, &mut off, 0x32); // LC_BUILD_VERSION
        write_u32(&mut buf, &mut off, 24);
        write_u32(&mut buf, &mut off, 2); // PLATFORM_IOS
        write_u32(&mut buf, &mut off, minos_u32);
        write_u32(&mut buf, &mut off, sdk_u32);
        write_u32(&mut buf, &mut off, 0); // ntools

        // Put ARM64 RET instruction at __text offset 0x1000
        buf[0x1000..0x1004].copy_from_slice(&0xd65f_03c0u32.to_le_bytes());
        buf
    }

    #[test]
    fn apple_sign_and_verify_macho_and_sdk_warnings() {
        let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .join("scratchpad")
            .join("rust_unit_apple_sign");
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();

        let bin_ok = dir.join("demo_ok");
        fs::write(&bin_ok, build_minimal_macho((16, 0, 0), (18, 0, 0))).unwrap();

        let ent_path = dir.join("entitlements.plist");
        fs::write(
            &ent_path,
            r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>get-task-allow</key><true/></dict></plist>"#,
        )
        .unwrap();

        let before = apple_verify_info_impl(&bin_ok).unwrap();
        assert!(!before.signed);
        assert_eq!(before.platform, "iOS");
        assert_eq!(before.minos, "16.0.0");
        assert_eq!(before.sdk, "18.0.0");
        assert!(before.sdk_warning.is_empty());

        apple_sign_impl(&AppleSignSpec {
            path: bin_ok.to_string_lossy().into_owned(),
            identity: "adhoc".to_string(),
            p12_path: None,
            p12_password: None,
            cert_pem_path: None,
            key_pem_path: None,
            entitlements_path: Some(ent_path.to_string_lossy().into_owned()),
            identifier: Some("com.example.demo".to_string()),
            hardened_runtime: true,
            timestamp_url: None,
        })
        .unwrap();

        let after = apple_verify_info_impl(&bin_ok).unwrap();
        assert!(after.signed);
        assert_eq!(after.identifier, "com.example.demo");
        assert!(after.has_der_entitlements);
        assert_eq!(after.platform, "iOS");
        assert!(after.sdk_warning.is_empty());

        // Verify Issue #351 warnings when sdk == minos or sdk == 0.0.0
        let bin_same = dir.join("demo_same_sdk");
        fs::write(&bin_same, build_minimal_macho((16, 0, 0), (16, 0, 0))).unwrap();
        let info_same = apple_verify_info_impl(&bin_same).unwrap();
        assert!(info_same.sdk_warning.contains("Issue #351"));

        let bin_zero = dir.join("demo_zero_sdk");
        fs::write(&bin_zero, build_minimal_macho((16, 0, 0), (0, 0, 0))).unwrap();
        let info_zero = apple_verify_info_impl(&bin_zero).unwrap();
        assert!(info_zero.sdk_warning.contains("0.0.0"));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn notary_jwt_and_s3_sigv4_helpers() {
        use p256::pkcs8::EncodePrivateKey;
        let sk = p256::ecdsa::SigningKey::random(&mut p256::elliptic_curve::rand_core::OsRng);
        let pem = sk.to_pkcs8_pem(p256::pkcs8::LineEnding::LF).unwrap();
        let jwt = sign_appstore_connect_jwt(&pem, "KEY123", "ISSUER456", 1_700_000_000).unwrap();
        let parts: Vec<&str> = jwt.split('.').collect();
        assert_eq!(parts.len(), 3);

        let (amz_date, auth) = build_s3_sigv4_headers(
            "my-bucket.s3.us-west-2.amazonaws.com",
            "folder/sub file.zip",
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            "AKIAEXAMPLE",
            "secretkey",
            "sessToken",
            "us-west-2",
            1_700_000_000,
        );
        assert_eq!(amz_date, "20231114T221320Z");
        assert!(auth.contains("Credential=AKIAEXAMPLE/20231114/us-west-2/s3/aws4_request"));
        assert!(auth.contains("Signature="));
    }
}
