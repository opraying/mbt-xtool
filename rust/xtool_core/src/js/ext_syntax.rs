//! Isolated `tsover` + `TypeGPU` TS -> TS syntax extension pass.
//!
//! Currently backed by the minimal vendored `ts_ext_typegpu` (+ `ts_ext_transform`)
//! crates without `.sts`/`.stsx` sweetener or the TypeScript checker. All callers
//! interact only through [`transform_ext_syntax`] and [`ExtSyntaxPlugin`] so the
//! underlying implementation can later be swapped for smaller standalone Oxc
//! plugins in a single file.

use std::borrow::Cow;
use std::sync::{Arc, Mutex};

use rolldown_common::ModuleType;
use rolldown_plugin::{
    HookTransformArgs, HookTransformOutput, HookTransformOutputMap, HookTransformReturn,
    HookUsage, Plugin, SharedTransformPluginContext,
};

/// Collected plugin diagnostics across a single bundle invocation.
#[derive(Default, Debug)]
pub struct PluginMessages {
    pub errors: Vec<String>,
    pub warnings: Vec<String>,
}

pub type PluginDiagnostics = Arc<Mutex<PluginMessages>>;

/// Pure TS -> TS transformation result (shared by Rolldown plugin & Wasm playground).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ExtSyntaxOutput {
    pub code: String,
    pub changed: bool,
    pub diagnostics: Vec<String>,
}

fn strip_query(id: &str) -> &str {
    id.split(['?', '#']).next().unwrap_or(id)
}

fn is_project_file(path: &str) -> bool {
    !path.starts_with('\0') && !path.contains("/node_modules/") && !path.ends_with(".d.ts")
}

/// Fast text gate avoiding AST parses for modules without `tsover` or `TypeGPU`.
pub fn may_need_ext_syntax(code: &str) -> bool {
    code.contains("use tsover")
        || code.contains("use gpu")
        || code.contains("tgpu")
        || code.contains("typegpu")
}

/// Runs `tsover` operator overloading + `TypeGPU` (`"use gpu"`) lowering in build mode.
#[cfg(feature = "ts-ext")]
pub fn transform_ext_syntax(path: &str, code: &str) -> ExtSyntaxOutput {
    if !may_need_ext_syntax(code) {
        return ExtSyntaxOutput {
            code: code.to_owned(),
            changed: false,
            diagnostics: Vec::new(),
        };
    }
    let transformed = ts_ext_typegpu::TypegpuSession::build()
        .early_pruning(true)
        .transform(path, code);
    let diagnostics = transformed
        .diagnostics
        .into_iter()
        .map(|d| format!("ts-ext: {path}:{}: {}", d.start, d.message))
        .collect();
    ExtSyntaxOutput {
        code: transformed.code,
        changed: transformed.changed,
        diagnostics,
    }
}

#[cfg(not(feature = "ts-ext"))]
pub fn transform_ext_syntax(_path: &str, code: &str) -> ExtSyntaxOutput {
    ExtSyntaxOutput {
        code: code.to_owned(),
        changed: false,
        diagnostics: Vec::new(),
    }
}

pub struct ExtSyntaxPlugin {
    pub diagnostics: PluginDiagnostics,
}

impl std::fmt::Debug for ExtSyntaxPlugin {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("ExtSyntaxPlugin")
    }
}

impl Plugin for ExtSyntaxPlugin {
    fn name(&self) -> Cow<'static, str> {
        "mx:ts-ext".into()
    }

    fn register_hook_usage(&self) -> HookUsage {
        HookUsage::Transform
    }

    async fn transform(
        &self,
        _ctx: SharedTransformPluginContext,
        args: &HookTransformArgs<'_>,
    ) -> HookTransformReturn {
        let norm_path = strip_query(args.id).replace('\\', "/");
        let path = norm_path.as_str();
        if !is_project_file(path)
            || !matches!(
                args.module_type,
                ModuleType::Ts | ModuleType::Tsx | ModuleType::Js | ModuleType::Jsx
            )
            || !may_need_ext_syntax(args.code)
        {
            return Ok(None);
        }
        let out = transform_ext_syntax(path, args.code);
        if !out.diagnostics.is_empty() {
            if let Ok(mut msgs) = self.diagnostics.lock() {
                msgs.errors.extend(out.diagnostics.iter().cloned());
            }
            anyhow::bail!("{}", out.diagnostics.join("\n"));
        }
        if !out.changed {
            return Ok(None);
        }
        Ok(Some(HookTransformOutput {
            code: Some(out.code),
            map: HookTransformOutputMap::Omitted,
            side_effects: None,
            module_type: None,
            ..Default::default()
        }))
    }
}
