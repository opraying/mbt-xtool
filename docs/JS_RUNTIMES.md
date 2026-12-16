# Multi-Runtime Web & JS Toolchain (`mx`)

`mx` embeds **Oxc `0.162.0`** and **Rolldown `1.5.0`** directly inside `rust/xtool_core` (default Cargo feature `js-bundler`), providing a zero-external-bundler pipeline for MoonBit `--target js` and direct JS/TS entries across **6 JavaScript runtimes**:

| Target (`-t`) | Aliases | Default Format | `mx pack` Output | `mx run` / `mx dev` |
| :--- | :--- | :--- | :--- | :--- |
| `web` | `browser`, `wasm` | `esm` | Content-hashed `.js` + auto/lazy chunks + `web.manifest.json` (for SSG/SSR) + `.css` + auto-discovered `index.html` (`<link rel="modulepreload">`) + `manifest.webmanifest` + optional `_headers` (`COOP`/`COEP`) / `.zip` | Local static HTTP server (`[web].dev_port`, auto `COOP`/`COEP`) + watch repack |
| `workerd` | `cf-worker`, `cloudflare`, `worker` | `esm` | Single-file `worker.mjs` (zero unresolved deps, `conditions: ["workerd","worker","browser"]`) + generated `wrangler.toml` (`nodejs_compat`) | `wrangler dev --local` + watch restart |
| `node` | `nodejs` | `esm` / `cjs` | `<slug>.mjs` (or `.cjs`) + `package.json` (`node:*` kept external) | `node <artifact>` + watch restart |
| `bun` | `bytecode` | `esm` | `<slug>.js` + AOT `<slug>.js.jsc` bytecode (plus lazy chunk `.js.jsc` + `chunks.manifest.json` when split; `-f esm` for plain `.mjs`) | `bun run <artifact>` + watch restart |
| `hermes` | `hbc` | `script` | Oxc-optimized + ESM-lowered IIFE `<slug>.jsbundle` + compiled `<slug>.hbc` (when `hermesc` is configured/found) | `hermes -Xjit=force <artifact>` + watch restart |
| `tsn` | — | `bin` | Ahead-of-time native binary via `tsn build` (best suited for direct `.ts` entries; lower priority) | Direct native execution + watch restart |

---

## `mx.jsonc` Configuration (`entry`, `web`, `js`)

```jsonc
{
  "$schema": "https://raw.githubusercontent.com/opraying/mbt-xtool/main/schemas/mx.schema.json",
  "entry": {
    "model": "native",
    "default": "app",
    "web": "cmd/Web",        // optional; falls back to entry.js -> entry.default
    "js": "cmd/Js",          // shared JS fallback for workerd/node/bun/hermes/tsn
    "workerd": "cmd/Worker"  // per-runtime entry override (MoonBit pkg or direct .ts/.js file)
  },
  "web": {
    "formats": ["dir"],      // "dir" | "web" | "zip"
    "coop_coep": false,      // emits `_headers` & sets dev-server COOP/COEP headers
    "dev_port": 4173,
    "html": "",              // optional; auto-discovers `<entry.web>/index.html` when omitted
    "css": []                // optional extra CSS files (relative CSS in index.html is auto-discovered & hashed)
  },
  "js": {
    "bundler": true,                  // true = Rolldown + Oxc; false = Oxc optimize only
    "optimize": true,                 // enable MoonBit-JS Oxc AST post-processing passes
    // "minify": true,                // omitted = auto (true in --release except tsn)
    "sourcemap": false,
    "blit_checked": true,             // preserve O(1) hoisted $oob() bounds checks in unsafe_blit
    // "bigint_const_hoist": true,    // omitted = auto (true for hermes)
    // "mangle_internal_props": true, // omitted = auto (true in --release for non-tsn runtimes)
    "format": "",                     // optional override: "esm" | "cjs" | "iife" | "script"
    "external": [],
    "hermes_bytecode": true,          // compile .jsbundle -> .hbc with hermesc when available
    "bun_bytecode": true,             // compile Bun bundles to AOT .js.jsc bytecode when bun is available
    "hermesc": "",                    // optional explicit path (also honors MX_HERMESC / HERMESC / PATH)
    "hermes_bin": "",                 // optional explicit path (also honors MX_HERMES / HERMES / PATH)
    "workerd_compat_date": "2025-01-01",
    "workerd_nodejs_compat": true,
    "workerd_port": 8787,
    "define": {
      "__MX_SSR__": "false"
    }
  }
}
```

---

## MoonBit-JS Oxc AST Post-Processing Pipeline

MoonBit's JS emitter (`moonc --target js`) is currently closed-source and emits several patterns that create severe performance cliffs (especially on Hermes) or excess bundle weight across V8/JSC/Hermes. `xtool_core` runs a deterministic, semantically sound Oxc AST pipeline:

1. **`blit_memmove`**: Rewrites `_M0MPC15array10FixedArray12unsafe__blit*` from reverse-by-default to true forward-first `memmove` direction (reverse only when `dst === src && dst_offset > src_offset && dst_offset < src_offset + len`) with an $O(1)$ pre-loop bounds check. Eliminates Hermes `ArrayStorage::resizeLeft` $\Theta(N^2)$ (e.g., `mapfilter` `71.5s -> 1.46s`, `floatloop` `>90s timeout -> 2.73s`, `quicksort` `>90s timeout -> 2.18s`) and avoids holey array transitions on V8/JSC.
2. **`oob_hoist`**: Extracts `$oob()` out of hot value ternary expressions into cold `if (...) { ... } else { $oob(); }` branches.
3. **`string_builder_concat`**: Rewrites MoonBit's ``sb.val = `${sb.val}${rhs}` `` to `sb.val += (rhs)` for faster V8/JSC ConsString and Hermes string concatenation.
4. **`bigint_dead_divzero`**: Prunes unreachable constant division-by-zero guards such as `if (2147483647n === 0n) { $panic(); }`.
5. **`bigint_wrap_fold`**: Folds constant `BigInt.asUintN/asIntN(64, <lit>)`, collapses nested idempotent 64-bit wraps, and strips redundant inner 64-bit wraps inside modular `+`/`-`/`&`/`|`/`^` (and depth-1 `*`) expressions enclosed by an outer 64-bit wrap (measured **1.55×** speedup on Bun `intloop`).
6. **`lower_esm_script`** (`hermes` / `format = "script"`): Strips ESM `export` declarations, lowers `import.meta.env`/`hot`, converts Rolldown lazy `Promise.resolve().then(...)` wrappers to synchronous init, and wraps in a single IIFE scope while preserving SourceMaps.
7. **`minify` + `mangle_internal_props`**: Runs `oxc_minifier` with `top_level: Some(true)` mangling, stripped comments/annotations, and safe FFI-isolated property mangling restricted strictly to MoonBit compiler-internal fields (`$tag`, `capacity_mask`, `method_table`, `method_\d+`). Achieves **70%–82% raw** and **52%–68% gzip** size reductions on real MoonBit GUI apps (`Verx Studio`, `Design Studio`, `Kestrel Notebook`).
8. **`bigint_const_hoist`** (runs **after** `minify` for `hermes`): Hoists loop-invariant `BigInt` literals into `const __mx_bi_N` bindings inside the top-level IIFE so `oxc_minifier` cannot re-inline them back into hot loops (eliminating Hermes per-iteration `LoadConstBigInt` heap allocations).

---

## Future Direction: MoonBit Source Annotations for Route-Level Code Splitting

Because `moonc --target js` currently emits a single JS module per link unit, SPA bundles include all routes upfront (e.g., 1.5–3.4 MB raw before splitting). To enable **route-level code splitting** and **SSR vs. Client tree-shaking** without requiring compiler patches, three annotation/marker strategies are viable in MoonBit + Oxc/Rolldown:

1. **Deterministic Package-Path Graph Partitioning (Zero Boilerplate)**
   - `moonc` encodes each package's canonical path into every mangled symbol (`_M0FP...routes8settings...`).
   - An Oxc graph pass can trace call/reference reachability from route-entry functions, partition route-exclusive symbols into virtual ESM modules, and hand them to Rolldown with `code_splitting: true` + `advancedChunks` so shared runtime/UI core stays in `core.js` while each route emits an on-demand lazy chunk loaded via `import("./route-<name>.js")`.
2. **Explicit `extern "js"` Boundary Markers in MoonBit Source**
   - A small helper package (e.g., `@mx/split`) can expose marker intrinsics that survive `moonc --target js --release`:
     ```moonbit
     extern "js" fn __mx_route_chunk(name : String, loader : () -> Unit) -> Unit =
       "(__mx_name, __mx_fn) => __mx_fn()"
     ```
   - Oxc's AST visitor recognizes `__mx_route_chunk("settings", fn)` call sites directly, extracts the reachable closure/subgraph for `"settings"` into a separate Rolldown entry chunk, and rewrites the call site into a dynamic `import("./chunk-settings.js")` boundary.
3. **Multi-Entry `moon.pkg` + `[js.define]` SSR/Client Pruning**
   - For SSR (`workerd`) + Hydration (`web`) apps, combining `[js.define]` (`__MX_SSR__ = "true"` vs `"false"`) with Rolldown DCE strips server-only code from browser bundles and DOM/WebGPU code from `workerd` bundles automatically.
