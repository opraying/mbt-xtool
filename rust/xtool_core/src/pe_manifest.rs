use std::cmp::Ordering;
use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::{return_err, return_json, slice_from_raw};

#[derive(Deserialize)]
struct PeEmbedManifestSpec {
    exe_path: String,
    manifest_xml: String,
}

#[derive(Serialize)]
struct PeEmbedManifestResp {
    ok: bool,
    exe_path: String,
    rsrc_rva: u32,
    manifest_len: usize,
    signature_stripped: bool,
}

#[no_mangle]
pub extern "C" fn xtool_pe_embed_manifest(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    crate::ffi_guard(out_len, || {
        let bytes = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let spec: PeEmbedManifestSpec = match serde_json::from_slice(bytes) {
            Ok(s) => s,
            Err(e) => return return_err(&format!("invalid pe_embed_manifest JSON: {e}"), out_len),
        };
        match pe_embed_manifest_impl(&spec) {
            Ok(resp) => return_json(&resp, out_len),
            Err(e) => return_err(&e, out_len),
        }
    })
}

fn read_u16_le(b: &[u8], off: usize) -> u16 {
    u16::from_le_bytes([b[off], b[off + 1]])
}

fn read_u32_le(b: &[u8], off: usize) -> u32 {
    u32::from_le_bytes([b[off], b[off + 1], b[off + 2], b[off + 3]])
}

fn write_u16_le(b: &mut [u8], off: usize, v: u16) {
    b[off..off + 2].copy_from_slice(&v.to_le_bytes());
}

fn write_u32_le(b: &mut [u8], off: usize, v: u32) {
    b[off..off + 4].copy_from_slice(&v.to_le_bytes());
}

fn align_up(v: usize, align: usize) -> usize {
    if align <= 1 {
        return v;
    }
    ((v + align - 1) / align) * align
}

#[derive(Clone, Debug)]
struct PeSection {
    hdr_off: usize,
    vsize: usize,
    va: usize,
    raw_size: usize,
    raw_ptr: usize,
}

fn rva_to_file_offset(sections: &[PeSection], rva: usize) -> Option<usize> {
    for s in sections {
        let span = s.vsize.max(s.raw_size);
        if rva >= s.va && rva < s.va.saturating_add(span) {
            let delta = rva - s.va;
            if delta < s.raw_size {
                return Some(s.raw_ptr + delta);
            }
        }
    }
    None
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum ResKey {
    Name(Vec<u16>),
    Id(u32),
}

impl Ord for ResKey {
    fn cmp(&self, other: &Self) -> Ordering {
        match (self, other) {
            (ResKey::Name(a), ResKey::Name(b)) => a.cmp(b),
            (ResKey::Name(_), ResKey::Id(_)) => Ordering::Less,
            (ResKey::Id(_), ResKey::Name(_)) => Ordering::Greater,
            (ResKey::Id(a), ResKey::Id(b)) => a.cmp(b),
        }
    }
}

impl PartialOrd for ResKey {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

#[derive(Clone, Debug)]
enum ResNode {
    Dir(BTreeMap<ResKey, ResNode>),
    Data {
        bytes: Vec<u8>,
        code_page: u32,
        reserved: u32,
    },
}

fn parse_rsrc_string_u(rsrc_bytes: &[u8], off: usize) -> Result<Vec<u16>, String> {
    if off + 2 > rsrc_bytes.len() {
        return Err("truncated PE .rsrc directory string length".to_string());
    }
    let ch_len = read_u16_le(rsrc_bytes, off) as usize;
    let end = off + 2 + ch_len * 2;
    if end > rsrc_bytes.len() {
        return Err("truncated PE .rsrc directory string payload".to_string());
    }
    let mut u16s = Vec::with_capacity(ch_len);
    for i in 0..ch_len {
        u16s.push(read_u16_le(rsrc_bytes, off + 2 + i * 2));
    }
    Ok(u16s)
}

fn parse_rsrc_node(
    pe_bytes: &[u8],
    sections: &[PeSection],
    rsrc_bytes: &[u8],
    dir_off: usize,
    depth: usize,
) -> Result<BTreeMap<ResKey, ResNode>, String> {
    if depth > 8 {
        return Err("PE .rsrc directory recursion exceeds depth limit".to_string());
    }
    if dir_off + 16 > rsrc_bytes.len() {
        return Err("truncated PE .rsrc directory table".to_string());
    }
    let num_named = read_u16_le(rsrc_bytes, dir_off + 12) as usize;
    let num_id = read_u16_le(rsrc_bytes, dir_off + 14) as usize;
    let total = num_named + num_id;
    let entries_off = dir_off + 16;
    if entries_off + total * 8 > rsrc_bytes.len() {
        return Err("truncated PE .rsrc directory entries".to_string());
    }

    let mut map = BTreeMap::new();
    for i in 0..total {
        let eoff = entries_off + i * 8;
        let name_or_id = read_u32_le(rsrc_bytes, eoff);
        let offset_to_data = read_u32_le(rsrc_bytes, eoff + 4);

        let key = if (name_or_id & 0x8000_0000) != 0 {
            let str_off = (name_or_id & 0x7FFF_FFFF) as usize;
            ResKey::Name(parse_rsrc_string_u(rsrc_bytes, str_off)?)
        } else {
            ResKey::Id(name_or_id)
        };

        let child = if (offset_to_data & 0x8000_0000) != 0 {
            let sub_off = (offset_to_data & 0x7FFF_FFFF) as usize;
            ResNode::Dir(parse_rsrc_node(
                pe_bytes,
                sections,
                rsrc_bytes,
                sub_off,
                depth + 1,
            )?)
        } else {
            let data_entry_off = offset_to_data as usize;
            if data_entry_off + 16 > rsrc_bytes.len() {
                return Err("truncated PE .rsrc IMAGE_RESOURCE_DATA_ENTRY".to_string());
            }
            let data_rva = read_u32_le(rsrc_bytes, data_entry_off) as usize;
            let size = read_u32_le(rsrc_bytes, data_entry_off + 4) as usize;
            let code_page = read_u32_le(rsrc_bytes, data_entry_off + 8);
            let reserved = read_u32_le(rsrc_bytes, data_entry_off + 12);
            let file_off = rva_to_file_offset(sections, data_rva).ok_or_else(|| {
                format!("PE .rsrc data RVA 0x{data_rva:x} does not map to any section")
            })?;
            if file_off.saturating_add(size) > pe_bytes.len() {
                return Err("truncated PE .rsrc resource data bytes".to_string());
            }
            ResNode::Data {
                bytes: pe_bytes[file_off..file_off + size].to_vec(),
                code_page,
                reserved,
            }
        };
        map.insert(key, child);
    }
    Ok(map)
}

fn measure_rsrc_layout(
    dir: &BTreeMap<ResKey, ResNode>,
    dir_bytes: &mut usize,
    name_bytes: &mut usize,
    data_entry_bytes: &mut usize,
    payload_bytes: &mut usize,
) {
    *dir_bytes += 16 + dir.len() * 8;
    for (k, v) in dir {
        if let ResKey::Name(u16s) = k {
            *name_bytes = align_up(*name_bytes, 2) + 2 + u16s.len() * 2;
        }
        match v {
            ResNode::Dir(sub) => {
                measure_rsrc_layout(sub, dir_bytes, name_bytes, data_entry_bytes, payload_bytes);
            }
            ResNode::Data { bytes, .. } => {
                *data_entry_bytes += 16;
                *payload_bytes = align_up(*payload_bytes, 4) + bytes.len();
            }
        }
    }
}

struct RsrcWriteCursor {
    dir_cursor: usize,
    name_cursor: usize,
    data_entry_cursor: usize,
    payload_cursor: usize,
    rsrc_rva: u32,
}

fn write_rsrc_dir(
    buf: &mut [u8],
    dir: &BTreeMap<ResKey, ResNode>,
    cur: &mut RsrcWriteCursor,
) -> usize {
    let dir_off = cur.dir_cursor;
    let num_named = dir
        .keys()
        .filter(|k| matches!(k, ResKey::Name(_)))
        .count() as u16;
    let num_id = dir
        .keys()
        .filter(|k| matches!(k, ResKey::Id(_)))
        .count() as u16;
    cur.dir_cursor += 16 + dir.len() * 8;

    write_u32_le(buf, dir_off, 0); // Characteristics
    write_u32_le(buf, dir_off + 4, 0); // TimeDateStamp
    write_u16_le(buf, dir_off + 8, 0); // MajorVersion
    write_u16_le(buf, dir_off + 10, 0); // MinorVersion
    write_u16_le(buf, dir_off + 12, num_named);
    write_u16_le(buf, dir_off + 14, num_id);

    for (idx, (k, v)) in dir.iter().enumerate() {
        let eoff = dir_off + 16 + idx * 8;
        let name_or_id = match k {
            ResKey::Name(u16s) => {
                let soff = align_up(cur.name_cursor, 2);
                write_u16_le(buf, soff, u16s.len() as u16);
                for (j, &ch) in u16s.iter().enumerate() {
                    write_u16_le(buf, soff + 2 + j * 2, ch);
                }
                cur.name_cursor = soff + 2 + u16s.len() * 2;
                0x8000_0000 | (soff as u32)
            }
            ResKey::Id(id) => *id,
        };
        let offset_to_data = match v {
            ResNode::Dir(sub) => {
                let sub_off = write_rsrc_dir(buf, sub, cur);
                0x8000_0000 | (sub_off as u32)
            }
            ResNode::Data {
                bytes,
                code_page,
                reserved,
            } => {
                let entry_off = cur.data_entry_cursor;
                cur.data_entry_cursor += 16;
                let data_off = align_up(cur.payload_cursor, 4);
                buf[data_off..data_off + bytes.len()].copy_from_slice(bytes);
                cur.payload_cursor = data_off + bytes.len();

                write_u32_le(buf, entry_off, cur.rsrc_rva + data_off as u32);
                write_u32_le(buf, entry_off + 4, bytes.len() as u32);
                write_u32_le(buf, entry_off + 8, *code_page);
                write_u32_le(buf, entry_off + 12, *reserved);
                entry_off as u32
            }
        };
        write_u32_le(buf, eoff, name_or_id);
        write_u32_le(buf, eoff + 4, offset_to_data);
    }

    dir_off
}

fn serialize_rsrc_tree(rsrc_rva: u32, root: &BTreeMap<ResKey, ResNode>) -> Vec<u8> {
    let mut dir_bytes = 0usize;
    let mut name_bytes = 0usize;
    let mut data_entry_bytes = 0usize;
    let mut payload_bytes = 0usize;
    measure_rsrc_layout(
        root,
        &mut dir_bytes,
        &mut name_bytes,
        &mut data_entry_bytes,
        &mut payload_bytes,
    );
    let names_start = dir_bytes;
    let data_entries_start = align_up(names_start + name_bytes, 4);
    let payloads_start = align_up(data_entries_start + data_entry_bytes, 4);
    let total_size = payloads_start + payload_bytes;
    let mut out = vec![0u8; total_size];
    let mut cur = RsrcWriteCursor {
        dir_cursor: 0,
        name_cursor: names_start,
        data_entry_cursor: data_entries_start,
        payload_cursor: payloads_start,
        rsrc_rva,
    };
    write_rsrc_dir(&mut out, root, &mut cur);
    out
}

fn compute_pe_checksum(pe: &[u8], checksum_off: usize) -> u32 {
    let mut sum: u64 = 0;
    let mut i = 0usize;
    while i + 1 < pe.len() {
        if i == checksum_off || i == checksum_off + 2 {
            i += 2;
            continue;
        }
        let word = u16::from_le_bytes([pe[i], pe[i + 1]]) as u64;
        sum += word;
        sum = (sum & 0xFFFF) + (sum >> 16);
        i += 2;
    }
    if i < pe.len() {
        sum += pe[i] as u64;
        sum = (sum & 0xFFFF) + (sum >> 16);
    }
    sum = (sum & 0xFFFF) + (sum >> 16);
    sum = (sum & 0xFFFF) + (sum >> 16);
    ((sum as u32).wrapping_add(pe.len() as u32)) as u32
}

#[cfg(test)]
pub(crate) fn embed_manifest_bytes(pe_bytes: &[u8], manifest_xml: &str) -> Result<(Vec<u8>, u32), String> {
    let (patched, rva, _) = embed_manifest_bytes_detailed(pe_bytes, manifest_xml)?;
    Ok((patched, rva))
}

pub(crate) fn embed_manifest_bytes_detailed(
    pe_bytes: &[u8],
    manifest_xml: &str,
) -> Result<(Vec<u8>, u32, bool), String> {
    if pe_bytes.len() < 64 || &pe_bytes[0..2] != b"MZ" {
        return Err("invalid PE file: missing MZ DOS header".to_string());
    }
    let e_lfanew = read_u32_le(pe_bytes, 60) as usize;
    if e_lfanew + 24 > pe_bytes.len() || &pe_bytes[e_lfanew..e_lfanew + 4] != b"PE\0\0" {
        return Err("invalid PE file: missing PE\\0\\0 signature".to_string());
    }

    let coff_off = e_lfanew + 4;
    let num_sections = read_u16_le(pe_bytes, coff_off + 2) as usize;
    let ptr_symtab = read_u32_le(pe_bytes, coff_off + 8);
    let num_symbols = read_u32_le(pe_bytes, coff_off + 12);
    let opt_size = read_u16_le(pe_bytes, coff_off + 16) as usize;
    let opt_off = coff_off + 20;
    if opt_off + opt_size > pe_bytes.len() || opt_size < 96 {
        return Err("invalid PE file: truncated OptionalHeader".to_string());
    }

    let magic = read_u16_le(pe_bytes, opt_off);
    let data_dir_off = match magic {
        0x010b => opt_off + 96,  // PE32
        0x020b => opt_off + 112, // PE32+
        other => return Err(format!("unsupported PE OptionalHeader magic 0x{other:x}")),
    };
    let num_rva_off = data_dir_off - 4;
    let num_rvas = read_u32_le(pe_bytes, num_rva_off) as usize;
    if num_rvas <= 2 || data_dir_off + 24 > opt_off + opt_size {
        return Err("PE OptionalHeader missing Resource DataDirectory[2]".to_string());
    }

    let section_alignment = read_u32_le(pe_bytes, opt_off + 32) as usize;
    let file_alignment = read_u32_le(pe_bytes, opt_off + 36) as usize;
    if section_alignment == 0
        || !section_alignment.is_power_of_two()
        || file_alignment == 0
        || !file_alignment.is_power_of_two()
    {
        return Err(format!(
            "invalid PE alignment values: SectionAlignment=0x{section_alignment:x}, FileAlignment=0x{file_alignment:x}"
        ));
    }
    let size_of_headers = read_u32_le(pe_bytes, opt_off + 60) as usize;
    let sec_table_off = opt_off + opt_size;
    if sec_table_off + num_sections * 40 > pe_bytes.len() {
        return Err("invalid PE file: truncated SectionTable".to_string());
    }

    let mut sections = Vec::with_capacity(num_sections);
    let mut max_va_end = size_of_headers;
    let mut max_raw_end = size_of_headers;
    for i in 0..num_sections {
        let sh = sec_table_off + i * 40;
        let vsize = read_u32_le(pe_bytes, sh + 8) as usize;
        let va = read_u32_le(pe_bytes, sh + 12) as usize;
        let raw_size = read_u32_le(pe_bytes, sh + 16) as usize;
        let raw_ptr = read_u32_le(pe_bytes, sh + 20) as usize;
        max_va_end = max_va_end.max(va + vsize.max(raw_size));
        max_raw_end = max_raw_end.max(raw_ptr + raw_size);
        sections.push(PeSection {
            hdr_off: sh,
            vsize,
            va,
            raw_size,
            raw_ptr,
        });
    }

    let mut working = pe_bytes.to_vec();
    let mut signature_stripped = false;

    // Strip Authenticode DataDirectory[4] (Certificate Table uses file offset, not RVA)
    if num_rvas > 4 && data_dir_off + 40 <= opt_off + opt_size {
        let cert_off = read_u32_le(&working, data_dir_off + 32) as usize;
        let cert_size = read_u32_le(&working, data_dir_off + 36) as usize;
        if cert_off != 0 || cert_size != 0 {
            signature_stripped = true;
            write_u32_le(&mut working, data_dir_off + 32, 0);
            write_u32_le(&mut working, data_dir_off + 36, 0);
            if cert_off >= max_raw_end && cert_off <= working.len() {
                working.truncate(cert_off);
            }
        }
    }

    // Handle trailing bytes past max_raw_end: reject real overlays (e.g. HOLTHBC1 trailer),
    // but strip unmapped COFF symbol tables emitted by zig cc/MinGW before appending sections.
    if working.len() > max_raw_end {
        if ptr_symtab == 0 && num_symbols == 0 {
            return Err(
                "PE binary contains trailing overlay data after sections (e.g. HOLTHBC1 trailer); embed RT_MANIFEST before appending overlay".to_string(),
            );
        }
        working.truncate(max_raw_end);
        write_u32_le(&mut working, coff_off + 8, 0);
        write_u32_le(&mut working, coff_off + 12, 0);
    }

    // Parse existing .rsrc tree (if present) and merge (RT_MANIFEST=24, ID=1, Lang=0x0409)
    let rsrc_dir_rva = read_u32_le(&working, data_dir_off + 16) as usize;
    let rsrc_dir_size = read_u32_le(&working, data_dir_off + 20) as usize;
    let mut existing_rsrc_sec_idx: Option<usize> = None;
    let mut tree: BTreeMap<ResKey, ResNode> = if rsrc_dir_rva != 0 && rsrc_dir_size > 0 {
        for (i, s) in sections.iter().enumerate() {
            let span = s.vsize.max(s.raw_size);
            if rsrc_dir_rva >= s.va && rsrc_dir_rva < s.va.saturating_add(span) {
                existing_rsrc_sec_idx = Some(i);
                break;
            }
        }
        let rsrc_file_off = rva_to_file_offset(&sections, rsrc_dir_rva).ok_or_else(|| {
            format!("existing .rsrc RVA 0x{rsrc_dir_rva:x} does not map into any PE section")
        })?;
        let rsrc_end = rsrc_file_off.saturating_add(rsrc_dir_size);
        if rsrc_end > working.len() {
            return Err("existing PE .rsrc section is truncated".to_string());
        }
        let rsrc_slice = &working[rsrc_file_off..rsrc_end];
        parse_rsrc_node(&working, &sections, rsrc_slice, 0, 0)?
    } else {
        BTreeMap::new()
    };

    // Merge Type=24 (RT_MANIFEST) -> ID=1 -> Lang=0x0409
    let mut id1_langs = BTreeMap::new();
    id1_langs.insert(
        ResKey::Id(0x0409),
        ResNode::Data {
            bytes: manifest_xml.as_bytes().to_vec(),
            code_page: 65001,
            reserved: 0,
        },
    );
    match tree.get_mut(&ResKey::Id(24)) {
        Some(ResNode::Dir(type24)) => {
            type24.insert(ResKey::Id(1), ResNode::Dir(id1_langs));
        }
        _ => {
            let mut type24 = BTreeMap::new();
            type24.insert(ResKey::Id(1), ResNode::Dir(id1_langs));
            tree.insert(ResKey::Id(24), ResNode::Dir(type24));
        }
    }

    // Decide whether we can overwrite the last section in-place or append a new .rsrc section
    let can_replace_in_place = match existing_rsrc_sec_idx {
        Some(idx) => {
            let s = &sections[idx];
            let is_highest_va = sections.iter().all(|o| o.va <= s.va);
            let is_last_raw = s.raw_ptr + s.raw_size == max_raw_end;
            is_highest_va && is_last_raw && rsrc_dir_rva == s.va
        }
        None => false,
    };

    let new_rsrc_rva: u32;
    let rsrc_vsize: u32;
    if can_replace_in_place {
        let idx = existing_rsrc_sec_idx.unwrap();
        let s = &sections[idx];
        new_rsrc_rva = s.va as u32;
        let rsrc_data = serialize_rsrc_tree(new_rsrc_rva, &tree);
        rsrc_vsize = rsrc_data.len() as u32;
        let rsrc_raw_size = align_up(rsrc_data.len(), file_alignment);
        let new_size_of_image =
            align_up(new_rsrc_rva as usize + rsrc_data.len(), section_alignment) as u32;

        working.resize(s.raw_ptr, 0u8);
        working.extend_from_slice(&rsrc_data);
        working.resize(s.raw_ptr + rsrc_raw_size, 0u8);

        write_u32_le(&mut working, s.hdr_off + 8, rsrc_vsize);
        write_u32_le(&mut working, s.hdr_off + 16, rsrc_raw_size as u32);
        write_u32_le(&mut working, s.hdr_off + 36, 0x4000_0040);
        write_u32_le(&mut working, opt_off + 56, new_size_of_image);
    } else {
        // If there was an earlier .rsrc section not at the tail, rename it .rsrc0 like mt.exe
        if let Some(idx) = existing_rsrc_sec_idx {
            let sh = sections[idx].hdr_off;
            working[sh..sh + 8].copy_from_slice(b".rsrc0\0\0");
        }
        let new_sec_hdr_off = sec_table_off + num_sections * 40;
        if new_sec_hdr_off + 40 > size_of_headers || new_sec_hdr_off + 40 > working.len() {
            return Err("insufficient PE header padding for new .rsrc section header".to_string());
        }

        // Clear DataDirectory[11] (BOUND_IMPORT) if it lives in header padding overlapping our new section header
        if num_rvas > 11 && data_dir_off + 96 <= opt_off + opt_size {
            let bi_off = read_u32_le(&working, data_dir_off + 88) as usize;
            let bi_size = read_u32_le(&working, data_dir_off + 92) as usize;
            if bi_off != 0 && bi_size != 0 {
                let bi_end = bi_off.saturating_add(bi_size);
                if bi_off < size_of_headers
                    && bi_end > new_sec_hdr_off
                    && bi_off < new_sec_hdr_off + 40
                {
                    write_u32_le(&mut working, data_dir_off + 88, 0);
                    write_u32_le(&mut working, data_dir_off + 92, 0);
                    let z_start = bi_off.max(new_sec_hdr_off);
                    let z_end = bi_end.min(size_of_headers);
                    if z_end > z_start {
                        working[z_start..z_end].fill(0);
                    }
                }
            }
        }

        if working[new_sec_hdr_off..new_sec_hdr_off + 40]
            .iter()
            .any(|&b| b != 0)
        {
            return Err(
                "PE header padding after section table is non-zero; refusing to overwrite existing header data"
                    .to_string(),
            );
        }

        new_rsrc_rva = align_up(max_va_end, section_alignment) as u32;
        let rsrc_raw_off = align_up(max_raw_end, file_alignment);
        let rsrc_data = serialize_rsrc_tree(new_rsrc_rva, &tree);
        rsrc_vsize = rsrc_data.len() as u32;
        let rsrc_raw_size = align_up(rsrc_data.len(), file_alignment);
        let new_size_of_image =
            align_up(new_rsrc_rva as usize + rsrc_data.len(), section_alignment) as u32;

        working.resize(rsrc_raw_off, 0u8);
        working.extend_from_slice(&rsrc_data);
        working.resize(rsrc_raw_off + rsrc_raw_size, 0u8);

        working[new_sec_hdr_off..new_sec_hdr_off + 40].fill(0);
        working[new_sec_hdr_off..new_sec_hdr_off + 5].copy_from_slice(b".rsrc");
        write_u32_le(&mut working, new_sec_hdr_off + 8, rsrc_vsize);
        write_u32_le(&mut working, new_sec_hdr_off + 12, new_rsrc_rva);
        write_u32_le(&mut working, new_sec_hdr_off + 16, rsrc_raw_size as u32);
        write_u32_le(&mut working, new_sec_hdr_off + 20, rsrc_raw_off as u32);
        write_u32_le(&mut working, new_sec_hdr_off + 36, 0x4000_0040);

        write_u16_le(&mut working, coff_off + 2, (num_sections + 1) as u16);
        write_u32_le(&mut working, opt_off + 56, new_size_of_image);
    }

    // Update DataDirectory[2] and recalculate PE CheckSum
    write_u32_le(&mut working, data_dir_off + 16, new_rsrc_rva);
    write_u32_le(&mut working, data_dir_off + 20, rsrc_vsize);
    write_u32_le(&mut working, opt_off + 64, 0);
    let checksum = compute_pe_checksum(&working, opt_off + 64);
    write_u32_le(&mut working, opt_off + 64, checksum);

    Ok((working, new_rsrc_rva, signature_stripped))
}

fn pe_embed_manifest_impl(spec: &PeEmbedManifestSpec) -> Result<PeEmbedManifestResp, String> {
    if spec.exe_path.trim().is_empty() {
        return Err("exe_path must not be empty".to_string());
    }
    if spec.manifest_xml.trim().is_empty() {
        return Err("manifest_xml must not be empty".to_string());
    }
    let path = Path::new(&spec.exe_path);
    let pe_bytes =
        fs::read(path).map_err(|e| format!("read PE '{}': {e}", path.display()))?;
    let (patched, rsrc_rva, signature_stripped) =
        embed_manifest_bytes_detailed(&pe_bytes, &spec.manifest_xml)?;
    fs::write(path, patched)
        .map_err(|e| format!("write PE '{}': {e}", path.display()))?;
    Ok(PeEmbedManifestResp {
        ok: true,
        exe_path: spec.exe_path.clone(),
        rsrc_rva,
        manifest_len: spec.manifest_xml.len(),
        signature_stripped,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn build_minimal_pe64() -> Vec<u8> {
        let mut pe = vec![0u8; 0x400];
        pe[0..2].copy_from_slice(b"MZ");
        write_u32_le(&mut pe, 60, 0x80); // e_lfanew
        let e = 0x80;
        pe[e..e + 4].copy_from_slice(b"PE\0\0");
        let coff = e + 4;
        write_u16_le(&mut pe, coff, 0x8664); // AMD64
        write_u16_le(&mut pe, coff + 2, 1); // NumberOfSections
        write_u16_le(&mut pe, coff + 16, 0xF0); // SizeOfOptionalHeader (240)
        write_u16_le(&mut pe, coff + 18, 0x0022); // EXECUTABLE_IMAGE | LARGE_ADDRESS_AWARE

        let opt = coff + 20;
        write_u16_le(&mut pe, opt, 0x020b); // PE32+
        write_u32_le(&mut pe, opt + 16, 0x1000); // AddressOfEntryPoint
        write_u32_le(&mut pe, opt + 32, 0x1000); // SectionAlignment
        write_u32_le(&mut pe, opt + 36, 0x200); // FileAlignment
        write_u32_le(&mut pe, opt + 56, 0x2000); // SizeOfImage
        write_u32_le(&mut pe, opt + 60, 0x200); // SizeOfHeaders
        write_u16_le(&mut pe, opt + 68, 3); // CUI Subsystem
        write_u32_le(&mut pe, opt + 108, 16); // NumberOfRvaAndSizes

        // Section 0: .text at 0x200, VA 0x1000, size 0x200
        let sec0 = opt + 0xF0;
        pe[sec0..sec0 + 5].copy_from_slice(b".text");
        write_u32_le(&mut pe, sec0 + 8, 0x200);
        write_u32_le(&mut pe, sec0 + 12, 0x1000);
        write_u32_le(&mut pe, sec0 + 16, 0x200);
        write_u32_le(&mut pe, sec0 + 20, 0x200);
        write_u32_le(&mut pe, sec0 + 36, 0x6000_0020);
        pe[0x200] = 0xC3; // ret
        pe
    }

    fn build_minimal_pe32() -> Vec<u8> {
        let mut pe = vec![0u8; 0x400];
        pe[0..2].copy_from_slice(b"MZ");
        write_u32_le(&mut pe, 60, 0x80);
        let e = 0x80;
        pe[e..e + 4].copy_from_slice(b"PE\0\0");
        let coff = e + 4;
        write_u16_le(&mut pe, coff, 0x014C); // x86
        write_u16_le(&mut pe, coff + 2, 1);
        write_u16_le(&mut pe, coff + 16, 0xE0); // PE32 OptionalHeader = 224 bytes
        write_u16_le(&mut pe, coff + 18, 0x0102);

        let opt = coff + 20;
        write_u16_le(&mut pe, opt, 0x010b); // PE32
        write_u32_le(&mut pe, opt + 16, 0x1000);
        write_u32_le(&mut pe, opt + 32, 0x1000);
        write_u32_le(&mut pe, opt + 36, 0x200);
        write_u32_le(&mut pe, opt + 56, 0x2000);
        write_u32_le(&mut pe, opt + 60, 0x200);
        write_u16_le(&mut pe, opt + 68, 2); // GUI Subsystem
        write_u32_le(&mut pe, opt + 92, 16); // NumberOfRvaAndSizes

        let sec0 = opt + 0xE0;
        pe[sec0..sec0 + 5].copy_from_slice(b".text");
        write_u32_le(&mut pe, sec0 + 8, 0x200);
        write_u32_le(&mut pe, sec0 + 12, 0x1000);
        write_u32_le(&mut pe, sec0 + 16, 0x200);
        write_u32_le(&mut pe, sec0 + 20, 0x200);
        write_u32_le(&mut pe, sec0 + 36, 0x6000_0020);
        pe[0x200] = 0xC3;
        pe
    }

    #[test]
    fn pe_embed_manifest_appends_parseable_rsrc_section() {
        let pe = build_minimal_pe64();
        let manifest = "<?xml version=\"1.0\"?><assembly manifestVersion=\"1.0\"><file name=\"Microsoft.ui.xaml.dll\"/></assembly>";
        let (patched, rva) = embed_manifest_bytes(&pe, manifest).unwrap();
        assert_eq!(rva, 0x2000);

        let parsed = goblin::pe::PE::parse(&patched).unwrap();
        assert_eq!(parsed.sections.len(), 2);
        let rsrc = &parsed.sections[1];
        assert_eq!(rsrc.name().unwrap(), ".rsrc");
        assert_eq!(rsrc.virtual_address, 0x2000);

        let raw_off = rsrc.pointer_to_raw_data as usize;
        let payload = &patched[raw_off + 88..raw_off + 88 + manifest.len()];
        assert_eq!(std::str::from_utf8(payload).unwrap(), manifest);
    }

    #[test]
    fn pe_embed_manifest_merges_existing_rsrc_preserving_icon_and_version() {
        let pe = build_minimal_pe64();
        let mut init_tree = BTreeMap::new();
        // Type 3 = RT_ICON, ID 1, Lang 0x0409
        let mut icon_ids = BTreeMap::new();
        let mut icon_langs = BTreeMap::new();
        icon_langs.insert(
            ResKey::Id(0x0409),
            ResNode::Data {
                bytes: b"FAKE_ICON_BYTES".to_vec(),
                code_page: 0,
                reserved: 0,
            },
        );
        icon_ids.insert(ResKey::Id(1), ResNode::Dir(icon_langs));
        init_tree.insert(ResKey::Id(3), ResNode::Dir(icon_ids));

        // Type 16 = RT_VERSION, ID 1, Lang 0x0409
        let mut ver_ids = BTreeMap::new();
        let mut ver_langs = BTreeMap::new();
        ver_langs.insert(
            ResKey::Id(0x0409),
            ResNode::Data {
                bytes: b"VS_VERSION_PAYLOAD".to_vec(),
                code_page: 1200,
                reserved: 0,
            },
        );
        ver_ids.insert(ResKey::Id(1), ResNode::Dir(ver_langs));
        init_tree.insert(ResKey::Id(16), ResNode::Dir(ver_ids));

        // Old Type 24 manifest that should be overwritten
        let mut old_man_ids = BTreeMap::new();
        let mut old_man_langs = BTreeMap::new();
        old_man_langs.insert(
            ResKey::Id(0x0409),
            ResNode::Data {
                bytes: b"<old/>".to_vec(),
                code_page: 65001,
                reserved: 0,
            },
        );
        old_man_ids.insert(ResKey::Id(1), ResNode::Dir(old_man_langs));
        init_tree.insert(ResKey::Id(24), ResNode::Dir(old_man_ids));

        // Attach .rsrc as section 1
        let mut pe_with_rsrc = pe;
        let rsrc_raw = serialize_rsrc_tree(0x2000, &init_tree);
        let rsrc_raw_aligned = align_up(rsrc_raw.len(), 0x200);
        pe_with_rsrc.resize(0x400 + rsrc_raw_aligned, 0);
        pe_with_rsrc[0x400..0x400 + rsrc_raw.len()].copy_from_slice(&rsrc_raw);
        let opt = 0x80 + 4 + 20;
        let sec1 = opt + 0xF0 + 40;
        pe_with_rsrc[sec1..sec1 + 5].copy_from_slice(b".rsrc");
        write_u32_le(&mut pe_with_rsrc, sec1 + 8, rsrc_raw.len() as u32);
        write_u32_le(&mut pe_with_rsrc, sec1 + 12, 0x2000);
        write_u32_le(&mut pe_with_rsrc, sec1 + 16, rsrc_raw_aligned as u32);
        write_u32_le(&mut pe_with_rsrc, sec1 + 20, 0x400);
        write_u32_le(&mut pe_with_rsrc, sec1 + 36, 0x4000_0040);
        write_u16_le(&mut pe_with_rsrc, 0x80 + 4 + 2, 2);
        write_u32_le(&mut pe_with_rsrc, opt + 56, 0x3000);
        write_u32_le(&mut pe_with_rsrc, opt + 112 + 16, 0x2000);
        write_u32_le(&mut pe_with_rsrc, opt + 112 + 20, rsrc_raw.len() as u32);

        let new_manifest = "<?xml version=\"1.0\"?><assembly><file name=\"Microsoft.ui.xaml.dll\"/></assembly>";
        let (merged, rva, _) =
            embed_manifest_bytes_detailed(&pe_with_rsrc, new_manifest).unwrap();
        assert_eq!(rva, 0x2000); // replaced in-place

        let parsed = goblin::pe::PE::parse(&merged).unwrap();
        assert_eq!(parsed.sections.len(), 2);
        let opt_header = parsed.header.optional_header.unwrap();
        let res_dd = opt_header.data_directories.get_resource_table().unwrap();
        let merged_rsrc_sec = &parsed.sections[1];
        let s = merged_rsrc_sec.pointer_to_raw_data as usize;
        let e = s + res_dd.size as usize;
        let parsed_tree = parse_rsrc_node(
            &merged,
            &[
                PeSection {
                    hdr_off: 0,
                    vsize: 0x200,
                    va: 0x1000,
                    raw_size: 0x200,
                    raw_ptr: 0x200,
                },
                PeSection {
                    hdr_off: 0,
                    vsize: res_dd.size as usize,
                    va: merged_rsrc_sec.virtual_address as usize,
                    raw_size: merged_rsrc_sec.size_of_raw_data as usize,
                    raw_ptr: s,
                },
            ],
            &merged[s..e],
            0,
            0,
        )
        .unwrap();

        match parsed_tree.get(&ResKey::Id(3)) {
            Some(ResNode::Dir(d)) => match d.get(&ResKey::Id(1)) {
                Some(ResNode::Dir(l)) => match l.get(&ResKey::Id(0x0409)) {
                    Some(ResNode::Data { bytes, .. }) => assert_eq!(bytes, b"FAKE_ICON_BYTES"),
                    _ => panic!("missing RT_ICON lang"),
                },
                _ => panic!("missing RT_ICON id"),
            },
            _ => panic!("RT_ICON lost after merge"),
        }
        match parsed_tree.get(&ResKey::Id(16)) {
            Some(ResNode::Dir(d)) => match d.get(&ResKey::Id(1)) {
                Some(ResNode::Dir(l)) => match l.get(&ResKey::Id(0x0409)) {
                    Some(ResNode::Data { bytes, .. }) => {
                        assert_eq!(bytes, b"VS_VERSION_PAYLOAD")
                    }
                    _ => panic!("missing RT_VERSION lang"),
                },
                _ => panic!("missing RT_VERSION id"),
            },
            _ => panic!("RT_VERSION lost after merge"),
        }
        match parsed_tree.get(&ResKey::Id(24)) {
            Some(ResNode::Dir(d)) => match d.get(&ResKey::Id(1)) {
                Some(ResNode::Dir(l)) => match l.get(&ResKey::Id(0x0409)) {
                    Some(ResNode::Data { bytes, .. }) => {
                        assert_eq!(bytes, new_manifest.as_bytes())
                    }
                    _ => panic!("missing RT_MANIFEST lang"),
                },
                _ => panic!("missing RT_MANIFEST id"),
            },
            _ => panic!("RT_MANIFEST missing after merge"),
        }
    }

    #[test]
    fn pe_embed_manifest_supports_pe32_strips_authenticode_clears_bound_import_and_rejects_overlay() {
        // PE32 (0x010b) + Authenticode DataDirectory[4] + Bound Import DataDirectory[11]
        let mut pe32 = build_minimal_pe32();
        let opt = 0x80 + 4 + 20;
        let data_dir = opt + 96;
        let sec1_off = opt + 0xE0 + 40;
        // Fake Authenticode cert at EOF (0x400)
        pe32.extend_from_slice(b"FAKE_WIN_CERT");
        write_u32_le(&mut pe32, data_dir + 32, 0x400);
        write_u32_le(&mut pe32, data_dir + 36, 13);
        // Fake Bound Import inside header padding overlapping sec1_off
        write_u32_le(&mut pe32, data_dir + 88, sec1_off as u32);
        write_u32_le(&mut pe32, data_dir + 92, 16);
        pe32[sec1_off..sec1_off + 16].fill(0xAA);

        let (patched, rva, stripped) =
            embed_manifest_bytes_detailed(&pe32, "<assembly/>").unwrap();
        assert!(stripped);
        assert_eq!(rva, 0x2000);
        let parsed = goblin::pe::PE::parse(&patched).unwrap();
        let opt_hdr = parsed.header.optional_header.unwrap();
        assert!(opt_hdr.data_directories.get_certificate_table().is_none());
        assert!(opt_hdr.data_directories.get_bound_import_table().is_none());
        assert_ne!(opt_hdr.windows_fields.check_sum, 0);

        // Reject true EOF overlay (e.g. HOLTHBC1 trailer)
        let mut pe_with_overlay = build_minimal_pe64();
        pe_with_overlay.extend_from_slice(b"HOLTHBC1_TRAILER");
        let err = embed_manifest_bytes(&pe_with_overlay, "<assembly/>").unwrap_err();
        assert!(err.contains("overlay"));
    }

    #[test]
    fn pe_embed_manifest_preserves_low_alignment_512() {
        let mut pe = build_minimal_pe64();
        let opt = 0x80 + 4 + 20;
        write_u32_le(&mut pe, opt + 32, 0x200); // SectionAlignment == 0x200
        write_u32_le(&mut pe, opt + 36, 0x200); // FileAlignment == 0x200
        write_u32_le(&mut pe, opt + 56, 0x400); // SizeOfImage
        let sec0 = opt + 0xF0;
        write_u32_le(&mut pe, sec0 + 12, 0x200); // VA == 0x200
        let (_, rva) = embed_manifest_bytes(&pe, "<assembly/>").unwrap();
        assert_eq!(rva, 0x400);
    }
}
