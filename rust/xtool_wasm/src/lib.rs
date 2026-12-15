//! Lightweight `wasm32-unknown-unknown` browser Playground compiler for `mx`.
//!
//! Exports a zero-glue linear-memory C ABI (`xtool_wasm_alloc`, `xtool_wasm_dealloc`,
//! `xtool_playground_capabilities`, `xtool_playground_compile`) so any browser tab,
//! Worker, Node, or Bun runtime can instantiate the module with standard
//! `WebAssembly.instantiateStreaming` — no `COOP`/`COEP`, no `SharedArrayBuffer`,
//! and no `wasm-bindgen` toolchain required.

pub mod compiler;
pub mod linker;

use std::alloc::{alloc, dealloc, Layout};
use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

/// JSON request payload for `xtool_playground_compile`.
#[derive(Debug, Default, Deserialize)]
pub struct PlaygroundCompileRequest {
    /// Entry virtual file path (e.g. `"/app/App.tsx"`).
    pub entry: String,
    /// Virtual in-memory files (`path -> UTF-8 source`).
    #[serde(default)]
    pub files: BTreeMap<String, String>,
    /// Optional specifier aliases (`"holt/renderer" -> "/app/renderer.ts"` or another specifier).
    #[serde(default)]
    pub alias: BTreeMap<String, String>,
    /// JSX mode: `"solid"` (default for `.tsx`/`.jsx`), `"react-jsx"`, `"react"`, or `"preserve"`.
    #[serde(default)]
    pub jsx: Option<String>,
    /// Runtime import specifier for Solid JSX helpers (default `"solid-js/web"` for dom, `"holt/renderer"` for universal).
    #[serde(default)]
    pub jsx_module: Option<String>,
    /// Solid JSX codegen mode: `"dom"` (default), `"universal"`, or `"ssr"`.
    #[serde(default)]
    pub jsx_generate: Option<String>,
    /// Enable `tsover` + `TypeGPU` (`"use gpu"`) pre-transform when compiled with `--features ts-ext`.
    #[serde(default)]
    pub ext_syntax: Option<bool>,
    /// Output bundle format: `"esm"` (default, hoists external imports & re-exports entry) or `"iife"`.
    #[serde(default)]
    pub format: Option<String>,
    /// Global variable name used when `format == "iife"` (default `"__mx_playground"`).
    #[serde(default)]
    pub global_name: Option<String>,
}

/// JSON response payload from `xtool_playground_compile`.
#[derive(Debug, Serialize)]
pub struct PlaygroundCompileResponse {
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub code: Option<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub modules: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub externals: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub exports: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct PlaygroundCapabilities {
    pub ok: bool,
    pub target: &'static str,
    pub oxc_version: &'static str,
    pub ts_solid: bool,
    pub ts_ext: bool,
    pub requires_coop_coep: bool,
}

pub fn capabilities() -> PlaygroundCapabilities {
    PlaygroundCapabilities {
        ok: true,
        target: "wasm32-unknown-unknown",
        oxc_version: "0.162.0",
        ts_solid: cfg!(feature = "ts-solid"),
        ts_ext: cfg!(feature = "ts-ext"),
        requires_coop_coep: false,
    }
}

pub fn compile_playground(req: &PlaygroundCompileRequest) -> PlaygroundCompileResponse {
    match linker::compile_and_link(req) {
        Ok(out) => PlaygroundCompileResponse {
            ok: true,
            code: Some(out.code),
            modules: out.modules,
            externals: out.externals,
            exports: out.exports,
            warnings: out.warnings,
            error: None,
        },
        Err(err) => PlaygroundCompileResponse {
            ok: false,
            code: None,
            modules: BTreeMap::new(),
            externals: Vec::new(),
            exports: Vec::new(),
            warnings: Vec::new(),
            error: Some(err),
        },
    }
}

// ---------------------------------------------------------------------------
// Zero-glue linear-memory ABI for wasm32-unknown-unknown
// ---------------------------------------------------------------------------

/// Allocates `len` bytes in Wasm linear memory. Caller frees with `xtool_wasm_dealloc`.
#[no_mangle]
pub extern "C" fn xtool_wasm_alloc(len: usize) -> *mut u8 {
    let size = len.max(1);
    let Ok(layout) = Layout::from_size_align(size, 1) else {
        return std::ptr::null_mut();
    };
    unsafe { alloc(layout) }
}

/// Frees a buffer previously allocated by `xtool_wasm_alloc` or returned by an export.
#[no_mangle]
pub extern "C" fn xtool_wasm_dealloc(ptr: *mut u8, len: usize) {
    if ptr.is_null() {
        return;
    }
    let size = len.max(1);
    if let Ok(layout) = Layout::from_size_align(size, 1) {
        unsafe { dealloc(ptr, layout) };
    }
}

fn write_json_out<T: Serialize>(value: &T, out_len: *mut u32) -> *mut u8 {
    let bytes = serde_json::to_vec(value)
        .unwrap_or_else(|e| format!(r#"{{"ok":false,"error":"serialize failed: {e}"}}"#).into_bytes());
    let len = bytes.len();
    let ptr = xtool_wasm_alloc(len);
    if ptr.is_null() {
        if !out_len.is_null() {
            unsafe { *out_len = 0 };
        }
        return std::ptr::null_mut();
    }
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), ptr, len);
        if !out_len.is_null() {
            *out_len = len as u32;
        }
    }
    ptr
}

/// Returns a UTF-8 JSON buffer describing compiled-in playground features.
#[no_mangle]
pub extern "C" fn xtool_playground_capabilities(out_len: *mut u32) -> *mut u8 {
    write_json_out(&capabilities(), out_len)
}

/// Compiles a JSON `PlaygroundCompileRequest` and returns a UTF-8 JSON `PlaygroundCompileResponse`.
#[no_mangle]
pub extern "C" fn xtool_playground_compile(
    req_ptr: *const u8,
    req_len: usize,
    out_len: *mut u32,
) -> *mut u8 {
    if req_ptr.is_null() || req_len == 0 {
        let resp = PlaygroundCompileResponse {
            ok: false,
            code: None,
            modules: BTreeMap::new(),
            externals: Vec::new(),
            exports: Vec::new(),
            warnings: Vec::new(),
            error: Some("empty request buffer".to_owned()),
        };
        return write_json_out(&resp, out_len);
    }
    let slice = unsafe { std::slice::from_raw_parts(req_ptr, req_len) };
    let resp = match serde_json::from_slice::<PlaygroundCompileRequest>(slice) {
        Ok(req) => compile_playground(&req),
        Err(err) => PlaygroundCompileResponse {
            ok: false,
            code: None,
            modules: BTreeMap::new(),
            externals: Vec::new(),
            exports: Vec::new(),
            warnings: Vec::new(),
            error: Some(format!("invalid request json: {err}")),
        },
    };
    write_json_out(&resp, out_len)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compiles_multifile_ts_solid_dom_playground() {
        let mut files = BTreeMap::new();
        files.insert(
            "/app/math.ts".to_owned(),
            "export function double(n: number): number { return n * 2; }\n\
             export default 21;\n"
                .to_owned(),
        );
        files.insert(
            "/app/App.tsx".to_owned(),
            "import base, { double } from './math';\n\
             export function App() {\n\
               const value: number = double(base);\n\
               return <div class=\"box\"><span>{value}</span></div>;\n\
             }\n\
             export default App;\n"
                .to_owned(),
        );
        let req = PlaygroundCompileRequest {
            entry: "/app/App.tsx".to_owned(),
            files,
            jsx: Some("solid".to_owned()),
            jsx_generate: Some("dom".to_owned()),
            ..Default::default()
        };
        let resp = compile_playground(&req);
        assert!(resp.ok, "compile failed: {:?}", resp.error);
        let code = resp.code.as_deref().unwrap();
        assert!(resp.externals.contains(&"solid-js/web".to_owned()), "{:?}", resp.externals);
        assert!(code.contains("from \"solid-js/web\""), "{code}");
        assert!(code.contains("export default"), "{code}");
        assert!(code.contains("export const App"), "{code}");
        assert!(code.contains("<div class=box><span>"), "{code}");
        assert!(!code.contains(": number"), "TS types must be stripped: {code}");
    }

    #[test]
    fn compiles_solid_universal_with_alias() {
        let mut files = BTreeMap::new();
        files.insert(
            "/app/rt.ts".to_owned(),
            "export function createElement(tag: string) { return { tag, children: [] as any[] }; }\n\
             export function insert(el: any, v: any) { el.children.push(v); }\n"
                .to_owned(),
        );
        files.insert(
            "/app/Main.tsx".to_owned(),
            "export const root = () => <view>hello</view>;\n".to_owned(),
        );
        let mut alias = BTreeMap::new();
        alias.insert("holt/renderer".to_owned(), "/app/rt.ts".to_owned());
        let req = PlaygroundCompileRequest {
            entry: "/app/Main.tsx".to_owned(),
            files,
            alias,
            jsx: Some("solid".to_owned()),
            jsx_module: Some("holt/renderer".to_owned()),
            jsx_generate: Some("universal".to_owned()),
            format: Some("iife".to_owned()),
            ..Default::default()
        };
        let resp = compile_playground(&req);
        assert!(resp.ok, "compile failed: {:?}", resp.error);
        let code = resp.code.as_deref().unwrap();
        assert!(resp.externals.is_empty(), "aliased renderer should be inlined: {:?}", resp.externals);
        assert!(code.contains("createElement(\"view\")"), "{code}");
        assert!(code.contains("__mx_playground"), "{code}");
    }

    #[cfg(feature = "ts-ext")]
    #[test]
    fn compiles_tsover_and_typegpu_in_playground() {
        let mut files = BTreeMap::new();
        files.insert(
            "/app/gpu.ts".to_owned(),
            "\"use tsover\";\n\
             export function add(a: any, b: any) { return a + b; }\n\
             export const kernel = (x: number) => {\n\
               'use gpu';\n\
               return x * 3;\n\
             };\n"
                .to_owned(),
        );
        let req = PlaygroundCompileRequest {
            entry: "/app/gpu.ts".to_owned(),
            files,
            ext_syntax: Some(true),
            ..Default::default()
        };
        let resp = compile_playground(&req);
        assert!(resp.ok, "compile failed: {:?}", resp.error);
        let code = resp.code.as_deref().unwrap();
        assert!(code.contains("tsover") || code.contains("add"), "{code}");
        assert!(code.contains("__TYPEGPU_META__") || code.contains("ast"), "{code}");
    }
}
