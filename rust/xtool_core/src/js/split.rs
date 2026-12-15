//! Zero-config multi-chunk ESM code splitting for MoonBit Web bundles.
//!
//! Operates on whole-program optimized MoonBit-JS (post-ICF, post-`ctor_to_factory`,
//! post-`inline_fns`, post-global-`private_props`) while `_M0(F|M|T|DT|I)P<N>...`
//! module prefixes are still intact, before per-chunk `oxc_minifier`.
//!
//! Supports two complementary zero-config splitting modes:
//!
//! 1. **Zero-Config Lazy Route / Feature Splitting (`__mx_lazy` / `__mx_lazy_import`)**:
//!    Detects calls to `__mx_lazy_import("route", () => ...)` or `__mx_lazy("route", () => ...)`
//!    (including MoonBit-mangled `extern "js"` names ending in `__mx__lazy__import` / `__mx__lazy`),
//!    computes each route's exclusive call-graph subgraph via `oxc_semantic`, extracts it into an
//!    on-demand `route-<slug>.<hash8>.js` chunk (NOT preloaded), and rewrites the call site to
//!    `import("./route-<slug>.<hash8>.js").then((__m) => __m.default(...captured))`.
//!
//! 2. **Zero-Config Automatic Module Chunking (Web ESM bundles >= 350 KB)**:
//!    Decodes MoonBit `<owner>/<module>` names from surviving `_M0*` top-level declarations,
//!    separates large framework/vendor modules (`tailwind`, `ui-kit`, `ui`, `ui-host`, `taffy`,
//!    `devtools`, etc.) from the app entry chunk, enforces zero cross-chunk mutable writes and
//!    strict acyclicity via Tarjan's SCC (guaranteeing exact top-level initialization order and
//!    zero circular hashes), minifies each chunk independently with `oxc_minifier`, and emits
//!    content-hashed ESM chunks with compact 1–2 char export aliases.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet, VecDeque};

use oxc_allocator::Allocator;
use oxc_ast::ast::{
    BindingPattern, CallExpression, Declaration, Expression, IdentifierReference, Program,
    Statement, WithStatement,
};
use oxc_ast_visit::{walk, Visit};
use oxc_parser::Parser;
use oxc_semantic::{ScopeFlags, ScopeId, Scoping, SemanticBuilder, SymbolId};
use oxc_span::{GetSpan, SourceType, Span};
use sha2::{Digest, Sha256};

use super::lower_esm::Edit;
use super::optimize::{apply_edits, run_oxc_minify};

/// Minimum whole-bundle size (bytes, pre-minify) before automatic module chunking activates.
const AUTO_SPLIT_MIN_TOTAL_BYTES: usize = 350 * 1024;
/// Minimum non-entry vendor module size (bytes, pre-minify) to earn its own static chunk.
const AUTO_SPLIT_MIN_MODULE_BYTES: usize = 350 * 1024;

/// A single emitted ESM chunk produced by `split_web_esm`.
#[derive(Clone, Debug)]
pub struct EmittedChunk {
    /// Content-hashed filename (e.g. `chunk-tailwind.a1b2c3d4.js` or `route-settings.e5f6a7b8.js`).
    pub file_name: String,
    pub code: String,
    pub map: Option<String>,
    pub is_lazy: bool,
}

#[derive(Clone, Debug, Default)]
pub struct SplitResult {
    pub entry_code: String,
    pub entry_map: Option<String>,
    pub extra_chunks: Vec<EmittedChunk>,
    #[allow(dead_code)]
    pub lazy_chunks_emitted: usize,
    #[allow(dead_code)]
    pub static_chunks_emitted: usize,
}

// ---------------------------------------------------------------------------
// 1. MoonBit mangled symbol -> `<owner>/<module>` decoder
// ---------------------------------------------------------------------------

fn decode_mbt_module(sym: &str) -> Option<String> {
    // MoonBit JS mangling: `_M0(F|M|T|DT|I)P<nSegs><len><seg0><len><seg1>...`
    let rest = sym.strip_prefix("_M0")?;
    let after_kind = if let Some(r) = rest.strip_prefix("DT") {
        r
    } else {
        let first = rest.as_bytes().first().copied()?;
        if !matches!(first, b'F' | b'M' | b'T' | b'I') {
            return None;
        }
        &rest[1..]
    };
    let after_p = after_kind.strip_prefix('P')?;
    let n_segs_byte = *after_p.as_bytes().first()?;
    if !n_segs_byte.is_ascii_digit() {
        return None;
    }
    let n_segs = (n_segs_byte - b'0') as usize;
    let mut pos = 1usize;
    let bytes = after_p.as_bytes();
    let mut segs = Vec::with_capacity(n_segs.min(4));
    for _ in 0..n_segs {
        let len_start = pos;
        while pos < bytes.len() && bytes[pos].is_ascii_digit() {
            pos += 1;
        }
        if pos == len_start {
            break;
        }
        let seg_len: usize = after_p[len_start..pos].parse().ok()?;
        if pos + seg_len > after_p.len() {
            break;
        }
        let seg = after_p[pos..pos + seg_len].replace("_2d", "-");
        segs.push(seg);
        pos += seg_len;
    }
    // Only keep `segs[2]` for `"examples"` (where a framework repo hosts an example app).
    // For `"cmd"` (e.g. `opraying/design-studio/cmd/Web`), the entire `<owner>/<module>`
    // (`opraying/design-studio`) is the app module so `StudioApp`/`StudioCore`/`cmd/Web`
    // stay together in `entry`.
    if segs.len() >= 3 && segs[2] == "examples" {
        Some(format!("{}/{}/{}", segs[0], segs[1], segs[2]))
    } else if segs.len() >= 2 {
        Some(format!("{}/{}", segs[0], segs[1]))
    } else {
        None
    }
}

/// Returns the architectural dependency layer rank for a MoonBit symbol name so ICF
/// canonical selection prefers lower-layer (`core` < foundation < `ui`/`ui-host` < `tailwind`
/// < `ui-kit` < app) representatives, preventing artificial upward `core -> vendor` SCC cycles.
pub(super) fn module_layer_rank(sym: &str) -> u8 {
    let Some(m) = decode_mbt_module(sym) else {
        return 0; // MoonBit stdlib / runtime / core
    };
    match m.as_str() {
        "opraying/js"
        | "opraying/concurrent"
        | "opraying/effect"
        | "opraying/colors"
        | "opraying/reactive"
        | "opraying/reconciler"
        | "opraying/taffy"
        | "opraying/fabric"
        | "opraying/webgpu"
        | "opraying/devtools" => 1,
        "opraying/ui"
        | "opraying/ui-host"
        | "opraying/ui-native"
        | "opraying/motion" => 2,
        "opraying/tailwind" => 3,
        "opraying/ui-kit" => 4,
        _ if m.starts_with("moonbitlang/") => 0,
        _ => 5, // App module
    }
}

fn sanitize_chunk_slug(raw: &str) -> String {
    let mut out = String::new();
    let mut prev_dash = false;
    for ch in raw.chars() {
        if ch.is_ascii_alphanumeric() {
            out.push(ch.to_ascii_lowercase());
            prev_dash = false;
        } else if !prev_dash && !out.is_empty() {
            out.push('-');
            prev_dash = true;
        }
    }
    while out.ends_with('-') {
        out.pop();
    }
    if out.is_empty() {
        "chunk".to_owned()
    } else {
        out
    }
}

fn short_export_alias(mut idx: usize) -> String {
    const FIRST: &[u8] = b"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_$";
    const REST: &[u8] = b"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_$";
    let b1 = FIRST.len();
    if idx < b1 {
        return (FIRST[idx] as char).to_string();
    }
    idx -= b1;
    let b2 = REST.len();
    let mut out = String::new();
    out.push(FIRST[idx % b1] as char);
    let mut q = idx / b1;
    loop {
        out.push(REST[q % b2] as char);
        if q < b2 {
            break;
        }
        q = q / b2 - 1;
    }
    // Avoid JS reserved keywords
    if matches!(
        out.as_str(),
        "do" | "if" | "in" | "as" | "of" | "for" | "let" | "new" | "try" | "var"
    ) {
        out.push('$');
    }
    out
}

fn sha256_hex8(content: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(content.as_bytes());
    let digest = hasher.finalize();
    format!(
        "{:02x}{:02x}{:02x}{:02x}",
        digest[0], digest[1], digest[2], digest[3]
    )
}

// ---------------------------------------------------------------------------
// 2. Top-level statement inventory & reference graph
// ---------------------------------------------------------------------------

struct TopStmtInfo {
    idx: usize,
    span: Span,
    is_fn_decl: bool,
    is_import_or_export: bool,
    module_hint: Option<String>,
    /// All top-level `SymbolId`s referenced (read or written) inside this statement.
    refs: BTreeSet<SymbolId>,
    /// All top-level `SymbolId`s WRITTEN inside this statement.
    writes: BTreeSet<SymbolId>,
}

struct TopRefCollector<'s> {
    scoping: &'s Scoping,
    top_syms: &'s HashSet<SymbolId>,
    skip_spans: &'s [(u32, u32)],
    refs: BTreeSet<SymbolId>,
    writes: BTreeSet<SymbolId>,
    has_eval_or_with: bool,
}

impl TopRefCollector<'_> {
    fn is_skipped(&self, span: Span) -> bool {
        self.skip_spans
            .iter()
            .any(|&(s, e)| span.start >= s && span.end <= e)
    }
}

impl<'a> Visit<'a> for TopRefCollector<'_> {
    fn visit_with_statement(&mut self, _: &WithStatement<'a>) {
        self.has_eval_or_with = true;
    }

    fn visit_call_expression(&mut self, call: &CallExpression<'a>) {
        if self.is_skipped(call.span) {
            return;
        }
        if let Expression::Identifier(id) = call.callee.without_parentheses() {
            if id.name == "eval" {
                self.has_eval_or_with = true;
            }
        }
        walk::walk_call_expression(self, call);
    }

    fn visit_identifier_reference(&mut self, id: &IdentifierReference<'a>) {
        if self.is_skipped(id.span) {
            return;
        }
        let r = self.scoping.get_reference(id.reference_id());
        if let Some(sym) = r.symbol_id() {
            if self.top_syms.contains(&sym) {
                self.refs.insert(sym);
                if r.is_write() {
                    self.writes.insert(sym);
                }
            }
        }
    }
}

fn collect_binding_syms(pat: &BindingPattern<'_>, out: &mut Vec<SymbolId>) {
    struct BCol<'v>(&'v mut Vec<SymbolId>);
    impl<'a> Visit<'a> for BCol<'_> {
        fn visit_binding_identifier(&mut self, it: &oxc_ast::ast::BindingIdentifier<'a>) {
            self.0.push(it.symbol_id());
        }
    }
    let mut c = BCol(out);
    c.visit_binding_pattern(pat);
}

fn collect_stmt_declared_syms(stmt: &Statement<'_>) -> (Vec<SymbolId>, bool, bool) {
    let mut syms = Vec::new();
    match stmt {
        Statement::FunctionDeclaration(f) => {
            if let Some(id) = &f.id {
                syms.push(id.symbol_id());
            }
            (syms, true, false)
        }
        Statement::VariableDeclaration(v) => {
            for d in &v.declarations {
                collect_binding_syms(&d.id, &mut syms);
            }
            (syms, false, false)
        }
        Statement::ClassDeclaration(c) => {
            if let Some(id) = &c.id {
                syms.push(id.symbol_id());
            }
            (syms, false, false)
        }
        Statement::ImportDeclaration(imp) => {
            if let Some(specs) = &imp.specifiers {
                for sp in specs {
                    match sp {
                        oxc_ast::ast::ImportDeclarationSpecifier::ImportSpecifier(s) => {
                            syms.push(s.local.symbol_id())
                        }
                        oxc_ast::ast::ImportDeclarationSpecifier::ImportDefaultSpecifier(s) => {
                            syms.push(s.local.symbol_id())
                        }
                        oxc_ast::ast::ImportDeclarationSpecifier::ImportNamespaceSpecifier(s) => {
                            syms.push(s.local.symbol_id())
                        }
                    }
                }
            }
            (syms, false, true)
        }
        Statement::ExportDeclaration(exp) => {
            match &exp.declaration {
                Declaration::FunctionDeclaration(f) => {
                    if let Some(id) = &f.id {
                        syms.push(id.symbol_id());
                    }
                }
                Declaration::VariableDeclaration(v) => {
                    for d in &v.declarations {
                        collect_binding_syms(&d.id, &mut syms);
                    }
                }
                Declaration::ClassDeclaration(c) => {
                    if let Some(id) = &c.id {
                        syms.push(id.symbol_id());
                    }
                }
                _ => {}
            }
            (syms, false, true)
        }
        Statement::ExportNamedDeclaration(_)
        | Statement::ExportDefaultDeclaration(_)
        | Statement::ExportAllDeclaration(_) => (syms, false, true),
        _ => (syms, false, false),
    }
}

// ---------------------------------------------------------------------------
// 3. Zero-Config Lazy Route Call Detection (`__mx_lazy_import` / `__mx_lazy`)
// ---------------------------------------------------------------------------

struct LazyRouteCall {
    call_span: Span,
    factory_span: Span,
    route_slug: String,
    factory_src: String,
    /// Captured local variables from enclosing non-root scopes: `(SymbolId, name)`
    captured_locals: Vec<(SymbolId, String)>,
    /// Top-level `SymbolId`s referenced directly inside the factory expression
    top_refs: BTreeSet<SymbolId>,
}

fn is_mx_lazy_name(name: &str) -> bool {
    name == "__mx_lazy"
        || name == "__mx_lazy_import"
        || name.ends_with("__mx__lazy")
        || name.ends_with("__mx__lazy__import")
        || name.ends_with("10__mx__lazy")
        || name.ends_with("17__mx__lazy__import")
}

struct LazyFactoryScan<'s> {
    scoping: &'s Scoping,
    top_syms: &'s HashSet<SymbolId>,
    root_scope: ScopeId,
    factory_scopes: HashSet<ScopeId>,
    captured_locals: BTreeMap<usize, (SymbolId, String)>,
    top_refs: BTreeSet<SymbolId>,
    has_disqualifier: bool,
}

impl<'a> Visit<'a> for LazyFactoryScan<'_> {
    fn visit_function(&mut self, func: &oxc_ast::ast::Function<'a>, flags: ScopeFlags) {
        if let Some(sid) = func.scope_id.get() {
            self.factory_scopes.insert(sid);
        }
        walk::walk_function(self, func, flags);
    }

    fn visit_arrow_function_expression(&mut self, arrow: &oxc_ast::ast::ArrowFunctionExpression<'a>) {
        if let Some(sid) = arrow.scope_id.get() {
            self.factory_scopes.insert(sid);
        }
        walk::walk_arrow_function_expression(self, arrow);
    }

    fn visit_block_statement(&mut self, block: &oxc_ast::ast::BlockStatement<'a>) {
        if let Some(sid) = block.scope_id.get() {
            self.factory_scopes.insert(sid);
        }
        walk::walk_block_statement(self, block);
    }

    fn visit_this_expression(&mut self, _: &oxc_ast::ast::ThisExpression) {
        self.has_disqualifier = true;
    }

    fn visit_identifier_reference(&mut self, id: &IdentifierReference<'a>) {
        let r = self.scoping.get_reference(id.reference_id());
        let Some(sym) = r.symbol_id() else {
            return;
        };
        if self.top_syms.contains(&sym) {
            if r.is_write() {
                self.has_disqualifier = true;
            }
            self.top_refs.insert(sym);
            return;
        }
        let decl_scope = self.scoping.symbol_scope_id(sym);
        if decl_scope != self.root_scope && !self.factory_scopes.contains(&decl_scope) {
            // Captured local variable from an enclosing function!
            if r.is_write() {
                // Mutating a captured outer local across module boundary is unsafe; bail out.
                self.has_disqualifier = true;
            } else {
                self.captured_locals
                    .entry(sym.index())
                    .or_insert_with(|| (sym, self.scoping.symbol_name(sym).to_owned()));
            }
        }
    }
}

struct LazyCallFinder<'s> {
    source: &'s str,
    scoping: &'s Scoping,
    top_syms: &'s HashSet<SymbolId>,
    calls: Vec<LazyRouteCall>,
}

impl<'a> Visit<'a> for LazyCallFinder<'_> {
    fn visit_call_expression(&mut self, call: &CallExpression<'a>) {
        if !call.optional && call.arguments.len() == 2 {
            if let Expression::Identifier(callee_id) = call.callee.without_parentheses() {
                if is_mx_lazy_name(callee_id.name.as_str()) {
                    if let (Some(a0), Some(a1)) = (
                        call.arguments[0].as_expression(),
                        call.arguments[1].as_expression(),
                    ) {
                        if let Expression::StringLiteral(lit) = a0.without_parentheses() {
                            if let Some(route_name) = lit.value.as_str() {
                                let factory_expr = a1.without_parentheses();
                                let is_fn_like = matches!(
                                    factory_expr,
                                    Expression::ArrowFunctionExpression(_)
                                        | Expression::FunctionExpression(_)
                                        | Expression::Identifier(_)
                                );
                                if is_fn_like {
                                    let mut scan = LazyFactoryScan {
                                        scoping: self.scoping,
                                        top_syms: self.top_syms,
                                        root_scope: self.scoping.root_scope_id(),
                                        factory_scopes: HashSet::new(),
                                        captured_locals: BTreeMap::new(),
                                        top_refs: BTreeSet::new(),
                                        has_disqualifier: false,
                                    };
                                    scan.visit_expression(factory_expr);
                                    if !scan.has_disqualifier {
                                        let factory_src =
                                            factory_expr.span().source_text(self.source).to_owned();
                                        let captured_locals: Vec<(SymbolId, String)> =
                                            scan.captured_locals.into_values().collect();
                                        self.calls.push(LazyRouteCall {
                                            call_span: call.span,
                                            factory_span: a1.span(),
                                            route_slug: sanitize_chunk_slug(route_name),
                                            factory_src,
                                            captured_locals,
                                            top_refs: scan.top_refs,
                                        });
                                        return;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        walk::walk_call_expression(self, call);
    }
}

// ---------------------------------------------------------------------------
// 4. Tarjan's Strongly Connected Components (for guaranteed DAG chunks)
// ---------------------------------------------------------------------------

fn tarjan_scc(n: usize, adj: &[BTreeSet<usize>]) -> Vec<Vec<usize>> {
    struct State<'a> {
        adj: &'a [BTreeSet<usize>],
        index: usize,
        indices: Vec<Option<usize>>,
        lowlink: Vec<usize>,
        on_stack: Vec<bool>,
        stack: Vec<usize>,
        sccs: Vec<Vec<usize>>,
    }
    fn dfs(v: usize, st: &mut State<'_>) {
        st.indices[v] = Some(st.index);
        st.lowlink[v] = st.index;
        st.index += 1;
        st.stack.push(v);
        st.on_stack[v] = true;
        for &w in &st.adj[v] {
            if st.indices[w].is_none() {
                dfs(w, st);
                st.lowlink[v] = st.lowlink[v].min(st.lowlink[w]);
            } else if st.on_stack[w] {
                st.lowlink[v] = st.lowlink[v].min(st.indices[w].unwrap());
            }
        }
        if st.lowlink[v] == st.indices[v].unwrap() {
            let mut comp = Vec::new();
            while let Some(w) = st.stack.pop() {
                st.on_stack[w] = false;
                comp.push(w);
                if w == v {
                    break;
                }
            }
            st.sccs.push(comp);
        }
    }
    let mut st = State {
        adj,
        index: 0,
        indices: vec![None; n],
        lowlink: vec![0; n],
        on_stack: vec![false; n],
        stack: Vec::new(),
        sccs: Vec::new(),
    };
    for v in 0..n {
        if st.indices[v].is_none() {
            dfs(v, &mut st);
        }
    }
    st.sccs
}

// ---------------------------------------------------------------------------
// 5. Main zero-config splitter entry point
// ---------------------------------------------------------------------------

/// Splits a whole-program-optimized Web ESM bundle into:
/// - On-demand lazy route chunks (`route-<slug>.<hash8>.js`) for any `__mx_lazy` / `__mx_lazy_import` calls,
/// - Zero-config static vendor/module chunks (`chunk-<mod>.<hash8>.js`) for large Web apps (>= 350 KB),
/// - And the entry chunk (`entry_code`) minified with `oxc_minifier`.
///
/// Returns `Ok(None)` when the bundle is small and has no lazy route markers (caller should
/// proceed with normal single-file minification).
pub fn split_web_esm(
    source: &str,
    filename: &str,
    minify: bool,
    emit_sourcemap: bool,
) -> Result<Option<SplitResult>, String> {
    split_esm_impl(source, filename, minify, emit_sourcemap, true)
}

/// Splits an ESM bundle (e.g. Node/Bun) ONLY for explicit `__mx_lazy_import` / `__mx_lazy`
/// routes, without automatic static vendor chunking.
pub fn split_esm_lazy_only(
    source: &str,
    filename: &str,
    minify: bool,
    emit_sourcemap: bool,
) -> Result<Option<SplitResult>, String> {
    split_esm_impl(source, filename, minify, emit_sourcemap, false)
}

fn split_esm_impl(
    source: &str,
    filename: &str,
    minify: bool,
    emit_sourcemap: bool,
    allow_static_split: bool,
) -> Result<Option<SplitResult>, String> {
    let source_type = SourceType::mjs();
    let allocator = Allocator::default();
    let parsed = Parser::new(&allocator, source, source_type).parse();
    if let Some(err) = parsed.diagnostics.errors().next() {
        return Err(format!("js split parse error in '{filename}': {err}"));
    }
    let program: &Program<'_> = &parsed.program;
    let scoping = SemanticBuilder::new().build(program).semantic.into_scoping();

    // 1. Inventory top-level statements and declared symbols
    let mut top_syms: HashSet<SymbolId> = HashSet::new();
    let mut sym_to_stmt: HashMap<SymbolId, usize> = HashMap::new();
    let mut raw_stmts: Vec<(Span, Vec<SymbolId>, bool, bool)> =
        Vec::with_capacity(program.body.len());

    for (idx, stmt) in program.body.iter().enumerate() {
        let (syms, is_fn, is_imp_exp) = collect_stmt_declared_syms(stmt);
        for &s in &syms {
            top_syms.insert(s);
            sym_to_stmt.insert(s, idx);
        }
        raw_stmts.push((stmt.span(), syms, is_fn, is_imp_exp));
    }

    // 2. Find zero-config lazy route markers (`__mx_lazy_import` / `__mx_lazy`)
    let mut lazy_finder = LazyCallFinder {
        source,
        scoping: &scoping,
        top_syms: &top_syms,
        calls: Vec::new(),
    };
    lazy_finder.visit_program(program);
    let lazy_calls = lazy_finder.calls;

    // Bail out early if small bundle AND no lazy route calls
    if lazy_calls.is_empty() && source.len() < AUTO_SPLIT_MIN_TOTAL_BYTES {
        return Ok(None);
    }

    // Skip lazy factory spans when computing eager statement references
    let lazy_skip_spans: Vec<(u32, u32)> = lazy_calls
        .iter()
        .map(|c| (c.factory_span.start, c.factory_span.end))
        .collect();

    // 3. Collect exact top-level references & writes per statement
    let mut stmts: Vec<TopStmtInfo> = Vec::with_capacity(program.body.len());
    for (idx, stmt) in program.body.iter().enumerate() {
        let (span, declared_syms, is_fn_decl, is_import_or_export) = raw_stmts[idx].clone();
        let mut ref_col = TopRefCollector {
            scoping: &scoping,
            top_syms: &top_syms,
            skip_spans: &lazy_skip_spans,
            refs: BTreeSet::new(),
            writes: BTreeSet::new(),
            has_eval_or_with: false,
        };
        ref_col.visit_statement(stmt);
        if ref_col.has_eval_or_with {
            return Ok(None);
        }
        for &s in &declared_syms {
            ref_col.refs.remove(&s);
        }
        let module_hint = declared_syms
            .first()
            .and_then(|&s| decode_mbt_module(scoping.symbol_name(s)));
        stmts.push(TopStmtInfo {
            idx,
            span,
            is_fn_decl,
            is_import_or_export,
            module_hint,
            refs: ref_col.refs,
            writes: ref_col.writes,
        });
    }

    // 4. Compute lazy route exclusive subgraphs (Mode 1)
    // Eager roots: all non-function top-level statements (vars, main IIFE, imports/exports)
    let mut eager_reachable: HashSet<usize> = HashSet::new();
    let mut q: VecDeque<usize> = VecDeque::new();
    for st in &stmts {
        if !st.is_fn_decl {
            // Exception: pure non-mutated vars whose symbol is ONLY used by lazy routes can
            // become lazy too if we seed from side-effectful / main / export statements.
            // To be 100% side-effect safe, seed eager from imports/exports, ExpressionStatements,
            // and any non-lazy VariableDeclaration whose initializer isn't a pure literal/fn.
            let is_side_effect_root = st.is_import_or_export
                || matches!(program.body[st.idx], Statement::ExpressionStatement(_))
                || !matches!(program.body[st.idx], Statement::VariableDeclaration(_));
            if is_side_effect_root && eager_reachable.insert(st.idx) {
                q.push_back(st.idx);
            }
        }
    }
    // Also mark any `var` referenced by eager code as eager via BFS
    while let Some(cur) = q.pop_front() {
        for &sym in &stmts[cur].refs {
            if let Some(&target_idx) = sym_to_stmt.get(&sym) {
                if eager_reachable.insert(target_idx) {
                    q.push_back(target_idx);
                }
            }
        }
    }

    // For each lazy call, BFS from its factory's `top_refs`
    let mut route_reachable: Vec<HashSet<usize>> = Vec::with_capacity(lazy_calls.len());
    for lc in &lazy_calls {
        let mut vis = HashSet::new();
        let mut rq = VecDeque::new();
        for &sym in &lc.top_refs {
            if let Some(&tidx) = sym_to_stmt.get(&sym) {
                if vis.insert(tidx) {
                    rq.push_back(tidx);
                }
            }
        }
        while let Some(cur) = rq.pop_front() {
            for &sym in &stmts[cur].refs {
                if let Some(&tidx) = sym_to_stmt.get(&sym) {
                    if vis.insert(tidx) {
                        rq.push_back(tidx);
                    }
                }
            }
        }
        route_reachable.push(vis);
    }

    // Group lazy calls by `route_slug` so multiple calls to `"settings"` share one route chunk
    let mut route_slugs: Vec<String> = Vec::new();
    let mut route_slug_to_idx: HashMap<String, usize> = HashMap::new();
    for lc in &lazy_calls {
        if !route_slug_to_idx.contains_key(&lc.route_slug) {
            let ridx = route_slugs.len();
            route_slug_to_idx.insert(lc.route_slug.clone(), ridx);
            route_slugs.push(lc.route_slug.clone());
        }
    }
    let mut merged_route_reach: Vec<HashSet<usize>> = vec![HashSet::new(); route_slugs.len()];
    for (ci, lc) in lazy_calls.iter().enumerate() {
        let ridx = route_slug_to_idx[&lc.route_slug];
        merged_route_reach[ridx].extend(&route_reachable[ci]);
    }

    // Assign exclusive lazy statements (`stmt_idx -> route_idx`)
    let mut stmt_lazy_owner: HashMap<usize, usize> = HashMap::new();
    for st in &stmts {
        if eager_reachable.contains(&st.idx) || st.is_import_or_export {
            continue;
        }
        // Only move functions or pure variable declarations into lazy chunks
        if !st.is_fn_decl && !matches!(program.body[st.idx], Statement::VariableDeclaration(_)) {
            continue;
        }
        let mut owners = Vec::new();
        for (ridx, reach) in merged_route_reach.iter().enumerate() {
            if reach.contains(&st.idx) {
                owners.push(ridx);
            }
        }
        if owners.len() == 1 {
            stmt_lazy_owner.insert(st.idx, owners[0]);
        }
    }

    // 5. Assign static chunks for all non-lazy statements (Mode 2)
    // Determine app module from top-level ExpressionStatements (main IIFE) references
    let mut app_mod_votes: HashMap<String, usize> = HashMap::new();
    for st in &stmts {
        if matches!(program.body[st.idx], Statement::ExpressionStatement(_)) {
            for &sym in &st.refs {
                if let Some(&tidx) = sym_to_stmt.get(&sym) {
                    if let Some(m) = &stmts[tidx].module_hint {
                        *app_mod_votes.entry(m.clone()).or_insert(0) += 1;
                    }
                }
            }
        }
    }
    const KNOWN_FRAMEWORK_MODS: &[&str] = &[
        "opraying/ui",
        "opraying/ui-host",
        "opraying/ui-kit",
        "opraying/ui-native",
        "opraying/tailwind",
        "opraying/taffy",
        "opraying/reconciler",
        "opraying/reactive",
        "opraying/fabric",
        "opraying/devtools",
        "opraying/colors",
        "opraying/concurrent",
        "opraying/js",
        "opraying/effect",
    ];
    let app_module: Option<String> = app_mod_votes
        .iter()
        .filter(|(m, _)| !KNOWN_FRAMEWORK_MODS.contains(&m.as_str()))
        .max_by_key(|(_, &c)| c)
        .map(|(m, _)| m.clone());

    // Measure post-ICF FunctionDeclaration bytes per vendor module
    let mut mod_fn_bytes: HashMap<String, usize> = HashMap::new();
    for st in &stmts {
        if stmt_lazy_owner.contains_key(&st.idx) || !st.is_fn_decl {
            continue;
        }
        if let Some(m) = &st.module_hint {
            if app_module.as_deref() != Some(m.as_str()) {
                *mod_fn_bytes.entry(m.clone()).or_insert(0) += (st.span.end - st.span.start) as usize;
            }
        }
    }

    let mut static_chunk_names: Vec<String> = vec!["entry".to_owned(), "core".to_owned()];
    let mut mod_to_chunk: HashMap<String, usize> = HashMap::new();
    if allow_static_split && source.len() >= AUTO_SPLIT_MIN_TOTAL_BYTES {
        let mut big_mods: Vec<(String, usize)> = mod_fn_bytes
            .into_iter()
            .filter(|(_, b)| *b >= AUTO_SPLIT_MIN_MODULE_BYTES)
            .collect();
        big_mods.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
        for (m, _) in big_mods {
            let short = m.split('/').last().unwrap_or(&m);
            let slug = sanitize_chunk_slug(short);
            if slug != "entry" && slug != "core" {
                let cid = static_chunk_names.len();
                static_chunk_names.push(slug);
                mod_to_chunk.insert(m, cid);
            }
        }
    }

    // If neither lazy routes NOR static vendor chunks were discovered, keep single-file
    if lazy_calls.is_empty() && static_chunk_names.len() <= 2 {
        return Ok(None);
    }

    // Initial static chunk assignment:
    //   0 = "entry" (imports/exports, main IIFE, lazy-call hosts, app module statements)
    //   1 = "core"  (core/runtime + shared vars)
    //   2.. = big vendor modules (`tailwind`, `ui-kit`, `taffy`, ...)
    let mut stmt_chunk: Vec<Option<usize>> = vec![None; stmts.len()];
    for st in &stmts {
        if stmt_lazy_owner.contains_key(&st.idx) {
            continue;
        }
        if !allow_static_split {
            // Lazy-only mode (Node/Bun ESM): keep all non-lazy code in `entry` initially;
            // Soundness Rule 2 below moves ONLY symbols shared with lazy routes into `core`.
            stmt_chunk[st.idx] = Some(0);
            continue;
        }
        let hosts_lazy_call = lazy_calls
            .iter()
            .any(|lc| lc.call_span.start >= st.span.start && lc.call_span.end <= st.span.end);
        if hosts_lazy_call
            || st.is_import_or_export
            || matches!(program.body[st.idx], Statement::ExpressionStatement(_))
        {
            stmt_chunk[st.idx] = Some(0); // entry
        } else if let Some(m) = &st.module_hint {
            if app_module.as_deref() == Some(m.as_str()) {
                stmt_chunk[st.idx] = Some(0); // entry
            } else if let Some(&cid) = mod_to_chunk.get(m) {
                stmt_chunk[st.idx] = Some(cid);
            } else {
                stmt_chunk[st.idx] = Some(1); // core
            }
        } else {
            stmt_chunk[st.idx] = Some(1); // core
        }
    }

    // Fixed-point specialization pull: move any `core` (chunk 1) function/var specialization
    // (e.g. `Map[K, TailwindType]::get`, `Eq::not_equal[TailwindType]`, or vendor-only const
    // tables) that references a single vendor chunk `cid >= 2` into that vendor chunk `cid`
    // so generic stdlib specializations don't create artificial `core <-> vendor` SCC cycles!
    loop {
        let mut pulled = false;
        for st in &stmts {
            if stmt_chunk[st.idx] != Some(1) || st.is_import_or_export {
                continue;
            }
            if !st.is_fn_decl
                && !matches!(program.body[st.idx], Statement::VariableDeclaration(_))
            {
                continue;
            }
            // Skip global Error reflection table (`_M0FP15Error...`) so it stays in `core`
            if let Some(&first_sym) = raw_stmts[st.idx].1.first() {
                if scoping.symbol_name(first_sym).starts_with("_M0FP15Error") {
                    continue;
                }
            }
            let mut vendor_targets: BTreeSet<usize> = BTreeSet::new();
            for &sym in &st.refs {
                if let Some(&tidx) = sym_to_stmt.get(&sym) {
                    if let Some(dst_c) = stmt_chunk[tidx] {
                        if dst_c >= 2 {
                            vendor_targets.insert(dst_c);
                        }
                    }
                }
            }
            if vendor_targets.len() == 1 {
                let target_vendor = *vendor_targets.iter().next().unwrap();
                stmt_chunk[st.idx] = Some(target_vendor);
                pulled = true;
            }
        }
        if !pulled {
            break;
        }
    }

    // Demote any leaf constant / helper (in `entry` or a vendor chunk `cid >= 2`) that is
    // referenced by at least one OTHER chunk AND does not itself reference any non-`core`
    // chunk down into `core` (chunk 1). This eliminates artificial cross-vendor cycles
    // created when `const_pool_dedup` picks a single canonical constant shared across modules
    // (e.g. `StringView("", 0, 0)` shared by `core`, `tailwind`, and `ui-kit`).
    loop {
        let mut demoted = false;
        let mut external_ref_stmts: HashSet<usize> = HashSet::new();
        for st in &stmts {
            let Some(src_c) = stmt_chunk[st.idx] else {
                continue;
            };
            for &sym in &st.refs {
                if let Some(&tidx) = sym_to_stmt.get(&sym) {
                    if let Some(dst_c) = stmt_chunk[tidx] {
                        if dst_c != 1 && dst_c != src_c {
                            external_ref_stmts.insert(tidx);
                        }
                    }
                }
            }
        }
        for tidx in external_ref_stmts {
            if stmts[tidx].is_import_or_export
                || matches!(program.body[tidx], Statement::ExpressionStatement(_))
            {
                continue;
            }
            let hosts_lazy = lazy_calls.iter().any(|lc| {
                lc.call_span.start >= stmts[tidx].span.start
                    && lc.call_span.end <= stmts[tidx].span.end
            });
            if hosts_lazy {
                continue;
            }
            let refs_non_core = stmts[tidx].refs.iter().any(|sym| {
                sym_to_stmt
                    .get(sym)
                    .and_then(|&d| stmt_chunk[d])
                    .is_some_and(|c| c != 1)
            });
            if !refs_non_core {
                stmt_chunk[tidx] = Some(1);
                demoted = true;
            }
        }
        if !demoted {
            break;
        }
    }

    // Enforce Soundness Rule 1:
    // Any symbol written by a statement in another chunk MUST live in the same chunk as its writer(s)
    // (ESM imported bindings are read-only!). Pull any cross-chunk mutated symbol + its writers together
    // into `core` (or `entry` if written by `entry`).
    for st in &stmts {
        let Some(writer_chunk) = stmt_chunk[st.idx] else {
            continue;
        };
        for &wsym in &st.writes {
            if let Some(&decl_idx) = sym_to_stmt.get(&wsym) {
                if let Some(decl_chunk) = stmt_chunk[decl_idx] {
                    if decl_chunk != writer_chunk {
                        // Move non-entry writer/decl into core, or if entry writes it, move decl to entry
                        if writer_chunk == 0 {
                            stmt_chunk[decl_idx] = Some(0);
                        } else {
                            stmt_chunk[decl_idx] = Some(1);
                            stmt_chunk[st.idx] = Some(1);
                        }
                    }
                }
            }
        }
    }

    // Enforce Soundness Rule 2:
    // Nothing in a non-entry static chunk (or lazy chunk!) may import from `entry` (chunk 0)!
    // Any statement in `entry` that is referenced by a non-entry static chunk or lazy chunk
    // moves to `core` (chunk 1) — UNLESS it's an `ImportDeclaration`/export/`ExpressionStatement`
    // (in which case the referencing chunk merges into `entry`).
    loop {
        let mut changed = false;
        // Check lazy chunks' refs into `entry`
        for (ridx, _) in route_slugs.iter().enumerate() {
            let mut refs_to_entry = Vec::new();
            for st in &stmts {
                if stmt_lazy_owner.get(&st.idx) == Some(&ridx) {
                    for &sym in &st.refs {
                        if let Some(&tidx) = sym_to_stmt.get(&sym) {
                            if stmt_chunk[tidx] == Some(0) {
                                refs_to_entry.push(tidx);
                            }
                        }
                    }
                }
            }
            for lc in &lazy_calls {
                if route_slug_to_idx[&lc.route_slug] == ridx {
                    for &sym in &lc.top_refs {
                        if let Some(&tidx) = sym_to_stmt.get(&sym) {
                            if stmt_chunk[tidx] == Some(0) {
                                refs_to_entry.push(tidx);
                            }
                        }
                    }
                }
            }
            for tidx in refs_to_entry {
                let hosts_lazy = lazy_calls.iter().any(|lc| {
                    lc.call_span.start >= stmts[tidx].span.start
                        && lc.call_span.end <= stmts[tidx].span.end
                });
                if !hosts_lazy
                    && !stmts[tidx].is_import_or_export
                    && !matches!(program.body[tidx], Statement::ExpressionStatement(_))
                {
                    stmt_chunk[tidx] = Some(1);
                    changed = true;
                }
            }
        }

        // Check static non-entry chunks' refs into `entry`
        for st in &stmts {
            let Some(cid) = stmt_chunk[st.idx] else {
                continue;
            };
            if cid == 0 {
                continue;
            }
            for &sym in &st.refs {
                if let Some(&tidx) = sym_to_stmt.get(&sym) {
                    if stmt_chunk[tidx] == Some(0) {
                        if !stmts[tidx].is_import_or_export
                            && !matches!(program.body[tidx], Statement::ExpressionStatement(_))
                        {
                            stmt_chunk[tidx] = Some(1);
                            changed = true;
                        } else {
                            // Cannot move import/export out of entry -> move referencing stmt to entry
                            stmt_chunk[st.idx] = Some(0);
                            changed = true;
                            break;
                        }
                    }
                }
            }
        }
        if !changed {
            break;
        }
    }

    // Enforce Soundness Rule 3 (Tarjan's SCC over static chunks -> guaranteed strict DAG!):
    // Build chunk dependency graph: `A -> B` means chunk `A` imports a symbol from chunk `B`.
    // Merge any mutually-dependent static chunks into a single chunk (preferring lowest chunk id).
    let n_chunks = static_chunk_names.len();
    let mut chunk_adj: Vec<BTreeSet<usize>> = vec![BTreeSet::new(); n_chunks];
    for st in &stmts {
        let Some(src_c) = stmt_chunk[st.idx] else {
            continue;
        };
        for &sym in &st.refs {
            if let Some(&tidx) = sym_to_stmt.get(&sym) {
                if let Some(dst_c) = stmt_chunk[tidx] {
                    if dst_c != src_c {
                        chunk_adj[src_c].insert(dst_c);
                    }
                }
            }
        }
    }
    let sccs = tarjan_scc(n_chunks, &chunk_adj);
    let mut chunk_remap: Vec<usize> = (0..n_chunks).collect();
    for comp in sccs {
        if comp.len() > 1 {
            // Prefer keeping `entry` (0) separate unless forced; otherwise merge into smallest id
            let target = *comp.iter().min().unwrap();
            for c in comp {
                chunk_remap[c] = target;
            }
        }
    }
    for slot in &mut stmt_chunk {
        if let Some(c) = *slot {
            *slot = Some(chunk_remap[c]);
        }
    }

    // Re-check after SCC collapse: if every non-lazy statement collapsed into chunk 0 and no lazy chunks exist, bail out!
    let active_static_chunks: BTreeSet<usize> = stmt_chunk.iter().flatten().copied().collect();
    if lazy_calls.is_empty() && active_static_chunks.len() <= 1 {
        return Ok(None);
    }

    // Ensure non-entry chunks don't have any remaining reference to `entry` (chunk 0)
    // (could happen if an SCC collapsed into 0). Verify acyclicity cleanly!
    let mut final_adj: HashMap<usize, BTreeSet<usize>> = HashMap::new();
    for &c in &active_static_chunks {
        final_adj.insert(c, BTreeSet::new());
    }
    for st in &stmts {
        let Some(src_c) = stmt_chunk[st.idx] else {
            continue;
        };
        for &sym in &st.refs {
            if let Some(&tidx) = sym_to_stmt.get(&sym) {
                if let Some(dst_c) = stmt_chunk[tidx] {
                    if dst_c != src_c {
                        final_adj.entry(src_c).or_default().insert(dst_c);
                    }
                }
            }
        }
    }
    // If any non-entry chunk still depends on `entry` (0), bail out cleanly to single-file
    if active_static_chunks
        .iter()
        .any(|&c| c != 0 && final_adj.get(&c).is_some_and(|deps| deps.contains(&0)))
    {
        return Ok(None);
    }

    // Topological order of static chunks (dependencies BEFORE dependents, `entry` (0) LAST!)
    let mut topo: Vec<usize> = Vec::new();
    let mut visited: HashSet<usize> = HashSet::new();
    let mut temp_mark: HashSet<usize> = HashSet::new();
    fn topo_visit(
        c: usize,
        adj: &HashMap<usize, BTreeSet<usize>>,
        visited: &mut HashSet<usize>,
        temp_mark: &mut HashSet<usize>,
        out: &mut Vec<usize>,
    ) -> bool {
        if visited.contains(&c) {
            return true;
        }
        if !temp_mark.insert(c) {
            return false; // cycle detected
        }
        if let Some(deps) = adj.get(&c) {
            for &d in deps {
                if !topo_visit(d, adj, visited, temp_mark, out) {
                    return false;
                }
            }
        }
        temp_mark.remove(&c);
        visited.insert(c);
        out.push(c);
        true
    }
    for &c in &active_static_chunks {
        if !topo_visit(c, &final_adj, &mut visited, &mut temp_mark, &mut topo) {
            return Ok(None);
        }
    }

    // 6. Compute exact cross-chunk export lists and compact 1–2 char aliases per static chunk
    let mut exported_syms_by_chunk: HashMap<usize, BTreeSet<SymbolId>> = HashMap::new();
    // From static chunks
    for st in &stmts {
        let Some(src_c) = stmt_chunk[st.idx] else {
            continue;
        };
        for &sym in &st.refs {
            if let Some(&tidx) = sym_to_stmt.get(&sym) {
                if let Some(dst_c) = stmt_chunk[tidx] {
                    if dst_c != src_c {
                        exported_syms_by_chunk.entry(dst_c).or_default().insert(sym);
                    }
                }
            }
        }
    }
    // From lazy route chunks (both exclusive stmts and factory expressions)
    for (ridx, _) in route_slugs.iter().enumerate() {
        for st in &stmts {
            if stmt_lazy_owner.get(&st.idx) == Some(&ridx) {
                for &sym in &st.refs {
                    if let Some(&tidx) = sym_to_stmt.get(&sym) {
                        if let Some(dst_c) = stmt_chunk[tidx] {
                            exported_syms_by_chunk.entry(dst_c).or_default().insert(sym);
                        }
                    }
                }
            }
        }
        for lc in &lazy_calls {
            if route_slug_to_idx[&lc.route_slug] == ridx {
                for &sym in &lc.top_refs {
                    if let Some(&tidx) = sym_to_stmt.get(&sym) {
                        if let Some(dst_c) = stmt_chunk[tidx] {
                            exported_syms_by_chunk.entry(dst_c).or_default().insert(sym);
                        }
                    }
                }
            }
        }
    }

    // Assign compact deterministic export aliases per chunk
    let mut chunk_sym_alias: HashMap<(usize, SymbolId), String> = HashMap::new();
    for (&cid, syms) in &exported_syms_by_chunk {
        for (i, &sym) in syms.iter().enumerate() {
            chunk_sym_alias.insert((cid, sym), short_export_alias(i));
        }
    }

    // 7. Emit non-entry static chunks in topological DAG order (so content hashes resolve cleanly!)
    let mut chunk_file_names: HashMap<usize, String> = HashMap::new();
    let mut extra_chunks: Vec<EmittedChunk> = Vec::new();

    for &cid in &topo {
        if cid == 0 {
            continue; // entry emitted last after lazy chunks too
        }
        let mut imports_by_dep: BTreeMap<usize, BTreeSet<SymbolId>> = BTreeMap::new();
        let mut body_parts: Vec<&str> = Vec::new();
        for st in &stmts {
            if stmt_chunk[st.idx] != Some(cid) {
                continue;
            }
            body_parts.push(&source[st.span.start as usize..st.span.end as usize]);
            for &sym in &st.refs {
                if let Some(&tidx) = sym_to_stmt.get(&sym) {
                    if let Some(dst_c) = stmt_chunk[tidx] {
                        if dst_c != cid {
                            imports_by_dep.entry(dst_c).or_default().insert(sym);
                        }
                    }
                }
            }
        }
        if body_parts.is_empty() {
            continue;
        }
        let mut chunk_src = String::new();
        for (dep_c, syms) in imports_by_dep {
            let dep_file = chunk_file_names
                .get(&dep_c)
                .ok_or_else(|| format!("js split: missing emitted dep chunk {dep_c}"))?;
            let spec_list: Vec<String> = syms
                .iter()
                .map(|&s| {
                    let alias = &chunk_sym_alias[&(dep_c, s)];
                    let local = scoping.symbol_name(s);
                    format!("{alias} as {local}")
                })
                .collect();
            chunk_src.push_str(&format!(
                "import {{ {} }} from \"./{dep_file}\";\n",
                spec_list.join(", ")
            ));
        }
        for part in body_parts {
            chunk_src.push_str(part);
            chunk_src.push('\n');
        }
        if let Some(exp_syms) = exported_syms_by_chunk.get(&cid) {
            if !exp_syms.is_empty() {
                let spec_list: Vec<String> = exp_syms
                    .iter()
                    .map(|&s| {
                        let local = scoping.symbol_name(s);
                        let alias = &chunk_sym_alias[&(cid, s)];
                        format!("{local} as {alias}")
                    })
                    .collect();
                chunk_src.push_str(&format!("export {{ {} }};\n", spec_list.join(", ")));
            }
        }

        let chunk_label = &static_chunk_names[cid];
        let tmp_name = format!("chunk-{chunk_label}.mjs");
        let (final_code, final_map) = if minify {
            // Internal/core properties were ALREADY mangled globally before split!
            run_oxc_minify(&chunk_src, &tmp_name, emit_sourcemap, true, false, &[])?
        } else {
            (chunk_src, None)
        };
        let hash8 = sha256_hex8(&final_code);
        let hashed_name = format!("chunk-{chunk_label}.{hash8}.js");
        chunk_file_names.insert(cid, hashed_name.clone());
        extra_chunks.push(EmittedChunk {
            file_name: hashed_name,
            code: final_code,
            map: final_map,
            is_lazy: false,
        });
    }

    // 8. Emit lazy route chunks (`route-<slug>.<hash8>.js`, `is_lazy: true`)
    // Each call site gets a deterministic export name (`r0`, `r1`, ... or `default` when 1 call site)
    let mut lazy_call_rewrites: Vec<Edit> = Vec::new();
    let mut lazy_chunks_emitted = 0usize;

    for (ridx, slug) in route_slugs.iter().enumerate() {
        let calls_for_route: Vec<(usize, &LazyRouteCall)> = lazy_calls
            .iter()
            .enumerate()
            .filter(|(_, lc)| route_slug_to_idx[&lc.route_slug] == ridx)
            .collect();
        if calls_for_route.is_empty() {
            continue;
        }
        let mut imports_by_dep: BTreeMap<usize, BTreeSet<SymbolId>> = BTreeMap::new();
        let mut body_parts: Vec<&str> = Vec::new();
        for st in &stmts {
            if stmt_lazy_owner.get(&st.idx) == Some(&ridx) {
                body_parts.push(&source[st.span.start as usize..st.span.end as usize]);
                for &sym in &st.refs {
                    if let Some(&tidx) = sym_to_stmt.get(&sym) {
                        if let Some(dst_c) = stmt_chunk[tidx] {
                            imports_by_dep.entry(dst_c).or_default().insert(sym);
                        }
                    }
                }
            }
        }
        for (_, lc) in &calls_for_route {
            for &sym in &lc.top_refs {
                if let Some(&tidx) = sym_to_stmt.get(&sym) {
                    if let Some(dst_c) = stmt_chunk[tidx] {
                        imports_by_dep.entry(dst_c).or_default().insert(sym);
                    }
                }
            }
        }

        let mut route_src = String::new();
        for (dep_c, syms) in imports_by_dep {
            let Some(dep_file) = chunk_file_names.get(&dep_c) else {
                // Lazy route still depends on `entry` (chunk 0) — bail cleanly to single-file.
                return Ok(None);
            };
            let spec_list: Vec<String> = syms
                .iter()
                .map(|&s| {
                    let alias = &chunk_sym_alias[&(dep_c, s)];
                    let local = scoping.symbol_name(s);
                    format!("{alias} as {local}")
                })
                .collect();
            route_src.push_str(&format!(
                "import {{ {} }} from \"./{dep_file}\";\n",
                spec_list.join(", ")
            ));
        }
        for part in body_parts {
            route_src.push_str(part);
            route_src.push('\n');
        }
        for (slot, (_, lc)) in calls_for_route.iter().enumerate() {
            let params: Vec<&str> = lc.captured_locals.iter().map(|(_, n)| n.as_str()).collect();
            let export_name = format!("r{slot}");
            route_src.push_str(&format!(
                "export function {export_name}({}) {{ return ({})(); }}\n",
                params.join(", "),
                lc.factory_src
            ));
        }

        let tmp_name = format!("route-{slug}.mjs");
        let (final_code, final_map) = if minify {
            run_oxc_minify(&route_src, &tmp_name, emit_sourcemap, true, false, &[])?
        } else {
            (route_src, None)
        };
        let hash8 = sha256_hex8(&final_code);
        let hashed_name = format!("route-{slug}.{hash8}.js");
        for (slot, (_, lc)) in calls_for_route.iter().enumerate() {
            let args: Vec<&str> = lc.captured_locals.iter().map(|(_, n)| n.as_str()).collect();
            let export_name = format!("r{slot}");
            lazy_call_rewrites.push(Edit {
                start: lc.call_span.start,
                end: lc.call_span.end,
                text: format!(
                    "import(\"./{hashed_name}\").then((__m) => __m.{export_name}({}))",
                    args.join(", ")
                ),
            });
        }
        extra_chunks.push(EmittedChunk {
            file_name: hashed_name,
            code: final_code,
            map: final_map,
            is_lazy: true,
        });
        lazy_chunks_emitted += 1;
    }

    // 9. Emit entry chunk (chunk 0) importing static chunks and with rewritten lazy `import()` calls
    let mut entry_imports: BTreeMap<usize, BTreeSet<SymbolId>> = BTreeMap::new();
    let mut entry_body = String::new();
    for st in &stmts {
        if stmt_chunk[st.idx] != Some(0) {
            continue;
        }
        // Apply any lazy call rewrites inside this entry statement
        let st_edits: Vec<Edit> = lazy_call_rewrites
            .iter()
            .filter(|e| e.start >= st.span.start && e.end <= st.span.end)
            .map(|e| Edit {
                start: e.start - st.span.start,
                end: e.end - st.span.start,
                text: e.text.clone(),
            })
            .collect();
        let st_src = &source[st.span.start as usize..st.span.end as usize];
        let rewritten = if st_edits.is_empty() {
            st_src.to_owned()
        } else {
            apply_edits(st_src, st_edits)?
        };
        entry_body.push_str(&rewritten);
        entry_body.push('\n');

        for &sym in &st.refs {
            if let Some(&tidx) = sym_to_stmt.get(&sym) {
                if let Some(dst_c) = stmt_chunk[tidx] {
                    if dst_c != 0 {
                        entry_imports.entry(dst_c).or_default().insert(sym);
                    }
                }
            }
        }
    }

    let mut entry_src = String::new();
    for (dep_c, syms) in entry_imports {
        let dep_file = chunk_file_names
            .get(&dep_c)
            .ok_or_else(|| format!("js split: entry missing dep chunk {dep_c}"))?;
        let spec_list: Vec<String> = syms
            .iter()
            .map(|&s| {
                let alias = &chunk_sym_alias[&(dep_c, s)];
                let local = scoping.symbol_name(s);
                format!("{alias} as {local}")
            })
            .collect();
        entry_src.push_str(&format!(
            "import {{ {} }} from \"./{dep_file}\";\n",
            spec_list.join(", ")
        ));
    }
    entry_src.push_str(&entry_body);

    let (entry_code, entry_map) = if minify {
        run_oxc_minify(&entry_src, filename, emit_sourcemap, true, false, &[])?
    } else {
        (entry_src, None)
    };

    // Avoid emitting a tiny trivial wrapper entry chunk when there are no lazy routes
    // and almost all code collapsed into `chunk-core`.
    if lazy_chunks_emitted == 0 && entry_code.len() < 4096 {
        return Ok(None);
    }

    let static_chunks_emitted = extra_chunks.iter().filter(|c| !c.is_lazy).count();
    Ok(Some(SplitResult {
        entry_code,
        entry_map,
        extra_chunks,
        lazy_chunks_emitted,
        static_chunks_emitted,
    }))
}

/// Zero-config lazy route splitting for Hermes script/bytecode (`.jsbundle` -> `.hbc`).
///
/// Extracts exclusive subgraphs for `__mx_lazy_import("route", () => ...)` / `__mx_lazy(...)`
/// into standalone script chunks (`route-<slug>.<hash8>.jsbundle`, compiled to `.hbc` by
/// `Pack/js_runtime.mbt`). Shared helpers needed by lazy chunks are published on
/// `globalThis.__mx_core`, and each lazy chunk registers its route entrypoints on
/// `globalThis.__mx_chunks[file]`. The entry chunk calls `globalThis.__mx_load_chunk(file)`
/// to dynamically load/eval the `.hbc` chunk on demand.
pub fn split_hermes_lazy_routes(
    source: &str,
    filename: &str,
    minify: bool,
    emit_sourcemap: bool,
) -> Result<Option<SplitResult>, String> {
    let source_type = SourceType::mjs();
    let allocator = Allocator::default();
    let parsed = Parser::new(&allocator, source, source_type).parse();
    if let Some(err) = parsed.diagnostics.errors().next() {
        return Err(format!(
            "js split (hermes) parse error in '{filename}': {err}"
        ));
    }
    let program: &Program<'_> = &parsed.program;
    let scoping = SemanticBuilder::new().build(program).semantic.into_scoping();

    let mut top_syms: HashSet<SymbolId> = HashSet::new();
    let mut sym_to_stmt: HashMap<SymbolId, usize> = HashMap::new();
    let mut raw_stmts: Vec<(Span, Vec<SymbolId>, bool, bool)> =
        Vec::with_capacity(program.body.len());

    for (idx, stmt) in program.body.iter().enumerate() {
        let (syms, is_fn, is_imp_exp) = collect_stmt_declared_syms(stmt);
        for &s in &syms {
            top_syms.insert(s);
            sym_to_stmt.insert(s, idx);
        }
        raw_stmts.push((stmt.span(), syms, is_fn, is_imp_exp));
    }

    let mut lazy_finder = LazyCallFinder {
        source,
        scoping: &scoping,
        top_syms: &top_syms,
        calls: Vec::new(),
    };
    lazy_finder.visit_program(program);
    let lazy_calls = lazy_finder.calls;
    if lazy_calls.is_empty() {
        return Ok(None);
    }

    let lazy_skip_spans: Vec<(u32, u32)> = lazy_calls
        .iter()
        .map(|c| (c.factory_span.start, c.factory_span.end))
        .collect();

    let mut stmts: Vec<TopStmtInfo> = Vec::with_capacity(program.body.len());
    for (idx, stmt) in program.body.iter().enumerate() {
        let (span, declared_syms, is_fn_decl, is_import_or_export) = raw_stmts[idx].clone();
        let mut ref_col = TopRefCollector {
            scoping: &scoping,
            top_syms: &top_syms,
            skip_spans: &lazy_skip_spans,
            refs: BTreeSet::new(),
            writes: BTreeSet::new(),
            has_eval_or_with: false,
        };
        ref_col.visit_statement(stmt);
        if ref_col.has_eval_or_with {
            return Ok(None);
        }
        for &s in &declared_syms {
            ref_col.refs.remove(&s);
        }
        stmts.push(TopStmtInfo {
            idx,
            span,
            is_fn_decl,
            is_import_or_export,
            module_hint: None,
            refs: ref_col.refs,
            writes: ref_col.writes,
        });
    }

    // Eager reachability (excluding lazy factories)
    let mut eager_reachable: HashSet<usize> = HashSet::new();
    let mut q: VecDeque<usize> = VecDeque::new();
    for st in &stmts {
        if !st.is_fn_decl {
            let is_root = st.is_import_or_export
                || matches!(program.body[st.idx], Statement::ExpressionStatement(_))
                || !matches!(program.body[st.idx], Statement::VariableDeclaration(_));
            if is_root && eager_reachable.insert(st.idx) {
                q.push_back(st.idx);
            }
        }
    }
    while let Some(cur) = q.pop_front() {
        for &sym in &stmts[cur].refs {
            if let Some(&tidx) = sym_to_stmt.get(&sym) {
                if eager_reachable.insert(tidx) {
                    q.push_back(tidx);
                }
            }
        }
    }

    let mut route_slugs: Vec<String> = Vec::new();
    let mut route_slug_to_idx: HashMap<String, usize> = HashMap::new();
    for lc in &lazy_calls {
        if !route_slug_to_idx.contains_key(&lc.route_slug) {
            let ridx = route_slugs.len();
            route_slug_to_idx.insert(lc.route_slug.clone(), ridx);
            route_slugs.push(lc.route_slug.clone());
        }
    }
    let mut merged_route_reach: Vec<HashSet<usize>> = vec![HashSet::new(); route_slugs.len()];
    for lc in &lazy_calls {
        let ridx = route_slug_to_idx[&lc.route_slug];
        let mut vis = HashSet::new();
        let mut rq = VecDeque::new();
        for &sym in &lc.top_refs {
            if let Some(&tidx) = sym_to_stmt.get(&sym) {
                if vis.insert(tidx) {
                    rq.push_back(tidx);
                }
            }
        }
        while let Some(cur) = rq.pop_front() {
            for &sym in &stmts[cur].refs {
                if let Some(&tidx) = sym_to_stmt.get(&sym) {
                    if vis.insert(tidx) {
                        rq.push_back(tidx);
                    }
                }
            }
        }
        merged_route_reach[ridx].extend(vis);
    }

    let mut stmt_lazy_owner: HashMap<usize, usize> = HashMap::new();
    for st in &stmts {
        if eager_reachable.contains(&st.idx) || st.is_import_or_export {
            continue;
        }
        if !st.is_fn_decl && !matches!(program.body[st.idx], Statement::VariableDeclaration(_)) {
            continue;
        }
        let mut owners = Vec::new();
        for (ridx, reach) in merged_route_reach.iter().enumerate() {
            if reach.contains(&st.idx) {
                owners.push(ridx);
            }
        }
        if owners.len() == 1 {
            stmt_lazy_owner.insert(st.idx, owners[0]);
        }
    }

    // Collect shared entry symbols referenced by any lazy chunk (published on `globalThis.__mx_core`)
    let mut shared_core_syms: BTreeSet<SymbolId> = BTreeSet::new();
    for (ridx, _) in route_slugs.iter().enumerate() {
        for st in &stmts {
            if stmt_lazy_owner.get(&st.idx) == Some(&ridx) {
                for &sym in &st.refs {
                    if let Some(&tidx) = sym_to_stmt.get(&sym) {
                        if !stmt_lazy_owner.contains_key(&tidx) {
                            shared_core_syms.insert(sym);
                        }
                    }
                }
            }
        }
        for lc in &lazy_calls {
            if route_slug_to_idx[&lc.route_slug] == ridx {
                for &sym in &lc.top_refs {
                    if let Some(&tidx) = sym_to_stmt.get(&sym) {
                        if !stmt_lazy_owner.contains_key(&tidx) {
                            shared_core_syms.insert(sym);
                        }
                    }
                }
            }
        }
    }
    // Soundness guard: if any shared core binding is itself reassigned (rare in MoonBit,
    // which boxes mutable globals), bail out cleanly rather than capturing a stale value.
    if stmts
        .iter()
        .any(|st| st.writes.iter().any(|w| shared_core_syms.contains(w)))
    {
        return Ok(None);
    }

    let mut core_alias: HashMap<SymbolId, String> = HashMap::new();
    for (i, &sym) in shared_core_syms.iter().enumerate() {
        core_alias.insert(sym, short_export_alias(i));
    }

    // Emit each lazy route as an IIFE script (`route-<slug>.<hash8>.jsbundle`)
    let mut extra_chunks: Vec<EmittedChunk> = Vec::new();
    let mut lazy_call_rewrites: Vec<Edit> = Vec::new();
    let mut lazy_chunks_emitted = 0usize;

    for (ridx, slug) in route_slugs.iter().enumerate() {
        let calls_for_route: Vec<&LazyRouteCall> = lazy_calls
            .iter()
            .filter(|lc| route_slug_to_idx[&lc.route_slug] == ridx)
            .collect();
        if calls_for_route.is_empty() {
            continue;
        }
        let mut needed_core: BTreeSet<SymbolId> = BTreeSet::new();
        let mut body_parts: Vec<&str> = Vec::new();
        for st in &stmts {
            if stmt_lazy_owner.get(&st.idx) == Some(&ridx) {
                body_parts.push(&source[st.span.start as usize..st.span.end as usize]);
                for &sym in &st.refs {
                    if shared_core_syms.contains(&sym) {
                        needed_core.insert(sym);
                    }
                }
            }
        }
        for lc in &calls_for_route {
            for &sym in &lc.top_refs {
                if shared_core_syms.contains(&sym) {
                    needed_core.insert(sym);
                }
            }
        }

        // First compute deterministic hash of body + exports before embedding key
        let mut inner = String::new();
        if !needed_core.is_empty() {
            inner.push_str("const __c = globalThis.__mx_core;\n");
            for &sym in &needed_core {
                let local = scoping.symbol_name(sym);
                let alias = &core_alias[&sym];
                inner.push_str(&format!("const {local} = __c.{alias};\n"));
            }
        }
        for part in body_parts {
            inner.push_str(part);
            inner.push('\n');
        }
        let mut reg_entries = Vec::new();
        for (slot, lc) in calls_for_route.iter().enumerate() {
            let params: Vec<&str> = lc.captured_locals.iter().map(|(_, n)| n.as_str()).collect();
            reg_entries.push(format!(
                "r{slot}({}) {{ return ({})(); }}",
                params.join(", "),
                lc.factory_src
            ));
        }
        let chunk_key_hash = sha256_hex8(&format!("{slug}:{inner}:{}", reg_entries.join(",")));
        let hbc_key = format!("route-{slug}.{chunk_key_hash}.hbc");
        let jsbundle_name = format!("route-{slug}.{chunk_key_hash}.jsbundle");

        let route_script = format!(
            "(function(){{\n{inner}\n(globalThis.__mx_chunks = globalThis.__mx_chunks || {{}})[\"{hbc_key}\"] = {{ {} }};\n}})();\n",
            reg_entries.join(", ")
        );
        let (final_code, final_map) = if minify {
            run_oxc_minify(
                &route_script,
                &jsbundle_name,
                emit_sourcemap,
                true,
                false,
                &[],
            )?
        } else {
            (route_script, None)
        };

        for (slot, lc) in calls_for_route.iter().enumerate() {
            let args: Vec<&str> = lc.captured_locals.iter().map(|(_, n)| n.as_str()).collect();
            lazy_call_rewrites.push(Edit {
                start: lc.call_span.start,
                end: lc.call_span.end,
                text: format!(
                    "((globalThis.__mx_chunks && globalThis.__mx_chunks[\"{hbc_key}\"]) ? Promise.resolve(globalThis.__mx_chunks[\"{hbc_key}\"].r{slot}({a})) : Promise.resolve(globalThis.__mx_load_chunk(\"{hbc_key}\")).then(() => globalThis.__mx_chunks[\"{hbc_key}\"].r{slot}({a})))",
                    a = args.join(", ")
                ),
            });
        }
        extra_chunks.push(EmittedChunk {
            file_name: jsbundle_name,
            code: final_code,
            map: final_map,
            is_lazy: true,
        });
        lazy_chunks_emitted += 1;
    }

    // Emit entry script: publish `globalThis.__mx_core` right after the last non-function
    // declaration of any shared core symbol (so functions are hoisted, shared vars are
    // initialized, and top-level execution / main IIFE sees `__mx_core` already populated).
    let mut core_pub = String::new();
    if !shared_core_syms.is_empty() {
        let pairs: Vec<String> = shared_core_syms
            .iter()
            .map(|&s| format!("{}: {}", core_alias[&s], scoping.symbol_name(s)))
            .collect();
        core_pub = format!("globalThis.__mx_core = {{ {} }};\n", pairs.join(", "));
    }
    let last_core_var_idx: Option<usize> = shared_core_syms
        .iter()
        .filter_map(|s| sym_to_stmt.get(s).copied())
        .filter(|&idx| !stmts[idx].is_fn_decl && !stmt_lazy_owner.contains_key(&idx))
        .max();

    let mut entry_body = String::new();
    let mut core_published = core_pub.is_empty();
    if !core_published && last_core_var_idx.is_none() {
        entry_body.push_str(&core_pub);
        core_published = true;
    }
    for st in &stmts {
        if stmt_lazy_owner.contains_key(&st.idx) || st.is_import_or_export {
            continue;
        }
        let st_edits: Vec<Edit> = lazy_call_rewrites
            .iter()
            .filter(|e| e.start >= st.span.start && e.end <= st.span.end)
            .map(|e| Edit {
                start: e.start - st.span.start,
                end: e.end - st.span.start,
                text: e.text.clone(),
            })
            .collect();
        let st_src = &source[st.span.start as usize..st.span.end as usize];
        let rewritten = if st_edits.is_empty() {
            st_src.to_owned()
        } else {
            apply_edits(st_src, st_edits)?
        };
        entry_body.push_str(&rewritten);
        entry_body.push('\n');
        if !core_published && last_core_var_idx == Some(st.idx) {
            entry_body.push_str(&core_pub);
            core_published = true;
        }
    }
    if !core_published {
        entry_body.push_str(&core_pub);
    }
    let entry_script = format!("(function(){{\n{entry_body}}})();\n");
    let (entry_code, entry_map) = if minify {
        run_oxc_minify(&entry_script, filename, emit_sourcemap, true, false, &[])?
    } else {
        (entry_script, None)
    };

    Ok(Some(SplitResult {
        entry_code,
        entry_map,
        extra_chunks,
        lazy_chunks_emitted,
        static_chunks_emitted: 0,
    }))
}
