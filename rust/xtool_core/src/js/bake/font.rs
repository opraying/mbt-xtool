//! Outline fonts: `compiler/bake-font.ts`. Inter (and any TrueType/CFF face)
//! is flattened to polylines and scanline-filled into a FONT ATLAS blob.
//!
//! The TypeScript is the source of truth for every metric: the arithmetic here
//! mirrors it operation for operation so the bytes are identical.

use super::wire::font_atlas::{CMAP_ENTRY_SIZE, FLAG_BOLD, HEADER_SIZE, MAGIC, VERSION};
use ttf_parser::OutlineBuilder;

use super::bitmap::BakedAtlas;

/// U+FFFD: the codepoint that resolves to gid 0 (tofu).
const TOFU_CODEPOINT: u32 = 0xfffd;
/// Curve subdivisions per segment at density 1.
const CURVE_STEPS: usize = 8;
/// Horizontal subpixel samples per pixel.
const SS_X: usize = 9;
/// Vertical samples per pixel.
const SS_Y: usize = 3;

/// A parsed TrueType / OpenType face.
pub struct Face {
    bytes: Vec<u8>,
}

impl Face {
    /// Parse a font file.
    ///
    /// # Errors
    /// When the bytes are not a font this can read.
    pub fn parse(bytes: &[u8]) -> Result<Face, String> {
        ttf_parser::Face::parse(bytes, 0)
            .map_err(|error| format!("Verx bake-font: cannot parse face: {error}"))?;
        Ok(Face {
            bytes: bytes.to_vec(),
        })
    }
}

/// One command of an opentype path, already scaled into y-down px space.
#[derive(Clone, Copy)]
enum Cmd {
    Move(f64, f64),
    Line(f64, f64),
    Quad(f64, f64, f64, f64),
    Cubic(f64, f64, f64, f64, f64, f64),
}

/// Collects `ttf-parser` outline callbacks the way `opentype.js`'s
/// `Glyph.getPath(x, y, px)` builds a path: `x + px_x * scale`,
/// `y + -px_y * scale` with `scale = 1/unitsPerEm * px`.
struct PathBuilder {
    scale: f64,
    x0: f64,
    y0: f64,
    cmds: Vec<Cmd>,
}

impl PathBuilder {
    fn new(scale: f64, x0: f64, y0: f64) -> Self {
        PathBuilder {
            scale,
            x0,
            y0,
            cmds: Vec::new(),
        }
    }

    #[inline]
    fn map(&self, x: f32, y: f32) -> (f64, f64) {
        (
            self.x0 + f64::from(x) * self.scale,
            self.y0 + -(f64::from(y)) * self.scale,
        )
    }
}

impl OutlineBuilder for PathBuilder {
    fn move_to(&mut self, x: f32, y: f32) {
        let (px, py) = self.map(x, y);
        self.cmds.push(Cmd::Move(px, py));
    }

    fn line_to(&mut self, x: f32, y: f32) {
        let (px, py) = self.map(x, y);
        self.cmds.push(Cmd::Line(px, py));
    }

    fn quad_to(&mut self, x1: f32, y1: f32, x: f32, y: f32) {
        let (ax, ay) = self.map(x1, y1);
        let (px, py) = self.map(x, y);
        self.cmds.push(Cmd::Quad(ax, ay, px, py));
    }

    fn curve_to(&mut self, x1: f32, y1: f32, x2: f32, y2: f32, x: f32, y: f32) {
        let (ax, ay) = self.map(x1, y1);
        let (bx, by) = self.map(x2, y2);
        let (px, py) = self.map(x, y);
        self.cmds.push(Cmd::Cubic(ax, ay, bx, by, px, py));
    }

    fn close(&mut self) {
        // opentype.js drops the `Z` command (fill fonts have no stroke);
        // `flatten` closes contours at `M` boundaries and at the end.
    }
}

/// `Math.round`: halves round toward +∞.
#[inline]
fn js_round(x: f64) -> f64 {
    (x + 0.5).floor()
}

/// Flatten a scaled opentype path into closed contours (y-down px space).
fn flatten(cmds: &[Cmd], curve_steps: usize) -> Vec<Vec<(f64, f64)>> {
    let mut contours: Vec<Vec<(f64, f64)>> = Vec::new();
    let mut cur: Vec<(f64, f64)> = Vec::new();
    let mut sx = 0.0f64;
    let mut sy = 0.0f64;
    let mut cx = 0.0f64;
    let mut cy = 0.0f64;
    let steps = curve_steps as f64;

    macro_rules! close {
        () => {
            if cur.len() > 1 {
                let first = cur[0];
                let last = cur[cur.len() - 1];
                if first.0 != last.0 || first.1 != last.1 {
                    cur.push(first);
                }
                contours.push(std::mem::take(&mut cur));
            } else {
                cur.clear();
            }
        };
    }

    for cmd in cmds {
        match *cmd {
            Cmd::Move(x, y) => {
                close!();
                sx = x;
                cx = x;
                sy = y;
                cy = y;
                cur.push((cx, cy));
            }
            Cmd::Line(x, y) => {
                cx = x;
                cy = y;
                cur.push((cx, cy));
            }
            Cmd::Quad(x1, y1, x, y) => {
                for i in 1..=curve_steps {
                    let t = i as f64 / steps;
                    let u = 1.0 - t;
                    cur.push((
                        u * u * cx + 2.0 * u * t * x1 + t * t * x,
                        u * u * cy + 2.0 * u * t * y1 + t * t * y,
                    ));
                }
                cx = x;
                cy = y;
            }
            Cmd::Cubic(x1, y1, x2, y2, x, y) => {
                for i in 1..=curve_steps {
                    let t = i as f64 / steps;
                    let u = 1.0 - t;
                    cur.push((
                        u * u * u * cx
                            + 3.0 * u * u * t * x1
                            + 3.0 * u * t * t * x2
                            + t * t * t * x,
                        u * u * u * cy
                            + 3.0 * u * u * t * y1
                            + 3.0 * u * t * t * y2
                            + t * t * t * y,
                    ));
                }
                cx = x;
                cy = y;
            }
        }
    }
    let _ = (sx, sy);
    close!();
    contours
}

/// Rasterize contours into a grayscale coverage cell by horizontally-biased
/// supersampling with a nonzero-winding scanline fill.
fn rasterize(contours: &[Vec<(f64, f64)>], cell_w: usize, cell_h: usize) -> Vec<u8> {
    let mut out = vec![0u8; cell_h * cell_w];
    if contours.is_empty() {
        return out;
    }
    let sw = (cell_w * SS_X) as f64;
    let samples_per_pixel = (SS_X * SS_Y) as f64;
    let mut counts = vec![0u32; cell_w];
    let mut edges: Vec<(f64, i32)> = Vec::new();
    for row in 0..cell_h {
        counts.fill(0);
        for sub in 0..SS_Y {
            let y = row as f64 + (sub as f64 + 0.5) / SS_Y as f64;
            edges.clear();
            for c in contours {
                for i in 0..c.len() - 1 {
                    let p0 = c[i];
                    let p1 = c[i + 1];
                    if p0.1 <= y && p1.1 > y {
                        edges.push((p0.0 + (y - p0.1) * (p1.0 - p0.0) / (p1.1 - p0.1), 1));
                    } else if p1.1 <= y && p0.1 > y {
                        edges.push((p0.0 + (y - p0.1) * (p1.0 - p0.0) / (p1.1 - p0.1), -1));
                    }
                }
            }
            if edges.len() < 2 {
                continue;
            }
            edges.sort_by(|a, b| a.0.partial_cmp(&b.0).unwrap_or(std::cmp::Ordering::Equal));
            let mut wind = 0i32;
            let mut span_x = 0.0f64;
            for &(ex, w) in &edges {
                let prev = wind;
                wind += w;
                if prev == 0 && wind != 0 {
                    span_x = ex;
                } else if prev != 0 && wind == 0 {
                    let mut s0 = (span_x * SS_X as f64 - 0.5).ceil();
                    let mut s1 = (ex * SS_X as f64 - 0.5).floor();
                    if s0 < 0.0 {
                        s0 = 0.0;
                    }
                    if s1 >= sw {
                        s1 = sw - 1.0;
                    }
                    let mut s = s0 as i64;
                    let s1 = s1 as i64;
                    while s <= s1 {
                        let center = (s as f64 + 0.5) / SS_X as f64;
                        if center >= span_x && center < ex {
                            counts[(s / SS_X as i64) as usize] += 1;
                        }
                        s += 1;
                    }
                }
            }
        }
        for x in 0..cell_w {
            out[row * cell_w + x] =
                js_round(f64::from(counts[x]) * 255.0 / samples_per_pixel) as u8;
        }
    }
    out
}

/// Hollow tofu box coverage cell for gid 0. Returns `[coverage, advance]`.
fn tofu(cell_w: usize, cell_h: usize, baseline: f64, px: u32, density: usize) -> (Vec<u8>, u32) {
    let coverage_w = cell_w * density;
    let coverage_h = cell_h * density;
    let mut out = vec![0u8; coverage_h * coverage_w];
    let w = 4i64.max((cell_w as i64).min(js_round(f64::from(px) * 0.55) as i64));
    let h = 5i64.max(js_round(f64::from(px) * 0.7) as i64);
    let y1 = (coverage_h as i64 - 1).min(baseline as i64 * density as i64 - 1);
    let y0 = 0i64.max(y1 - h * density as i64 + 1);
    let x0 = 0i64;
    let x1 = w * density as i64 - 1;
    for inset in 0..density as i64 {
        for x in (x0 + inset)..=(x1 - inset) {
            out[(y0 + inset) as usize * coverage_w + x as usize] = 255;
            out[(y1 - inset) as usize * coverage_w + x as usize] = 255;
        }
        for y in (y0 + inset)..=(y1 - inset) {
            out[y as usize * coverage_w + (x0 + inset) as usize] = 255;
            out[y as usize * coverage_w + (x1 - inset) as usize] = 255;
        }
    }
    let advance = 255i64.min(w + 2) as u32;
    (out, advance)
}

struct Glyph {
    cp: u32,
    contours: Vec<Vec<(f64, f64)>>,
    advance: u32,
    max_x: f64,
    xoff: u32,
}

/// Bake one slot's FONT ATLAS blob.
///
/// # Errors
/// When `density` is out of range or the atlas does not fit.
pub fn bake_slot(
    face: &Face,
    slot: u32,
    px: u32,
    bold: bool,
    chars: &[u32],
    density: u32,
    fallbacks: &[&Face],
) -> Result<BakedAtlas, String> {
    if !(1..=255).contains(&density) {
        return Err(format!(
            "Verx bake-font: rasterDensity must be an integer from 1 through 255, got {density}"
        ));
    }
    let raster_density = density as usize;

    let font = ttf_parser::Face::parse(&face.bytes, 0)
        .map_err(|error| format!("Verx bake-font: cannot parse face: {error}"))?;
    let fallback_faces: Vec<ttf_parser::Face<'_>> = fallbacks
        .iter()
        .map(|f| {
            ttf_parser::Face::parse(&f.bytes, 0)
                .map_err(|error| format!("Verx bake-font: cannot parse fallback: {error}"))
        })
        .collect::<Result<_, _>>()?;

    let upm = f64::from(font.units_per_em());
    let scale = f64::from(px) / upm;
    let hhea = font.tables().hhea;
    let ascent = f64::from(hhea.ascender) * scale;
    let descent = -(f64::from(hhea.descender)) * scale; // positive px below baseline
    let baseline = js_round(ascent);
    let cell_h = 255.0f64.min(1.0f64.max(baseline + descent.ceil()));
    let line_gap = f64::from(hhea.line_gap) * scale;
    let line_height = 255.0f64.min(js_round(ascent + descent + line_gap));

    let mut glyphs: Vec<Glyph> = Vec::new();
    for &cp in chars {
        if cp == TOFU_CODEPOINT {
            continue; // reserved for gid 0
        }
        let Some(ch) = char::from_u32(cp) else {
            continue;
        };
        // The slot's own face first; a codepoint it does not map comes from the
        // first fallback that does.
        let mut gi = font.glyph_index(ch).map_or(0u16, |g| g.0);
        let mut source = 0usize; // 0 = slot face, i+1 = fallback i
        if gi == 0 {
            for (i, ff) in fallback_faces.iter().enumerate() {
                let candidate = ff.glyph_index(ch).map_or(0u16, |g| g.0);
                if candidate > 0 {
                    source = i + 1;
                    gi = candidate;
                    break;
                }
            }
        }
        if gi == 0 {
            continue;
        }
        let (src_face, src_upm) = if source == 0 {
            (&font, upm)
        } else {
            let ff = &fallback_faces[source - 1];
            (ff, f64::from(ff.units_per_em()))
        };
        let source_scale = if source == 0 {
            scale
        } else {
            f64::from(px) / src_upm
        };
        let glyph_id = ttf_parser::GlyphId(gi);
        let advance_units = f64::from(src_face.glyph_hor_advance(glyph_id).unwrap_or(0));
        let advance = 0.0f64.max(255.0f64.min(js_round(advance_units * source_scale))) as u32;

        let path_scale = (1.0 / src_upm) * f64::from(px);
        let mut builder = PathBuilder::new(path_scale, 0.0, baseline);
        src_face.outline_glyph(glyph_id, &mut builder);

        // Metric bounds come from the density-1 flattening regardless of the
        // raster density, so the logical cell metrics never move.
        let metric_contours = flatten(&builder.cmds, CURVE_STEPS);
        let mut min_x = 0.0f64;
        let mut max_x = 0.0f64;
        for c in &metric_contours {
            for p in c {
                if p.0 > max_x {
                    max_x = p.0;
                }
                if p.0 < min_x {
                    min_x = p.0;
                }
            }
        }
        let xoff = 255.0f64.min((0.0f64.max(-min_x)).ceil());
        max_x += xoff;

        let mut contours = if raster_density == 1 {
            metric_contours
        } else {
            flatten(&builder.cmds, CURVE_STEPS * raster_density)
        };
        for c in &mut contours {
            for p in c.iter_mut() {
                p.0 = (p.0 + xoff) * raster_density as f64;
                p.1 *= raster_density as f64;
            }
        }
        glyphs.push(Glyph {
            cp,
            contours,
            advance,
            max_x,
            xoff: xoff as u32,
        });
    }

    let tofu_w = 4i64.max(js_round(f64::from(px) * 0.55) as i64);
    let mut cell_w = tofu_w;
    for g in &glyphs {
        cell_w = cell_w.max(g.max_x.ceil() as i64);
    }
    let cell_w = cell_w.clamp(1, 255) as u32;

    // gid 0 = tofu; gid k+1 = k-th glyph (chars arrive sorted ascending)
    let glyph_count = (glyphs.len() + 1) as u32;
    if glyph_count > 0xffff {
        return Err("Verx bake-font: too many glyphs".to_owned());
    }
    let coverage_w = cell_w * raster_density as u32;
    let coverage_h = cell_h as u32 * raster_density as u32;
    let cell_bytes = coverage_h as usize * coverage_w as usize;
    let size =
        HEADER_SIZE + glyph_count as usize * CMAP_ENTRY_SIZE + glyph_count as usize * cell_bytes;
    let mut out = vec![0u8; size];

    out[0..4].copy_from_slice(&MAGIC.to_le_bytes());
    out[4..6].copy_from_slice(&VERSION.to_le_bytes());
    out[6..8].copy_from_slice(&(glyph_count as u16).to_le_bytes());
    out[8] = cell_w as u8;
    out[9] = cell_h as u8;
    out[10] = baseline as u8;
    out[11] = line_height as u8;
    out[12] = slot as u8;
    out[13] = if bold { FLAG_BOLD } else { 0 };
    out[14] = raster_density as u8;
    // 15 reserved

    // cmap sorted ascending by codepoint; tofu's U+FFFD entry is spliced in.
    struct Entry {
        cp: u32,
        gid: u16,
        advance: u8,
        xoff: u8,
    }
    let mut entries: Vec<Entry> = glyphs
        .iter()
        .enumerate()
        .map(|(i, g)| Entry {
            cp: g.cp,
            gid: (i + 1) as u16,
            advance: g.advance as u8,
            xoff: g.xoff as u8,
        })
        .collect();
    let (tofu_coverage, tofu_advance) = tofu(
        cell_w as usize,
        cell_h as usize,
        baseline,
        px,
        raster_density,
    );
    entries.push(Entry {
        cp: TOFU_CODEPOINT,
        gid: 0,
        advance: tofu_advance as u8,
        xoff: 0,
    });
    entries.sort_by_key(|e| e.cp);
    let mut o = HEADER_SIZE;
    for e in &entries {
        out[o..o + 4].copy_from_slice(&e.cp.to_le_bytes());
        out[o + 4..o + 6].copy_from_slice(&e.gid.to_le_bytes());
        out[o + 6] = e.advance;
        out[o + 7] = e.xoff;
        o += CMAP_ENTRY_SIZE;
    }

    // coverage region, indexed by gid
    let coverage_off = HEADER_SIZE + glyph_count as usize * CMAP_ENTRY_SIZE;
    out[coverage_off..coverage_off + cell_bytes].copy_from_slice(&tofu_coverage); // gid 0
    for (i, g) in glyphs.iter().enumerate() {
        let cell = rasterize(&g.contours, coverage_w as usize, coverage_h as usize);
        let at = coverage_off + (i + 1) * cell_bytes;
        out[at..at + cell_bytes].copy_from_slice(&cell);
    }

    Ok(BakedAtlas {
        slot,
        px,
        bold,
        raster_density: density,
        bytes: out,
        glyph_count,
        cell_w,
        cell_h: cell_h as u32,
        coverage_w,
        coverage_h,
    })
}

#[cfg(test)]
mod cff_tests {
    use super::*;
    use ttf_parser::GlyphId;

    /// Counts subpaths whose end point still differs from the start before
    /// `flatten`'s terminal `close!()`, matching the old opentype `implicit` counter.
    fn terminal_implicit_closes(cmds: &[Cmd]) -> usize {
        let mut cur: Vec<(f64, f64)> = Vec::new();
        let mut implicit = 0usize;

        let mut close = |cur: &mut Vec<(f64, f64)>| {
            if cur.len() > 1 {
                let first = cur[0];
                let last = cur[cur.len() - 1];
                if first.0 != last.0 || first.1 != last.1 {
                    implicit += 1;
                }
            }
            cur.clear();
        };

        for cmd in cmds {
            match *cmd {
                Cmd::Move(x, y) => {
                    close(&mut cur);
                    cur.push((x, y));
                }
                Cmd::Line(x, y) => cur.push((x, y)),
                Cmd::Quad(_, _, x, y) | Cmd::Cubic(_, _, _, _, x, y) => cur.push((x, y)),
            }
        }
        close(&mut cur);
        implicit
    }

    fn flatten_open_ends(cmds: &[Cmd], curve_steps: usize) -> Vec<Vec<(f64, f64)>> {
        let mut contours: Vec<Vec<(f64, f64)>> = Vec::new();
        let mut cur: Vec<(f64, f64)> = Vec::new();
        let steps = curve_steps as f64;

        for cmd in cmds {
            match *cmd {
                Cmd::Move(x, y) => {
                    if cur.len() > 1 {
                        contours.push(std::mem::take(&mut cur));
                    } else {
                        cur.clear();
                    }
                    cur.push((x, y));
                }
                Cmd::Line(x, y) => cur.push((x, y)),
                Cmd::Quad(x1, y1, x, y) => {
                    let (mut cx, mut cy) = cur.last().copied().unwrap_or((0.0, 0.0));
                    for i in 1..=curve_steps {
                        let t = i as f64 / steps;
                        let u = 1.0 - t;
                        cur.push((
                            u * u * cx + 2.0 * u * t * x1 + t * t * x,
                            u * u * cy + 2.0 * u * t * y1 + t * t * y,
                        ));
                    }
                    cx = x;
                    cy = y;
                    let _ = (cx, cy);
                }
                Cmd::Cubic(x1, y1, x2, y2, x, y) => {
                    let (mut cx, mut cy) = cur.last().copied().unwrap_or((0.0, 0.0));
                    for i in 1..=curve_steps {
                        let t = i as f64 / steps;
                        let u = 1.0 - t;
                        cur.push((
                            u * u * u * cx
                                + 3.0 * u * u * t * x1
                                + 3.0 * u * t * t * x2
                                + t * t * t * x,
                            u * u * u * cy
                                + 3.0 * u * u * t * y1
                                + 3.0 * u * t * t * y2
                                + t * t * t * y,
                        ));
                    }
                    cx = x;
                    cy = y;
                    let _ = (cx, cy, x1, y1, x2, y2);
                }
            }
        }
        if cur.len() > 1 {
            contours.push(cur);
        }
        contours
    }

    fn outline_cmds(face: &ttf_parser::Face<'_>, gid: u16, px: u32) -> Vec<Cmd> {
        let scale = f64::from(px) / f64::from(face.units_per_em());
        let ascent = f64::from(face.tables().hhea.ascender) * scale;
        let baseline = js_round(ascent);
        let mut builder = PathBuilder::new((1.0 / f64::from(face.units_per_em())) * f64::from(px), 0.0, baseline);
        face.outline_glyph(GlyphId(gid), &mut builder);
        builder.cmds
    }

    #[test]
    fn noto_cjk_demo_fixture_requires_terminal_implicit_closes() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("..");
        let Ok(bytes) = std::fs::read(root.join("assets/fonts/NotoSansCJK-Demo.otf")) else {
            return;
        };
        let face = ttf_parser::Face::parse(&bytes, 0).unwrap();
        let codepoints = [
            0x6c17_u32, 0x8feb, 0xff21, 0xff11, 0x20bb7, // 気迫Ａ１𠮷
        ];
        let mut implicit = 0usize;
        for cp in codepoints {
            let ch = char::from_u32(cp).unwrap();
            let gid = face.glyph_index(ch).map_or(0, |g| g.0);
            assert!(gid > 0, "U+{cp:04X} missing from demo font");
            implicit += terminal_implicit_closes(&outline_cmds(&face, gid, 16));
        }
        assert!(
            implicit > 0,
            "expected CFF outlines omitting terminal close in demo fixture"
        );
    }

    #[test]
    fn terminal_implicit_close_changes_raster_coverage() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("..");
        let Ok(bytes) = std::fs::read(root.join("assets/fonts/NotoSansCJK-Demo.otf")) else {
            return;
        };
        let face = ttf_parser::Face::parse(&bytes, 0).unwrap();
        let gid = face.glyph_index('気').map_or(0, |g| g.0);
        assert!(gid > 0);
        let cmds = outline_cmds(&face, gid, 16);
        assert!(terminal_implicit_closes(&cmds) > 0, "fixture must need implicit close");
        let closed = flatten(&cmds, CURVE_STEPS);
        let open = flatten_open_ends(&cmds, CURVE_STEPS);
        let w = 24usize;
        let h = 24usize;
        let full = rasterize(&closed, w, h);
        let partial = rasterize(&open, w, h);
        assert_ne!(full, partial, "omitting terminal close must change coverage");
        assert!(full.iter().any(|&v| v > 0), "closed contour should rasterize ink");
    }
}
