//! Lightning CSS bundling, browser-target lowering, and minification for `xtool_core`.

use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, RwLock};

use lightningcss::bundler::{Bundler, FileProvider, ResolveResult, SourceProvider};
use lightningcss::error::{Error, ParserError};
use lightningcss::printer::PrinterOptions;
use lightningcss::stylesheet::{MinifyOptions, ParserOptions, StyleSheet};
use lightningcss::targets::{Browsers, Targets};
use parcel_sourcemap::SourceMap;
use serde::Deserialize;

#[cfg(feature = "js-bundler")]
use std::borrow::Cow;
#[cfg(feature = "js-bundler")]
use rolldown_common::ModuleType;
#[cfg(feature = "js-bundler")]
use rolldown_plugin::{
    HookLoadArgs, HookLoadOutput, HookLoadReturn, HookUsage, Plugin, SharedLoadPluginContext,
};

#[cfg(feature = "js-bundler")]
use super::ext_syntax::PluginDiagnostics;
#[cfg(feature = "js-bundler")]
use super::shared_fs::{normalize as normalize_vfs_path, SharedFs};

#[derive(Debug, Default, Deserialize)]
pub struct CssProcessRequest {
    #[serde(default)]
    pub code: Option<String>,
    #[serde(default)]
    pub input_path: Option<String>,
    #[serde(default)]
    pub output_path: Option<String>,
    #[serde(default)]
    pub sourcemap_path: Option<String>,
    #[serde(default)]
    pub filename: Option<String>,
    #[serde(default)]
    pub bundle: Option<bool>,
    #[serde(default)]
    pub minify: Option<bool>,
    #[serde(default)]
    pub sourcemap: Option<bool>,
    #[serde(default)]
    pub targets: Option<Vec<String>>,
    #[serde(default)]
    pub error_recovery: Option<bool>,
    #[serde(default)]
    pub unused_symbols: Option<Vec<String>>,
    #[serde(default)]
    pub return_code: Option<bool>,
}

pub struct CssProcessOutput {
    pub input_bytes: usize,
    pub output_bytes: usize,
    pub code: String,
    pub map: Option<String>,
    pub warnings: Vec<String>,
}

fn resolve_targets(queries: Option<&Vec<String>>) -> Result<Targets, String> {
    let Some(list) = queries else {
        return Ok(Targets::default());
    };
    let non_empty: Vec<&str> = list
        .iter()
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .collect();
    if non_empty.is_empty() {
        return Ok(Targets::default());
    }
    let browsers = Browsers::from_browserslist(&non_empty)
        .map_err(|err| format!("css targets browserslist error: {err}"))?;
    Ok(Targets::from(browsers))
}

fn finish_stylesheet<'i>(
    stylesheet: &mut StyleSheet<'i>,
    label: &str,
    minify: bool,
    targets: Targets,
    unused_symbols: HashSet<String>,
    mut source_map: Option<&mut SourceMap>,
) -> Result<(String, Option<String>), String> {
    if minify || targets.browsers.is_some() {
        stylesheet
            .minify(MinifyOptions {
                targets,
                unused_symbols,
                ..Default::default()
            })
            .map_err(|e| format!("css_process: minify '{label}': {e}"))?;
    }
    let printed = stylesheet
        .to_css(PrinterOptions {
            minify,
            targets,
            source_map: source_map.as_deref_mut(),
            ..Default::default()
        })
        .map_err(|e| format!("css_process: print '{label}': {e}"))?;
    let map_json = match source_map {
        Some(sm) => Some(
            sm.to_json(None)
                .map_err(|e| format!("css_process: sourcemap '{label}': {e}"))?,
        ),
        None => None,
    };
    Ok((printed.code, map_json))
}

pub fn process_css(req: &CssProcessRequest) -> Result<CssProcessOutput, String> {
    let minify = req.minify.unwrap_or(true);
    let want_map = req.sourcemap.unwrap_or(false) || req.sourcemap_path.is_some();
    let error_recovery = req.error_recovery.unwrap_or(true);
    let targets = resolve_targets(req.targets.as_ref())?;
    let unused_symbols: HashSet<String> = req
        .unused_symbols
        .as_ref()
        .map(|list| list.iter().cloned().collect())
        .unwrap_or_default();

    let use_bundle = match (req.bundle, &req.input_path, &req.code) {
        (Some(b), Some(_), None) => b,
        (None, Some(_), None) => true,
        _ => false,
    };

    let filename = req
        .filename
        .clone()
        .or_else(|| req.input_path.clone())
        .unwrap_or_else(|| "style.css".to_owned());

    let mut source_map = want_map.then(|| SourceMap::new(""));
    let mut collected_warnings: Vec<String> = Vec::new();
    let (input_bytes, code, map) = if use_bundle {
        let in_path = req
            .input_path
            .as_deref()
            .ok_or_else(|| "css_process: missing input_path".to_owned())?;
        let raw_bytes = fs::metadata(in_path)
            .map(|m| m.len() as usize)
            .or_else(|_| fs::read(in_path).map(|b| b.len()))
            .map_err(|e| format!("css_process: read '{in_path}': {e}"))?;

        let provider = FileProvider::new();
        let warnings_sink: Option<Arc<RwLock<Vec<Error<ParserError<'_>>>>>> =
            error_recovery.then(|| Arc::new(RwLock::new(Vec::new())));
        let parser_opts = ParserOptions {
            filename: filename.clone(),
            error_recovery,
            warnings: warnings_sink.as_ref().map(Arc::clone),
            ..Default::default()
        };
        let mut stylesheet = {
            let mut bundler = Bundler::new(&provider, source_map.as_mut(), parser_opts);
            bundler
                .bundle(Path::new(in_path))
                .map_err(|e| format!("css_process: bundle '{in_path}': {e}"))?
        };
        if let Some(sink) = &warnings_sink {
            if let Ok(list) = sink.read() {
                collected_warnings.extend(list.iter().map(|w| w.to_string()));
            }
        }
        let (code, map_json) = finish_stylesheet(
            &mut stylesheet,
            in_path,
            minify,
            targets,
            unused_symbols,
            source_map.as_mut(),
        )?;
        (raw_bytes, code, map_json)
    } else {
        let owned_source: String = if let Some(code) = &req.code {
            code.clone()
        } else if let Some(in_path) = &req.input_path {
            fs::read_to_string(in_path)
                .map_err(|e| format!("css_process: read '{in_path}': {e}"))?
        } else {
            return Err("css_process: either 'code' or 'input_path' must be provided".to_owned());
        };
        let input_bytes = owned_source.len();
        if let Some(sm) = source_map.as_mut() {
            sm.add_source(&filename);
            let _ = sm.set_source_content(0, &owned_source);
        }
        let warnings_sink: Option<Arc<RwLock<Vec<Error<ParserError<'_>>>>>> =
            error_recovery.then(|| Arc::new(RwLock::new(Vec::new())));
        let parser_opts = ParserOptions {
            filename: filename.clone(),
            error_recovery,
            warnings: warnings_sink.as_ref().map(Arc::clone),
            ..Default::default()
        };
        let mut stylesheet = StyleSheet::parse(&owned_source, parser_opts)
            .map_err(|e| format!("css_process: parse '{filename}': {e}"))?;
        if let Some(sink) = &warnings_sink {
            if let Ok(list) = sink.read() {
                collected_warnings.extend(list.iter().map(|w| w.to_string()));
            }
        }
        let (code, map_json) = finish_stylesheet(
            &mut stylesheet,
            &filename,
            minify,
            targets,
            unused_symbols,
            source_map.as_mut(),
        )?;
        (input_bytes, code, map_json)
    };

    Ok(CssProcessOutput {
        input_bytes,
        output_bytes: code.len(),
        code,
        map,
        warnings: collected_warnings,
    })
}

/// Processes raw CSS text in-memory (e.g. CSS extracted from JS imports).
pub fn process_css_string(
    code: &str,
    filename: &str,
    minify: bool,
    targets: Option<&[String]>,
) -> Result<String, String> {
    let out = process_css(&CssProcessRequest {
        code: Some(code.to_owned()),
        filename: Some(filename.to_owned()),
        bundle: Some(false),
        minify: Some(minify),
        sourcemap: Some(false),
        targets: targets.map(|t| t.to_vec()),
        error_recovery: Some(true),
        return_code: Some(true),
        ..Default::default()
    })?;
    Ok(out.code)
}

#[cfg(feature = "js-bundler")]
struct SharedFsCssProvider {
    store: SharedFs,
    inputs: Mutex<Vec<*mut String>>,
}

#[cfg(feature = "js-bundler")]
impl SharedFsCssProvider {
    fn new(store: SharedFs) -> Self {
        Self {
            store,
            inputs: Mutex::new(Vec::new()),
        }
    }
}

#[cfg(feature = "js-bundler")]
unsafe impl Sync for SharedFsCssProvider {}
#[cfg(feature = "js-bundler")]
unsafe impl Send for SharedFsCssProvider {}

#[cfg(feature = "js-bundler")]
impl Drop for SharedFsCssProvider {
    fn drop(&mut self) {
        if let Ok(ptrs) = self.inputs.lock() {
            for &ptr in ptrs.iter() {
                unsafe {
                    drop(Box::from_raw(ptr));
                }
            }
        }
    }
}

#[cfg(feature = "js-bundler")]
impl SourceProvider for SharedFsCssProvider {
    type Error = std::io::Error;

    fn read<'a>(&'a self, file: &Path) -> Result<&'a str, Self::Error> {
        let key = file.to_string_lossy();
        let source = self.store.text(&key).ok_or_else(|| {
            std::io::Error::new(
                std::io::ErrorKind::NotFound,
                format!("virtual CSS file not found: '{key}'"),
            )
        })?;
        let ptr = Box::into_raw(Box::new(source));
        self.inputs.lock().unwrap().push(ptr);
        Ok(unsafe { &*ptr })
    }

    fn resolve(&self, specifier: &str, originating_file: &Path) -> Result<ResolveResult, Self::Error> {
        let trimmed = specifier.trim();
        let lower = trimmed.to_ascii_lowercase();
        if lower.starts_with("http://") || lower.starts_with("https://") || lower.starts_with("//") {
            return Ok(ResolveResult::External(trimmed.to_owned()));
        }
        let path: PathBuf = if Path::new(trimmed).is_absolute() {
            normalize_vfs_path(Path::new(trimmed))
        } else {
            let base = originating_file.parent().unwrap_or_else(|| Path::new("/"));
            normalize_vfs_path(&base.join(trimmed))
        };
        Ok(ResolveResult::File(path))
    }
}

/// Rolldown `load` plugin that intercepts `import "./foo.css"`, bundles `@import`
/// dependencies via Lightning CSS (over `SharedFs` or disk), collects the CSS
/// for post-bundle minification/target-lowering, and hands Rolldown a JS stub.
#[cfg(feature = "js-bundler")]
pub struct CssImportPlugin {
    pub store: Option<SharedFs>,
    pub collected: Arc<Mutex<Vec<(String, String)>>>,
    pub diagnostics: PluginDiagnostics,
}

#[cfg(feature = "js-bundler")]
impl std::fmt::Debug for CssImportPlugin {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("CssImportPlugin")
    }
}

#[cfg(feature = "js-bundler")]
impl CssImportPlugin {
    fn bundle_css_entry(&self, path: &str) -> Result<String, String> {
        let parser_opts = ParserOptions {
            filename: path.to_owned(),
            error_recovery: true,
            ..Default::default()
        };
        if let Some(store) = &self.store {
            let provider = SharedFsCssProvider::new(store.clone());
            let mut bundler = Bundler::new(&provider, None, parser_opts);
            let sheet = bundler
                .bundle(Path::new(path))
                .map_err(|e| format!("css bundle '{path}': {e}"))?;
            let printed = sheet
                .to_css(PrinterOptions::default())
                .map_err(|e| format!("css print '{path}': {e}"))?;
            Ok(printed.code)
        } else {
            let provider = FileProvider::new();
            let mut bundler = Bundler::new(&provider, None, parser_opts);
            let sheet = bundler
                .bundle(Path::new(path))
                .map_err(|e| format!("css bundle '{path}': {e}"))?;
            let printed = sheet
                .to_css(PrinterOptions::default())
                .map_err(|e| format!("css print '{path}': {e}"))?;
            Ok(printed.code)
        }
    }
}

#[cfg(feature = "js-bundler")]
impl Plugin for CssImportPlugin {
    fn name(&self) -> Cow<'static, str> {
        "mx:css-import".into()
    }

    fn register_hook_usage(&self) -> HookUsage {
        HookUsage::Load
    }

    async fn load(
        &self,
        _ctx: SharedLoadPluginContext,
        args: &HookLoadArgs<'_>,
    ) -> HookLoadReturn {
        if args.id.starts_with('\0') {
            return Ok(None);
        }
        let clean = args.id.split(['?', '#']).next().unwrap_or(args.id);
        if !clean.to_ascii_lowercase().ends_with(".css") {
            return Ok(None);
        }
        let css = match self.bundle_css_entry(clean) {
            Ok(c) => c,
            Err(err) => {
                if let Ok(mut msgs) = self.diagnostics.lock() {
                    msgs.errors.push(err.clone());
                }
                return Err(anyhow::anyhow!("{err}"));
            }
        };
        if !css.trim().is_empty() {
            if let Ok(mut list) = self.collected.lock() {
                if !list.iter().any(|(existing, _)| existing == clean) {
                    list.push((clean.to_owned(), css));
                }
            }
        }
        Ok(Some(HookLoadOutput {
            code: "export default \"\";\n".into(),
            module_type: Some(ModuleType::Js),
            ..Default::default()
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn minifies_comments_colors_shorthands_and_duplicate_rules() {
        let src = r#"
/* header comment */
.btn {
  color: #ffffff;
  margin-top: 10px;
  margin-right: 10px;
  margin-bottom: 10px;
  margin-left: 10px;
}
.primary {
  color: #ffffff;
  margin: 10px;
}
"#;
        let out = process_css(&CssProcessRequest {
            code: Some(src.to_owned()),
            minify: Some(true),
            ..Default::default()
        })
        .expect("minify");
        assert!(out.output_bytes < out.input_bytes);
        assert!(!out.code.contains("header comment"), "{}", out.code);
        assert!(out.code.contains("#fff"), "{}", out.code);
        assert!(out.code.contains("margin:10px"), "{}", out.code);
        assert!(out.code.contains(".btn,.primary"), "{}", out.code);
    }

    #[test]
    fn bundles_at_import_across_files_and_emits_sourcemap() {
        let unique = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("xtool_css_bundle_{unique}"));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let tokens = dir.join("tokens.css");
        let entry = dir.join("entry.css");
        fs::write(&tokens, ":root { --accent: #ff0000; }\n").unwrap();
        fs::write(
            &entry,
            "@import \"./tokens.css\";\nbody { color: var(--accent); }\n",
        )
        .unwrap();

        let out = process_css(&CssProcessRequest {
            input_path: Some(entry.to_string_lossy().into_owned()),
            bundle: Some(true),
            minify: Some(true),
            sourcemap: Some(true),
            ..Default::default()
        })
        .expect("bundle");
        let _ = fs::remove_dir_all(&dir);

        assert!(!out.code.contains("@import"), "{}", out.code);
        assert!(out.code.contains("--accent:red") || out.code.contains("--accent:#f00"), "{}", out.code);
        assert!(out.code.contains("color:var(--accent)"), "{}", out.code);
        let map = out.map.expect("sourcemap");
        assert!(map.contains("\"mappings\""), "{map}");
    }

    #[test]
    fn lowers_modern_css_nesting_for_older_browser_targets() {
        let src = ".card { color: #111111; & .title { font-weight: 700; } }";
        let out = process_css(&CssProcessRequest {
            code: Some(src.to_owned()),
            minify: Some(true),
            targets: Some(vec!["chrome >= 90".to_owned()]),
            ..Default::default()
        })
        .expect("targets");
        assert!(out.code.contains(".card .title"), "{}", out.code);
        assert!(!out.code.contains('&'), "{}", out.code);
    }

    #[test]
    fn error_recovery_tolerates_invalid_declaration() {
        let src = ".ok { color: #000000; } @broken { ??? }\n";
        let out = process_css(&CssProcessRequest {
            code: Some(src.to_owned()),
            minify: Some(true),
            error_recovery: Some(true),
            ..Default::default()
        })
        .expect("error recovery");
        assert!(out.code.contains(".ok{color:#000}"), "{}", out.code);
    }
}
