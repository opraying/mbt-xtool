//! Bitmap faces: `compiler/bitmap-font.ts`. A `.bits` file is one glyph per
//! block, `#` is ink and `.` is empty; the bake writes the same FONT ATLAS
//! blob an outline font produces, so the runtime has one format.
//!
//! ```text
//! spacing 1
//! caps 1
//! glyph A
//! .###.
//! #...#
//! cp 34
//! .#.#.
//! ```

use super::wire::font_atlas::{CMAP_ENTRY_SIZE, FLAG_BOLD, HEADER_SIZE, MAGIC, VERSION};

/// U+FFFD: the codepoint that resolves to gid 0 (tofu).
const TOFU: u32 = 0xfffd;

/// The atlas a slot's text style binds, and what it holds.
#[derive(Clone, Debug)]
pub struct BakedAtlas {
    pub slot: u32,
    pub px: u32,
    pub bold: bool,
    pub raster_density: u32,
    pub bytes: Vec<u8>,
    pub glyph_count: u32,
    pub cell_w: u32,
    pub cell_h: u32,
    pub coverage_w: u32,
    pub coverage_h: u32,
}

struct BitGlyph {
    cp: u32,
    rows: Vec<String>,
    advance: u32,
}

/// Bake one slot from a `.bits` source at 1 sample per logical pixel.
///
/// # Errors
/// When the source has no glyphs, a bad line, or a cell over 255px.
pub fn bake_bitmap_slot(
    source: &str,
    slot: u32,
    bold: bool,
    px: u32,
) -> Result<BakedAtlas, String> {
    let parsed = parse_bits(source)?;
    let glyphs = parsed.glyphs;
    let scale = parsed.scale;
    let cell_w = glyphs
        .iter()
        .map(|glyph| {
            glyph
                .rows
                .iter()
                .map(|row| row.chars().count() as u32)
                .max()
                .unwrap_or(1)
                .max(1)
                * scale
        })
        .max()
        .unwrap_or(1)
        .max(1);
    let cell_h = glyphs
        .iter()
        .map(|glyph| glyph.rows.len() as u32 * scale)
        .max()
        .unwrap_or(1)
        .max(1);
    if cell_w > 255 || cell_h > 255 {
        return Err("Verx bitmap font: cell exceeds 255px".to_owned());
    }
    let glyph_count = glyphs.len() as u32 + 1;
    let cell_bytes = (cell_w * cell_h) as usize;
    let mut out = vec![
        0u8;
        HEADER_SIZE
            + glyph_count as usize * CMAP_ENTRY_SIZE
            + glyph_count as usize * cell_bytes
    ];
    let line_height = (cell_h + parsed.spacing * scale).min(255);
    out[0..4].copy_from_slice(&MAGIC.to_le_bytes());
    out[4..6].copy_from_slice(&VERSION.to_le_bytes());
    out[6..8].copy_from_slice(&(glyph_count as u16).to_le_bytes());
    out[8] = cell_w as u8;
    out[9] = cell_h as u8;
    out[10] = (cell_h - 1) as u8;
    out[11] = line_height as u8;
    out[12] = slot as u8;
    out[13] = if bold { FLAG_BOLD } else { 0 };
    out[14] = 1;

    let mut entries: Vec<(u32, u32, u32)> = glyphs
        .iter()
        .enumerate()
        .map(|(index, glyph)| (glyph.cp, index as u32 + 1, glyph.advance))
        .collect();
    entries.push((TOFU, 0, cell_w.min(255)));
    entries.sort_by_key(|entry| entry.0);
    let mut offset = HEADER_SIZE;
    for (cp, gid, advance) in &entries {
        out[offset..offset + 4].copy_from_slice(&cp.to_le_bytes());
        out[offset + 4..offset + 6].copy_from_slice(&(*gid as u16).to_le_bytes());
        out[offset + 6] = *advance as u8;
        offset += CMAP_ENTRY_SIZE;
    }
    let coverage = HEADER_SIZE + glyph_count as usize * CMAP_ENTRY_SIZE;
    out[coverage..coverage + cell_bytes].copy_from_slice(&tofu(cell_w, cell_h));
    for (index, glyph) in glyphs.iter().enumerate() {
        let at = coverage + (index + 1) * cell_bytes;
        out[at..at + cell_bytes].copy_from_slice(&paint(&glyph.rows, cell_w, cell_h, scale));
    }
    Ok(BakedAtlas {
        slot,
        px,
        bold,
        raster_density: 1,
        bytes: out,
        glyph_count,
        cell_w,
        cell_h,
        coverage_w: cell_w,
        coverage_h: cell_h,
    })
}

struct ParsedBits {
    spacing: u32,
    scale: u32,
    glyphs: Vec<BitGlyph>,
}

fn parse_bits(source: &str) -> Result<ParsedBits, String> {
    let mut spacing = 1u32;
    let mut scale = 1u32;
    let mut caps = false;
    let mut glyphs: Vec<BitGlyph> = Vec::new();
    let mut seen: Vec<u32> = Vec::new();
    let lines: Vec<&str> = source
        .split('\n')
        .map(|line| line.trim_end_matches('\r'))
        .collect();
    let mut index = 0usize;
    while index < lines.len() {
        let line = lines[index];
        if let Some(rest) = line.strip_prefix("spacing ") {
            spacing = rest
                .parse()
                .map_err(|_| format!("Verx bitmap font: bad spacing ({line})"))?;
            index += 1;
            continue;
        }
        if line == "caps 1" {
            caps = true;
            index += 1;
            continue;
        }
        if let Some(rest) = line.strip_prefix("scale ") {
            if let Ok(next) = rest.parse::<u32>() {
                if (1..=4).contains(&next) {
                    scale = next;
                }
            }
            index += 1;
            continue;
        }
        if line.starts_with("fallback ") || line.is_empty() || line.starts_with('#') {
            index += 1;
            continue;
        }
        let cp = if let Some(rest) = line.strip_prefix("cp ") {
            Some(
                rest.parse::<u32>()
                    .map_err(|_| format!("Verx bitmap font: bad cp ({line})"))?,
            )
        } else if let Some(key) = line.strip_prefix("glyph ") {
            let mut chars = key.chars();
            let first = chars.next();
            if first.is_none() || chars.next().is_some() {
                return Err(format!(
                    "Verx bitmap font: glyph key must be one character ({line})"
                ));
            }
            first.map(|c| c as u32)
        } else {
            return Err(format!("Verx bitmap font: bad line {line}"));
        };
        index += 1;
        let mut rows: Vec<String> = Vec::new();
        while index < lines.len() && !lines[index].is_empty() {
            rows.push(lines[index].to_owned());
            index += 1;
        }
        if let Some(cp) = cp {
            add(&mut glyphs, &mut seen, cp, rows, spacing, scale);
        }
    }
    if caps {
        let upper: Vec<(u32, Vec<String>)> = glyphs
            .iter()
            .filter(|glyph| (0x41..=0x5a).contains(&glyph.cp))
            .map(|glyph| (glyph.cp + 0x20, glyph.rows.clone()))
            .collect();
        for (cp, rows) in upper {
            add(&mut glyphs, &mut seen, cp, rows, spacing, scale);
        }
    }
    if glyphs.is_empty() {
        return Err("Verx bitmap font: no glyphs".to_owned());
    }
    Ok(ParsedBits {
        spacing,
        scale,
        glyphs,
    })
}

fn add(
    glyphs: &mut Vec<BitGlyph>,
    seen: &mut Vec<u32>,
    cp: u32,
    rows: Vec<String>,
    spacing: u32,
    scale: u32,
) {
    if seen.contains(&cp) || rows.is_empty() {
        return;
    }
    seen.push(cp);
    let width = rows
        .iter()
        .map(|row| row.chars().count() as u32)
        .max()
        .unwrap_or(0);
    glyphs.push(BitGlyph {
        cp,
        rows,
        advance: ((width + spacing) * scale).min(255),
    });
}

fn paint(rows: &[String], cell_w: u32, cell_h: u32, scale: u32) -> Vec<u8> {
    let mut out = vec![0u8; (cell_w * cell_h) as usize];
    for (y, row) in rows.iter().enumerate() {
        for (x, ch) in row.chars().enumerate() {
            if ch != '#' {
                continue;
            }
            for dy in 0..scale {
                let py = y as u32 * scale + dy;
                if py >= cell_h {
                    continue;
                }
                for dx in 0..scale {
                    let px = x as u32 * scale + dx;
                    if px < cell_w {
                        out[(py * cell_w + px) as usize] = 255;
                    }
                }
            }
        }
    }
    out
}

fn tofu(cell_w: u32, cell_h: u32) -> Vec<u8> {
    let mut out = vec![0u8; (cell_w * cell_h) as usize];
    for y in 0..cell_h {
        for x in 0..cell_w {
            let edge = x == 0 || y == 0 || x == cell_w - 1 || y == cell_h - 1;
            if edge {
                out[(y * cell_w + x) as usize] = 255;
            }
        }
    }
    out
}
