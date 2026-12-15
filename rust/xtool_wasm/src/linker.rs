//! Lightweight in-memory ES module graph linker for browser Playground bundles.
//!
//! Walks imports from `entry` across the virtual `files` map, compiles each
//! reachable module through [`crate::compiler::compile_single_module`], and links
//! local virtual modules into a single runnable ESM or IIFE bundle with all
//! external imports cleanly hoisted to the top.

use std::collections::{BTreeMap, BTreeSet};

use oxc_allocator::Allocator;
use oxc_ast::ast::{
    BindingPattern, Declaration, ExportDefaultDeclarationKind, ImportDeclarationSpecifier,
    ModuleExportName, Statement,
};
use oxc_parser::Parser;
use oxc_span::{GetSpan, SourceType};

use crate::compiler::{compile_single_module, ModuleCompileOptions};
use crate::PlaygroundCompileRequest;

pub struct LinkedPlayground {
    pub code: String,
    pub modules: BTreeMap<String, String>,
    pub externals: Vec<String>,
    pub exports: Vec<String>,
    pub warnings: Vec<String>,
}

fn normalize_path(path: &str) -> String {
    let slash = path.replace('\\', "/");
    let mut parts: Vec<&str> = Vec::new();
    for seg in slash.split('/') {
        match seg {
            "" | "." => {}
            ".." => {
                parts.pop();
            }
            s => parts.push(s),
        }
    }
    format!("/{}", parts.join("/"))
}

fn parent_dir(path: &str) -> String {
    match path.rfind('/') {
        Some(0) | None => "/".to_owned(),
        Some(idx) => path[..idx].to_owned(),
    }
}

fn probe_virtual_file(files: &BTreeMap<String, String>, candidate: &str) -> Option<String> {
    let norm = normalize_path(candidate);
    if files.contains_key(&norm) {
        return Some(norm);
    }
    for ext in [".tsx", ".ts", ".jsx", ".js", ".mjs"] {
        let with_ext = format!("{norm}{ext}");
        if files.contains_key(&with_ext) {
            return Some(with_ext);
        }
    }
    for index in [
        "/index.tsx",
        "/index.ts",
        "/index.jsx",
        "/index.js",
        "/index.mjs",
    ] {
        let with_idx = format!("{norm}{index}");
        if files.contains_key(&with_idx) {
            return Some(with_idx);
        }
    }
    None
}

enum ResolvedImport {
    Local(String),
    External(String),
}

fn resolve_specifier(
    importer: &str,
    specifier: &str,
    files: &BTreeMap<String, String>,
    alias: &BTreeMap<String, String>,
) -> ResolvedImport {
    let mapped = alias
        .get(specifier)
        .or_else(|| {
            specifier
                .strip_prefix("node:")
                .and_then(|bare| alias.get(bare))
        })
        .map(String::as_str)
        .unwrap_or(specifier);

    if mapped.starts_with("./") || mapped.starts_with("../") {
        let joined = format!("{}/{}", parent_dir(importer), mapped);
        if let Some(found) = probe_virtual_file(files, &joined) {
            return ResolvedImport::Local(found);
        }
    } else if mapped.starts_with('/') {
        if let Some(found) = probe_virtual_file(files, mapped) {
            return ResolvedImport::Local(found);
        }
    }
    ResolvedImport::External(mapped.to_owned())
}

fn export_name(name: &ModuleExportName<'_>) -> String {
    match name {
        ModuleExportName::IdentifierName(id) => id.name.to_string(),
        ModuleExportName::IdentifierReference(id) => id.name.to_string(),
        ModuleExportName::StringLiteral(s) => s.value.as_str().unwrap_or("").to_owned(),
    }
}

fn collect_binding_names(pat: &BindingPattern<'_>, out: &mut Vec<String>) {
    match pat {
        BindingPattern::BindingIdentifier(id) => out.push(id.name.to_string()),
        BindingPattern::ObjectPattern(obj) => {
            for prop in &obj.properties {
                collect_binding_names(&prop.value, out);
            }
            if let Some(rest) = &obj.rest {
                collect_binding_names(&rest.argument, out);
            }
        }
        BindingPattern::ArrayPattern(arr) => {
            for el in &arr.elements {
                if let Some(binding) = el.as_binding_pattern() {
                    collect_binding_names(binding, out);
                }
            }
            if let Some(rest) = &arr.rest {
                collect_binding_names(&rest.argument, out);
            }
        }
        BindingPattern::AssignmentPattern(assign) => collect_binding_names(&assign.left, out),
    }
}

struct LoweredModule {
    factory_body: String,
    local_deps: Vec<String>,
    external_deps: Vec<String>,
    exports: Vec<String>,
    has_default: bool,
}

/// Lowers one compiled ESM JS module into a factory function body taking
/// `(__mx_req, __mx_exp)` while recording local vs external dependencies and exports.
fn lower_esm_to_factory(
    path: &str,
    js_code: &str,
    files: &BTreeMap<String, String>,
    alias: &BTreeMap<String, String>,
) -> Result<LoweredModule, String> {
    let allocator = Allocator::default();
    let parsed = Parser::new(&allocator, js_code, SourceType::mjs()).parse();
    if parsed.diagnostics.has_errors() {
        let msg = parsed
            .diagnostics
            .iter()
            .map(|e| format!("{path}: {e}"))
            .collect::<Vec<_>>()
            .join("\n");
        return Err(msg);
    }

    let mut local_deps = Vec::new();
    let mut external_deps = Vec::new();
    let mut exports = Vec::new();
    let mut has_default = false;
    let mut edits: Vec<(usize, usize, String)> = Vec::new();
    let mut deferred_exports: Vec<String> = Vec::new();

    let mut resolve_ref = |spec: &str| -> String {
        match resolve_specifier(path, spec, files, alias) {
            ResolvedImport::Local(id) => {
                if !local_deps.contains(&id) {
                    local_deps.push(id.clone());
                }
                format!("__mx_req({id:?})")
            }
            ResolvedImport::External(ext) => {
                if !external_deps.contains(&ext) {
                    external_deps.push(ext.clone());
                }
                format!("__mx_ext[{ext:?}]")
            }
        }
    };

    for (stmt_idx, stmt) in parsed.program.body.iter().enumerate() {
        match stmt {
            Statement::ImportDeclaration(imp) => {
                let spec = imp.source.value.as_str().unwrap_or("");
                let mod_expr = resolve_ref(spec);
                let span = imp.span;
                let mut replacement = String::new();
                if let Some(specifiers) = &imp.specifiers {
                    if !specifiers.is_empty() {
                        let tmp = format!("__mx_i{stmt_idx}");
                        replacement.push_str(&format!("const {tmp} = {mod_expr};\n"));
                        for s in specifiers {
                            match s {
                                ImportDeclarationSpecifier::ImportDefaultSpecifier(d) => {
                                    let local = d.local.name.as_str();
                                    replacement.push_str(&format!(
                                        "const {local} = (\"default\" in {tmp}) ? {tmp}.default : {tmp};\n"
                                    ));
                                }
                                ImportDeclarationSpecifier::ImportNamespaceSpecifier(ns) => {
                                    let local = ns.local.name.as_str();
                                    replacement.push_str(&format!("const {local} = {tmp};\n"));
                                }
                                ImportDeclarationSpecifier::ImportSpecifier(named) => {
                                    let imported = export_name(&named.imported);
                                    let local = named.local.name.as_str();
                                    replacement.push_str(&format!(
                                        "const {local} = {tmp}[{imported:?}];\n"
                                    ));
                                }
                            }
                        }
                    } else {
                        replacement.push_str(&format!("{mod_expr};\n"));
                    }
                } else {
                    replacement.push_str(&format!("{mod_expr};\n"));
                }
                edits.push((span.start as usize, span.end as usize, replacement));
            }
            Statement::ExportDefaultDeclaration(exp) => {
                has_default = true;
                let span = exp.span;
                let decl_span = exp.declaration.span();
                let decl_src = &js_code[decl_span.start as usize..decl_span.end as usize];
                let replacement = match &exp.declaration {
                    ExportDefaultDeclarationKind::FunctionDeclaration(f) => {
                        if let Some(id) = &f.id {
                            let name = id.name.as_str();
                            format!("{decl_src}\n__mx_exp.default = {name};")
                        } else {
                            format!("__mx_exp.default = ({decl_src});")
                        }
                    }
                    ExportDefaultDeclarationKind::ClassDeclaration(c) => {
                        if let Some(id) = &c.id {
                            let name = id.name.as_str();
                            format!("{decl_src}\n__mx_exp.default = {name};")
                        } else {
                            format!("__mx_exp.default = ({decl_src});")
                        }
                    }
                    _ => format!("__mx_exp.default = ({});", decl_src.trim_end_matches(';')),
                };
                edits.push((span.start as usize, span.end as usize, replacement));
            }
            Statement::ExportDeclaration(exp) => {
                let span = exp.span;
                let decl = &exp.declaration;
                let decl_span = decl.span();
                let decl_src = &js_code[decl_span.start as usize..decl_span.end as usize];
                let mut names = Vec::new();
                match decl {
                    Declaration::VariableDeclaration(v) => {
                        for d in &v.declarations {
                            collect_binding_names(&d.id, &mut names);
                        }
                    }
                    Declaration::FunctionDeclaration(f) => {
                        if let Some(id) = &f.id {
                            names.push(id.name.to_string());
                        }
                    }
                    Declaration::ClassDeclaration(c) => {
                        if let Some(id) = &c.id {
                            names.push(id.name.to_string());
                        }
                    }
                    _ => {}
                }
                let mut replacement = decl_src.to_owned();
                for name in names {
                    if !exports.contains(&name) {
                        exports.push(name.clone());
                    }
                    replacement.push_str(&format!("\n__mx_exp[{name:?}] = {name};"));
                }
                edits.push((span.start as usize, span.end as usize, replacement));
            }
            Statement::ExportNamedDeclaration(exp) => {
                let span = exp.span;
                for s in &exp.specifiers {
                    let local = export_name(&s.local);
                    let exported = export_name(&s.exported);
                    if exported == "default" {
                        has_default = true;
                    } else if !exports.contains(&exported) {
                        exports.push(exported.clone());
                    }
                    deferred_exports.push(format!("__mx_exp[{exported:?}] = {local};"));
                }
                edits.push((span.start as usize, span.end as usize, String::new()));
            }
            Statement::ExportFromDeclaration(exp) => {
                let spec = exp.source.value.as_str().unwrap_or("");
                let mod_expr = resolve_ref(spec);
                let tmp = format!("__mx_ef{stmt_idx}");
                let mut replacement = format!("const {tmp} = {mod_expr};\n");
                for s in &exp.specifiers {
                    let local = export_name(&s.local);
                    let exported = export_name(&s.exported);
                    if exported == "default" {
                        has_default = true;
                    } else if !exports.contains(&exported) {
                        exports.push(exported.clone());
                    }
                    replacement.push_str(&format!("__mx_exp[{exported:?}] = {tmp}[{local:?}];\n"));
                }
                edits.push((exp.span.start as usize, exp.span.end as usize, replacement));
            }
            Statement::ExportAllDeclaration(exp) => {
                let spec = exp.source.value.as_str().unwrap_or("");
                let mod_expr = resolve_ref(spec);
                let replacement = if let Some(exported) = &exp.exported {
                    let name = export_name(exported);
                    if !exports.contains(&name) {
                        exports.push(name.clone());
                    }
                    format!("__mx_exp[{name:?}] = {mod_expr};")
                } else {
                    format!("Object.assign(__mx_exp, {mod_expr});")
                };
                edits.push((exp.span.start as usize, exp.span.end as usize, replacement));
            }
            _ => {}
        }
    }

    edits.sort_by(|a, b| b.0.cmp(&a.0));
    let mut body = js_code.to_owned();
    for (start, end, repl) in edits {
        body.replace_range(start..end, &repl);
    }
    if !deferred_exports.is_empty() {
        body.push('\n');
        body.push_str(&deferred_exports.join("\n"));
    }

    Ok(LoweredModule {
        factory_body: body,
        local_deps,
        external_deps,
        exports,
        has_default,
    })
}

pub fn compile_and_link(req: &PlaygroundCompileRequest) -> Result<LinkedPlayground, String> {
    if req.entry.trim().is_empty() {
        return Err("entry must not be empty".to_owned());
    }
    let normalized_files: BTreeMap<String, String> = req
        .files
        .iter()
        .map(|(k, v)| (normalize_path(k), v.clone()))
        .collect();
    let entry_id = probe_virtual_file(&normalized_files, &req.entry)
        .ok_or_else(|| format!("entry '{}' not found in virtual files", req.entry))?;

    let opts = ModuleCompileOptions {
        jsx_mode: req.jsx.clone().unwrap_or_default(),
        jsx_module: req.jsx_module.clone().unwrap_or_default(),
        jsx_generate: req.jsx_generate.clone().unwrap_or_else(|| "dom".to_owned()),
        ext_syntax: req.ext_syntax.unwrap_or(true),
    };

    let mut queue = vec![entry_id.clone()];
    let mut visited = BTreeSet::new();
    let mut compiled_modules: BTreeMap<String, String> = BTreeMap::new();
    let mut lowered_modules: Vec<(String, LoweredModule)> = Vec::new();
    let mut all_externals = BTreeSet::new();

    while let Some(mod_id) = queue.pop() {
        if !visited.insert(mod_id.clone()) {
            continue;
        }
        let source = normalized_files
            .get(&mod_id)
            .ok_or_else(|| format!("virtual file '{mod_id}' not found"))?;
        let compiled_js = compile_single_module(&mod_id, source, &opts)?;
        let lowered = lower_esm_to_factory(&mod_id, &compiled_js, &normalized_files, &req.alias)?;
        for dep in &lowered.local_deps {
            if !visited.contains(dep) {
                queue.push(dep.clone());
            }
        }
        for ext in &lowered.external_deps {
            all_externals.insert(ext.clone());
        }
        compiled_modules.insert(mod_id.clone(), compiled_js);
        lowered_modules.push((mod_id, lowered));
    }

    let externals: Vec<String> = all_externals.into_iter().collect();
    let entry_meta = lowered_modules
        .iter()
        .find(|(id, _)| id == &entry_id)
        .map(|(_, m)| (m.exports.clone(), m.has_default))
        .unwrap_or_default();

    let format = req
        .format
        .as_deref()
        .unwrap_or("esm")
        .trim()
        .to_ascii_lowercase();
    let is_iife = format == "iife";

    let mut out = String::new();
    if is_iife {
        let global_name = req
            .global_name
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or("__mx_playground");
        out.push_str(&format!(
            "globalThis[{global_name:?}] = (function(__mx_ext) {{\n"
        ));
    } else {
        for (idx, ext) in externals.iter().enumerate() {
            out.push_str(&format!("import * as __mx_e{idx} from {ext:?};\n"));
        }
        out.push_str("const __mx_ext = {");
        for (idx, ext) in externals.iter().enumerate() {
            if idx > 0 {
                out.push_str(", ");
            }
            out.push_str(&format!("{ext:?}: __mx_e{idx}"));
        }
        out.push_str("};\n");
    }

    out.push_str("const __mx_mods = {\n");
    for (id, lowered) in &lowered_modules {
        out.push_str(&format!(
            "  {id:?}(__mx_req, __mx_exp) {{\n{}\n  }},\n",
            lowered.factory_body
        ));
    }
    out.push_str("};\n");
    out.push_str(
        "const __mx_cache = Object.create(null);\n\
         function __mx_req(id) {\n\
           if (__mx_cache[id]) return __mx_cache[id];\n\
           const exp = {};\n\
           __mx_cache[id] = exp;\n\
           const fn = __mx_mods[id];\n\
           if (!fn) throw new Error(\"mx playground: missing module \" + id);\n\
           fn(__mx_req, exp);\n\
           return exp;\n\
         }\n",
    );
    out.push_str(&format!("const __mx_entry = __mx_req({entry_id:?});\n"));

    if is_iife {
        out.push_str("return __mx_entry;\n})(globalThis.__mx_externals || {});\n");
    } else {
        for name in &entry_meta.0 {
            out.push_str(&format!("export const {name} = __mx_entry[{name:?}];\n"));
        }
        if entry_meta.1 {
            out.push_str("export default __mx_entry.default;\n");
        }
    }

    let mut exports = entry_meta.0;
    if entry_meta.1 {
        exports.push("default".to_owned());
    }

    Ok(LinkedPlayground {
        code: out,
        modules: compiled_modules,
        externals,
        exports,
        warnings: Vec::new(),
    })
}
