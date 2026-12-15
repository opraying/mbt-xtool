# `xtool_wasm`

Lightweight `wasm32-unknown-unknown` browser Playground compiler for `mx`.

- **Zero browser header requirements**: Standard single-threaded WebAssembly (`wasm32-unknown-unknown`) — no `COOP`/`COEP` headers, no `SharedArrayBuffer`, no `wasm-bindgen` glue.
- **Pipeline**: In-memory virtual `files` + `alias` -> optional `tsover` / `TypeGPU` (`--features ts-ext`) -> Solid JSX (`dom` / `universal` / `ssr`) -> Oxc `0.162.0` TypeScript stripping -> multi-file ESM / IIFE Playground bundle.

## Build

```bash
# Default lightweight build (TS/TSX + Solid JSX)
cargo build --target wasm32-unknown-unknown --release

# Full Playground build (+ tsover & TypeGPU)
cargo build --target wasm32-unknown-unknown --release --features ts-ext
```
