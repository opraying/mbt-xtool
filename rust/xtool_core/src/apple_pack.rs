use std::collections::BTreeSet;
use std::fs;
use std::io::{Cursor, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::UNIX_EPOCH;

use apple_codesign::cryptography::{parse_pfx_data, InMemoryPrivateKey};
use apple_codesign::{MachFile, SigningSettings, UnifiedSigner, UniversalBinaryBuilder};
use flate2::write::{GzEncoder, ZlibEncoder};
use flate2::Compression;
use goblin::mach::constants::cputype::{
    CPU_TYPE_ARM, CPU_TYPE_ARM64, CPU_TYPE_ARM64_32, CPU_TYPE_I386, CPU_TYPE_X86_64,
};
use goblin::mach::Mach;
use serde::{Deserialize, Serialize};
use sha1::{Digest as Sha1Digest, Sha1};
use xml::writer::{EmitterConfig, XmlEvent};

use crate::apple_sign::load_pem_identity;
use crate::{return_err, return_json, slice_from_raw};

static TMP_COUNTER: AtomicU64 = AtomicU64::new(0);

fn next_tmp_suffix() -> String {
    let seq = TMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    format!("{}.{seq}", std::process::id())
}

struct TempPathGuard {
    path: Option<PathBuf>,
}

impl TempPathGuard {
    fn file(path: PathBuf) -> Self {
        let _ = fs::remove_file(&path);
        Self { path: Some(path) }
    }

    fn path(&self) -> &Path {
        self.path.as_deref().expect("TempPathGuard already disarmed")
    }

    fn disarm(&mut self) -> PathBuf {
        self.path.take().expect("TempPathGuard already disarmed")
    }
}

impl Drop for TempPathGuard {
    fn drop(&mut self) {
        if let Some(p) = self.path.take() {
            let _ = fs::remove_file(&p);
        }
    }
}

#[cfg(not(unix))]
pub(crate) fn is_macho_header(bytes: &[u8]) -> bool {
    if bytes.len() < 4 {
        return false;
    }
    let be = u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
    matches!(
        be,
        0xFEED_FACF // MH_MAGIC_64
            | 0xCFFA_EDFE // MH_CIGAM_64
            | 0xFEED_FACE // MH_MAGIC
            | 0xCEFA_EDFE // MH_CIGAM
            | 0xCAFE_BABE // FAT_MAGIC
            | 0xBEBA_FECA // FAT_CIGAM
            | 0xCAFE_BABF // FAT_MAGIC_64
            | 0xBFBA_FECA // FAT_CIGAM_64
    )
}

#[derive(Deserialize)]
struct LipoSpec {
    mode: String,
    #[serde(default)]
    inputs: Vec<String>,
    #[serde(default)]
    output: Option<String>,
}

#[derive(Serialize)]
struct LipoResp {
    ok: bool,
    #[serde(skip_serializing_if = "String::is_empty")]
    output: String,
    arches: Vec<String>,
}

#[derive(Deserialize)]
struct PackDmgSpec {
    source_dir: String,
    output: String,
    #[serde(default)]
    volume_name: String,
}

#[derive(Debug, Serialize)]
struct PackDmgResp {
    ok: bool,
    path: String,
    total_sectors: u32,
}

#[derive(Deserialize)]
struct PackPkgSpec {
    app_bundle_path: String,
    output: String,
    #[serde(default = "default_install_location")]
    install_location: String,
    #[serde(default)]
    bundle_id: Option<String>,
    #[serde(default)]
    version: Option<String>,
    #[serde(default)]
    p12_path: Option<String>,
    #[serde(default)]
    p12_password: Option<String>,
    #[serde(default)]
    cert_pem_path: Option<String>,
    #[serde(default)]
    key_pem_path: Option<String>,
}

fn default_install_location() -> String {
    "/Applications".to_string()
}

#[derive(Serialize)]
struct PackPkgResp {
    ok: bool,
    path: String,
    signed: bool,
    bundle_id: String,
    version: String,
}

fn arch_name_from_cpu(cputype: u32, cpusubtype: u32) -> String {
    match cputype {
        CPU_TYPE_ARM64 => {
            if (cpusubtype & 0x00ff_ffff) == 2 {
                "arm64e".to_string()
            } else {
                "arm64".to_string()
            }
        }
        CPU_TYPE_ARM64_32 => "arm64_32".to_string(),
        CPU_TYPE_X86_64 => {
            if (cpusubtype & 0x00ff_ffff) == 8 {
                "x86_64h".to_string()
            } else {
                "x86_64".to_string()
            }
        }
        CPU_TYPE_I386 => "i386".to_string(),
        CPU_TYPE_ARM => "armv7".to_string(),
        other => format!("cpu_0x{other:x}"),
    }
}

fn collect_macho_arches(bytes: &[u8]) -> Result<Vec<String>, String> {
    let mut arches = Vec::new();
    match Mach::parse(bytes).map_err(|e| format!("parse Mach-O: {e}"))? {
        Mach::Binary(m) => {
            arches.push(arch_name_from_cpu(m.header.cputype, m.header.cpusubtype));
        }
        Mach::Fat(fat) => {
            for a in fat.iter_arches() {
                let a = a.map_err(|e| format!("parse Fat arch: {e}"))?;
                let name = arch_name_from_cpu(a.cputype, a.cpusubtype);
                if !arches.contains(&name) {
                    arches.push(name);
                }
            }
        }
    }
    Ok(arches)
}

#[no_mangle]
pub extern "C" fn xtool_macho_lipo(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    crate::ffi_guard(out_len, || {
        let bytes = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let spec: LipoSpec = match serde_json::from_slice(bytes) {
            Ok(s) => s,
            Err(e) => return return_err(&format!("invalid macho_lipo JSON: {e}"), out_len),
        };
        match macho_lipo_impl(&spec) {
            Ok(resp) => return_json(&resp, out_len),
            Err(e) => return return_err(&e, out_len),
        }
    })
}

fn macho_lipo_impl(spec: &LipoSpec) -> Result<LipoResp, String> {
    match spec.mode.trim() {
        "archs" => {
            let first = spec
                .inputs
                .first()
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "macho_lipo mode='archs' requires inputs[0]".to_string())?;
            let data = fs::read(first).map_err(|e| format!("read '{first}': {e}"))?;
            let arches = collect_macho_arches(&data)?;
            Ok(LipoResp {
                ok: true,
                output: String::new(),
                arches,
            })
        }
        "create" => {
            if spec.inputs.is_empty() {
                return Err("macho_lipo mode='create' requires at least 1 input".to_string());
            }
            let out_str = spec
                .output
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "macho_lipo mode='create' requires output path".to_string())?;
            let out_path = Path::new(out_str);
            if let Some(parent) = out_path.parent() {
                if !parent.as_os_str().is_empty() {
                    fs::create_dir_all(parent)
                        .map_err(|e| format!("create dir '{}': {e}", parent.display()))?;
                }
            }

            let mut builder = UniversalBinaryBuilder::default();
            let mut seen_arches = BTreeSet::new();
            for inp in &spec.inputs {
                let data = fs::read(inp).map_err(|e| format!("read '{inp}': {e}"))?;
                for a in collect_macho_arches(&data)? {
                    seen_arches.insert(a);
                }
                builder
                    .add_binary(&data)
                    .map_err(|e| format!("add Mach-O '{inp}' to universal binary: {e}"))?;
            }

            let mut out_bytes = Vec::new();
            builder
                .write(&mut out_bytes)
                .map_err(|e| format!("write universal Mach-O '{out_str}': {e}"))?;

            let _ = MachFile::parse(&out_bytes).map_err(|e| format!("verify universal Mach-O: {e}"))?;

            let tmp_guard = TempPathGuard::file(
                out_path.with_extension(format!("lipo.tmp.{}", next_tmp_suffix())),
            );
            let tmp_path = tmp_guard.path().to_path_buf();
            fs::write(&tmp_path, &out_bytes)
                .map_err(|e| format!("write '{}': {e}", tmp_path.display()))?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = fs::set_permissions(&tmp_path, fs::Permissions::from_mode(0o755));
            }
            fs::rename(&tmp_path, out_path)
                .map_err(|e| format!("rename to '{out_str}': {e}"))?;
            let mut tmp_guard = tmp_guard;
            tmp_guard.disarm();

            Ok(LipoResp {
                ok: true,
                output: out_str.to_string(),
                arches: seen_arches.into_iter().collect(),
            })
        }
        other => Err(format!(
            "unsupported macho_lipo mode '{other}' (expected 'archs' or 'create')"
        )),
    }
}

fn dir_payload_bytes_and_entries(dir: &Path) -> Result<(u64, u64), String> {
    let mut total_bytes: u64 = 0;
    let mut total_items: u64 = 1;
    let mut stack = vec![dir.to_path_buf()];
    while let Some(cur) = stack.pop() {
        let rd = fs::read_dir(&cur).map_err(|e| format!("read_dir '{}': {e}", cur.display()))?;
        for entry in rd {
            let entry = entry.map_err(|e| format!("read_dir entry: {e}"))?;
            let p = entry.path();
            let meta = fs::symlink_metadata(&p)
                .map_err(|e| format!("stat '{}': {e}", p.display()))?;
            if meta.file_type().is_symlink() {
                return Err(format!(
                    "cannot package symlink '{}' into FAT32 .dmg (apple-dmg cannot preserve POSIX symlinks); use 'mx pack -f pkg' instead",
                    p.display()
                ));
            }
            total_items = total_items.saturating_add(1);
            if meta.file_type().is_dir() {
                stack.push(p);
            } else if meta.file_type().is_file() {
                total_bytes = total_bytes.saturating_add(meta.len().max(4096));
            } else {
                total_bytes = total_bytes.saturating_add(4096);
            }
        }
    }
    Ok((total_bytes, total_items))
}

#[no_mangle]
pub extern "C" fn xtool_pack_dmg(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    crate::ffi_guard(out_len, || {
        let bytes = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let spec: PackDmgSpec = match serde_json::from_slice(bytes) {
            Ok(s) => s,
            Err(e) => return return_err(&format!("invalid pack_dmg JSON: {e}"), out_len),
        };
        match pack_dmg_impl(&spec) {
            Ok(resp) => return_json(&resp, out_len),
            Err(e) => return return_err(&e, out_len),
        }
    })
}

fn pack_dmg_impl(spec: &PackDmgSpec) -> Result<PackDmgResp, String> {
    let src = Path::new(spec.source_dir.trim());
    if !src.is_dir() {
        return Err(format!("pack_dmg source_dir does not exist: '{}'", src.display()));
    }
    let out_str = spec.output.trim();
    if out_str.is_empty() {
        return Err("pack_dmg output must not be empty".to_string());
    }
    let out_path = Path::new(out_str);
    if let Some(parent) = out_path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("create dir '{}': {e}", parent.display()))?;
        }
    }

    let (data_bytes, item_count) = dir_payload_bytes_and_entries(src)?;
    // Note: apple_dmg::create_dmg(src, ...) creates `src.file_name()` inside the FAT32 root
    // directory and copies `src`'s children under it, so passing `.../MyApp.app` directly places
    // `MyApp.app/` at the mounted volume root.

    // FAT32 requires at least ~65,525 clusters (~33 MiB at 1 sector/cluster).
    // Empty zero-filled sectors compress to <0.1% under UDIF zlib.
    let needed_bytes = data_bytes
        .saturating_mul(2)
        .saturating_add(item_count.saturating_mul(4096))
        .saturating_add(16 * 1024 * 1024);
    let calc_sectors = (needed_bytes + 511) / 512;
    let total_sectors = u32::try_from(calc_sectors.max(72_000))
        .map_err(|_| "pack_dmg payload exceeds FAT32 sector limit".to_string())?;

    let raw_label = if spec.volume_name.trim().is_empty() {
        src.file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("App")
            .to_string()
    } else {
        spec.volume_name.trim().to_string()
    };
    let vol_label: String = raw_label
        .chars()
        .filter(|c| c.is_ascii() && !c.is_control())
        .take(11)
        .collect();
    let vol_label = if vol_label.is_empty() {
        "APP".to_string()
    } else {
        vol_label
    };

    let mut tmp_guard = TempPathGuard::file(
        out_path.with_extension(format!("dmg.tmp.{}", next_tmp_suffix())),
    );
    apple_dmg::create_dmg(src, tmp_guard.path(), &vol_label, total_sectors)
        .map_err(|e| format!("apple_dmg::create_dmg failed: {e}"))?;
    let _ = fs::remove_file(out_path);
    fs::rename(tmp_guard.path(), out_path).map_err(|e| format!("rename to '{out_str}': {e}"))?;
    tmp_guard.disarm();

    Ok(PackDmgResp {
        ok: true,
        path: out_str.to_string(),
        total_sectors,
    })
}

// ---------------------------------------------------------------------------
// Pure-Rust macOS flat product .pkg builder (XAR v1 + zlib TOC + odc CPIO + BOM)
// ---------------------------------------------------------------------------

enum PkgEntryKind {
    Dir,
    File(Vec<u8>),
    Symlink(Vec<u8>),
}

struct PkgEntry {
    id: u32,
    parent_id: u32,
    name: String,
    cpio_path: String,
    mode: u32,
    mtime: u32,
    kind: PkgEntryKind,
}

fn collect_pkg_entries(app_bundle: &Path) -> Result<(Vec<PkgEntry>, u64, u64), String> {
    let app_name = app_bundle
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(|| format!("invalid app_bundle_path '{}'", app_bundle.display()))?
        .to_string();

    let mut entries = Vec::new();
    let root_mtime = fs::metadata(app_bundle)
        .ok()
        .and_then(|m| m.modified().ok())
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_secs() as u32)
        .unwrap_or(0);

    // ID 1 is always "."
    entries.push(PkgEntry {
        id: 1,
        parent_id: 0,
        name: ".".to_string(),
        cpio_path: ".".to_string(),
        mode: 0o040755,
        mtime: root_mtime,
        kind: PkgEntryKind::Dir,
    });

    let mut next_id: u32 = 2;
    let mut num_files: u64 = 0;
    let mut install_bytes: u64 = 0;

    fn walk_dir(
        disk_path: &Path,
        parent_id: u32,
        entry_name: &str,
        cpio_rel: &str,
        entries: &mut Vec<PkgEntry>,
        next_id: &mut u32,
        num_files: &mut u64,
        install_bytes: &mut u64,
    ) -> Result<(), String> {
        let meta = fs::symlink_metadata(disk_path)
            .map_err(|e| format!("stat '{}': {e}", disk_path.display()))?;
        let mtime = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_secs() as u32)
            .unwrap_or(0);
        let my_id = *next_id;
        *next_id += 1;

        let ft = meta.file_type();
        if ft.is_symlink() {
            let target = fs::read_link(disk_path)
                .map_err(|e| format!("read_link '{}': {e}", disk_path.display()))?;
            let target_s = target.to_string_lossy().replace('\\', "/");
            let target_bytes = target_s.into_bytes();
            *num_files += 1;
            entries.push(PkgEntry {
                id: my_id,
                parent_id,
                name: entry_name.to_string(),
                cpio_path: cpio_rel.to_string(),
                mode: 0o120777,
                mtime,
                kind: PkgEntryKind::Symlink(target_bytes),
            });
            return Ok(());
        }
        if ft.is_file() {
            let data =
                fs::read(disk_path).map_err(|e| format!("read '{}': {e}", disk_path.display()))?;
            *num_files += 1;
            *install_bytes = install_bytes.saturating_add(data.len() as u64);
            #[cfg(unix)]
            let is_exec = {
                use std::os::unix::fs::PermissionsExt;
                (meta.permissions().mode() & 0o111) != 0
            };
            #[cfg(not(unix))]
            let is_exec = cpio_rel.contains("/Contents/MacOS/") || is_macho_header(&data);
            let mode = if is_exec { 0o100755 } else { 0o100644 };
            entries.push(PkgEntry {
                id: my_id,
                parent_id,
                name: entry_name.to_string(),
                cpio_path: cpio_rel.to_string(),
                mode,
                mtime,
                kind: PkgEntryKind::File(data),
            });
            return Ok(());
        }
        if ft.is_dir() {
            *num_files += 1;
            entries.push(PkgEntry {
                id: my_id,
                parent_id,
                name: entry_name.to_string(),
                cpio_path: cpio_rel.to_string(),
                mode: 0o040755,
                mtime,
                kind: PkgEntryKind::Dir,
            });
            let mut children = Vec::new();
            for item in
                fs::read_dir(disk_path).map_err(|e| format!("read_dir '{}': {e}", disk_path.display()))?
            {
                let item = item.map_err(|e| format!("read_dir entry: {e}"))?;
                children.push(item.path());
            }
            children.sort();
            for child in children {
                let cname = child
                    .file_name()
                    .and_then(|s| s.to_str())
                    .ok_or_else(|| format!("non-UTF-8 entry '{}'", child.display()))?;
                let child_rel = format!("{cpio_rel}/{cname}");
                walk_dir(
                    &child,
                    my_id,
                    cname,
                    &child_rel,
                    entries,
                    next_id,
                    num_files,
                    install_bytes,
                )?;
            }
        }
        Ok(())
    }

    let root_app_rel = format!("./{app_name}");
    walk_dir(
        app_bundle,
        1,
        &app_name,
        &root_app_rel,
        &mut entries,
        &mut next_id,
        &mut num_files,
        &mut install_bytes,
    )?;

    Ok((entries, num_files, install_bytes))
}

/// Builds a gzip-compressed POSIX portable ASCII (`odc`, magic `070707`) CPIO payload.
fn build_cpio_gz_payload(entries: &[PkgEntry]) -> Result<Vec<u8>, String> {
    let mut gz = GzEncoder::new(Vec::new(), Compression::default());
    for (idx, e) in entries.iter().enumerate() {
        let data_bytes: &[u8] = match &e.kind {
            PkgEntryKind::Dir => &[],
            PkgEntryKind::File(b) => b.as_slice(),
            PkgEntryKind::Symlink(b) => b.as_slice(),
        };
        let ino = (idx as u64) + 1;
        let name_nul_len = e.cpio_path.len() + 1;
        let header = format!(
            "070707{:06o}{:06o}{:06o}{:06o}{:06o}{:06o}{:06o}{:011o}{:06o}{:011o}",
            0u64,                      // c_dev
            ino & 0o777_777,           // c_ino
            e.mode & 0o777_777,        // c_mode
            0u64,                      // c_uid
            0u64,                      // c_gid
            1u64,                      // c_nlink
            0u64,                      // c_rdev
            (e.mtime as u64) & 0o77_777_777_777, // c_mtime
            name_nul_len & 0o777_777,  // c_namesize
            (data_bytes.len() as u64) & 0o77_777_777_777, // c_filesize
        );
        gz.write_all(header.as_bytes())
            .map_err(|e| format!("write cpio header: {e}"))?;
        gz.write_all(e.cpio_path.as_bytes())
            .map_err(|e| format!("write cpio path: {e}"))?;
        gz.write_all(&[0u8])
            .map_err(|e| format!("write cpio nul: {e}"))?;
        gz.write_all(data_bytes)
            .map_err(|e| format!("write cpio data: {e}"))?;
    }
    let trailer_name = b"TRAILER!!!\0";
    let trailer_hdr = format!(
        "070707{:06o}{:06o}{:06o}{:06o}{:06o}{:06o}{:06o}{:011o}{:06o}{:011o}",
        0u64,
        0u64,
        0u64,
        0u64,
        0u64,
        1u64,
        0u64,
        0u64,
        trailer_name.len(),
        0u64
    );
    gz.write_all(trailer_hdr.as_bytes())
        .map_err(|e| format!("write cpio trailer header: {e}"))?;
    gz.write_all(trailer_name)
        .map_err(|e| format!("write cpio trailer name: {e}"))?;
    gz.finish().map_err(|e| format!("finish cpio gzip: {e}"))
}

fn bom_crc32_legacy(data: &[u8]) -> u32 {
    let mut crc: u32 = 0xffff_ffff;
    for &b in data {
        crc ^= b as u32;
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0xedb8_8320 & mask);
        }
    }
    !crc
}

fn bom_alloc_block(blocks: &mut Vec<Vec<u8>>, data: Vec<u8>) -> u32 {
    blocks.push(data);
    blocks.len() as u32
}

/// Builds a valid Apple `BOMStore` v1 binary archive describing all installed payload entries.
fn build_bom(entries: &[PkgEntry], total_file_bytes: u64) -> Vec<u8> {
    let mut blocks: Vec<Vec<u8>> = Vec::new();

    // Block 1: BomInfo (placeholder, update after computing path count)
    let bom_info_id = bom_alloc_block(&mut blocks, vec![0u8; 28]);
    // Block 2: Paths tree header (21 bytes)
    let paths_tree_id = bom_alloc_block(&mut blocks, vec![0u8; 21]);
    // Block 3: HLIndex tree header (21) + Block 4: empty node (4096)
    let mut empty_4k = vec![0u8; 4096];
    empty_4k[1] = 1; // isLeaf = 1
    let mut hl_hdr = Vec::with_capacity(21);
    hl_hdr.extend_from_slice(b"tree");
    hl_hdr.extend_from_slice(&1u32.to_be_bytes());
    let hl_node_id = bom_alloc_block(&mut blocks, empty_4k.clone());
    hl_hdr.extend_from_slice(&hl_node_id.to_be_bytes());
    hl_hdr.extend_from_slice(&4096u32.to_be_bytes());
    hl_hdr.extend_from_slice(&0u32.to_be_bytes());
    hl_hdr.push(0);
    let hl_tree_id = bom_alloc_block(&mut blocks, hl_hdr);

    // VIndex: 13-byte header + empty 128-byte tree
    let mut empty_128 = vec![0u8; 128];
    empty_128[1] = 1;
    let mut vnode_hdr = Vec::with_capacity(21);
    vnode_hdr.extend_from_slice(b"tree");
    vnode_hdr.extend_from_slice(&1u32.to_be_bytes());
    let vempty_id = bom_alloc_block(&mut blocks, empty_128);
    vnode_hdr.extend_from_slice(&vempty_id.to_be_bytes());
    vnode_hdr.extend_from_slice(&128u32.to_be_bytes());
    vnode_hdr.extend_from_slice(&0u32.to_be_bytes());
    vnode_hdr.push(0);
    let vtree_id = bom_alloc_block(&mut blocks, vnode_hdr);
    let mut vindex_hdr = Vec::with_capacity(13);
    vindex_hdr.extend_from_slice(&1u32.to_be_bytes());
    vindex_hdr.extend_from_slice(&vtree_id.to_be_bytes());
    vindex_hdr.extend_from_slice(&0u32.to_be_bytes());
    vindex_hdr.push(0);
    let vindex_id = bom_alloc_block(&mut blocks, vindex_hdr);

    // Size64: empty 4096 tree
    let s64_node_id = bom_alloc_block(&mut blocks, empty_4k);
    let mut s64_hdr = Vec::with_capacity(21);
    s64_hdr.extend_from_slice(b"tree");
    s64_hdr.extend_from_slice(&1u32.to_be_bytes());
    s64_hdr.extend_from_slice(&s64_node_id.to_be_bytes());
    s64_hdr.extend_from_slice(&4096u32.to_be_bytes());
    s64_hdr.extend_from_slice(&0u32.to_be_bytes());
    s64_hdr.push(0);
    let size64_id = bom_alloc_block(&mut blocks, s64_hdr);

    // Allocate key/value/info blocks for every entry, tracking (parent_id, name, val_id, key_id)
    // so Paths B-Tree entries are sorted strictly by (parent_id, name bytes) per Apple BOM spec.
    let mut leaf_sortable: Vec<(u32, String, u32, u32)> = Vec::with_capacity(entries.len());
    for e in entries {
        let mut info = Vec::with_capacity(40);
        let (ftype, fsize, extra_crc, link_target): (u8, u32, Option<u32>, Option<&[u8]>) =
            match &e.kind {
                PkgEntryKind::Dir => (2, 0x60, None, None),
                PkgEntryKind::File(b) => (1, b.len() as u32, Some(bom_crc32_legacy(b)), None),
                PkgEntryKind::Symlink(t) => {
                    (3, t.len() as u32, Some(bom_crc32_legacy(t)), Some(t.as_slice()))
                }
            };
        info.push(ftype);
        info.push(1); // unknown0
        info.extend_from_slice(&0x000fu16.to_be_bytes()); // architecture (x86_64/arm64 universal flag)
        info.extend_from_slice(&(e.mode as u16).to_be_bytes());
        info.extend_from_slice(&0u32.to_be_bytes()); // uid
        info.extend_from_slice(&0u32.to_be_bytes()); // gid
        info.extend_from_slice(&e.mtime.to_be_bytes());
        info.extend_from_slice(&fsize.to_be_bytes());
        info.push(1); // unknown1
        if let Some(crc) = extra_crc {
            info.extend_from_slice(&crc.to_be_bytes());
            if let Some(t) = link_target {
                info.extend_from_slice(&((t.len() + 1) as u32).to_be_bytes());
                info.extend_from_slice(t);
                info.push(0);
            } else {
                info.extend_from_slice(&0u32.to_be_bytes());
                info.extend_from_slice(&0u32.to_be_bytes());
            }
        } else {
            info.extend_from_slice(&0u32.to_be_bytes());
            info.extend_from_slice(&0u32.to_be_bytes());
        }
        let info_id = bom_alloc_block(&mut blocks, info);

        let mut val = Vec::with_capacity(8);
        val.extend_from_slice(&e.id.to_be_bytes());
        val.extend_from_slice(&info_id.to_be_bytes());
        let val_id = bom_alloc_block(&mut blocks, val);

        let mut key = Vec::with_capacity(5 + e.name.len());
        key.extend_from_slice(&e.parent_id.to_be_bytes());
        key.extend_from_slice(e.name.as_bytes());
        key.push(0);
        let key_id = bom_alloc_block(&mut blocks, key);

        leaf_sortable.push((e.parent_id, e.name.clone(), val_id, key_id));
    }

    leaf_sortable.sort_by(|a, b| {
        a.0.cmp(&b.0)
            .then_with(|| a.1.as_bytes().cmp(b.1.as_bytes()))
    });
    let leaf_pairs: Vec<(u32, u32)> = leaf_sortable
        .into_iter()
        .map(|(_, _, vid, kid)| (vid, kid))
        .collect();

    // Build multi-level B+Tree nodes for Paths (4096-byte pages hold up to 510 entries; cap at 450).
    // Note: Apple BOMTree internal nodes (`isLeaf = 0`) store `count = children.len() - 1` separator
    // keys: slots `0..count` store `(child[i].id, child[i].last_key_id)` and slot `count` stores
    // `(child[count].id, 0)` per `/usr/bin/mkbom` & `BOMTree` traversal rules.
    const MAX_PER_NODE: usize = 450;
    let paths_root_id = if leaf_pairs.len() <= MAX_PER_NODE {
        let mut node = vec![0u8; 4096];
        node[0..2].copy_from_slice(&1u16.to_be_bytes()); // isLeaf = 1
        node[2..4].copy_from_slice(&(leaf_pairs.len() as u16).to_be_bytes());
        for (i, (vid, kid)) in leaf_pairs.iter().enumerate() {
            let off = 12 + i * 8;
            node[off..off + 4].copy_from_slice(&vid.to_be_bytes());
            node[off + 4..off + 8].copy_from_slice(&kid.to_be_bytes());
        }
        bom_alloc_block(&mut blocks, node)
    } else {
        // Each item in `level` is `(node_block_id, max_key_block_id_in_subtree)`
        let mut level: Vec<(u32, u32)> = Vec::new();
        let chunks: Vec<&[(u32, u32)]> = leaf_pairs.chunks(MAX_PER_NODE).collect();
        let mut leaf_ids = Vec::with_capacity(chunks.len());
        for _ in 0..chunks.len() {
            leaf_ids.push(bom_alloc_block(&mut blocks, vec![0u8; 4096]));
        }
        for (idx, chunk) in chunks.iter().enumerate() {
            let bid = leaf_ids[idx];
            let node = &mut blocks[(bid - 1) as usize];
            node[0..2].copy_from_slice(&1u16.to_be_bytes());
            node[2..4].copy_from_slice(&(chunk.len() as u16).to_be_bytes());
            let fwd = if idx + 1 < leaf_ids.len() { leaf_ids[idx + 1] } else { 0 };
            let bwd = if idx > 0 { leaf_ids[idx - 1] } else { 0 };
            node[4..8].copy_from_slice(&fwd.to_be_bytes());
            node[8..12].copy_from_slice(&bwd.to_be_bytes());
            for (i, (vid, kid)) in chunk.iter().enumerate() {
                let off = 12 + i * 8;
                node[off..off + 4].copy_from_slice(&vid.to_be_bytes());
                node[off + 4..off + 8].copy_from_slice(&kid.to_be_bytes());
            }
            level.push((bid, chunk[chunk.len() - 1].1));
        }

        while level.len() > 1 {
            let int_chunks: Vec<&[(u32, u32)]> = level.chunks(MAX_PER_NODE).collect();
            let mut node_ids = Vec::with_capacity(int_chunks.len());
            for _ in 0..int_chunks.len() {
                node_ids.push(bom_alloc_block(&mut blocks, vec![0u8; 4096]));
            }
            let mut next_level: Vec<(u32, u32)> = Vec::with_capacity(int_chunks.len());
            for (idx, chunk) in int_chunks.iter().enumerate() {
                let bid = node_ids[idx];
                let node = &mut blocks[(bid - 1) as usize];
                node[0..2].copy_from_slice(&0u16.to_be_bytes()); // internal
                let sep_count = chunk.len() - 1;
                node[2..4].copy_from_slice(&(sep_count as u16).to_be_bytes());
                let fwd = if idx + 1 < node_ids.len() { node_ids[idx + 1] } else { 0 };
                let bwd = if idx > 0 { node_ids[idx - 1] } else { 0 };
                node[4..8].copy_from_slice(&fwd.to_be_bytes());
                node[8..12].copy_from_slice(&bwd.to_be_bytes());
                for (i, (child_id, last_kid)) in chunk.iter().enumerate() {
                    let off = 12 + i * 8;
                    let key_sep = if i < sep_count { *last_kid } else { 0 };
                    node[off..off + 4].copy_from_slice(&child_id.to_be_bytes());
                    node[off + 4..off + 8].copy_from_slice(&key_sep.to_be_bytes());
                }
                next_level.push((bid, chunk[chunk.len() - 1].1));
            }
            level = next_level;
        }
        level[0].0
    };

    // Populate BomInfo (block 1)
    {
        let bi = &mut blocks[(bom_info_id - 1) as usize];
        bi[0..4].copy_from_slice(&1u32.to_be_bytes()); // version
        bi[4..8].copy_from_slice(&(entries.len() as u32).to_be_bytes()); // numberOfPaths
        bi[8..12].copy_from_slice(&1u32.to_be_bytes()); // numberOfInfoEntries
        bi[20..24].copy_from_slice(&(total_file_bytes.min(u32::MAX as u64) as u32).to_be_bytes());
    }
    // Populate Paths header (block 2)
    {
        let ph = &mut blocks[(paths_tree_id - 1) as usize];
        ph[0..4].copy_from_slice(b"tree");
        ph[4..8].copy_from_slice(&1u32.to_be_bytes());
        ph[8..12].copy_from_slice(&paths_root_id.to_be_bytes());
        ph[12..16].copy_from_slice(&4096u32.to_be_bytes());
        ph[16..20].copy_from_slice(&(entries.len() as u32).to_be_bytes());
        ph[20] = 0;
    }

    // Serialize BOMStore: 512-byte header + blocks + Vars + BlockIndex
    let mut out = vec![0u8; 512];
    let mut offsets: Vec<(u32, u32)> = Vec::with_capacity(blocks.len() + 1);
    offsets.push((0, 0)); // block 0 is null sentinel
    for b in &blocks {
        let off = out.len() as u32;
        let len = b.len() as u32;
        out.extend_from_slice(b);
        offsets.push((off, len));
    }

    let vars_off = out.len() as u32;
    let var_entries: [(&str, u32); 5] = [
        ("BomInfo", bom_info_id),
        ("Paths", paths_tree_id),
        ("HLIndex", hl_tree_id),
        ("VIndex", vindex_id),
        ("Size64", size64_id),
    ];
    out.extend_from_slice(&(var_entries.len() as u32).to_be_bytes());
    for (name, bid) in var_entries {
        out.extend_from_slice(&bid.to_be_bytes());
        out.push(name.len() as u8);
        out.extend_from_slice(name.as_bytes());
    }
    let vars_len = (out.len() as u32) - vars_off;

    let idx_off = out.len() as u32;
    out.extend_from_slice(&(offsets.len() as u32).to_be_bytes());
    for (off, len) in offsets {
        out.extend_from_slice(&off.to_be_bytes());
        out.extend_from_slice(&len.to_be_bytes());
    }
    // BOMStorage BlockIndex ends with free-list count (0 = no free blocks); omitting it
    // causes Apple BOMStream/lsbom to hit EOF buffer overflow reading free-list header.
    out.extend_from_slice(&0u32.to_be_bytes());
    let idx_len = (out.len() as u32) - idx_off;

    // Write 32-byte BOMStore header
    out[0..8].copy_from_slice(b"BOMStore");
    out[8..12].copy_from_slice(&1u32.to_be_bytes());
    out[12..16].copy_from_slice(&(blocks.len() as u32).to_be_bytes());
    out[16..20].copy_from_slice(&idx_off.to_be_bytes());
    out[20..24].copy_from_slice(&idx_len.to_be_bytes());
    out[24..28].copy_from_slice(&vars_off.to_be_bytes());
    out[28..32].copy_from_slice(&vars_len.to_be_bytes());
    out
}

fn sha1_hex(data: &[u8]) -> String {
    let mut h = Sha1::new();
    h.update(data);
    let digest = h.finalize();
    digest.iter().map(|b| format!("{b:02x}")).collect()
}

fn build_xar_pkg(
    component_pkg_dir: &str,
    distribution_xml: &[u8],
    bom_bytes: &[u8],
    package_info_xml: &[u8],
    payload_gz: &[u8],
) -> Result<Vec<u8>, String> {
    // Prepare heap: 20-byte TOC SHA-1 checksum at heap offset 0, followed by raw stored blobs
    let leaves = [
        ("Bom", bom_bytes),
        ("PackageInfo", package_info_xml),
        ("Payload", payload_gz),
        ("Distribution", distribution_xml),
    ];
    let mut heap = vec![0u8; 20]; // reserved for TOC SHA-1
    struct BlobMeta {
        offset: usize,
        size: usize,
        hash: String,
    }
    let mut metas = Vec::with_capacity(leaves.len());
    for (_, bytes) in leaves {
        let off = heap.len();
        let hash = sha1_hex(bytes);
        heap.extend_from_slice(bytes);
        metas.push(BlobMeta {
            offset: off,
            size: bytes.len(),
            hash,
        });
    }

    // Build XML TOC
    let mut toc_buf = Vec::new();
    {
        let mut w = EmitterConfig::new()
            .perform_indent(false)
            .create_writer(&mut toc_buf);

        let write_file_leaf = |w: &mut xml::writer::EventWriter<&mut Vec<u8>>,
                               id: &str,
                               name: &str,
                               m: &BlobMeta|
         -> Result<(), String> {
            let off_s = m.offset.to_string();
            let sz_s = m.size.to_string();
            let events: Vec<XmlEvent<'_>> = vec![
                XmlEvent::start_element("file").attr("id", id).into(),
                XmlEvent::start_element("name").into(),
                XmlEvent::characters(name),
                XmlEvent::end_element().into(),
                XmlEvent::start_element("type").into(),
                XmlEvent::characters("file"),
                XmlEvent::end_element().into(),
                XmlEvent::start_element("mode").into(),
                XmlEvent::characters("0644"),
                XmlEvent::end_element().into(),
                XmlEvent::start_element("uid").into(),
                XmlEvent::characters("0"),
                XmlEvent::end_element().into(),
                XmlEvent::start_element("gid").into(),
                XmlEvent::characters("0"),
                XmlEvent::end_element().into(),
                XmlEvent::start_element("user").into(),
                XmlEvent::characters("root"),
                XmlEvent::end_element().into(),
                XmlEvent::start_element("group").into(),
                XmlEvent::characters("wheel"),
                XmlEvent::end_element().into(),
                XmlEvent::start_element("data").into(),
                XmlEvent::start_element("length").into(),
                XmlEvent::characters(&sz_s),
                XmlEvent::end_element().into(),
                XmlEvent::start_element("offset").into(),
                XmlEvent::characters(&off_s),
                XmlEvent::end_element().into(),
                XmlEvent::start_element("size").into(),
                XmlEvent::characters(&sz_s),
                XmlEvent::end_element().into(),
                XmlEvent::start_element("encoding")
                    .attr("style", "application/octet-stream")
                    .into(),
                XmlEvent::end_element().into(),
                XmlEvent::start_element("archived-checksum")
                    .attr("style", "sha1")
                    .into(),
                XmlEvent::characters(&m.hash),
                XmlEvent::end_element().into(),
                XmlEvent::start_element("extracted-checksum")
                    .attr("style", "sha1")
                    .into(),
                XmlEvent::characters(&m.hash),
                XmlEvent::end_element().into(),
                XmlEvent::end_element().into(), // </data>
                XmlEvent::end_element().into(), // </file>
            ];
            for ev in events {
                w.write(ev).map_err(|e| format!("write XAR TOC xml: {e}"))?;
            }
            Ok(())
        };

        let write_ev = |w: &mut xml::writer::EventWriter<&mut Vec<u8>>,
                        ev: XmlEvent<'_>|
         -> Result<(), String> {
            w.write(ev).map_err(|e| format!("write XAR TOC xml: {e}"))
        };
        write_ev(&mut w, XmlEvent::start_element("xar").into())?;
        write_ev(&mut w, XmlEvent::start_element("toc").into())?;

        write_ev(&mut w, XmlEvent::start_element("checksum").attr("style", "sha1").into())?;
        write_ev(&mut w, XmlEvent::start_element("offset").into())?;
        write_ev(&mut w, XmlEvent::characters("0"))?;
        write_ev(&mut w, XmlEvent::end_element().into())?;
        write_ev(&mut w, XmlEvent::start_element("size").into())?;
        write_ev(&mut w, XmlEvent::characters("20"))?;
        write_ev(&mut w, XmlEvent::end_element().into())?;
        write_ev(&mut w, XmlEvent::end_element().into())?;

        // <comp>.pkg directory
        write_ev(&mut w, XmlEvent::start_element("file").attr("id", "1").into())?;
        write_ev(&mut w, XmlEvent::start_element("name").into())?;
        write_ev(&mut w, XmlEvent::characters(component_pkg_dir))?;
        write_ev(&mut w, XmlEvent::end_element().into())?;
        write_ev(&mut w, XmlEvent::start_element("type").into())?;
        write_ev(&mut w, XmlEvent::characters("directory"))?;
        write_ev(&mut w, XmlEvent::end_element().into())?;
        write_ev(&mut w, XmlEvent::start_element("mode").into())?;
        write_ev(&mut w, XmlEvent::characters("0755"))?;
        write_ev(&mut w, XmlEvent::end_element().into())?;
        write_ev(&mut w, XmlEvent::start_element("uid").into())?;
        write_ev(&mut w, XmlEvent::characters("0"))?;
        write_ev(&mut w, XmlEvent::end_element().into())?;
        write_ev(&mut w, XmlEvent::start_element("gid").into())?;
        write_ev(&mut w, XmlEvent::characters("0"))?;
        write_ev(&mut w, XmlEvent::end_element().into())?;
        write_ev(&mut w, XmlEvent::start_element("user").into())?;
        write_ev(&mut w, XmlEvent::characters("root"))?;
        write_ev(&mut w, XmlEvent::end_element().into())?;
        write_ev(&mut w, XmlEvent::start_element("group").into())?;
        write_ev(&mut w, XmlEvent::characters("wheel"))?;
        write_ev(&mut w, XmlEvent::end_element().into())?;
        write_file_leaf(&mut w, "2", "Bom", &metas[0])?;
        write_file_leaf(&mut w, "3", "PackageInfo", &metas[1])?;
        write_file_leaf(&mut w, "4", "Payload", &metas[2])?;
        write_ev(&mut w, XmlEvent::end_element().into())?; // </file id=1>

        write_file_leaf(&mut w, "5", "Distribution", &metas[3])?;

        write_ev(&mut w, XmlEvent::end_element().into())?; // </toc>
        write_ev(&mut w, XmlEvent::end_element().into())?; // </xar>
    }

    let mut zlib = ZlibEncoder::new(Vec::new(), Compression::default());
    zlib.write_all(&toc_buf)
        .map_err(|e| format!("zlib compress XAR TOC: {e}"))?;
    let toc_comp = zlib
        .finish()
        .map_err(|e| format!("finish zlib XAR TOC: {e}"))?;

    let mut toc_hasher = Sha1::new();
    toc_hasher.update(&toc_comp);
    let toc_sha1 = toc_hasher.finalize();
    heap[0..20].copy_from_slice(&toc_sha1);

    let mut out = Vec::with_capacity(28 + toc_comp.len() + heap.len());
    out.extend_from_slice(b"xar!");
    out.extend_from_slice(&28u16.to_be_bytes());
    out.extend_from_slice(&1u16.to_be_bytes());
    out.extend_from_slice(&(toc_comp.len() as u64).to_be_bytes());
    out.extend_from_slice(&(toc_buf.len() as u64).to_be_bytes());
    out.extend_from_slice(&1u32.to_be_bytes()); // SHA-1
    out.extend_from_slice(&toc_comp);
    out.extend_from_slice(&heap);
    Ok(out)
}

fn read_plist_bundle_meta(app_bundle: &Path) -> (String, String, String) {
    let candidates = [
        app_bundle.join("Contents/Info.plist"),
        app_bundle.join("Info.plist"),
    ];
    for c in &candidates {
        if let Ok(bytes) = fs::read(c) {
            if let Ok(plist::Value::Dictionary(dict)) = plist::from_reader(Cursor::new(&bytes)) {
                let bid = dict
                    .get("CFBundleIdentifier")
                    .and_then(|v| v.as_string())
                    .unwrap_or("")
                    .to_string();
                let short_ver = dict
                    .get("CFBundleShortVersionString")
                    .and_then(|v| v.as_string())
                    .unwrap_or("")
                    .to_string();
                let build_ver = dict
                    .get("CFBundleVersion")
                    .and_then(|v| v.as_string())
                    .unwrap_or("1")
                    .to_string();
                return (bid, short_ver, build_ver);
            }
        }
    }
    (String::new(), String::new(), "1".to_string())
}

#[no_mangle]
pub extern "C" fn xtool_pack_pkg(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    crate::ffi_guard(out_len, || {
        let bytes = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let spec: PackPkgSpec = match serde_json::from_slice(bytes) {
            Ok(s) => s,
            Err(e) => return return_err(&format!("invalid pack_pkg JSON: {e}"), out_len),
        };
        match pack_pkg_impl(&spec) {
            Ok(resp) => return_json(&resp, out_len),
            Err(e) => return return_err(&e, out_len),
        }
    })
}

fn xml_escape_attr(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('"', "&quot;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

fn pack_pkg_impl(spec: &PackPkgSpec) -> Result<PackPkgResp, String> {
    let app_bundle = Path::new(spec.app_bundle_path.trim());
    if !app_bundle.is_dir() {
        return Err(format!(
            "pack_pkg app_bundle_path does not exist: '{}'",
            app_bundle.display()
        ));
    }
    let out_str = spec.output.trim();
    if out_str.is_empty() {
        return Err("pack_pkg output path must not be empty".to_string());
    }
    let out_path = Path::new(out_str);
    if let Some(parent) = out_path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("create dir '{}': {e}", parent.display()))?;
        }
    }

    let (plist_bid, plist_ver, plist_build) = read_plist_bundle_meta(app_bundle);
    let app_basename = app_bundle
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("App.app");
    let stem = app_basename.strip_suffix(".app").unwrap_or(app_basename);
    let bundle_id = spec
        .bundle_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| {
            if !plist_bid.is_empty() {
                plist_bid
            } else {
                format!("com.opraying.{}", stem.to_lowercase().replace(' ', "-"))
            }
        });
    let version = spec
        .version
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| {
            if !plist_ver.is_empty() {
                plist_ver
            } else {
                "0.1.0".to_string()
            }
        });
    let install_loc = if spec.install_location.trim().is_empty() {
        "/Applications"
    } else {
        spec.install_location.trim()
    };

    let (entries, num_files, install_bytes) = collect_pkg_entries(app_bundle)?;
    let payload_gz = build_cpio_gz_payload(&entries)?;
    let bom_bytes = build_bom(&entries, install_bytes);
    let install_kbytes = (install_bytes + 1023) / 1024;
    let comp_pkg_dir = format!("{bundle_id}.pkg");

    let e_bid = xml_escape_attr(&bundle_id);
    let e_ver = xml_escape_attr(&version);
    let e_build = xml_escape_attr(&plist_build);
    let e_app = xml_escape_attr(app_basename);
    let e_loc = xml_escape_attr(install_loc);
    let e_comp = xml_escape_attr(&comp_pkg_dir);

    let package_info = format!(
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n\
<pkg-info overwrite-permissions=\"true\" relocatable=\"false\" identifier=\"{e_bid}\" postinstall-action=\"none\" version=\"{e_ver}\" format-version=\"2\" install-location=\"{e_loc}\" auth=\"root\" preserve-xattr=\"true\">\n\
    <payload numberOfFiles=\"{num_files}\" installKBytes=\"{install_kbytes}\"/>\n\
    <bundle path=\"./{e_app}\" id=\"{e_bid}\" CFBundleShortVersionString=\"{e_ver}\" CFBundleVersion=\"{e_build}\"/>\n\
    <bundle-version>\n\
        <bundle id=\"{e_bid}\"/>\n\
    </bundle-version>\n\
    <upgrade-bundle>\n\
        <bundle id=\"{e_bid}\"/>\n\
    </upgrade-bundle>\n\
    <update-bundle/>\n\
    <atomic-update-bundle/>\n\
    <strict-identifier>\n\
        <bundle id=\"{e_bid}\"/>\n\
    </strict-identifier>\n\
    <relocate/>\n\
</pkg-info>\n"
    );

    let distribution = format!(
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n\
<installer-gui-script minSpecVersion=\"1\">\n\
    <pkg-ref id=\"{e_bid}\">\n\
        <bundle-version>\n\
            <bundle CFBundleShortVersionString=\"{e_ver}\" CFBundleVersion=\"{e_build}\" id=\"{e_bid}\" path=\"{e_app}\"/>\n\
        </bundle-version>\n\
    </pkg-ref>\n\
    <product id=\"{e_bid}\" version=\"{e_ver}\"/>\n\
    <options customize=\"never\" require-scripts=\"false\" hostArchitectures=\"x86_64,arm64\"/>\n\
    <choices-outline>\n\
        <line choice=\"default\">\n\
            <line choice=\"{e_bid}\"/>\n\
        </line>\n\
    </choices-outline>\n\
    <choice id=\"default\" versStr=\"{e_ver}\"/>\n\
    <choice id=\"{e_bid}\" visible=\"false\" customLocation=\"{e_loc}\">\n\
        <pkg-ref id=\"{e_bid}\"/>\n\
    </choice>\n\
    <pkg-ref id=\"{e_bid}\" version=\"{e_ver}\" onConclusion=\"none\" installKBytes=\"{install_kbytes}\" updateKBytes=\"0\">#{e_comp}</pkg-ref>\n\
</installer-gui-script>\n"
    );

    let raw_pkg = build_xar_pkg(
        &comp_pkg_dir,
        distribution.as_bytes(),
        &bom_bytes,
        package_info.as_bytes(),
        &payload_gz,
    )?;

    let mut tmp_unsigned = TempPathGuard::file(
        out_path.with_extension(format!("pkg.unsigned.{}.tmp", next_tmp_suffix())),
    );
    fs::write(tmp_unsigned.path(), &raw_pkg)
        .map_err(|e| format!("write '{}': {e}", tmp_unsigned.path().display()))?;

    let mut signed = false;
    let has_p12 = spec
        .p12_path
        .as_deref()
        .map(|s| !s.trim().is_empty())
        .unwrap_or(false);
    let has_pem = spec
        .cert_pem_path
        .as_deref()
        .map(|s| !s.trim().is_empty())
        .unwrap_or(false)
        && spec
            .key_pem_path
            .as_deref()
            .map(|s| !s.trim().is_empty())
            .unwrap_or(false);

    if has_p12 || has_pem {
        let owned_key: InMemoryPrivateKey;
        let mut settings = SigningSettings::default();
        if has_p12 {
            let p12p = spec.p12_path.as_deref().unwrap().trim();
            let p12_bytes = fs::read(p12p).map_err(|e| format!("read p12 '{p12p}': {e}"))?;
            let pass = spec.p12_password.as_deref().unwrap_or("");
            let (cert, key) =
                parse_pfx_data(&p12_bytes, pass).map_err(|e| format!("parse p12 '{p12p}': {e}"))?;
            owned_key = key;
            settings.set_signing_key(&owned_key, cert);
        } else {
            let certp = spec.cert_pem_path.as_deref().unwrap().trim();
            let keyp = spec.key_pem_path.as_deref().unwrap().trim();
            let (certs, key) = load_pem_identity(certp, keyp)?;
            owned_key = key;
            let mut it = certs.into_iter();
            let primary = it.next().ok_or_else(|| "missing leaf certificate".to_string())?;
            settings.set_signing_key(&owned_key, primary);
            for extra in it {
                settings.chain_certificate(extra);
            }
        }
        settings.chain_apple_certificates();
        let _ = settings.set_time_stamp_url("http://timestamp.apple.com/ts01");
        let mut tmp_signed = TempPathGuard::file(
            out_path.with_extension(format!("pkg.signed.{}.tmp", next_tmp_suffix())),
        );
        let signer = UnifiedSigner::new(settings);
        signer
            .sign_path(tmp_unsigned.path(), tmp_signed.path())
            .map_err(|e| format!("UnifiedSigner sign .pkg failed: {e}"))?;
        let _ = fs::remove_file(out_path);
        fs::rename(tmp_signed.path(), out_path)
            .map_err(|e| format!("rename signed pkg to '{out_str}': {e}"))?;
        tmp_signed.disarm();
        signed = true;
    } else {
        let _ = fs::remove_file(out_path);
        fs::rename(tmp_unsigned.path(), out_path)
            .map_err(|e| format!("rename pkg to '{out_str}': {e}"))?;
        tmp_unsigned.disarm();
    }

    Ok(PackPkgResp {
        ok: true,
        path: out_str.to_string(),
        signed,
        bundle_id,
        version,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::process::Command;

    #[test]
    fn lipo_dmg_pkg_pure_rust_end_to_end() {
        let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .join("scratchpad")
            .join("rust_unit_apple_pack");
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();

        // 1. Test universal lipo round-trip (arm64 + x86_64)
        let arm64 = crate::apple_sign::tests::build_minimal_macho_arch(0x0100_000c, 0);
        let x64 = crate::apple_sign::tests::build_minimal_macho_arch(0x0100_0007, 3);
        let arm_p = dir.join("bin_arm64");
        let x64_p = dir.join("bin_x64");
        let fat_p = dir.join("bin_universal");
        fs::write(&arm_p, &arm64).unwrap();
        fs::write(&x64_p, &x64).unwrap();
        let lipo_resp = macho_lipo_impl(&LipoSpec {
            mode: "create".to_string(),
            inputs: vec![
                arm_p.to_string_lossy().into_owned(),
                x64_p.to_string_lossy().into_owned(),
            ],
            output: Some(fat_p.to_string_lossy().into_owned()),
        })
        .unwrap();
        assert_eq!(lipo_resp.arches, vec!["arm64".to_string(), "x86_64".to_string()]);
        let archs_resp = macho_lipo_impl(&LipoSpec {
            mode: "archs".to_string(),
            inputs: vec![fat_p.to_string_lossy().into_owned()],
            output: None,
        })
        .unwrap();
        assert_eq!(archs_resp.arches, vec!["arm64".to_string(), "x86_64".to_string()]);

        // 2. Test .app -> .dmg & .pkg
        let app_dir = dir.join("Demo.app");
        fs::create_dir_all(app_dir.join("Contents/MacOS")).unwrap();
        fs::write(
            app_dir.join("Contents/Info.plist"),
            r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.opraying.rustpacktest</string>
<key>CFBundleExecutable</key><string>demo</string>
<key>CFBundleShortVersionString</key><string>1.2.3</string>
<key>CFBundleVersion</key><string>7</string>
</dict></plist>"#,
        )
        .unwrap();
        fs::write(app_dir.join("Contents/MacOS/demo"), fs::read(&fat_p).unwrap()).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(
                app_dir.join("Contents/MacOS/demo"),
                fs::Permissions::from_mode(0o755),
            );
        }

        let dmg_p = dir.join("Demo.dmg");
        let dmg_resp = pack_dmg_impl(&PackDmgSpec {
            source_dir: app_dir.to_string_lossy().into_owned(),
            output: dmg_p.to_string_lossy().into_owned(),
            volume_name: "Demo".to_string(),
        })
        .unwrap();
        assert!(dmg_resp.ok && dmg_p.is_file());

        let pkg_p = dir.join("Demo.pkg");
        let pkg_resp = pack_pkg_impl(&PackPkgSpec {
            app_bundle_path: app_dir.to_string_lossy().into_owned(),
            output: pkg_p.to_string_lossy().into_owned(),
            install_location: "/Applications".to_string(),
            bundle_id: None,
            version: None,
            p12_path: None,
            p12_password: None,
            cert_pem_path: None,
            key_pem_path: None,
        })
        .unwrap();
        assert!(pkg_resp.ok && !pkg_resp.signed && pkg_p.is_file());
        assert_eq!(pkg_resp.bundle_id, "dev.opraying.rustpacktest");
        assert_eq!(pkg_resp.version, "1.2.3");

        #[cfg(target_os = "macos")]
        {
            let hv = Command::new("/usr/bin/hdiutil")
                .args(["verify", dmg_p.to_str().unwrap()])
                .output()
                .unwrap();
            assert!(
                hv.status.success(),
                "hdiutil verify failed: {}",
                String::from_utf8_lossy(&hv.stderr)
            );

            // Verify mounted volume root actually contains Demo.app/Contents/MacOS/demo (not bare Contents/)
            let mnt_dir = dir.join("dmg-mount");
            fs::create_dir_all(&mnt_dir).unwrap();
            struct MountGuard(PathBuf);
            impl Drop for MountGuard {
                fn drop(&mut self) {
                    let _ = Command::new("/usr/bin/hdiutil")
                        .args(["detach", self.0.to_str().unwrap(), "-force"])
                        .output();
                }
            }
            let ha = Command::new("/usr/bin/hdiutil")
                .args([
                    "attach",
                    "-readonly",
                    "-nobrowse",
                    "-mountpoint",
                    mnt_dir.to_str().unwrap(),
                    dmg_p.to_str().unwrap(),
                ])
                .output()
                .unwrap();
            assert!(
                ha.status.success(),
                "hdiutil attach failed: {}",
                String::from_utf8_lossy(&ha.stderr)
            );
            let _mg = MountGuard(mnt_dir.clone());
            assert!(
                mnt_dir.join("Demo.app/Contents/MacOS/demo").is_file(),
                "mounted DMG missing Demo.app/Contents/MacOS/demo"
            );
            assert!(
                !mnt_dir.join("Contents").exists(),
                "mounted DMG must wrap Demo.app instead of exposing bare Contents/"
            );
            drop(_mg);

            let exp_dir = dir.join("pkg-expanded");
            let pe = Command::new("/usr/sbin/pkgutil")
                .args([
                    "--expand-full",
                    pkg_p.to_str().unwrap(),
                    exp_dir.to_str().unwrap(),
                ])
                .output()
                .unwrap();
            assert!(
                pe.status.success(),
                "pkgutil --expand-full failed: {}",
                String::from_utf8_lossy(&pe.stderr)
            );
            assert!(exp_dir
                .join("dev.opraying.rustpacktest.pkg/Payload/Demo.app/Contents/MacOS/demo")
                .is_file());
            let pkg_bom = exp_dir.join("dev.opraying.rustpacktest.pkg/Bom");
            assert!(pkg_bom.is_file());
            let ls_pkg = Command::new("/usr/bin/lsbom")
                .arg(pkg_bom.to_str().unwrap())
                .output()
                .unwrap();
            assert!(
                ls_pkg.status.success(),
                "lsbom failed on Demo.pkg Bom: {}",
                String::from_utf8_lossy(&ls_pkg.stderr)
            );
            assert!(String::from_utf8_lossy(&ls_pkg.stdout).contains("./Demo.app/Contents/MacOS/demo"));
        }

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn pack_dmg_rejects_symlinks_and_bom_sorts_multi_level_tree() {
        let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .join("scratchpad")
            .join("rust_unit_apple_pack_p1");
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();

        #[cfg(unix)]
        {
            let sym_app = dir.join("Sym.app");
            fs::create_dir_all(sym_app.join("Contents")).unwrap();
            std::os::unix::fs::symlink("Missing", sym_app.join("Contents/Link")).unwrap();
            let err = pack_dmg_impl(&PackDmgSpec {
                source_dir: sym_app.to_string_lossy().into_owned(),
                output: dir.join("Sym.dmg").to_string_lossy().into_owned(),
                volume_name: "Sym".to_string(),
            })
            .unwrap_err();
            assert!(err.contains("symlink") && err.contains("pkg"));
        }

        // Build >500 BOM entries in reverse alphabetical order and ensure multi-level B-Tree works with lsbom
        let mut entries = vec![
            PkgEntry {
                id: 1,
                parent_id: 0,
                name: ".".to_string(),
                cpio_path: ".".to_string(),
                mode: 0o040755,
                mtime: 0,
                kind: PkgEntryKind::Dir,
            },
            PkgEntry {
                id: 2,
                parent_id: 1,
                name: "sub".to_string(),
                cpio_path: "./sub".to_string(),
                mode: 0o040755,
                mtime: 0,
                kind: PkgEntryKind::Dir,
            },
        ];
        for idx in (0..620u32).rev() {
            entries.push(PkgEntry {
                id: idx + 3,
                parent_id: if idx < 300 { 1 } else { 2 },
                name: format!("file_{idx:04}.txt"),
                cpio_path: if idx < 300 {
                    format!("./file_{idx:04}.txt")
                } else {
                    format!("./sub/file_{idx:04}.txt")
                },
                mode: 0o100644,
                mtime: 0,
                kind: PkgEntryKind::File(vec![1, 2, 3]),
            });
        }
        let bom = build_bom(&entries, 1860);
        assert!(bom.starts_with(b"BOMStore"));

        #[cfg(target_os = "macos")]
        {
            let bom_p = dir.join("multi.bom");
            fs::write(&bom_p, &bom).unwrap();
            let ls = Command::new("/usr/bin/lsbom")
                .arg(bom_p.to_str().unwrap())
                .output()
                .unwrap();
            assert!(
                ls.status.success(),
                "lsbom failed on multi-level BOM: {}",
                String::from_utf8_lossy(&ls.stderr)
            );
            let lines = String::from_utf8_lossy(&ls.stdout).lines().count();
            assert!(
                lines >= 622,
                "lsbom expected >= 622 lines on multi-level BOM, got {lines}"
            );
        }

        let _ = fs::remove_dir_all(&dir);
    }
}
