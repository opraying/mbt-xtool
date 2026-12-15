//! Bottom-up MoonBit-JS control-flow & primitive lowering passes:
//!
//! 1. `canonicalize_loops`:
//!    Rewrites MoonBit's tail-recursion loop pattern:
//!      ```js
//!      for (;;) {
//!        const _tmp = i;
//!        if (_tmp < n) {
//!          ...body using _tmp...
//!          i = _tmp + 1 | 0;
//!          continue;
//!        } else {
//!          break;
//!        }
//!      }
//!      ```
//!    into canonical counted `for (; i < n; i = i + 1 | 0) { ... }` or `while (i < n) { ... }`
//!    whenever `oxc_semantic` proves `_tmp` is not captured by any nested closure,
//!    `_tmp` is never mutated, and `i` is not read inside the loop body.
//!
//! 2. `collapse_ssa_if_assign`:
//!    Rewrites MoonBit's SSA branch lowering:
//!      `let x; if (cond) { x = A; } else { x = B; }` -> `let x = cond ? A : B;`
//!    when `x` is not referenced inside `cond`.
//!
//! 3. `strip_redundant_int32_coercion`:
//!    Strips redundant outer `| 0` when the operand is already guaranteed signed
//!    32-bit int (`|`, `&`, `^`, `<<`, `>>`, `~`, `Math.imul(...)`).
//!
//! 4. `alias_hot_builtins`:
//!    Hoists `BigInt.asUintN`, `BigInt.asIntN`, and `Math.imul` into top-level
//!    local const aliases when called >= 4 times (ECMA-262 unbound-safe, zero
//!    extra call frame, eliminates repeated property lookups and saves ~11B/call).

use std::collections::{HashMap, HashSet};

use oxc_allocator::Allocator;
use oxc_ast::ast::{
    AssignmentOperator, AssignmentTarget, BinaryExpression, BinaryOperator, BindingPattern,
    BlockStatement, BreakStatement, CallExpression, ContinueStatement, Expression, ForStatement,
    Function, IdentifierReference, Program, Statement, StaticMemberExpression, UnaryOperator,
    VariableDeclarationKind, WithStatement,
};
use oxc_ast_visit::{walk, Visit};
use oxc_parser::Parser;
use oxc_semantic::{ScopeFlags, ScopeId, Scoping, SemanticBuilder, SymbolId};
use oxc_span::{GetSpan, SourceType, Span};

use super::lower_esm::Edit;
use super::optimize::apply_edits;

#[derive(Clone, Debug, Default)]
pub struct LoopCanonStats {
    pub loops_canonicalized: usize,
    pub ssa_ifs_collapsed: usize,
    pub redundant_or0_stripped: usize,
    pub builtins_aliased: usize,
    pub trailing_undef_args_stripped: usize,
}

// ---------------------------------------------------------------------------
// 1. Tail-rec `for (;;)` loop canonicalization + SSA `let x; if (...)` collapse
// ---------------------------------------------------------------------------

struct ClosureCaptureScan<'s> {
    scoping: &'s Scoping,
    target_sym: SymbolId,
    fn_depth: usize,
    captured_by_closure: bool,
    ref_spans: Vec<Span>,
    shorthand_val_spans: HashSet<Span>,
}

impl<'a> Visit<'a> for ClosureCaptureScan<'_> {
    fn visit_function(&mut self, func: &Function<'a>, flags: ScopeFlags) {
        self.fn_depth += 1;
        walk::walk_function(self, func, flags);
        self.fn_depth -= 1;
    }

    fn visit_arrow_function_expression(&mut self, arrow: &oxc_ast::ast::ArrowFunctionExpression<'a>) {
        self.fn_depth += 1;
        walk::walk_arrow_function_expression(self, arrow);
        self.fn_depth -= 1;
    }

    fn visit_object_property(&mut self, prop: &oxc_ast::ast::ObjectProperty<'a>) {
        if prop.shorthand {
            if let Expression::Identifier(val_id) = &prop.value {
                self.shorthand_val_spans.insert(val_id.span);
                if self.scoping.get_reference(val_id.reference_id()).symbol_id()
                    == Some(self.target_sym)
                {
                    // Bail out on shorthand `{ _tmp }` to keep substitution trivial and exact.
                    self.captured_by_closure = true;
                }
                return;
            }
        }
        walk::walk_object_property(self, prop);
    }

    fn visit_identifier_reference(&mut self, id: &IdentifierReference<'a>) {
        if self.shorthand_val_spans.contains(&id.span) {
            return;
        }
        let r = self.scoping.get_reference(id.reference_id());
        if r.symbol_id() == Some(self.target_sym) {
            if self.fn_depth > 0 || r.is_write() {
                self.captured_by_closure = true;
            } else {
                self.ref_spans.push(id.span);
            }
        }
    }
}

struct LoopVarReadScan<'s> {
    scoping: &'s Scoping,
    loop_var: SymbolId,
    has_read: bool,
    has_inner_continue: bool,
    has_unlabeled_break: bool,
    has_nested_write: bool,
    /// Minimum `span.end` of any write to `loop_var` (tracks earliest completion of a write).
    min_write_end: u32,
    /// Minimum `span.start` of any non-`=` write (e.g. `++v`, `v += ...`, or write inside non-stmt expr).
    has_complex_write: bool,
    loop_depth: usize,
}

impl<'a> Visit<'a> for LoopVarReadScan<'_> {
    fn visit_for_statement(&mut self, it: &ForStatement<'a>) {
        self.loop_depth += 1;
        walk::walk_for_statement(self, it);
        self.loop_depth -= 1;
    }
    fn visit_while_statement(&mut self, it: &oxc_ast::ast::WhileStatement<'a>) {
        self.loop_depth += 1;
        walk::walk_while_statement(self, it);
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
    fn visit_continue_statement(&mut self, cont: &ContinueStatement<'a>) {
        if self.loop_depth == 0 && cont.label.is_none() {
            self.has_inner_continue = true;
        }
    }
    fn visit_break_statement(&mut self, brk: &BreakStatement<'a>) {
        if self.loop_depth == 0 && brk.label.is_none() {
            self.has_unlabeled_break = true;
        }
    }
    fn visit_assignment_expression(&mut self, assign: &oxc_ast::ast::AssignmentExpression<'a>) {
        if let AssignmentTarget::AssignmentTargetIdentifier(id) = &assign.left {
            if self.scoping.get_reference(id.reference_id()).symbol_id() == Some(self.loop_var) {
                if self.loop_depth > 0 {
                    self.has_nested_write = true;
                }
                if assign.operator != AssignmentOperator::Assign {
                    self.has_complex_write = true;
                }
                if assign.span.end < self.min_write_end {
                    self.min_write_end = assign.span.end;
                }
            }
        }
        walk::walk_assignment_expression(self, assign);
    }

    fn visit_update_expression(&mut self, upd: &oxc_ast::ast::UpdateExpression<'a>) {
        if let oxc_ast::ast::SimpleAssignmentTarget::AssignmentTargetIdentifier(id) = &upd.argument
        {
            if self.scoping.get_reference(id.reference_id()).symbol_id() == Some(self.loop_var) {
                self.has_complex_write = true;
                if upd.span.end < self.min_write_end {
                    self.min_write_end = upd.span.end;
                }
            }
        }
        walk::walk_update_expression(self, upd);
    }

    fn visit_identifier_reference(&mut self, id: &IdentifierReference<'a>) {
        let r = self.scoping.get_reference(id.reference_id());
        if r.symbol_id() == Some(self.loop_var) {
            if r.is_read() {
                self.has_read = true;
            }
            if r.is_write() && id.span.end < self.min_write_end && self.loop_depth > 0 {
                self.has_nested_write = true;
            }
        }
    }
}

fn is_plain_break(stmt: &Statement<'_>) -> bool {
    match stmt {
        Statement::BreakStatement(b) => b.label.is_none(),
        Statement::BlockStatement(blk) => {
            blk.body.len() == 1 && matches!(&blk.body[0], Statement::BreakStatement(b) if b.label.is_none())
        }
        _ => false,
    }
}

fn substitute_spans(source: &str, span: Span, ref_spans: &[Span], replacement: &str) -> String {
    let mut sorted: Vec<Span> = ref_spans
        .iter()
        .copied()
        .filter(|s| s.start >= span.start && s.end <= span.end)
        .collect();
    sorted.sort_by_key(|s| (s.start, s.end));
    let mut out = String::with_capacity((span.end - span.start) as usize);
    let mut cursor = span.start;
    for s in sorted {
        if s.start < cursor {
            continue;
        }
        out.push_str(&source[cursor as usize..s.start as usize]);
        out.push_str(replacement);
        cursor = s.end;
    }
    out.push_str(&source[cursor as usize..span.end as usize]);
    out
}

fn extract_single_assign_to<'a>(
    stmt: &'a Statement<'a>,
    target_sym: SymbolId,
    scoping: &Scoping,
) -> Option<&'a Expression<'a>> {
    let inner = match stmt {
        Statement::BlockStatement(blk) if blk.body.len() == 1 => &blk.body[0],
        other => other,
    };
    let Statement::ExpressionStatement(es) = inner else {
        return None;
    };
    let Expression::AssignmentExpression(assign) = es.expression.without_parentheses() else {
        return None;
    };
    if assign.operator != AssignmentOperator::Assign {
        return None;
    }
    let AssignmentTarget::AssignmentTargetIdentifier(id) = &assign.left else {
        return None;
    };
    if scoping.get_reference(id.reference_id()).symbol_id() != Some(target_sym) {
        return None;
    }
    Some(&assign.right)
}

struct SymMentionScan<'s> {
    scoping: &'s Scoping,
    target: SymbolId,
    mentioned: bool,
}

impl<'a> Visit<'a> for SymMentionScan<'_> {
    fn visit_identifier_reference(&mut self, id: &IdentifierReference<'a>) {
        if self.scoping.get_reference(id.reference_id()).symbol_id() == Some(self.target) {
            self.mentioned = true;
        }
    }
}

struct ControlFlowPass<'s> {
    source: &'s str,
    scoping: &'s Scoping,
    scope_stack: Vec<ScopeId>,
    has_eval_or_with: bool,
    edits: Vec<Edit>,
    stats: &'s mut LoopCanonStats,
    do_loops: bool,
    do_ssa_ifs: bool,
}

impl ControlFlowPass<'_> {
    fn is_shadowed(&self, name: &str, expected: SymbolId) -> bool {
        if let Some(&sid) = self.scope_stack.last() {
            for anc in self.scoping.scope_ancestors(sid) {
                if let Some(found) = self.scoping.get_binding(anc, name.into()) {
                    return found != expected;
                }
            }
        }
        false
    }

    fn try_canonicalize_loop(
        &mut self,
        loop_span: Span,
        body: &Statement<'_>,
    ) -> bool {
        // Match `while (true)` / `for (;;)` with:
        //   `{ const tmp = v; if (cond) { body } else { break; } }`
        // or simple:
        //   `{ if (cond) { body } else { break; } }`
        let Statement::BlockStatement(blk) = body else {
            return false;
        };
        if blk.body.len() == 1 {
            // Simple `while (true) { if (cond) { body } else { break; } }` -> `while (cond) { body }`
            let Statement::IfStatement(if_stmt) = &blk.body[0] else {
                return false;
            };
            let Some(alt) = &if_stmt.alternate else {
                return false;
            };
            if !is_plain_break(alt) {
                return false;
            }
            let Statement::BlockStatement(cons_blk) = &if_stmt.consequent else {
                return false;
            };
            let mut body_len = cons_blk.body.len();
            if body_len > 0
                && matches!(&cons_blk.body[body_len - 1], Statement::ContinueStatement(c) if c.label.is_none())
            {
                body_len -= 1;
            }
            let test_str = if_stmt.test.span().source_text(self.source);
            let mut parts = Vec::with_capacity(body_len);
            for s in &cons_blk.body[..body_len] {
                parts.push(s.span().source_text(self.source));
            }
            self.edits.push(Edit {
                start: loop_span.start,
                end: loop_span.end,
                text: format!("while ({test_str}) {{ {} }}", parts.join(" ")),
            });
            self.stats.loops_canonicalized += 1;
            return true;
        }
        if blk.body.len() != 2 {
            return false;
        }
        let Statement::VariableDeclaration(vdecl) = &blk.body[0] else {
            return false;
        };
        if vdecl.declarations.len() != 1 {
            return false;
        }
        let decl = &vdecl.declarations[0];
        let BindingPattern::BindingIdentifier(tmp_bi) = &decl.id else {
            return false;
        };
        let Some(Expression::Identifier(v_id)) = decl.init.as_ref().map(|e| e.without_parentheses())
        else {
            return false;
        };
        let Some(v_sym) = self.scoping.get_reference(v_id.reference_id()).symbol_id() else {
            return false;
        };
        let tmp_sym = tmp_bi.symbol_id();
        let v_name = self.scoping.symbol_name(v_sym);

        let Statement::IfStatement(if_stmt) = &blk.body[1] else {
            return false;
        };
        let Some(alt) = &if_stmt.alternate else {
            return false;
        };
        if !is_plain_break(alt) {
            return false;
        }
        let Statement::BlockStatement(cons_blk) = &if_stmt.consequent else {
            return false;
        };

        // Ensure `v` is not shadowed in the loop block
        if let Some(sid) = blk.scope_id.get() {
            if let Some(found) = self.scoping.get_binding(sid, v_name.into()) {
                if found != v_sym {
                    return false;
                }
            }
        }
        if let Some(sid) = cons_blk.scope_id.get() {
            if let Some(found) = self.scoping.get_binding(sid, v_name.into()) {
                if found != v_sym {
                    return false;
                }
            }
        }

        // Check `tmp` is never mutated and never captured by any inner closure
        let mut cap_scan = ClosureCaptureScan {
            scoping: self.scoping,
            target_sym: tmp_sym,
            fn_depth: 0,
            captured_by_closure: false,
            ref_spans: Vec::new(),
            shorthand_val_spans: HashSet::new(),
        };
        cap_scan.visit_if_statement(if_stmt);
        if cap_scan.captured_by_closure {
            return false;
        }

        // Check `v` is NEVER read inside `if_stmt`, and NO read of `tmp` occurs
        // after ANY write to `v` (prevents live-range interference such as
        // `v = tmp + 1; cond = tmp < N;`).
        let mut read_scan = LoopVarReadScan {
            scoping: self.scoping,
            loop_var: v_sym,
            has_read: false,
            has_inner_continue: false,
            has_unlabeled_break: false,
            has_nested_write: false,
            min_write_end: u32::MAX,
            has_complex_write: false,
            loop_depth: 0,
        };
        read_scan.visit_expression(&if_stmt.test);
        for s in &cons_blk.body {
            read_scan.visit_statement(s);
        }
        let max_tmp_read_end = cap_scan
            .ref_spans
            .iter()
            .map(|s| s.end)
            .max()
            .unwrap_or(0);
        if read_scan.has_read
            || read_scan.has_nested_write
            || read_scan.has_complex_write
            || max_tmp_read_end > read_scan.min_write_end
        {
            return false;
        }

        // Check if `cons_blk.body` ends with `v = <next>;` (optionally followed by `continue;`)
        // AND has NO other unlabeled `continue;` statements inside the body.
        let mut body_len = cons_blk.body.len();
        let has_trailing_continue = body_len > 0
            && matches!(&cons_blk.body[body_len - 1], Statement::ContinueStatement(c) if c.label.is_none());
        if has_trailing_continue {
            body_len -= 1;
        }

        let mut inner_cont_scan = LoopVarReadScan {
            scoping: self.scoping,
            loop_var: v_sym,
            has_read: false,
            has_inner_continue: false,
            has_unlabeled_break: false,
            has_nested_write: false,
            min_write_end: u32::MAX,
            has_complex_write: false,
            loop_depth: 0,
        };
        for s in &cons_blk.body[..body_len] {
            inner_cont_scan.visit_statement(s);
        }

        let test_str = substitute_spans(self.source, if_stmt.test.span(), &cap_scan.ref_spans, v_name);

        let update_opt: Option<(String, usize)> = if !inner_cont_scan.has_inner_continue && body_len > 0
        {
            if let Statement::ExpressionStatement(es) = &cons_blk.body[body_len - 1] {
                if let Expression::AssignmentExpression(assign) = es.expression.without_parentheses()
                {
                    if assign.operator == AssignmentOperator::Assign {
                        if let AssignmentTarget::AssignmentTargetIdentifier(id) = &assign.left {
                            if self.scoping.get_reference(id.reference_id()).symbol_id() == Some(v_sym)
                            {
                                // Ensure `<next>` does NOT reference any block-scoped variable
                                // declared inside `cons_blk` (which would be out of scope in
                                // a `for (; test; update)` header!).
                                let cons_scope = cons_blk.scope_id.get();
                                let mut rhs_refs_body_local = false;
                                if let Some(csid) = cons_scope {
                                    let mut body_locals = HashSet::new();
                                    for (_, &sym) in self.scoping.get_bindings(csid) {
                                        body_locals.insert(sym);
                                    }
                                    if !body_locals.is_empty() {
                                        struct BodyLocalScan<'s> {
                                            scoping: &'s Scoping,
                                            body_locals: &'s HashSet<SymbolId>,
                                            found: bool,
                                        }
                                        impl<'a> Visit<'a> for BodyLocalScan<'_> {
                                            fn visit_identifier_reference(
                                                &mut self,
                                                id: &IdentifierReference<'a>,
                                            ) {
                                                if let Some(sym) = self
                                                    .scoping
                                                    .get_reference(id.reference_id())
                                                    .symbol_id()
                                                {
                                                    if self.body_locals.contains(&sym) {
                                                        self.found = true;
                                                    }
                                                }
                                            }
                                        }
                                        let mut bls = BodyLocalScan {
                                            scoping: self.scoping,
                                            body_locals: &body_locals,
                                            found: false,
                                        };
                                        bls.visit_expression(&assign.right);
                                        rhs_refs_body_local = bls.found;
                                    }
                                }
                                if !rhs_refs_body_local {
                                    let upd = substitute_spans(
                                        self.source,
                                        assign.span,
                                        &cap_scan.ref_spans,
                                        v_name,
                                    );
                                    Some((upd, body_len - 1))
                                } else {
                                    None
                                }
                            } else {
                                None
                            }
                        } else {
                            None
                        }
                    } else {
                        None
                    }
                } else {
                    None
                }
            } else {
                None
            }
        } else {
            None
        };

        let (header, keep_count) = match update_opt {
            Some((upd, keep)) => (format!("for (; {test_str}; {upd})"), keep),
            None => (format!("while ({test_str})"), body_len),
        };

        let mut body_parts = Vec::with_capacity(keep_count);
        for s in &cons_blk.body[..keep_count] {
            body_parts.push(substitute_spans(
                self.source,
                s.span(),
                &cap_scan.ref_spans,
                v_name,
            ));
        }

        self.edits.push(Edit {
            start: loop_span.start,
            end: loop_span.end,
            text: format!("{header} {{ {} }}", body_parts.join(" ")),
        });
        self.stats.loops_canonicalized += 1;
        true
    }
}

impl<'a> Visit<'a> for ControlFlowPass<'_> {
    fn visit_with_statement(&mut self, _it: &WithStatement<'a>) {
        self.has_eval_or_with = true;
    }

    fn visit_call_expression(&mut self, call: &CallExpression<'a>) {
        if let Expression::Identifier(id) = call.callee.without_parentheses() {
            if id.name == "eval" {
                self.has_eval_or_with = true;
            }
        }
        walk::walk_call_expression(self, call);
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

    fn visit_block_statement(&mut self, block: &BlockStatement<'a>) {
        if let Some(sid) = block.scope_id.get() {
            self.scope_stack.push(sid);
        }
        // Scan adjacent pairs for SSA `let x; if (cond) { x = A; } else { x = B; }`
        let mut skip_next = false;
        let stmts = &block.body;
        for i in 0..stmts.len() {
            if skip_next {
                skip_next = false;
                continue;
            }
            if self.do_ssa_ifs && i + 1 < stmts.len() {
                if let (Statement::VariableDeclaration(vdecl), Statement::IfStatement(if_stmt)) =
                    (&stmts[i], &stmts[i + 1])
                {
                    if vdecl.kind == VariableDeclarationKind::Let
                        && vdecl.declarations.len() == 1
                        && vdecl.declarations[0].init.is_none()
                    {
                        if let BindingPattern::BindingIdentifier(bi) = &vdecl.declarations[0].id {
                            if let Some(alt) = &if_stmt.alternate {
                                let sym = bi.symbol_id();
                                if let (Some(rhs_a), Some(rhs_b)) = (
                                    extract_single_assign_to(&if_stmt.consequent, sym, self.scoping),
                                    extract_single_assign_to(alt, sym, self.scoping),
                                ) {
                                    let mut mention = SymMentionScan {
                                        scoping: self.scoping,
                                        target: sym,
                                        mentioned: false,
                                    };
                                    mention.visit_expression(&if_stmt.test);
                                    mention.visit_expression(rhs_a);
                                    mention.visit_expression(rhs_b);
                                    if !mention.mentioned && !self.is_shadowed(bi.name.as_str(), sym) {
                                        let cond_s = if_stmt.test.span().source_text(self.source);
                                        let a_s = rhs_a.span().source_text(self.source);
                                        let b_s = rhs_b.span().source_text(self.source);
                                        self.edits.push(Edit {
                                            start: vdecl.span.start,
                                            end: if_stmt.span.end,
                                            text: format!(
                                                "let {} = ({cond_s}) ? ({a_s}) : ({b_s});",
                                                bi.name.as_str()
                                            ),
                                        });
                                        self.stats.ssa_ifs_collapsed += 1;
                                        skip_next = true;
                                        continue;
                                    }
                                }
                            }
                        }
                    }
                }
            }
            self.visit_statement(&stmts[i]);
        }
        if block.scope_id.get().is_some() {
            self.scope_stack.pop();
        }
    }

    fn visit_for_statement(&mut self, stmt: &ForStatement<'a>) {
        if self.do_loops
            && stmt.init.is_none()
            && stmt.test.is_none()
            && stmt.update.is_none()
            && self.try_canonicalize_loop(stmt.span, &stmt.body)
        {
            return;
        }
        walk::walk_for_statement(self, stmt);
    }

    fn visit_while_statement(&mut self, stmt: &oxc_ast::ast::WhileStatement<'a>) {
        let is_always_true = matches!(
            stmt.test.without_parentheses(),
            Expression::BooleanLiteral(b) if b.value
        );
        if self.do_loops && is_always_true && self.try_canonicalize_loop(stmt.span, &stmt.body) {
            return;
        }
        walk::walk_while_statement(self, stmt);
    }
}

// ---------------------------------------------------------------------------
// 2. Redundant `| 0` stripping + Unbound Builtin Aliasing
// ---------------------------------------------------------------------------

fn is_guaranteed_int32(expr: &Expression<'_>) -> bool {
    match expr.without_parentheses() {
        Expression::BinaryExpression(bin) => matches!(
            bin.operator,
            BinaryOperator::BitwiseOR
                | BinaryOperator::BitwiseAnd
                | BinaryOperator::BitwiseXOR
                | BinaryOperator::ShiftLeft
                | BinaryOperator::ShiftRight
        ),
        Expression::UnaryExpression(u) => u.operator == UnaryOperator::BitwiseNot,
        Expression::CallExpression(call) => {
            if let Expression::StaticMemberExpression(mem) = call.callee.without_parentheses() {
                if let Expression::Identifier(obj) = mem.object.without_parentheses() {
                    return obj.name == "Math"
                        && matches!(mem.property.name.as_str(), "imul" | "clz32");
                }
            }
            false
        }
        Expression::NumericLiteral(n) => {
            n.value.fract() == 0.0 && n.value >= (i32::MIN as f64) && n.value <= (i32::MAX as f64)
        }
        _ => false,
    }
}

struct RedundantOr0Pass<'s> {
    source: &'s str,
    edits: Vec<Edit>,
    stripped: usize,
}

impl<'a> Visit<'a> for RedundantOr0Pass<'_> {
    fn visit_binary_expression(&mut self, bin: &BinaryExpression<'a>) {
        if bin.operator == BinaryOperator::BitwiseOR {
            if let Expression::NumericLiteral(n) = bin.right.without_parentheses() {
                if n.value == 0.0 && is_guaranteed_int32(&bin.left) {
                    let lhs = bin.left.span().source_text(self.source);
                    self.edits.push(Edit {
                        start: bin.span.start,
                        end: bin.span.end,
                        text: format!("({lhs})"),
                    });
                    self.stripped += 1;
                    return;
                }
            }
        }
        walk::walk_binary_expression(self, bin);
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
enum HotBuiltin {
    BigIntAsUintN,
    BigIntAsIntN,
    MathImul,
}

impl HotBuiltin {
    fn alias_name(self) -> &'static str {
        match self {
            Self::BigIntAsUintN => "__mx_bi_u",
            Self::BigIntAsIntN => "__mx_bi_i",
            Self::MathImul => "__mx_imul",
        }
    }
    fn expr_src(self) -> &'static str {
        match self {
            Self::BigIntAsUintN => "BigInt.asUintN",
            Self::BigIntAsIntN => "BigInt.asIntN",
            Self::MathImul => "Math.imul",
        }
    }
}

struct HotBuiltinScan {
    hits: HashMap<HotBuiltin, Vec<Span>>,
    has_shadow_risk: bool,
}

impl<'a> Visit<'a> for HotBuiltinScan {
    fn visit_with_statement(&mut self, _it: &WithStatement<'a>) {
        self.has_shadow_risk = true;
    }

    fn visit_call_expression(&mut self, call: &CallExpression<'a>) {
        if let Expression::StaticMemberExpression(mem) = call.callee.without_parentheses() {
            if call.callee.span() == mem.span {
                if let Some(kind) = match_hot_builtin(mem) {
                    self.hits.entry(kind).or_default().push(mem.span);
                }
            }
        }
        walk::walk_call_expression(self, call);
    }
}

fn match_hot_builtin(mem: &StaticMemberExpression<'_>) -> Option<HotBuiltin> {
    let Expression::Identifier(obj) = mem.object.without_parentheses() else {
        return None;
    };
    match (obj.name.as_str(), mem.property.name.as_str()) {
        ("BigInt", "asUintN") => Some(HotBuiltin::BigIntAsUintN),
        ("BigInt", "asIntN") => Some(HotBuiltin::BigIntAsIntN),
        ("Math", "imul") => Some(HotBuiltin::MathImul),
        _ => None,
    }
}

pub fn run_loop_canon_and_builtins(
    source: &str,
    filename: &str,
    source_type: SourceType,
    alias_builtins: bool,
) -> Result<(String, LoopCanonStats), String> {
    let mut stats = LoopCanonStats::default();
    let mut current = source.to_owned();

    // Sub-pass 1a: SSA `let x; if (c) x=A; else x=B;` collapse (runs BEFORE loop canon
    // so SSA branches inside tail-rec loops are collapsed before loop bodies are rewritten).
    {
        let allocator = Allocator::default();
        let parsed = Parser::new(&allocator, &current, source_type).parse();
        if let Some(err) = parsed.diagnostics.errors().next() {
            return Err(format!(
                "js optimize (ssa_if) parse error in '{filename}': {err}"
            ));
        }
        let program: &Program<'_> = &parsed.program;
        let scoping = SemanticBuilder::new().build(program).semantic.into_scoping();
        let mut cf = ControlFlowPass {
            source: &current,
            scoping: &scoping,
            scope_stack: vec![scoping.root_scope_id()],
            has_eval_or_with: false,
            edits: Vec::new(),
            stats: &mut stats,
            do_loops: false,
            do_ssa_ifs: true,
        };
        cf.visit_program(program);
        if !cf.has_eval_or_with && !cf.edits.is_empty() {
            current = apply_edits(&current, cf.edits)?;
        }
    }

    // Sub-pass 1b: Control-flow canonicalization (for(;;) tail-rec -> for/while)
    {
        let allocator = Allocator::default();
        let parsed = Parser::new(&allocator, &current, source_type).parse();
        if let Some(err) = parsed.diagnostics.errors().next() {
            return Err(format!(
                "js optimize (loop_canon) parse error in '{filename}': {err}"
            ));
        }
        let program: &Program<'_> = &parsed.program;
        let scoping = SemanticBuilder::new().build(program).semantic.into_scoping();
        let mut cf = ControlFlowPass {
            source: &current,
            scoping: &scoping,
            scope_stack: vec![scoping.root_scope_id()],
            has_eval_or_with: false,
            edits: Vec::new(),
            stats: &mut stats,
            do_loops: true,
            do_ssa_ifs: false,
        };
        cf.visit_program(program);
        if !cf.has_eval_or_with && !cf.edits.is_empty() {
            current = apply_edits(&current, cf.edits)?;
        }
    }

    // Sub-pass 2: Strip redundant `| 0` on already-int32 expressions
    {
        let allocator = Allocator::default();
        let parsed = Parser::new(&allocator, &current, source_type).parse();
        if let Some(err) = parsed.diagnostics.errors().next() {
            return Err(format!(
                "js optimize (redundant_or0) parse error in '{filename}': {err}"
            ));
        }
        let mut pass = RedundantOr0Pass {
            source: &current,
            edits: Vec::new(),
            stripped: 0,
        };
        pass.visit_program(&parsed.program);
        if !pass.edits.is_empty() {
            stats.redundant_or0_stripped += pass.stripped;
            current = apply_edits(&current, pass.edits)?;
        }
    }

    // Sub-pass 2.5: Strip trailing `undefined` / `void 0` arguments on calls to known
    // functions that have no `...rest` parameter and never reference `arguments`.
    {
        let allocator = Allocator::default();
        let parsed = Parser::new(&allocator, &current, source_type).parse();
        if let Some(err) = parsed.diagnostics.errors().next() {
            return Err(format!(
                "js optimize (trailing_undef) parse error in '{filename}': {err}"
            ));
        }
        let program: &Program<'_> = &parsed.program;
        let scoping = SemanticBuilder::new().build(program).semantic.into_scoping();

        struct ArgUseScan {
            uses_arguments_or_eval: bool,
        }
        impl<'a> Visit<'a> for ArgUseScan {
            fn visit_with_statement(&mut self, _: &WithStatement<'a>) {
                self.uses_arguments_or_eval = true;
            }
            fn visit_identifier_reference(&mut self, id: &IdentifierReference<'a>) {
                if id.name == "arguments" || id.name == "eval" {
                    self.uses_arguments_or_eval = true;
                }
            }
        }

        let mut eligible_fns: HashSet<SymbolId> = HashSet::new();
        for stmt in &program.body {
            match stmt {
                Statement::FunctionDeclaration(f) => {
                    if let Some(id) = &f.id {
                        let sym = id.symbol_id();
                        if f.params.rest.is_none()
                            && !scoping.get_resolved_references(sym).any(|r| r.is_write())
                        {
                            let mut scan = ArgUseScan {
                                uses_arguments_or_eval: false,
                            };
                            if let Some(body) = &f.body {
                                scan.visit_function_body(body);
                            }
                            if !scan.uses_arguments_or_eval {
                                eligible_fns.insert(sym);
                            }
                        }
                    }
                }
                Statement::VariableDeclaration(vdecl) => {
                    for decl in &vdecl.declarations {
                        let BindingPattern::BindingIdentifier(bi) = &decl.id else {
                            continue;
                        };
                        let sym = bi.symbol_id();
                        if scoping.get_resolved_references(sym).any(|r| r.is_write()) {
                            continue;
                        }
                        if let Some(init) = &decl.init {
                            match init.without_parentheses() {
                                Expression::FunctionExpression(f) if f.params.rest.is_none() => {
                                    let mut scan = ArgUseScan {
                                        uses_arguments_or_eval: false,
                                    };
                                    if let Some(body) = &f.body {
                                        scan.visit_function_body(body);
                                    }
                                    if !scan.uses_arguments_or_eval {
                                        eligible_fns.insert(sym);
                                    }
                                }
                                Expression::ArrowFunctionExpression(a)
                                    if a.params.rest.is_none() =>
                                {
                                    let mut scan = ArgUseScan {
                                        uses_arguments_or_eval: false,
                                    };
                                    scan.visit_arrow_function_expression(a);
                                    if !scan.uses_arguments_or_eval {
                                        eligible_fns.insert(sym);
                                    }
                                }
                                _ => {}
                            }
                        }
                    }
                }
                _ => {}
            }
        }

        if !eligible_fns.is_empty() {
            struct TrailUndefPass<'s> {
                scoping: &'s Scoping,
                eligible_fns: &'s HashSet<SymbolId>,
                edits: Vec<Edit>,
                stripped: usize,
            }
            impl TrailUndefPass<'_> {
                fn is_pure_undefined(&self, expr: &Expression<'_>) -> bool {
                    match expr.without_parentheses() {
                        Expression::Identifier(id) if id.name == "undefined" => {
                            self.scoping
                                .get_reference(id.reference_id())
                                .symbol_id()
                                .is_none()
                        }
                        Expression::UnaryExpression(u)
                            if u.operator == oxc_ast::ast::UnaryOperator::Void =>
                        {
                            matches!(
                                u.argument.without_parentheses(),
                                Expression::NumericLiteral(_)
                                    | Expression::StringLiteral(_)
                                    | Expression::BooleanLiteral(_)
                                    | Expression::NullLiteral(_)
                            )
                        }
                        _ => false,
                    }
                }
            }
            impl<'a> Visit<'a> for TrailUndefPass<'_> {
                fn visit_call_expression(&mut self, call: &CallExpression<'a>) {
                    walk::walk_call_expression(self, call);
                    if call.arguments.is_empty() {
                        return;
                    }
                    let Expression::Identifier(callee) = call.callee.without_parentheses() else {
                        return;
                    };
                    let Some(sym) = self
                        .scoping
                        .get_reference(callee.reference_id())
                        .symbol_id()
                    else {
                        return;
                    };
                    if !self.eligible_fns.contains(&sym) {
                        return;
                    }
                    let n = call.arguments.len();
                    let mut trailing = 0usize;
                    for arg in call.arguments.iter().rev() {
                        let Some(expr) = arg.as_expression() else {
                            break;
                        };
                        if self.is_pure_undefined(expr) {
                            trailing += 1;
                        } else {
                            break;
                        }
                    }
                    if trailing == 0 {
                        return;
                    }
                    let del_end = call.arguments[n - 1].span().end;
                    let del_start = if trailing == n {
                        call.arguments[0].span().start
                    } else {
                        call.arguments[n - trailing - 1].span().end
                    };
                    self.edits.push(Edit {
                        start: del_start,
                        end: del_end,
                        text: String::new(),
                    });
                    self.stripped += trailing;
                }
            }
            let mut pass = TrailUndefPass {
                scoping: &scoping,
                eligible_fns: &eligible_fns,
                edits: Vec::new(),
                stripped: 0,
            };
            pass.visit_program(program);
            if !pass.edits.is_empty() {
                stats.trailing_undef_args_stripped += pass.stripped;
                current = apply_edits(&current, pass.edits)?;
            }
        }
    }

    // Sub-pass 3: Unbound hot builtin aliasing (`BigInt.asUintN`, `BigInt.asIntN`, `Math.imul`)
    if alias_builtins {
        let allocator = Allocator::default();
        let parsed = Parser::new(&allocator, &current, source_type).parse();
        if let Some(err) = parsed.diagnostics.errors().next() {
            return Err(format!(
                "js optimize (alias_builtins) parse error in '{filename}': {err}"
            ));
        }
        let program: &Program<'_> = &parsed.program;
        let scoping = SemanticBuilder::new().build(program).semantic.into_scoping();
        // Bail out if user code locally shadows `BigInt` or `Math` anywhere
        let root_has_shadow = scoping
            .get_binding(scoping.root_scope_id(), "BigInt".into())
            .is_some()
            || scoping
                .get_binding(scoping.root_scope_id(), "Math".into())
                .is_some();
        if !root_has_shadow {
            let mut scan = HotBuiltinScan {
                hits: HashMap::new(),
                has_shadow_risk: false,
            };
            scan.visit_program(program);
            if !scan.has_shadow_risk {
                let mut decls = Vec::new();
                let mut edits = Vec::new();
                for kind in [
                    HotBuiltin::BigIntAsUintN,
                    HotBuiltin::BigIntAsIntN,
                    HotBuiltin::MathImul,
                ] {
                    if let Some(spans) = scan.hits.get(&kind) {
                        if spans.len() >= 4 && !current.contains(kind.alias_name()) {
                            decls.push(format!("const {} = {};", kind.alias_name(), kind.expr_src()));
                            for &sp in spans {
                                edits.push(Edit {
                                    start: sp.start,
                                    end: sp.end,
                                    text: kind.alias_name().to_owned(),
                                });
                            }
                            stats.builtins_aliased += spans.len();
                        }
                    }
                }
                if !decls.is_empty() {
                    let body = apply_edits(&current, edits)?;
                    // Keep imports at top of ESM modules if any exist
                    let mut insert_at = 0usize;
                    for stmt in &program.body {
                        if matches!(stmt, Statement::ImportDeclaration(_)) {
                            insert_at = stmt.span().end as usize;
                        } else {
                            break;
                        }
                    }
                    let prefix = decls.join("\n");
                    if insert_at == 0 {
                        current = format!("{prefix}\n{body}");
                    } else {
                        // Re-compute safe insertion point on modified `body` (import decls untouched)
                        current = format!("{}\n{prefix}\n{}", &body[..insert_at], &body[insert_at..]);
                    }
                }
            }
        }
    }

    Ok((current, stats))
}
