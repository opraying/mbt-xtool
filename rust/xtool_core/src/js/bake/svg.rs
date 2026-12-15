//! SVG rasterizer: `compiler/bake-svg.ts`.
//!
//! Paints `circle`, `ellipse`, `rect` (rx/ry), `line`, `polyline`, `polygon`,
//! and `path` (`M L H V C S Q T A Z`) in document order. Transforms on `<g>`,
//! `<a>`, `<switch>`, nested `<svg>`, and the shape itself (translate, scale,
//! rotate, skewX, skewY, matrix) apply to that subtree. `fill`, `stroke`,
//! `stroke-width`, `stroke-linecap`, `stroke-linejoin`, `stroke-miterlimit`,
//! `fill-opacity`, `stroke-opacity`, and `fill-rule` inherit. `fill="hole"`
//! subtracts coverage.
//!
//! The root `viewBox` maps onto `width` and `height`; a missing width or height
//! uses the `viewBox` size. `rasterDensity` multiplies the bitmap; SVG
//! coordinates stay in user space. Group opacity multiplies each child, and the
//! group is not an isolated layer. Edges are supersampled 4x into
//! straight-alpha RGBA.
//!
//! Unsupported, exactly as in the TypeScript: gradients, patterns, filters,
//! masks, clip paths, text, markers, CSS classes, and `<use>`. A
//! `stroke-dasharray`, or a `fill`/`stroke` of `url(...)`, fails the bake rather
//! than approximating.

use std::collections::HashMap;
use std::f64::consts::PI;

use super::DecodedImage;

/// Supersample factor along each axis.
const SVG_SUPERSAMPLE: usize = 4;
/// Line segments per cubic Bezier.
const CURVE_STEPS: usize = 16;

type Pt = [f64; 2];
/// `a b c d e f`: `x' = a*x + c*y + e`, `y' = b*x + d*y + f`.
type Mat = [f64; 6];

const IDENT: Mat = [1.0, 0.0, 0.0, 1.0, 0.0, 0.0];

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Linecap {
    Butt,
    Round,
    Square,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Linejoin {
    Miter,
    Round,
    Bevel,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum FillRule {
    Nonzero,
    EvenOdd,
}

#[derive(Clone)]
struct Paint {
    fill: String,
    stroke: String,
    stroke_width: f64,
    linecap: Linecap,
    linejoin: Linejoin,
    miter_limit: f64,
    fill_opacity: f64,
    stroke_opacity: f64,
    fill_rule: FillRule,
    visible: bool,
}

#[derive(Clone)]
struct Frame {
    mat: Mat,
    paint: Paint,
    group_opacity: f64,
}

struct Subpath {
    pts: Vec<Pt>,
    closed: bool,
}

enum Cover {
    Circle {
        cx: f64,
        cy: f64,
        r: f64,
    },
    Ellipse {
        cx: f64,
        cy: f64,
        rx: f64,
        ry: f64,
    },
    Rect {
        x: f64,
        y: f64,
        w: f64,
        h: f64,
    },
    Poly {
        contours: Vec<Vec<Pt>>,
        even_odd: bool,
    },
}

struct Shape {
    cover: Cover,
    hole: bool,
    rgba: [f64; 4],
    bbox: [f64; 4],
}

struct Seg {
    a: Pt,
    b: Pt,
    dx: f64,
    dy: f64,
    nx: f64,
    ny: f64,
}

// ---- JS numeric helpers ---------------------------------------------------------

/// `Math.round`: half rounds toward `+Infinity` (unlike `f64::round`).
fn js_round(x: f64) -> f64 {
    (x + 0.5).floor()
}

/// `Math.hypot(a, b)` as V8 computes it: scale by the larger magnitude, then
/// `sqrt(sum) * max`.
fn js_hypot(a: f64, b: f64) -> f64 {
    let mut max = a.abs();
    let bx = b.abs();
    if max < bx {
        max = bx;
    }
    if max == f64::INFINITY {
        return f64::INFINITY;
    }
    if max == 0.0 {
        return 0.0;
    }
    let x = a / max;
    let y = b / max;
    (x * x + y * y).sqrt() * max
}

/// `Number(s)`; empty and whitespace are `0`, bad input is `NaN`.
fn js_number(s: &str) -> f64 {
    let t = s.trim();
    if t.is_empty() {
        return 0.0;
    }
    match t {
        "Infinity" | "+Infinity" => return f64::INFINITY,
        "-Infinity" => return f64::NEG_INFINITY,
        _ => {}
    }
    let lower = t.to_ascii_lowercase();
    if lower.contains("inf") || lower.contains("nan") {
        return f64::NAN;
    }
    if let Some(hex) = t.strip_prefix("0x").or_else(|| t.strip_prefix("0X")) {
        return u64::from_str_radix(hex, 16).map_or(f64::NAN, |value| value as f64);
    }
    t.parse::<f64>().unwrap_or(f64::NAN)
}

/// `!(a > b)` for floats: true when `a` is not strictly greater, including NaN.
fn not_gt(a: f64, b: f64) -> bool {
    a.partial_cmp(&b) != Some(std::cmp::Ordering::Greater)
}

fn is_ws(b: u8) -> bool {
    b == b' ' || b == b'\t' || b == b'\n' || b == b'\r' || b == 0x0c || b == 0x0b
}

fn is_name_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b':' || b == b'_' || b == b'.' || b == b'-'
}

/// `String.split(/[\s,]+/)`: runs of whitespace or commas, keeping the empty
/// strings a leading or trailing separator produces.
fn split_ws_comma(s: &str) -> Vec<String> {
    let b = s.as_bytes();
    let mut out = Vec::new();
    let mut last = 0usize;
    let mut i = 0usize;
    while i < b.len() {
        if b[i] == b',' || is_ws(b[i]) {
            out.push(s[last..i].to_string());
            while i < b.len() && (b[i] == b',' || is_ws(b[i])) {
                i += 1;
            }
            last = i;
        } else {
            i += 1;
        }
    }
    out.push(s[last..].to_string());
    out
}

/// Whether `s` is exactly a JavaScript decimal number literal (no sign, dot
/// placement, or exponent beyond the length regex allows).
fn is_js_number_literal(s: &str) -> bool {
    let b = s.as_bytes();
    let mut i = 0usize;
    if i < b.len() && (b[i] == b'+' || b[i] == b'-') {
        i += 1;
    }
    let before = {
        let start = i;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
        }
        i - start
    };
    let mut after = 0usize;
    if i < b.len() && b[i] == b'.' {
        i += 1;
        let start = i;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
        }
        after = i - start;
    }
    if before + after == 0 {
        return false;
    }
    if i < b.len() && (b[i] == b'e' || b[i] == b'E') {
        let save = i;
        i += 1;
        if i < b.len() && (b[i] == b'+' || b[i] == b'-') {
            i += 1;
        }
        let start = i;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
        }
        if i == start {
            i = save;
        }
    }
    i == b.len()
}

/// The length regex `^number(px)?$` with the `i` flag.
fn length_number(raw: &str) -> Option<f64> {
    let t = raw.trim();
    let numpart = if t.len() >= 2 && t.as_bytes()[t.len() - 2..].eq_ignore_ascii_case(b"px") {
        &t[..t.len() - 2]
    } else {
        t
    };
    if !is_js_number_literal(numpart) {
        return None;
    }
    Some(js_number(numpart))
}

// ---- matrix ---------------------------------------------------------------------

fn mul(m1: Mat, m2: Mat) -> Mat {
    let [a1, b1, c1, d1, e1, f1] = m1;
    let [a2, b2, c2, d2, e2, f2] = m2;
    [
        a1 * a2 + c1 * b2,
        b1 * a2 + d1 * b2,
        a1 * c2 + c1 * d2,
        b1 * c2 + d1 * d2,
        a1 * e2 + c1 * f2 + e1,
        b1 * e2 + d1 * f2 + f1,
    ]
}

fn translate(x: f64, y: f64) -> Mat {
    [1.0, 0.0, 0.0, 1.0, x, y]
}

fn scale(x: f64, y: f64) -> Mat {
    [x, 0.0, 0.0, y, 0.0, 0.0]
}

fn apply_mat(m: &Mat, x: f64, y: f64) -> Pt {
    [m[0] * x + m[2] * y + m[4], m[1] * x + m[3] * y + m[5]]
}

fn build_op(name: &str, args: &[f64]) -> Mat {
    let get = |i: usize, d: f64| args.get(i).copied().unwrap_or(d);
    match name {
        "matrix" => [
            get(0, 1.0),
            get(1, 0.0),
            get(2, 0.0),
            get(3, 1.0),
            get(4, 0.0),
            get(5, 0.0),
        ],
        "translate" => translate(get(0, 0.0), get(1, 0.0)),
        "scale" => {
            let sx = get(0, 1.0);
            scale(sx, args.get(1).copied().unwrap_or(sx))
        }
        "rotate" => {
            let rad = get(0, 0.0) * PI / 180.0;
            let cos = rad.cos();
            let sin = rad.sin();
            let rot: Mat = [cos, sin, -sin, cos, 0.0, 0.0];
            let cx = get(1, 0.0);
            let cy = get(2, 0.0);
            if args.len() > 1 {
                mul(mul(translate(cx, cy), rot), translate(-cx, -cy))
            } else {
                rot
            }
        }
        "skewX" => {
            let t = (get(0, 0.0) * PI / 180.0).tan();
            [1.0, 0.0, t, 1.0, 0.0, 0.0]
        }
        _ => {
            let t = (get(0, 0.0) * PI / 180.0).tan();
            [1.0, t, 0.0, 1.0, 0.0, 0.0]
        }
    }
}

/// The next `name(...)` match at or after `i`, as `(name, content, after)`.
fn match_transform_fn(value: &str, i: usize) -> Option<(&'static str, &str, usize)> {
    let b = value.as_bytes();
    for name in ["matrix", "translate", "scale", "rotate", "skewX", "skewY"] {
        let after = i + name.len();
        if value[i..].starts_with(name) && b.get(after) == Some(&b'(') {
            if let Some(rel) = value[after + 1..].find(')') {
                let content = &value[after + 1..after + 1 + rel];
                return Some((name, content, after + 1 + rel + 1));
            }
        }
    }
    None
}

fn parse_transform(value: Option<&str>) -> Result<Mat, String> {
    let value = match value {
        Some(v) if !v.is_empty() => v,
        _ => return Ok(IDENT),
    };
    let mut m = IDENT;
    let mut i = 0usize;
    while i < value.len() {
        if let Some((name, content, next)) = match_transform_fn(value, i) {
            let args: Vec<f64> = split_ws_comma(content.trim())
                .into_iter()
                .filter(|s| !s.is_empty())
                .map(|s| js_number(&s))
                .collect();
            if args.iter().any(|n| !n.is_finite()) {
                return Err(format!("svg bake: invalid transform=\"{value}\""));
            }
            m = mul(m, build_op(name, &args));
            i = next;
            continue;
        }
        i += value[i..].chars().next().map_or(1, char::len_utf8);
    }
    Ok(m)
}

fn axis_scale(m: &Mat) -> Option<(f64, f64, f64, f64)> {
    if m[1].abs() > 1e-9 || m[2].abs() > 1e-9 {
        return None;
    }
    if m[0] <= 0.0 || m[3] <= 0.0 {
        return None;
    }
    Some((m[0], m[3], m[4], m[5]))
}

// ---- tags -----------------------------------------------------------------------

struct RawTag {
    name: String,
    closing: bool,
    self_closing: bool,
    attrs: HashMap<String, String>,
    end: usize,
}

fn local_name(raw: &str) -> String {
    match raw.rfind(':') {
        Some(i) => raw[i + 1..].to_lowercase(),
        None => raw.to_lowercase(),
    }
}

fn try_entity(value: &str, amp: usize) -> Option<(String, usize)> {
    let b = value.as_bytes();
    let mut i = amp + 1;
    if i >= b.len() {
        return None;
    }
    if b[i] == b'#' {
        i += 1;
        if i < b.len() && b[i] == b'x' {
            i += 1;
            let start = i;
            while i < b.len() && b[i].is_ascii_hexdigit() {
                i += 1;
            }
            if i == start || i >= b.len() || b[i] != b';' {
                return None;
            }
            let cp = u32::from_str_radix(&value[start..i], 16).ok()?;
            return Some((char::from_u32(cp)?.to_string(), i + 1));
        }
        let start = i;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
        }
        if i == start || i >= b.len() || b[i] != b';' {
            return None;
        }
        let cp = value[start..i].parse::<u32>().ok()?;
        return Some((char::from_u32(cp)?.to_string(), i + 1));
    }
    for (keyword, replacement) in [
        ("quot", '"'),
        ("amp", '&'),
        ("lt", '<'),
        ("gt", '>'),
        ("apos", '\''),
    ] {
        if value[i..].starts_with(keyword) {
            let end = i + keyword.len();
            if end < b.len() && b[end] == b';' {
                return Some((replacement.to_string(), end + 1));
            }
        }
    }
    None
}

fn decode_entities(value: &str) -> String {
    let mut out = String::new();
    let mut i = 0usize;
    while i < value.len() {
        match value[i..].find('&') {
            None => {
                out.push_str(&value[i..]);
                break;
            }
            Some(rel) => {
                let amp = i + rel;
                out.push_str(&value[i..amp]);
                if let Some((decoded, next)) = try_entity(value, amp) {
                    out.push_str(&decoded);
                    i = next;
                } else {
                    out.push('&');
                    i = amp + 1;
                }
            }
        }
    }
    out
}

fn skip_special(s: &str, i: usize) -> Option<usize> {
    if s[i..].starts_with("<!--") {
        return match s[i + 4..].find("-->") {
            Some(rel) => Some(i + 4 + rel + 3),
            None => Some(s.len()),
        };
    }
    if s[i..].starts_with("<?") {
        return match s[i + 2..].find("?>") {
            Some(rel) => Some(i + 2 + rel + 2),
            None => Some(s.len()),
        };
    }
    if s[i..].starts_with("<!") {
        let b = s.as_bytes();
        let mut j = i + 2;
        let mut bracket = 0i32;
        while j < b.len() {
            match b[j] {
                b'[' => bracket += 1,
                b']' => bracket -= 1,
                b'>' if bracket == 0 => return Some(j + 1),
                _ => {}
            }
            j += 1;
        }
        return Some(b.len());
    }
    None
}

fn read_tag(s: &str, lt: usize) -> Result<Option<RawTag>, String> {
    let b = s.as_bytes();
    if b.get(lt) != Some(&b'<') {
        return Ok(None);
    }
    if b.get(lt + 1) == Some(&b'!') || b.get(lt + 1) == Some(&b'?') {
        return Ok(None);
    }
    let mut i = lt + 1;
    let mut closing = false;
    if b.get(i) == Some(&b'/') {
        closing = true;
        i += 1;
    }
    let name_start = i;
    while i < b.len() && is_name_char(b[i]) {
        i += 1;
    }
    if i == name_start {
        return Ok(None);
    }
    let name = s[name_start..i].to_string();
    let mut attrs = HashMap::new();
    while i < b.len() && b[i] != b'>' {
        let loop_start = i;
        if b[i] == b'/' && b.get(i + 1) == Some(&b'>') {
            break;
        }
        if is_ws(b[i]) {
            i += 1;
            continue;
        }
        let key_start = i;
        while i < b.len() && is_name_char(b[i]) {
            i += 1;
        }
        let key = &s[key_start..i];
        while i < b.len() && is_ws(b[i]) {
            i += 1;
        }
        if b.get(i) != Some(&b'=') {
            if i == loop_start {
                i += 1;
            }
            continue;
        }
        i += 1;
        while i < b.len() && is_ws(b[i]) {
            i += 1;
        }
        let quote = b.get(i).copied();
        let val: String;
        if quote == Some(b'"') || quote == Some(b'\'') {
            let q = quote.unwrap();
            i += 1;
            match s[i..].find(q as char) {
                None => return Err("svg bake: unclosed attribute".to_string()),
                Some(rel) => {
                    val = s[i..i + rel].to_string();
                    i = i + rel + 1;
                }
            }
        } else {
            let value_start = i;
            while i < b.len() && !is_ws(b[i]) && b[i] != b'/' && b[i] != b'>' {
                i += 1;
            }
            val = s[value_start..i].to_string();
        }
        if !key.is_empty() {
            attrs.insert(key.to_string(), decode_entities(&val));
        }
    }
    let mut self_closing = false;
    if b.get(i) == Some(&b'/') {
        self_closing = true;
        i += 1;
    }
    if b.get(i) != Some(&b'>') {
        return Ok(None);
    }
    Ok(Some(RawTag {
        name,
        closing,
        self_closing,
        attrs,
        end: i + 1,
    }))
}

// ---- styles and paint -----------------------------------------------------------

fn parse_style(value: Option<&str>) -> HashMap<String, String> {
    let mut out = HashMap::new();
    let value = match value {
        Some(v) => v,
        None => return out,
    };
    for part in value.split(';') {
        let (key, val) = match part.find(':') {
            Some(colon) => (part[..colon].trim(), part[colon + 1..].trim()),
            None => continue,
        };
        if !key.is_empty() {
            out.insert(key.to_string(), val.to_string());
        }
    }
    out
}

fn merge_style(attrs: &HashMap<String, String>) -> HashMap<String, String> {
    let mut merged = attrs.clone();
    for (key, value) in parse_style(attrs.get("style").map(String::as_str)) {
        merged.insert(key, value);
    }
    merged
}

fn take<'a>(merged: &'a HashMap<String, String>, key: &str) -> Option<&'a str> {
    match merged.get(key) {
        Some(value) if value != "inherit" => Some(value.as_str()),
        _ => None,
    }
}

fn length_of(value: Option<&str>, name: &str) -> Result<Option<f64>, String> {
    match value {
        None => Ok(None),
        Some(v) => match length_number(v) {
            Some(n) => Ok(Some(n)),
            None => Err(format!("svg bake: unsupported {name}=\"{v}\"")),
        },
    }
}

fn required_length(value: Option<&str>, name: &str) -> Result<f64, String> {
    match length_of(value, name)? {
        Some(n) => Ok(n),
        None => Err(format!("svg bake: missing {name}")),
    }
}

fn unit_interval(value: Option<&str>, name: &str) -> Result<Option<f64>, String> {
    let v = match value {
        None | Some("inherit") => return Ok(None),
        Some(v) => v,
    };
    let n = js_number(v);
    if !n.is_finite() {
        return Err(format!("svg bake: invalid {name}=\"{v}\""));
    }
    Ok(Some(n.clamp(0.0, 1.0)))
}

fn parse_view_box(value: Option<&str>) -> Result<Option<[f64; 4]>, String> {
    let value = match value {
        Some(v) if !v.is_empty() => v,
        _ => return Ok(None),
    };
    let parts: Vec<f64> = split_ws_comma(value.trim())
        .iter()
        .map(|s| js_number(s))
        .collect();
    if parts.len() != 4
        || parts.iter().any(|n| !n.is_finite())
        || parts[2] == 0.0
        || parts[3] == 0.0
    {
        return Err(format!("svg bake: invalid viewBox=\"{value}\""));
    }
    Ok(Some([parts[0], parts[1], parts[2], parts[3]]))
}

fn named_color(s: &str) -> Option<&'static str> {
    match s {
        "black" => Some("#000000"),
        "white" => Some("#ffffff"),
        "red" => Some("#ff0000"),
        "green" => Some("#008000"),
        "blue" => Some("#0000ff"),
        "currentcolor" => Some("#000000"),
        _ => None,
    }
}

fn skip_ws(b: &[u8], i: &mut usize) {
    while *i < b.len() && is_ws(b[*i]) {
        *i += 1;
    }
}

/// The rgb channel regex `[+-]?\d*\.?\d+`: returns the matched slice text.
fn parse_rgb_channel(b: &[u8], i: &mut usize) -> Option<()> {
    if *i < b.len() && (b[*i] == b'+' || b[*i] == b'-') {
        *i += 1;
    }
    let start = *i;
    while *i < b.len() && b[*i].is_ascii_digit() {
        *i += 1;
    }
    let mut digits = *i - start;
    if *i < b.len() && b[*i] == b'.' && *i + 1 < b.len() && b[*i + 1].is_ascii_digit() {
        *i += 1;
        let frac = *i;
        while *i < b.len() && b[*i].is_ascii_digit() {
            *i += 1;
        }
        digits += *i - frac;
    }
    if digits == 0 {
        return None;
    }
    Some(())
}

fn parse_rgb_func(s: &str) -> Option<[f64; 4]> {
    let lower = s.to_ascii_lowercase();
    let inner = lower
        .strip_prefix("rgba(")
        .or_else(|| lower.strip_prefix("rgb("))?
        .strip_suffix(')')?;
    let b = inner.as_bytes();
    let mut i = 0usize;
    let ch = |i: &mut usize| -> Option<f64> {
        let start = *i;
        parse_rgb_channel(b, i)?;
        Some(js_number(&inner[start..*i]).clamp(0.0, 255.0))
    };
    let r = ch(&mut i)?;
    skip_ws(b, &mut i);
    // `\s*[, ]\s*`
    let ws_start = i;
    skip_ws(b, &mut i);
    let mut sep = i > ws_start;
    if i < b.len() && b[i] == b',' {
        i += 1;
        skip_ws(b, &mut i);
        sep = true;
    }
    if !sep {
        return None;
    }
    let g = ch(&mut i)?;
    skip_ws(b, &mut i);
    let ws_start = i;
    skip_ws(b, &mut i);
    let mut sep = i > ws_start;
    if i < b.len() && b[i] == b',' {
        i += 1;
        skip_ws(b, &mut i);
        sep = true;
    }
    if !sep {
        return None;
    }
    let bl = ch(&mut i)?;
    skip_ws(b, &mut i);
    let mut alpha = 255.0;
    if i < b.len() && (b[i] == b',' || b[i] == b'/') {
        i += 1;
        skip_ws(b, &mut i);
        let start = i;
        parse_rgb_channel(b, &mut i)?;
        let raw = &inner[start..i];
        let percent = i < b.len() && b[i] == b'%';
        if percent {
            i += 1;
        }
        let n = js_number(raw);
        alpha = if percent {
            js_round(n / 100.0 * 255.0)
        } else {
            js_round(n * 255.0)
        };
    }
    skip_ws(b, &mut i);
    if i != b.len() {
        return None;
    }
    Some([r, g, bl, alpha])
}

fn parse_color(value: &str) -> Result<[f64; 4], String> {
    let mut s = value.trim().to_string();
    if let Some(named) = named_color(&s.to_lowercase()) {
        s = named.to_string();
    }
    if let Some(rgba) = parse_rgb_func(&s) {
        return Ok(rgba);
    }
    let bytes = s.as_bytes();
    if bytes.len() == 4 && bytes[0] == b'#' && bytes[1..].iter().all(u8::is_ascii_hexdigit) {
        let hex = |i: usize| f64::from(u8::from_str_radix(&s[i..i + 1], 16).unwrap_or(0));
        return Ok([
            hex(1) * 16.0 + hex(1),
            hex(2) * 16.0 + hex(2),
            hex(3) * 16.0 + hex(3),
            255.0,
        ]);
    }
    if (bytes.len() == 7 || bytes.len() == 9)
        && bytes[0] == b'#'
        && bytes[1..].iter().all(u8::is_ascii_hexdigit)
    {
        let byte = |i: usize| f64::from(u8::from_str_radix(&s[i..i + 2], 16).unwrap_or(0));
        return Ok([
            byte(1),
            byte(3),
            byte(5),
            if s.len() == 9 { byte(7) } else { 255.0 },
        ]);
    }
    Err(format!("svg bake: unsupported fill \"{value}\""))
}

fn paint_of(parent: &Paint, attrs: &HashMap<String, String>) -> Result<Paint, String> {
    let merged = merge_style(attrs);
    let mut next = parent.clone();
    if let Some(fill) = take(&merged, "fill") {
        if fill.to_ascii_lowercase().starts_with("url(") {
            return Err(format!("svg bake: unsupported fill \"{fill}\""));
        }
        next.fill = fill.to_string();
    }
    if let Some(stroke) = take(&merged, "stroke") {
        if stroke.to_ascii_lowercase().starts_with("url(") {
            return Err(format!("svg bake: unsupported stroke \"{stroke}\""));
        }
        next.stroke = stroke.to_string();
    }
    if let Some(width) = take(&merged, "stroke-width") {
        next.stroke_width = required_length(Some(width), "stroke-width")?;
    }
    if let Some(cap) = take(&merged, "stroke-linecap") {
        next.linecap = match cap {
            "butt" => Linecap::Butt,
            "round" => Linecap::Round,
            "square" => Linecap::Square,
            _ => return Err(format!("svg bake: unsupported stroke-linecap \"{cap}\"")),
        };
    }
    if let Some(join) = take(&merged, "stroke-linejoin") {
        next.linejoin = match join {
            "miter" => Linejoin::Miter,
            "round" => Linejoin::Round,
            "bevel" => Linejoin::Bevel,
            _ => return Err(format!("svg bake: unsupported stroke-linejoin \"{join}\"")),
        };
    }
    if let Some(miter) = take(&merged, "stroke-miterlimit") {
        let n = js_number(miter);
        if !n.is_finite() || n < 1.0 {
            return Err(format!("svg bake: invalid stroke-miterlimit=\"{miter}\""));
        }
        next.miter_limit = n;
    }
    if let Some(opacity) = unit_interval(take(&merged, "fill-opacity"), "fill-opacity")? {
        next.fill_opacity = opacity;
    }
    if let Some(opacity) = unit_interval(take(&merged, "stroke-opacity"), "stroke-opacity")? {
        next.stroke_opacity = opacity;
    }
    if let Some(rule) = take(&merged, "fill-rule").or_else(|| take(&merged, "clip-rule")) {
        if rule == "evenodd" {
            next.fill_rule = FillRule::EvenOdd;
        } else if rule == "nonzero" {
            next.fill_rule = FillRule::Nonzero;
        }
    }
    match take(&merged, "visibility") {
        Some("hidden") | Some("collapse") => next.visible = false,
        Some("visible") => next.visible = true,
        _ => {}
    }
    if take(&merged, "stroke-dasharray").is_some_and(|dash| dash != "none") {
        return Err("svg bake: stroke-dasharray is not supported".to_string());
    }
    Ok(next)
}

fn local_opacity(parent: f64, attrs: &HashMap<String, String>) -> Result<f64, String> {
    let merged = merge_style(attrs);
    let value = unit_interval(merged.get("opacity").map(String::as_str), "opacity")?;
    Ok(parent * value.unwrap_or(1.0))
}

fn solid(color: &str, opacity: f64) -> Result<Option<(bool, [f64; 4])>, String> {
    if color == "none" || color == "transparent" {
        return Ok(None);
    }
    if color == "hole" {
        return Ok(Some((true, [0.0, 0.0, 0.0, 255.0])));
    }
    let mut rgba = parse_color(color)?;
    rgba[3] = js_round(rgba[3] * opacity);
    if rgba[3] <= 0.0 {
        return Ok(None);
    }
    Ok(Some((false, rgba)))
}

// ---- path data ------------------------------------------------------------------

enum Token {
    Cmd(char),
    Num(f64),
}

fn path_tokens(d: &str) -> Vec<Token> {
    let mut out = Vec::new();
    let mut i = 0usize;
    while i < d.len() {
        let b = d.as_bytes();
        let c = b[i];
        if matches!(
            c,
            b'M' | b'm'
                | b'L'
                | b'l'
                | b'H'
                | b'h'
                | b'V'
                | b'v'
                | b'C'
                | b'c'
                | b'S'
                | b's'
                | b'Q'
                | b'q'
                | b'T'
                | b't'
                | b'A'
                | b'a'
                | b'Z'
                | b'z'
        ) {
            out.push(Token::Cmd(c as char));
            i += 1;
            continue;
        }
        if let Some((value, next)) = scan_path_number(d, i) {
            out.push(Token::Num(value));
            i = next;
        } else {
            i += d[i..].chars().next().map_or(1, char::len_utf8);
        }
    }
    out
}

fn scan_path_number(d: &str, i: usize) -> Option<(f64, usize)> {
    let b = d.as_bytes();
    let mut j = i;
    if j < b.len() && b[j] == b'-' {
        j += 1;
    }
    let int_start = j;
    while j < b.len() && b[j].is_ascii_digit() {
        j += 1;
    }
    let int_digits = j - int_start;
    let mut frac_digits = 0usize;
    if j < b.len() && b[j] == b'.' && j + 1 < b.len() && b[j + 1].is_ascii_digit() {
        j += 1;
        let frac_start = j;
        while j < b.len() && b[j].is_ascii_digit() {
            j += 1;
        }
        frac_digits = j - frac_start;
    }
    if int_digits == 0 && frac_digits == 0 {
        return None;
    }
    if j < b.len() && (b[j] == b'e' || b[j] == b'E') {
        let save = j;
        let mut k = j + 1;
        if k < b.len() && (b[k] == b'+' || b[k] == b'-') {
            k += 1;
        }
        let digits = k;
        while k < b.len() && b[k].is_ascii_digit() {
            k += 1;
        }
        if k > digits {
            j = k;
        } else {
            j = save;
        }
    }
    Some((js_number(&d[i..j]), j))
}

fn arc_points(
    x1: f64,
    y1: f64,
    rx: f64,
    ry: f64,
    phi_deg: f64,
    large: f64,
    sweep: f64,
    x2: f64,
    y2: f64,
) -> Vec<Pt> {
    if rx == 0.0 || ry == 0.0 {
        return vec![[x2, y2]];
    }
    let phi = phi_deg * PI / 180.0;
    let cos = phi.cos();
    let sin = phi.sin();
    let dx = (x1 - x2) / 2.0;
    let dy = (y1 - y2) / 2.0;
    let x1p = cos * dx + sin * dy;
    let y1p = -sin * dx + cos * dy;
    let mut rx = rx.abs();
    let mut ry = ry.abs();
    let lam = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry);
    if lam > 1.0 {
        let s = lam.sqrt();
        rx *= s;
        ry *= s;
    }
    let rx2 = rx * rx;
    let ry2 = ry * ry;
    let sign = if large == sweep { -1.0 } else { 1.0 };
    let num = rx2 * ry2 - rx2 * y1p * y1p - ry2 * x1p * x1p;
    let den = rx2 * y1p * y1p + ry2 * x1p * x1p;
    let coef = if den == 0.0 {
        0.0
    } else {
        sign * (0.0f64.max(num / den)).sqrt()
    };
    let cxp = coef * ((rx * y1p) / ry);
    let cyp = coef * (-(ry * x1p) / rx);
    let cx = cos * cxp - sin * cyp + (x1 + x2) / 2.0;
    let cy = sin * cxp + cos * cyp + (y1 + y2) / 2.0;
    let angle = |ux: f64, uy: f64, vx: f64, vy: f64| -> f64 {
        let dot = ux * vx + uy * vy;
        let len = js_hypot(ux, uy) * js_hypot(vx, vy);
        let inner = if len == 0.0 { 1.0 } else { dot / len };
        let mut ang = inner.clamp(-1.0, 1.0).acos();
        if ux * vy - uy * vx < 0.0 {
            ang = -ang;
        }
        ang
    };
    let theta1 = angle(1.0, 0.0, (x1p - cxp) / rx, (y1p - cyp) / ry);
    let mut d_theta = angle(
        (x1p - cxp) / rx,
        (y1p - cyp) / ry,
        (-x1p - cxp) / rx,
        (-y1p - cyp) / ry,
    );
    if sweep == 0.0 && d_theta > 0.0 {
        d_theta -= PI * 2.0;
    }
    if sweep != 0.0 && d_theta < 0.0 {
        d_theta += PI * 2.0;
    }
    let steps = 4.0f64.max((d_theta.abs() / (PI / 16.0)).ceil()) as usize;
    let mut pts = Vec::new();
    for i in 1..=steps {
        let t = theta1 + d_theta * (i as f64 / steps as f64);
        let ct = t.cos();
        let st = t.sin();
        pts.push([
            cos * rx * ct - sin * ry * st + cx,
            sin * rx * ct + cos * ry * st + cy,
        ]);
    }
    if let Some(last) = pts.last_mut() {
        *last = [x2, y2];
    }
    pts
}

fn flush_sub(cur: &mut Vec<Pt>, closed: &mut bool, subpaths: &mut Vec<Subpath>) {
    let pts = std::mem::take(cur);
    if pts.len() >= 2 {
        let is_closed = *closed && pts.len() >= 3;
        subpaths.push(Subpath {
            pts,
            closed: is_closed,
        });
    }
    *closed = false;
}

fn expect_num(toks: &[Token], pos: &mut usize) -> Result<f64, String> {
    let value = toks.get(*pos);
    *pos += 1;
    match value {
        Some(Token::Num(n)) => Ok(*n),
        Some(Token::Cmd(c)) => Err(format!("svg bake: expected number in path data (got {c})")),
        None => Err("svg bake: expected number in path data (got undefined)".to_string()),
    }
}

fn cubic_to(
    cur: &mut Vec<Pt>,
    x: &mut f64,
    y: &mut f64,
    prev_c: &mut Option<Pt>,
    c1x: f64,
    c1y: f64,
    c2x: f64,
    c2y: f64,
    ex: f64,
    ey: f64,
) {
    let sx = *x;
    let sy = *y;
    for s in 1..=CURVE_STEPS {
        let t = s as f64 / CURVE_STEPS as f64;
        let u = 1.0 - t;
        let px = u * u * u * sx + 3.0 * u * u * t * c1x + 3.0 * u * t * t * c2x + t * t * t * ex;
        let py = u * u * u * sy + 3.0 * u * u * t * c1y + 3.0 * u * t * t * c2y + t * t * t * ey;
        cur.push([px, py]);
    }
    *x = ex;
    *y = ey;
    *prev_c = Some([c2x, c2y]);
}

fn parse_subpaths(d: &str) -> Result<Vec<Subpath>, String> {
    let toks = path_tokens(d);
    let mut subpaths: Vec<Subpath> = Vec::new();
    let mut cur: Vec<Pt> = Vec::new();
    let mut closed = false;
    let mut x = 0.0;
    let mut y = 0.0;
    let mut start_x = 0.0;
    let mut start_y = 0.0;
    let mut prev_c: Option<Pt> = None;
    let mut prev_q: Option<Pt> = None;
    let mut pos = 0usize;
    let mut cmd: Option<char> = None;
    let two_thirds = 2.0 / 3.0;
    while pos < toks.len() {
        if let Token::Cmd(c) = toks[pos] {
            cmd = Some(c);
            pos += 1;
        }
        match cmd {
            Some('M') | Some('m') => {
                let rel = cmd == Some('m');
                let nx = expect_num(&toks, &mut pos)?;
                let ny = expect_num(&toks, &mut pos)?;
                flush_sub(&mut cur, &mut closed, &mut subpaths);
                x = if rel { x + nx } else { nx };
                y = if rel { y + ny } else { ny };
                start_x = x;
                start_y = y;
                cur.clear();
                cur.push([x, y]);
                closed = false;
                cmd = Some(if rel { 'l' } else { 'L' });
                prev_c = None;
                prev_q = None;
            }
            Some('L') | Some('l') => {
                let rel = cmd == Some('l');
                let nx = expect_num(&toks, &mut pos)?;
                let ny = expect_num(&toks, &mut pos)?;
                x = if rel { x + nx } else { nx };
                y = if rel { y + ny } else { ny };
                cur.push([x, y]);
                prev_c = None;
                prev_q = None;
            }
            Some('H') | Some('h') => {
                let nx = expect_num(&toks, &mut pos)?;
                x = if cmd == Some('h') { x + nx } else { nx };
                cur.push([x, y]);
                prev_c = None;
                prev_q = None;
            }
            Some('V') | Some('v') => {
                let ny = expect_num(&toks, &mut pos)?;
                y = if cmd == Some('v') { y + ny } else { ny };
                cur.push([x, y]);
                prev_c = None;
                prev_q = None;
            }
            Some('C') | Some('c') => {
                let rel = cmd == Some('c');
                let (c1x, c1y, c2x, c2y, ex, ey) = if rel {
                    let c1x = x + expect_num(&toks, &mut pos)?;
                    let c1y = y + expect_num(&toks, &mut pos)?;
                    let c2x = x + expect_num(&toks, &mut pos)?;
                    let c2y = y + expect_num(&toks, &mut pos)?;
                    let ex = x + expect_num(&toks, &mut pos)?;
                    let ey = y + expect_num(&toks, &mut pos)?;
                    (c1x, c1y, c2x, c2y, ex, ey)
                } else {
                    let c1x = expect_num(&toks, &mut pos)?;
                    let c1y = expect_num(&toks, &mut pos)?;
                    let c2x = expect_num(&toks, &mut pos)?;
                    let c2y = expect_num(&toks, &mut pos)?;
                    let ex = expect_num(&toks, &mut pos)?;
                    let ey = expect_num(&toks, &mut pos)?;
                    (c1x, c1y, c2x, c2y, ex, ey)
                };
                cubic_to(
                    &mut cur,
                    &mut x,
                    &mut y,
                    &mut prev_c,
                    c1x,
                    c1y,
                    c2x,
                    c2y,
                    ex,
                    ey,
                );
                prev_q = None;
            }
            Some('S') | Some('s') => {
                let rel = cmd == Some('s');
                let c1x = prev_c.map_or(x, |p| 2.0 * x - p[0]);
                let c1y = prev_c.map_or(y, |p| 2.0 * y - p[1]);
                let (c2x, c2y, ex, ey) = if rel {
                    let c2x = x + expect_num(&toks, &mut pos)?;
                    let c2y = y + expect_num(&toks, &mut pos)?;
                    let ex = x + expect_num(&toks, &mut pos)?;
                    let ey = y + expect_num(&toks, &mut pos)?;
                    (c2x, c2y, ex, ey)
                } else {
                    let c2x = expect_num(&toks, &mut pos)?;
                    let c2y = expect_num(&toks, &mut pos)?;
                    let ex = expect_num(&toks, &mut pos)?;
                    let ey = expect_num(&toks, &mut pos)?;
                    (c2x, c2y, ex, ey)
                };
                cubic_to(
                    &mut cur,
                    &mut x,
                    &mut y,
                    &mut prev_c,
                    c1x,
                    c1y,
                    c2x,
                    c2y,
                    ex,
                    ey,
                );
                prev_q = None;
            }
            Some('Q') | Some('q') => {
                let rel = cmd == Some('q');
                let qx = if rel {
                    x + expect_num(&toks, &mut pos)?
                } else {
                    expect_num(&toks, &mut pos)?
                };
                let qy = if rel {
                    y + expect_num(&toks, &mut pos)?
                } else {
                    expect_num(&toks, &mut pos)?
                };
                let ex = if rel {
                    x + expect_num(&toks, &mut pos)?
                } else {
                    expect_num(&toks, &mut pos)?
                };
                let ey = if rel {
                    y + expect_num(&toks, &mut pos)?
                } else {
                    expect_num(&toks, &mut pos)?
                };
                let c1x = x + two_thirds * (qx - x);
                let c1y = y + two_thirds * (qy - y);
                let c2x = ex + two_thirds * (qx - ex);
                let c2y = ey + two_thirds * (qy - ey);
                cubic_to(
                    &mut cur,
                    &mut x,
                    &mut y,
                    &mut prev_c,
                    c1x,
                    c1y,
                    c2x,
                    c2y,
                    ex,
                    ey,
                );
                prev_q = Some([qx, qy]);
                prev_c = None;
            }
            Some('T') | Some('t') => {
                let rel = cmd == Some('t');
                let qx = prev_q.map_or(x, |p| 2.0 * x - p[0]);
                let qy = prev_q.map_or(y, |p| 2.0 * y - p[1]);
                let ex = if rel {
                    x + expect_num(&toks, &mut pos)?
                } else {
                    expect_num(&toks, &mut pos)?
                };
                let ey = if rel {
                    y + expect_num(&toks, &mut pos)?
                } else {
                    expect_num(&toks, &mut pos)?
                };
                let c1x = x + two_thirds * (qx - x);
                let c1y = y + two_thirds * (qy - y);
                let c2x = ex + two_thirds * (qx - ex);
                let c2y = ey + two_thirds * (qy - ey);
                cubic_to(
                    &mut cur,
                    &mut x,
                    &mut y,
                    &mut prev_c,
                    c1x,
                    c1y,
                    c2x,
                    c2y,
                    ex,
                    ey,
                );
                prev_q = Some([qx, qy]);
                prev_c = None;
            }
            Some('A') | Some('a') => {
                let rel = cmd == Some('a');
                let rx = expect_num(&toks, &mut pos)?;
                let ry = expect_num(&toks, &mut pos)?;
                let phi = expect_num(&toks, &mut pos)?;
                let large = expect_num(&toks, &mut pos)?;
                let sweep = expect_num(&toks, &mut pos)?;
                let ex = if rel {
                    x + expect_num(&toks, &mut pos)?
                } else {
                    expect_num(&toks, &mut pos)?
                };
                let ey = if rel {
                    y + expect_num(&toks, &mut pos)?
                } else {
                    expect_num(&toks, &mut pos)?
                };
                for p in arc_points(x, y, rx, ry, phi, large, sweep, ex, ey) {
                    cur.push(p);
                }
                x = ex;
                y = ey;
                prev_c = None;
                prev_q = None;
            }
            Some('Z') | Some('z') => {
                if !cur.is_empty() && (x != start_x || y != start_y) {
                    cur.push([start_x, start_y]);
                }
                x = start_x;
                y = start_y;
                closed = true;
                flush_sub(&mut cur, &mut closed, &mut subpaths);
                prev_c = None;
                prev_q = None;
            }
            other => {
                let text = other.map(String::from).unwrap_or_default();
                return Err(format!("svg bake: unsupported path command `{text}`."));
            }
        }
    }
    flush_sub(&mut cur, &mut closed, &mut subpaths);
    Ok(subpaths)
}

fn ellipse_polyline(cx: f64, cy: f64, rx: f64, ry: f64) -> Vec<Pt> {
    let steps = 48;
    let mut pts = Vec::new();
    for i in 0..steps {
        let t = (i as f64 / steps as f64) * PI * 2.0;
        pts.push([cx + rx * t.cos(), cy + ry * t.sin()]);
    }
    pts
}

fn rounded_rect(x: f64, y: f64, w: f64, h: f64, rx: f64, ry: f64) -> Vec<Pt> {
    let rx = rx.max(0.0).min(w / 2.0);
    let ry = ry.max(0.0).min(h / 2.0);
    if rx < 1e-6 && ry < 1e-6 {
        return vec![[x, y], [x + w, y], [x + w, y + h], [x, y + h]];
    }
    let mut pts = Vec::new();
    let mut corner = |ccx: f64, ccy: f64, a0: f64, a1: f64| {
        let steps = 8;
        for i in 0..=steps {
            let t = a0 + (a1 - a0) * (i as f64) / steps as f64;
            pts.push([ccx + rx * t.cos(), ccy + ry * t.sin()]);
        }
    };
    corner(x + rx, y + ry, PI, PI * 1.5);
    corner(x + w - rx, y + ry, PI * 1.5, PI * 2.0);
    corner(x + w - rx, y + h - ry, 0.0, PI * 0.5);
    corner(x + rx, y + h - ry, PI * 0.5, PI);
    pts
}

fn parse_points(value: Option<&str>) -> Result<Vec<Pt>, String> {
    let value = match value {
        Some(v) if !v.is_empty() => v,
        _ => return Ok(Vec::new()),
    };
    let nums: Vec<f64> = split_ws_comma(value.trim())
        .iter()
        .map(|s| js_number(s))
        .collect();
    let mut pts = Vec::new();
    let mut i = 0usize;
    while i + 1 < nums.len() {
        let x = nums[i];
        let y = nums[i + 1];
        if !x.is_finite() || !y.is_finite() {
            return Err("svg bake: invalid points".to_string());
        }
        pts.push([x, y]);
        i += 2;
    }
    Ok(pts)
}

// ---- strokes --------------------------------------------------------------------

fn dedupe(pts: &[Pt], closed: bool) -> (Vec<Pt>, bool) {
    let mut out: Vec<Pt> = Vec::new();
    for p in pts {
        match out.last() {
            Some(prev) if js_hypot(p[0] - prev[0], p[1] - prev[1]) <= 1e-7 => {}
            _ => out.push(*p),
        }
    }
    let mut closed = closed;
    if out.len() >= 2 {
        let a = out[0];
        let b = out[out.len() - 1];
        if js_hypot(a[0] - b[0], a[1] - b[1]) <= 1e-7 {
            out.pop();
            closed = true;
        }
    }
    let closed = closed && out.len() >= 2;
    (out, closed)
}

fn segments(pts: &[Pt], closed: bool, radius: f64) -> Vec<Seg> {
    let mut segs = Vec::new();
    let count = if closed { pts.len() } else { pts.len() - 1 };
    for i in 0..count {
        let a = pts[i];
        let b = pts[(i + 1) % pts.len()];
        let dx = b[0] - a[0];
        let dy = b[1] - a[1];
        let len = js_hypot(dx, dy);
        if len < 1e-8 {
            continue;
        }
        let ux = dx / len;
        let uy = dy / len;
        segs.push(Seg {
            a,
            b,
            dx: ux,
            dy: uy,
            nx: -uy * radius,
            ny: ux * radius,
        });
    }
    segs
}

fn line_hit(p: Pt, p2: Pt, q: Pt, q2: Pt) -> Option<Pt> {
    let rx = p2[0] - p[0];
    let ry = p2[1] - p[1];
    let sx = q2[0] - q[0];
    let sy = q2[1] - q[1];
    let den = rx * sy - ry * sx;
    if den.abs() < 1e-12 {
        return None;
    }
    let t = ((q[0] - p[0]) * sy - (q[1] - p[1]) * sx) / den;
    Some([p[0] + t * rx, p[1] + t * ry])
}

fn short_arc(center: Pt, from: Pt, to: Pt) -> Vec<Pt> {
    let a0 = (from[1] - center[1]).atan2(from[0] - center[0]);
    let a1 = (to[1] - center[1]).atan2(to[0] - center[0]);
    let mut sweep = a1 - a0;
    while sweep > PI {
        sweep -= PI * 2.0;
    }
    while sweep < -PI {
        sweep += PI * 2.0;
    }
    let r = js_hypot(from[0] - center[0], from[1] - center[1]);
    if r < 1e-8 || sweep.abs() < 1e-6 {
        return vec![from];
    }
    let steps = 1.0f64.max((sweep.abs() / (PI / 8.0)).ceil()) as usize;
    let mut pts = Vec::new();
    for i in 0..=steps {
        let t = a0 + sweep * (i as f64 / steps as f64);
        pts.push([center[0] + r * t.cos(), center[1] + r * t.sin()]);
    }
    pts
}

fn outward_arc(center: Pt, from: Pt, to: Pt, outward: Pt) -> Vec<Pt> {
    let a0 = (from[1] - center[1]).atan2(from[0] - center[0]);
    let a1 = (to[1] - center[1]).atan2(to[0] - center[0]);
    let two_pi = PI * 2.0;
    let sweep_pos = (((a1 - a0) % two_pi) + two_pi) % two_pi;
    let choices = [sweep_pos, sweep_pos - two_pi];
    let out_ang = (outward[1] - center[1]).atan2(outward[0] - center[0]);
    let ang_dist = |a: f64, b: f64| {
        let mut d = a - b;
        while d > PI {
            d -= two_pi;
        }
        while d < -PI {
            d += two_pi;
        }
        d.abs()
    };
    let mut sweep = choices[0];
    let mut best = f64::INFINITY;
    for candidate in choices {
        let mid = a0 + candidate / 2.0;
        let score = ang_dist(mid, out_ang);
        if score < best {
            best = score;
            sweep = candidate;
        }
    }
    let r = js_hypot(from[0] - center[0], from[1] - center[1]);
    let steps = 2.0f64.max((sweep.abs() / (PI / 8.0)).ceil()) as usize;
    let mut pts = Vec::new();
    for i in 1..steps {
        let t = a0 + sweep * (i as f64 / steps as f64);
        pts.push([center[0] + r * t.cos(), center[1] + r * t.sin()]);
    }
    pts
}

fn push_pt(out: &mut Vec<Pt>, p: Pt) {
    match out.last() {
        Some(prev) if js_hypot(prev[0] - p[0], prev[1] - p[1]) <= 1e-6 => {}
        _ => out.push(p),
    }
}

fn join_pts(
    prev: &Seg,
    next: &Seg,
    radius: f64,
    side: f64,
    join: Linejoin,
    miter_limit: f64,
) -> Vec<Pt> {
    let n0x = prev.nx * side;
    let n0y = prev.ny * side;
    let n1x = next.nx * side;
    let n1y = next.ny * side;
    let vertex = next.a;
    let p0: Pt = [vertex[0] + n0x, vertex[1] + n0y];
    let p1: Pt = [vertex[0] + n1x, vertex[1] + n1y];
    if join == Linejoin::Bevel {
        return vec![p0, p1];
    }
    if join == Linejoin::Round {
        return short_arc(vertex, p0, p1);
    }
    let hit = line_hit(
        p0,
        [p0[0] + prev.dx, p0[1] + prev.dy],
        p1,
        [p1[0] + next.dx, p1[1] + next.dy],
    );
    let hit = match hit {
        Some(hit) => hit,
        None => return vec![p0, p1],
    };
    let reach = js_hypot(hit[0] - vertex[0], hit[1] - vertex[1]);
    if reach > radius * miter_limit {
        return vec![p0, p1];
    }
    vec![hit]
}

fn side_outline(segs: &[Seg], closed: bool, radius: f64, side: f64, paint: &Paint) -> Vec<Pt> {
    let mut out = Vec::new();
    let n = segs.len();
    for i in 0..n {
        let seg = &segs[i];
        if !closed && i == 0 {
            push_pt(
                &mut out,
                [seg.a[0] + seg.nx * side, seg.a[1] + seg.ny * side],
            );
        } else {
            let prev = &segs[(i + n - 1) % n];
            for p in join_pts(prev, seg, radius, side, paint.linejoin, paint.miter_limit) {
                push_pt(&mut out, p);
            }
        }
        if !closed && i == n - 1 {
            push_pt(
                &mut out,
                [seg.b[0] + seg.nx * side, seg.b[1] + seg.ny * side],
            );
        }
    }
    out
}

fn extend(p: Pt, dx: f64, dy: f64, radius: f64) -> Pt {
    [p[0] + dx * radius, p[1] + dy * radius]
}

fn stroke_contours(pts: &[Pt], closed: bool, paint: &Paint) -> Vec<Vec<Pt>> {
    let radius = paint.stroke_width / 2.0;
    if not_gt(radius, 0.0) {
        return Vec::new();
    }
    let (npts, nclosed) = dedupe(pts, closed);
    if npts.len() < 2 {
        return Vec::new();
    }
    let segs = segments(&npts, nclosed, radius);
    if segs.is_empty() {
        return Vec::new();
    }
    let pos = side_outline(&segs, nclosed, radius, 1.0, paint);
    let neg = side_outline(&segs, nclosed, radius, -1.0, paint);
    if pos.len() < 2 || neg.len() < 2 {
        return Vec::new();
    }
    if nclosed {
        return vec![pos, neg];
    }
    let first = &segs[0];
    let last = &segs[segs.len() - 1];
    let pos_end = pos[pos.len() - 1];
    let neg_end = neg[neg.len() - 1];
    let pos_start = pos[0];
    let neg_start = neg[0];
    let mut end_cap: Vec<Pt> = Vec::new();
    let mut start_cap: Vec<Pt> = Vec::new();
    match paint.linecap {
        Linecap::Square => {
            end_cap = vec![
                extend(pos_end, last.dx, last.dy, radius),
                extend(neg_end, last.dx, last.dy, radius),
            ];
            start_cap = vec![
                extend(neg_start, -first.dx, -first.dy, radius),
                extend(pos_start, -first.dx, -first.dy, radius),
            ];
        }
        Linecap::Round => {
            end_cap = outward_arc(
                last.b,
                pos_end,
                neg_end,
                extend(last.b, last.dx, last.dy, radius),
            );
            start_cap = outward_arc(
                first.a,
                neg_start,
                pos_start,
                extend(first.a, -first.dx, -first.dy, radius),
            );
        }
        Linecap::Butt => {}
    }
    let mut contour = pos;
    contour.extend(end_cap);
    contour.extend(neg.iter().rev().copied());
    contour.extend(start_cap);
    vec![contour]
}

// ---- raster ---------------------------------------------------------------------

fn point_in_contours(contours: &[Vec<Pt>], px: f64, py: f64, even_odd: bool) -> bool {
    let mut winding = 0i64;
    let mut crossings = 0i64;
    for c in contours {
        for (i, a) in c.iter().enumerate() {
            let b = c[(i + 1) % c.len()];
            let inside = if a[1] <= py { b[1] > py } else { b[1] <= py };
            if inside {
                let t = (py - a[1]) / (b[1] - a[1]);
                let ix = a[0] + (b[0] - a[0]) * t;
                if ix > px {
                    crossings += 1;
                    winding += if b[1] > a[1] { 1 } else { -1 };
                }
            }
        }
    }
    if even_odd {
        (crossings & 1) == 1
    } else {
        winding != 0
    }
}

fn bounds_of(pts: &[Vec<Pt>], pad: f64) -> [f64; 4] {
    let mut x0 = f64::INFINITY;
    let mut y0 = f64::INFINITY;
    let mut x1 = f64::NEG_INFINITY;
    let mut y1 = f64::NEG_INFINITY;
    for c in pts {
        for p in c {
            x0 = x0.min(p[0]);
            y0 = y0.min(p[1]);
            x1 = x1.max(p[0]);
            y1 = y1.max(p[1]);
        }
    }
    [x0 - pad, y0 - pad, x1 + pad, y1 + pad]
}

fn source_over(px: &mut [u8], i: usize, src: [f64; 4], src_a01: f64) {
    if src_a01 <= 0.0 {
        return;
    }
    let dst_a01 = f64::from(px[i + 3]) / 255.0;
    let out_a = src_a01 + dst_a01 * (1.0 - src_a01);
    if out_a <= 0.0 {
        return;
    }
    px[i] =
        js_round((src[0] * src_a01 + f64::from(px[i]) * dst_a01 * (1.0 - src_a01)) / out_a) as u8;
    px[i + 1] =
        js_round((src[1] * src_a01 + f64::from(px[i + 1]) * dst_a01 * (1.0 - src_a01)) / out_a)
            as u8;
    px[i + 2] =
        js_round((src[2] * src_a01 + f64::from(px[i + 2]) * dst_a01 * (1.0 - src_a01)) / out_a)
            as u8;
    px[i + 3] = js_round(out_a * 255.0) as u8;
}

fn erase(px: &mut [u8], i: usize, cov01: f64) {
    if cov01 <= 0.0 {
        return;
    }
    px[i + 3] = js_round(f64::from(px[i + 3]) * (1.0 - cov01)) as u8;
}

fn map_point(p: Pt, mat: &Mat, vb_x: f64, vb_y: f64, sx: f64, sy: f64) -> Pt {
    let [x, y] = apply_mat(mat, p[0], p[1]);
    [(x - vb_x) * sx, (y - vb_y) * sy]
}

fn map_contour(pts: &[Pt], mat: &Mat, vb_x: f64, vb_y: f64, sx: f64, sy: f64) -> Vec<Pt> {
    pts.iter()
        .map(|p| map_point(*p, mat, vb_x, vb_y, sx, sy))
        .collect()
}

fn push_poly(
    shapes: &mut Vec<Shape>,
    frame: &Frame,
    paint: &Paint,
    opacity: f64,
    contours: Vec<Vec<Pt>>,
    even_odd: bool,
    color: &str,
    vb_x: f64,
    vb_y: f64,
) -> Result<(), String> {
    if !paint.visible || contours.is_empty() {
        return Ok(());
    }
    let (hole, rgba) = match solid(color, opacity)? {
        Some(painted) => painted,
        None => return Ok(()),
    };
    let mapped: Vec<Vec<Pt>> = contours
        .iter()
        .map(|c| map_contour(c, &frame.mat, vb_x, vb_y, 1.0, 1.0))
        .collect();
    let bbox = bounds_of(&mapped, 1.0);
    shapes.push(Shape {
        cover: Cover::Poly {
            contours: mapped,
            even_odd,
        },
        hole,
        rgba,
        bbox,
    });
    Ok(())
}

fn add_geometry(
    shapes: &mut Vec<Shape>,
    frame: &Frame,
    paint: &Paint,
    opacity: f64,
    subpaths: &[Subpath],
    vb_x: f64,
    vb_y: f64,
) -> Result<(), String> {
    if !paint.visible {
        return Ok(());
    }
    let fill_contours: Vec<Vec<Pt>> = subpaths
        .iter()
        .filter(|sp| sp.pts.len() >= 3)
        .map(|sp| sp.pts.clone())
        .collect();
    if !fill_contours.is_empty() {
        push_poly(
            shapes,
            frame,
            paint,
            opacity * paint.fill_opacity,
            fill_contours,
            paint.fill_rule == FillRule::EvenOdd,
            &paint.fill,
            vb_x,
            vb_y,
        )?;
    }
    if paint.stroke != "none" && paint.stroke != "transparent" && paint.stroke != "hole" {
        let mut contours: Vec<Vec<Pt>> = Vec::new();
        for sp in subpaths {
            for c in stroke_contours(&sp.pts, sp.closed, paint) {
                contours.push(c);
            }
        }
        push_poly(
            shapes,
            frame,
            paint,
            opacity * paint.stroke_opacity,
            contours,
            true,
            &paint.stroke,
            vb_x,
            vb_y,
        )?;
    }
    Ok(())
}

fn finish_fast(
    shapes: &mut Vec<Shape>,
    paint: &Paint,
    cover: Cover,
    bbox: [f64; 4],
    color: &str,
    alpha: f64,
) -> Result<(), String> {
    let (hole, rgba) = match solid(color, alpha)? {
        Some(painted) => painted,
        None => return Ok(()),
    };
    if !paint.visible {
        return Ok(());
    }
    shapes.push(Shape {
        cover,
        hole,
        rgba,
        bbox,
    });
    Ok(())
}

fn initial_paint() -> Paint {
    Paint {
        fill: "#000000".to_string(),
        stroke: "none".to_string(),
        stroke_width: 1.0,
        linecap: Linecap::Butt,
        linejoin: Linejoin::Miter,
        miter_limit: 4.0,
        fill_opacity: 1.0,
        stroke_opacity: 1.0,
        fill_rule: FillRule::Nonzero,
        visible: true,
    }
}

fn is_skipped(name: &str) -> bool {
    matches!(
        name,
        "defs"
            | "symbol"
            | "style"
            | "script"
            | "metadata"
            | "title"
            | "desc"
            | "marker"
            | "pattern"
            | "filter"
            | "clippath"
            | "mask"
            | "lineargradient"
            | "radialgradient"
            | "foreignobject"
    )
}

/// Bake `svg` to straight-alpha RGBA, `density` samples per logical pixel.
///
/// # Errors
/// As the TypeScript baker: an unsupported construct (gradient, pattern,
/// filter, mask, clip path, text, marker, `<use>`, `stroke-dasharray`, a
/// `url(...)` paint, a malformed length or transform) fails rather than
/// approximating.
pub fn bake_svg(svg: &str, density: u32) -> Result<DecodedImage, String> {
    if !(1..=255).contains(&density) {
        return Err(format!(
            "svg bake: rasterDensity must be an integer from 1 through 255 (got {density})"
        ));
    }
    let density_f = f64::from(density);
    let mut shapes: Vec<Shape> = Vec::new();
    let mut vb_x = 0.0;
    let mut vb_y = 0.0;
    let mut vb_w = 0.0;
    let mut vb_h = 0.0;
    let mut logical_width = 0.0;
    let mut logical_height = 0.0;
    let mut root = false;
    let mut stack: Vec<Frame> = vec![Frame {
        mat: IDENT,
        paint: initial_paint(),
        group_opacity: 1.0,
    }];
    let mut skip_depth = 0i32;
    let mut hide_depth = 0i32;

    let mut cursor = 0usize;
    while cursor < svg.len() {
        let lt = match svg[cursor..].find('<') {
            Some(rel) => cursor + rel,
            None => break,
        };
        if let Some(special) = skip_special(svg, lt) {
            cursor = special;
            continue;
        }
        let tag = match read_tag(svg, lt)? {
            Some(tag) => tag,
            None => {
                cursor = lt + 1;
                continue;
            }
        };
        cursor = tag.end;
        let name = local_name(&tag.name);
        if skip_depth > 0 {
            if tag.closing {
                skip_depth -= 1;
            } else if !tag.self_closing {
                skip_depth += 1;
            }
            continue;
        }
        if hide_depth > 0 {
            if tag.closing {
                hide_depth -= 1;
            } else if !tag.self_closing {
                hide_depth += 1;
            }
            continue;
        }
        if tag.closing {
            if matches!(name.as_str(), "g" | "a" | "switch" | "svg") && stack.len() > 1 {
                stack.pop();
            }
            continue;
        }
        if is_skipped(&name) {
            if !tag.self_closing {
                skip_depth = 1;
            }
            continue;
        }
        let frame = stack.last().cloned().unwrap_or_else(|| stack[0].clone());
        let merged = merge_style(&tag.attrs);
        if merged.get("display").map(String::as_str) == Some("none") {
            if !tag.self_closing {
                hide_depth = 1;
            }
            continue;
        }
        if name == "svg" || name == "g" || name == "a" || name == "switch" {
            let paint = paint_of(&frame.paint, &tag.attrs)?;
            let mut mat = mul(
                frame.mat,
                parse_transform(merged.get("transform").map(String::as_str))?,
            );
            if name == "svg" {
                let box_ = parse_view_box(merged.get("viewBox").map(String::as_str))?;
                let width = length_of(merged.get("width").map(String::as_str), "width")?;
                let height = length_of(merged.get("height").map(String::as_str), "height")?;
                if !root {
                    let vb =
                        box_.unwrap_or([0.0, 0.0, width.unwrap_or(0.0), height.unwrap_or(0.0)]);
                    if not_gt(vb[2], 0.0) || not_gt(vb[3], 0.0) {
                        return Err("svg bake: missing <svg> viewport".to_string());
                    }
                    logical_width = js_round(width.unwrap_or(vb[2]));
                    logical_height = js_round(height.unwrap_or(vb[3]));
                    if logical_width <= 0.0 || logical_height <= 0.0 {
                        return Err(format!(
                            "svg bake: bad dimensions {}x{}",
                            logical_width as i64, logical_height as i64
                        ));
                    }
                    vb_x = vb[0];
                    vb_y = vb[1];
                    vb_w = vb[2];
                    vb_h = vb[3];
                    root = true;
                } else if let (Some(b), Some(w), Some(h)) = (box_, width, height) {
                    if w > 0.0 && h > 0.0 {
                        let x = length_of(merged.get("x").map(String::as_str), "x")?.unwrap_or(0.0);
                        let y = length_of(merged.get("y").map(String::as_str), "y")?.unwrap_or(0.0);
                        mat = mul(
                            mat,
                            mul(
                                translate(x, y),
                                mul(scale(w / b[2], h / b[3]), translate(-b[0], -b[1])),
                            ),
                        );
                    }
                }
            }
            if !tag.self_closing {
                stack.push(Frame {
                    mat,
                    paint,
                    group_opacity: local_opacity(frame.group_opacity, &tag.attrs)?,
                });
            }
            continue;
        }

        if !root {
            return Err("svg bake: missing <svg>".to_string());
        }
        let paint = paint_of(&frame.paint, &tag.attrs)?;
        let mat = mul(
            frame.mat,
            parse_transform(merged.get("transform").map(String::as_str))?,
        );
        let opacity = local_opacity(frame.group_opacity, &tag.attrs)?;
        let placed = Frame {
            mat,
            paint: paint.clone(),
            group_opacity: opacity,
        };
        let sx = (logical_width * density_f) / vb_w;
        let sy = (logical_height * density_f) / vb_h;

        if name == "circle" || name == "ellipse" {
            let cx = required_length(Some(merged.get("cx").map_or("0", String::as_str)), "cx")?;
            let cy = required_length(Some(merged.get("cy").map_or("0", String::as_str)), "cy")?;
            let rx = if name == "circle" {
                required_length(merged.get("r").map(String::as_str), "r")?
            } else {
                required_length(merged.get("rx").map(String::as_str), "rx")?
            };
            let ry = if name == "circle" {
                rx
            } else {
                required_length(merged.get("ry").map(String::as_str), "ry")?
            };
            if rx < 0.0 || ry < 0.0 {
                return Err("svg bake: negative radius".to_string());
            }
            let axis = axis_scale(&mat);
            let stroke_ok = paint.stroke == "none"
                || paint.stroke == "transparent"
                || paint.stroke == "hole"
                || not_gt(paint.stroke_width, 0.0);
            let polyline = || {
                vec![Subpath {
                    pts: ellipse_polyline(cx, cy, rx, ry),
                    closed: true,
                }]
            };
            if let Some((asx, asy, atx, aty)) = axis.filter(|_| name == "circle" || stroke_ok) {
                let pcx = ((asx * cx + atx - vb_x) * logical_width * density_f) / vb_w;
                let pcy = ((asy * cy + aty - vb_y) * logical_height * density_f) / vb_h;
                let prx = rx * asx * sx;
                let pry = ry * asy * sy;
                if (prx - pry).abs() < 1e-6 && stroke_ok {
                    finish_fast(
                        &mut shapes,
                        &paint,
                        Cover::Circle {
                            cx: pcx,
                            cy: pcy,
                            r: prx,
                        },
                        [
                            pcx - prx - 1.0,
                            pcy - prx - 1.0,
                            pcx + prx + 1.0,
                            pcy + prx + 1.0,
                        ],
                        &paint.fill,
                        opacity * paint.fill_opacity,
                    )?;
                } else if stroke_ok {
                    finish_fast(
                        &mut shapes,
                        &paint,
                        Cover::Ellipse {
                            cx: pcx,
                            cy: pcy,
                            rx: prx,
                            ry: pry,
                        },
                        [
                            pcx - prx - 1.0,
                            pcy - pry - 1.0,
                            pcx + prx + 1.0,
                            pcy + pry + 1.0,
                        ],
                        &paint.fill,
                        opacity * paint.fill_opacity,
                    )?;
                } else {
                    add_geometry(
                        &mut shapes,
                        &placed,
                        &paint,
                        opacity,
                        &polyline(),
                        vb_x,
                        vb_y,
                    )?;
                }
                continue;
            }
            add_geometry(
                &mut shapes,
                &placed,
                &paint,
                opacity,
                &polyline(),
                vb_x,
                vb_y,
            )?;
            continue;
        }

        if name == "rect" {
            let x = length_of(merged.get("x").map(String::as_str), "x")?.unwrap_or(0.0);
            let y = length_of(merged.get("y").map(String::as_str), "y")?.unwrap_or(0.0);
            let w = required_length(merged.get("width").map(String::as_str), "width")?;
            let h = required_length(merged.get("height").map(String::as_str), "height")?;
            if w < 0.0 || h < 0.0 {
                return Err("svg bake: negative rect size".to_string());
            }
            let rx_attr = length_of(merged.get("rx").map(String::as_str), "rx")?;
            let ry_attr = length_of(merged.get("ry").map(String::as_str), "ry")?;
            let rx = rx_attr.or(ry_attr).unwrap_or(0.0);
            let ry = ry_attr.or(rx_attr).unwrap_or(0.0);
            let axis = axis_scale(&mat);
            let plain = rx == 0.0
                && ry == 0.0
                && axis.is_some()
                && (paint.stroke == "none"
                    || paint.stroke == "transparent"
                    || not_gt(paint.stroke_width, 0.0));
            if plain {
                let (asx, asy, atx, aty) = axis.unwrap();
                let px = ((asx * x + atx - vb_x) * logical_width * density_f) / vb_w;
                let py = ((asy * y + aty - vb_y) * logical_height * density_f) / vb_h;
                let pw = w * asx * sx;
                let ph = h * asy * sy;
                finish_fast(
                    &mut shapes,
                    &paint,
                    Cover::Rect {
                        x: px,
                        y: py,
                        w: pw,
                        h: ph,
                    },
                    [px - 1.0, py - 1.0, px + pw + 1.0, py + ph + 1.0],
                    &paint.fill,
                    opacity * paint.fill_opacity,
                )?;
                continue;
            }
            let pts = rounded_rect(x, y, w, h, rx, ry);
            add_geometry(
                &mut shapes,
                &placed,
                &paint,
                opacity,
                &[Subpath { pts, closed: true }],
                vb_x,
                vb_y,
            )?;
            continue;
        }

        if name == "path" {
            let d = match merged.get("d") {
                Some(d) if !d.is_empty() => d,
                _ => continue,
            };
            let subpaths = parse_subpaths(d)?;
            add_geometry(&mut shapes, &placed, &paint, opacity, &subpaths, vb_x, vb_y)?;
            continue;
        }
        if name == "polyline" || name == "polygon" {
            let pts = parse_points(merged.get("points").map(String::as_str))?;
            add_geometry(
                &mut shapes,
                &placed,
                &paint,
                opacity,
                &[Subpath {
                    pts,
                    closed: name == "polygon",
                }],
                vb_x,
                vb_y,
            )?;
            continue;
        }
        if name == "line" {
            let x1 = length_of(merged.get("x1").map(String::as_str), "x1")?.unwrap_or(0.0);
            let y1 = length_of(merged.get("y1").map(String::as_str), "y1")?.unwrap_or(0.0);
            let x2 = length_of(merged.get("x2").map(String::as_str), "x2")?.unwrap_or(0.0);
            let y2 = length_of(merged.get("y2").map(String::as_str), "y2")?.unwrap_or(0.0);
            add_geometry(
                &mut shapes,
                &placed,
                &paint,
                opacity,
                &[Subpath {
                    pts: vec![[x1, y1], [x2, y2]],
                    closed: false,
                }],
                vb_x,
                vb_y,
            )?;
        }
    }

    if !root {
        return Err("svg bake: missing <svg>".to_string());
    }
    let pix_x = (logical_width * density_f) / vb_w;
    let pix_y = (logical_height * density_f) / vb_h;
    if pix_x != 1.0 || pix_y != 1.0 {
        for shape in &mut shapes {
            if let Cover::Poly { contours, .. } = &mut shape.cover {
                for contour in contours.iter_mut() {
                    for p in contour.iter_mut() {
                        p[0] *= pix_x;
                        p[1] *= pix_y;
                    }
                }
                shape.bbox = [
                    shape.bbox[0] * pix_x,
                    shape.bbox[1] * pix_y,
                    shape.bbox[2] * pix_x,
                    shape.bbox[3] * pix_y,
                ];
            }
        }
    }

    if shapes.is_empty() {
        return Err("svg bake: no supported shapes".to_string());
    }
    let width_f = logical_width * density_f;
    let height_f = logical_height * density_f;
    let width = width_f as i64;
    let height = height_f as i64;
    let mut rgba = vec![0u8; (width * height * 4) as usize];
    let ss = SVG_SUPERSAMPLE;
    let samples = (ss * ss) as f64;
    for s in &shapes {
        let [bx0, by0, bx1, by1] = s.bbox;
        let x0 = (0.0f64.max(bx0.floor())) as i64;
        let y0 = (0.0f64.max(by0.floor())) as i64;
        let x1 = width.min(bx1.ceil() as i64);
        let y1 = height.min(by1.ceil() as i64);
        for y in y0..y1 {
            for x in x0..x1 {
                let mut covered = 0.0f64;
                match &s.cover {
                    Cover::Rect { x: cx, y: cy, w, h } => {
                        let xf = x as f64;
                        let yf = y as f64;
                        let ox = 0.0f64.max((xf + 1.0).min(cx + w) - xf.max(*cx));
                        let oy = 0.0f64.max((yf + 1.0).min(cy + h) - yf.max(*cy));
                        covered = ox * oy * samples;
                    }
                    Cover::Circle { cx, cy, r } => {
                        let rr = r * r;
                        for yy in 0..ss {
                            let py = y as f64 + (yy as f64 + 0.5) / ss as f64;
                            for xx in 0..ss {
                                let px = x as f64 + (xx as f64 + 0.5) / ss as f64;
                                let dx = px - cx;
                                let dy = py - cy;
                                if dx * dx + dy * dy <= rr {
                                    covered += 1.0;
                                }
                            }
                        }
                    }
                    Cover::Ellipse { cx, cy, rx, ry } => {
                        for yy in 0..ss {
                            let py = y as f64 + (yy as f64 + 0.5) / ss as f64;
                            for xx in 0..ss {
                                let px = x as f64 + (xx as f64 + 0.5) / ss as f64;
                                let dx = (px - cx) / rx;
                                let dy = (py - cy) / ry;
                                if dx * dx + dy * dy <= 1.0 {
                                    covered += 1.0;
                                }
                            }
                        }
                    }
                    Cover::Poly { contours, even_odd } => {
                        for yy in 0..ss {
                            let py = y as f64 + (yy as f64 + 0.5) / ss as f64;
                            for xx in 0..ss {
                                let px = x as f64 + (xx as f64 + 0.5) / ss as f64;
                                if point_in_contours(contours, px, py, *even_odd) {
                                    covered += 1.0;
                                }
                            }
                        }
                    }
                }
                if covered > 0.0 {
                    let cov01 = covered / samples;
                    let i = ((y * width + x) * 4) as usize;
                    if s.hole {
                        erase(&mut rgba, i, cov01);
                    } else {
                        source_over(&mut rgba, i, s.rgba, (s.rgba[3] / 255.0) * cov01);
                    }
                }
            }
        }
    }
    Ok(DecodedImage {
        width: width as u32,
        height: height as u32,
        rgba,
    })
}
