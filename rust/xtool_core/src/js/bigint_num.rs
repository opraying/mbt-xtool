//! Range-proven 53-bit `BigInt -> Number` loop strength reduction.
//!
//! MoonBit compiles `Int64` to JavaScript `BigInt` with `BigInt.asUintN(64, ...)`
//! and `BigInt.asIntN(64, ...)` wraps. On Hermes (and to a lesser extent Bun/Node),
//! every `BigInt` operation inside a tight loop allocates on the heap (~24s for
//! 20M iterations vs ~0.2s for IEEE-754 double exact integer arithmetic).
//!
//! For any counted loop `for (; idx < LIMIT; idx = idx + 1 | 0)` where `idx` starts
//! at a non-negative integer literal and `0 < LIMIT <= 2^31 - 1`, this pass performs
//! sound static interval analysis (`[-SAFE_MAX, +SAFE_MAX]`, `SAFE_MAX = 2^53 - 1`):
//! - Proves that every intermediate value of eligible `BigInt` loop variables stays
//!   strictly within IEEE-754 float64's exact integer range `[-2^53 + 1, 2^53 - 1]`.
//! - Lowers the loop body to native JS `Number` arithmetic using temporary bindings
//!   (`let __mx_n0 = <c0>; for (...) { ... } v = BigInt(__mx_n0);`), preserving exact
//!   `BigInt` semantics before and after the loop with zero rounding error.

use std::collections::{HashMap, HashSet};

use oxc_allocator::Allocator;
use oxc_ast::ast::{
    AssignmentExpression, AssignmentOperator, AssignmentTarget, BinaryOperator, BindingPattern,
    BlockStatement, Expression, ForStatement, IdentifierReference, IfStatement, Program, Statement,
    UnaryOperator, WithStatement,
};
use oxc_ast_visit::{walk, Visit};
use oxc_parser::Parser;
use oxc_semantic::{Scoping, SemanticBuilder, SymbolId};
use oxc_span::{GetSpan, SourceType, Span};

use super::lower_esm::Edit;
use super::optimize::{apply_edits, eval_const_bigint, match_bigint_wrap64};

/// Maximum exact integer in IEEE-754 float64 (`2^53 - 1`).
const SAFE_MAX: i128 = 9_007_199_254_740_991;
const INT32_MAX_I128: i128 = i32::MAX as i128;

#[derive(Clone, Debug, Default)]
pub struct BigIntNumStats {
    pub loops_lowered: usize,
    pub vars_lowered: usize,
}

#[derive(Clone, Copy, Debug)]
struct Interval {
    min: i128,
    max: i128,
}

impl Interval {
    fn exact(v: i128) -> Self {
        Self { min: v, max: v }
    }
    fn is_safe(self) -> bool {
        self.min >= -SAFE_MAX && self.max <= SAFE_MAX
    }
    fn add(self, o: Self) -> Option<Self> {
        let out = Self {
            min: self.min.checked_add(o.min)?,
            max: self.max.checked_add(o.max)?,
        };
        out.is_safe().then_some(out)
    }
    fn sub(self, o: Self) -> Option<Self> {
        let out = Self {
            min: self.min.checked_sub(o.max)?,
            max: self.max.checked_sub(o.min)?,
        };
        out.is_safe().then_some(out)
    }
    fn mul(self, o: Self) -> Option<Self> {
        let c1 = self.min.checked_mul(o.min)?;
        let c2 = self.min.checked_mul(o.max)?;
        let c3 = self.max.checked_mul(o.min)?;
        let c4 = self.max.checked_mul(o.max)?;
        let out = Self {
            min: c1.min(c2).min(c3).min(c4),
            max: c1.max(c2).max(c3).max(c4),
        };
        out.is_safe().then_some(out)
    }
}

fn match_int_literal(expr: &Expression<'_>) -> Option<i128> {
    match expr.without_parentheses() {
        Expression::NumericLiteral(n) if n.value.fract() == 0.0 && n.value.is_finite() => {
            let v = n.value as i128;
            (v.abs() <= SAFE_MAX).then_some(v)
        }
        Expression::UnaryExpression(u) if u.operator == UnaryOperator::UnaryNegation => {
            match_int_literal(&u.argument)?.checked_neg()
        }
        _ => None,
    }
}

/// Peels `BigInt.asUintN(64, ...)` / `BigInt.asIntN(64, ...)` or `__mx_bi_u(64, ...)` / `__mx_bi_i(64, ...)`.
fn peel_wrap64<'a>(expr: &'a Expression<'a>) -> &'a Expression<'a> {
    let mut cur = expr.without_parentheses();
    loop {
        if let Expression::CallExpression(call) = cur {
            if let Some((_, arg)) = match_bigint_wrap64(call) {
                cur = arg.without_parentheses();
                continue;
            }
            if call.arguments.len() == 2 {
                if let Expression::Identifier(id) = call.callee.without_parentheses() {
                    if matches!(id.name.as_str(), "__mx_bi_u" | "__mx_bi_i") {
                        if let Some(a0) = call.arguments[0].as_expression() {
                            if match_int_literal(a0) == Some(64) {
                                if let Some(a1) = call.arguments[1].as_expression() {
                                    cur = a1.without_parentheses();
                                    continue;
                                }
                            }
                        }
                    }
                }
            }
        }
        break;
    }
    cur
}

fn match_counted_for<'a>(
    stmt: &'a ForStatement<'a>,
    scoping: &Scoping,
    init_ints: &HashMap<SymbolId, i128>,
) -> Option<(SymbolId, i128, i128)> {
    // Match `for (; idx < LIMIT; idx = idx + 1 | 0)` or `idx = (idx + 1) | 0` or `idx = idx + 1`
    let test = stmt.test.as_ref()?.without_parentheses();
    let Expression::BinaryExpression(cmp) = test else {
        return None;
    };
    if !matches!(cmp.operator, BinaryOperator::LessThan | BinaryOperator::LessEqualThan) {
        return None;
    }
    let Expression::Identifier(idx_id) = cmp.left.without_parentheses() else {
        return None;
    };
    let idx_sym = scoping.get_reference(idx_id.reference_id()).symbol_id()?;
    let start_val = *init_ints.get(&idx_sym)?;
    if start_val < 0 {
        return None;
    }
    let raw_limit = match_int_literal(&cmp.right)?;
    let limit = if cmp.operator == BinaryOperator::LessEqualThan {
        raw_limit.checked_add(1)?
    } else {
        raw_limit
    };
    if limit <= start_val || limit > INT32_MAX_I128 {
        return None;
    }

    // Verify update is `idx = idx + 1 | 0` or `idx = idx + 1` or `idx++`
    let upd = stmt.update.as_ref()?.without_parentheses();
    let upd_ok = match upd {
        Expression::AssignmentExpression(assign) if assign.operator == AssignmentOperator::Assign => {
            let AssignmentTarget::AssignmentTargetIdentifier(lid) = &assign.left else {
                return None;
            };
            if scoping.get_reference(lid.reference_id()).symbol_id() != Some(idx_sym) {
                return None;
            }
            let rhs = match assign.right.without_parentheses() {
                Expression::BinaryExpression(b)
                    if b.operator == BinaryOperator::BitwiseOR
                        && match_int_literal(&b.right) == Some(0) =>
                {
                    b.left.without_parentheses()
                }
                other => other,
            };
            if let Expression::BinaryExpression(add) = rhs {
                add.operator == BinaryOperator::Addition
                    && matches!(add.left.without_parentheses(), Expression::Identifier(rid) if scoping.get_reference(rid.reference_id()).symbol_id() == Some(idx_sym))
                    && match_int_literal(&add.right) == Some(1)
            } else {
                false
            }
        }
        Expression::UpdateExpression(u)
            if u.operator == oxc_ast::ast::UpdateOperator::Increment =>
        {
            matches!(&u.argument, oxc_ast::ast::SimpleAssignmentTarget::AssignmentTargetIdentifier(rid) if scoping.get_reference(rid.reference_id()).symbol_id() == Some(idx_sym))
        }
        _ => false,
    };
    upd_ok.then_some((idx_sym, start_val, limit))
}

struct LoopVarAssignCollector<'s> {
    scoping: &'s Scoping,
    idx_sym: SymbolId,
    idx_mutated_in_body: bool,
    has_nested_fn_or_loop: bool,
    writes: HashMap<SymbolId, Vec<(Span, usize)>>, // sym -> [(assign_span, depth)]
    all_reads: HashSet<SymbolId>,
    cond_depth: usize,
}

impl<'a> Visit<'a> for LoopVarAssignCollector<'_> {
    fn visit_function(&mut self, _: &oxc_ast::ast::Function<'a>, _: oxc_semantic::ScopeFlags) {
        self.has_nested_fn_or_loop = true;
    }
    fn visit_arrow_function_expression(&mut self, _: &oxc_ast::ast::ArrowFunctionExpression<'a>) {
        self.has_nested_fn_or_loop = true;
    }
    fn visit_for_statement(&mut self, _: &ForStatement<'a>) {
        self.has_nested_fn_or_loop = true;
    }
    fn visit_while_statement(&mut self, _: &oxc_ast::ast::WhileStatement<'a>) {
        self.has_nested_fn_or_loop = true;
    }
    fn visit_do_while_statement(&mut self, _: &oxc_ast::ast::DoWhileStatement<'a>) {
        self.has_nested_fn_or_loop = true;
    }
    fn visit_if_statement(&mut self, stmt: &IfStatement<'a>) {
        self.visit_expression(&stmt.test);
        self.cond_depth += 1;
        self.visit_statement(&stmt.consequent);
        if let Some(alt) = &stmt.alternate {
            self.visit_statement(alt);
        }
        self.cond_depth -= 1;
    }
    fn visit_assignment_expression(&mut self, assign: &AssignmentExpression<'a>) {
        if let AssignmentTarget::AssignmentTargetIdentifier(id) = &assign.left {
            if let Some(sym) = self.scoping.get_reference(id.reference_id()).symbol_id() {
                if sym == self.idx_sym {
                    self.idx_mutated_in_body = true;
                }
                self.writes
                    .entry(sym)
                    .or_default()
                    .push((assign.span, self.cond_depth));
            }
        }
        walk::walk_assignment_expression(self, assign);
    }
    fn visit_update_expression(&mut self, upd: &oxc_ast::ast::UpdateExpression<'a>) {
        if let oxc_ast::ast::SimpleAssignmentTarget::AssignmentTargetIdentifier(id) = &upd.argument
        {
            if let Some(sym) = self.scoping.get_reference(id.reference_id()).symbol_id() {
                if sym == self.idx_sym {
                    self.idx_mutated_in_body = true;
                }
            }
        }
        walk::walk_update_expression(self, upd);
    }
    fn visit_identifier_reference(&mut self, id: &IdentifierReference<'a>) {
        let r = self.scoping.get_reference(id.reference_id());
        if r.is_read() {
            if let Some(sym) = r.symbol_id() {
                self.all_reads.insert(sym);
            }
        }
    }
}

/// Evaluates static interval bounds of a BigInt expression assuming variables in `bounds`
/// are exact integers within their intervals, and renders the lowered JS `Number` expression.
fn lower_bigint_expr_to_num(
    expr: &Expression<'_>,
    source: &str,
    scoping: &Scoping,
    idx_sym: SymbolId,
    idx_bounds: Interval,
    var_bounds: &HashMap<SymbolId, Interval>,
    var_num_names: &HashMap<SymbolId, String>,
) -> Option<(Interval, String)> {
    let cur = peel_wrap64(expr);
    if let Some(c) = eval_const_bigint(cur, source) {
        let iv = Interval::exact(c);
        return iv.is_safe().then(|| (iv, c.to_string()));
    }
    match cur {
        Expression::Identifier(id) => {
            let sym = scoping.get_reference(id.reference_id()).symbol_id()?;
            let &iv = var_bounds.get(&sym)?;
            let name = var_num_names.get(&sym)?;
            Some((iv, name.clone()))
        }
        Expression::CallExpression(call) if call.arguments.len() == 1 => {
            // `BigInt(idx)` -> `idx` (already exact integer Number in `[start, limit - 1]`)
            if let Expression::Identifier(callee) = call.callee.without_parentheses() {
                if callee.name == "BigInt" {
                    if let Some(Expression::Identifier(arg_id)) =
                        call.arguments[0].as_expression().map(|e| e.without_parentheses())
                    {
                        if scoping.get_reference(arg_id.reference_id()).symbol_id() == Some(idx_sym)
                        {
                            return Some((idx_bounds, arg_id.name.as_str().to_owned()));
                        }
                    }
                }
            }
            None
        }
        Expression::BinaryExpression(bin) => {
            match bin.operator {
                BinaryOperator::Addition => {
                    let (li, ls) = lower_bigint_expr_to_num(
                        &bin.left,
                        source,
                        scoping,
                        idx_sym,
                        idx_bounds,
                        var_bounds,
                        var_num_names,
                    )?;
                    let (ri, rs) = lower_bigint_expr_to_num(
                        &bin.right,
                        source,
                        scoping,
                        idx_sym,
                        idx_bounds,
                        var_bounds,
                        var_num_names,
                    )?;
                    let out_iv = li.add(ri)?;
                    Some((out_iv, format!("({ls} + {rs})")))
                }
                BinaryOperator::Subtraction => {
                    let (li, ls) = lower_bigint_expr_to_num(
                        &bin.left,
                        source,
                        scoping,
                        idx_sym,
                        idx_bounds,
                        var_bounds,
                        var_num_names,
                    )?;
                    let (ri, rs) = lower_bigint_expr_to_num(
                        &bin.right,
                        source,
                        scoping,
                        idx_sym,
                        idx_bounds,
                        var_bounds,
                        var_num_names,
                    )?;
                    let out_iv = li.sub(ri)?;
                    Some((out_iv, format!("({ls} - {rs})")))
                }
                BinaryOperator::Multiplication => {
                    let (li, ls) = lower_bigint_expr_to_num(
                        &bin.left,
                        source,
                        scoping,
                        idx_sym,
                        idx_bounds,
                        var_bounds,
                        var_num_names,
                    )?;
                    let (ri, rs) = lower_bigint_expr_to_num(
                        &bin.right,
                        source,
                        scoping,
                        idx_sym,
                        idx_bounds,
                        var_bounds,
                        var_num_names,
                    )?;
                    let out_iv = li.mul(ri)?;
                    Some((out_iv, format!("({ls} * {rs})")))
                }
                BinaryOperator::Remainder => {
                    let m = eval_const_bigint(peel_wrap64(&bin.right), source)?;
                    if m <= 0 || m > SAFE_MAX {
                        return None;
                    }
                    let (li, ls) = lower_bigint_expr_to_num(
                        &bin.left,
                        source,
                        scoping,
                        idx_sym,
                        idx_bounds,
                        var_bounds,
                        var_num_names,
                    )?;
                    let min = if li.min < 0 { -(m - 1) } else { 0 };
                    let max = if li.max > 0 { m - 1 } else { 0 };
                    Some((Interval { min, max }, format!("({ls} % {m})")))
                }
                BinaryOperator::BitwiseAnd => {
                    let mask = eval_const_bigint(peel_wrap64(&bin.right), source)?;
                    if mask <= 0 || mask > INT32_MAX_I128 {
                        return None;
                    }
                    let (li, ls) = lower_bigint_expr_to_num(
                        &bin.left,
                        source,
                        scoping,
                        idx_sym,
                        idx_bounds,
                        var_bounds,
                        var_num_names,
                    )?;
                    if li.min >= 0 && li.max <= INT32_MAX_I128 {
                        // Exact 32-bit unsigned integer: native `&` is 100% identical to BigInt `&`!
                        Some((
                            Interval { min: 0, max: mask },
                            format!("({ls} & {mask})"),
                        ))
                    } else if li.min >= 0 && ((mask + 1) & mask) == 0 {
                        // Non-negative 53-bit integer masked by `2^k - 1`: exact via `% 2^k`!
                        let modu = mask + 1;
                        Some((
                            Interval { min: 0, max: mask },
                            format!("({ls} % {modu})"),
                        ))
                    } else {
                        None
                    }
                }
                _ => None,
            }
        }
        _ => None,
    }
}

fn lower_cond_expr(
    expr: &Expression<'_>,
    source: &str,
    scoping: &Scoping,
    idx_sym: SymbolId,
    idx_bounds: Interval,
    var_bounds: &HashMap<SymbolId, Interval>,
    var_num_names: &HashMap<SymbolId, String>,
) -> Option<String> {
    let cur = expr.without_parentheses();
    if let Expression::BinaryExpression(bin) = cur {
        if matches!(
            bin.operator,
            BinaryOperator::StrictEquality
                | BinaryOperator::StrictInequality
                | BinaryOperator::LessThan
                | BinaryOperator::LessEqualThan
                | BinaryOperator::GreaterThan
                | BinaryOperator::GreaterEqualThan
        ) {
            let (_, ls) = lower_bigint_expr_to_num(
                &bin.left,
                source,
                scoping,
                idx_sym,
                idx_bounds,
                var_bounds,
                var_num_names,
            )?;
            let (_, rs) = lower_bigint_expr_to_num(
                &bin.right,
                source,
                scoping,
                idx_sym,
                idx_bounds,
                var_bounds,
                var_num_names,
            )?;
            return Some(format!("({ls} {} {rs})", bin.operator.as_str()));
        }
    }
    None
}

/// Checks if a single statement in the loop body can be lowered cleanly to JS `Number`
/// arithmetic for all variables in `var_bounds`.
fn lower_stmt<'a>(
    stmt: &'a Statement<'a>,
    source: &str,
    scoping: &Scoping,
    idx_sym: SymbolId,
    idx_bounds: Interval,
    var_bounds: &HashMap<SymbolId, Interval>,
    var_num_names: &HashMap<SymbolId, String>,
) -> Option<String> {
    match stmt {
        Statement::BlockStatement(blk) => {
            let mut parts = Vec::with_capacity(blk.body.len());
            for s in &blk.body {
                parts.push(lower_stmt(
                    s,
                    source,
                    scoping,
                    idx_sym,
                    idx_bounds,
                    var_bounds,
                    var_num_names,
                )?);
            }
            Some(format!("{{ {} }}", parts.join(" ")))
        }
        Statement::ExpressionStatement(es) => {
            let Expression::AssignmentExpression(assign) = es.expression.without_parentheses()
            else {
                return None;
            };
            if assign.operator != AssignmentOperator::Assign {
                return None;
            }
            let AssignmentTarget::AssignmentTargetIdentifier(lid) = &assign.left else {
                return None;
            };
            let lsym = scoping.get_reference(lid.reference_id()).symbol_id()?;
            let lname = var_num_names.get(&lsym)?;
            let (out_iv, rhs_s) = lower_bigint_expr_to_num(
                &assign.right,
                source,
                scoping,
                idx_sym,
                idx_bounds,
                var_bounds,
                var_num_names,
            )?;
            // Verify result remains strictly inside IEEE-754 safe integer range and
            // (for modulo recurrences) inside the proven invariant interval.
            let expected = var_bounds[&lsym];
            if !out_iv.is_safe() {
                return None;
            }
            let is_proven_counter = matches!(
                peel_wrap64(&assign.right),
                Expression::BinaryExpression(b)
                    if matches!(b.operator, BinaryOperator::Addition | BinaryOperator::Subtraction)
                        && matches!(peel_wrap64(&b.left), Expression::Identifier(id) if scoping.get_reference(id.reference_id()).symbol_id() == Some(lsym))
                        && eval_const_bigint(peel_wrap64(&b.right), source).is_some()
            );
            if !is_proven_counter && (out_iv.min < expected.min || out_iv.max > expected.max) {
                return None;
            }
            Some(format!("{lname} = {rhs_s};"))
        }
        Statement::IfStatement(if_stmt) => {
            let cond_s = lower_cond_expr(
                &if_stmt.test,
                source,
                scoping,
                idx_sym,
                idx_bounds,
                var_bounds,
                var_num_names,
            )?;
            let cons_s = lower_stmt(
                &if_stmt.consequent,
                source,
                scoping,
                idx_sym,
                idx_bounds,
                var_bounds,
                var_num_names,
            )?;
            if let Some(alt) = &if_stmt.alternate {
                let alt_s = lower_stmt(
                    alt,
                    source,
                    scoping,
                    idx_sym,
                    idx_bounds,
                    var_bounds,
                    var_num_names,
                )?;
                Some(format!("if ({cond_s}) {cons_s} else {alt_s}"))
            } else {
                Some(format!("if ({cond_s}) {cons_s}"))
            }
        }
        _ => None,
    }
}

/// Attempts to prove a closed invariant interval `Interval` for each `BigInt` variable
/// written inside a counted loop (`iters = limit - start_val`).
fn infer_loop_var_bounds<'a>(
    body: &'a Statement<'a>,
    source: &str,
    scoping: &Scoping,
    init_bigints: &HashMap<SymbolId, i128>,
    writes: &HashMap<SymbolId, Vec<(Span, usize)>>,
    iters: i128,
) -> Option<HashMap<SymbolId, Interval>> {
    if writes.is_empty() {
        return None;
    }
    enum Recurrence {
        Modulo(i128),
        Counter(i128),
        Unknown,
    }
    struct AssignMap<'s> {
        source: &'s str,
        scoping: &'s Scoping,
        map: HashMap<SymbolId, Vec<Recurrence>>,
    }
    impl<'a> Visit<'a> for AssignMap<'_> {
        fn visit_assignment_expression(&mut self, assign: &AssignmentExpression<'a>) {
            if assign.operator == AssignmentOperator::Assign {
                if let AssignmentTarget::AssignmentTargetIdentifier(id) = &assign.left {
                    if let Some(sym) = self.scoping.get_reference(id.reference_id()).symbol_id() {
                        let rhs = peel_wrap64(&assign.right);
                        let rec = match rhs {
                            Expression::BinaryExpression(rem)
                                if rem.operator == BinaryOperator::Remainder =>
                            {
                                match eval_const_bigint(peel_wrap64(&rem.right), self.source) {
                                    Some(m) => Recurrence::Modulo(m),
                                    None => Recurrence::Unknown,
                                }
                            }
                            Expression::BinaryExpression(bin)
                                if matches!(
                                    bin.operator,
                                    BinaryOperator::Addition | BinaryOperator::Subtraction
                                ) =>
                            {
                                let lhs = peel_wrap64(&bin.left);
                                let is_self = matches!(
                                    lhs,
                                    Expression::Identifier(lid)
                                        if self.scoping.get_reference(lid.reference_id()).symbol_id() == Some(sym)
                                );
                                if is_self {
                                    match eval_const_bigint(peel_wrap64(&bin.right), self.source) {
                                        Some(step) => Recurrence::Counter(
                                            if bin.operator == BinaryOperator::Addition {
                                                step
                                            } else {
                                                step.saturating_neg()
                                            },
                                        ),
                                        None => Recurrence::Unknown,
                                    }
                                } else {
                                    Recurrence::Unknown
                                }
                            }
                            _ => Recurrence::Unknown,
                        };
                        self.map.entry(sym).or_default().push(rec);
                    }
                }
            }
            walk::walk_assignment_expression(self, assign);
        }
    }
    let mut amap = AssignMap {
        source,
        scoping,
        map: HashMap::new(),
    };
    amap.visit_statement(body);

    let mut bounds: HashMap<SymbolId, Interval> = HashMap::new();
    for (&sym, wlist) in writes {
        let &c0 = init_bigints.get(&sym)?;
        if c0.abs() > SAFE_MAX || wlist.len() != 1 {
            return None;
        }
        let rec = amap.map.get(&sym)?.first()?;
        match *rec {
            // Case 1: Bounded modulo recurrence `v = wrap64(expr % M)`
            Recurrence::Modulo(m) => {
                if m <= 1 || m > SAFE_MAX || c0.abs() >= m {
                    return None;
                }
                let iv = if c0 >= 0 {
                    Interval { min: 0, max: m - 1 }
                } else {
                    Interval {
                        min: -(m - 1),
                        max: m - 1,
                    }
                };
                bounds.insert(sym, iv);
            }
            // Case 2: Bounded additive counter `v = wrap64(v + C)` or `v - C`
            Recurrence::Counter(step) => {
                let delta = step.checked_mul(iters)?;
                let (min, max) = if delta >= 0 {
                    (c0, c0.checked_add(delta)?)
                } else {
                    (c0.checked_add(delta)?, c0)
                };
                let iv = Interval { min, max };
                if !iv.is_safe() {
                    return None;
                }
                bounds.insert(sym, iv);
            }
            Recurrence::Unknown => return None,
        }
    }
    Some(bounds)
}

struct BigIntNumPass<'s> {
    source: &'s str,
    scoping: &'s Scoping,
    has_eval_or_with: bool,
    edits: Vec<Edit>,
    stats: &'s mut BigIntNumStats,
    next_id: usize,
}

impl BigIntNumPass<'_> {
    fn process_statements<'a>(&mut self, stmts: &[Statement<'a>]) {
        // Track exact known initial values of `let` variables declared sequentially in this scope
        let mut init_ints: HashMap<SymbolId, i128> = HashMap::new();
        let mut init_bigints: HashMap<SymbolId, i128> = HashMap::new();

        for stmt in stmts {
            match stmt {
                Statement::VariableDeclaration(vdecl) => {
                    for d in &vdecl.declarations {
                        if let BindingPattern::BindingIdentifier(bi) = &d.id {
                            let sym = bi.symbol_id();
                            if let Some(init) = &d.init {
                                if let Some(v) = match_int_literal(init) {
                                    init_ints.insert(sym, v);
                                } else if let Some(bv) = eval_const_bigint(peel_wrap64(init), self.source) {
                                    init_bigints.insert(sym, bv);
                                }
                            }
                        }
                    }
                }
                Statement::ForStatement(for_stmt) => {
                    if let Some((idx_sym, start_val, limit)) =
                        match_counted_for(for_stmt, self.scoping, &init_ints)
                    {
                        let mut scan = LoopVarAssignCollector {
                            scoping: self.scoping,
                            idx_sym,
                            idx_mutated_in_body: false,
                            has_nested_fn_or_loop: false,
                            writes: HashMap::new(),
                            all_reads: HashSet::new(),
                            cond_depth: 0,
                        };
                        scan.visit_statement(&for_stmt.body);
                        if !scan.idx_mutated_in_body && !scan.has_nested_fn_or_loop {
                            let iters = limit - start_val;
                            if let Some(var_bounds) = infer_loop_var_bounds(
                                &for_stmt.body,
                                self.source,
                                self.scoping,
                                &init_bigints,
                                &scan.writes,
                                iters,
                            ) {
                                let idx_bounds = Interval {
                                    min: start_val,
                                    max: limit - 1,
                                };
                                let mut syms: Vec<SymbolId> = var_bounds.keys().copied().collect();
                                syms.sort_by_key(|s| s.index());
                                let mut var_num_names: HashMap<SymbolId, String> = HashMap::new();
                                for &s in &syms {
                                    let tmp = format!("__mx_n{}", self.next_id);
                                    self.next_id += 1;
                                    var_num_names.insert(s, tmp);
                                }

                                if let Some(lowered_body) = lower_stmt(
                                    &for_stmt.body,
                                    self.source,
                                    self.scoping,
                                    idx_sym,
                                    idx_bounds,
                                    &var_bounds,
                                    &var_num_names,
                                ) {
                                    let mut pre = String::new();
                                    let mut post = String::new();
                                    for &s in &syms {
                                        let orig = self.scoping.symbol_name(s);
                                        let tmp = &var_num_names[&s];
                                        let c0 = init_bigints[&s];
                                        pre.push_str(&format!("let {tmp} = {c0}; "));
                                        post.push_str(&format!(" {orig} = BigInt({tmp});"));
                                        init_bigints.remove(&s);
                                    }
                                    init_ints.remove(&idx_sym);
                                    let test_s = for_stmt
                                        .test
                                        .as_ref()
                                        .expect("test")
                                        .span()
                                        .source_text(self.source);
                                    let upd_s = for_stmt
                                        .update
                                        .as_ref()
                                        .expect("update")
                                        .span()
                                        .source_text(self.source);
                                    let replacement = format!(
                                        "{{ {pre}for (; {test_s}; {upd_s}) {lowered_body}{post} }}"
                                    );
                                    self.edits.push(Edit {
                                        start: for_stmt.span.start,
                                        end: for_stmt.span.end,
                                        text: replacement,
                                    });
                                    self.stats.loops_lowered += 1;
                                    self.stats.vars_lowered += syms.len();
                                    continue;
                                }
                            }
                        }
                    }
                    init_ints.clear();
                    init_bigints.clear();
                    self.visit_statement(stmt);
                }
                _ => {
                    init_ints.clear();
                    init_bigints.clear();
                    self.visit_statement(stmt);
                }
            }
        }
    }
}

impl<'a> Visit<'a> for BigIntNumPass<'_> {
    fn visit_with_statement(&mut self, _: &WithStatement<'a>) {
        self.has_eval_or_with = true;
    }

    fn visit_function_body(&mut self, body: &oxc_ast::ast::FunctionBody<'a>) {
        self.process_statements(&body.statements);
    }

    fn visit_block_statement(&mut self, block: &BlockStatement<'a>) {
        self.process_statements(&block.body);
    }
}

pub fn run_bigint_to_number_loops(
    source: &str,
    filename: &str,
    source_type: SourceType,
) -> Result<(String, BigIntNumStats), String> {
    let allocator = Allocator::default();
    let parsed = Parser::new(&allocator, source, source_type).parse();
    if let Some(err) = parsed.diagnostics.errors().next() {
        return Err(format!(
            "js optimize (bigint_to_num) parse error in '{filename}': {err}"
        ));
    }
    let program: &Program<'_> = &parsed.program;
    let scoping = SemanticBuilder::new().build(program).semantic.into_scoping();
    let mut stats = BigIntNumStats::default();
    let mut pass = BigIntNumPass {
        source,
        scoping: &scoping,
        has_eval_or_with: false,
        edits: Vec::new(),
        stats: &mut stats,
        next_id: 0,
    };
    pass.visit_program(program);
    if pass.has_eval_or_with || pass.edits.is_empty() {
        return Ok((source.to_owned(), BigIntNumStats::default()));
    }
    let out = apply_edits(source, pass.edits)?;
    Ok((out, stats))
}
