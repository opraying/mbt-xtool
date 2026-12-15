//! Whole-program provably-private MoonBit struct property mangling.
//!
//! MoonBit compiles struct fields directly to JS object properties (`this.grow_at = ...`,
//! `this.hydrated_queries = ...`). Standard minifiers cannot mangle arbitrary JS
//! properties without breaking DOM/Web/Node/Cloudflare Worker APIs.
//!
//! This pass discovers `snake_case` struct fields defined via `this.<field> = ...`
//! inside `_M0*` MoonBit constructors and proves they never cross any JS FFI or
//! dynamic boundary:
//! - Rejects any field appearing in a string literal or template quasi.
//! - Rejects any field accessed outside a pure `_M0*` `FunctionDeclaration`
//!   (including `var _M0... = (...) => ...` `extern "js"` bindings and user JS).
//! - Rejects any field accessed inside a `_M0*` function that touches external
//!   JS/Web/CF globals (`globalThis`, `window`, `document`, `Object`, `JSON`, etc.).
//! - Assigns frequency-ranked short `$a`..`$Z` / `$aa`..`$zz` names guaranteed not
//!   to collide with any existing property name in the file.

use std::collections::{HashMap, HashSet};

use oxc_allocator::Allocator;
use oxc_ast::ast::{
    AssignmentExpression, AssignmentOperator, AssignmentTarget, Expression, Function,
    IdentifierReference, ObjectProperty, Program, PropertyKey, Statement, StaticMemberExpression,
    StringLiteral, TemplateLiteral,
};
use oxc_ast_visit::{walk, Visit};
use oxc_parser::Parser;
use oxc_span::SourceType;

use super::lower_esm::Edit;
use super::optimize::apply_edits;

const FFI_GLOBALS: &[&str] = &[
    "globalThis",
    "window",
    "self",
    "document",
    "navigator",
    "location",
    "history",
    "localStorage",
    "sessionStorage",
    "crypto",
    "fetch",
    "Request",
    "Response",
    "Headers",
    "URL",
    "URLSearchParams",
    "WebSocket",
    "EventSource",
    "Promise",
    "Object",
    "JSON",
    "Reflect",
    "Proxy",
    "Intl",
    "process",
    "Buffer",
    "Bun",
    "Deno",
    "AbortController",
    "AbortSignal",
    "ReadableStream",
    "WritableStream",
    "TransformStream",
    "TextEncoder",
    "TextDecoder",
    "HTMLCanvasElement",
    "CanvasRenderingContext2D",
    "MutationObserver",
    "ResizeObserver",
    "IntersectionObserver",
    "CustomEvent",
    "HTMLElement",
    "Element",
    "Node",
    "CSSStyleSheet",
];

fn is_candidate_snake_case(name: &str) -> bool {
    // Require `snake_case` containing `_`, not starting with `_` (excludes `_0`, `__proto__`, `__mbt_*`),
    // length >= 4 (so renaming to 2–3 chars is actually a win).
    if name.len() < 4 || name.starts_with('_') || !name.contains('_') {
        return false;
    }
    name.bytes()
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
}

fn collect_template_snake_tokens(raw: &str, out: &mut HashSet<String>) {
    let bytes = raw.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i].is_ascii_lowercase() {
            let start = i;
            while i < bytes.len()
                && (bytes[i].is_ascii_lowercase() || bytes[i].is_ascii_digit() || bytes[i] == b'_')
            {
                i += 1;
            }
            let tok = &raw[start..i];
            if is_candidate_snake_case(tok) {
                out.insert(tok.to_owned());
            }
        } else {
            i += 1;
        }
    }
}

struct FnProbe {
    touches_ffi_global: bool,
    this_assigned_snakes: Vec<String>,
    all_prop_names: Vec<String>,
    snake_prop_uses: Vec<String>,
    string_taints: Vec<String>,
    nested_fn_depth: usize,
}

impl<'a> Visit<'a> for FnProbe {
    fn visit_function(&mut self, func: &Function<'a>, flags: oxc_semantic::ScopeFlags) {
        self.nested_fn_depth += 1;
        walk::walk_function(self, func, flags);
        self.nested_fn_depth -= 1;
    }

    fn visit_arrow_function_expression(&mut self, arrow: &oxc_ast::ast::ArrowFunctionExpression<'a>) {
        self.nested_fn_depth += 1;
        walk::walk_arrow_function_expression(self, arrow);
        self.nested_fn_depth -= 1;
    }

    fn visit_identifier_reference(&mut self, id: &IdentifierReference<'a>) {
        if FFI_GLOBALS.contains(&id.name.as_str()) {
            self.touches_ffi_global = true;
        }
    }

    fn visit_assignment_expression(&mut self, assign: &AssignmentExpression<'a>) {
        if self.nested_fn_depth == 1 && assign.operator == AssignmentOperator::Assign {
            if let AssignmentTarget::StaticMemberExpression(mem) = &assign.left {
                if matches!(mem.object.without_parentheses(), Expression::ThisExpression(_)) {
                    let pname = mem.property.name.as_str();
                    if is_candidate_snake_case(pname) {
                        self.this_assigned_snakes.push(pname.to_owned());
                    }
                }
            }
        }
        walk::walk_assignment_expression(self, assign);
    }

    fn visit_static_member_expression(&mut self, mem: &StaticMemberExpression<'a>) {
        let pname = mem.property.name.as_str();
        self.all_prop_names.push(pname.to_owned());
        if is_candidate_snake_case(pname) {
            self.snake_prop_uses.push(pname.to_owned());
        }
        walk::walk_static_member_expression(self, mem);
    }

    fn visit_object_property(&mut self, prop: &ObjectProperty<'a>) {
        if let PropertyKey::StaticIdentifier(key_id) = &prop.key {
            let pname = key_id.name.as_str();
            self.all_prop_names.push(pname.to_owned());
            if is_candidate_snake_case(pname) {
                self.snake_prop_uses.push(pname.to_owned());
            }
        }
        walk::walk_object_property(self, prop);
    }

    fn visit_string_literal(&mut self, lit: &StringLiteral<'a>) {
        if let Some(s) = lit.value.as_str() {
            if is_candidate_snake_case(s) {
                self.string_taints.push(s.to_owned());
            } else if s.contains('_') {
                let mut toks = HashSet::new();
                collect_template_snake_tokens(s, &mut toks);
                self.string_taints.extend(toks);
            }
        }
    }

    fn visit_template_literal(&mut self, tpl: &TemplateLiteral<'a>) {
        for q in &tpl.quasis {
            let raw = q.value.raw.as_str();
            if raw.contains('_') {
                let mut toks = HashSet::new();
                collect_template_snake_tokens(raw, &mut toks);
                self.string_taints.extend(toks);
            }
        }
        walk::walk_template_literal(self, tpl);
    }
}

struct TopLevelTaintScan {
    all_prop_names: HashSet<String>,
    unsafe_props: HashSet<String>,
}

impl<'a> Visit<'a> for TopLevelTaintScan {
    fn visit_static_member_expression(&mut self, mem: &StaticMemberExpression<'a>) {
        let pname = mem.property.name.as_str();
        self.all_prop_names.insert(pname.to_owned());
        if is_candidate_snake_case(pname) {
            self.unsafe_props.insert(pname.to_owned());
        }
        walk::walk_static_member_expression(self, mem);
    }

    fn visit_object_property(&mut self, prop: &ObjectProperty<'a>) {
        if let PropertyKey::StaticIdentifier(key_id) = &prop.key {
            let pname = key_id.name.as_str();
            self.all_prop_names.insert(pname.to_owned());
            if is_candidate_snake_case(pname) {
                self.unsafe_props.insert(pname.to_owned());
            }
        }
        walk::walk_object_property(self, prop);
    }

    fn visit_string_literal(&mut self, lit: &StringLiteral<'a>) {
        if let Some(s) = lit.value.as_str() {
            if s.contains('_') {
                collect_template_snake_tokens(s, &mut self.unsafe_props);
            }
        }
    }

    fn visit_template_literal(&mut self, tpl: &TemplateLiteral<'a>) {
        for q in &tpl.quasis {
            if q.value.raw.contains('_') {
                collect_template_snake_tokens(q.value.raw.as_str(), &mut self.unsafe_props);
            }
        }
        walk::walk_template_literal(self, tpl);
    }
}

struct PropRenamer<'m> {
    rename_map: &'m HashMap<String, String>,
    edits: Vec<Edit>,
    rewritten: usize,
}

impl<'a> Visit<'a> for PropRenamer<'_> {
    fn visit_static_member_expression(&mut self, mem: &StaticMemberExpression<'a>) {
        let pname = mem.property.name.as_str();
        if let Some(mangled) = self.rename_map.get(pname) {
            self.edits.push(Edit {
                start: mem.property.span.start,
                end: mem.property.span.end,
                text: mangled.clone(),
            });
            self.rewritten += 1;
        }
        walk::walk_static_member_expression(self, mem);
    }

    fn visit_object_property(&mut self, prop: &ObjectProperty<'a>) {
        if let PropertyKey::StaticIdentifier(key_id) = &prop.key {
            if let Some(mangled) = self.rename_map.get(key_id.name.as_str()) {
                if prop.shorthand {
                    self.edits.push(Edit {
                        start: key_id.span.start,
                        end: key_id.span.end,
                        text: format!("{mangled}: {}", key_id.name.as_str()),
                    });
                } else {
                    self.edits.push(Edit {
                        start: key_id.span.start,
                        end: key_id.span.end,
                        text: mangled.clone(),
                    });
                }
                self.rewritten += 1;
            }
        }
        walk::walk_object_property(self, prop);
    }
}

fn generate_short_prop_name(mut idx: usize, existing: &HashSet<String>) -> (String, usize) {
    const ALPHABET: &[u8] = b"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ";
    let base = ALPHABET.len();
    loop {
        let cand = if idx < base {
            format!("${}", ALPHABET[idx] as char)
        } else {
            let mut n = idx - base;
            let mut chars = Vec::new();
            loop {
                chars.push(ALPHABET[n % base] as char);
                if n < base {
                    break;
                }
                n = n / base - 1;
            }
            chars.reverse();
            let suffix: String = chars.into_iter().collect();
            format!("${suffix}")
        };
        idx += 1;
        if !existing.contains(&cand) {
            return (cand, idx);
        }
    }
}

/// Discovers and mangles provably-private MoonBit `snake_case` struct fields.
/// Returns `(rewritten_source, unique_fields_mangled)`.
pub fn mangle_private_struct_props(
    source: &str,
    filename: &str,
    source_type: SourceType,
) -> Result<(String, usize), String> {
    let allocator = Allocator::default();
    let parsed = Parser::new(&allocator, source, source_type).parse();
    if let Some(err) = parsed.diagnostics.errors().next() {
        return Err(format!(
            "js optimize (private_props) parse error in '{filename}': {err}"
        ));
    }
    let program: &Program<'_> = &parsed.program;

    let mut all_prop_names: HashSet<String> = HashSet::new();
    let mut unsafe_props: HashSet<String> = HashSet::new();
    let mut candidates: HashSet<String> = HashSet::new();
    let mut prop_freq: HashMap<String, usize> = HashMap::new();

    for stmt in &program.body {
        let m0_fn = match stmt {
            Statement::FunctionDeclaration(f) => f
                .id
                .as_ref()
                .filter(|id| id.name.as_str().starts_with("_M0"))
                .map(|id| (id.name.as_str(), f)),
            _ => None,
        };
        if let Some((fn_name, func)) = m0_fn {
            let mut probe = FnProbe {
                touches_ffi_global: false,
                this_assigned_snakes: Vec::new(),
                all_prop_names: Vec::new(),
                snake_prop_uses: Vec::new(),
                string_taints: Vec::new(),
                nested_fn_depth: 0,
            };
            probe.visit_function(func, oxc_semantic::ScopeFlags::Function);
            all_prop_names.extend(probe.all_prop_names);
            unsafe_props.extend(probe.string_taints);

            let is_mbt_ctor = fn_name.starts_with("_M0TP") || fn_name.starts_with("_M0DT");
            if probe.touches_ffi_global {
                // Any snake_case property touched in an FFI-calling function is tainted.
                unsafe_props.extend(probe.snake_prop_uses);
                unsafe_props.extend(probe.this_assigned_snakes);
            } else {
                if is_mbt_ctor {
                    for f in &probe.this_assigned_snakes {
                        candidates.insert(f.clone());
                    }
                }
                for f in probe.snake_prop_uses {
                    *prop_freq.entry(f).or_insert(0) += 1;
                }
            }
        } else if let Statement::VariableDeclaration(vdecl) = stmt {
            // Pure MoonBit top-level `var _M0... = _M0...(...)` (e.g. memoized UI components)
            // should be probed with FFI-global detection rather than blindly tainting all fields.
            // Direct `var _M0... = (...) => ...` / `function(...)` initializers are `extern "js"`
            // helpers and always taint every snake_case property they access.
            let is_pure_m0_val_init = vdecl.declarations.iter().all(|d| {
                let is_m0_name = matches!(
                    &d.id,
                    oxc_ast::ast::BindingPattern::BindingIdentifier(bi)
                        if bi.name.as_str().starts_with("_M0")
                );
                let is_direct_extern_fn = d.init.as_ref().is_some_and(|init| {
                    matches!(
                        init.without_parentheses(),
                        Expression::ArrowFunctionExpression(_) | Expression::FunctionExpression(_)
                    )
                });
                is_m0_name && !is_direct_extern_fn
            });
            if is_pure_m0_val_init {
                let mut probe = FnProbe {
                    touches_ffi_global: false,
                    this_assigned_snakes: Vec::new(),
                    all_prop_names: Vec::new(),
                    snake_prop_uses: Vec::new(),
                    string_taints: Vec::new(),
                    nested_fn_depth: 0,
                };
                probe.visit_variable_declaration(vdecl);
                all_prop_names.extend(probe.all_prop_names);
                unsafe_props.extend(probe.string_taints);
                if probe.touches_ffi_global {
                    unsafe_props.extend(probe.snake_prop_uses);
                } else {
                    for f in probe.snake_prop_uses {
                        *prop_freq.entry(f).or_insert(0) += 1;
                    }
                }
            } else {
                let mut scan = TopLevelTaintScan {
                    all_prop_names: HashSet::new(),
                    unsafe_props: HashSet::new(),
                };
                scan.visit_statement(stmt);
                all_prop_names.extend(scan.all_prop_names);
                unsafe_props.extend(scan.unsafe_props);
            }
        } else {
            // Anything outside a pure `_M0*` FunctionDeclaration (including `var _M0... = () => ...`
            // extern "js" helpers, entry.mjs, and top-level scripts) taints all snake_case props it touches.
            let mut scan = TopLevelTaintScan {
                all_prop_names: HashSet::new(),
                unsafe_props: HashSet::new(),
            };
            scan.visit_statement(stmt);
            all_prop_names.extend(scan.all_prop_names);
            unsafe_props.extend(scan.unsafe_props);
        }
    }

    // Filter to provably-private fields with positive savings and sort by byte savings descending
    let mut safe_fields: Vec<(String, usize)> = candidates
        .into_iter()
        .filter(|f| !unsafe_props.contains(f))
        .filter_map(|f| {
            let count = prop_freq.get(&f).copied().unwrap_or(0);
            let savings = count * f.len().saturating_sub(3);
            (count >= 2 && savings > 0).then_some((f, savings))
        })
        .collect();

    if safe_fields.is_empty() {
        return Ok((source.to_owned(), 0));
    }

    safe_fields.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));

    let mut rename_map: HashMap<String, String> = HashMap::with_capacity(safe_fields.len());
    let mut name_cursor = 0usize;
    for (field, _) in safe_fields {
        let (short_name, next_cursor) = generate_short_prop_name(name_cursor, &all_prop_names);
        name_cursor = next_cursor;
        if short_name.len() < field.len() {
            all_prop_names.insert(short_name.clone());
            rename_map.insert(field, short_name);
        }
    }

    if rename_map.is_empty() {
        return Ok((source.to_owned(), 0));
    }

    let mut renamer = PropRenamer {
        rename_map: &rename_map,
        edits: Vec::new(),
        rewritten: 0,
    };
    renamer.visit_program(program);

    let out = apply_edits(source, renamer.edits)?;
    Ok((out, rename_map.len()))
}
