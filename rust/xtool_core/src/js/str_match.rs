//! MoonBit string-matching & constant `StringView` compression passes.
//!
//! 1. **CharCodeAt Match-Chain -> `String.prototype.startsWith` (`collapse_charcode_chains`)**:
//!    MoonBit compiles `match sv { "absolute" => ..., "padding" => ... }` into deeply
//!    nested pyramids of:
//!    ```js
//!    const _x = s.charCodeAt(b);
//!    if (_x === 97) {
//!      const _x$2 = s.charCodeAt(b + 1 | 0);
//!      if (_x$2 === 98) { ... } else { break _L; }
//!    } else { break _L; }
//!    ```
//!    When every step checks consecutive UTF-16 code units on the same pure string & base
//!    with dead `_x` bindings and identical simple `else` branches, this pass collapses
//!    the entire pyramid into a single `if (s.startsWith("ab...", b)) { ... } else { ... }`,
//!    dramatically shrinking code size (6x-10x on `TailwindMerge` / parser matchers) and
//!    replacing N bytecode `charCodeAt` calls with one native C++ `startsWith`.
//!
//! 2. **Constant `StringView` Match Unwrapping (`fold_const_stringview_matches`)**:
//!    Top-level immutable `var c = new _M0TPC16string10StringView("lit", 0, len)` constants
//!    whose ONLY uses are in `StringView::has_prefix` / `has_suffix` / `equal` (or
//!    `String::has_prefix`) are unwrapped to plain string constants `var c = "lit"`,
//!    rewriting calls to tiny `startsWith`/`endsWith` helpers and eliminating hundreds of
//!    startup `StringView` heap allocations per app.

use std::collections::{HashMap, HashSet};

use oxc_allocator::Allocator;
use oxc_ast::ast::{
    BinaryOperator, BindingPattern, BlockStatement, CallExpression, Expression, FunctionBody,
    IfStatement, Program, Statement, SwitchCase, UnaryOperator, VariableDeclarationKind,
    WithStatement,
};
use oxc_ast_visit::{walk, Visit};
use oxc_parser::Parser;
use oxc_semantic::{Scoping, SemanticBuilder, SymbolId};
use oxc_span::{GetSpan, SourceType, Span};

use super::lower_esm::Edit;
use super::optimize::apply_edits;

#[derive(Clone, Debug, Default)]
pub struct StrMatchStats {
    pub charcode_chains_collapsed: usize,
    pub charcode_steps_removed: usize,
    pub stringview_consts_unwrapped: usize,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum BaseExpr {
    Zero,
    Expr(String),
}

fn is_pure_simple_expr(expr: &Expression<'_>) -> bool {
    match expr.without_parentheses() {
        Expression::Identifier(_) => true,
        Expression::StaticMemberExpression(m) => {
            matches!(m.object.without_parentheses(), Expression::Identifier(_))
        }
        _ => false,
    }
}

fn match_nonneg_u32(expr: &Expression<'_>) -> Option<u32> {
    match expr.without_parentheses() {
        Expression::NumericLiteral(n)
            if n.value.fract() == 0.0 && n.value >= 0.0 && n.value <= (u32::MAX as f64) =>
        {
            Some(n.value as u32)
        }
        _ => None,
    }
}

fn match_u16_code_unit(expr: &Expression<'_>) -> Option<u16> {
    match expr.without_parentheses() {
        Expression::NumericLiteral(n)
            if n.value.fract() == 0.0 && n.value >= 0.0 && n.value <= 65535.0 =>
        {
            Some(n.value as u16)
        }
        _ => None,
    }
}

/// Parses a `charCodeAt(...)` index expression into `(BaseExpr, offset)`.
fn parse_charcode_index(expr: &Expression<'_>, source: &str) -> Option<(BaseExpr, u32)> {
    let cur = match expr.without_parentheses() {
        Expression::BinaryExpression(b)
            if b.operator == BinaryOperator::BitwiseOR && match_nonneg_u32(&b.right) == Some(0) =>
        {
            b.left.without_parentheses()
        }
        other => other,
    };
    if let Some(k) = match_nonneg_u32(cur) {
        return Some((BaseExpr::Zero, k));
    }
    if is_pure_simple_expr(cur) {
        return Some((
            BaseExpr::Expr(cur.span().source_text(source).trim().to_owned()),
            0,
        ));
    }
    if let Expression::BinaryExpression(bin) = cur {
        if bin.operator == BinaryOperator::Addition {
            if is_pure_simple_expr(&bin.left) {
                if let Some(k) = match_nonneg_u32(&bin.right) {
                    return Some((
                        BaseExpr::Expr(bin.left.span().source_text(source).trim().to_owned()),
                        k,
                    ));
                }
            }
            if is_pure_simple_expr(&bin.right) {
                if let Some(k) = match_nonneg_u32(&bin.left) {
                    return Some((
                        BaseExpr::Expr(bin.right.span().source_text(source).trim().to_owned()),
                        k,
                    ));
                }
            }
        }
    }
    None
}

/// Returns a canonical normalized string for a simple, side-effect-free `else` branch
/// (`break`, `break L`, `continue`, `continue L`, or `return <literal/id>`), or `None`
/// if the alternate is complex or contains nested control flow.
fn normalize_simple_alt(stmt: &Statement<'_>, source: &str) -> Option<String> {
    let inner = match stmt {
        Statement::BlockStatement(blk) if blk.body.len() == 1 => &blk.body[0],
        other => other,
    };
    match inner {
        Statement::BreakStatement(b) => Some(match &b.label {
            Some(l) => format!("break {};", l.name),
            None => "break;".to_owned(),
        }),
        Statement::ContinueStatement(c) => Some(match &c.label {
            Some(l) => format!("continue {};", l.name),
            None => "continue;".to_owned(),
        }),
        Statement::ReturnStatement(r) => match &r.argument {
            None => Some("return;".to_owned()),
            Some(arg) => match arg.without_parentheses() {
                Expression::StringLiteral(_)
                | Expression::NumericLiteral(_)
                | Expression::BooleanLiteral(_)
                | Expression::NullLiteral(_)
                | Expression::Identifier(_) => {
                    Some(format!("return {};", arg.span().source_text(source).trim()))
                }
                Expression::UnaryExpression(u)
                    if matches!(
                        u.operator,
                        UnaryOperator::UnaryNegation | UnaryOperator::Void | UnaryOperator::LogicalNot
                    ) && matches!(
                        u.argument.without_parentheses(),
                        Expression::NumericLiteral(_) | Expression::BooleanLiteral(_)
                    ) =>
                {
                    Some(format!("return {};", arg.span().source_text(source).trim()))
                }
                _ => None,
            },
        },
        _ => None,
    }
}

struct CharCodeStep<'a> {
    str_src: String,
    base: BaseExpr,
    offset: u32,
    code_unit: u16,
    if_stmt: &'a IfStatement<'a>,
    alt_norm: Option<String>,
}

/// Matches the 2-statement pattern:
///   `const _x = <str>.charCodeAt(<base> + <offset> | 0);`
///   `if (_x === <code_unit>) { ... } [else <simple_alt>]`
/// where `_x` has exactly 1 reference (the `if` condition itself).
fn match_charcode_step<'a>(
    s0: &'a Statement<'a>,
    s1: &'a Statement<'a>,
    source: &str,
    scoping: &Scoping,
) -> Option<CharCodeStep<'a>> {
    let Statement::VariableDeclaration(vdecl) = s0 else {
        return None;
    };
    if !matches!(
        vdecl.kind,
        VariableDeclarationKind::Const | VariableDeclarationKind::Let
    ) || vdecl.declarations.len() != 1
    {
        return None;
    }
    let decl = &vdecl.declarations[0];
    let BindingPattern::BindingIdentifier(bi) = &decl.id else {
        return None;
    };
    let sym = bi.symbol_id();
    let init = decl.init.as_ref()?.without_parentheses();
    let Expression::CallExpression(call) = init else {
        return None;
    };
    if call.arguments.len() != 1 {
        return None;
    }
    let member = call.callee.without_parentheses().as_member_expression()?;
    if !member
        .static_property_name()
        .is_some_and(|n| n == "charCodeAt")
    {
        return None;
    }
    let str_expr = member.object().without_parentheses();
    if !is_pure_simple_expr(str_expr) {
        return None;
    }
    let idx_arg = call.arguments[0].as_expression()?;
    let (base, offset) = parse_charcode_index(idx_arg, source)?;

    let Statement::IfStatement(if_stmt) = s1 else {
        return None;
    };
    let Expression::BinaryExpression(cmp) = if_stmt.test.without_parentheses() else {
        return None;
    };
    if cmp.operator != BinaryOperator::StrictEquality {
        return None;
    }
    let code_unit = if let (Expression::Identifier(id), Some(cu)) = (
        cmp.left.without_parentheses(),
        match_u16_code_unit(&cmp.right),
    ) {
        if scoping.get_reference(id.reference_id()).symbol_id() != Some(sym) {
            return None;
        }
        cu
    } else if let (Some(cu), Expression::Identifier(id)) = (
        match_u16_code_unit(&cmp.left),
        cmp.right.without_parentheses(),
    ) {
        if scoping.get_reference(id.reference_id()).symbol_id() != Some(sym) {
            return None;
        }
        cu
    } else {
        return None;
    };

    // `_x` must be dead outside this exact `if (_x === c)` test.
    if scoping.get_resolved_references(sym).count() != 1 {
        return None;
    }

    let alt_norm = match &if_stmt.alternate {
        None => None,
        Some(alt) => Some(normalize_simple_alt(alt, source)?),
    };

    Some(CharCodeStep {
        str_src: str_expr.span().source_text(source).trim().to_owned(),
        base,
        offset,
        code_unit,
        if_stmt,
        alt_norm,
    })
}

/// Matches an `IfStatement` of the form
/// `if (<str>.charCodeAt(<base> + <offset>) === <cu>) ... [else <simple_alt>]`
/// (which Rolldown produces after inlining single-use `const _x = s.charCodeAt(...)` bindings).
fn match_inline_charcode_if_node<'a>(
    if_stmt: &'a IfStatement<'a>,
    source: &str,
) -> Option<CharCodeStep<'a>> {
    let Expression::BinaryExpression(cmp) = if_stmt.test.without_parentheses() else {
        return None;
    };
    if cmp.operator != BinaryOperator::StrictEquality {
        return None;
    }
    let (call, code_unit) = if let (Expression::CallExpression(c), Some(cu)) = (
        cmp.left.without_parentheses(),
        match_u16_code_unit(&cmp.right),
    ) {
        (c, cu)
    } else if let (Some(cu), Expression::CallExpression(c)) = (
        match_u16_code_unit(&cmp.left),
        cmp.right.without_parentheses(),
    ) {
        (c, cu)
    } else {
        return None;
    };
    if call.arguments.len() != 1 {
        return None;
    }
    let member = call.callee.without_parentheses().as_member_expression()?;
    if !member
        .static_property_name()
        .is_some_and(|n| n == "charCodeAt")
    {
        return None;
    }
    let str_expr = member.object().without_parentheses();
    if !is_pure_simple_expr(str_expr) {
        return None;
    }
    let idx_arg = call.arguments[0].as_expression()?;
    let (base, offset) = parse_charcode_index(idx_arg, source)?;
    let alt_norm = match &if_stmt.alternate {
        None => None,
        Some(alt) => Some(normalize_simple_alt(alt, source)?),
    };
    Some(CharCodeStep {
        str_src: str_expr.span().source_text(source).trim().to_owned(),
        base,
        offset,
        code_unit,
        if_stmt,
        alt_norm,
    })
}

fn next_charcode_step<'a>(
    cons: &'a Statement<'a>,
    source: &str,
    scoping: &Scoping,
) -> Option<CharCodeStep<'a>> {
    match cons {
        Statement::IfStatement(if_s) => match_inline_charcode_if_node(if_s, source),
        Statement::BlockStatement(blk) => match blk.body.as_slice() {
            [Statement::IfStatement(if_s)] => match_inline_charcode_if_node(if_s, source),
            [s0, s1] => match_charcode_step(s0, s1, source, scoping),
            _ => None,
        },
        _ => None,
    }
}

fn format_js_string_literal(code_units: &[u16]) -> String {
    let mut out = String::with_capacity(code_units.len() + 2);
    out.push('"');
    for &cu in code_units {
        match cu {
            0x22 => out.push_str("\\\""),
            0x5C => out.push_str("\\\\"),
            0x0A => out.push_str("\\n"),
            0x0D => out.push_str("\\r"),
            0x09 => out.push_str("\\t"),
            0x20..=0x7E => out.push(cu as u8 as char),
            other => out.push_str(&format!("\\u{other:04x}")),
        }
    }
    out.push('"');
    out
}

struct CharCodeChainPass<'s> {
    source: &'s str,
    scoping: &'s Scoping,
    has_eval_or_with: bool,
    edits: Vec<Edit>,
    stats: &'s mut StrMatchStats,
}

impl CharCodeChainPass<'_> {
    fn try_collapse_chain<'a>(
        &mut self,
        first: CharCodeStep<'a>,
        outer_start: u32,
        outer_end: u32,
    ) -> bool {
        let mut code_units = vec![first.code_unit];
        let mut last_offset = first.offset;
        let mut leaf_cons: &'a Statement<'a> = &first.if_stmt.consequent;
        while let Some(next) = next_charcode_step(leaf_cons, self.source, self.scoping) {
            if next.str_src != first.str_src
                || next.base != first.base
                || next.offset != last_offset + 1
                || next.alt_norm != first.alt_norm
            {
                break;
            }
            code_units.push(next.code_unit);
            last_offset = next.offset;
            leaf_cons = &next.if_stmt.consequent;
        }
        if code_units.len() < 2 {
            return false;
        }
        let needle = format_js_string_literal(&code_units);
        let call_s = match (&first.base, first.offset) {
            (BaseExpr::Zero, 0) => format!("{}.startsWith({needle})", first.str_src),
            (BaseExpr::Zero, k) => format!("{}.startsWith({needle}, {k})", first.str_src),
            (BaseExpr::Expr(b), 0) => format!("{}.startsWith({needle}, {b})", first.str_src),
            (BaseExpr::Expr(b), k) => format!("{}.startsWith({needle}, {b} + {k})", first.str_src),
        };
        let leaf_span = leaf_cons.span();
        let is_block = matches!(leaf_cons, Statement::BlockStatement(_));
        let suffix = match &first.alt_norm {
            None => String::new(),
            Some(alt_s) => format!(" else {{ {alt_s} }}"),
        };
        let prefix = if is_block {
            format!("if ({call_s}) ")
        } else {
            format!("if ({call_s}) {{ ")
        };
        let postfix = if is_block {
            suffix
        } else {
            format!(" }}{suffix}")
        };
        self.edits.push(Edit {
            start: outer_start,
            end: leaf_span.start,
            text: prefix,
        });
        self.edits.push(Edit {
            start: leaf_span.end,
            end: outer_end,
            text: postfix,
        });
        self.stats.charcode_chains_collapsed += 1;
        self.stats.charcode_steps_removed += code_units.len() - 1;
        // Recurse into the leaf statement (strictly inside `[leaf_span.start, leaf_span.end]`)
        // so nested switches/branches are also collapsed in the same pass.
        self.visit_statement(leaf_cons);
        true
    }

    fn visit_stmt_list<'a>(&mut self, stmts: &'a [Statement<'a>]) {
        let mut i = 0;
        while i < stmts.len() {
            if i + 1 < stmts.len() {
                if let Some(first) =
                    match_charcode_step(&stmts[i], &stmts[i + 1], self.source, self.scoping)
                {
                    if self.try_collapse_chain(
                        first,
                        stmts[i].span().start,
                        stmts[i + 1].span().end,
                    ) {
                        i += 2;
                        continue;
                    }
                }
            }
            self.visit_statement(&stmts[i]);
            i += 1;
        }
    }
}

impl<'a> Visit<'a> for CharCodeChainPass<'_> {
    fn visit_with_statement(&mut self, _: &WithStatement<'a>) {
        self.has_eval_or_with = true;
    }
    fn visit_if_statement(&mut self, stmt: &IfStatement<'a>) {
        // Collapse inline `if (s.charCodeAt(p) === c) { if (s.charCodeAt(p + 1 | 0) === c2) ... }`
        // chains emitted after Rolldown inlines single-use `const _x` temps.
        if let Some(first) = match_inline_charcode_if_node(stmt, self.source) {
            if self.try_collapse_chain(first, stmt.span.start, stmt.span.end) {
                return;
            }
        }
        walk::walk_if_statement(self, stmt);
    }
    fn visit_block_statement(&mut self, block: &BlockStatement<'a>) {
        self.visit_stmt_list(&block.body);
    }
    fn visit_function_body(&mut self, body: &FunctionBody<'a>) {
        self.visit_stmt_list(&body.statements);
    }
    fn visit_switch_case(&mut self, case: &SwitchCase<'a>) {
        if let Some(test) = &case.test {
            self.visit_expression(test);
        }
        self.visit_stmt_list(&case.consequent);
    }
}

// ---------------------------------------------------------------------------
// Pass 2: Constant StringView Unwrapping (`has_prefix` / `has_suffix` / `equal`)
// ---------------------------------------------------------------------------

#[derive(Clone, Copy, PartialEq, Eq)]
enum SvCallKind {
    SvHasPrefix,
    SvHasSuffix,
    SvEqual,
    StrHasPrefix,
}

struct SvCallSite {
    call_span: Span,
    kind: SvCallKind,
    other_arg_span: Span,
    sv_sym: SymbolId,
}

fn unwrap_const_stringview_matches(
    source: &str,
    filename: &str,
    source_type: SourceType,
    stats: &mut StrMatchStats,
) -> Result<String, String> {
    if !source.contains("_M0TPC16string10StringView") {
        return Ok(source.to_owned());
    }
    let allocator = Allocator::default();
    let parsed = Parser::new(&allocator, source, source_type).parse();
    if let Some(err) = parsed.diagnostics.errors().next() {
        return Err(format!(
            "js optimize (str_match sv) parse error in '{filename}': {err}"
        ));
    }
    let program: &Program<'_> = &parsed.program;
    let scoping = SemanticBuilder::new().build(program).semantic.into_scoping();

    // 1. Collect top-level immutable `var c = new _M0TPC16string10StringView("lit", 0, len)`
    //    where `len == lit.encode_utf16().count()`.
    let mut sv_candidates: HashMap<SymbolId, (Span, Span)> = HashMap::new(); // sym -> (init_span, lit_span)
    for stmt in &program.body {
        let Statement::VariableDeclaration(vdecl) = stmt else {
            continue;
        };
        for decl in &vdecl.declarations {
            let BindingPattern::BindingIdentifier(bi) = &decl.id else {
                continue;
            };
            let Some(init) = &decl.init else {
                continue;
            };
            let Expression::NewExpression(ne) = init.without_parentheses() else {
                continue;
            };
            if !ne.callee.is_specific_id("_M0TPC16string10StringView") || ne.arguments.len() != 3 {
                continue;
            }
            let (Some(a0), Some(a1), Some(a2)) = (
                ne.arguments[0].as_expression(),
                ne.arguments[1].as_expression(),
                ne.arguments[2].as_expression(),
            ) else {
                continue;
            };
            let Expression::StringLiteral(lit) = a0.without_parentheses() else {
                continue;
            };
            let Some(lit_str) = lit.value.as_str() else {
                continue;
            };
            if match_nonneg_u32(a1) != Some(0) {
                continue;
            }
            let utf16_len = lit_str.encode_utf16().count() as u32;
            if match_nonneg_u32(a2) != Some(utf16_len) {
                continue;
            }
            let sym = bi.symbol_id();
            // Must never be reassigned
            if scoping.get_resolved_references(sym).any(|r| r.is_write()) {
                continue;
            }
            sv_candidates.insert(sym, (init.span(), lit.span));
        }
    }
    if sv_candidates.is_empty() {
        return Ok(source.to_owned());
    }

    // 2. Collect all call sites matching `StringView::{has_prefix, has_suffix, equal}` or `String::has_prefix`
    struct SvCallFinder<'s> {
        scoping: &'s Scoping,
        candidates: &'s HashMap<SymbolId, (Span, Span)>,
        calls: Vec<SvCallSite>,
        has_eval_or_with: bool,
    }
    impl<'a> Visit<'a> for SvCallFinder<'_> {
        fn visit_with_statement(&mut self, _: &WithStatement<'a>) {
            self.has_eval_or_with = true;
        }
        fn visit_call_expression(&mut self, call: &CallExpression<'a>) {
            if call.arguments.len() == 2 {
                if let Expression::Identifier(callee) = call.callee.without_parentheses() {
                    let kind = match callee.name.as_str() {
                        "_M0MPC16string10StringView11has__prefix" => Some(SvCallKind::SvHasPrefix),
                        "_M0MPC16string10StringView11has__suffix" => Some(SvCallKind::SvHasSuffix),
                        "_M0IPC16string10StringViewPB2Eq5equal" => Some(SvCallKind::SvEqual),
                        "_M0MPC16string6String11has__prefix" => Some(SvCallKind::StrHasPrefix),
                        _ => None,
                    };
                    if let Some(kind) = kind {
                        if let (Some(a0), Some(a1)) = (
                            call.arguments[0].as_expression(),
                            call.arguments[1].as_expression(),
                        ) {
                            let mut matched = false;
                            if let Expression::Identifier(id1) = a1.without_parentheses() {
                                if let Some(sym) =
                                    self.scoping.get_reference(id1.reference_id()).symbol_id()
                                {
                                    if self.candidates.contains_key(&sym) {
                                        self.calls.push(SvCallSite {
                                            call_span: call.span,
                                            kind,
                                            other_arg_span: a0.span(),
                                            sv_sym: sym,
                                        });
                                        matched = true;
                                    }
                                }
                            }
                            if !matched && kind == SvCallKind::SvEqual {
                                if let Expression::Identifier(id0) = a0.without_parentheses() {
                                    if let Some(sym) =
                                        self.scoping.get_reference(id0.reference_id()).symbol_id()
                                    {
                                        if self.candidates.contains_key(&sym) {
                                            self.calls.push(SvCallSite {
                                                call_span: call.span,
                                                kind,
                                                other_arg_span: a1.span(),
                                                sv_sym: sym,
                                            });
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

    let mut finder = SvCallFinder {
        scoping: &scoping,
        candidates: &sv_candidates,
        calls: Vec::new(),
        has_eval_or_with: false,
    };
    finder.visit_program(program);
    if finder.has_eval_or_with || finder.calls.is_empty() {
        return Ok(source.to_owned());
    }

    // 3. Only unwrap `sv_sym` if EVERY reference to `sv_sym` is one of these matched call sites!
    let mut matched_counts: HashMap<SymbolId, usize> = HashMap::new();
    for c in &finder.calls {
        *matched_counts.entry(c.sv_sym).or_insert(0) += 1;
    }
    let mut eligible_syms: HashSet<SymbolId> = HashSet::new();
    for (&sym, &mc) in &matched_counts {
        let total_refs = scoping.get_resolved_references(sym).count();
        if mc > 0 && mc == total_refs {
            eligible_syms.insert(sym);
        }
    }
    if eligible_syms.is_empty() {
        return Ok(source.to_owned());
    }

    // 4. Emit edits (checking non-overlapping call spans in case of nested calls)
    let mut edits: Vec<Edit> = Vec::new();
    for &sym in &eligible_syms {
        let (init_span, lit_span) = sv_candidates[&sym];
        edits.push(Edit {
            start: init_span.start,
            end: init_span.end,
            text: lit_span.source_text(source).to_owned(),
        });
    }

    let mut need_pre = false;
    let mut need_suf = false;
    let mut need_eq = false;
    let mut eligible_calls: Vec<&SvCallSite> = finder
        .calls
        .iter()
        .filter(|c| eligible_syms.contains(&c.sv_sym))
        .collect();
    eligible_calls.sort_by_key(|c| (c.call_span.start, std::cmp::Reverse(c.call_span.end)));
    let mut last_end = 0u32;
    let mut skipped_syms: HashSet<SymbolId> = HashSet::new();
    for c in &eligible_calls {
        if c.call_span.start < last_end {
            skipped_syms.insert(c.sv_sym);
        } else {
            last_end = c.call_span.end;
        }
    }
    if !skipped_syms.is_empty() {
        eligible_syms.retain(|s| !skipped_syms.contains(s));
        edits.retain(|e| {
            eligible_syms
                .iter()
                .any(|s| sv_candidates[s].0.start == e.start && sv_candidates[s].0.end == e.end)
        });
    }
    if eligible_syms.is_empty() {
        return Ok(source.to_owned());
    }

    for c in eligible_calls {
        if !eligible_syms.contains(&c.sv_sym) {
            continue;
        }
        let sv_name = scoping.symbol_name(c.sv_sym);
        let other_src = c.other_arg_span.source_text(source);
        let repl = match c.kind {
            SvCallKind::SvHasPrefix => {
                need_pre = true;
                format!("_M0FPB11__mx_sv_pre({other_src}, {sv_name})")
            }
            SvCallKind::SvHasSuffix => {
                need_suf = true;
                format!("_M0FPB11__mx_sv_suf({other_src}, {sv_name})")
            }
            SvCallKind::SvEqual => {
                need_eq = true;
                format!("_M0FPB10__mx_sv_eq({other_src}, {sv_name})")
            }
            SvCallKind::StrHasPrefix => {
                format!("({other_src}).startsWith({sv_name})")
            }
        };
        edits.push(Edit {
            start: c.call_span.start,
            end: c.call_span.end,
            text: repl,
        });
    }

    let mut out = apply_edits(source, edits)?;
    let mut helpers = String::new();
    if need_pre {
        helpers.push_str(
            "function _M0FPB11__mx_sv_pre(v, s) { return (v.end - v.start | 0) >= s.length && v.str.startsWith(s, v.start); }\n",
        );
    }
    if need_suf {
        helpers.push_str(
            "function _M0FPB11__mx_sv_suf(v, s) { return (v.end - v.start | 0) >= s.length && v.str.endsWith(s, v.end); }\n",
        );
    }
    if need_eq {
        helpers.push_str(
            "function _M0FPB10__mx_sv_eq(v, s) { return (v.end - v.start | 0) === s.length && v.str.startsWith(s, v.start); }\n",
        );
    }
    if !helpers.is_empty() {
        out = format!("{helpers}{out}");
    }
    stats.stringview_consts_unwrapped += eligible_syms.len();
    Ok(out)
}

/// Runs both `charCodeAt` match-chain collapsing and constant `StringView` match unwrapping.
pub fn run_str_match_opts(
    source: &str,
    filename: &str,
    source_type: SourceType,
) -> Result<(String, StrMatchStats), String> {
    let mut stats = StrMatchStats::default();
    let mut current = source.to_owned();

    // Pass 1: charCodeAt chain -> startsWith
    if current.contains(".charCodeAt(") {
        let allocator = Allocator::default();
        let parsed = Parser::new(&allocator, &current, source_type).parse();
        if let Some(err) = parsed.diagnostics.errors().next() {
            return Err(format!(
                "js optimize (str_match charcode) parse error in '{filename}': {err}"
            ));
        }
        let program: &Program<'_> = &parsed.program;
        let scoping = SemanticBuilder::new().build(program).semantic.into_scoping();
        let mut pass = CharCodeChainPass {
            source: &current,
            scoping: &scoping,
            has_eval_or_with: false,
            edits: Vec::new(),
            stats: &mut stats,
        };
        pass.visit_program(program);
        if !pass.has_eval_or_with && !pass.edits.is_empty() {
            current = apply_edits(&current, pass.edits)?;
        }
    }

    // Pass 2: constant StringView unwrap
    current = unwrap_const_stringview_matches(&current, filename, source_type, &mut stats)?;

    Ok((current, stats))
}
