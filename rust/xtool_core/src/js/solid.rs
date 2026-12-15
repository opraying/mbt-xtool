//! Solid JSX lowering (`solid-jsx` over Oxc 0.162 AST) as a Rolldown `transform_ast` plugin.
//!
//! Supports both `"universal"` (Holt / native custom renderer) and `"dom"` (Web DOM)
//! code generation modes, editing Rolldown's parsed Oxc AST in-place before TypeScript
//! type stripping so source maps remain anchored to author `.tsx` spans.

use std::borrow::Cow;

use rolldown_plugin::{
    HookTransformAstArgs, HookTransformAstReturn, HookUsage, Plugin, PluginContext,
};

pub const DEFAULT_UNIVERSAL_MODULE: &str = "holt/renderer";
pub const DEFAULT_DOM_MODULE: &str = "solid-js/web";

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

pub fn solid_compile_options(module_name: &str, generate_mode: &str) -> solid_jsx::CompileOptions {
    let generate = match generate_mode.trim().to_ascii_lowercase().as_str() {
        "dom" | "web" => solid_jsx::Generate::Dom,
        "ssr" => solid_jsx::Generate::Ssr,
        _ => solid_jsx::Generate::Universal,
    };
    let resolved_module = if !module_name.trim().is_empty() {
        module_name.trim().to_owned()
    } else if generate == solid_jsx::Generate::Dom {
        DEFAULT_DOM_MODULE.to_owned()
    } else {
        DEFAULT_UNIVERSAL_MODULE.to_owned()
    };
    solid_jsx::CompileOptions {
        module_name: resolved_module,
        generate,
        runtime: solid_jsx::Runtime::Solid1,
        static_marker: "@once".to_owned(),
        context_to_custom_elements: true,
        wrap_conditionals: true,
        built_ins: SOLID_BUILT_INS.iter().map(|s| (*s).to_owned()).collect(),
        ..solid_jsx::CompileOptions::default()
    }
}

pub struct SolidJsxPlugin {
    options: solid_jsx::CompileOptions,
}

impl SolidJsxPlugin {
    pub fn new(module_name: &str, generate_mode: &str) -> Self {
        Self {
            options: solid_compile_options(module_name, generate_mode),
        }
    }
}

impl std::fmt::Debug for SolidJsxPlugin {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("SolidJsxPlugin")
    }
}

impl Plugin for SolidJsxPlugin {
    fn name(&self) -> Cow<'static, str> {
        "mx:solid-jsx".into()
    }

    fn register_hook_usage(&self) -> HookUsage {
        HookUsage::TransformAst
    }

    async fn transform_ast(
        &self,
        _ctx: &PluginContext,
        mut args: HookTransformAstArgs<'_>,
    ) -> HookTransformAstReturn {
        if !args.ast.source_type.is_jsx() || args.id.contains("/node_modules/") {
            return Ok(args.ast);
        }
        let id = args.id;
        // SAFETY: `solid_jsx::lower_program` allocates all new AST nodes from
        // `fields.allocator`, keeping every arena-backed field inside the program's
        // owned arena.
        unsafe { args.ast.program_cell_mut() }
            .with_mut(|fields| {
                solid_jsx::lower_program(
                    fields.allocator,
                    fields.program,
                    fields.source,
                    &self.options,
                )
            })
            .map_err(|err| anyhow::anyhow!("jsx: {id}: solid: {err}"))?;
        Ok(args.ast)
    }
}
