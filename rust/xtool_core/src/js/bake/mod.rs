//! Build-time asset bakes, ported from the TypeScript tools.
#![allow(dead_code)]
//!
//! Everything here is pure: bytes in, bytes out. Reading a source file, and
//! writing the result, is the host's job.
//!
//! | Module | Ported from | What it makes |
//! | --- | --- | --- |
//! | this file | `compiler/pak.ts` | the `.pak` container, IMG / SPRITE / TILESET entries, PackBits RLE, the PNG decoder, the placeholder texture |
//! | [`bitmap`] | `compiler/bitmap-font.ts` | a FONT ATLAS blob from a `.bits` bitmap face |
//! | [`svg`] | `compiler/bake-svg.ts` | RGBA from an SVG document |
//! | [`font`] | `compiler/bake-font.ts` | a FONT ATLAS blob from an outline font |
//!
//! The formats are pinned by `contracts/spec/spec.ts`. [`wire`] holds the
//! constants this compiler emits. `tools/bake-golden.ts` dumps the TypeScript
//! bytes for one case per branch, and `tests/bake.rs` asserts this port
//! reproduces them exactly.

pub mod bitmap;
pub mod font;
pub mod svg;
pub mod wire;

use self::wire::{TEX_MAX_DIM, img, pak, psm, tileset};

/// RGBA, 4 bytes per pixel, row-major.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DecodedImage {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
}

/// One entry of a `.pak`: a key, an advisory element type, and the blob.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PakBlob {
    pub key: String,
    pub dtype: u8,
    pub data: Vec<u8>,
}

/// `ui:font.<slot>`, `ui:img.<name>`, `ui:sprite.<name>`.
pub fn key_font(slot: u32) -> String {
    format!("ui:font.{slot}")
}

pub fn key_image(name: &str) -> String {
    format!("ui:img.{name}")
}

pub fn key_sprite(name: &str) -> String {
    format!("ui:sprite.{name}")
}

/// The pak directory hash. `charCodeAt` in the TypeScript walks UTF-16 code
/// units, so this does too.
pub fn fnv1a(text: &str) -> u32 {
    let mut hash = pak::FNV1A_OFFSET_BASIS;
    for unit in text.encode_utf16() {
        hash ^= u32::from(unit);
        hash = hash.wrapping_mul(pak::FNV1A_PRIME);
    }
    hash
}

fn align(n: usize) -> usize {
    (n + (pak::ALIGN - 1)) & !(pak::ALIGN - 1)
}

/// Pack blobs into `.pak` bytes: entries sorted by key, blobs 16-aligned.
///
/// # Errors
/// When two blobs share a key.
pub fn pack(blobs: &[PakBlob]) -> Result<Vec<u8>, String> {
    let mut blobs: Vec<&PakBlob> = blobs.iter().collect();
    blobs.sort_by(|a, b| a.key.cmp(&b.key));
    for pair in blobs.windows(2) {
        if pair[0].key == pair[1].key {
            return Err(format!("pak: duplicate key {}", pair[0].key));
        }
    }

    let names: Vec<&[u8]> = blobs.iter().map(|blob| blob.key.as_bytes()).collect();
    let dir_offset = pak::HEADER_SIZE;
    let names_offset = dir_offset + blobs.len() * pak::ENTRY_SIZE;
    let mut name_cursor = 0;
    let mut name_offsets = Vec::with_capacity(blobs.len());
    for name in &names {
        name_offsets.push(name_cursor);
        name_cursor += name.len();
    }
    let blobs_offset = align(names_offset + name_cursor);
    let mut blob_cursor = blobs_offset;
    let mut blob_offsets = Vec::with_capacity(blobs.len());
    for blob in &blobs {
        blob_offsets.push(blob_cursor);
        blob_cursor += align(blob.data.len());
    }

    let mut out = vec![0u8; blob_cursor];
    let total = out.len() as u32;
    {
        let mut header = Header::new(&mut out);
        header.u32(0, pak::MAGIC);
        header.u16(4, pak::VERSION);
        header.u32(8, blobs.len() as u32);
        header.u32(12, dir_offset as u32);
        header.u32(16, names_offset as u32);
        header.u32(20, blobs_offset as u32);
        header.u32(24, total);
    }

    for (i, blob) in blobs.iter().enumerate() {
        let at = dir_offset + i * pak::ENTRY_SIZE;
        {
            let mut entry = Header::new(&mut out);
            entry.u32(at, fnv1a(&blob.key));
            entry.u32(at + 4, blob_offsets[i] as u32);
            entry.u32(at + 8, blob.data.len() as u32);
            entry.u32(at + 12, name_offsets[i] as u32);
            entry.u16(at + 16, names[i].len() as u16);
        }
        out[at + 18] = blob.dtype;
        out[names_offset + name_offsets[i]..names_offset + name_offsets[i] + names[i].len()]
            .copy_from_slice(names[i]);
        out[blob_offsets[i]..blob_offsets[i] + blob.data.len()].copy_from_slice(&blob.data);
    }
    Ok(out)
}

/// Little-endian writers that borrow the output for one field group.
struct Header<'a> {
    out: &'a mut Vec<u8>,
}

impl<'a> Header<'a> {
    fn new(out: &'a mut Vec<u8>) -> Self {
        Self { out }
    }

    fn u16(&mut self, at: usize, value: u16) {
        self.out[at..at + 2].copy_from_slice(&value.to_le_bytes());
    }

    fn u32(&mut self, at: usize, value: u32) {
        self.out[at..at + 4].copy_from_slice(&value.to_le_bytes());
    }
}

fn pow2(n: u32) -> bool {
    n > 0 && n & (n - 1) == 0
}

fn next_pot(v: u32) -> u32 {
    let mut n = 1u32;
    while n < v {
        n <<= 1;
    }
    n
}

/// Nearest-neighbor upscale to the next power-of-two per side (`fitPot` in TS).
///
/// Pak IMG/SPRITE wire still requires pow2 storage; logical bake size is kept
/// separately for labels and test oracles.
///
/// # Errors
/// When padded dimensions exceed [`wire::TEX_MAX_DIM`].
pub fn fit_pot(image: &DecodedImage) -> Result<DecodedImage, String> {
    let tw = next_pot(image.width);
    let th = next_pot(image.height);
    if tw > TEX_MAX_DIM || th > TEX_MAX_DIM {
        return Err(format!(
            "fit_pot: dims must pad to pow2 <= {TEX_MAX_DIM}, got {}x{}",
            image.width, image.height
        ));
    }
    if tw == image.width && th == image.height {
        return Ok(image.clone());
    }
    let sw = image.width;
    let sh = image.height;
    let src = &image.rgba;
    let mut rgba = vec![0u8; (tw * th * 4) as usize];
    for y in 0..th {
        let sy = (y * sh / th).min(sh.saturating_sub(1));
        let srow = sy * sw;
        let drow = y * tw;
        for x in 0..tw {
            let sx = (x * sw / tw).min(sw.saturating_sub(1));
            let si = ((srow + sx) * 4) as usize;
            let di = ((drow + x) * 4) as usize;
            rgba[di] = src[si];
            rgba[di + 1] = src[si + 1];
            rgba[di + 2] = src[si + 2];
            rgba[di + 3] = src[si + 3];
        }
    }
    Ok(DecodedImage {
        width: tw,
        height: th,
        rgba,
    })
}

/// An IMG entry: an 8-byte header then the pixel stream.
///
/// # Errors
/// When the image is not power-of-two, too large for a texture, or has the
/// wrong pixel count for `psm`.
pub fn encode_image_entry(
    image: &DecodedImage,
    psm_value: u32,
    flags: u8,
) -> Result<Vec<u8>, String> {
    let (w, h) = (image.width, image.height);
    if !pow2(w) || !pow2(h) || w > TEX_MAX_DIM || h > TEX_MAX_DIM {
        return Err(format!(
            "pak image: dims must be pow2 <= {TEX_MAX_DIM}, got {w}x{h}"
        ));
    }
    if image.rgba.len() != (w * h * 4) as usize {
        return Err("pak image: rgba length mismatch".to_owned());
    }
    let bpp = if psm_value == psm::PSM_8888 { 4 } else { 2 };
    let mut out = vec![0u8; 8 + (w * h * bpp) as usize];
    let (width, height) = (w as u16, h as u16);
    out[0..2].copy_from_slice(&width.to_le_bytes());
    out[2..4].copy_from_slice(&height.to_le_bytes());
    out[4] = psm_value as u8;
    out[5] = flags;
    write_pixels(&mut out, 8, &image.rgba, psm_value, w * h, "pak image")?;
    Ok(out)
}

/// A SPRITE ATLAS entry: a 16-byte header then an RGBA atlas the core animates
/// by cycling UV sub-rects of a uniform grid.
///
/// # Errors
/// When the atlas is not power-of-two, has the wrong pixel count, or does not
/// divide evenly by the frame grid.
pub fn encode_sprite_entry(atlas: &SpriteAtlas) -> Result<Vec<u8>, String> {
    let (w, h) = (atlas.atlas_w, atlas.atlas_h);
    let psm_value = atlas.psm;
    if !pow2(w) || !pow2(h) || w > TEX_MAX_DIM || h > TEX_MAX_DIM {
        return Err(format!(
            "pak sprite: atlas dims must be pow2 <= {TEX_MAX_DIM}, got {w}x{h}"
        ));
    }
    if ![psm::PSM_8888, psm::PSM_4444, psm::PSM_5650].contains(&psm_value) {
        return Err(format!(
            "pak sprite: unsupported psm {psm_value} (5650, 4444, or 8888)"
        ));
    }
    if atlas.rgba.len() != (w * h * 4) as usize {
        return Err("pak sprite: rgba length mismatch".to_owned());
    }
    if atlas.frame_count < 1 || atlas.cols < 1 || atlas.frame_step < 1 {
        return Err("pak sprite: frameCount/cols/frameStep must be >= 1".to_owned());
    }
    if atlas.frame_count > u16::MAX.into()
        || atlas.cols > u16::MAX.into()
        || atlas.frame_step > u16::MAX.into()
    {
        return Err("pak sprite: frame metadata exceeds u16".to_owned());
    }
    let rows = atlas.frame_count.div_ceil(atlas.cols);
    if w % atlas.cols != 0 || h % rows != 0 {
        return Err(format!(
            "pak sprite: atlas {w}x{h} not divisible by grid {}x{rows}",
            atlas.cols
        ));
    }
    if atlas.frame_count > atlas.cols * rows {
        return Err(format!(
            "pak sprite: frameCount {} exceeds grid {}x{rows}",
            atlas.frame_count, atlas.cols
        ));
    }
    let bpp = if psm_value == psm::PSM_8888 { 4 } else { 2 };
    let mut out = vec![0u8; 16 + (w * h * bpp) as usize];
    out[0..2].copy_from_slice(&(w as u16).to_le_bytes());
    out[2..4].copy_from_slice(&(h as u16).to_le_bytes());
    out[4] = psm_value as u8;
    out[6..8].copy_from_slice(&(atlas.frame_count as u16).to_le_bytes());
    out[8..10].copy_from_slice(&(atlas.cols as u16).to_le_bytes());
    out[10..12].copy_from_slice(&(atlas.frame_step as u16).to_le_bytes());
    write_pixels(&mut out, 16, &atlas.rgba, psm_value, w * h, "pak sprite")?;
    Ok(out)
}

pub struct SpriteAtlas {
    pub atlas_w: u32,
    pub atlas_h: u32,
    pub frame_count: u32,
    pub cols: u32,
    pub frame_step: u32,
    pub psm: u32,
    pub rgba: Vec<u8>,
}

fn write_pixels(
    out: &mut [u8],
    at: usize,
    rgba: &[u8],
    psm_value: u32,
    pixels: u32,
    what: &str,
) -> Result<(), String> {
    match psm_value {
        psm::PSM_8888 => {
            // RGBA byte order IS the ABGR u32 LE layout.
            out[at..at + rgba.len()].copy_from_slice(rgba);
        }
        psm::PSM_5650 | psm::PSM_4444 => {
            let opaque_only = psm_value == psm::PSM_5650;
            for i in 0..pixels as usize {
                let (r, g, b, a) = (
                    rgba[i * 4],
                    rgba[i * 4 + 1],
                    rgba[i * 4 + 2],
                    rgba[i * 4 + 3],
                );
                if opaque_only && a != 255 {
                    return Err(format!("{what}: PSM_5650 requires fully opaque pixels"));
                }
                let value = if opaque_only {
                    ((u16::from(b >> 3)) << 11) | ((u16::from(g >> 2)) << 5) | u16::from(r >> 3)
                } else {
                    ((u16::from(a >> 4)) << 12)
                        | ((u16::from(b >> 4)) << 8)
                        | ((u16::from(g >> 4)) << 4)
                        | u16::from(r >> 4)
                };
                out[at + i * 2..at + i * 2 + 2].copy_from_slice(&value.to_le_bytes());
            }
        }
        other => return Err(format!("{what}: unsupported psm {other}")),
    }
    Ok(())
}

/// One tile of a tileset, row-major grid order.
pub enum TilesetTile {
    /// No content: the directory offset says ABSENT.
    Absent,
    /// One palette index for the whole tile.
    Solid(u32),
    /// `tile_w * tile_h` CLUT8 indices.
    Pixels(Vec<u8>),
}

pub struct Tileset {
    pub tile_w: u32,
    pub tile_h: u32,
    pub cols: u32,
    pub rows: u32,
    pub flags: u16,
    /// 256 entries, ABGR, as the core reads them.
    pub palette: Vec<u32>,
    pub tiles: Vec<TilesetTile>,
}

/// A TILESET entry: a shared 256-color palette, an 8-byte directory per tile,
/// then the pixel streams. Identical tiles share one stream.
///
/// # Errors
/// When the grid, the palette, or a tile's pixel count is wrong.
pub fn encode_tileset_entry(entry: &Tileset) -> Result<Vec<u8>, String> {
    let (tile_w, tile_h, cols, rows) = (entry.tile_w, entry.tile_h, entry.cols, entry.rows);
    if !pow2(tile_w) || !pow2(tile_h) || tile_w > TEX_MAX_DIM || tile_h > TEX_MAX_DIM {
        return Err(format!(
            "pak tileset: tile dims must be pow2 <= {TEX_MAX_DIM}, got {tile_w}x{tile_h}"
        ));
    }
    if cols < 1 || rows < 1 || cols > u16::MAX.into() || rows > u16::MAX.into() {
        return Err(format!("pak tileset: bad grid {cols}x{rows}"));
    }
    if entry.palette.len() != 256 {
        return Err("pak tileset: palette must be 256 entries".to_owned());
    }
    if entry.tiles.len() != (cols * rows) as usize {
        return Err(format!(
            "pak tileset: {} tiles != grid {cols}x{rows}",
            entry.tiles.len()
        ));
    }
    let rle = entry.flags & tileset::FLAG_RLE != 0;

    // Streams first so the directory can point at them; identical tiles
    // share one stream, since a directory offset is arbitrary.
    let mut streams: Vec<Vec<u8>> = Vec::new();
    let mut shared: std::collections::HashMap<Vec<u8>, u32> = std::collections::HashMap::new();
    let mut dir = vec![0u32; entry.tiles.len() * 2];
    let mut data_cursor = 0u32;
    for (i, tile) in entry.tiles.iter().enumerate() {
        match tile {
            TilesetTile::Absent => dir[i * 2] = tileset::ABSENT,
            TilesetTile::Solid(palette_index) => {
                if *palette_index > 255 {
                    return Err(format!(
                        "pak tileset: solid tile {i} palette index {palette_index} out of range"
                    ));
                }
                dir[i * 2] = *palette_index;
            }
            TilesetTile::Pixels(indices) => {
                if indices.len() != (tile_w * tile_h) as usize {
                    return Err(format!(
                        "pak tileset: tile {i} has {} indices, want {}",
                        indices.len(),
                        tile_w * tile_h
                    ));
                }
                let stream = if rle {
                    packbits_encode(indices)
                } else {
                    indices.clone()
                };
                if stream.is_empty() {
                    return Err(format!("pak tileset: tile {i} produced an empty stream"));
                }
                dir[i * 2] = match shared.get(&stream) {
                    Some(offset) => *offset,
                    None => {
                        let offset = data_cursor;
                        shared.insert(stream.clone(), offset);
                        data_cursor += stream.len() as u32;
                        streams.push(stream.clone());
                        offset
                    }
                };
                dir[i * 2 + 1] = stream.len() as u32;
            }
        }
    }

    let palette_off = tileset::HEADER_SIZE;
    let dir_off = palette_off + 256 * 4;
    let data_off = dir_off + entry.tiles.len() * tileset::DIR_ENTRY_SIZE;
    let mut out = vec![0u8; data_off + data_cursor as usize];
    out[0..4].copy_from_slice(&tileset::MAGIC.to_le_bytes());
    out[4..6].copy_from_slice(&tileset::VERSION.to_le_bytes());
    out[6..8].copy_from_slice(&entry.flags.to_le_bytes());
    out[8..10].copy_from_slice(&(tile_w as u16).to_le_bytes());
    out[10..12].copy_from_slice(&(tile_h as u16).to_le_bytes());
    out[12..14].copy_from_slice(&(cols as u16).to_le_bytes());
    out[14..16].copy_from_slice(&(rows as u16).to_le_bytes());
    out[16..20].copy_from_slice(&(palette_off as u32).to_le_bytes());
    out[20..24].copy_from_slice(&(dir_off as u32).to_le_bytes());
    out[24..28].copy_from_slice(&(data_off as u32).to_le_bytes());
    for (i, color) in entry.palette.iter().enumerate() {
        out[palette_off + i * 4..palette_off + i * 4 + 4].copy_from_slice(&color.to_le_bytes());
    }
    for (i, value) in dir.iter().enumerate() {
        out[dir_off + i * 4..dir_off + i * 4 + 4].copy_from_slice(&value.to_le_bytes());
    }
    let mut at = data_off;
    for stream in &streams {
        out[at..at + stream.len()].copy_from_slice(stream);
        at += stream.len();
    }
    Ok(out)
}

/// The runtime's PackBits byte RLE: `c < 128` copies `c + 1` literal bytes,
/// `c >= 128` repeats the next byte `c - 126` times.
pub fn packbits_encode(src: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    let mut i = 0;
    while i < src.len() {
        let mut run = 1;
        while run < 129 && i + run < src.len() && src[i + run] == src[i] {
            run += 1;
        }
        if run >= 2 {
            out.push((126 + run) as u8);
            out.push(src[i]);
            i += run;
            continue;
        }
        // A literal stretch: up to the next run of three (two is cheaper literal).
        let mut end = i + 1;
        while end < src.len() && end - i < 128 {
            let mut r = 1;
            while r < 3 && end + r < src.len() && src[end + r] == src[end] {
                r += 1;
            }
            if r >= 3 {
                break;
            }
            end += 1;
        }
        out.push((end - i - 1) as u8);
        out.extend_from_slice(&src[i..end]);
        i = end;
    }
    out
}

/// The checkerboard a missing image bakes to: 32x32, indigo-500 / slate-800.
pub fn placeholder_image() -> DecodedImage {
    let (w, h) = (32u32, 32u32);
    let mut rgba = vec![0u8; (w * h * 4) as usize];
    for y in 0..h {
        for x in 0..w {
            let i = ((y * w + x) * 4) as usize;
            let on = ((x >> 3) + (y >> 3)) & 1 == 1;
            rgba[i] = if on { 0x63 } else { 0x1e };
            rgba[i + 1] = if on { 0x66 } else { 0x29 };
            rgba[i + 2] = if on { 0xf1 } else { 0x3b };
            rgba[i + 3] = 255;
        }
    }
    DecodedImage {
        width: w,
        height: h,
        rgba,
    }
}

/// Decode an 8-bit RGB / RGBA / grayscale / gray-alpha non-interlaced PNG.
///
/// # Errors
/// On a bad signature, a bit depth other than 8, a palette or 16-bit color
/// type, an interlaced image, a bad filter, or a truncated stream.
pub fn decode_png(bytes: &[u8]) -> Result<DecodedImage, String> {
    const SIGNATURE: [u8; 8] = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];
    if bytes.len() < 8 || bytes[..8] != SIGNATURE {
        return Err("png: bad signature".to_owned());
    }
    let mut at = 8usize;
    let (mut width, mut height) = (0u32, 0u32);
    let (mut bit_depth, mut color_type) = (0u8, 0u8);
    let mut idat: Vec<&[u8]> = Vec::new();
    while at + 8 <= bytes.len() {
        let len = u32::from_be_bytes(bytes[at..at + 4].try_into().expect("4 bytes")) as usize;
        let kind = &bytes[at + 4..at + 8];
        let body = bytes
            .get(at + 8..at + 8 + len)
            .ok_or("png: truncated chunk")?;
        match kind {
            b"IHDR" => {
                width = u32::from_be_bytes(body[0..4].try_into().expect("4 bytes"));
                height = u32::from_be_bytes(body[4..8].try_into().expect("4 bytes"));
                bit_depth = body[8];
                color_type = body[9];
                if body[12] != 0 {
                    return Err("png: interlaced PNGs unsupported".to_owned());
                }
            }
            b"IDAT" => idat.push(body),
            b"IEND" => break,
            _ => {}
        }
        at += 12 + len;
    }
    if bit_depth != 8 {
        return Err(format!("png: only 8-bit supported (got {bit_depth})"));
    }
    let channels: usize = match color_type {
        0 => 1,
        2 => 3,
        4 => 2,
        6 => 4,
        other => {
            return Err(format!(
                "png: unsupported color type {other} (palette PNGs: re-export as RGBA)"
            ));
        }
    };

    let mut zdata = Vec::new();
    for chunk in idat {
        zdata.extend_from_slice(chunk);
    }
    let raw = inflate(&zdata)?;

    let stride = width as usize * channels;
    let mut rgba = vec![0u8; width as usize * height as usize * 4];
    let mut prev = vec![0u8; stride];
    let mut line = vec![0u8; stride];
    let mut ro = 0usize;
    for y in 0..height as usize {
        let filter = *raw.get(ro).ok_or("png: truncated scanlines")?;
        ro += 1;
        for x in 0..stride {
            let cur = *raw.get(ro + x).ok_or("png: truncated scanlines")?;
            let a = if x >= channels { line[x - channels] } else { 0 };
            let b = prev[x];
            let c = if x >= channels { prev[x - channels] } else { 0 };
            let value = match filter {
                0 => cur,
                1 => cur.wrapping_add(a),
                2 => cur.wrapping_add(b),
                3 => cur.wrapping_add(((u16::from(a) + u16::from(b)) >> 1) as u8),
                4 => cur.wrapping_add(paeth(a, b, c)),
                other => return Err(format!("png: bad filter {other}")),
            };
            line[x] = value;
        }
        ro += stride;
        for x in 0..width as usize {
            let i = (y * width as usize + x) * 4;
            let s = x * channels;
            match color_type {
                0 => {
                    rgba[i] = line[s];
                    rgba[i + 1] = line[s];
                    rgba[i + 2] = line[s];
                    rgba[i + 3] = 255;
                }
                2 => {
                    rgba[i] = line[s];
                    rgba[i + 1] = line[s + 1];
                    rgba[i + 2] = line[s + 2];
                    rgba[i + 3] = 255;
                }
                4 => {
                    rgba[i] = line[s];
                    rgba[i + 1] = line[s];
                    rgba[i + 2] = line[s];
                    rgba[i + 3] = line[s + 1];
                }
                _ => {
                    rgba[i] = line[s];
                    rgba[i + 1] = line[s + 1];
                    rgba[i + 2] = line[s + 2];
                    rgba[i + 3] = line[s + 3];
                }
            }
        }
        prev.copy_from_slice(&line);
    }
    Ok(DecodedImage {
        width,
        height,
        rgba,
    })
}

fn paeth(a: u8, b: u8, c: u8) -> u8 {
    let p = i32::from(a) + i32::from(b) - i32::from(c);
    let pa = (p - i32::from(a)).abs();
    let pb = (p - i32::from(b)).abs();
    let pc = (p - i32::from(c)).abs();
    if pa <= pb && pa <= pc {
        a
    } else if pb <= pc {
        b
    } else {
        c
    }
}

fn inflate(zdata: &[u8]) -> Result<Vec<u8>, String> {
    use std::io::Read;
    let mut out = Vec::new();
    flate2::read::ZlibDecoder::new(zdata)
        .read_to_end(&mut out)
        .map_err(|error| format!("png: inflate failed ({error})"))?;
    Ok(out)
}

/// `img.FLAG_LINEAR`, for `images.json`'s `linear`.
pub const IMG_FLAG_LINEAR: u8 = img::FLAG_LINEAR;
