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

fn load_pem_identity(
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

    if let Some(ts_url) = spec.timestamp_url.as_deref().filter(|s| !s.is_empty()) {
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

#[cfg(test)]
mod tests {
    use super::*;

    /// Build a minimal valid 64-bit arm64 Mach-O executable with LC_BUILD_VERSION and __TEXT/__LINKEDIT.
    fn build_minimal_macho(minos: (u16, u8, u8), sdk: (u16, u8, u8)) -> Vec<u8> {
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
        write_u32(&mut buf, &mut off, 0x0100_000c); // CPU_TYPE_ARM64
        write_u32(&mut buf, &mut off, 0); // CPU_SUBTYPE_ARM64_ALL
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
}
