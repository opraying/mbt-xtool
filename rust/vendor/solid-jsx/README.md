# solid-jsx

dom-expressions' Oxc JSX compiler (`@dom-expressions/compiler`, Ryan
Carniato, MIT; `LICENSE` is upstream's), vendored for the guest compiler's
Solid lowering (`../../src/framework.rs`).

Upstream: <https://github.com/ryansolid/dom-expressions>, branch `next`,
commit `e97e4290ec544bdade3c368ceae156baf54fab57`, `packages/compiler`
(package version `0.50.0-next.44`). The crate started as
`packages/jsx-dom-expressions-compiler` (PR #531); that early version is not
used here: its universal output sets dynamic props once, with no `effect`.

## What was taken

`src/compiler.rs`, `error.rs`, `dom/`, `shared/`, `ssr/`, `universal/`: the
core that upstream builds without its `node` feature. Not taken: the Node-API
adapter (`node_adapter.rs`, `config.rs`, `build.rs`, napi crates), the passes
only that adapter reaches (`directives/`, `lazy.rs`, `refresh/`), the JS
package, and the tests (they run through Node).

## Local changes

- Oxc 0.144 to 0.156: string literal values and cooked template text are
  `JSStr` (`.display()` to read, `JSStr::from` to build), and
  `TemplateElement::new` replaces `new_with_lone_surrogates`.
- `lower_program`: lowers a `Program` a host already parsed, in place, with no
  parse and no codegen. `compile` is parse, `lower_program`, codegen.
- `Runtime::Solid1` (`CompileOptions::runtime`) for `Generate::Universal`:
  output for Solid 1.x `createRenderer` (`solid-js/universal`), as
  babel-plugin-jsx-dom-expressions 0.40 emits it. Upstream's default
  (`Runtime::Solid2`) targets Solid 2.0. The differences, all in
  `universal/transform.rs`:

  | | Solid 2 | Solid 1 |
  | --- | --- | --- |
  | static props | `createElement(tag, { ... })` | `createElement(tag)`, then `setProp` each |
  | one dynamic prop | `effect(() => v, (_v$, _$p) => setProp(el, k, _v$, _$p))` | `effect(_$p => setProp(el, k, v, _$p))` |
  | several | `effect(() => ({ e, t }), ({ e, t }, _p$) => ...)` | `effect(_p$ => { var _v$ = a, _v$2 = b; ...; return _p$; }, { e: void 0, t: void 0 })` |
  | element ref | `ref(() => r, el)`; arrays of refs | `use(r, el)`; functions only |
  | component ref | `applyRef(r, r$)` | `r(r$)` |
  | `use:name={v}` | a prop | `use(name, el, () => v)` |

  The static marker is an option (`static_marker`); the guest compiler passes
  0.40's `@once`.

To update: copy the same directories from a newer upstream commit, reapply the
changes above, and run `tests/solid_jsx.rs` in the guest compiler.
