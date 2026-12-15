//! Whole-program fixed-point Identical Code Folding (ICF) and trivial
//! forwarding-wrapper elimination for MoonBit-generated JavaScript.
//!
//! Because `moonc --target js` monomorphizes generic types (`Array[T]`,
//! `Map[K, V]`, `FixedArray[T]`, `Option[T]`, `Result[T, E]`, UI reconcilers,
//! enum constructors) into separate top-level JS functions whose erased bodies
//! are completely identical, real MoonBit GUI/SSR bundles contain 34–44%
//! duplicate functions and 700–1,500+ duplicate `.prototype.$tag = k` stubs.
//!
//! This pass uses `oxc_semantic` for exact lexical symbol resolution:
//! - Runs all fixed-point rounds in memory (single parse + single edit pass).
//! - Alpha-renames local bindings and normalizes self-recursion (`$SELF`).
//! - Matches `.prototype.$tag = <uint>` tags so constructors with identical
//!   bodies and identical `$tag` collapse cleanly (preserving earliest source
//!   order so top-level `$tag` initialization always precedes use).
//! - Eliminates trivial forwarding wrappers `function f(a, b) { return g(a, b); }`
//!   and guaranteed-undefined void forwarders `function f(a, b) { g(a, b); }`.
//! - Pins any symbol touched by `instanceof`, `extends`, non-`$tag` member
//!   access/writes, reassignment, or ESM exports, and bails out on direct `eval`
//!   or `with`.

use std::collections::{BTreeMap, HashMap, HashSet};

use oxc_allocator::Allocator;
use oxc_ast::ast::{
    AssignmentOperator, AssignmentTarget, BinaryOperator, BindingPattern, CallExpression, Class,
    ComputedMemberExpression, Declaration, ExportDefaultDeclaration, ExportNamedDeclaration,
    Expression, Function, IdentifierReference, NewExpression, ObjectProperty, Program, PropertyKey,
    ReturnStatement, Statement, StaticMemberExpression, WithStatement,
};
use oxc_ast_visit::{walk, Visit};
use oxc_parser::Parser;
use oxc_semantic::{Scoping, SemanticBuilder, SymbolId};
use oxc_span::{SourceType, Span};

use super::lower_esm::Edit;
use super::optimize::apply_edits;

#[derive(Clone, Debug, Default)]
pub struct IcfStats {
    pub fns_folded: usize,
    pub forwarders_inlined: usize,
    pub rounds: usize,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
enum FnToken {
    Raw(String),
    Local(u32),
    SelfRef,
    OuterSym(SymbolId),
    Global(String),
}

struct TopFnInfo {
    fn_index: usize,
    stmt_span: Span,
    is_exported: bool,
    has_value_return: bool,
    tokens: Vec<FnToken>,
    forward_target: Option<ForwardSpec>,
}

#[derive(Clone, Copy)]
struct ForwardSpec {
    target_sym: SymbolId,
    is_void: bool,
}

// ---------------------------------------------------------------------------
// 1. Safety pre-scan (eval/with bailout, pinned symbols, new-calls)
// ---------------------------------------------------------------------------

struct SafetyScan<'s> {
    scoping: &'s Scoping,
    top_fn_syms: &'s HashSet<SymbolId>,
    allowed_tag_obj_spans: &'s HashSet<Span>,
    has_eval_or_with: bool,
    pinned: HashSet<SymbolId>,
    called_with_new: HashSet<SymbolId>,
}

impl<'a> Visit<'a> for SafetyScan<'_> {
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

    fn visit_new_expression(&mut self, expr: &NewExpression<'a>) {
        if let Expression::Identifier(id) = expr.callee.without_parentheses() {
            if let Some(sym) = self.scoping.get_reference(id.reference_id()).symbol_id() {
                if self.top_fn_syms.contains(&sym) {
                    self.called_with_new.insert(sym);
                }
            }
        }
        walk::walk_new_expression(self, expr);
    }

    fn visit_binary_expression(&mut self, expr: &oxc_ast::ast::BinaryExpression<'a>) {
        if expr.operator == BinaryOperator::Instanceof {
            if let Expression::Identifier(id) = expr.right.without_parentheses() {
                if let Some(sym) = self.scoping.get_reference(id.reference_id()).symbol_id() {
                    self.pinned.insert(sym);
                }
            }
        }
        walk::walk_binary_expression(self, expr);
    }

    fn visit_class(&mut self, class: &Class<'a>) {
        if let Some(heritage) = &class.heritage {
            if let Expression::Identifier(id) = heritage.expression.without_parentheses() {
                if let Some(sym) = self.scoping.get_reference(id.reference_id()).symbol_id() {
                    self.pinned.insert(sym);
                }
            }
        }
        walk::walk_class(self, class);
    }

    fn visit_static_member_expression(&mut self, mem: &StaticMemberExpression<'a>) {
        if let Expression::Identifier(id) = mem.object.without_parentheses() {
            if let Some(sym) = self.scoping.get_reference(id.reference_id()).symbol_id() {
                if self.top_fn_syms.contains(&sym) && !self.allowed_tag_obj_spans.contains(&id.span)
                {
                    // Pin functions accessed as objects (`F.name`, `F.prototype.foo`, `F.x = 1`, etc.)
                    self.pinned.insert(sym);
                }
            }
        }
        walk::walk_static_member_expression(self, mem);
    }

    fn visit_computed_member_expression(&mut self, mem: &ComputedMemberExpression<'a>) {
        if let Expression::Identifier(id) = mem.object.without_parentheses() {
            if let Some(sym) = self.scoping.get_reference(id.reference_id()).symbol_id() {
                if self.top_fn_syms.contains(&sym) {
                    self.pinned.insert(sym);
                }
            }
        }
        walk::walk_computed_member_expression(self, mem);
    }

    fn visit_export_named_declaration(&mut self, decl: &ExportNamedDeclaration<'a>) {
        for spec in &decl.specifiers {
            if let Some(id_name) = match &spec.local {
                oxc_ast::ast::ModuleExportName::IdentifierReference(id) => {
                    self.scoping.get_reference(id.reference_id()).symbol_id()
                }
                _ => None,
            } {
                self.pinned.insert(id_name);
            }
        }
        walk::walk_export_named_declaration(self, decl);
    }

    fn visit_export_default_declaration(&mut self, decl: &ExportDefaultDeclaration<'a>) {
        if let oxc_ast::ast::ExportDefaultDeclarationKind::Identifier(id) = &decl.declaration {
            if let Some(sym) = self.scoping.get_reference(id.reference_id()).symbol_id() {
                self.pinned.insert(sym);
            }
        }
        walk::walk_export_default_declaration(self, decl);
    }
}

// ---------------------------------------------------------------------------
// 2. Canonical AST tokenizer for alpha-equivalent function fingerprinting
// ---------------------------------------------------------------------------

struct SpanEvent {
    start: u32,
    end: u32,
    token: FnToken,
    prefix_key: Option<String>,
}

struct FnEventCollector<'s> {
    scoping: &'s Scoping,
    self_sym: SymbolId,
    local_map: HashMap<SymbolId, u32>,
    next_local: u32,
    events: Vec<SpanEvent>,
    has_value_return: bool,
    fn_depth: usize,
    shorthand_val_spans: HashSet<Span>,
}

impl<'s> FnEventCollector<'s> {
    fn intern_local(&mut self, sym: SymbolId) -> u32 {
        if let Some(&idx) = self.local_map.get(&sym) {
            idx
        } else {
            let idx = self.next_local;
            self.next_local += 1;
            self.local_map.insert(sym, idx);
            idx
        }
    }
}

impl<'a> Visit<'a> for FnEventCollector<'_> {
    fn visit_function(&mut self, func: &Function<'a>, flags: oxc_semantic::ScopeFlags) {
        self.fn_depth += 1;
        walk::walk_function(self, func, flags);
        self.fn_depth -= 1;
    }

    fn visit_arrow_function_expression(&mut self, arrow: &oxc_ast::ast::ArrowFunctionExpression<'a>) {
        self.fn_depth += 1;
        walk::walk_arrow_function_expression(self, arrow);
        self.fn_depth -= 1;
    }

    fn visit_return_statement(&mut self, stmt: &ReturnStatement<'a>) {
        if self.fn_depth == 1 && stmt.argument.is_some() {
            self.has_value_return = true;
        }
        walk::walk_return_statement(self, stmt);
    }

    fn visit_binding_identifier(&mut self, id: &oxc_ast::ast::BindingIdentifier<'a>) {
        let sym = id.symbol_id();
        if sym == self.self_sym {
            return;
        }
        let idx = self.intern_local(sym);
        self.events.push(SpanEvent {
            start: id.span.start,
            end: id.span.end,
            token: FnToken::Local(idx),
            prefix_key: None,
        });
    }

    fn visit_object_property(&mut self, prop: &ObjectProperty<'a>) {
        if prop.shorthand {
            if let PropertyKey::StaticIdentifier(key_id) = &prop.key {
                if let Expression::Identifier(val_id) = &prop.value {
                    self.shorthand_val_spans.insert(val_id.span);
                    let tok = match self.scoping.get_reference(val_id.reference_id()).symbol_id() {
                        Some(sym) if sym == self.self_sym => FnToken::SelfRef,
                        Some(sym) => {
                            if let Some(&idx) = self.local_map.get(&sym) {
                                FnToken::Local(idx)
                            } else {
                                FnToken::OuterSym(sym)
                            }
                        }
                        None => FnToken::Global(val_id.name.as_str().to_owned()),
                    };
                    self.events.push(SpanEvent {
                        start: val_id.span.start,
                        end: val_id.span.end,
                        token: tok,
                        prefix_key: Some(format!("{}:", key_id.name.as_str())),
                    });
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
        let tok = match self.scoping.get_reference(id.reference_id()).symbol_id() {
            Some(sym) if sym == self.self_sym => FnToken::SelfRef,
            Some(sym) => {
                if let Some(&idx) = self.local_map.get(&sym) {
                    FnToken::Local(idx)
                } else {
                    FnToken::OuterSym(sym)
                }
            }
            None => FnToken::Global(id.name.as_str().to_owned()),
        };
        self.events.push(SpanEvent {
            start: id.span.start,
            end: id.span.end,
            token: tok,
            prefix_key: None,
        });
    }
}

fn tokenize_function<'a>(
    func: &Function<'a>,
    self_sym: SymbolId,
    source: &str,
    scoping: &Scoping,
) -> (Vec<FnToken>, bool) {
    let mut collector = FnEventCollector {
        scoping,
        self_sym,
        local_map: HashMap::new(),
        next_local: 0,
        events: Vec::new(),
        has_value_return: false,
        fn_depth: 0,
        shorthand_val_spans: HashSet::new(),
    };
    collector.visit_function(func, oxc_semantic::ScopeFlags::Function);
    // Start token stream at the parameter list `(` so function names are excluded.
    let slice_start = func.params.span.start;
    let slice_end = func.span.end;
    collector.events.sort_by_key(|e| (e.start, e.end));

    let mut tokens = Vec::with_capacity(collector.events.len() * 2 + 1);
    let mut cursor = slice_start;
    for ev in collector.events {
        if ev.start < slice_start || ev.end > slice_end || ev.start < cursor {
            continue;
        }
        if ev.start > cursor {
            let raw = &source[cursor as usize..ev.start as usize];
            if !raw.is_empty() {
                tokens.push(FnToken::Raw(raw.to_owned()));
            }
        }
        if let Some(prefix) = ev.prefix_key {
            tokens.push(FnToken::Raw(prefix));
        }
        tokens.push(ev.token);
        cursor = ev.end;
    }
    if cursor < slice_end {
        let tail = &source[cursor as usize..slice_end as usize];
        if !tail.is_empty() {
            tokens.push(FnToken::Raw(tail.to_owned()));
        }
    }
    (tokens, collector.has_value_return)
}

/// Checks if `func` is a trivial forwarding wrapper:
/// `function f(p0, ..., pk) { return g(p0, ..., pk); }` or
/// `function f(p0, ..., pk) { g(p0, ..., pk); }`.
fn detect_forwarder<'a>(
    func: &Function<'a>,
    self_sym: SymbolId,
    scoping: &Scoping,
    top_fn_syms: &HashSet<SymbolId>,
) -> Option<ForwardSpec> {
    if func.params.rest.is_some() {
        return None;
    }
    let mut param_syms = Vec::with_capacity(func.params.items.len());
    for item in &func.params.items {
        if let BindingPattern::BindingIdentifier(bi) = &item.pattern {
            param_syms.push(bi.symbol_id());
        } else {
            return None;
        }
    }
    let body = func.body.as_ref()?;
    if body.statements.len() != 1 {
        return None;
    }
    let (call, is_void) = match &body.statements[0] {
        Statement::ReturnStatement(ret) => match ret.argument.as_ref()?.without_parentheses() {
            Expression::CallExpression(c) => (c, false),
            _ => return None,
        },
        Statement::ExpressionStatement(es) => match es.expression.without_parentheses() {
            Expression::CallExpression(c) => (c, true),
            _ => return None,
        },
        _ => return None,
    };
    if call.optional || call.arguments.len() != param_syms.len() {
        return None;
    }
    let callee_sym = match call.callee.without_parentheses() {
        Expression::Identifier(id) => scoping.get_reference(id.reference_id()).symbol_id()?,
        _ => return None,
    };
    if callee_sym == self_sym || !top_fn_syms.contains(&callee_sym) {
        return None;
    }
    for (arg, &expected_sym) in call.arguments.iter().zip(param_syms.iter()) {
        let Some(expr) = arg.as_expression() else {
            return None;
        };
        let Expression::Identifier(arg_id) = expr.without_parentheses() else {
            return None;
        };
        let arg_sym = scoping.get_reference(arg_id.reference_id()).symbol_id()?;
        if arg_sym != expected_sym {
            return None;
        }
    }
    Some(ForwardSpec {
        target_sym: callee_sym,
        is_void,
    })
}

fn match_proto_tag_stmt(stmt: &Statement<'_>, scoping: &Scoping) -> Option<(SymbolId, u64, Span, Span)> {
    let Statement::ExpressionStatement(es) = stmt else {
        return None;
    };
    let Expression::AssignmentExpression(assign) = es.expression.without_parentheses() else {
        return None;
    };
    if assign.operator != AssignmentOperator::Assign {
        return None;
    }
    let AssignmentTarget::StaticMemberExpression(outer_mem) = &assign.left else {
        return None;
    };
    if outer_mem.property.name != "$tag" {
        return None;
    }
    let Expression::StaticMemberExpression(proto_mem) = outer_mem.object.without_parentheses() else {
        return None;
    };
    if proto_mem.property.name != "prototype" {
        return None;
    }
    let Expression::Identifier(fn_id) = proto_mem.object.without_parentheses() else {
        return None;
    };
    let sym = scoping.get_reference(fn_id.reference_id()).symbol_id()?;
    let Expression::NumericLiteral(num) = assign.right.without_parentheses() else {
        return None;
    };
    if num.value < 0.0 || num.value.fract() != 0.0 || num.value > (u32::MAX as f64) {
        return None;
    }
    Some((sym, num.value as u64, es.span, fn_id.span))
}

fn resolve_alias(alias: &HashMap<SymbolId, SymbolId>, mut sym: SymbolId) -> SymbolId {
    let mut hops = 0;
    while let Some(&next) = alias.get(&sym) {
        if next == sym || hops > 64 {
            break;
        }
        sym = next;
        hops += 1;
    }
    sym
}

// ---------------------------------------------------------------------------
// 3. Reference rewrite collector
// ---------------------------------------------------------------------------

struct RewriteVisitor<'s> {
    scoping: &'s Scoping,
    alias: &'s HashMap<SymbolId, SymbolId>,
    deleted_spans: &'s [(u32, u32)],
    edits: Vec<Edit>,
    shorthand_val_spans: HashSet<Span>,
}

impl RewriteVisitor<'_> {
    fn is_deleted(&self, span: Span) -> bool {
        let idx = self.deleted_spans.partition_point(|&(s, _)| s <= span.start);
        if idx > 0 {
            let (s, e) = self.deleted_spans[idx - 1];
            if span.start >= s && span.end <= e {
                return true;
            }
        }
        false
    }
}

impl<'a> Visit<'a> for RewriteVisitor<'_> {
    fn visit_object_property(&mut self, prop: &ObjectProperty<'a>) {
        if prop.shorthand {
            if let PropertyKey::StaticIdentifier(key_id) = &prop.key {
                if let Expression::Identifier(val_id) = &prop.value {
                    self.shorthand_val_spans.insert(val_id.span);
                    if !self.is_deleted(val_id.span) {
                        if let Some(sym) = self.scoping.get_reference(val_id.reference_id()).symbol_id() {
                            if self.alias.contains_key(&sym) {
                                let canon = resolve_alias(self.alias, sym);
                                let canon_name = self.scoping.symbol_name(canon);
                                self.edits.push(Edit {
                                    start: val_id.span.start,
                                    end: val_id.span.end,
                                    text: format!("{}: {canon_name}", key_id.name.as_str()),
                                });
                            }
                        }
                    }
                    return;
                }
            }
        }
        walk::walk_object_property(self, prop);
    }

    fn visit_identifier_reference(&mut self, id: &IdentifierReference<'a>) {
        if self.shorthand_val_spans.contains(&id.span) || self.is_deleted(id.span) {
            return;
        }
        if let Some(sym) = self.scoping.get_reference(id.reference_id()).symbol_id() {
            if self.alias.contains_key(&sym) {
                let canon = resolve_alias(self.alias, sym);
                let canon_name = self.scoping.symbol_name(canon);
                self.edits.push(Edit {
                    start: id.span.start,
                    end: id.span.end,
                    text: canon_name.to_owned(),
                });
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Public entry point
// ---------------------------------------------------------------------------

pub fn run_icf_and_forwarders(
    source: &str,
    filename: &str,
    source_type: SourceType,
) -> Result<(String, IcfStats), String> {
    let allocator = Allocator::default();
    let parsed = Parser::new(&allocator, source, source_type).parse();
    if let Some(err) = parsed.diagnostics.errors().next() {
        return Err(format!("js optimize (icf) parse error in '{filename}': {err}"));
    }
    let program: &Program<'_> = &parsed.program;
    let sem_ret = SemanticBuilder::new().build(program);
    let scoping = sem_ret.semantic.into_scoping();

    // Pass 1: collect candidate top-level FunctionDeclarations
    let mut top_fn_syms: HashSet<SymbolId> = HashSet::new();
    let mut top_fn_nodes: Vec<(SymbolId, usize, Span, bool, &Function<'_>)> = Vec::new();
    for (idx, stmt) in program.body.iter().enumerate() {
        match stmt {
            Statement::FunctionDeclaration(f) if !f.r#async && !f.generator => {
                if let Some(id) = &f.id {
                    let sym = id.symbol_id();
                    if top_fn_syms.insert(sym) {
                        top_fn_nodes.push((sym, idx, f.span, false, f));
                    }
                }
            }
            Statement::ExportDeclaration(exp) => {
                if let Declaration::FunctionDeclaration(f) = &exp.declaration {
                    if !f.r#async && !f.generator {
                        if let Some(id) = &f.id {
                            let sym = id.symbol_id();
                            if top_fn_syms.insert(sym) {
                                top_fn_nodes.push((sym, idx, exp.span, true, f.as_ref()));
                            }
                        }
                    }
                }
            }
            _ => {}
        }
    }

    if top_fn_nodes.len() < 2 {
        return Ok((source.to_owned(), IcfStats::default()));
    }

    // Pass 2: collect `F.prototype.$tag = <uint>;` statements
    let mut proto_tags: HashMap<SymbolId, (u64, Span)> = HashMap::new();
    let mut duplicate_tag_syms: HashSet<SymbolId> = HashSet::new();
    let mut allowed_tag_obj_spans: HashSet<Span> = HashSet::new();
    for stmt in &program.body {
        if let Some((sym, tag, stmt_span, obj_span)) = match_proto_tag_stmt(stmt, &scoping) {
            if top_fn_syms.contains(&sym) {
                if proto_tags.contains_key(&sym) {
                    duplicate_tag_syms.insert(sym);
                } else {
                    proto_tags.insert(sym, (tag, stmt_span));
                    allowed_tag_obj_spans.insert(obj_span);
                }
            }
        }
    }

    // Pass 3: safety scan
    let mut safety = SafetyScan {
        scoping: &scoping,
        top_fn_syms: &top_fn_syms,
        allowed_tag_obj_spans: &allowed_tag_obj_spans,
        has_eval_or_with: false,
        pinned: duplicate_tag_syms,
        called_with_new: HashSet::new(),
    };
    safety.visit_program(program);
    if safety.has_eval_or_with {
        return Ok((source.to_owned(), IcfStats::default()));
    }

    // Pin any function whose symbol is ever reassigned
    for &sym in &top_fn_syms {
        for r in scoping.get_resolved_references(sym) {
            if r.is_write() {
                safety.pinned.insert(sym);
                break;
            }
        }
    }

    // Pass 4: tokenize each eligible top-level function once & detect forwarders
    let mut fn_infos: HashMap<SymbolId, TopFnInfo> = HashMap::with_capacity(top_fn_nodes.len());
    let mut ordered_syms: Vec<SymbolId> = Vec::with_capacity(top_fn_nodes.len());
    for (sym, fn_index, stmt_span, is_exported, func) in top_fn_nodes {
        let (tokens, has_value_return) = tokenize_function(func, sym, source, &scoping);
        let forward_target = if !is_exported
            && !safety.pinned.contains(&sym)
            && !proto_tags.contains_key(&sym)
            && !safety.called_with_new.contains(&sym)
        {
            detect_forwarder(func, sym, &scoping, &top_fn_syms)
        } else {
            None
        };
        fn_infos.insert(
            sym,
            TopFnInfo {
                fn_index,
                stmt_span,
                is_exported,
                has_value_return,
                tokens,
                forward_target,
            },
        );
        ordered_syms.push(sym);
    }

    // Pass 5: in-memory multi-round fixed-point loop (forwarder elimination + ICF)
    let mut alias: HashMap<SymbolId, SymbolId> = HashMap::new();
    let mut stats = IcfStats::default();

    const MAX_ROUNDS: usize = 16;
    for _ in 0..MAX_ROUNDS {
        let mut changed = false;
        stats.rounds += 1;

        // 5a. Trivial forwarding wrapper elimination
        for &sym in &ordered_syms {
            if alias.contains_key(&sym) || safety.pinned.contains(&sym) {
                continue;
            }
            let Some(info) = fn_infos.get(&sym) else {
                continue;
            };
            let Some(fwd) = info.forward_target else {
                continue;
            };
            let target = resolve_alias(&alias, fwd.target_sym);
            if target == sym {
                continue;
            }
            // For void forwarders (`function f(a) { g(a); }`), require target `g`
            // never returns a value so `f(...) === undefined` is strictly preserved.
            if fwd.is_void {
                let Some(t_info) = fn_infos.get(&target) else {
                    continue;
                };
                if t_info.has_value_return {
                    continue;
                }
            }
            alias.insert(sym, target);
            stats.forwarders_inlined += 1;
            changed = true;
        }

        // 5b. Identical Code Folding grouped by exact `(proto_tag, normalized_tokens)`
        let mut groups: HashMap<(Option<u64>, Vec<FnToken>), Vec<SymbolId>> = HashMap::new();
        for &sym in &ordered_syms {
            if alias.contains_key(&sym) || safety.pinned.contains(&sym) {
                continue;
            }
            let Some(info) = fn_infos.get(&sym) else {
                continue;
            };
            let tag = proto_tags.get(&sym).map(|&(t, _)| t);
            let norm_tokens: Vec<FnToken> = info
                .tokens
                .iter()
                .map(|tok| match tok {
                    FnToken::OuterSym(s) => {
                        let resolved = resolve_alias(&alias, *s);
                        if resolved == sym {
                            FnToken::SelfRef
                        } else {
                            FnToken::OuterSym(resolved)
                        }
                    }
                    other => other.clone(),
                })
                .collect();
            groups.entry((tag, norm_tokens)).or_default().push(sym);
        }

        // Deterministic layer-aware canonical selection: exported first, then lowest
        // architectural module layer (`core` < foundation < `ui` < `tailwind` < `ui-kit` < app),
        // then earliest fn_index. This preserves 100% of ICF folding while preventing artificial
        // `core -> vendor` or `tailwind -> ui-kit` SCC cycles during Web chunk splitting.
        let mut merges: BTreeMap<usize, (SymbolId, Vec<SymbolId>)> = BTreeMap::new();
        for (_, mut syms) in groups {
            if syms.len() < 2 {
                continue;
            }
            syms.sort_by_key(|&s| {
                let info = &fn_infos[&s];
                (
                    !info.is_exported,
                    super::split::module_layer_rank(scoping.symbol_name(s)),
                    info.fn_index,
                )
            });
            let canon = syms[0];
            let dups: Vec<SymbolId> = syms
                .into_iter()
                .skip(1)
                .filter(|&s| !fn_infos[&s].is_exported)
                .collect();
            if !dups.is_empty() {
                merges.insert(fn_infos[&canon].fn_index, (canon, dups));
            }
        }

        for (_, (canon, dups)) in merges {
            for dup in dups {
                alias.insert(dup, canon);
                stats.fns_folded += 1;
                changed = true;
            }
        }

        if !changed {
            break;
        }
    }

    if alias.is_empty() {
        return Ok((source.to_owned(), stats));
    }

    // Pass 6: emit deletions for aliased functions & their `.prototype.$tag` lines
    let mut edits: Vec<Edit> = Vec::with_capacity(alias.len() * 4);
    let mut deleted_spans: Vec<(u32, u32)> = Vec::with_capacity(alias.len() * 2);
    for &dup in alias.keys() {
        if let Some(info) = fn_infos.get(&dup) {
            edits.push(Edit {
                start: info.stmt_span.start,
                end: info.stmt_span.end,
                text: String::new(),
            });
            deleted_spans.push((info.stmt_span.start, info.stmt_span.end));
        }
        if let Some(&(_, tag_span)) = proto_tags.get(&dup) {
            edits.push(Edit {
                start: tag_span.start,
                end: tag_span.end,
                text: String::new(),
            });
            deleted_spans.push((tag_span.start, tag_span.end));
        }
    }
    deleted_spans.sort_by_key(|&(s, _)| s);

    // Pass 7: rewrite all surviving references to aliased functions -> canonical
    let mut rewriter = RewriteVisitor {
        scoping: &scoping,
        alias: &alias,
        deleted_spans: &deleted_spans,
        edits,
        shorthand_val_spans: HashSet::new(),
    };
    rewriter.visit_program(program);

    let out = apply_edits(source, rewriter.edits)?;
    Ok((out, stats))
}
