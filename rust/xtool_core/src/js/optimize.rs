//! Oxc-based AST post-processing pipeline for MoonBit-generated JavaScript.
//!
//! MoonBit's `--target js` output contains several codegen patterns that cause
//! severe performance cliffs on Hermes (and suboptimal storage/code quality on
//! V8/workerd/Node and JSC/Bun):
//!
//! 1. `blit_memmove`: `FixedArray.unsafe_blit` defaults to a reverse loop when
//!    `dst !== src` (every `new Array(n)` growth), triggering O(N^2) left-expansion
//!    in Hermes `ArrayStorage::resizeLeft` and holey arrays on V8/JSC. Rewrites to
//!    standard forward-first `memmove` direction with O(1) hoisted bounds check.
//! 2. `oob_hoist`: Hoists `$oob()` out of hot value ternary expressions into cold
//!    `if (...) { ... } else { $oob(); }` branches.
//! 3. `bigint_dead_divzero`: Eliminates unreachable constant division-by-zero
//!    guards such as `if (2147483647n === 0n) { $panic(); }`.
//! 4. `bigint_wrap_fold`: Folds constant `BigInt.asUintN(64, <lit>)` / `asIntN`,
//!    collapses idempotent nested 64-bit wraps, and strips redundant inner 64-bit
//!    wraps inside modular `+`/`-`/`&`/`|`/`^` (and depth-1 `*`) expressions
//!    enclosed by an outer 64-bit wrap.
//! 5. `bigint_const_hoist`: Hoists `BigInt` literals (and negated BigInt literals)
//!    out of loops into top-level `const __mx_bi_N = ...;` bindings, avoiding
//!    per-iteration `LoadConstBigInt` heap allocations on Hermes.
//! 6. `lower_esm_script`: Strips ESM `export`s and wraps in a single IIFE for
//!    Hermes (`hermesc`).
//! 7. `minify`: Runs `oxc_minifier` + `oxc_codegen` after all MoonBit-JS passes.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::Arc;

use oxc_allocator::Allocator;
use oxc_ast::ast::{
    AssignmentOperator, BinaryOperator, CallExpression, Expression, Function, IfStatement,
    Statement, UnaryOperator,
};
use oxc_ast_visit::{walk, Visit};
use oxc_codegen::{Codegen, CodegenOptions, CommentOptions, LegalComment};
use oxc_minifier::{
    CompressOptions, MangleOptions, ManglePropertiesOptions, Minifier, MinifierOptions,
};
use oxc_parser::Parser;
use oxc_span::{GetSpan, SourceType};
use serde::{Deserialize, Serialize};
use string_wizard::{Hires, MagicString, SourceMapOptions};

use super::bigint_num;
use super::ctor_factory;
use super::icf;
use super::inline_fns;
use super::loop_canon;
use super::lower_esm::{self, Edit};
use super::private_props;
use super::str_match;

/// Target JS runtime profile controlling default post-processing passes.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum JsRuntime {
    Web,
    Workerd,
    Node,
    Bun,
    Hermes,
    Tsn,
}

impl JsRuntime {
    pub fn parse(raw: &str) -> Result<Self, String> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "" | "web" | "browser" => Ok(Self::Web),
            "workerd" | "cloudflare" | "cf-worker" | "worker" => Ok(Self::Workerd),
            "node" | "nodejs" => Ok(Self::Node),
            "bun" => Ok(Self::Bun),
            "hermes" | "hbc" => Ok(Self::Hermes),
            "tsn" => Ok(Self::Tsn),
            other => Err(format!(
                "unsupported JS runtime '{other}' (expected web, workerd, node, bun, hermes, or tsn)"
            )),
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Web => "web",
            Self::Workerd => "workerd",
            Self::Node => "node",
            Self::Bun => "bun",
            Self::Hermes => "hermes",
            Self::Tsn => "tsn",
        }
    }
}

/// Optional per-pass overrides exposed over JSON FFI / `mx.toml`.
#[derive(Clone, Debug, Default, Deserialize)]
pub struct JsPassOptions {
    pub blit_memmove: Option<bool>,
    pub blit_checked: Option<bool>,
    pub oob_hoist: Option<bool>,
    pub string_builder_concat: Option<bool>,
    pub bigint_dead_divzero: Option<bool>,
    pub bigint_wrap_fold: Option<bool>,
    pub icf_fold: Option<bool>,
    pub private_props: Option<bool>,
    pub ctor_to_factory: Option<bool>,
    pub const_pool_dedup: Option<bool>,
    pub inline_fns: Option<bool>,
    pub loop_canon: Option<bool>,
    pub bigint_num_loops: Option<bool>,
    pub bigint_const_hoist: Option<bool>,
    pub lower_esm_script: Option<bool>,
    pub minify: Option<bool>,
    pub mangle_internal_props: Option<bool>,
    pub sourcemap: Option<bool>,
}

/// Resolved concrete pass switches for a given `(JsRuntime, release)` pair.
#[derive(Clone, Debug)]
pub struct ResolvedPasses {
    pub blit_memmove: bool,
    pub blit_checked: bool,
    pub oob_hoist: bool,
    pub string_builder_concat: bool,
    pub bigint_dead_divzero: bool,
    pub bigint_wrap_fold: bool,
    pub icf_fold: bool,
    pub private_props: bool,
    pub ctor_to_factory: bool,
    pub const_pool_dedup: bool,
    pub inline_fns: bool,
    pub loop_canon: bool,
    pub bigint_num_loops: bool,
    pub alias_builtins: bool,
    pub bigint_const_hoist: bool,
    pub lower_esm_script: bool,
    pub minify: bool,
    pub mangle_internal_props: bool,
    pub extra_mangle_props: Vec<String>,
    pub sourcemap: bool,
}

impl ResolvedPasses {
    pub fn for_runtime(
        runtime: JsRuntime,
        release: bool,
        overrides: Option<&JsPassOptions>,
    ) -> Self {
        let mut passes = match runtime {
            JsRuntime::Hermes => Self {
                blit_memmove: true,
                blit_checked: true,
                oob_hoist: true,
                string_builder_concat: true,
                bigint_dead_divzero: true,
                bigint_wrap_fold: true,
                icf_fold: release,
                private_props: release,
                ctor_to_factory: release,
                const_pool_dedup: release,
                inline_fns: release,
                loop_canon: release,
                bigint_num_loops: true,
                alias_builtins: release,
                bigint_const_hoist: true,
                lower_esm_script: true,
                minify: release,
                mangle_internal_props: release,
                extra_mangle_props: Vec::new(),
                sourcemap: false,
            },
            JsRuntime::Tsn => Self {
                blit_memmove: true,
                blit_checked: true,
                oob_hoist: true,
                string_builder_concat: true,
                bigint_dead_divzero: true,
                bigint_wrap_fold: true,
                icf_fold: false,
                private_props: false,
                ctor_to_factory: false,
                const_pool_dedup: false,
                inline_fns: false,
                loop_canon: false,
                bigint_num_loops: false,
                alias_builtins: false,
                bigint_const_hoist: false,
                lower_esm_script: false,
                minify: false,
                mangle_internal_props: false,
                extra_mangle_props: Vec::new(),
                sourcemap: false,
            },
            JsRuntime::Bun => Self {
                blit_memmove: true,
                blit_checked: true,
                oob_hoist: true,
                string_builder_concat: true,
                bigint_dead_divzero: true,
                bigint_wrap_fold: true,
                icf_fold: release,
                private_props: release,
                ctor_to_factory: release,
                const_pool_dedup: release,
                inline_fns: release,
                loop_canon: release,
                bigint_num_loops: release,
                alias_builtins: release,
                bigint_const_hoist: false,
                lower_esm_script: false,
                minify: release,
                mangle_internal_props: release,
                extra_mangle_props: Vec::new(),
                sourcemap: false,
            },
            JsRuntime::Web | JsRuntime::Workerd | JsRuntime::Node => Self {
                blit_memmove: true,
                blit_checked: true,
                oob_hoist: true,
                string_builder_concat: true,
                bigint_dead_divzero: true,
                bigint_wrap_fold: true,
                icf_fold: release,
                private_props: release,
                ctor_to_factory: release,
                const_pool_dedup: release,
                inline_fns: release,
                loop_canon: release,
                // V8 TurboFan lowers 64-bit BigInt wraps directly to native 64-bit integer ops,
                // which beats float64 fmod for >32-bit products; keep BigInt->Number lowering
                // enabled by default for Hermes (34x speedup) and Bun/JSC (4x speedup).
                bigint_num_loops: false,
                alias_builtins: release,
                bigint_const_hoist: false,
                lower_esm_script: false,
                minify: release,
                mangle_internal_props: release,
                extra_mangle_props: Vec::new(),
                sourcemap: false,
            },
        };
        if let Some(ov) = overrides {
            if let Some(v) = ov.blit_memmove {
                passes.blit_memmove = v;
            }
            if let Some(v) = ov.blit_checked {
                passes.blit_checked = v;
            }
            if let Some(v) = ov.oob_hoist {
                passes.oob_hoist = v;
            }
            if let Some(v) = ov.string_builder_concat {
                passes.string_builder_concat = v;
            }
            if let Some(v) = ov.bigint_dead_divzero {
                passes.bigint_dead_divzero = v;
            }
            if let Some(v) = ov.bigint_wrap_fold {
                passes.bigint_wrap_fold = v;
            }
            if let Some(v) = ov.icf_fold {
                passes.icf_fold = v;
            }
            if let Some(v) = ov.private_props {
                passes.private_props = v;
            }
            if let Some(v) = ov.ctor_to_factory {
                passes.ctor_to_factory = v;
            }
            if let Some(v) = ov.const_pool_dedup {
                passes.const_pool_dedup = v;
            }
            if let Some(v) = ov.inline_fns {
                passes.inline_fns = v;
            }
            if let Some(v) = ov.loop_canon {
                passes.loop_canon = v;
            }
            if let Some(v) = ov.bigint_num_loops {
                passes.bigint_num_loops = v;
            }
            if let Some(v) = ov.bigint_const_hoist {
                passes.bigint_const_hoist = v;
            }
            if let Some(v) = ov.lower_esm_script {
                passes.lower_esm_script = v;
            }
            if let Some(v) = ov.minify {
                passes.minify = v;
            }
            if let Some(v) = ov.mangle_internal_props {
                passes.mangle_internal_props = v;
                if ov.private_props.is_none() {
                    passes.private_props = v;
                }
            }
            if let Some(v) = ov.sourcemap {
                passes.sourcemap = v;
            }
        }
        passes
    }
}

/// Statistics emitted by the MoonBit-JS Oxc optimization pipeline.
#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct OptimizeStats {
    pub blit_rewritten: usize,
    pub oob_hoisted: usize,
    pub string_builder_rewritten: usize,
    pub bigint_divzero_pruned: usize,
    pub bigint_wraps_folded: usize,
    pub fns_folded: usize,
    pub forwarders_inlined: usize,
    pub private_props_mangled: usize,
    pub ctors_lowered: usize,
    pub new_calls_dropped: usize,
    pub consts_deduped: usize,
    pub fns_inlined: usize,
    pub calls_inlined: usize,
    pub loops_canonicalized: usize,
    pub ssa_ifs_collapsed: usize,
    pub redundant_or0_stripped: usize,
    pub builtins_aliased: usize,
    pub bigint_loops_lowered: usize,
    pub string_range_eq_rewritten: usize,
    pub charcode_chains_collapsed: usize,
    pub stringview_consts_unwrapped: usize,
    pub trailing_undef_args_stripped: usize,
    pub bigint_consts_hoisted: usize,
    pub esm_lowered: bool,
    pub minified: bool,
}

impl OptimizeStats {
    pub fn merge_from(&mut self, other: &Self) {
        self.blit_rewritten += other.blit_rewritten;
        self.oob_hoisted += other.oob_hoisted;
        self.string_builder_rewritten += other.string_builder_rewritten;
        self.bigint_divzero_pruned += other.bigint_divzero_pruned;
        self.bigint_wraps_folded += other.bigint_wraps_folded;
        self.fns_folded += other.fns_folded;
        self.forwarders_inlined += other.forwarders_inlined;
        self.private_props_mangled += other.private_props_mangled;
        self.ctors_lowered += other.ctors_lowered;
        self.new_calls_dropped += other.new_calls_dropped;
        self.consts_deduped += other.consts_deduped;
        self.fns_inlined += other.fns_inlined;
        self.calls_inlined += other.calls_inlined;
        self.loops_canonicalized += other.loops_canonicalized;
        self.ssa_ifs_collapsed += other.ssa_ifs_collapsed;
        self.redundant_or0_stripped += other.redundant_or0_stripped;
        self.builtins_aliased += other.builtins_aliased;
        self.bigint_loops_lowered += other.bigint_loops_lowered;
        self.string_range_eq_rewritten += other.string_range_eq_rewritten;
        self.charcode_chains_collapsed += other.charcode_chains_collapsed;
        self.stringview_consts_unwrapped += other.stringview_consts_unwrapped;
        self.trailing_undef_args_stripped += other.trailing_undef_args_stripped;
        self.bigint_consts_hoisted += other.bigint_consts_hoisted;
        self.esm_lowered = self.esm_lowered || other.esm_lowered;
        self.minified = self.minified || other.minified;
    }
}

/// Output of `optimize_source`.
pub struct OptimizedOutput {
    pub code: String,
    pub map: Option<String>,
    pub stats: OptimizeStats,
    pub safe_core_fields: Vec<String>,
}

fn source_type_for(filename: &str) -> SourceType {
    SourceType::from_path(filename).unwrap_or_else(|_| SourceType::mjs())
}

pub(super) fn apply_edits(source: &str, mut edits: Vec<Edit>) -> Result<String, String> {
    if edits.is_empty() {
        return Ok(source.to_owned());
    }
    edits.sort_by_key(|e| (e.start, e.end));
    let mut ms = MagicString::new(source);
    let mut last_end = 0u32;
    for edit in edits {
        if edit.start < last_end {
            continue;
        }
        if edit.text.is_empty() {
            ms.remove(edit.start, edit.end)
                .map_err(|e| format!("js optimize: remove edit failed: {e}"))?;
        } else {
            ms.update(edit.start, edit.end, edit.text)
                .map_err(|e| format!("js optimize: update edit failed: {e}"))?;
        }
        last_end = edit.end;
    }
    Ok(ms.to_string())
}

// ---------------------------------------------------------------------------
// Sub-pass A: blit_memmove + oob_hoist + bigint_dead_divzero
// ---------------------------------------------------------------------------

fn is_oob_call(expr: &Expression<'_>) -> bool {
    let Expression::CallExpression(call) = expr.without_parentheses() else {
        return false;
    };
    call.arguments.is_empty() && call.callee.is_specific_id("$oob")
}

fn is_panic_call(expr: &Expression<'_>) -> bool {
    let Expression::CallExpression(call) = expr.without_parentheses() else {
        return false;
    };
    call.callee.is_specific_id("$panic")
}

fn is_moonbit_blit_fn(func: &Function<'_>) -> bool {
    let Some(id) = &func.id else {
        return false;
    };
    let name = id.name.as_str();
    if !name.starts_with("_M0MPC15array10FixedArray12unsafe__blit") {
        return false;
    }
    let params = &func.params.items;
    if params.len() != 5 {
        return false;
    }
    // Verify expected parameter binding identifiers so our generated body matches exact names.
    params
        .iter()
        .all(|p| p.pattern.get_binding_identifier().is_some())
}

fn render_blit_body(func: &Function<'_>, checked: bool) -> Option<String> {
    let names: Vec<&str> = func
        .params
        .items
        .iter()
        .map(|p| p.pattern.get_binding_identifier().map(|id| id.name.as_str()))
        .collect::<Option<Vec<_>>>()?;
    let [dst, dst_off, src, src_off, len] = names.as_slice() else {
        return None;
    };
    let guard = if checked {
        format!(
            "\n  if ({len} > 0 && ({dst_off} < 0 || {src_off} < 0 || {dst_off} + {len} > {dst}.length || {src_off} + {len} > {src}.length)) {{\n    $oob();\n  }}"
        )
    } else {
        String::new()
    };
    Some(format!(
        "{guard}\n  if ({dst} === {src} && {dst_off} > {src_off} && {dst_off} < {src_off} + {len}) {{\n    for (let i = {len} - 1; i >= 0; i--) {{\n      {dst}[{dst_off} + i] = {src}[{src_off} + i];\n    }}\n  }} else {{\n    for (let i = 0; i < {len}; i++) {{\n      {dst}[{dst_off} + i] = {src}[{src_off} + i];\n    }}\n  }}\n"
    ))
}

/// Parses a JS BigInt literal (decimal, hex, octal, binary, with optional `_` separators).
fn parse_bigint_literal(raw: &str) -> Option<i128> {
    let s = raw.trim().strip_suffix('n')?;
    let cleaned: String = s.chars().filter(|&c| c != '_').collect();
    if let Some(hex) = cleaned
        .strip_prefix("0x")
        .or_else(|| cleaned.strip_prefix("0X"))
    {
        i128::from_str_radix(hex, 16).ok()
    } else if let Some(bin) = cleaned
        .strip_prefix("0b")
        .or_else(|| cleaned.strip_prefix("0B"))
    {
        i128::from_str_radix(bin, 2).ok()
    } else if let Some(oct) = cleaned
        .strip_prefix("0o")
        .or_else(|| cleaned.strip_prefix("0O"))
    {
        i128::from_str_radix(oct, 8).ok()
    } else {
        cleaned.parse::<i128>().ok()
    }
}

fn is_moonbit_string_range_equal_fn(func: &Function<'_>) -> bool {
    let Some(id) = &func.id else {
        return false;
    };
    if id.name.as_str() != "_M0MPC16string6String20unsafe__range__equal" {
        return false;
    }
    let params = &func.params.items;
    params.len() == 5
        && params
            .iter()
            .all(|p| p.pattern.get_binding_identifier().is_some())
}

fn render_string_range_equal_body(func: &Function<'_>) -> Option<String> {
    let names: Vec<&str> = func
        .params
        .items
        .iter()
        .map(|p| p.pattern.get_binding_identifier().map(|id| id.name.as_str()))
        .collect::<Option<Vec<_>>>()?;
    let [a, a_off, b, b_off, len] = names.as_slice() else {
        return None;
    };
    // Native C++ SIMD `startsWith` fast-path whenever either side is a full string
    // (covers ~99% of `StringView::has_prefix`, `strip_prefix`, `equal` literal checks),
    // with a clean forward loop fallback for sliced-vs-sliced comparisons.
    Some(format!(
        "\n  if ({len} === 0 || ({a} === {b} && {a_off} === {b_off})) return true;\n  if ({b_off} === 0 && {len} === {b}.length) return {a}.startsWith({b}, {a_off});\n  if ({a_off} === 0 && {len} === {a}.length) return {b}.startsWith({a}, {b_off});\n  for (let i = 0; i < {len}; i++) {{\n    if ({a}.charCodeAt({a_off} + i) !== {b}.charCodeAt({b_off} + i)) return false;\n  }}\n  return true;\n"
    ))
}

pub(super) fn eval_const_bigint(expr: &Expression<'_>, source: &str) -> Option<i128> {
    match expr.without_parentheses() {
        Expression::BigIntLiteral(lit) => parse_bigint_literal(lit.span.source_text(source)),
        Expression::UnaryExpression(u) => match u.operator {
            UnaryOperator::UnaryNegation => eval_const_bigint(&u.argument, source)?.checked_neg(),
            UnaryOperator::UnaryPlus => eval_const_bigint(&u.argument, source),
            _ => None,
        },
        Expression::CallExpression(call) => {
            let (kind, arg) = match_bigint_wrap64(call)?;
            let inner = eval_const_bigint(arg, source)?;
            match kind {
                BigIntWrapKind::Uint64 => Some((inner as u64) as i128),
                BigIntWrapKind::Int64 => Some((inner as i64) as i128),
            }
        }
        _ => None,
    }
}

fn is_dead_bigint_divzero_if(stmt: &IfStatement<'_>, source: &str) -> bool {
    if stmt.alternate.is_some() {
        return false;
    }
    let Expression::BinaryExpression(bin) = stmt.test.without_parentheses() else {
        return false;
    };
    if bin.operator != BinaryOperator::StrictEquality {
        return false;
    }
    let (Some(lhs), Some(rhs)) = (
        eval_const_bigint(&bin.left, source),
        eval_const_bigint(&bin.right, source),
    ) else {
        return false;
    };
    if lhs == rhs {
        return false;
    }
    // Confirm the consequent only calls `$panic(...)` (with optional single statement block).
    match &stmt.consequent {
        Statement::ExpressionStatement(es) => is_panic_call(&es.expression),
        Statement::BlockStatement(block) if block.body.len() == 1 => {
            matches!(&block.body[0], Statement::ExpressionStatement(es) if is_panic_call(&es.expression))
        }
        _ => false,
    }
}

fn expr_is_guaranteed_string(expr: &Expression<'_>) -> bool {
    match expr.without_parentheses() {
        Expression::StringLiteral(_) | Expression::TemplateLiteral(_) => true,
        Expression::CallExpression(call) => {
            if let Expression::Identifier(id) = call.callee.without_parentheses() {
                let n = id.name.as_str();
                return n == "String"
                    || n.contains("to__owned")
                    || n.contains("to__string")
                    || n.ends_with("__to__string__js");
            }
            if let Some(m) = call.callee.without_parentheses().as_member_expression() {
                if let Some(prop) = m.static_property_name().and_then(|p| p.as_str()) {
                    return matches!(
                        prop,
                        "substring" | "slice" | "toString" | "fromCodePoint" | "fromCharCode"
                    );
                }
            }
            false
        }
        _ => false,
    }
}

fn collect_unshadowed_string_vars(program: &oxc_ast::ast::Program<'_>) -> HashSet<String> {
    struct Collector {
        counts: HashMap<String, usize>,
        string_init: HashSet<String>,
    }
    impl<'a> Visit<'a> for Collector {
        fn visit_variable_declarator(&mut self, decl: &oxc_ast::ast::VariableDeclarator<'a>) {
            if let oxc_ast::ast::BindingPattern::BindingIdentifier(id) = &decl.id {
                let name = id.name.as_str().to_owned();
                *self.counts.entry(name.clone()).or_insert(0) += 1;
                if decl.init.as_ref().is_some_and(expr_is_guaranteed_string) {
                    self.string_init.insert(name);
                }
            }
            walk::walk_variable_declarator(self, decl);
        }
        fn visit_formal_parameter(&mut self, param: &oxc_ast::ast::FormalParameter<'a>) {
            if let oxc_ast::ast::BindingPattern::BindingIdentifier(id) = &param.pattern {
                *self.counts.entry(id.name.as_str().to_owned()).or_insert(0) += 1;
            }
            walk::walk_formal_parameter(self, param);
        }
    }
    let mut col = Collector {
        counts: HashMap::new(),
        string_init: HashSet::new(),
    };
    col.visit_program(program);
    col.string_init
        .into_iter()
        .filter(|name| col.counts.get(name).copied() == Some(1))
        .collect()
}

struct StructuralPass<'s> {
    source: &'s str,
    passes: &'s ResolvedPasses,
    known_string_vars: HashSet<String>,
    edits: Vec<Edit>,
    stats: &'s mut OptimizeStats,
}

impl<'a> Visit<'a> for StructuralPass<'_> {
    fn visit_function(&mut self, func: &Function<'a>, flags: oxc_semantic::ScopeFlags) {
        if self.passes.blit_memmove && is_moonbit_blit_fn(func) {
            if let (Some(body), Some(replacement)) =
                (&func.body, render_blit_body(func, self.passes.blit_checked))
            {
                self.edits.push(Edit {
                    start: body.span.start + 1,
                    end: body.span.end - 1,
                    text: replacement,
                });
                self.stats.blit_rewritten += 1;
                return;
            }
        }
        if self.passes.string_builder_concat && is_moonbit_string_range_equal_fn(func) {
            if let (Some(body), Some(replacement)) =
                (&func.body, render_string_range_equal_body(func))
            {
                self.edits.push(Edit {
                    start: body.span.start + 1,
                    end: body.span.end - 1,
                    text: replacement,
                });
                self.stats.string_range_eq_rewritten += 1;
                return;
            }
        }
        walk::walk_function(self, func, flags);
    }

    fn visit_assignment_expression(&mut self, assign: &oxc_ast::ast::AssignmentExpression<'a>) {
        // Rewrite MoonBit StringBuilder template concat:
        //   `sb.val = `${sb.val}${rhs}``          -> `sb.val += (rhs)`
        //   `sb.val = `${sb.val}static text``     -> `sb.val += `static text``
        //   `sb.val = `${sb.val}${e1}lit${e2}``   -> `sb.val += `${e1}lit${e2}``
        if self.passes.string_builder_concat && assign.operator == AssignmentOperator::Assign {
            if let Some(member) = assign.left.as_member_expression() {
                if let Expression::Identifier(lhs_id) = member.object().without_parentheses() {
                    if member.static_property_name().is_some_and(|n| n == "val") {
                        if let Expression::TemplateLiteral(tpl) = assign.right.without_parentheses()
                        {
                            if !tpl.expressions.is_empty()
                                && tpl.quasis.len() == tpl.expressions.len() + 1
                                && tpl.quasis[0].value.raw.is_empty()
                            {
                                if let Some(first_mem) = tpl.expressions[0].as_member_expression() {
                                    if let Expression::Identifier(first_id) =
                                        first_mem.object().without_parentheses()
                                    {
                                        if first_mem
                                            .static_property_name()
                                            .is_some_and(|n| n == "val")
                                            && first_id.name == lhs_id.name
                                        {
                                            let replacement = if tpl.expressions.len() == 2
                                                && tpl.quasis[1].value.raw.is_empty()
                                                && tpl.quasis[2].value.raw.is_empty()
                                            {
                                                let rhs_src = tpl.expressions[1]
                                                    .span()
                                                    .source_text(self.source);
                                                format!("{}.val += ({rhs_src})", lhs_id.name)
                                            } else if tpl.expressions.len() == 1 {
                                                let tail_raw = tpl.quasis[1].value.raw.as_str();
                                                format!("{}.val += `{tail_raw}`", lhs_id.name)
                                            } else {
                                                let tail_start = tpl.quasis[1].span.start as usize;
                                                let tail_end = tpl.span.end as usize;
                                                let rest = &self.source[tail_start..tail_end];
                                                format!("{}.val += `{rest}", lhs_id.name)
                                            };
                                            self.edits.push(Edit {
                                                start: assign.span.start,
                                                end: assign.span.end,
                                                text: replacement,
                                            });
                                            self.stats.string_builder_rewritten += 1;
                                            return;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            } else if let oxc_ast::ast::AssignmentTarget::AssignmentTargetIdentifier(lhs_id) =
                &assign.left
            {
                // Rewrite proven-string local variable template self-concat:
                //   `s = `${s}item${i},`` -> `s += `item${i},``
                //   `result = `${result}${sep}`` -> `result += (sep)`
                if self.known_string_vars.contains(lhs_id.name.as_str()) {
                    if let Expression::TemplateLiteral(tpl) = assign.right.without_parentheses() {
                        if !tpl.expressions.is_empty()
                            && tpl.quasis.len() == tpl.expressions.len() + 1
                            && tpl.quasis[0].value.raw.is_empty()
                        {
                            if let Expression::Identifier(first_id) =
                                tpl.expressions[0].without_parentheses()
                            {
                                if first_id.name == lhs_id.name {
                                    let replacement = if tpl.expressions.len() == 2
                                        && tpl.quasis[1].value.raw.is_empty()
                                        && tpl.quasis[2].value.raw.is_empty()
                                    {
                                        let rhs_src =
                                            tpl.expressions[1].span().source_text(self.source);
                                        format!("{} += ({rhs_src})", lhs_id.name)
                                    } else if tpl.expressions.len() == 1 {
                                        let tail_raw = tpl.quasis[1].value.raw.as_str();
                                        format!("{} += `{tail_raw}`", lhs_id.name)
                                    } else {
                                        let tail_start = tpl.quasis[1].span.start as usize;
                                        let tail_end = tpl.span.end as usize;
                                        let rest = &self.source[tail_start..tail_end];
                                        format!("{} += `{rest}", lhs_id.name)
                                    };
                                    self.edits.push(Edit {
                                        start: assign.span.start,
                                        end: assign.span.end,
                                        text: replacement,
                                    });
                                    self.stats.string_builder_rewritten += 1;
                                    return;
                                }
                            }
                        }
                    }
                }
            }
        }
        walk::walk_assignment_expression(self, assign);
    }

    fn visit_if_statement(&mut self, stmt: &IfStatement<'a>) {
        if self.passes.bigint_dead_divzero && is_dead_bigint_divzero_if(stmt, self.source) {
            self.edits.push(Edit {
                start: stmt.span.start,
                end: stmt.span.end,
                text: String::new(),
            });
            self.stats.bigint_divzero_pruned += 1;
            return;
        }
        if self.passes.oob_hoist {
            if let Statement::BlockStatement(cons) = &stmt.consequent {
                if cons.body.len() == 1 {
                    if let Statement::ExpressionStatement(es) = &cons.body[0] {
                        if let Expression::AssignmentExpression(assign) = &es.expression {
                            if assign.operator == AssignmentOperator::Assign {
                                if let Expression::ConditionalExpression(cond) =
                                    assign.right.without_parentheses()
                                {
                                    if is_oob_call(&cond.alternate) {
                                        let alt_ok = match &stmt.alternate {
                                            None => true,
                                            Some(Statement::BlockStatement(b))
                                                if b.body.len() == 1 =>
                                            {
                                                matches!(
                                                    &b.body[0],
                                                    Statement::ExpressionStatement(aes)
                                                        if is_oob_call(&aes.expression)
                                                )
                                            }
                                            Some(Statement::ExpressionStatement(aes)) => {
                                                is_oob_call(&aes.expression)
                                            }
                                            _ => false,
                                        };
                                        if alt_ok {
                                            let test_src = stmt.test.span().source_text(self.source);
                                            let rhs_test_src =
                                                cond.test.span().source_text(self.source);
                                            let lhs_src =
                                                assign.left.span().source_text(self.source);
                                            let val_src =
                                                cond.consequent.span().source_text(self.source);
                                            let replacement = format!(
                                                "if (({test_src}) && ({rhs_test_src})) {{\n  {lhs_src} = {val_src};\n}} else {{\n  $oob();\n}}"
                                            );
                                            self.edits.push(Edit {
                                                start: stmt.span.start,
                                                end: stmt.span.end,
                                                text: replacement,
                                            });
                                            self.stats.oob_hoisted += 1;
                                            return;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        walk::walk_if_statement(self, stmt);
    }
}

// ---------------------------------------------------------------------------
// Sub-pass B: bigint_wrap_fold
// ---------------------------------------------------------------------------

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum BigIntWrapKind {
    Uint64,
    Int64,
}

impl BigIntWrapKind {
    fn fn_name(self) -> &'static str {
        match self {
            Self::Uint64 => "BigInt.asUintN",
            Self::Int64 => "BigInt.asIntN",
        }
    }

    fn fold_const(self, val: i128) -> String {
        match self {
            Self::Uint64 => format!("{}n", val as u64),
            Self::Int64 => format!("{}n", val as i64),
        }
    }
}

pub(super) fn match_bigint_wrap64<'a, 'b>(call: &'b CallExpression<'a>) -> Option<(BigIntWrapKind, &'b Expression<'a>)> {
    if call.arguments.len() != 2 {
        return None;
    }
    let kind = if call.callee.is_specific_member_access("BigInt", "asUintN") {
        BigIntWrapKind::Uint64
    } else if call.callee.is_specific_member_access("BigInt", "asIntN") {
        BigIntWrapKind::Int64
    } else {
        return None;
    };
    let bits_expr = call.arguments[0].as_expression()?.without_parentheses();
    let Expression::NumericLiteral(bits) = bits_expr else {
        return None;
    };
    if bits.value != 64.0 {
        return None;
    }
    let arg = call.arguments[1].as_expression()?;
    Some((kind, arg))
}

/// Returns true when an expression is syntactically guaranteed to produce a JS BigInt
/// (so stripping a redundant inner `BigInt.asUintN/asIntN(64, ...)` cannot turn a
/// Number/String conversion into a TypeError).
fn is_guaranteed_bigint(expr: &Expression<'_>) -> bool {
    match expr.without_parentheses() {
        Expression::BigIntLiteral(_) => true,
        Expression::CallExpression(call) => {
            call.callee.is_specific_id("BigInt") || match_bigint_wrap64(call).is_some()
        }
        Expression::UnaryExpression(u) => {
            matches!(
                u.operator,
                UnaryOperator::UnaryNegation | UnaryOperator::BitwiseNot
            ) && is_guaranteed_bigint(&u.argument)
        }
        Expression::BinaryExpression(b) => {
            matches!(
                b.operator,
                BinaryOperator::Addition
                    | BinaryOperator::Subtraction
                    | BinaryOperator::Multiplication
                    | BinaryOperator::Division
                    | BinaryOperator::Remainder
                    | BinaryOperator::BitwiseAnd
                    | BinaryOperator::BitwiseOR
                    | BinaryOperator::BitwiseXOR
                    | BinaryOperator::ShiftLeft
                    | BinaryOperator::ShiftRight
            ) && (is_guaranteed_bigint(&b.left) || is_guaranteed_bigint(&b.right))
        }
        _ => false,
    }
}

/// Renders an expression inside a modular 2^64 context (or outside one), folding
/// redundant `BigInt.asUintN(64, ...)` / `BigInt.asIntN(64, ...)` calls bottom-up.
///
/// Soundness invariants:
/// - `BigInt.asUintN(64, <const>)` and `BigInt.asIntN(64, <const>)` always fold to
///   exact 64-bit two's complement BigInt literals.
/// - `BigInt.as*N(64, BigInt.as*N(64, e))` collapses to the outer wrap for ALL JS
///   values `e` (both `asUintN` and `asIntN` depend solely on `ToBigInt(e) mod 2^64`).
/// - Inside an outer 64-bit wrap (`in_mod64 == true`), inner 64-bit wraps on operands
///   of `+`, `-`, `&`, `|`, `^` (and at most 1 level of `*` so intermediate bit width
///   stays bounded to <= 128 bits) are dropped ONLY when the wrapped inner expression
///   is guaranteed to already be a `BigInt` (`is_guaranteed_bigint`).
fn render_bigint_expr(
    expr: &Expression<'_>,
    source: &str,
    in_mod64: bool,
    mul_depth: u8,
    folded_count: &mut usize,
) -> (String, bool) {
    let inner = expr.without_parentheses();
    if let Expression::CallExpression(call) = inner {
        if let Some((kind, arg)) = match_bigint_wrap64(call) {
            if let Some(const_val) = eval_const_bigint(arg, source) {
                *folded_count += 1;
                return (kind.fold_const(const_val), true);
            }
            // Strip directly nested wraps `as*N(64, as*N(64, x))` first.
            let mut cur = arg.without_parentheses();
            let mut stripped_direct = 0usize;
            while let Expression::CallExpression(inner_call) = cur {
                if let Some((_, next_arg)) = match_bigint_wrap64(inner_call) {
                    cur = next_arg.without_parentheses();
                    stripped_direct += 1;
                } else {
                    break;
                }
            }
            if let Some(const_val) = eval_const_bigint(cur, source) {
                *folded_count += stripped_direct + 1;
                return (kind.fold_const(const_val), true);
            }
            if in_mod64 && is_guaranteed_bigint(cur) {
                *folded_count += stripped_direct + 1;
                let (rendered, _) = render_bigint_expr(cur, source, true, mul_depth, folded_count);
                return (format!("({rendered})"), true);
            }
            *folded_count += stripped_direct;
            let (rendered_arg, child_changed) =
                render_bigint_expr(cur, source, true, 0, folded_count);
            if stripped_direct > 0 || child_changed {
                return (format!("{}(64, {rendered_arg})", kind.fn_name()), true);
            }
            return (expr.span().source_text(source).to_owned(), false);
        }
    }

    if let Expression::BinaryExpression(bin) = inner {
        let is_ring_op = matches!(
            bin.operator,
            BinaryOperator::Addition
                | BinaryOperator::Subtraction
                | BinaryOperator::BitwiseAnd
                | BinaryOperator::BitwiseOR
                | BinaryOperator::BitwiseXOR
        );
        let is_mul = bin.operator == BinaryOperator::Multiplication;
        let child_in_mod64 = if in_mod64 && is_ring_op {
            true
        } else if in_mod64 && is_mul && mul_depth == 0 {
            true
        } else {
            false
        };
        let next_mul_depth = if is_mul { mul_depth.saturating_add(1) } else { mul_depth };

        let (lhs_str, lhs_changed) =
            render_bigint_expr(&bin.left, source, child_in_mod64, next_mul_depth, folded_count);
        let (rhs_str, rhs_changed) =
            render_bigint_expr(&bin.right, source, child_in_mod64, next_mul_depth, folded_count);
        if lhs_changed || rhs_changed {
            return (
                format!("{lhs_str} {} {rhs_str}", bin.operator.as_str()),
                true,
            );
        }
    }

    (expr.span().source_text(source).to_owned(), false)
}

struct BigIntFoldPass<'s> {
    source: &'s str,
    edits: Vec<Edit>,
    stats: &'s mut OptimizeStats,
}

impl<'a> Visit<'a> for BigIntFoldPass<'_> {
    fn visit_binary_expression(&mut self, bin: &oxc_ast::ast::BinaryExpression<'a>) {
        // Algebraic reduction for MoonBit 64-bit modulo-zero tests:
        //   `BigInt.asUintN(64, BigInt.asIntN(64, x) % 2n) === 0n` -> `((x) & 1n) === 0n`
        //   `BigInt.asUintN(64, lhs % C) === 0n` (0 < |C| < 2^63)  -> `((lhs) % C) === 0n`
        if matches!(
            bin.operator,
            BinaryOperator::StrictEquality | BinaryOperator::StrictInequality
        ) {
            let zero_and_other = if eval_const_bigint(&bin.right, self.source) == Some(0) {
                Some(&bin.left)
            } else if eval_const_bigint(&bin.left, self.source) == Some(0) {
                Some(&bin.right)
            } else {
                None
            };
            if let Some(other) = zero_and_other {
                if let Expression::CallExpression(outer_call) = other.without_parentheses() {
                    if let Some((_, mut cur)) = match_bigint_wrap64(outer_call) {
                        cur = cur.without_parentheses();
                        while let Expression::CallExpression(ic) = cur {
                            if let Some((_, next)) = match_bigint_wrap64(ic) {
                                cur = next.without_parentheses();
                            } else {
                                break;
                            }
                        }
                        if let Expression::BinaryExpression(rem) = cur {
                            if rem.operator == BinaryOperator::Remainder {
                                if let Some(c) = eval_const_bigint(&rem.right, self.source) {
                                    let abs_c = c.abs();
                                    let op_str = bin.operator.as_str();
                                    if abs_c > 1
                                        && abs_c < (1i128 << 63)
                                        && (abs_c & (abs_c - 1)) == 0
                                    {
                                        // Power-of-two divisor: `(asIntN(64, x) % 2^k) === 0n`
                                        // is exact-equivalent to `(x & (2^k - 1)) === 0n`.
                                        let mut base = rem.left.without_parentheses();
                                        let mut stripped = 1usize;
                                        while let Expression::CallExpression(lc) = base {
                                            if let Some((_, next)) = match_bigint_wrap64(lc) {
                                                base = next.without_parentheses();
                                                stripped += 1;
                                            } else {
                                                break;
                                            }
                                        }
                                        let mut nested_folded = 0usize;
                                        let (base_str, _) = render_bigint_expr(
                                            base,
                                            self.source,
                                            true,
                                            0,
                                            &mut nested_folded,
                                        );
                                        let mask = abs_c - 1;
                                        self.edits.push(Edit {
                                            start: bin.span.start,
                                            end: bin.span.end,
                                            text: format!("(({base_str}) & {mask}n) {op_str} 0n"),
                                        });
                                        self.stats.bigint_wraps_folded += stripped + nested_folded;
                                        return;
                                    } else if abs_c > 0 && abs_c < (1i128 << 63) {
                                        let mut nested_folded = 0usize;
                                        let (lhs_str, _) = render_bigint_expr(
                                            &rem.left,
                                            self.source,
                                            false,
                                            0,
                                            &mut nested_folded,
                                        );
                                        let rhs_str = rem.right.span().source_text(self.source);
                                        self.edits.push(Edit {
                                            start: bin.span.start,
                                            end: bin.span.end,
                                            text: format!("(({lhs_str}) % ({rhs_str})) {op_str} 0n"),
                                        });
                                        self.stats.bigint_wraps_folded += 1 + nested_folded;
                                        return;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        walk::walk_binary_expression(self, bin);
    }

    fn visit_call_expression(&mut self, call: &CallExpression<'a>) {
        if match_bigint_wrap64(call).is_some() {
            let mut folded = 0usize;
            let expr_span = call.span;
            // Construct an Expression reference by inspecting this call directly via helper.
            let (rendered, changed) =
                render_top_bigint_wrap(call, self.source, &mut folded);
            if changed {
                self.edits.push(Edit {
                    start: expr_span.start,
                    end: expr_span.end,
                    text: rendered,
                });
                self.stats.bigint_wraps_folded += folded;
                return;
            }
        }
        walk::walk_call_expression(self, call);
    }
}

fn render_top_bigint_wrap(
    call: &CallExpression<'_>,
    source: &str,
    folded_count: &mut usize,
) -> (String, bool) {
    let Some((kind, arg)) = match_bigint_wrap64(call) else {
        return (call.span.source_text(source).to_owned(), false);
    };
    if let Some(const_val) = eval_const_bigint(arg, source) {
        *folded_count += 1;
        return (kind.fold_const(const_val), true);
    }
    let mut cur = arg.without_parentheses();
    let mut stripped_direct = 0usize;
    while let Expression::CallExpression(inner_call) = cur {
        if let Some((_, next_arg)) = match_bigint_wrap64(inner_call) {
            cur = next_arg.without_parentheses();
            stripped_direct += 1;
        } else {
            break;
        }
    }
    if let Some(const_val) = eval_const_bigint(cur, source) {
        *folded_count += stripped_direct + 1;
        return (kind.fold_const(const_val), true);
    }
    *folded_count += stripped_direct;
    let (rendered_arg, child_changed) = render_bigint_expr(cur, source, true, 0, folded_count);
    if stripped_direct > 0 || child_changed {
        (format!("{}(64, {rendered_arg})", kind.fn_name()), true)
    } else {
        (call.span.source_text(source).to_owned(), false)
    }
}

// ---------------------------------------------------------------------------
// Sub-pass C: bigint_const_hoist (LICM for Hermes LoadConstBigInt)
// ---------------------------------------------------------------------------

struct BigIntHoistPass<'s> {
    source: &'s str,
    loop_depth: usize,
    /// Map from canonical BigInt source text (e.g. `"48271n"`, `"-1n"`) to hoisted identifier.
    pool: BTreeMap<String, String>,
    order: Vec<(String, String)>,
    edits: Vec<Edit>,
}

impl<'s> BigIntHoistPass<'s> {
    fn intern(&mut self, literal_text: &str) -> String {
        if let Some(existing) = self.pool.get(literal_text) {
            return existing.clone();
        }
        let name = format!("__mx_bi_{}", self.order.len());
        self.pool.insert(literal_text.to_owned(), name.clone());
        self.order.push((name.clone(), literal_text.to_owned()));
        name
    }
}

impl<'a> Visit<'a> for BigIntHoistPass<'_> {
    fn visit_while_statement(&mut self, it: &oxc_ast::ast::WhileStatement<'a>) {
        self.loop_depth += 1;
        walk::walk_while_statement(self, it);
        self.loop_depth -= 1;
    }

    fn visit_for_statement(&mut self, it: &oxc_ast::ast::ForStatement<'a>) {
        self.loop_depth += 1;
        walk::walk_for_statement(self, it);
        self.loop_depth -= 1;
    }

    fn visit_do_while_statement(&mut self, it: &oxc_ast::ast::DoWhileStatement<'a>) {
        self.loop_depth += 1;
        walk::walk_do_while_statement(self, it);
        self.loop_depth -= 1;
    }

    fn visit_for_in_statement(&mut self, it: &oxc_ast::ast::ForInStatement<'a>) {
        self.loop_depth += 1;
        walk::walk_for_in_statement(self, it);
        self.loop_depth -= 1;
    }

    fn visit_for_of_statement(&mut self, it: &oxc_ast::ast::ForOfStatement<'a>) {
        self.loop_depth += 1;
        walk::walk_for_of_statement(self, it);
        self.loop_depth -= 1;
    }

    fn visit_expression(&mut self, expr: &Expression<'a>) {
        if self.loop_depth > 0 {
            if let Expression::UnaryExpression(u) = expr {
                if u.operator == UnaryOperator::UnaryNegation {
                    if let Expression::BigIntLiteral(lit) = u.argument.without_parentheses() {
                        let raw = format!("-{}", lit.span.source_text(self.source));
                        let name = self.intern(&raw);
                        self.edits.push(Edit {
                            start: u.span.start,
                            end: u.span.end,
                            text: name,
                        });
                        return;
                    }
                }
            }
            if let Expression::BigIntLiteral(lit) = expr {
                let raw = lit.span.source_text(self.source);
                let name = self.intern(raw);
                self.edits.push(Edit {
                    start: lit.span.start,
                    end: lit.span.end,
                    text: name,
                });
                return;
            }
        }
        walk::walk_expression(self, expr);
    }
}

fn run_bigint_const_hoist(source: &str, filename: &str, stats: &mut OptimizeStats) -> Result<String, String> {
    let allocator = Allocator::default();
    let parsed = Parser::new(&allocator, source, source_type_for(filename)).parse();
    if let Some(err) = parsed.diagnostics.errors().next() {
        return Err(format!("js optimize (bigint_const_hoist): {err}"));
    }
    let mut pass = BigIntHoistPass {
        source,
        loop_depth: 0,
        pool: BTreeMap::new(),
        order: Vec::new(),
        edits: Vec::new(),
    };
    pass.visit_program(&parsed.program);
    if pass.edits.is_empty() {
        return Ok(source.to_owned());
    }
    stats.bigint_consts_hoisted += pass.order.len();

    // Find insertion offset:
    // - If the entire program is a single IIFE `(function(){ ... })();` or `(() => { ... })();`,
    //   hoist inside the IIFE body so bindings stay function-scoped (no global pollution and
    //   faster Hermes environment-slot lookup than global property access).
    // - Otherwise insert right after any directives and top-level `import` declarations.
    let mut insert_at = 0u32;
    let mut inside_iife = false;
    if let [Statement::ExpressionStatement(es)] = parsed.program.body.as_slice() {
        if let Expression::CallExpression(call) = es.expression.without_parentheses() {
            match call.callee.without_parentheses() {
                Expression::FunctionExpression(f) => {
                    if let Some(body) = &f.body {
                        insert_at = body.span.start + 1;
                        inside_iife = true;
                    }
                }
                Expression::ArrowFunctionExpression(a) if a.get_expression().is_none() => {
                    insert_at = a.body.span().start + 1;
                    inside_iife = true;
                }
                _ => {}
            }
        }
    }
    if !inside_iife {
        for dir in &parsed.program.directives {
            insert_at = insert_at.max(dir.span.end);
        }
        for stmt in &parsed.program.body {
            if matches!(stmt, Statement::ImportDeclaration(_)) {
                insert_at = insert_at.max(stmt.span().end);
            } else {
                break;
            }
        }
    }

    let mut decls = String::new();
    if insert_at > 0 && !inside_iife {
        decls.push('\n');
    }
    for (name, lit) in &pass.order {
        decls.push_str(&format!("const {name}={lit};"));
    }
    if !inside_iife {
        decls.push('\n');
    }

    let mut ms = MagicString::new(source);
    if insert_at == 0 {
        ms.prepend(decls);
    } else {
        ms.append_right(insert_at, decls)
            .map_err(|e| format!("js optimize (bigint_const_hoist): {e}"))?;
    }
    pass.edits.sort_by_key(|e| (e.start, e.end));
    let mut last_end = 0u32;
    for edit in pass.edits {
        if edit.start < last_end {
            continue;
        }
        ms.update(edit.start, edit.end, edit.text)
            .map_err(|e| format!("js optimize (bigint_const_hoist): {e}"))?;
        last_end = edit.end;
    }
    Ok(ms.to_string())
}

// ---------------------------------------------------------------------------
// Sub-pass E: Oxc Minifier + Codegen
// ---------------------------------------------------------------------------

const MOONBIT_INTERNAL_PROP_PATTERN: &str = r"^(?:\$tag|capacity_mask|method_table|method_\d+)$";

fn build_internal_prop_pattern(extra_core_fields: &[String]) -> String {
    if extra_core_fields.is_empty() {
        return MOONBIT_INTERNAL_PROP_PATTERN.to_owned();
    }
    format!(
        r"^(?:\$tag|capacity_mask|method_table|method_\d+|{})$",
        extra_core_fields.join("|")
    )
}

/// Replaces value-position `void 0` occurrences (outside equality comparisons so engines
/// keep their native `IsUndefined` opcode) with a single module/IIFE-scoped unused short
/// binding `let <u>;` when a minified chunk contains `>= 40` value-position `void 0`s.
fn alias_value_void0(source: &str, filename: &str) -> Result<String, String> {
    if !source.contains("void 0") {
        return Ok(source.to_owned());
    }
    let allocator = Allocator::default();
    let parsed = Parser::new(&allocator, source, source_type_for(filename)).parse();
    if parsed.diagnostics.errors().next().is_some() {
        return Ok(source.to_owned());
    }
    struct Void0Scan {
        used_names: HashSet<String>,
        spans: Vec<oxc_span::Span>,
        in_eq_compare: bool,
        has_eval_or_with: bool,
    }
    impl<'a> Visit<'a> for Void0Scan {
        fn visit_with_statement(&mut self, _: &oxc_ast::ast::WithStatement<'a>) {
            self.has_eval_or_with = true;
        }
        fn visit_binding_identifier(&mut self, id: &oxc_ast::ast::BindingIdentifier<'a>) {
            self.used_names.insert(id.name.as_str().to_owned());
        }
        fn visit_identifier_reference(&mut self, id: &oxc_ast::ast::IdentifierReference<'a>) {
            if id.name == "eval" {
                self.has_eval_or_with = true;
            }
            self.used_names.insert(id.name.as_str().to_owned());
        }
        fn visit_label_identifier(&mut self, id: &oxc_ast::ast::LabelIdentifier<'a>) {
            self.used_names.insert(id.name.as_str().to_owned());
        }
        fn visit_expression_statement(&mut self, es: &oxc_ast::ast::ExpressionStatement<'a>) {
            // Skip standalone `void 0;` statement
            if let Expression::UnaryExpression(u) = es.expression.without_parentheses() {
                if u.operator == UnaryOperator::Void {
                    return;
                }
            }
            walk::walk_expression_statement(self, es);
        }
        fn visit_binary_expression(&mut self, bin: &oxc_ast::ast::BinaryExpression<'a>) {
            let is_eq = matches!(
                bin.operator,
                BinaryOperator::StrictEquality
                    | BinaryOperator::StrictInequality
                    | BinaryOperator::Equality
                    | BinaryOperator::Inequality
            );
            if is_eq {
                let prev = self.in_eq_compare;
                self.in_eq_compare = true;
                self.visit_expression(&bin.left);
                self.visit_expression(&bin.right);
                self.in_eq_compare = prev;
            } else {
                walk::walk_binary_expression(self, bin);
            }
        }
        fn visit_unary_expression(&mut self, u: &oxc_ast::ast::UnaryExpression<'a>) {
            if !self.in_eq_compare && u.operator == UnaryOperator::Void {
                if let Expression::NumericLiteral(n) = u.argument.without_parentheses() {
                    if n.value == 0.0 {
                        self.spans.push(u.span);
                        return;
                    }
                }
            }
            let prev = self.in_eq_compare;
            self.in_eq_compare = false;
            walk::walk_unary_expression(self, u);
            self.in_eq_compare = prev;
        }
        fn visit_call_expression(&mut self, call: &CallExpression<'a>) {
            let prev = self.in_eq_compare;
            self.in_eq_compare = false;
            walk::walk_call_expression(self, call);
            self.in_eq_compare = prev;
        }
    }

    let mut scan = Void0Scan {
        used_names: HashSet::new(),
        spans: Vec::new(),
        in_eq_compare: false,
        has_eval_or_with: false,
    };
    scan.visit_program(&parsed.program);
    if scan.has_eval_or_with || scan.spans.len() < 40 {
        return Ok(source.to_owned());
    }

    // Pick shortest unused identifier across the entire chunk (zero shadowing possible).
    let mut alias: Option<String> = None;
    for ch in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_$".chars() {
        let s = ch.to_string();
        if !scan.used_names.contains(&s) {
            alias = Some(s);
            break;
        }
    }
    if alias.is_none() {
        'outer: for p in ['_', '$'] {
            for c in "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ".chars() {
                let s = format!("{p}{c}");
                if !scan.used_names.contains(&s) {
                    alias = Some(s);
                    break 'outer;
                }
            }
        }
    }
    let Some(alias_name) = alias else {
        return Ok(source.to_owned());
    };

    // Determine safe insertion point (inside outer IIFE if script, or after top-level imports).
    let mut insert_at = 0u32;
    let mut inside_iife = false;
    if let [Statement::ExpressionStatement(es)] = parsed.program.body.as_slice() {
        if let Expression::CallExpression(call) = es.expression.without_parentheses() {
            match call.callee.without_parentheses() {
                Expression::FunctionExpression(f) => {
                    if let Some(body) = &f.body {
                        insert_at = body.span.start + 1;
                        inside_iife = true;
                    }
                }
                Expression::ArrowFunctionExpression(a) if a.get_expression().is_none() => {
                    insert_at = a.body.span().start + 1;
                    inside_iife = true;
                }
                _ => {}
            }
        }
    }
    if !inside_iife {
        for dir in &parsed.program.directives {
            insert_at = insert_at.max(dir.span.end);
        }
        for stmt in &parsed.program.body {
            if matches!(stmt, Statement::ImportDeclaration(_)) {
                insert_at = insert_at.max(stmt.span().end);
            } else {
                break;
            }
        }
    }

    let mut ms = MagicString::new(source);
    let decl = format!("let {alias_name};");
    if insert_at == 0 {
        ms.prepend(decl);
    } else {
        ms.append_right(insert_at, decl)
            .map_err(|e| format!("js optimize (alias_void0): {e}"))?;
    }
    scan.spans.sort_by_key(|s| (s.start, s.end));
    let mut last_end = 0u32;
    for sp in scan.spans {
        if sp.start < last_end {
            continue;
        }
        ms.update(sp.start, sp.end, alias_name.clone())
            .map_err(|e| format!("js optimize (alias_void0): {e}"))?;
        last_end = sp.end;
    }
    Ok(ms.to_string())
}

pub(super) fn run_oxc_minify(
    source: &str,
    filename: &str,
    emit_sourcemap: bool,
    mangle_top_level: bool,
    mangle_internal_props: bool,
    extra_core_fields: &[String],
) -> Result<(String, Option<String>), String> {
    let allocator = Allocator::default();
    let parsed = Parser::new(&allocator, source, source_type_for(filename)).parse();
    if let Some(err) = parsed.diagnostics.errors().next() {
        return Err(format!("js minify parse error: {err}"));
    }
    let mut program = parsed.program;
    let mangle_properties = if mangle_internal_props {
        let pattern = build_internal_prop_pattern(extra_core_fields);
        Some(
            ManglePropertiesOptions::from_pattern(&pattern)
                .map_err(|e| format!("js minify property pattern error: {e}"))?,
        )
    } else {
        None
    };
    let minifier_opts = MinifierOptions {
        mangle: Some(MangleOptions {
            top_level: Some(mangle_top_level),
            ..MangleOptions::default()
        }),
        compress: Some(CompressOptions::default()),
        mangle_properties,
    };
    let minifier_ret = Minifier::new(minifier_opts).minify(&allocator, &mut program);
    let mut codegen = Codegen::new().with_options(CodegenOptions {
        minify: true,
        comments: CommentOptions {
            normal: false,
            jsdoc: false,
            annotation: false,
            legal: LegalComment::None,
        },
        source_map_path: emit_sourcemap.then(|| std::path::PathBuf::from(filename)),
        ..CodegenOptions::default()
    });
    if let Some(scoping) = minifier_ret.scoping {
        codegen = codegen.with_scoping(Some(scoping));
    }
    let built = codegen.build(&program);
    let map = built.map.map(|m| m.to_json_string());
    let final_code = if !emit_sourcemap {
        alias_value_void0(&built.code, filename)?
    } else {
        built.code
    };
    Ok((final_code, map))
}

// ---------------------------------------------------------------------------
// Public entry point
// ---------------------------------------------------------------------------

/// Runs the MoonBit-JS Oxc AST optimization pipeline on `source`.
pub fn optimize_source(
    source: &str,
    filename: &str,
    passes: &ResolvedPasses,
) -> Result<OptimizedOutput, String> {
    let mut stats = OptimizeStats::default();
    let mut current = source.to_owned();

    // Sub-pass A: blit_memmove + oob_hoist + string_builder_concat + bigint_dead_divzero
    if passes.blit_memmove
        || passes.oob_hoist
        || passes.string_builder_concat
        || passes.bigint_dead_divzero
    {
        let allocator = Allocator::default();
        let parsed = Parser::new(&allocator, &current, source_type_for(filename)).parse();
        if let Some(err) = parsed.diagnostics.errors().next() {
            return Err(format!("js optimize parse error: {err}"));
        }
        let known_string_vars = if passes.string_builder_concat {
            collect_unshadowed_string_vars(&parsed.program)
        } else {
            HashSet::new()
        };
        let mut structural = StructuralPass {
            source: &current,
            passes,
            known_string_vars,
            edits: Vec::new(),
            stats: &mut stats,
        };
        structural.visit_program(&parsed.program);
        let edits = structural.edits;
        current = apply_edits(&current, edits)?;
    }

    // Sub-pass B: bigint_wrap_fold
    if passes.bigint_wrap_fold {
        let allocator = Allocator::default();
        let parsed = Parser::new(&allocator, &current, source_type_for(filename)).parse();
        if let Some(err) = parsed.diagnostics.errors().next() {
            return Err(format!("js optimize (bigint_wrap_fold) parse error: {err}"));
        }
        let mut fold_pass = BigIntFoldPass {
            source: &current,
            edits: Vec::new(),
            stats: &mut stats,
        };
        fold_pass.visit_program(&parsed.program);
        let edits = fold_pass.edits;
        current = apply_edits(&current, edits)?;
    }

    // Sub-pass B1.5: MoonBit charCodeAt match-chain -> startsWith & const StringView unwrap
    if passes.string_builder_concat {
        let (matched, sm_stats) =
            str_match::run_str_match_opts(&current, filename, source_type_for(filename))?;
        current = matched;
        stats.charcode_chains_collapsed += sm_stats.charcode_chains_collapsed;
        stats.stringview_consts_unwrapped += sm_stats.stringview_consts_unwrapped;
    }

    // Sub-pass B2: fixed-point ICF + trivial forwarding wrapper elimination
    if passes.icf_fold {
        let (folded, icf_stats) =
            icf::run_icf_and_forwarders(&current, filename, source_type_for(filename))?;
        current = folded;
        stats.fns_folded += icf_stats.fns_folded;
        stats.forwarders_inlined += icf_stats.forwarders_inlined;
    }

    // Sub-pass B3: whole-program provably-private MoonBit struct property mangling
    let mut safe_core_fields: Vec<String> = passes.extra_mangle_props.clone();
    if passes.private_props {
        let (mangled, count, core_fields) =
            private_props::mangle_private_struct_props(&current, filename, source_type_for(filename))?;
        current = mangled;
        stats.private_props_mangled += count;
        for f in core_fields {
            if !safe_core_fields.contains(&f) {
                safe_core_fields.push(f);
            }
        }
    }

    // Sub-pass B4: constructor -> own-$tag object-literal factory lowering
    if passes.ctor_to_factory {
        let (lowered, cf_stats) =
            ctor_factory::run_ctor_to_factory(&current, filename, source_type_for(filename))?;
        current = lowered;
        stats.ctors_lowered += cf_stats.ctors_lowered;
        stats.new_calls_dropped += cf_stats.new_calls_dropped;
    }

    // Sub-pass B5: immutable top-level constant pool deduplication + primitive reduce_vars
    if passes.const_pool_dedup {
        let (deduped, count) =
            ctor_factory::run_const_pool_dedup(&current, filename, source_type_for(filename))?;
        current = deduped;
        stats.consts_deduped += count;
    }

    // Sub-pass B6: SWC/Closure-style hygienic single-return function inlining
    if passes.inline_fns {
        let (inlined, inl_stats) =
            inline_fns::run_inline_fns(&current, filename, source_type_for(filename))?;
        current = inlined;
        stats.fns_inlined += inl_stats.fns_inlined;
        stats.calls_inlined += inl_stats.calls_inlined;
    }

    // Sub-pass B7: tail-rec loop canonicalization, SSA if-assign collapse,
    // redundant `| 0` stripping, and hot unbound builtin aliasing.
    if passes.loop_canon {
        let (canon, lc_stats) = loop_canon::run_loop_canon_and_builtins(
            &current,
            filename,
            source_type_for(filename),
            passes.alias_builtins,
        )?;
        current = canon;
        stats.loops_canonicalized += lc_stats.loops_canonicalized;
        stats.ssa_ifs_collapsed += lc_stats.ssa_ifs_collapsed;
        stats.redundant_or0_stripped += lc_stats.redundant_or0_stripped;
        stats.builtins_aliased += lc_stats.builtins_aliased;
        stats.trailing_undef_args_stripped += lc_stats.trailing_undef_args_stripped;
    }

    // Sub-pass B8: range-proven 53-bit BigInt -> Number loop strength reduction
    if passes.bigint_num_loops {
        let (lowered, bn_stats) =
            bigint_num::run_bigint_to_number_loops(&current, filename, source_type_for(filename))?;
        current = lowered;
        stats.bigint_loops_lowered += bn_stats.loops_lowered;
    }

    // Sub-pass C: lower_esm_script
    let mut final_map: Option<String> = None;
    if passes.lower_esm_script {
        let (lowered, sm) = lower_esm::lower(&current, filename)?;
        current = lowered;
        stats.esm_lowered = true;
        if passes.sourcemap && !passes.minify {
            final_map = Some(sm.to_json_string());
        }
    } else if passes.sourcemap && !passes.minify {
        let mut ms = MagicString::new(&current);
        let sm = ms.source_map(SourceMapOptions {
            include_content: false,
            source: Arc::from(filename),
            hires: Hires::Boundary,
        });
        final_map = Some(sm.to_json_string());
    }

    // Sub-pass D: minify (with top-level mangling, optional internal-prop mangling & stripped comments)
    if passes.minify {
        let (minified, map) = run_oxc_minify(
            &current,
            filename,
            passes.sourcemap,
            true,
            passes.mangle_internal_props,
            &safe_core_fields,
        )?;
        current = minified;
        stats.minified = true;
        if map.is_some() {
            final_map = map;
        }
    }

    // Sub-pass E: bigint_const_hoist (must run AFTER minify so oxc_minifier does not
    // inline hoisted `const __mx_bi_N = <lit>;` constants back into hot loops!)
    if passes.bigint_const_hoist {
        current = run_bigint_const_hoist(&current, filename, &mut stats)?;
    }

    // Sanity-check output parses cleanly when modified.
    if stats.blit_rewritten > 0
        || stats.oob_hoisted > 0
        || stats.string_builder_rewritten > 0
        || stats.bigint_divzero_pruned > 0
        || stats.bigint_wraps_folded > 0
        || stats.fns_folded > 0
        || stats.forwarders_inlined > 0
        || stats.private_props_mangled > 0
        || stats.ctors_lowered > 0
        || stats.consts_deduped > 0
        || stats.fns_inlined > 0
        || stats.charcode_chains_collapsed > 0
        || stats.stringview_consts_unwrapped > 0
        || stats.bigint_consts_hoisted > 0
    {
        let allocator = Allocator::default();
        let recheck = Parser::new(&allocator, &current, source_type_for(filename)).parse();
        if let Some(err) = recheck.diagnostics.errors().next() {
            return Err(format!("js optimize emitted invalid JS: {err}"));
        };
    }

    Ok(OptimizedOutput {
        code: current,
        map: final_map,
        stats,
        safe_core_fields,
    })
}
