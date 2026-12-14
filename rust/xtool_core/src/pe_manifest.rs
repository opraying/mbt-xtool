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

fn build_rsrc_payload(rsrc_rva: u32, manifest_bytes: &[u8]) -> Vec<u8> {
    // 3 resource directories (16 + 8 bytes each = 24B * 3 = 72B) + 1 DATA_ENTRY (16B) = 88B header
    let header_len = 88usize;
    let mut out = Vec::with_capacity(header_len + manifest_bytes.len());

    let push_dir_with_one_id = |buf: &mut Vec<u8>, id: u32, offset_to_data: u32| {
        buf.extend_from_slice(&0u32.to_le_bytes()); // Characteristics
        buf.extend_from_slice(&0u32.to_le_bytes()); // TimeDateStamp
        buf.extend_from_slice(&0u16.to_le_bytes()); // MajorVersion
        buf.extend_from_slice(&0u16.to_le_bytes()); // MinorVersion
        buf.extend_from_slice(&0u16.to_le_bytes()); // NumberOfNamedEntries
        buf.extend_from_slice(&1u16.to_le_bytes()); // NumberOfIdEntries
        buf.extend_from_slice(&id.to_le_bytes()); // Name / ID
        buf.extend_from_slice(&offset_to_data.to_le_bytes()); // OffsetToData
    };

    // Level 1: Type = RT_MANIFEST (24) -> subdir at +24
    push_dir_with_one_id(&mut out, 24, 0x8000_0000 | 24);
    // Level 2: Name/ID = 1 -> subdir at +48
    push_dir_with_one_id(&mut out, 1, 0x8000_0000 | 48);
    // Level 3: Lang = 1033 (0x0409) -> data entry at +72
    push_dir_with_one_id(&mut out, 0x0409, 72);

    // IMAGE_RESOURCE_DATA_ENTRY at +72
    out.extend_from_slice(&(rsrc_rva + header_len as u32).to_le_bytes()); // OffsetToData (RVA)
    out.extend_from_slice(&(manifest_bytes.len() as u32).to_le_bytes()); // Size
    out.extend_from_slice(&65001u32.to_le_bytes()); // CodePage (UTF-8)
    out.extend_from_slice(&0u32.to_le_bytes()); // Reserved

    out.extend_from_slice(manifest_bytes);
    out
}

pub(crate) fn embed_manifest_bytes(pe_bytes: &[u8], manifest_xml: &str) -> Result<(Vec<u8>, u32), String> {
    if pe_bytes.len() < 64 || &pe_bytes[0..2] != b"MZ" {
        return Err("invalid PE file: missing MZ DOS header".to_string());
    }
    let e_lfanew = read_u32_le(pe_bytes, 60) as usize;
    if e_lfanew + 24 > pe_bytes.len() || &pe_bytes[e_lfanew..e_lfanew + 4] != b"PE\0\0" {
        return Err("invalid PE file: missing PE\\0\\0 signature".to_string());
    }

    let coff_off = e_lfanew + 4;
    let num_sections = read_u16_le(pe_bytes, coff_off + 2) as usize;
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

    // DataDirectory[2] = IMAGE_DIRECTORY_ENTRY_RESOURCE (RVA, Size)
    let rsrc_dir_rva = read_u32_le(pe_bytes, data_dir_off + 16);
    let rsrc_dir_size = read_u32_le(pe_bytes, data_dir_off + 20);
    if rsrc_dir_rva != 0 || rsrc_dir_size != 0 {
        return Err(
            "PE binary already has a .rsrc section; run on Windows with mt.exe or link without pre-embedded .res".to_string(),
        );
    }

    let section_alignment = (read_u32_le(pe_bytes, opt_off + 32) as usize).max(0x1000);
    let file_alignment = (read_u32_le(pe_bytes, opt_off + 36) as usize).max(0x200);
    let size_of_headers = read_u32_le(pe_bytes, opt_off + 60) as usize;

    let sec_table_off = opt_off + opt_size;
    let new_sec_hdr_off = sec_table_off + num_sections * 40;
    if new_sec_hdr_off + 40 > size_of_headers || new_sec_hdr_off + 40 > pe_bytes.len() {
        return Err(
            "insufficient PE header padding for new .rsrc section header".to_string(),
        );
    }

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
    }

    let new_rsrc_rva = align_up(max_va_end, section_alignment) as u32;
    let rsrc_raw_off = align_up(pe_bytes.len().max(max_raw_end), file_alignment);
    let rsrc_data = build_rsrc_payload(new_rsrc_rva, manifest_xml.as_bytes());
    let rsrc_vsize = rsrc_data.len() as u32;
    let rsrc_raw_size = align_up(rsrc_data.len(), file_alignment);
    let new_size_of_image = align_up(new_rsrc_rva as usize + rsrc_data.len(), section_alignment) as u32;

    let mut out = pe_bytes.to_vec();
    out.resize(rsrc_raw_off, 0u8);
    out.extend_from_slice(&rsrc_data);
    out.resize(rsrc_raw_off + rsrc_raw_size, 0u8);

    // Zero then populate 40-byte IMAGE_SECTION_HEADER ".rsrc"
    out[new_sec_hdr_off..new_sec_hdr_off + 40].fill(0);
    out[new_sec_hdr_off..new_sec_hdr_off + 5].copy_from_slice(b".rsrc");
    write_u32_le(&mut out, new_sec_hdr_off + 8, rsrc_vsize);
    write_u32_le(&mut out, new_sec_hdr_off + 12, new_rsrc_rva);
    write_u32_le(&mut out, new_sec_hdr_off + 16, rsrc_raw_size as u32);
    write_u32_le(&mut out, new_sec_hdr_off + 20, rsrc_raw_off as u32);
    // Characteristics: IMAGE_SCN_CNT_INITIALIZED_DATA (0x40) | IMAGE_SCN_MEM_READ (0x40000000)
    write_u32_le(&mut out, new_sec_hdr_off + 36, 0x4000_0040);

    // Update COFF NumberOfSections, OptionalHeader SizeOfImage, CheckSum=0, DataDirectory[2]
    write_u16_le(&mut out, coff_off + 2, (num_sections + 1) as u16);
    write_u32_le(&mut out, opt_off + 56, new_size_of_image);
    write_u32_le(&mut out, opt_off + 64, 0);
    write_u32_le(&mut out, data_dir_off + 16, new_rsrc_rva);
    write_u32_le(&mut out, data_dir_off + 20, rsrc_vsize);

    Ok((out, new_rsrc_rva))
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
    let (patched, rsrc_rva) = embed_manifest_bytes(&pe_bytes, &spec.manifest_xml)?;
    fs::write(path, patched)
        .map_err(|e| format!("write PE '{}': {e}", path.display()))?;
    Ok(PeEmbedManifestResp {
        ok: true,
        exe_path: spec.exe_path.clone(),
        rsrc_rva,
        manifest_len: spec.manifest_xml.len(),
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
}
