//! Hygienic single-return function inliner inspired by SWC (`swc_ecma_minifier::inline`)
//! and Google Closure Compiler (`InlineFunctions`).
//!
//! `oxc_minifier` intentionally omits cross-function inlining for speed. MoonBit's
//! JS backend emits hundreds of single-use and tiny single-expression helpers
//! (getters, predicates, wrappers, and factories produced by `ctor_to_factory`).
//!
//! This pass uses `oxc_semantic` for exact lexical hygiene & evaluation-order safety:
//! - Inlines single-use non-exported `function F(p...) { return <expr>; }` directly
//!   into its sole call site and removes the declaration.
//! - Inlines tiny multi-use pure helpers only when a strict minified-size budget
//!   proves the rewrite shrinks (or preserves) bundle size while eliminating call frames.
//! - Verifies zero variable capture via `scoping.find_binding(call_scope, outer_name)`.
//! - Verifies strict left-to-right argument evaluation order & no duplicated/dropped
//!   side effects.

use std::collections::{HashMap, HashSet};

use oxc_allocator::Allocator;
use oxc_ast::ast::{
    ArrowFunctionExpression, AssignmentExpression, BindingPattern, CallExpression,
    ConditionalExpression, Expression, Function, IdentifierReference, LogicalExpression,
    ObjectProperty, Program, PropertyKey, Statement, Super, ThisExpression, UpdateExpression,
    WithStatement,
};
use oxc_ast_visit::{walk, Visit};
use oxc_parser::Parser;
use oxc_semantic::{ScopeFlags, ScopeId, Scoping, SemanticBuilder, SymbolId};
use oxc_span::{GetSpan, SourceType, Span};

use super::lower_esm::Edit;
use super::optimize::apply_edits;

#[derive(Clone, Debug, Default)]
pub struct InlineStats {
    pub fns_inlined: usize,
    pub calls_inlined: usize,
}

#[derive(Clone)]
struct ParamRef {
    start: u32,
    end: u32,
    param_idx: usize,
    shorthand_key: Option<String>,
}

struct InlineCandidate {
    stmt_span: Span,
    expr_span: Span,
    param_count: usize,
    param_uses: Vec<usize>,
    param_in_branch: Vec<bool>,
    /// True if all parameter references occur strictly in ascending order `0, 1, ..., k-1`
    /// with no preceding function calls or member writes that could observe side effects.
    params_strictly_ordered_pure_prefix: bool,
    param_refs: Vec<ParamRef>,
    outer_syms: Vec<(SymbolId, String)>,
    compact_expr_len: usize,
    compact_decl_len: usize,
}

fn is_pure_atomic(expr: &Expression<'_>) -> bool {
    match expr.without_parentheses() {
        Expression::NumericLiteral(_)
        | Expression::StringLiteral(_)
        | Expression::BooleanLiteral(_)
        | Expression::NullLiteral(_)
        | Expression::BigIntLiteral(_)
        | Expression::Identifier(_) => true,
        Expression::TemplateLiteral(tpl) => tpl.expressions.is_empty(),
        Expression::UnaryExpression(u)
            if matches!(
                u.operator,
                oxc_ast::ast::UnaryOperator::UnaryNegation
                    | oxc_ast::ast::UnaryOperator::UnaryPlus
                    | oxc_ast::ast::UnaryOperator::Void
                    | oxc_ast::ast::UnaryOperator::LogicalNot
            ) =>
        {
            is_pure_atomic(&u.argument)
        }
        _ => false,
    }
}

struct BodyAnalyzer<'s> {
    scoping: &'s Scoping,
    self_sym: SymbolId,
    param_index: &'s HashMap<SymbolId, usize>,
    param_uses: Vec<usize>,
    param_in_branch: Vec<bool>,
    param_refs: Vec<ParamRef>,
    outer_syms: HashMap<SymbolId, String>,
    branch_depth: usize,
    saw_impure_op: bool,
    strictly_ordered: bool,
    last_param_seen: Option<usize>,
    disqualified: bool,
    shorthand_val_spans: HashSet<Span>,
}

impl<'a> Visit<'a> for BodyAnalyzer<'_> {
    fn visit_this_expression(&mut self, _it: &ThisExpression) {
        self.disqualified = true;
    }

    fn visit_super(&mut self, _it: &Super) {
        self.disqualified = true;
    }

    fn visit_expression(&mut self, expr: &Expression<'a>) {
        if matches!(expr, Expression::ImportMeta(_) | Expression::NewTarget(_)) {
            self.disqualified = true;
            return;
        }
        walk::walk_expression(self, expr);
    }

    fn visit_function(&mut self, _func: &Function<'a>, _flags: ScopeFlags) {
        self.disqualified = true;
    }

    fn visit_arrow_function_expression(&mut self, _arrow: &ArrowFunctionExpression<'a>) {
        self.disqualified = true;
    }

    fn visit_assignment_expression(&mut self, assign: &AssignmentExpression<'a>) {
        self.saw_impure_op = true;
        if let oxc_ast::ast::AssignmentTarget::AssignmentTargetIdentifier(id) = &assign.left {
            if let Some(sym) = self.scoping.get_reference(id.reference_id()).symbol_id() {
                if self.param_index.contains_key(&sym) {
                    self.disqualified = true;
                }
            }
        }
        walk::walk_assignment_expression(self, assign);
    }

    fn visit_update_expression(&mut self, upd: &UpdateExpression<'a>) {
        self.saw_impure_op = true;
        if let oxc_ast::ast::SimpleAssignmentTarget::AssignmentTargetIdentifier(id) = &upd.argument
        {
            if let Some(sym) = self.scoping.get_reference(id.reference_id()).symbol_id() {
                if self.param_index.contains_key(&sym) {
                    self.disqualified = true;
                }
            }
        }
        walk::walk_update_expression(self, upd);
    }

    fn visit_call_expression(&mut self, call: &CallExpression<'a>) {
        self.saw_impure_op = true;
        walk::walk_call_expression(self, call);
    }

    fn visit_new_expression(&mut self, expr: &oxc_ast::ast::NewExpression<'a>) {
        self.saw_impure_op = true;
        walk::walk_new_expression(self, expr);
    }

    fn visit_conditional_expression(&mut self, cond: &ConditionalExpression<'a>) {
        self.visit_expression(&cond.test);
        self.branch_depth += 1;
        self.visit_expression(&cond.consequent);
        self.visit_expression(&cond.alternate);
        self.branch_depth -= 1;
    }

    fn visit_logical_expression(&mut self, log: &LogicalExpression<'a>) {
        self.visit_expression(&log.left);
        self.branch_depth += 1;
        self.visit_expression(&log.right);
        self.branch_depth -= 1;
    }

    fn visit_object_property(&mut self, prop: &ObjectProperty<'a>) {
        if prop.shorthand {
            if let PropertyKey::StaticIdentifier(key_id) = &prop.key {
                if let Expression::Identifier(val_id) = &prop.value {
                    self.shorthand_val_spans.insert(val_id.span);
                    self.record_ident(val_id, Some(key_id.name.as_str().to_owned()));
                    return;
                }
            }
        }
        walk::walk_object_property(self, prop);
    }

    fn visit_identifier_reference(&mut self, id: &IdentifierReference<'a>) {
        if self.shorthand_val_spans.contains(&id.span) {
            return;
        }
        self.record_ident(id, None);
    }
}

impl BodyAnalyzer<'_> {
    fn record_ident(&mut self, id: &IdentifierReference<'_>, shorthand_key: Option<String>) {
        let Some(sym) = self.scoping.get_reference(id.reference_id()).symbol_id() else {
            if id.name == "arguments" || id.name == "eval" {
                self.disqualified = true;
            }
            return;
        };
        if sym == self.self_sym {
            self.disqualified = true;
            return;
        }
        if let Some(&pidx) = self.param_index.get(&sym) {
            self.param_uses[pidx] += 1;
            if self.branch_depth > 0 {
                self.param_in_branch[pidx] = true;
                self.strictly_ordered = false;
            }
            if self.saw_impure_op {
                self.strictly_ordered = false;
            }
            match self.last_param_seen {
                None if pidx == 0 => self.last_param_seen = Some(0),
                Some(prev) if pidx == prev + 1 => self.last_param_seen = Some(pidx),
                _ => self.strictly_ordered = false,
            }
            self.param_refs.push(ParamRef {
                start: id.span.start,
                end: id.span.end,
                param_idx: pidx,
                shorthand_key,
            });
        } else {
            self.outer_syms
                .entry(sym)
                .or_insert_with(|| self.scoping.symbol_name(sym).to_owned());
        }
    }
}

fn analyze_candidate(
    func: &Function<'_>,
    self_sym: SymbolId,
    stmt_span: Span,
    source: &str,
    scoping: &Scoping,
) -> Option<InlineCandidate> {
    if func.r#async || func.generator || func.params.rest.is_some() {
        return None;
    }
    let body = func.body.as_ref()?;
    if body.statements.len() != 1 {
        return None;
    }
    let Statement::ReturnStatement(ret) = &body.statements[0] else {
        return None;
    };
    let expr = ret.argument.as_ref()?;
    let expr_span = expr.span();
    let raw_expr_len = (expr_span.end - expr_span.start) as usize;
    if raw_expr_len > 360 {
        return None;
    }

    let mut param_index = HashMap::with_capacity(func.params.items.len());
    for (i, item) in func.params.items.iter().enumerate() {
        let BindingPattern::BindingIdentifier(bi) = &item.pattern else {
            return None;
        };
        param_index.insert(bi.symbol_id(), i);
    }
    let param_count = param_index.len();

    let mut analyzer = BodyAnalyzer {
        scoping,
        self_sym,
        param_index: &param_index,
        param_uses: vec![0; param_count],
        param_in_branch: vec![false; param_count],
        param_refs: Vec::new(),
        outer_syms: HashMap::new(),
        branch_depth: 0,
        saw_impure_op: false,
        strictly_ordered: true,
        last_param_seen: None,
        disqualified: false,
        shorthand_val_spans: HashSet::new(),
    };
    analyzer.visit_expression(expr);
    if analyzer.disqualified {
        return None;
    }

    // Estimate compact minified expression & declaration lengths (assuming 2-char mangled ids)
    let expr_src = &source[expr_span.start as usize..expr_span.end as usize];
    let mut compact_expr_len = expr_src.bytes().filter(|b| !b.is_ascii_whitespace()).count();
    for pr in &analyzer.param_refs {
        let orig_len = (pr.end - pr.start) as usize;
        if orig_len > 1 {
            compact_expr_len = compact_expr_len.saturating_sub(orig_len - 1);
        }
    }
    // Also discount long `_M0...` outer symbol names down to 2 chars
    for (_, name) in &analyzer.outer_syms {
        if name.len() > 2 {
            // Count occurrences roughly once per outer sym
            compact_expr_len = compact_expr_len.saturating_sub(name.len() - 2);
        }
    }
    // `function xx(a,b){return <expr>}` overhead ~ 19 + 2*params
    let compact_decl_len = 19 + param_count * 2 + compact_expr_len;
    let params_strictly_ordered_pure_prefix = analyzer.strictly_ordered
        && analyzer.param_uses.iter().all(|&u| u == 1)
        && (param_count == 0 || analyzer.last_param_seen == Some(param_count - 1));

    analyzer.param_refs.sort_by_key(|r| (r.start, r.end));

    Some(InlineCandidate {
        stmt_span,
        expr_span,
        param_count,
        param_uses: analyzer.param_uses,
        param_in_branch: analyzer.param_in_branch,
        params_strictly_ordered_pure_prefix,
        param_refs: analyzer.param_refs,
        outer_syms: analyzer.outer_syms.into_iter().collect(),
        compact_expr_len,
        compact_decl_len,
    })
}

struct CallSite {
    call_span: Span,
    scope_id: ScopeId,
    arg_texts: Vec<String>,
    arg_pure_atomic: Vec<bool>,
}

struct CallSiteCollector<'s> {
    source: &'s str,
    scoping: &'s Scoping,
    candidates: &'s HashMap<SymbolId, InlineCandidate>,
    scope_stack: Vec<ScopeId>,
    has_eval_or_with: bool,
    non_call_ref: HashSet<SymbolId>,
    call_callee_spans: HashSet<Span>,
    calls_by_sym: HashMap<SymbolId, Vec<CallSite>>,
}

impl CallSiteCollector<'_> {
    fn current_scope(&self) -> ScopeId {
        *self.scope_stack.last().unwrap_or(&self.scoping.root_scope_id())
    }
}

impl<'a> Visit<'a> for CallSiteCollector<'_> {
    fn visit_with_statement(&mut self, _it: &WithStatement<'a>) {
        self.has_eval_or_with = true;
    }

    fn visit_function(&mut self, func: &Function<'a>, flags: ScopeFlags) {
        if let Some(sid) = func.scope_id.get() {
            self.scope_stack.push(sid);
            walk::walk_function(self, func, flags);
            self.scope_stack.pop();
        } else {
            walk::walk_function(self, func, flags);
        }
    }

    fn visit_arrow_function_expression(&mut self, arrow: &ArrowFunctionExpression<'a>) {
        if let Some(sid) = arrow.scope_id.get() {
            self.scope_stack.push(sid);
            walk::walk_arrow_function_expression(self, arrow);
            self.scope_stack.pop();
        } else {
            walk::walk_arrow_function_expression(self, arrow);
        }
    }

    fn visit_block_statement(&mut self, block: &oxc_ast::ast::BlockStatement<'a>) {
        if let Some(sid) = block.scope_id.get() {
            self.scope_stack.push(sid);
            walk::walk_block_statement(self, block);
            self.scope_stack.pop();
        } else {
            walk::walk_block_statement(self, block);
        }
    }

    fn visit_call_expression(&mut self, call: &CallExpression<'a>) {
        if let Expression::Identifier(id) = call.callee.without_parentheses() {
            if id.name == "eval" {
                self.has_eval_or_with = true;
            }
            if !call.optional && call.callee.span() == id.span {
                if let Some(sym) = self.scoping.get_reference(id.reference_id()).symbol_id() {
                    if let Some(cand) = self.candidates.get(&sym) {
                        if call.arguments.len() == cand.param_count
                            && call.arguments.iter().all(|a| a.as_expression().is_some())
                        {
                            self.call_callee_spans.insert(id.span);
                            let mut arg_texts = Vec::with_capacity(cand.param_count);
                            let mut arg_pure_atomic = Vec::with_capacity(cand.param_count);
                            for arg in &call.arguments {
                                let expr = arg.as_expression().expect("checked");
                                arg_texts.push(expr.span().source_text(self.source).to_owned());
                                arg_pure_atomic.push(is_pure_atomic(expr));
                            }
                            let scope_id = self.current_scope();
                            self.calls_by_sym.entry(sym).or_default().push(CallSite {
                                call_span: call.span,
                                scope_id,
                                arg_texts,
                                arg_pure_atomic,
                            });
                        } else {
                            self.non_call_ref.insert(sym);
                        }
                    }
                }
            }
        }
        walk::walk_call_expression(self, call);
    }

    fn visit_identifier_reference(&mut self, id: &IdentifierReference<'a>) {
        if let Some(sym) = self.scoping.get_reference(id.reference_id()).symbol_id() {
            if self.candidates.contains_key(&sym) && !self.call_callee_spans.contains(&id.span) {
                self.non_call_ref.insert(sym);
            }
        }
    }
}

fn call_site_is_safe(cand: &InlineCandidate, site: &CallSite, scoping: &Scoping) -> bool {
    // 1. Lexical hygiene: walk scope chain from call site to root; no outer symbol
    //    referenced inside `cand` may be shadowed by a closer binding.
    for (outer_sym, outer_name) in &cand.outer_syms {
        for sid in scoping.scope_ancestors(site.scope_id) {
            if let Some(found) = scoping.get_binding(sid, outer_name.as_str().into()) {
                if found != *outer_sym {
                    return false;
                }
                break;
            }
        }
    }
    // 2. Side-effect & evaluation-order safety for arguments
    let mut non_atomic_count = 0usize;
    for i in 0..cand.param_count {
        let atomic = site.arg_pure_atomic[i];
        if !atomic {
            non_atomic_count += 1;
            if cand.param_uses[i] != 1 || cand.param_in_branch[i] {
                return false;
            }
        }
    }
    if non_atomic_count > 0 && !cand.params_strictly_ordered_pure_prefix {
        return false;
    }
    true
}

fn substitute_body(cand: &InlineCandidate, site: &CallSite, source: &str) -> String {
    let base = cand.expr_span.start;
    let end = cand.expr_span.end;
    let mut out = String::with_capacity((end - base) as usize + 32);
    out.push('(');
    let mut cursor = base;
    for pr in &cand.param_refs {
        if pr.start < cursor || pr.end > end {
            continue;
        }
        out.push_str(&source[cursor as usize..pr.start as usize]);
        if let Some(key) = &pr.shorthand_key {
            out.push_str(key);
            out.push_str(": ");
        }
        let arg = &site.arg_texts[pr.param_idx];
        if site.arg_pure_atomic[pr.param_idx] {
            out.push_str(arg);
        } else {
            out.push('(');
            out.push_str(arg);
            out.push(')');
        }
        cursor = pr.end;
    }
    out.push_str(&source[cursor as usize..end as usize]);
    out.push(')');
    out
}

fn run_single_inline_round(
    source: &str,
    filename: &str,
    source_type: SourceType,
) -> Result<(String, InlineStats), String> {
    let allocator = Allocator::default();
    let parsed = Parser::new(&allocator, source, source_type).parse();
    if let Some(err) = parsed.diagnostics.errors().next() {
        return Err(format!(
            "js optimize (inline_fns) parse error in '{filename}': {err}"
        ));
    }
    let program: &Program<'_> = &parsed.program;
    let scoping = SemanticBuilder::new()
        .build(program)
        .semantic
        .into_scoping();

    let mut candidates: HashMap<SymbolId, InlineCandidate> = HashMap::new();
    for stmt in &program.body {
        if let Statement::FunctionDeclaration(f) = stmt {
            if let Some(id) = &f.id {
                let sym = id.symbol_id();
                if scoping.get_resolved_references(sym).any(|r| r.is_write()) {
                    continue;
                }
                if let Some(cand) = analyze_candidate(f, sym, f.span, source, &scoping) {
                    candidates.insert(sym, cand);
                }
            }
        }
    }
    if candidates.is_empty() {
        return Ok((source.to_owned(), InlineStats::default()));
    }

    let mut collector = CallSiteCollector {
        source,
        scoping: &scoping,
        candidates: &candidates,
        scope_stack: vec![scoping.root_scope_id()],
        has_eval_or_with: false,
        non_call_ref: HashSet::new(),
        call_callee_spans: HashSet::new(),
        calls_by_sym: HashMap::new(),
    };
    collector.visit_program(program);
    if collector.has_eval_or_with {
        return Ok((source.to_owned(), InlineStats::default()));
    }

    // Decide which candidates can be completely inlined (all call sites safe + size budget passes)
    // and collect non-overlapping edits (avoid nested call overlaps in the same round).
    let mut chosen_syms: Vec<SymbolId> = Vec::new();
    for (&sym, cand) in &candidates {
        if collector.non_call_ref.contains(&sym) {
            continue;
        }
        let Some(sites) = collector.calls_by_sym.get(&sym) else {
            continue;
        };
        if sites.is_empty() {
            continue;
        }
        let count = sites.len();
        let within_budget = if count == 1 {
            cand.compact_expr_len <= 180
        } else {
            cand.compact_expr_len <= 44
                && count * cand.compact_expr_len.saturating_sub(4) <= cand.compact_decl_len
        };
        if !within_budget {
            continue;
        }
        if sites.iter().all(|s| call_site_is_safe(cand, s, &scoping)) {
            chosen_syms.push(sym);
        }
    }

    if chosen_syms.is_empty() {
        return Ok((source.to_owned(), InlineStats::default()));
    }
    // Deterministic order: smaller functions first (leaves before callers)
    chosen_syms.sort_by_key(|s| (candidates[s].compact_expr_len, candidates[s].stmt_span.start));

    let mut occupied_ranges: Vec<(u32, u32)> = Vec::new();
    let overlaps_any = |start: u32, end: u32, ranges: &[(u32, u32)]| -> bool {
        ranges.iter().any(|&(s, e)| start < e && s < end)
    };

    let mut edits: Vec<Edit> = Vec::new();
    let mut stats = InlineStats::default();

    for sym in chosen_syms {
        let cand = &candidates[&sym];
        let sites = &collector.calls_by_sym[&sym];
        // Ensure neither the function decl nor any of its call sites overlap already-selected edits
        if overlaps_any(cand.stmt_span.start, cand.stmt_span.end, &occupied_ranges) {
            continue;
        }
        let mut all_clear = true;
        for (i, s) in sites.iter().enumerate() {
            if overlaps_any(s.call_span.start, s.call_span.end, &occupied_ranges) {
                all_clear = false;
                break;
            }
            // Also ensure two calls to the same function aren't nested inside each other `f(f(x))`
            for s2 in sites.iter().skip(i + 1) {
                if s.call_span.start < s2.call_span.end && s2.call_span.start < s.call_span.end {
                    all_clear = false;
                    break;
                }
            }
            if !all_clear {
                break;
            }
        }
        if !all_clear {
            continue;
        }

        // Commit deletion of declaration + replacement of every call site
        occupied_ranges.push((cand.stmt_span.start, cand.stmt_span.end));
        edits.push(Edit {
            start: cand.stmt_span.start,
            end: cand.stmt_span.end,
            text: String::new(),
        });
        for s in sites {
            occupied_ranges.push((s.call_span.start, s.call_span.end));
            edits.push(Edit {
                start: s.call_span.start,
                end: s.call_span.end,
                text: substitute_body(cand, s, source),
            });
            stats.calls_inlined += 1;
        }
        stats.fns_inlined += 1;
    }

    if edits.is_empty() {
        return Ok((source.to_owned(), stats));
    }
    let out = apply_edits(source, edits)?;
    Ok((out, stats))
}

/// Runs up to 2 rounds of hygienic single-return function inlining
/// (round 1 inlines leaves & small factories; round 2 catches newly exposed callers).
pub fn run_inline_fns(
    source: &str,
    filename: &str,
    source_type: SourceType,
) -> Result<(String, InlineStats), String> {
    let mut current = source.to_owned();
    let mut total = InlineStats::default();
    for _ in 0..2 {
        let (next, st) = run_single_inline_round(&current, filename, source_type)?;
        if st.fns_inlined == 0 {
            break;
        }
        current = next;
        total.fns_inlined += st.fns_inlined;
        total.calls_inlined += st.calls_inlined;
    }
    Ok((current, total))
}
