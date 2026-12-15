//! Rolldown bundler integration with MoonBit-JS Oxc optimization & multi-runtime profiles.
//!
//! Uses a process-wide Tokio multi-thread runtime (`OnceLock`) so synchronous C ABI
//! calls from MoonBit can invoke `rolldown::BundleFactory` without spawning a runtime
//! per build.

use std::borrow::Cow;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

use rolldown::{
    BundleFactory, BundleFactoryOptions, BundlerOptions, InputItem, IsExternal, OutputFormat,
    Platform,
};
use rolldown_common::bundler_options::{BundlerTransformOptions, TypeScriptOptions};
use rolldown_common::{
    BundleMode, CodeSplittingMode, Output, PreserveEntrySignatures, RawMinifyOptions,
    ResolveOptions, SourceMapType,
};
use rolldown_error::EventKind;
use rolldown_plugin::__inner::SharedPluginable;
use rolldown_plugin::{
    HookRenderChunkArgs, HookRenderChunkOutput, HookRenderChunkReturn, HookTransformOutputMap,
    HookUsage, Plugin, PluginContext,
};
use rolldown_utils::indexmap::FxIndexMap;
use serde::Deserialize;

use super::lower_esm;
use super::optimize::{
    optimize_source, JsPassOptions, JsRuntime, OptimizeStats, ResolvedPasses,
};
use super::private_props;
use super::split::{self, EmittedChunk};

fn tokio_runtime() -> Result<&'static tokio::runtime::Runtime, String> {
    static RUNTIME: OnceLock<Result<tokio::runtime::Runtime, String>> = OnceLock::new();
    RUNTIME
        .get_or_init(|| {
            tokio::runtime::Builder::new_multi_thread()
                .thread_name("mx-js-bundler")
                .build()
                .map_err(|err| format!("js bundle: failed to create tokio runtime: {err}"))
        })
        .as_ref()
        .map_err(Clone::clone)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BundleFormat {
    Esm,
    Cjs,
    Iife,
    Script,
}

impl BundleFormat {
    pub fn parse(raw: &str) -> Result<Self, String> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "esm" | "es" | "module" => Ok(Self::Esm),
            "cjs" | "commonjs" => Ok(Self::Cjs),
            "iife" => Ok(Self::Iife),
            "script" | "hermes" => Ok(Self::Script),
            other => Err(format!(
                "unsupported bundle format '{other}' (expected esm, cjs, iife, or script)"
            )),
        }
    }

    pub fn default_for(runtime: JsRuntime) -> Self {
        match runtime {
            JsRuntime::Hermes => Self::Script,
            JsRuntime::Web
            | JsRuntime::Workerd
            | JsRuntime::Node
            | JsRuntime::Bun
            | JsRuntime::Tsn => Self::Esm,
        }
    }
}

/// JSON request payload for `xtool_js_bundle`.
#[derive(Debug, Deserialize)]
pub struct JsBundleRequest {
    pub entry: String,
    #[serde(default)]
    pub cwd: Option<String>,
    #[serde(default)]
    pub output_path: Option<String>,
    #[serde(default)]
    pub sourcemap_path: Option<String>,
    #[serde(default)]
    pub runtime: Option<String>,
    #[serde(default)]
    pub profile: Option<String>,
    #[serde(default)]
    pub format: Option<String>,
    #[serde(default)]
    pub platform: Option<String>,
    #[serde(default)]
    pub minify: Option<bool>,
    #[serde(default)]
    pub sourcemap: Option<bool>,
    #[serde(default)]
    pub external: Option<Vec<String>>,
    #[serde(default)]
    pub define: Option<BTreeMap<String, String>>,
    #[serde(default)]
    pub conditions: Option<Vec<String>>,
    #[serde(default)]
    pub optimize_mbt_js: Option<bool>,
    #[serde(default)]
    pub passes: Option<JsPassOptions>,
    #[serde(default)]
    pub return_code: Option<bool>,
}

/// Result of `bundle_js`.
pub struct BundleOutput {
    pub code: String,
    pub map: Option<String>,
    pub extra_chunks: Vec<EmittedChunk>,
    pub stats: OptimizeStats,
    pub warnings: Vec<String>,
}

#[derive(Debug)]
struct MbtJsOptimizePlugin {
    passes: ResolvedPasses,
    stats: Arc<Mutex<OptimizeStats>>,
    safe_core_fields: Arc<Mutex<Vec<String>>>,
}

impl Plugin for MbtJsOptimizePlugin {
    fn name(&self) -> Cow<'static, str> {
        "mx:mbt-js-optimize".into()
    }

    fn register_hook_usage(&self) -> HookUsage {
        HookUsage::RenderChunk
    }

    async fn render_chunk(
        &self,
        _ctx: &PluginContext,
        args: &HookRenderChunkArgs<'_>,
    ) -> HookRenderChunkReturn {
        // Defer ESM lowering, minification, and post-minify BigInt LICM to the
        // dedicated post-bundle stage so oxc_minifier cannot inline hoisted constants.
        let mut pre_passes = self.passes.clone();
        pre_passes.bigint_const_hoist = false;
        pre_passes.lower_esm_script = false;
        pre_passes.minify = false;
        pre_passes.sourcemap = false;
        let out = optimize_source(&args.code, &args.chunk.filename, &pre_passes)
            .map_err(|err| anyhow::anyhow!(err))?;
        if let Ok(mut guard) = self.stats.lock() {
            guard.merge_from(&out.stats);
        }
        if let Ok(mut fields) = self.safe_core_fields.lock() {
            for f in out.safe_core_fields {
                if !fields.contains(&f) {
                    fields.push(f);
                }
            }
        }
        Ok(Some(HookRenderChunkOutput {
            code: out.code,
            map: HookTransformOutputMap::Null,
        }))
    }
}

fn default_platform_for(runtime: JsRuntime) -> Platform {
    match runtime {
        JsRuntime::Web => Platform::Browser,
        JsRuntime::Node | JsRuntime::Bun => Platform::Node,
        JsRuntime::Workerd | JsRuntime::Hermes | JsRuntime::Tsn => Platform::Neutral,
    }
}

fn default_conditions_for(runtime: JsRuntime, release: bool) -> Vec<String> {
    let mut conds: Vec<String> = match runtime {
        JsRuntime::Web => vec!["browser".into(), "module".into(), "import".into()],
        JsRuntime::Workerd => vec![
            "workerd".into(),
            "worker".into(),
            "browser".into(),
            "module".into(),
            "import".into(),
        ],
        JsRuntime::Node => vec!["node".into(), "module".into(), "import".into()],
        JsRuntime::Bun => vec!["bun".into(), "node".into(), "module".into(), "import".into()],
        JsRuntime::Hermes => vec!["hermes".into(), "browser".into(), "module".into()],
        JsRuntime::Tsn => vec!["tsn".into(), "module".into(), "import".into()],
    };
    conds.push(if release {
        "production".into()
    } else {
        "development".into()
    });
    conds
}

fn is_runtime_builtin(runtime: JsRuntime, id: &str) -> bool {
    match runtime {
        JsRuntime::Node => id.starts_with("node:"),
        JsRuntime::Bun => id == "bun" || id.starts_with("bun:") || id.starts_with("node:"),
        JsRuntime::Workerd => id.starts_with("cloudflare:") || id.starts_with("node:"),
        JsRuntime::Web | JsRuntime::Hermes | JsRuntime::Tsn => false,
    }
}

pub fn bundle_js(req: &JsBundleRequest) -> Result<BundleOutput, String> {
    if req.entry.trim().is_empty() {
        return Err("js bundle: entry must not be empty".to_owned());
    }
    let runtime = JsRuntime::parse(req.runtime.as_deref().unwrap_or("web"))?;
    let release = !matches!(
        req.profile.as_deref().map(|s| s.to_ascii_lowercase()).as_deref(),
        Some("debug" | "dev" | "development")
    );
    let format = match req.format.as_deref() {
        Some(f) if !f.trim().is_empty() => BundleFormat::parse(f)?,
        _ => BundleFormat::default_for(runtime),
    };
    let platform = match req.platform.as_deref() {
        Some(p) if !p.trim().is_empty() => match p.trim().to_ascii_lowercase().as_str() {
            "browser" | "web" => Platform::Browser,
            "node" => Platform::Node,
            "neutral" => Platform::Neutral,
            other => {
                return Err(format!(
                    "js bundle: unsupported platform '{other}' (expected browser, node, or neutral)"
                ))
            }
        },
        _ => default_platform_for(runtime),
    };

    let mut passes = ResolvedPasses::for_runtime(runtime, release, req.passes.as_ref());
    if let Some(m) = req.minify {
        passes.minify = m;
    }
    if let Some(sm) = req.sourcemap {
        passes.sourcemap = sm;
    }
    if format == BundleFormat::Script {
        passes.lower_esm_script = true;
    } else if req.format.is_some() {
        passes.lower_esm_script = false;
    }
    let run_mbt_opt = req.optimize_mbt_js.unwrap_or(true);

    let raw_entry = Path::new(&req.entry);
    let raw_cwd = req
        .cwd
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from);
    let proc_cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let abs_cwd = match &raw_cwd {
        Some(c) if c.is_absolute() => c.clone(),
        Some(c) => proc_cwd.join(c),
        None => proc_cwd.clone(),
    };
    let abs_entry = if raw_entry.is_absolute() {
        raw_entry.to_path_buf()
    } else if proc_cwd.join(raw_entry).exists() {
        proc_cwd.join(raw_entry)
    } else {
        abs_cwd.join(raw_entry)
    };
    let abs_entry = std::fs::canonicalize(&abs_entry).unwrap_or(abs_entry);
    let cwd = if raw_cwd.is_some() {
        std::fs::canonicalize(&abs_cwd).unwrap_or(abs_cwd)
    } else {
        abs_entry
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .map(Path::to_path_buf)
            .unwrap_or(abs_cwd)
    };
    let resolved_entry = abs_entry.to_string_lossy().into_owned();

    let conditions = req
        .conditions
        .clone()
        .unwrap_or_else(|| default_conditions_for(runtime, release));
    let resolve = ResolveOptions {
        condition_names: Some(conditions),
        ..Default::default()
    };

    let user_externals: Arc<Vec<String>> = Arc::new(req.external.clone().unwrap_or_default());
    let external = IsExternal::Fn(Some(Arc::new(move |id: &str, _importer: Option<&str>, _resolved: bool| {
        let matched = is_runtime_builtin(runtime, id)
            || user_externals.iter().any(|ext| {
                ext == id || (ext.ends_with('*') && id.starts_with(&ext[..ext.len() - 1]))
            });
        Box::pin(async move { Ok(matched) })
    })));

    let mut define: FxIndexMap<String, String> = FxIndexMap::default();
    define.insert(
        "process.env.NODE_ENV".to_owned(),
        if release {
            "\"production\"".to_owned()
        } else {
            "\"development\"".to_owned()
        },
    );
    if let Some(user_define) = &req.define {
        for (k, v) in user_define {
            define.insert(k.clone(), v.clone());
        }
    }

    let stats = Arc::new(Mutex::new(OptimizeStats::default()));
    let safe_core_fields = Arc::new(Mutex::new(Vec::<String>::new()));
    let mut plugins: Vec<SharedPluginable> = Vec::new();
    if run_mbt_opt {
        plugins.push(Plugin::new_shared(MbtJsOptimizePlugin {
            passes: passes.clone(),
            stats: Arc::clone(&stats),
            safe_core_fields: Arc::clone(&safe_core_fields),
        }));
    }

    let bundler_options = BundlerOptions {
        input: Some(vec![InputItem {
            import: resolved_entry,
            name: None,
        }]),
        cwd: Some(cwd),
        platform: Some(platform),
        format: Some(match format {
            BundleFormat::Esm | BundleFormat::Script => OutputFormat::Esm,
            BundleFormat::Cjs => OutputFormat::Cjs,
            BundleFormat::Iife => OutputFormat::Iife,
        }),
        preserve_entry_signatures: Some(match format {
            BundleFormat::Esm | BundleFormat::Cjs | BundleFormat::Script => {
                PreserveEntrySignatures::ExportsOnly
            }
            BundleFormat::Iife => PreserveEntrySignatures::False,
        }),
        external: Some(external),
        minify: Some(RawMinifyOptions::Bool(false)),
        code_splitting: Some(CodeSplittingMode::Bool(false)),
        sourcemap: if passes.sourcemap {
            Some(SourceMapType::Hidden)
        } else {
            None
        },
        define: (!define.is_empty()).then_some(define),
        resolve: Some(resolve),
        transform: Some(BundlerTransformOptions {
            target: Some(rolldown::Either::Left("es2022".to_owned())),
            typescript: Some(TypeScriptOptions {
                only_remove_type_imports: Some(true),
                ..Default::default()
            }),
            ..Default::default()
        }),
        ..Default::default()
    };

    let mut factory = BundleFactory::new(BundleFactoryOptions {
        bundler_options,
        plugins,
        session: None,
        disable_tracing_setup: true,
    })
    .map_err(|err| format!("js bundle: init failed: {err:?}"))?;

    let bundle = factory
        .create_bundle(BundleMode::FullBuild, None)
        .map_err(|err| format!("js bundle: create_bundle failed: {err:?}"))?;
    let output = tokio_runtime()?
        .block_on(async move { Box::pin(bundle.generate()).await })
        .map_err(|errors| {
            errors
                .iter()
                .map(|e| format!("js bundle: {e}"))
                .collect::<Vec<_>>()
                .join("\n")
        })?;

    // For Hermes/Script targets, unresolved imports are fatal (no runtime module loader).
    if format == BundleFormat::Script {
        let unresolved: Vec<String> = output
            .warnings
            .iter()
            .filter(|w| matches!(w.kind(), EventKind::UnresolvedImport))
            .map(|w| format!("js bundle: {w}"))
            .collect();
        if !unresolved.is_empty() {
            return Err(unresolved.join("\n"));
        }
    }

    let warnings: Vec<String> = output
        .warnings
        .iter()
        .map(|w| format!("{w}"))
        .collect();

    let chunk = output
        .assets
        .iter()
        .find_map(|asset| match asset {
            Output::Chunk(c) => Some(c),
            Output::Asset(_) => None,
        })
        .ok_or_else(|| "js bundle: rolldown emitted no JS chunk".to_owned())?;

    let mut final_stats = stats
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();
    if passes.lower_esm_script {
        final_stats.esm_lowered = true;
    }

    let mut final_code = chunk.code.clone();
    let mut final_map = chunk
        .map
        .as_ref()
        .map(rolldown_sourcemap::SourceMap::to_json_string);
    let mut extra_chunks: Vec<EmittedChunk> = Vec::new();

    // Zero-config code splitting:
    //  1. Web ESM: lazy routes (`__mx_lazy_import` / `__mx_lazy`) + auto app/vendor chunking.
    //  2. Node/Bun ESM: lazy routes only (when `__mx_lazy` markers are present).
    //  3. Hermes script/HBC: lazy route script chunks (`route-<slug>.<hash8>.jsbundle` -> `.hbc`)
    //     with `globalThis.__mx_core` + `globalThis.__mx_chunks` + `globalThis.__mx_load_chunk`.
    let collected_core_fields = safe_core_fields
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();
    let mut did_split = false;
    if runtime == JsRuntime::Web
        && format == BundleFormat::Esm
        && run_mbt_opt
        && passes.minify
        && !passes.lower_esm_script
    {
        let pre_split = if passes.mangle_internal_props {
            private_props::mangle_internal_and_core_props_global(
                &final_code,
                &chunk.filename,
                oxc_span::SourceType::mjs(),
                &collected_core_fields,
            )?
        } else {
            final_code.clone()
        };
        if let Some(split_res) = split::split_web_esm(
            &pre_split,
            &chunk.filename,
            passes.minify,
            passes.sourcemap,
        )? {
            final_code = split_res.entry_code;
            final_map = split_res.entry_map;
            extra_chunks = split_res.extra_chunks;
            final_stats.minified = passes.minify;
            did_split = true;
        }
    } else if matches!(runtime, JsRuntime::Node | JsRuntime::Bun)
        && format == BundleFormat::Esm
        && run_mbt_opt
        && !passes.lower_esm_script
        && (final_code.contains("__mx_lazy") || final_code.contains("__mx__lazy"))
    {
        let pre_split = if passes.minify && passes.mangle_internal_props {
            private_props::mangle_internal_and_core_props_global(
                &final_code,
                &chunk.filename,
                oxc_span::SourceType::mjs(),
                &collected_core_fields,
            )?
        } else {
            final_code.clone()
        };
        if let Some(split_res) = split::split_esm_lazy_only(
            &pre_split,
            &chunk.filename,
            passes.minify,
            passes.sourcemap,
        )? {
            final_code = split_res.entry_code;
            final_map = split_res.entry_map;
            extra_chunks = split_res.extra_chunks;
            final_stats.minified = passes.minify;
            did_split = true;
        }
    } else if runtime == JsRuntime::Hermes
        && passes.lower_esm_script
        && run_mbt_opt
        && (final_code.contains("__mx_lazy") || final_code.contains("__mx__lazy"))
    {
        let lowered_body = lower_esm::lower_body(&final_code)?;
        let pre_split = if passes.minify && passes.mangle_internal_props {
            private_props::mangle_internal_and_core_props_global(
                &lowered_body,
                &chunk.filename,
                oxc_span::SourceType::mjs(),
                &collected_core_fields,
            )?
        } else {
            lowered_body
        };
        if let Some(mut split_res) = split::split_hermes_lazy_routes(
            &pre_split,
            &chunk.filename,
            passes.minify,
            passes.sourcemap,
        )? {
            if passes.bigint_const_hoist {
                let hoist_only = ResolvedPasses {
                    blit_memmove: false,
                    blit_checked: false,
                    oob_hoist: false,
                    string_builder_concat: false,
                    bigint_dead_divzero: false,
                    bigint_wrap_fold: false,
                    icf_fold: false,
                    private_props: false,
                    ctor_to_factory: false,
                    const_pool_dedup: false,
                    inline_fns: false,
                    loop_canon: false,
                    bigint_num_loops: false,
                    alias_builtins: false,
                    bigint_const_hoist: true,
                    lower_esm_script: false,
                    minify: false,
                    mangle_internal_props: false,
                    extra_mangle_props: Vec::new(),
                    sourcemap: false,
                };
                let entry_hoist =
                    optimize_source(&split_res.entry_code, &chunk.filename, &hoist_only)?;
                split_res.entry_code = entry_hoist.code;
                final_stats.merge_from(&entry_hoist.stats);
                for c in &mut split_res.extra_chunks {
                    let ch_hoist = optimize_source(&c.code, &c.file_name, &hoist_only)?;
                    c.code = ch_hoist.code;
                    final_stats.merge_from(&ch_hoist.stats);
                }
            }
            final_code = split_res.entry_code;
            final_map = split_res.entry_map;
            extra_chunks = split_res.extra_chunks;
            final_stats.minified = passes.minify;
            final_stats.esm_lowered = true;
            did_split = true;
        }
    }

    // Lower ESM -> single-scope script for Hermes/Script when not already split into IIFE chunks
    if !did_split && passes.lower_esm_script {
        let (lowered_code, lowered_map) = lower_esm::lower(&final_code, &chunk.filename)?;
        final_code = lowered_code;
        if passes.sourcemap {
            final_map = Some(lowered_map.to_json_string());
        }
        final_stats.esm_lowered = true;
    }

    // Run Oxc minifier and post-minify BigInt LICM AFTER Rolldown + MBT-JS AST + LowerEsm
    // (when single-file output was kept).
    if !did_split && (passes.minify || passes.bigint_const_hoist) {
        let post_passes = ResolvedPasses {
            blit_memmove: false,
            blit_checked: false,
            oob_hoist: false,
            string_builder_concat: false,
            bigint_dead_divzero: false,
            bigint_wrap_fold: false,
            icf_fold: false,
            private_props: false,
            ctor_to_factory: false,
            const_pool_dedup: false,
            inline_fns: false,
            loop_canon: false,
            bigint_num_loops: false,
            alias_builtins: false,
            bigint_const_hoist: passes.bigint_const_hoist,
            lower_esm_script: false,
            minify: passes.minify,
            mangle_internal_props: passes.mangle_internal_props,
            extra_mangle_props: collected_core_fields,
            sourcemap: passes.sourcemap,
        };
        let post_out = optimize_source(&final_code, &chunk.filename, &post_passes)?;
        final_code = post_out.code;
        final_stats.merge_from(&post_out.stats);
        if post_out.map.is_some() {
            final_map = post_out.map;
        }
    }

    Ok(BundleOutput {
        code: final_code,
        map: final_map,
        extra_chunks,
        stats: final_stats,
        warnings,
    })
}
