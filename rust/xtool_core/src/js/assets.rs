//! Pure in-memory static asset imports and pre-baking plugin over `SharedFs`.
//!
//! Resolves asset imports (`png`, `svg`, `wav`, `ttf`, `glb`, ...), strips
//! `with { type: "..." }` import attributes for downstream runtimes (e.g. Hermes),
//! and bakes SVG/PNG/sprite assets in-memory using [`super::bake`].

use std::borrow::Cow;
use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, Mutex};

use oxc_allocator::Allocator;
use oxc_ast::ast::{ImportAttributeKey, Statement};
use oxc_parser::Parser;
use oxc_span::{SourceType, Span};
use rolldown_common::ModuleType;
use rolldown_plugin::{
    HookLoadArgs, HookLoadOutput, HookLoadReturn, HookResolveIdArgs, HookResolveIdOutput,
    HookResolveIdReturn, HookTransformArgs, HookTransformOutput, HookTransformOutputMap,
    HookTransformReturn, HookUsage, Plugin, PluginContext, SharedLoadPluginContext,
    SharedTransformPluginContext,
};

use super::bake;
use super::ext_syntax::PluginDiagnostics;
use super::shared_fs::{normalize as normalize_vfs_path, Kind, SharedFs};

pub const IMPORT_TYPES: [&str; 7] = ["image", "sprite", "video", "audio", "font", "bit", "mesh"];

const FAMILIES: &[(&str, &[&str])] = &[
    ("png", &["image", "sprite"]),
    ("jpg", &["image", "sprite"]),
    ("jpeg", &["image", "sprite"]),
    ("webp", &["image", "sprite"]),
    ("gif", &["image", "sprite"]),
    ("svg", &["image", "sprite"]),
    ("mp4", &["video"]),
    ("webm", &["video"]),
    ("mov", &["video"]),
    ("wav", &["audio"]),
    ("mp3", &["audio"]),
    ("ogg", &["audio"]),
    ("flac", &["audio"]),
    ("ttf", &["font"]),
    ("otf", &["font"]),
    ("bits", &["bit"]),
    ("bin", &["bit"]),
    ("glb", &["mesh"]),
    ("gltf", &["mesh"]),
];

/// One asset referenced during bundling, optionally baked into binary bytes.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Asset {
    pub id: String,
    pub kind: String,
    pub file: String,
    pub ext: String,
    pub derived_from: String,
    pub pixels: (u32, u32),
    pub bytes: Vec<u8>,
}

impl Asset {
    fn lazy(id: String, kind: &str, file: String) -> Asset {
        let ext = extension(&file).unwrap_or_default();
        Asset {
            id,
            kind: kind.to_owned(),
            file,
            ext,
            derived_from: String::new(),
            pixels: (0, 0),
            bytes: Vec::new(),
        }
    }

    #[allow(dead_code)]
    pub fn is_baked(&self) -> bool {
        !self.bytes.is_empty()
    }
}

#[derive(Default)]
pub struct Assets {
    types: Mutex<HashMap<(String, String), String>>,
    planned: Mutex<HashMap<String, Planned>>,
    records: Mutex<Vec<Asset>>,
}

#[derive(Clone, Debug)]
struct Planned {
    id: String,
    kind: String,
    file: String,
    app_dir: String,
}

#[derive(Default)]
pub struct Bakes {
    entries: Mutex<HashMap<BakeKey, Arc<Asset>>>,
}

#[derive(Clone, PartialEq, Eq, Hash)]
enum BakeKey {
    Sprite(Vec<u8>, Option<SpriteMeta>, u32),
    Svg(Vec<u8>, Option<ImageMeta>, u32, String),
    Image(Vec<u8>, Option<Vec<u8>>, ImageMeta, u32),
}

impl std::fmt::Debug for Bakes {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Bakes")
    }
}

impl std::fmt::Debug for Assets {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Assets")
    }
}

impl Assets {
    pub fn records(&self) -> Vec<Asset> {
        let mut records = self
            .records
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone();
        records.sort();
        records.dedup();
        records
    }

    fn plan(&self, virtual_id: &str, planned: Planned) {
        self.planned
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .insert(virtual_id.to_owned(), planned);
    }

    fn record(&self, asset: Asset) {
        self.records
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(asset);
    }
}

pub fn extension(file: &str) -> Option<String> {
    if file.contains(['?', '#']) {
        return None;
    }
    let dot = file.rfind('.')?;
    if file.rfind('/').is_some_and(|slash| slash > dot) {
        return None;
    }
    let ext = file[dot + 1..].to_lowercase();
    (!ext.is_empty()).then_some(ext)
}

pub fn family(ext: &str) -> Option<&'static [&'static str]> {
    FAMILIES
        .iter()
        .find(|(name, _)| *name == ext)
        .map(|(_, family)| *family)
}

pub fn resolve_type(ext: &str, requested: Option<&str>) -> Result<&'static str, String> {
    let Some(family) = family(ext) else {
        return Err(format!(
            "cannot import .{ext}. Asset imports are {} files.",
            IMPORT_TYPES.join(", ")
        ));
    };
    let Some(requested) = requested else {
        return Ok(family[0]);
    };
    if !IMPORT_TYPES.contains(&requested) {
        return Err(format!(
            "asset type \"{requested}\" is not supported. Use one of {}.",
            IMPORT_TYPES.join(", ")
        ));
    }
    if !family.contains(&requested) {
        return Err(format!(
            "a .{ext} file cannot be filed as {requested}. Use {}.",
            family.join(" or ")
        ));
    }
    Ok(family
        .iter()
        .find(|kind| **kind == requested)
        .expect("verified above"))
}

pub fn logical_id(app_dir: &str, file: &str) -> Option<String> {
    let app_norm = app_dir.replace('\\', "/");
    let file_norm = file.replace('\\', "/");
    let root = app_norm.trim_end_matches('/');
    let rest = if root.is_empty() {
        file_norm.strip_prefix('/')?
    } else {
        file_norm.strip_prefix(root)?.strip_prefix('/')?
    };
    if !is_logical_id(rest) {
        return None;
    }
    Some(rest.to_owned())
}

pub fn is_logical_id(id: &str) -> bool {
    const MAX: usize = 512;
    if id.is_empty() || id.len() > MAX {
        return false;
    }
    let path = match id.split_once(':') {
        Some((prefix, rest)) => {
            if !IMPORT_TYPES.contains(&prefix) {
                return false;
            }
            rest
        }
        None => id,
    };
    !path.is_empty()
        && path.split('/').all(|segment| {
            !segment.is_empty()
                && segment != "."
                && segment != ".."
                && !segment.chars().any(|c| {
                    c == '\\' || c == ':' || c == '?' || c == '#' || c < ' ' || c == '\u{7f}'
                })
        })
}

fn owning_app_dir(store: &SharedFs, importer: &str, root: &str) -> String {
    let root_norm = root.replace('\\', "/");
    let root = root_norm.trim_end_matches('/');
    let importer_norm = importer.replace('\\', "/");
    let mut dir = importer_norm.rsplit_once('/').map_or("/", |(dir, _)| dir);
    loop {
        for marker_name in ["mx.jsonc", "mx.toml", "alchemy.run.ts"] {
            let marker = format!("{dir}/{marker_name}");
            if store.kind(Path::new(&marker)) == Some(Kind::File) {
                return dir.to_owned();
            }
        }
        if dir == root || dir.is_empty() || dir == "/" {
            return root.to_owned();
        }
        dir = dir
            .rsplit_once('/')
            .map_or("/", |(dir, _)| if dir.is_empty() { "/" } else { dir });
    }
}

#[derive(Debug)]
struct Declared {
    specifier: String,
    kind: String,
}

fn declared_types(source: &str, path: &str) -> Vec<(Declared, Span)> {
    let source_type = SourceType::from_path(path).unwrap_or_default();
    let allocator = Allocator::default();
    let parsed = Parser::new(&allocator, source, source_type.with_module(true)).parse();
    if parsed.diagnostics.has_errors() {
        return Vec::new();
    }
    let mut found = Vec::new();
    let mut record =
        |specifier: &str, clause: Option<&oxc_ast::ast::WithClause<'_>>, blank: Span| {
            let Some(clause) = clause else {
                return;
            };
            let Some(ext) = extension(specifier) else {
                return;
            };
            if family(&ext).is_none() {
                return;
            }
            let kind = clause.with_entries.iter().find_map(|entry| {
                let name = match &entry.key {
                    ImportAttributeKey::Identifier(name) => name.name.as_str(),
                    ImportAttributeKey::StringLiteral(name) => name.value.as_str()?,
                };
                if name != "type" {
                    return None;
                }
                entry.value.value.as_str().map(str::to_owned)
            });
            let Some(kind) = kind else {
                return;
            };
            found.push((
                Declared {
                    specifier: specifier.to_owned(),
                    kind,
                },
                blank,
            ));
        };
    for statement in &parsed.program.body {
        match statement {
            Statement::ImportDeclaration(import) => {
                if let Some(specifier) = import.source.value.as_str() {
                    let blank = clause_span(import.source.span.end, import.span.end, source);
                    record(specifier, import.with_clause.as_deref(), blank);
                }
            }
            Statement::ExportFromDeclaration(export) => {
                if let Some(specifier) = export.source.value.as_str() {
                    let blank = clause_span(export.source.span.end, export.span.end, source);
                    record(specifier, export.with_clause.as_deref(), blank);
                }
            }
            Statement::ExportAllDeclaration(export) => {
                if let Some(specifier) = export.source.value.as_str() {
                    let blank = clause_span(export.source.span.end, export.span.end, source);
                    record(specifier, export.with_clause.as_deref(), blank);
                }
            }
            _ => {}
        }
    }
    found
}

fn clause_span(after_specifier: u32, statement_end: u32, source: &str) -> Span {
    let text = &source[after_specifier as usize..statement_end as usize];
    let trailing = text.len() - text.trim_end_matches(';').len();
    Span::new(after_specifier, statement_end - trailing as u32)
}

pub struct AssetPlugin {
    pub store: SharedFs,
    pub root: String,
    pub density: u32,
    pub assets: Arc<Assets>,
    pub bakes: Arc<Bakes>,
    pub diagnostics: PluginDiagnostics,
}

impl std::fmt::Debug for AssetPlugin {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AssetPlugin")
            .field("root", &self.root)
            .field("density", &self.density)
            .finish()
    }
}

fn virtual_id(kind: &str, id: &str) -> String {
    format!("\0mx-asset:{kind}:{id}")
}

fn bundled_module(id: &str) -> String {
    format!("export default Object.freeze({{ kind: \"bundled\", id: {id:?} }});\n")
}

impl Plugin for AssetPlugin {
    fn name(&self) -> Cow<'static, str> {
        "mx:asset".into()
    }

    fn register_hook_usage(&self) -> HookUsage {
        HookUsage::Transform | HookUsage::ResolveId | HookUsage::Load
    }

    async fn transform(
        &self,
        _ctx: SharedTransformPluginContext,
        args: &HookTransformArgs<'_>,
    ) -> HookTransformReturn {
        if !args.code.contains(" with ") {
            return Ok(None);
        }
        let clauses = declared_types(args.code, args.id);
        if clauses.is_empty() {
            return Ok(None);
        }
        {
            let mut types = self
                .assets
                .types
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            for (declared, _) in &clauses {
                types.insert(
                    (args.id.to_owned(), declared.specifier.clone()),
                    declared.kind.clone(),
                );
            }
        }
        let mut code = args.code.to_string();
        for (_, span) in clauses {
            let start = span.start as usize;
            let end = span.end as usize;
            let blanked: String = code[start..end]
                .chars()
                .map(|c| if c == '\n' { '\n' } else { ' ' })
                .collect();
            code.replace_range(start..end, &blanked);
        }
        Ok(Some(HookTransformOutput {
            code: Some(code),
            map: HookTransformOutputMap::Null,
            module_type: None,
            side_effects: None,
            ..Default::default()
        }))
    }

    async fn resolve_id(
        &self,
        _ctx: &PluginContext,
        args: &HookResolveIdArgs<'_>,
    ) -> HookResolveIdReturn {
        let Some(importer) = args.importer else {
            return Ok(None);
        };
        let specifier = args.specifier;
        if !(specifier.starts_with("./")
            || specifier.starts_with("../")
            || specifier.starts_with('/'))
        {
            return Ok(None);
        }
        let Some(ext) = extension(specifier) else {
            return Ok(None);
        };
        if family(&ext).is_none() {
            return Ok(None);
        }
        let file = normalize_vfs_path(
            &Path::new(importer)
                .parent()
                .unwrap_or_else(|| Path::new("/"))
                .join(specifier),
        );
        if self.store.kind(&file) != Some(Kind::File) {
            return Ok(None);
        }
        let file = file.to_string_lossy().replace('\\', "/");
        let declared = self
            .assets
            .types
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .get(&(importer.to_owned(), specifier.to_owned()))
            .cloned();
        let kind = resolve_type(&ext, declared.as_deref())
            .map_err(|message| anyhow::anyhow!("{message} ({specifier})"))?;
        if kind == "sprite" && ext != "png" && ext != "svg" {
            return Err(anyhow::anyhow!(
                "sprite import {specifier} must be a png or svg, not .{ext}"
            ));
        }
        let app_dir = owning_app_dir(&self.store, importer, &self.root);
        let logical = logical_id(&app_dir, &file).ok_or_else(|| {
            anyhow::anyhow!(
                "{specifier} is outside the app directory ({app_dir}); only files in it have a logical id"
            )
        })?;
        let vid = virtual_id(kind, &logical);
        self.assets.plan(
            &vid,
            Planned {
                id: logical,
                kind: kind.to_owned(),
                file,
                app_dir,
            },
        );
        Ok(Some(HookResolveIdOutput::from_id(vid)))
    }

    async fn load(
        &self,
        _ctx: SharedLoadPluginContext,
        args: &HookLoadArgs<'_>,
    ) -> HookLoadReturn {
        if !args.id.starts_with("\0mx-asset:") {
            return Ok(None);
        }
        let planned = self
            .assets
            .planned
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .get(args.id)
            .cloned()
            .ok_or_else(|| anyhow::anyhow!("asset {} was not planned", args.id))?;
        let asset =
            bake_asset(&self.store, &planned, self.density, &self.bakes).map_err(|message| {
                let message = format!("asset: {message}");
                if let Ok(mut msgs) = self.diagnostics.lock() {
                    msgs.errors.push(message.clone());
                }
                anyhow::anyhow!("{message}")
            })?;
        self.assets.record(asset.clone());
        Ok(Some(HookLoadOutput {
            code: bundled_module(&asset.id).into(),
            module_type: Some(ModuleType::Js),
            ..Default::default()
        }))
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct SpriteMeta {
    cols: u32,
    rows: u32,
    frames: u32,
    step: u32,
    psm: Option<u32>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Hash)]
struct ImageMeta {
    linear: bool,
    psm: Option<u32>,
}

impl ImageMeta {
    fn is_empty(&self) -> bool {
        !self.linear && self.psm.is_none()
    }
}

fn density_variant(path: &str, density: u32) -> Option<String> {
    if density <= 1 {
        return None;
    }
    let (stem, ext) = match path.rfind('.') {
        Some(dot) if path.rfind('/').is_none_or(|slash| slash < dot) => {
            (&path[..dot], &path[dot..])
        }
        _ => (path, ""),
    };
    Some(format!("{stem}@{density}x{ext}"))
}

fn meta_document(store: &SharedFs, app_dir: &str, name: &str) -> Option<serde_json::Value> {
    let text = store.text(&format!("{app_dir}/{name}"))?;
    serde_json::from_str(&text).ok()
}

fn positive_int(value: Option<&serde_json::Value>, field: &str, id: &str) -> Result<u32, String> {
    let number = value.and_then(serde_json::Value::as_u64).unwrap_or(0);
    if number == 0 {
        return Err(format!(
            "sprite import {id} needs {{ cols, rows, frames, step }} in sprites.json ({field} is not a positive integer)"
        ));
    }
    Ok(number as u32)
}

fn sprite_meta(store: &SharedFs, app_dir: &str, id: &str) -> Result<SpriteMeta, String> {
    let needed = || {
        format!(
            "sprite import {id} needs {{ cols, rows, frames, step }} in sprites.json ({app_dir}/sprites.json)"
        )
    };
    let document = meta_document(store, app_dir, "sprites.json").ok_or_else(needed)?;
    let entry = document.get(id).ok_or_else(needed)?;
    let psm = match entry.get("psm").and_then(serde_json::Value::as_u64) {
        Some(value) => Some(value as u32),
        None if entry.get("psm").is_some() => {
            return Err(format!("sprite {id} psm must be an integer"));
        }
        None => None,
    };
    Ok(SpriteMeta {
        cols: positive_int(entry.get("cols"), "cols", id)?,
        rows: positive_int(entry.get("rows"), "rows", id)?,
        frames: positive_int(entry.get("frames"), "frames", id)?,
        step: positive_int(entry.get("step"), "step", id)?,
        psm,
    })
}

fn image_meta(store: &SharedFs, app_dir: &str, id: &str) -> Result<ImageMeta, String> {
    let Some(entry) = meta_document(store, app_dir, "images.json")
        .and_then(|document| document.get(id).filter(|value| value.is_object()).cloned())
    else {
        return Ok(ImageMeta::default());
    };
    let psm = match entry.get("psm").and_then(serde_json::Value::as_u64) {
        Some(value) => Some(value as u32),
        None if entry.get("psm").is_some() => {
            return Err(format!("image {id} psm must be an integer"));
        }
        None => None,
    };
    let linear = match entry.get("linear") {
        Some(value) => value
            .as_bool()
            .ok_or_else(|| format!("image {id} linear must be a boolean"))?,
        None => false,
    };
    Ok(ImageMeta { linear, psm })
}

fn bake_asset(
    store: &SharedFs,
    planned: &Planned,
    density: u32,
    bakes: &Bakes,
) -> Result<Asset, String> {
    let Some(ext) = extension(&planned.file) else {
        return Err(format!("asset {} has no extension", planned.id));
    };
    let variant = density_variant(&planned.file, density)
        .filter(|variant| store.kind(Path::new(variant)) == Some(Kind::File));
    let meta = image_meta(store, &planned.app_dir, &planned.id)?;
    let sprite = match planned.kind.as_str() {
        "sprite" => Some(sprite_meta(store, &planned.app_dir, &planned.id)?),
        _ => None,
    };
    let needed = sprite.is_some() || ext == "svg" || variant.is_some() || !meta.is_empty();
    if !needed {
        return Ok(Asset::lazy(
            planned.id.clone(),
            &planned.kind,
            planned.file.clone(),
        ));
    }

    let base = store
        .bytes(Path::new(&planned.file))
        .ok_or_else(|| format!("asset {} is not in the store", planned.id))?;
    let key = match sprite.clone() {
        Some(sprite) => BakeKey::Sprite(base.clone(), Some(sprite), density),
        None if ext == "svg" => BakeKey::Svg(
            base.clone(),
            Some(meta.clone()),
            density,
            planned.id.clone(),
        ),
        None => {
            let variant_bytes = variant.as_ref().and_then(|path| {
                store
                    .bytes(Path::new(path))
                    .filter(|bytes| bytes != &base)
            });
            BakeKey::Image(base.clone(), variant_bytes, meta.clone(), density)
        }
    };
    if let Some(cached) = bakes
        .entries
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .get(&key)
        .cloned()
    {
        return Ok((*cached).clone());
    }

    let image = raster(planned, &ext, &base, variant.as_deref(), store, density)?;
    let logical_w = image.width;
    let logical_h = image.height;
    let fitted = bake::fit_pot(&image)?;
    let asset = match &sprite {
        Some(sprite) => {
            let frame_w = logical_w / sprite.cols;
            let frame_h = logical_h / sprite.rows;
            let bytes = bake::encode_sprite_entry(&bake::SpriteAtlas {
                atlas_w: fitted.width,
                atlas_h: fitted.height,
                frame_count: sprite.frames,
                cols: sprite.cols,
                frame_step: sprite.step,
                psm: sprite.psm.unwrap_or(bake::wire::psm::PSM_8888),
                rgba: fitted.rgba,
            })?;
            Asset {
                id: planned.id.clone(),
                kind: planned.kind.clone(),
                file: planned.file.clone(),
                ext: "spr".to_owned(),
                derived_from: format!("spriteBake@{density}x"),
                pixels: (frame_w.max(1), frame_h.max(1)),
                bytes,
            }
        }
        None => {
            let bytes = bake::encode_image_entry(
                &fitted,
                meta.psm.unwrap_or(bake::wire::psm::PSM_8888),
                if meta.linear { bake::IMG_FLAG_LINEAR } else { 0 },
            )?;
            Asset {
                id: planned.id.clone(),
                kind: planned.kind.clone(),
                file: planned.file.clone(),
                ext: "img".to_owned(),
                derived_from: format!(
                    "{}{}@{density}x",
                    if ext == "svg" {
                        "svg"
                    } else if variant.is_some() {
                        "density"
                    } else {
                        "imageBake"
                    },
                    if meta.linear { "+linear" } else { "" }
                ),
                pixels: (
                    if variant.is_some() {
                        logical_w / density.max(1)
                    } else {
                        logical_w
                    },
                    if variant.is_some() {
                        logical_h / density.max(1)
                    } else {
                        logical_h
                    },
                ),
                bytes,
            }
        }
    };
    bakes
        .entries
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .insert(key, Arc::new(asset.clone()));
    Ok(asset)
}

fn raster(
    planned: &Planned,
    ext: &str,
    base: &[u8],
    variant: Option<&str>,
    store: &SharedFs,
    density: u32,
) -> Result<bake::DecodedImage, String> {
    if ext == "svg" {
        let text = String::from_utf8(base.to_vec())
            .map_err(|_| format!("asset {} is not UTF-8", planned.id))?;
        return bake::svg::bake_svg(&text, density);
    }
    let source = bake::decode_png(base)?;
    let Some(variant) = variant else {
        return Ok(source);
    };
    let high = store
        .bytes(Path::new(variant))
        .ok_or_else(|| format!("density sibling {variant} is not in the store"))?;
    let high = bake::decode_png(&high)?;
    let (want_w, want_h) = (source.width * density, source.height * density);
    if (high.width, high.height) != (want_w, want_h) {
        return Err(format!(
            "density asset {variant} is {}x{}; expected {want_w}x{want_h} for {} ({}x{} @{density}x)",
            high.width, high.height, planned.file, source.width, source.height
        ));
    }
    Ok(high)
}

/// Minimal standard RFC 4648 base64 encoder for returning baked asset blobs over JSON FFI.
pub fn base64_encode(bytes: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let b0 = u32::from(chunk[0]);
        let b1 = if chunk.len() > 1 { u32::from(chunk[1]) } else { 0 };
        let b2 = if chunk.len() > 2 { u32::from(chunk[2]) } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((n >> 18) & 63) as usize] as char);
        out.push(TABLE[((n >> 12) & 63) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[((n >> 6) & 63) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[(n & 63) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

/// Minimal standard RFC 4648 base64 decoder for injecting binary files into `SharedFs`.
pub fn base64_decode(input: &str) -> Result<Vec<u8>, String> {
    fn val(b: u8) -> Option<u8> {
        match b {
            b'A'..=b'Z' => Some(b - b'A'),
            b'a'..=b'z' => Some(b - b'a' + 26),
            b'0'..=b'9' => Some(b - b'0' + 52),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    }
    let clean: Vec<u8> = input
        .bytes()
        .filter(|b| !b.is_ascii_whitespace())
        .collect();
    if clean.len() % 4 != 0 {
        return Err("invalid base64 length".to_owned());
    }
    let mut out = Vec::with_capacity(clean.len() / 4 * 3);
    for chunk in clean.chunks_exact(4) {
        let a = val(chunk[0]).ok_or_else(|| "invalid base64 character".to_owned())?;
        let b = val(chunk[1]).ok_or_else(|| "invalid base64 character".to_owned())?;
        out.push((a << 2) | (b >> 4));
        if chunk[2] != b'=' {
            let c = val(chunk[2]).ok_or_else(|| "invalid base64 character".to_owned())?;
            out.push((b << 4) | (c >> 2));
            if chunk[3] != b'=' {
                let d = val(chunk[3]).ok_or_else(|| "invalid base64 character".to_owned())?;
                out.push((c << 6) | d);
            }
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn owning_app_dir_recognizes_mx_jsonc_and_mx_toml_in_monorepo() {
        let store = SharedFs::default();
        store.insert_text("/repo/apps/demo/mx.jsonc", "{}\n".to_owned());
        store.insert_text("/repo/apps/legacy/mx.toml", "[app]\n".to_owned());

        assert_eq!(
            owning_app_dir(&store, "/repo/apps/demo/src/index.ts", "/repo"),
            "/repo/apps/demo"
        );
        assert_eq!(
            owning_app_dir(&store, "/repo/apps/legacy/src/main.ts", "/repo"),
            "/repo/apps/legacy"
        );
        assert_eq!(
            owning_app_dir(&store, "/repo/packages/shared/util.ts", "/repo"),
            "/repo"
        );
    }
}
