//! Single-module TS/TSX -> JS compiler pipeline (pure in-memory, `wasm32`-clean).

use std::path::Path;

use oxc_allocator::Allocator;
use oxc_codegen::Codegen;
use oxc_parser::Parser;
use oxc_semantic::SemanticBuilder;
use oxc_span::SourceType;
use oxc_transformer::{JsxOptions, JsxRuntime, TransformOptions, Transformer, TypeScriptOptions};

#[derive(Clone, Debug)]
pub struct ModuleCompileOptions {
    pub jsx_mode: String,
    pub jsx_module: String,
    pub jsx_generate: String,
    pub ext_syntax: bool,
}

#[cfg(feature = "ts-solid")]
const SOLID_BUILT_INS: [&str; 10] = [
    "For",
    "Show",
    "Switch",
    "Match",
    "Suspense",
    "SuspenseList",
    "Portal",
    "Index",
    "Dynamic",
    "ErrorBoundary",
];

#[cfg(feature = "ts-ext")]
fn may_need_ext_syntax(code: &str) -> bool {
    code.contains("use tsover")
        || code.contains("use gpu")
        || code.contains("tgpu")
        || code.contains("typegpu")
}

/// Compiles a single TS/TSX/JS/JSX source string into standard ESM JavaScript.
pub fn compile_single_module(
    path: &str,
    source: &str,
    opts: &ModuleCompileOptions,
) -> Result<String, String> {
    #[cfg(feature = "ts-ext")]
    let owned_source: String;
    let effective_source: &str = {
        #[cfg(feature = "ts-ext")]
        {
            if opts.ext_syntax && may_need_ext_syntax(source) {
                let transformed = ts_ext_typegpu::TypegpuSession::build()
                    .early_pruning(true)
                    .transform(path, source);
                if !transformed.diagnostics.is_empty() {
                    let msg = transformed
                        .diagnostics
                        .iter()
                        .map(|d| format!("ts-ext: {path}:{}: {}", d.start, d.message))
                        .collect::<Vec<_>>()
                        .join("\n");
                    return Err(msg);
                }
                owned_source = transformed.code;
                &owned_source
            } else {
                source
            }
        }
        #[cfg(not(feature = "ts-ext"))]
        {
            let _ = opts.ext_syntax;
            source
        }
    };

    let source_type = SourceType::from_path(path)
        .unwrap_or_else(|_| SourceType::tsx())
        .with_module(true);
    let allocator = Allocator::default();
    let parsed = Parser::new(&allocator, effective_source, source_type).parse();
    if parsed.diagnostics.has_errors() {
        let msg = parsed
            .diagnostics
            .iter()
            .map(|e| format!("{path}: {e}"))
            .collect::<Vec<_>>()
            .join("\n");
        return Err(msg);
    }

    let mut program = parsed.program;

    // Solid JSX lowering directly on the Oxc AST before TS type stripping.
    let jsx_mode = opts.jsx_mode.trim().to_ascii_lowercase();
    let use_solid = jsx_mode == "solid" || (jsx_mode.is_empty() && source_type.is_jsx());
    #[cfg(feature = "ts-solid")]
    if use_solid && source_type.is_jsx() {
        let generate = match opts.jsx_generate.trim().to_ascii_lowercase().as_str() {
            "universal" => solid_jsx::Generate::Universal,
            "ssr" => solid_jsx::Generate::Ssr,
            _ => solid_jsx::Generate::Dom,
        };
        let module_name = if !opts.jsx_module.trim().is_empty() {
            opts.jsx_module.trim().to_owned()
        } else if generate == solid_jsx::Generate::Universal {
            "holt/renderer".to_owned()
        } else {
            "solid-js/web".to_owned()
        };
        let solid_opts = solid_jsx::CompileOptions {
            module_name,
            generate,
            runtime: solid_jsx::Runtime::Solid1,
            static_marker: "@once".to_owned(),
            context_to_custom_elements: true,
            wrap_conditionals: true,
            built_ins: SOLID_BUILT_INS.iter().map(|s| (*s).to_owned()).collect(),
            ..solid_jsx::CompileOptions::default()
        };
        solid_jsx::lower_program(&allocator, &mut program, effective_source, &solid_opts)
            .map_err(|err| format!("jsx: {path}: solid: {err}"))?;
    }

    // TypeScript type stripping + optional React JSX transform.
    let semantic = SemanticBuilder::new().build(&program);
    let scoping = semantic.semantic.into_scoping();
    let mut tx_opts = TransformOptions::default();
    tx_opts.typescript = TypeScriptOptions {
        only_remove_type_imports: true,
        ..TypeScriptOptions::default()
    };
    tx_opts.jsx = match jsx_mode.as_str() {
        "react-jsx" | "automatic" => JsxOptions {
            jsx_plugin: true,
            runtime: JsxRuntime::Automatic,
            ..JsxOptions::default()
        },
        "react" | "classic" => JsxOptions {
            jsx_plugin: true,
            runtime: JsxRuntime::Classic,
            ..JsxOptions::default()
        },
        _ => JsxOptions {
            jsx_plugin: false,
            ..JsxOptions::default()
        },
    };
    let _ = use_solid;

    let tx_ret = Transformer::new(&allocator, Path::new(path), &tx_opts)
        .build_with_scoping(scoping, &mut program);
    if tx_ret.diagnostics.has_errors() {
        let msg = tx_ret
            .diagnostics
            .iter()
            .map(|e| format!("{path}: {e}"))
            .collect::<Vec<_>>()
            .join("\n");
        return Err(msg);
    }

    let printed = Codegen::new().build(&program);
    Ok(printed.code)
}
