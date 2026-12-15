//! ESM chunk lowering to a single-scope script for Hermes (`hermesc`) and non-module hosts.
//!
//! Adapted from Holt's `compiler-guest/src/lower_esm.rs`: removes `export` lists,
//! lowers `import.meta.env` / `import.meta.hot`, converts Rolldown's bundled
//! `Promise.resolve().then(() => (init(), ns))` lazy imports into synchronous
//! `(init(), ns)` expressions, and wraps top-level bindings in an IIFE so they
//! cannot collide with host globals.

use std::borrow::Cow;
use std::sync::Arc;

use oxc_allocator::Allocator;
use oxc_ast::ast::{
    ArrowFunctionExpression, BindingPattern, CallExpression, ExportDefaultDeclarationKind,
    Expression, ModuleDeclaration, Statement,
};
use oxc_ast_visit::{walk, Visit};
use oxc_parser::Parser;
use oxc_span::{GetSpan, SourceType, Span};
use rolldown_plugin::{
    HookRenderChunkArgs, HookRenderChunkOutput, HookRenderChunkReturn, HookTransformOutputMap,
    HookUsage, Plugin, PluginContext,
};
use string_wizard::{Hires, MagicString, SourceMapOptions};

/// A single byte-range source replacement.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Edit {
    pub start: u32,
    pub end: u32,
    pub text: String,
}

/// Computes edits that lower an ESM bundle into a standalone script, plus whether
/// it needs an outer IIFE scope wrapper.
pub fn edits(source: &str) -> Result<(Vec<Edit>, bool), String> {
    let allocator = Allocator::default();
    let parsed = Parser::new(&allocator, source, SourceType::mjs()).parse();
    if let Some(error) = parsed.diagnostics.errors().next() {
        return Err(format!("esm lower: {error}"));
    }
    let program = parsed.program;
    let mut edits = Vec::new();
    for statement in &program.body {
        let Some(declaration) = statement.as_module_declaration() else {
            continue;
        };
        match declaration {
            ModuleDeclaration::ImportDeclaration(import) => {
                return Err(format!(
                    "esm lower: import remains ({})",
                    import.span.source_text(source)
                ));
            }
            ModuleDeclaration::ExportAllDeclaration(_) => {
                return Err("esm lower: export * is not allowed in a lowered script".to_owned());
            }
            ModuleDeclaration::ExportFromDeclaration(export) => {
                return Err(format!(
                    "esm lower: re-export remains ({})",
                    export.span.source_text(source)
                ));
            }
            ModuleDeclaration::ExportDefaultDeclaration(export) => {
                let value = export.declaration.span();
                if !matches!(
                    export.declaration,
                    ExportDefaultDeclarationKind::TSInterfaceDeclaration(_)
                ) {
                    edits.push(Edit {
                        start: export.span.start,
                        end: value.start,
                        text: "const __mxDefault = ".to_owned(),
                    });
                }
            }
            ModuleDeclaration::ExportDeclaration(export) => {
                edits.push(Edit {
                    start: export.span.start,
                    end: export.declaration.span().start,
                    text: String::new(),
                });
            }
            ModuleDeclaration::ExportNamedDeclaration(export) => {
                edits.push(Edit {
                    start: export.span.start,
                    end: export.span.end,
                    text: String::new(),
                });
            }
            _ => {}
        }
    }

    let mut lazy = Lazy {
        source,
        edits: Vec::new(),
        require: None,
        meta: None,
    };
    lazy.visit_program(&program);
    if let Some(span) = lazy.require {
        return Err(format!(
            "esm lower: dynamic require() is not available in script format ({})",
            span.source_text(source)
        ));
    }
    if let Some(span) = lazy.meta {
        return Err(format!(
            "esm lower: {} is not available in script format; only import.meta.env and import.meta.hot are lowered",
            span.source_text(source)
        ));
    }
    edits.extend(lazy.edits);
    edits.sort_by_key(|edit| edit.start);
    Ok((edits, !is_wrapped_script(&program.body)))
}

/// Lowers ESM syntax (`export`, `import.meta.env`, `import.meta.hot`) in `source`
/// without wrapping in an outer IIFE, so top-level splitters (e.g. Hermes lazy chunks)
/// can inspect declarations before emitting IIFE scripts.
pub fn lower_body(source: &str) -> Result<String, String> {
    let (edits, _wrap) = edits(source)?;
    let mut text = MagicString::new(source);
    for edit in &edits {
        if edit.text.is_empty() {
            text.remove(edit.start, edit.end)
        } else {
            text.update(edit.start, edit.end, edit.text.clone())
        }
        .map_err(|error| format!("esm lower: {error}"))?;
    }
    Ok(text.to_string())
}

/// Lowers `source` to a script and emits a source map back to `source`.
pub fn lower(source: &str, file: &str) -> Result<(String, rolldown_sourcemap::SourceMap), String> {
    let (edits, wrap) = edits(source)?;
    let mut text = MagicString::new(source);
    for edit in &edits {
        if edit.text.is_empty() {
            text.remove(edit.start, edit.end)
        } else {
            text.update(edit.start, edit.end, edit.text.clone())
        }
        .map_err(|error| format!("esm lower: {error}"))?;
    }
    if wrap {
        text.prepend("(function(){\n");
        text.append("\n})();\n");
    }
    let map = text.source_map(SourceMapOptions {
        include_content: false,
        source: Arc::from(file),
        hires: Hires::Boundary,
    });
    Ok((text.to_string(), map))
}

/// Returns true if the body is already a single IIFE `(function(){ ... })();` or `(() => { ... })();`.
fn is_wrapped_script(body: &[Statement<'_>]) -> bool {
    let [Statement::ExpressionStatement(statement)] = body else {
        return false;
    };
    let Expression::CallExpression(call) = statement.expression.without_parentheses() else {
        return false;
    };
    matches!(
        call.callee.without_parentheses(),
        Expression::FunctionExpression(_) | Expression::ArrowFunctionExpression(_)
    )
}

struct Lazy<'s> {
    source: &'s str,
    edits: Vec<Edit>,
    require: Option<Span>,
    meta: Option<Span>,
}

impl<'a> Visit<'a> for Lazy<'_> {
    fn visit_expression(&mut self, it: &Expression<'a>) {
        if let Expression::ChainExpression(chain) = it {
            if let Some(member) = chain.expression.as_member_expression() {
                if matches!(
                    member.object().without_parentheses(),
                    Expression::ImportMeta(_)
                ) {
                    if let Some(prop) = member.static_property_name() {
                        if prop == "env" {
                            self.edits.push(Edit {
                                start: chain.span.start,
                                end: chain.span.end,
                                text: "({MODE:\"production\",DEV:false,PROD:true,SSR:false,BASE_URL:\"/\"})".to_owned(),
                            });
                            return;
                        }
                        if prop == "hot" {
                            self.edits.push(Edit {
                                start: chain.span.start,
                                end: chain.span.end,
                                text: "undefined".to_owned(),
                            });
                            return;
                        }
                    }
                }
            }
        }
        if let Some(member) = it.as_member_expression() {
            if matches!(
                member.object().without_parentheses(),
                Expression::ImportMeta(_)
            ) {
                if let Some(prop) = member.static_property_name() {
                    if prop == "env" {
                        let span = member.span();
                        self.edits.push(Edit {
                            start: span.start,
                            end: span.end,
                            text: "({MODE:\"production\",DEV:false,PROD:true,SSR:false,BASE_URL:\"/\"})".to_owned(),
                        });
                        return;
                    }
                    if prop == "hot" {
                        let span = member.span();
                        self.edits.push(Edit {
                            start: span.start,
                            end: span.end,
                            text: "undefined".to_owned(),
                        });
                        return;
                    }
                }
                if self.meta.is_none() {
                    self.meta = Some(member.span());
                }
            }
        }
        if let Some(edit) = lower_lazy_import(self.source, it) {
            self.edits.push(edit);
            return;
        }
        walk::walk_expression(self, it);
    }

    fn visit_import_meta(&mut self, it: &oxc_ast::ast::ImportMeta) {
        if self.meta.is_none() {
            self.meta = Some(it.span);
        }
    }

    fn visit_call_expression(&mut self, it: &CallExpression<'a>) {
        if self.require.is_none() && it.callee.is_specific_id("__require") {
            self.require = Some(it.span);
        }
        walk::walk_call_expression(self, it);
    }
}

struct Loaded {
    init: Span,
    value: Span,
    take_default: bool,
}

fn lower_lazy_import(source: &str, node: &Expression<'_>) -> Option<Edit> {
    let loaded = sync_module(node)?;
    if !loaded.take_default && !is_promise_init(node) {
        return None;
    }
    let init = loaded.init.source_text(source);
    let value = loaded.value.source_text(source);
    let span = node.span();
    Some(Edit {
        start: span.start,
        end: span.end,
        text: if loaded.take_default {
            format!("({init}, {value}.default)")
        } else {
            format!("({init}, {value})")
        },
    })
}

fn sync_module(node: &Expression<'_>) -> Option<Loaded> {
    let node = node.without_parentheses();
    if let Some((init, value)) = sequence_pair(node) {
        return Some(Loaded {
            init: init.span(),
            value: value.span(),
            take_default: false,
        });
    }
    let Expression::CallExpression(call) = node else {
        return None;
    };
    let object = member_then(call)?;
    let callback = call
        .arguments
        .first()
        .and_then(|argument| argument.as_expression());
    if callback.is_some_and(is_default_arrow) {
        let inner = sync_module(object)?;
        if inner.take_default {
            return None;
        }
        let Expression::Identifier(_) = value_at(object)? else {
            return None;
        };
        return Some(Loaded {
            take_default: true,
            ..inner
        });
    }
    if !is_promise_resolve(object) {
        return None;
    }
    let Some(Expression::ArrowFunctionExpression(arrow)) = callback else {
        return None;
    };
    let (init, value) = sequence_pair(arrow.get_expression()?)?;
    Some(Loaded {
        init: init.span(),
        value: value.span(),
        take_default: false,
    })
}

fn value_at<'b, 'a>(node: &'b Expression<'a>) -> Option<&'b Expression<'a>> {
    let node = node.without_parentheses();
    if let Some((_, value)) = sequence_pair(node) {
        return Some(value);
    }
    let Expression::CallExpression(call) = node else {
        return None;
    };
    let Some(Expression::ArrowFunctionExpression(arrow)) = call
        .arguments
        .first()
        .and_then(|argument| argument.as_expression())
    else {
        return None;
    };
    sequence_pair(arrow.get_expression()?).map(|(_, value)| value)
}

fn sequence_pair<'b, 'a>(
    node: &'b Expression<'a>,
) -> Option<(&'b Expression<'a>, &'b Expression<'a>)> {
    let Expression::SequenceExpression(sequence) = node.without_parentheses() else {
        return None;
    };
    let [init, value] = sequence.expressions.as_slice() else {
        return None;
    };
    matches!(init, Expression::CallExpression(_)).then_some((init, value))
}

fn is_promise_init(node: &Expression<'_>) -> bool {
    let Expression::CallExpression(call) = node else {
        return false;
    };
    member_then(call).is_some_and(is_promise_resolve)
        && !call
            .arguments
            .first()
            .and_then(|argument| argument.as_expression())
            .is_some_and(is_default_arrow)
}

fn member_then<'b, 'a>(call: &'b CallExpression<'a>) -> Option<&'b Expression<'a>> {
    let member = call.callee.as_member_expression()?;
    (member.static_property_name()? == "then").then(|| member.object())
}

fn is_promise_resolve(node: &Expression<'_>) -> bool {
    let Expression::CallExpression(call) = node else {
        return false;
    };
    call.arguments.is_empty() && call.callee.is_specific_member_access("Promise", "resolve")
}

fn is_default_arrow(node: &Expression<'_>) -> bool {
    let Expression::ArrowFunctionExpression(arrow) = node else {
        return false;
    };
    let arrow: &ArrowFunctionExpression<'_> = arrow;
    let [parameter] = arrow.params.items.as_slice() else {
        return false;
    };
    if arrow.params.rest.is_some()
        || !matches!(parameter.pattern, BindingPattern::BindingIdentifier(_))
    {
        return false;
    }
    let Some(body) = arrow.get_expression() else {
        return false;
    };
    body.as_member_expression().is_some_and(|member| {
        matches!(member.object(), Expression::Identifier(_))
            && member
                .static_property_name()
                .is_some_and(|name| name == "default")
    })
}

/// Rolldown plugin that lowers entry chunks to Hermes-ready single-scope scripts.
#[allow(dead_code)]
#[derive(Debug)]
pub struct LowerEsmPlugin;

impl Plugin for LowerEsmPlugin {
    fn name(&self) -> Cow<'static, str> {
        "mx:lower-esm".into()
    }

    fn register_hook_usage(&self) -> HookUsage {
        HookUsage::RenderChunk
    }

    async fn render_chunk(
        &self,
        _ctx: &PluginContext,
        args: &HookRenderChunkArgs<'_>,
    ) -> HookRenderChunkReturn {
        if !args.chunk.is_entry {
            return Ok(None);
        }
        let (code, map) =
            lower(&args.code, &args.chunk.filename).map_err(|error| anyhow::anyhow!(error))?;
        Ok(Some(HookRenderChunkOutput {
            code,
            map: HookTransformOutputMap::Sourcemap(Box::new(map)),
        }))
    }
}
