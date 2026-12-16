//! C ABI entrypoints for the Oxc + Rolldown JS/Web toolchain inside `xtool_core`.

#[cfg(feature = "asset-bake")]
mod assets;
#[cfg(feature = "asset-bake")]
mod bake;
#[cfg(feature = "js-bundler")]
mod bigint_num;
#[cfg(feature = "js-bundler")]
mod bundle;
#[cfg(feature = "css-bundler")]
mod css;
#[cfg(feature = "js-bundler")]
mod ctor_factory;
#[cfg(feature = "js-bundler")]
mod ext_syntax;
#[cfg(feature = "js-bundler")]
mod icf;
#[cfg(feature = "js-bundler")]
mod inline_fns;
#[cfg(feature = "js-bundler")]
mod loop_canon;
#[cfg(feature = "js-bundler")]
mod lower_esm;
#[cfg(feature = "js-bundler")]
mod optimize;
#[cfg(feature = "js-bundler")]
mod private_props;
#[cfg(feature = "js-bundler")]
mod shared_fs;
#[cfg(feature = "ts-solid")]
mod solid;
#[cfg(feature = "js-bundler")]
mod split;
#[cfg(feature = "js-bundler")]
mod str_match;

use std::fs;
use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::{ffi_guard, return_err, return_json, slice_from_raw};

#[cfg(feature = "js-bundler")]
use bundle::{bundle_js, JsBundleRequest};
#[cfg(feature = "js-bundler")]
use optimize::{optimize_source, JsPassOptions, JsRuntime, OptimizeStats, ResolvedPasses};

#[derive(Serialize)]
struct JsCapabilitiesResp {
    ok: bool,
    js_bundler: bool,
    ts_solid: bool,
    ts_ext: bool,
    asset_bake: bool,
    css_bundler: bool,
    oxc_version: &'static str,
    rolldown_version: &'static str,
    lightningcss_version: &'static str,
    runtimes: &'static [&'static str],
    passes: &'static [&'static str],
}

/// Reports compiled-in Oxc / Rolldown capabilities for `mx doctor`.
#[no_mangle]
pub extern "C" fn xtool_js_capabilities(out_len: *mut usize) -> *mut u8 {
    ffi_guard(out_len, || {
        #[cfg(feature = "js-bundler")]
        let resp = JsCapabilitiesResp {
            ok: true,
            js_bundler: true,
            ts_solid: cfg!(feature = "ts-solid"),
            ts_ext: cfg!(feature = "ts-ext"),
            asset_bake: cfg!(feature = "asset-bake"),
            css_bundler: cfg!(feature = "css-bundler"),
            oxc_version: "0.162.0",
            rolldown_version: "1.5.0",
            lightningcss_version: if cfg!(feature = "css-bundler") {
                "1.0.0-alpha.72"
            } else {
                ""
            },
            runtimes: &["web", "workerd", "node", "bun", "hermes", "tsn"],
            passes: &[
                "blit_memmove",
                "oob_hoist",
                "string_builder_concat",
                "bigint_dead_divzero",
                "bigint_wrap_fold",
                "icf_fold",
                "private_props",
                "ctor_to_factory",
                "const_pool_dedup",
                "inline_fns",
                "loop_canon",
                "bigint_num_loops",
                "zero_config_split",
                "bigint_const_hoist",
                "lower_esm_script",
                "mangle_internal_props",
                "minify",
            ],
        };
        #[cfg(not(feature = "js-bundler"))]
        let resp = JsCapabilitiesResp {
            ok: false,
            js_bundler: false,
            ts_solid: false,
            ts_ext: false,
            asset_bake: false,
            css_bundler: cfg!(feature = "css-bundler"),
            oxc_version: "",
            rolldown_version: "",
            lightningcss_version: if cfg!(feature = "css-bundler") {
                "1.0.0-alpha.72"
            } else {
                ""
            },
            runtimes: &[],
            passes: &[],
        };
        return_json(&resp, out_len)
    })
}

#[cfg(feature = "js-bundler")]
#[derive(Debug, Deserialize)]
struct JsOptimizeRequest {
    #[serde(default)]
    code: Option<String>,
    #[serde(default)]
    input_path: Option<String>,
    #[serde(default)]
    output_path: Option<String>,
    #[serde(default)]
    sourcemap_path: Option<String>,
    #[serde(default)]
    filename: Option<String>,
    #[serde(default)]
    runtime: Option<String>,
    #[serde(default)]
    profile: Option<String>,
    #[serde(default)]
    passes: Option<JsPassOptions>,
    #[serde(default)]
    return_code: Option<bool>,
}

#[cfg(feature = "js-bundler")]
#[derive(Serialize)]
struct JsOptimizeResp {
    ok: bool,
    runtime: &'static str,
    input_bytes: usize,
    output_bytes: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    output_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    sourcemap_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    code: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    map: Option<String>,
    stats: OptimizeStats,
}

#[cfg(feature = "js-bundler")]
fn write_parent_and_file(path: &str, content: &str) -> Result<(), String> {
    let p = Path::new(path);
    if let Some(parent) = p.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("mkdir '{}': {e}", parent.display()))?;
        }
    }
    fs::write(p, content.as_bytes()).map_err(|e| format!("write '{path}': {e}"))
}

/// Runs the MoonBit-JS Oxc AST post-processing pipeline on source text or a file.
#[no_mangle]
pub extern "C" fn xtool_js_optimize(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    ffi_guard(out_len, || {
        #[cfg(not(feature = "js-bundler"))]
        {
            let _ = (spec_ptr, spec_len);
            return return_err("xtool_core was built without the js-bundler feature", out_len);
        }

        #[cfg(feature = "js-bundler")]
        {
            let raw = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
                Ok(b) => b,
                Err(e) => return return_err(e, out_len),
            };
            let req: JsOptimizeRequest = match serde_json::from_slice(raw) {
                Ok(r) => r,
                Err(e) => return return_err(&format!("invalid js_optimize json: {e}"), out_len),
            };
            let runtime = match JsRuntime::parse(req.runtime.as_deref().unwrap_or("web")) {
                Ok(r) => r,
                Err(e) => return return_err(&e, out_len),
            };
            let release = !matches!(
                req.profile.as_deref().map(|s| s.to_ascii_lowercase()).as_deref(),
                Some("debug" | "dev" | "development")
            );
            let passes = ResolvedPasses::for_runtime(runtime, release, req.passes.as_ref());

            let (source, default_name) = if let Some(code) = req.code {
                (code, "input.js".to_owned())
            } else if let Some(in_path) = &req.input_path {
                match fs::read_to_string(in_path) {
                    Ok(s) => (s, in_path.clone()),
                    Err(e) => {
                        return return_err(
                            &format!("js_optimize: read '{in_path}': {e}"),
                            out_len,
                        )
                    }
                }
            } else {
                return return_err(
                    "js_optimize: either 'code' or 'input_path' must be provided",
                    out_len,
                );
            };

            let filename = req.filename.unwrap_or(default_name);
            let input_bytes = source.len();
            let out = match optimize_source(&source, &filename, &passes) {
                Ok(o) => o,
                Err(e) => return return_err(&e, out_len),
            };
            let output_bytes = out.code.len();

            if let Some(out_path) = &req.output_path {
                if let Err(e) = write_parent_and_file(out_path, &out.code) {
                    return return_err(&format!("js_optimize: {e}"), out_len);
                }
            }
            let written_map_path = if let (Some(map_str), Some(map_path)) =
                (&out.map, &req.sourcemap_path)
            {
                if let Err(e) = write_parent_and_file(map_path, map_str) {
                    return return_err(&format!("js_optimize: {e}"), out_len);
                }
                Some(map_path.clone())
            } else {
                None
            };

            let include_code = req.return_code.unwrap_or(req.output_path.is_none());
            return_json(
                &JsOptimizeResp {
                    ok: true,
                    runtime: runtime.as_str(),
                    input_bytes,
                    output_bytes,
                    output_path: req.output_path,
                    sourcemap_path: written_map_path,
                    code: include_code.then_some(out.code),
                    map: if req.sourcemap_path.is_none() {
                        out.map
                    } else {
                        None
                    },
                    stats: out.stats,
                },
                out_len,
            )
        }
    })
}

#[cfg(feature = "js-bundler")]
#[derive(Serialize)]
struct JsBundleChunkResp {
    file_name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    output_path: Option<String>,
    bytes: usize,
    is_lazy: bool,
}

#[cfg(feature = "js-bundler")]
#[derive(Serialize)]
struct JsBakedAssetResp {
    id: String,
    kind: String,
    file: String,
    ext: String,
    derived_from: String,
    width: u32,
    height: u32,
    bytes_len: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    bytes_base64: Option<String>,
}

#[cfg(feature = "js-bundler")]
#[derive(Serialize)]
struct JsBundleResp {
    ok: bool,
    bytes: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    output_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    sourcemap_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    code: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    map: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    css: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    chunks: Vec<JsBundleChunkResp>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    assets: Vec<JsBakedAssetResp>,
    stats: OptimizeStats,
    warnings: Vec<String>,
}

/// Bundles a JS/TS entry via Rolldown with MoonBit-JS Oxc optimization & runtime lowering.
#[no_mangle]
pub extern "C" fn xtool_js_bundle(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    ffi_guard(out_len, || {
        #[cfg(not(feature = "js-bundler"))]
        {
            let _ = (spec_ptr, spec_len);
            return return_err("xtool_core was built without the js-bundler feature", out_len);
        }

        #[cfg(feature = "js-bundler")]
        {
            let raw = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
                Ok(b) => b,
                Err(e) => return return_err(e, out_len),
            };
            let req: JsBundleRequest = match serde_json::from_slice(raw) {
                Ok(r) => r,
                Err(e) => return return_err(&format!("invalid js_bundle json: {e}"), out_len),
            };
            let out = match bundle_js(&req) {
                Ok(o) => o,
                Err(e) => return return_err(&e, out_len),
            };
            let bytes = out.code.len();

            let mut chunk_resps: Vec<JsBundleChunkResp> = Vec::new();
            if let Some(out_path) = &req.output_path {
                if let Err(e) = write_parent_and_file(out_path, &out.code) {
                    return return_err(&format!("js_bundle: {e}"), out_len);
                }
                let out_dir = Path::new(out_path).parent().unwrap_or_else(|| Path::new("."));
                for ch in &out.extra_chunks {
                    let ch_path = out_dir.join(&ch.file_name);
                    let ch_path_str = ch_path.to_string_lossy().into_owned();
                    if let Err(e) = write_parent_and_file(&ch_path_str, &ch.code) {
                        return return_err(&format!("js_bundle chunk: {e}"), out_len);
                    }
                    if let Some(ch_map) = ch.map.as_deref() {
                        let map_p = format!("{ch_path_str}.map");
                        let _ = write_parent_and_file(&map_p, ch_map);
                    }
                    chunk_resps.push(JsBundleChunkResp {
                        file_name: ch.file_name.clone(),
                        output_path: Some(ch_path_str),
                        bytes: ch.code.len(),
                        is_lazy: ch.is_lazy,
                    });
                }
            } else {
                for ch in &out.extra_chunks {
                    chunk_resps.push(JsBundleChunkResp {
                        file_name: ch.file_name.clone(),
                        output_path: None,
                        bytes: ch.code.len(),
                        is_lazy: ch.is_lazy,
                    });
                }
            }
            let written_map_path = if let (Some(map_str), Some(map_path)) =
                (&out.map, &req.sourcemap_path)
            {
                if let Err(e) = write_parent_and_file(map_path, map_str) {
                    return return_err(&format!("js_bundle: {e}"), out_len);
                }
                Some(map_path.clone())
            } else {
                None
            };

            let asset_resps: Vec<JsBakedAssetResp> = out
                .assets
                .into_iter()
                .map(|a| {
                    let bytes_len = a.bytes.len();
                    #[cfg(feature = "asset-bake")]
                    let bytes_base64 =
                        (!a.bytes.is_empty()).then(|| assets::base64_encode(&a.bytes));
                    #[cfg(not(feature = "asset-bake"))]
                    let bytes_base64 = None;
                    JsBakedAssetResp {
                        id: a.id,
                        kind: a.kind,
                        file: a.file,
                        ext: a.ext,
                        derived_from: a.derived_from,
                        width: a.pixels.0,
                        height: a.pixels.1,
                        bytes_len,
                        bytes_base64,
                    }
                })
                .collect();

            let include_code = req.return_code.unwrap_or(req.output_path.is_none());
            return_json(
                &JsBundleResp {
                    ok: true,
                    bytes,
                    output_path: req.output_path,
                    sourcemap_path: written_map_path,
                    code: include_code.then_some(out.code),
                    map: if req.sourcemap_path.is_none() {
                        out.map
                    } else {
                        None
                    },
                    css: out.css,
                    chunks: chunk_resps,
                    assets: asset_resps,
                    stats: out.stats,
                    warnings: out.warnings,
                },
                out_len,
            )
        }
    })
}

#[cfg(feature = "css-bundler")]
#[derive(Serialize)]
struct CssProcessResp {
    ok: bool,
    input_bytes: usize,
    output_bytes: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    output_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    sourcemap_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    code: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    map: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    warnings: Vec<String>,
}

/// Bundles, transforms, and minifies CSS via embedded Lightning CSS (`xtool_css_process`).
#[no_mangle]
pub extern "C" fn xtool_css_process(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    ffi_guard(out_len, || {
        #[cfg(not(feature = "css-bundler"))]
        {
            let _ = (spec_ptr, spec_len);
            return return_err("xtool_core was built without the css-bundler feature", out_len);
        }

        #[cfg(feature = "css-bundler")]
        {
            let raw = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
                Ok(b) => b,
                Err(e) => return return_err(e, out_len),
            };
            let req: css::CssProcessRequest = match serde_json::from_slice(raw) {
                Ok(r) => r,
                Err(e) => return return_err(&format!("invalid css_process json: {e}"), out_len),
            };
            let out = match css::process_css(&req) {
                Ok(o) => o,
                Err(e) => return return_err(&e, out_len),
            };
            if let Some(out_path) = &req.output_path {
                if let Err(e) = write_parent_and_file(out_path, &out.code) {
                    return return_err(&format!("css_process: {e}"), out_len);
                }
            }
            let written_map_path =
                if let (Some(map_str), Some(map_path)) = (&out.map, &req.sourcemap_path) {
                    if let Err(e) = write_parent_and_file(map_path, map_str) {
                        return return_err(&format!("css_process: {e}"), out_len);
                    }
                    Some(map_path.clone())
                } else {
                    None
                };
            let include_code = req.return_code.unwrap_or(req.output_path.is_none());
            return_json(
                &CssProcessResp {
                    ok: true,
                    input_bytes: out.input_bytes,
                    output_bytes: out.output_bytes,
                    output_path: req.output_path,
                    sourcemap_path: written_map_path,
                    code: include_code.then_some(out.code),
                    map: if req.sourcemap_path.is_none() {
                        out.map
                    } else {
                        None
                    },
                    warnings: out.warnings,
                },
                out_len,
            )
        }
    })
}

#[cfg(all(test, feature = "js-bundler"))]
mod tests {
    use super::*;

    #[test]
    fn rewrites_moonbit_unsafe_blit_to_memmove_direction() {
        let src = r#"
function $oob() { throw new Error("Index out of bounds"); }
function _M0MPC15array10FixedArray12unsafe__blitGRPB17UnsafeMaybeUninitGdEE(dst, dst_offset, src, src_offset, len) {
  if (dst === src && dst_offset < src_offset) {
    let _tmp = 0;
    while (true) {
      const i = _tmp;
      if (i < len) {
        const _tmp$2 = dst_offset + i | 0;
        const _tmp$3 = src_offset + i | 0;
        if (_tmp$2 >>> 0 < dst.length) {
          dst[_tmp$2] = _tmp$3 >>> 0 < src.length ? src[_tmp$3] : $oob();
        } else {
          $oob();
        }
        _tmp = i + 1 | 0;
        continue;
      } else { return; }
    }
  } else {
    let _tmp = len - 1 | 0;
    let _tmp$2 = len > 0;
    while (true) {
      const i = _tmp;
      const _more = _tmp$2;
      if (_more) {
        const _tmp$3 = dst_offset + i | 0;
        const _tmp$4 = src_offset + i | 0;
        if (_tmp$3 >>> 0 < dst.length) {
          dst[_tmp$3] = _tmp$4 >>> 0 < src.length ? src[_tmp$4] : $oob();
        } else {
          $oob();
        }
        _tmp = i - 1 | 0;
        _tmp$2 = i > 0;
        continue;
      } else { return; }
    }
  }
}
"#;
        let passes = ResolvedPasses::for_runtime(JsRuntime::Hermes, false, None);
        let out = optimize_source(src, "blit.js", &passes).expect("optimize");
        assert_eq!(out.stats.blit_rewritten, 1);
        assert!(
            out.code.contains("dst === src && dst_offset > src_offset && dst_offset < src_offset + len"),
            "{}",
            out.code
        );
        assert!(out.code.contains("for (let i = 0; i < len; i++)"), "{}", out.code);
        assert!(!out.code.contains("? src["), "{}", out.code);
    }

    #[test]
    fn folds_bigint_wraps_divzero_and_hoists_loop_constants() {
        let src = r#"
function $panic() { throw new Error("panic"); }
(() => {
  let s = 0n;
  for (let i = 0; i < 100; i++) {
    if (999983n === 0n) {
      $panic();
    }
    s = BigInt.asUintN(64, BigInt.asIntN(64, BigInt.asUintN(64, BigInt.asUintN(64, s + BigInt.asUintN(64, BigInt.asUintN(64, BigInt(i)) * 3n)) + 7n)) % BigInt.asIntN(64, 999983n));
  }
  console.log(s);
})();
"#;
        let passes = ResolvedPasses::for_runtime(JsRuntime::Hermes, false, None);
        let out = optimize_source(src, "intloop.js", &passes).expect("optimize");
        assert_eq!(out.stats.bigint_divzero_pruned, 1);
        assert!(out.stats.bigint_wraps_folded >= 5, "stats={:?}\n{}", out.stats, out.code);
        assert!(out.stats.bigint_consts_hoisted >= 3, "stats={:?}\n{}", out.stats, out.code);
        assert!(!out.code.contains("999983n === 0n"), "{}", out.code);
        assert!(out.code.contains("const __mx_bi_0="), "{}", out.code);
        assert!(out.code.contains("BigInt.asUintN(64, BigInt.asIntN(64, "), "{}", out.code);

        // Verify power-of-2 modulo-zero algebraic reduction:
        // `BigInt.asUintN(64, BigInt.asIntN(64, x) % 2n) === 0n` -> `((x) & 1n) === 0n`
        let mod2 = "function f(x){return BigInt.asUintN(64, BigInt.asIntN(64, x) % 2n) === 0n;} console.log(f(4n));";
        let mut p2 = ResolvedPasses::for_runtime(JsRuntime::Web, true, None);
        p2.minify = false;
        let out2 = optimize_source(mod2, "mod2.js", &p2).expect("mod2");
        assert!(out2.code.contains("& 1n) === 0n"), "{}", out2.code);
        assert!(!out2.code.contains("asIntN"), "{}", out2.code);
    }

    #[test]
    fn bundles_esm_entry_for_workerd_and_hermes_via_rolldown() {
        let dir = std::env::temp_dir().join(format!("mx_js_bundle_test_{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        fs::write(
            dir.join("helper.js"),
            "export function add(a, b) { return a + b; }\nexport function unused() { return 999; }\n",
        )
        .unwrap();
        fs::write(
            dir.join("entry.js"),
            "import { add } from './helper.js';\nexport default { fetch() { return add(20, 22); } };\n",
        )
        .unwrap();

        // Workerd ESM release bundle
        let w_req = JsBundleRequest {
            entry: dir.join("entry.js").to_string_lossy().into_owned(),
            cwd: Some(dir.to_string_lossy().into_owned()),
            runtime: Some("workerd".into()),
            profile: Some("release".into()),
            minify: Some(true),
            sourcemap: Some(false),
            optimize_mbt_js: Some(true),
            return_code: Some(true),
            ..Default::default()
        };
        let w_out = bundle_js(&w_req).expect("workerd bundle");
        assert!(w_out.stats.minified);
        assert!(w_out.code.contains("export"), "{}", w_out.code);
        assert!(!w_out.code.contains("unused"), "tree-shaking should drop unused: {}", w_out.code);

        // Hermes Script bundle (no export keywords, IIFE-wrapped)
        let h_req = JsBundleRequest {
            entry: dir.join("entry.js").to_string_lossy().into_owned(),
            cwd: Some(dir.to_string_lossy().into_owned()),
            runtime: Some("hermes".into()),
            profile: Some("debug".into()),
            minify: Some(false),
            sourcemap: Some(false),
            optimize_mbt_js: Some(true),
            return_code: Some(true),
            ..Default::default()
        };
        let h_out = bundle_js(&h_req).expect("hermes bundle");
        assert!(h_out.stats.esm_lowered);
        assert!(!h_out.code.contains("export "), "{:?}", h_out.code);
        assert!(h_out.code.starts_with("(function(){"), "{:?}", h_out.code);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn rewrites_string_builder_concat_and_mangles_moonbit_internal_props() {
        let src = r#"
function Foo(a) { this._0 = a; }
Foo.prototype.$tag = 1;
const vtable = { method_0(x) { return x.capacity_mask; } };
function write(self, s) {
  self.val = `${self.val}${s}`;
  return { self: self, method_table: vtable, tag: new Foo(1).$tag, len: s.length };
}
console.log(write({ val: "" }, "hi"));
"#;
        let passes = ResolvedPasses::for_runtime(JsRuntime::Web, true, None);
        let out = optimize_source(src, "sb.js", &passes).expect("optimize");
        assert_eq!(out.stats.string_builder_rewritten, 1);
        assert!(out.stats.minified);
        assert!(out.code.contains(".val+="), "{}", out.code);
        assert!(!out.code.contains("$tag"), "internal $tag should be mangled: {}", out.code);
        assert!(
            !out.code.contains("capacity_mask"),
            "internal capacity_mask should be mangled: {}",
            out.code
        );
        assert!(
            !out.code.contains("method_table"),
            "internal method_table should be mangled: {}",
            out.code
        );
        assert!(out.code.contains(".length"), "standard .length must never be mangled: {}", out.code);
    }

    #[test]
    fn folds_monomorphized_functions_forwarders_and_private_props() {
        let src = r#"
function _M0TP5ArrayGInt(buf, len) { this.buf = buf; this.custom_limit = len; }
function _M0TP5ArrayGStr(b, l) { this.buf = b; this.custom_limit = l; }
function _M0DT4JsonA(v) { this._0 = v; }
_M0DT4JsonA.prototype.$tag = 0;
function _M0DT4JsonB(x) { this._0 = x; }
_M0DT4JsonB.prototype.$tag = 0;
function _M0DT4JsonC(x) { this._0 = x; }
_M0DT4JsonC.prototype.$tag = 1;
function _M0FP4pushInt(a, x) { a.buf.push(x); return a.custom_limit; }
function _M0FP4pushStr(arr, y) { arr.buf.push(y); return arr.custom_limit; }
function _M0FP7wrapInt(a, x) { return _M0FP4pushInt(a, x); }
function _M0FP7wrapStr(a, x) { return _M0FP4pushStr(a, x); }
function _M0FP4sbStatic(sb) { sb.val = `${sb.val}bounds check failed`; }
var _M0FP3ffi = (obj) => obj.extern_field;
console.log(
  _M0FP7wrapInt(new _M0TP5ArrayGInt([], 1), 10),
  _M0FP7wrapStr(new _M0TP5ArrayGStr([], 2), "hi"),
  new _M0DT4JsonA(1).$tag,
  new _M0DT4JsonB(2).$tag,
  new _M0DT4JsonC(3).$tag,
  _M0FP4sbStatic({ val: "" }),
  _M0FP3ffi({ extern_field: 42 })
);
"#;
        let mut passes = ResolvedPasses::for_runtime(JsRuntime::Web, true, None);
        passes.minify = false;
        passes.ctor_to_factory = false;
        passes.inline_fns = false;
        let out = optimize_source(src, "icf.js", &passes).expect("optimize");
        assert!(out.stats.fns_folded >= 3, "expected >=3 ICF folds: {:?}", out.stats);
        assert!(out.stats.forwarders_inlined >= 2, "expected >=2 forwarders: {:?}", out.stats);
        assert!(out.stats.private_props_mangled >= 1, "expected custom_limit mangled: {:?}", out.stats);
        assert!(out.safe_core_fields.contains(&"buf".to_owned()), "{:?}", out.safe_core_fields);
        assert_eq!(out.stats.string_builder_rewritten, 1);
        assert!(!out.code.contains("function _M0TP5ArrayGStr"), "{}", out.code);
        assert!(!out.code.contains("function _M0DT4JsonB"), "{}", out.code);
        assert!(out.code.contains("function _M0DT4JsonC"), "different $tag must stay distinct: {}", out.code);
        assert!(!out.code.contains(".custom_limit"), "private snake_case field should be mangled: {}", out.code);
        assert!(out.code.contains(".extern_field"), "FFI field must never be mangled: {}", out.code);
        assert!(out.code.contains(".val += `bounds check failed`"), "{}", out.code);
    }

    #[test]
    fn lowers_ctors_to_factories_dedups_consts_and_inlines_helpers() {
        let src = r#"
function _M0TP2SV(str, start, end) { this.str = str; this.start = start; this.end = end; }
function _M0DT3Opt(v) { this._0 = v; }
_M0DT3Opt.prototype.$tag = 1;
var _M0K1 = new _M0TP2SV("bg-", 0, 3);
var _M0K2 = new _M0TP2SV("bg-", 0, 3);
var _M0K3 = new _M0TP2SV("text-", 0, 5);
function _M0FP5addOne(x) { return (x + 1) | 0; }
function _M0FP4onlyOnce(a, b) { return _M0FP5addOne(a) + b | 0; }
console.log(_M0K1.str, _M0K2.str, _M0K3.str, new _M0DT3Opt(_M0FP4onlyOnce(10, 20)).$tag);
"#;
        let mut passes = ResolvedPasses::for_runtime(JsRuntime::Web, true, None);
        passes.minify = false;
        let out = optimize_source(src, "cf.js", &passes).expect("optimize");
        assert_eq!(out.stats.ctors_lowered, 2, "{:?}", out.stats);
        assert!(out.stats.new_calls_dropped >= 4, "{:?}", out.stats);
        assert_eq!(out.stats.consts_deduped, 1, "{:?}", out.stats);
        assert!(out.stats.fns_inlined >= 2, "{:?}", out.stats);
        assert!(!out.code.contains("new _M0TP2SV"), "{}", out.code);
        assert!(!out.code.contains(".prototype.$tag"), "{}", out.code);
        assert!(!out.code.contains("var _M0K2"), "{}", out.code);
        assert!(!out.code.contains("function _M0FP4onlyOnce"), "{}", out.code);
    }

    #[test]
    fn canonicalizes_tailrec_loops_ssa_ifs_and_aliases_hot_builtins() {
        let src = r#"
var _M0S1 = "navigated";
var _M0S2 = "navigated";
var _M0S3 = "only_once_msg";
function _M0FP4loop(n) {
  let acc = 0;
  let i = 0;
  for (;;) {
    const _tmp = i;
    if (_tmp < n) {
      let x;
      if ((_tmp & 1) === 0) {
        x = Math.imul(_tmp, 3) | 0;
      } else {
        x = Math.imul(_tmp, 5) | 0;
      }
      acc = (acc + x) | 0;
      i = (_tmp + 1) | 0;
      continue;
    } else {
      break;
    }
  }
  return Math.imul(acc, 7) + Math.imul(acc, 11);
}
console.log(_M0S1, _M0S2, _M0S3, _M0FP4loop(10));
"#;
        let mut passes = ResolvedPasses::for_runtime(JsRuntime::Web, true, None);
        passes.minify = false;
        let out = optimize_source(src, "loop.js", &passes).expect("optimize");
        assert_eq!(out.stats.loops_canonicalized, 1, "{:?}\n{}", out.stats, out.code);
        assert_eq!(out.stats.ssa_ifs_collapsed, 1, "{:?}\n{}", out.stats, out.code);
        assert!(out.stats.redundant_or0_stripped >= 2, "{:?}\n{}", out.stats, out.code);
        assert_eq!(out.stats.builtins_aliased, 4, "{:?}\n{}", out.stats, out.code);
        assert!(!out.code.contains("var _M0S2"), "{}", out.code);
        assert!(!out.code.contains("var _M0S3"), "{}", out.code);
        assert!(out.code.contains("const __mx_imul = Math.imul;"), "{}", out.code);
        assert!(out.code.contains("for (; i < n; i = (i + 1) | 0)"), "{}", out.code);

        // Regression test: update referencing a body-local `let next_idx` must stay in `while` body!
        let local_upd = r#"
function _M0FP4scan(n) {
  let _tmp = 0;
  while (true) {
    const idx = _tmp;
    if (idx < n) {
      let next_idx = idx + 1 | 0;
      _tmp = next_idx;
      continue;
    } else {
      break;
    }
  }
  return _tmp;
}
console.log(_M0FP4scan(5));
"#;
        let out2 = optimize_source(local_upd, "local_upd.js", &passes).expect("local_upd");
        assert!(out2.code.contains("while (_tmp < n)"), "{}", out2.code);
        assert!(!out2.code.contains("for (; _tmp < n; _tmp = next_idx)"), "{}", out2.code);

        // Regression test: live-range interference (`_tmp = i + 1; cond = i < 10;`) must NOT replace `i` with `_tmp`!
        let live_range = r#"
function _M0FP4lr() {
  let _tmp = 1, _cond = true, acc = 0;
  while (true) {
    const i = _tmp;
    if (_cond) {
      acc += i;
      _tmp = i + 1 | 0;
      _cond = i < 5;
      continue;
    } else {
      break;
    }
  }
  return acc;
}
console.log(_M0FP4lr());
"#;
        let out3 = optimize_source(live_range, "live_range.js", &passes).expect("live_range");
        assert!(out3.code.contains("const i = _tmp"), "live-range interference must keep `i`: {}", out3.code);
    }

    #[test]
    fn lowers_range_proven_53bit_bigint_loops_to_number() {
        let src = r#"
function _M0MPC16string6String20unsafe__range__equal(a, ao, b, bo, n) {
  let i = 0; while (i < n) { if (a.charCodeAt(ao + i) !== b.charCodeAt(bo + i)) return false; i++; } return true;
}
(() => {
  let x = 1n;
  let acc = 0n;
  let _tmp = 0;
  while (true) {
    const i = _tmp;
    if (i < 20000000) {
      x = BigInt.asUintN(64, BigInt.asIntN(64, x * 48271n) % BigInt.asIntN(64, 2147483647n));
      if (BigInt.asUintN(64, BigInt.asIntN(64, x) % BigInt.asIntN(64, 2n)) === 0n) {
        acc = BigInt.asUintN(64, acc + 1n);
      }
      _tmp = i + 1 | 0;
      continue;
    } else {
      break;
    }
  }
  console.log(acc, x, _M0MPC16string6String20unsafe__range__equal("bg-red", 0, "bg-", 0, 3));
})();
"#;
        let mut passes = ResolvedPasses::for_runtime(JsRuntime::Hermes, true, None);
        passes.minify = false;
        passes.lower_esm_script = false;
        let out = optimize_source(src, "bi_num.js", &passes).expect("optimize");
        assert_eq!(out.stats.bigint_loops_lowered, 1, "{:?}\n{}", out.stats, out.code);
        assert_eq!(out.stats.string_range_eq_rewritten, 1, "{:?}\n{}", out.stats, out.code);
        assert!(out.code.contains(".startsWith("), "{}", out.code);
        assert!(out.code.contains("* 48271) % 2147483647"), "{}", out.code);
        assert!(out.code.contains("BigInt(__mx_n"), "{}", out.code);

        // strconcat-style loop: local const BigInt temps + int64_to_string_js + BigInt(t.length/charCodeAt) + plain string +=
        let str_src = r#"
var _M0FPB21int64__to__string__js = (num, radix) => BigInt.asIntN(64, num).toString(radix);
function $oob() { throw new Error("oob"); }
(() => {
  let s = "";
  let _tmp0 = 0;
  while (true) {
    const i = _tmp0;
    if (i < 10) {
      s = `${s}item${i},`;
      _tmp0 = i + 1 | 0;
      continue;
    } else { break; }
  }
  let sum_b = 0n;
  let _tmp = 0;
  while (true) {
    const i = _tmp;
    if (i < 12000000) {
      const t = _M0FPB21int64__to__string__js(BigInt.asUintN(64, BigInt.asIntN(64, BigInt.asUintN(64, BigInt(i) * 7919n)) % 1000000n), 10);
      const _tmp$3 = BigInt.asUintN(64, sum_b + BigInt(t.length));
      const _tmp$4 = t.length - 1 | 0;
      sum_b = BigInt.asUintN(64, BigInt.asIntN(64, _tmp$3 + BigInt(_tmp$4 >>> 0 < t.length ? t.charCodeAt(_tmp$4) : $oob())) % 1000000007n);
      _tmp = i + 1 | 0;
      continue;
    } else { break; }
  }
  console.log(s, sum_b);
})();
"#;
        let out2 = optimize_source(str_src, "strconcat_test.js", &passes).expect("strconcat opt");
        assert_eq!(out2.stats.bigint_loops_lowered, 1, "{:?}\n{}", out2.stats, out2.code);
        assert!(out2.code.contains("s += `item${"), "plain string += failed: {}", out2.code);
        assert!(out2.code.contains(".toString(10)"), "int64_to_string lowering failed: {}", out2.code);
        assert!(out2.code.contains("BigInt(__mx_n"), "{}", out2.code);
    }

    #[test]
    fn splits_lazy_routes_with_captured_locals_and_exclusive_subgraphs() {
        let src = r#"
function _M0FP38opraying4core6shared(x) { return x + "!"; }
function _M0FP38opraying3app12settingsOnly(u) { return _M0FP38opraying4core6shared("Settings:" + u); }
function _M0FP38opraying3app13analyticsOnly(u) { return _M0FP38opraying4core6shared("Analytics:" + u); }
var _M0FP38opraying3app17__mx__lazy__import = (_name, fn) => Promise.resolve(fn());
function _M0FP38opraying3app6router(route, user) {
  if (route === "settings") {
    return _M0FP38opraying3app17__mx__lazy__import("settings", () => _M0FP38opraying3app12settingsOnly(user));
  }
  return _M0FP38opraying3app17__mx__lazy__import("analytics", () => _M0FP38opraying3app13analyticsOnly(user));
}
globalThis.__run = _M0FP38opraying3app6router;
"#;
        let res = split::split_web_esm(src, "app.mjs", true, false)
            .expect("split")
            .expect("should split lazy routes");
        assert_eq!(res.lazy_chunks_emitted, 2, "{:?}", res.extra_chunks);
        let settings = res
            .extra_chunks
            .iter()
            .find(|c| c.file_name.starts_with("route-settings.") && c.is_lazy)
            .expect("route-settings chunk");
        let analytics = res
            .extra_chunks
            .iter()
            .find(|c| c.file_name.starts_with("route-analytics.") && c.is_lazy)
            .expect("route-analytics chunk");
        assert!(settings.code.contains("Settings:"), "{}", settings.code);
        assert!(!settings.code.contains("Analytics:"), "{}", settings.code);
        assert!(analytics.code.contains("Analytics:"), "{}", analytics.code);
        assert!(!analytics.code.contains("Settings:"), "{}", analytics.code);
        assert!(!res.entry_code.contains("Settings:"), "entry must not include lazy code: {}", res.entry_code);
        assert!(!res.entry_code.contains("Analytics:"), "entry must not include lazy code: {}", res.entry_code);
        assert!(
            res.entry_code.contains("import(`./route-settings.")
                || res.entry_code.contains("import(\"./route-settings."),
            "{}",
            res.entry_code
        );
    }

    #[test]
    fn splits_hermes_and_esm_lazy_only_routes() {
        let src = r#"
const _M0FP38opraying4core6prefix = "[MX]";
function _M0FP38opraying4core6shared(x) { return _M0FP38opraying4core6prefix + x + "!"; }
function _M0FP38opraying3app12settingsOnly(u) { return _M0FP38opraying4core6shared("Settings:" + u); }
function _M0FP38opraying3app13analyticsOnly(u) { return _M0FP38opraying4core6shared("Analytics:" + u); }
var _M0FP38opraying3app17__mx__lazy__import = (_name, fn) => Promise.resolve(fn());
function _M0FP38opraying3app6router(route, user) {
  if (route === "settings") {
    return _M0FP38opraying3app17__mx__lazy__import("settings", () => _M0FP38opraying3app12settingsOnly(user));
  }
  return _M0FP38opraying3app17__mx__lazy__import("analytics", () => _M0FP38opraying3app13analyticsOnly(user));
}
(() => { globalThis.__run = _M0FP38opraying3app6router; })();
"#;
        // Hermes lazy script/HBC splitting
        let hres = split::split_hermes_lazy_routes(src, "app.jsbundle", false, false)
            .expect("hermes split")
            .expect("should split hermes routes");
        assert_eq!(hres.lazy_chunks_emitted, 2);
        assert_eq!(hres.static_chunks_emitted, 0);
        let core_pos = hres.entry_code.find("globalThis.__mx_core").expect("publishes __mx_core");
        let main_pos = hres.entry_code.find("globalThis.__run").expect("keeps main IIFE");
        assert!(core_pos < main_pos, "__mx_core must be published before main IIFE:\n{}", hres.entry_code);
        assert!(hres.entry_code.contains("__mx_load_chunk"), "{}", hres.entry_code);
        assert!(!hres.entry_code.contains("Settings:"), "{}", hres.entry_code);
        let h_settings = hres
            .extra_chunks
            .iter()
            .find(|c| c.file_name.starts_with("route-settings.") && c.file_name.ends_with(".jsbundle") && c.is_lazy)
            .expect("hermes route-settings chunk");
        assert!(h_settings.code.contains("globalThis.__mx_core"), "{}", h_settings.code);
        assert!(h_settings.code.contains("globalThis.__mx_chunks"), "{}", h_settings.code);
        assert!(h_settings.code.contains("Settings:"), "{}", h_settings.code);
        assert!(!h_settings.code.contains("Analytics:"), "{}", h_settings.code);

        // Node/Bun lazy-only ESM splitting
        let nres = split::split_esm_lazy_only(src, "app.mjs", true, false)
            .expect("esm lazy-only split")
            .expect("should split lazy routes");
        assert_eq!(nres.lazy_chunks_emitted, 2);
        assert!(!nres.entry_code.contains("Settings:"), "{}", nres.entry_code);
        assert!(!nres.entry_code.contains("Analytics:"), "{}", nres.entry_code);
    }

    #[test]
    fn collapses_charcode_match_chains_and_unwraps_const_stringview_matches() {
        let src = r#"
function _M0TPC16string10StringView(s, a, b) { this.str = s; this.start = a; this.end = b; }
function _M0MPC16string10StringView11has__prefix(v, p) { return false; }
function _M0IPC16string10StringViewPB2Eq5equal(v, p) { return false; }
var _M0FP38opraying8tailwind13pre = new _M0TPC16string10StringView("border-", 0, 7);
var _M0FP38opraying8tailwind13eq = new _M0TPC16string10StringView("border", 0, 6);
function _M0FP38opraying8tailwind12body__family(bare) {
  if (_M0MPC16string10StringView11has__prefix(bare, _M0FP38opraying8tailwind13pre)) { return "b-pre"; }
  if (_M0IPC16string10StringViewPB2Eq5equal(bare, _M0FP38opraying8tailwind13eq)) { return "b-eq"; }
  _L: {
    if ((bare.end - bare.start | 0) === 8) {
      const _x = bare.str.charCodeAt(bare.start);
      if (_x === 97) {
        const _x$2 = bare.str.charCodeAt(bare.start + 1 | 0);
        if (_x$2 === 98) {
          const _x$3 = bare.str.charCodeAt(bare.start + 2 | 0);
          if (_x$3 === 115) {
            const _x$4 = bare.str.charCodeAt(bare.start + 3 | 0);
            if (_x$4 === 111) {
              return "position";
            } else { break _L; }
          } else { break _L; }
        } else { break _L; }
      } else { break _L; }
    }
  }
  return "";
}
console.log(_M0FP38opraying8tailwind12body__family(new _M0TPC16string10StringView("abso1234", 0, 8)));
"#;
        let (out, st) = str_match::run_str_match_opts(src, "tw.js", oxc_span::SourceType::mjs())
            .expect("str_match");
        assert_eq!(st.charcode_chains_collapsed, 1, "{st:?}\n{out}");
        assert_eq!(st.charcode_steps_removed, 3, "{st:?}\n{out}");
        assert_eq!(st.stringview_consts_unwrapped, 2, "{st:?}\n{out}");
        assert!(out.contains("bare.str.startsWith(\"abso\", bare.start)"), "{out}");
        assert!(out.contains("var _M0FP38opraying8tailwind13pre = \"border-\""), "{out}");
        assert!(out.contains("_M0FPB11__mx_sv_pre(bare, _M0FP38opraying8tailwind13pre)"), "{out}");
        assert!(out.contains("_M0FPB10__mx_sv_eq(bare, _M0FP38opraying8tailwind13eq)"), "{out}");

        // Also verify Rolldown-inlined braceless `if (s.charCodeAt(...) === c)` chains!
        let inline_src = r#"
function f(bare) {
  _L: if ((bare.end - bare.start | 0) === 8) {
    if (bare.str.charCodeAt(bare.start) === 97) {
      if (bare.str.charCodeAt(bare.start + 1 | 0) === 98) {
        if (bare.str.charCodeAt(bare.start + 2 | 0) === 115) return "position";
        else break _L;
      } else break _L;
    } else break _L;
  }
  return "";
}
"#;
        let (out2, st2) = str_match::run_str_match_opts(inline_src, "tw2.js", oxc_span::SourceType::mjs())
            .expect("str_match inline");
        assert_eq!(st2.charcode_chains_collapsed, 1, "{st2:?}\n{out2}");
        assert!(out2.contains("bare.str.startsWith(\"abs\", bare.start)"), "{out2}");
    }

    #[test]
    fn strips_trailing_undefined_args_and_aliases_value_void0() {
        let mut src = String::from(
            "function _M0FP38opraying2ui4node(a, b, c, d, e) { const out = [a, b, c, d, e]; return out; }\n\
             function _M0FP38opraying2ui6vararg(a, b) { return arguments.length; }\n",
        );
        src.push_str("console.log(_M0FP38opraying2ui4node(1, undefined, 2, undefined, undefined));\n");
        src.push_str("console.log(_M0FP38opraying2ui6vararg(1, undefined));\n");
        // Emit 45 value-position undefineds + 1 comparison undefined to test void 0 aliasing
        src.push_str("const arr = [");
        for i in 0..45 {
            if i > 0 {
                src.push(',');
            }
            src.push_str("undefined");
        }
        src.push_str("];\nconsole.log(arr.length, arr[0] === undefined);\n");
        let passes = ResolvedPasses::for_runtime(JsRuntime::Web, true, None);
        let out = optimize_source(&src, "undef.mjs", &passes).expect("optimize");
        assert_eq!(out.stats.trailing_undef_args_stripped, 2, "{:?}\n{}", out.stats, out.code);
        // Trailing undefineds stripped on `node(1, undefined, 2, undefined, undefined)` -> 3 args
        // `vararg(1, undefined)` preserved because it reads `arguments.length`!
        assert!(out.code.contains("arguments.length"), "{}", out.code);
        // Value-position void 0 aliased to short `let <u>;`, while `===void 0` kept intact
        assert!(out.code.contains("===void 0") || out.code.contains("void 0==="), "{}", out.code);
        assert!(out.code.matches("void 0").count() <= 3, "value void 0 should be aliased: {}", out.code);
    }

    #[test]
    fn bundles_in_memory_ts_with_aliases_and_lazy_routes() {
        let mut files = std::collections::BTreeMap::new();
        files.insert(
            "/app/shims/fs.ts".to_owned(),
            "export function readText(p: string): string { return 'VFS:' + p; }\n".to_owned(),
        );
        files.insert(
            "/app/settings.ts".to_owned(),
            "import { readText } from 'node:fs';\nexport function renderSettings(u: string): string { const r = readText('/cfg/' + u); return 'SETTINGS:' + r; }\n".to_owned(),
        );
        files.insert(
            "/app/main.ts".to_owned(),
            "import { renderSettings } from './settings';\nconst __mx_lazy_import = <T,>(_n: string, f: () => T) => Promise.resolve(f());\nexport function open(user: string): Promise<string> { return __mx_lazy_import('settings', () => renderSettings(user)); }\n".to_owned(),
        );
        let mut alias = std::collections::BTreeMap::new();
        alias.insert("node:fs".to_owned(), "/app/shims/fs.ts".to_owned());

        let req = JsBundleRequest {
            entry: "/app/main.ts".to_owned(),
            cwd: Some("/app".to_owned()),
            output_path: None,
            sourcemap_path: None,
            runtime: Some("web".to_owned()),
            profile: Some("release".to_owned()),
            format: Some("esm".to_owned()),
            platform: None,
            minify: Some(true),
            sourcemap: Some(false),
            external: None,
            alias: Some(alias),
            files: Some(files),
            memory_only: Some(true),
            jsx: None,
            jsx_module: None,
            jsx_generate: None,
            node_builtins_external: Some(false),
            define: None,
            conditions: None,
            optimize_mbt_js: Some(true),
            passes: None,
            return_code: Some(true),
            ..Default::default()
        };
        let out = bundle_js(&req).expect("in-memory TS bundle");
        assert!(
            out.extra_chunks
                .iter()
                .any(|c| c.file_name.starts_with("route-settings.") && c.is_lazy),
            "expected lazy route chunk from TS entry: {:?}\n{}",
            out.extra_chunks,
            out.code
        );
        let route = out
            .extra_chunks
            .iter()
            .find(|c| c.file_name.starts_with("route-settings."))
            .unwrap();
        assert!(route.code.contains("VFS:") || out.code.contains("VFS:"), "alias shim missing");
        assert!(route.code.contains("SETTINGS:"), "{}", route.code);
        assert!(!out.code.contains("SETTINGS:"), "entry must not include lazy route code");
    }

    #[cfg(feature = "ts-solid")]
    #[test]
    fn bundles_in_memory_solid_tsx_universal_and_dom() {
        let mut files = std::collections::BTreeMap::new();
        files.insert(
            "/app/renderer.ts".to_owned(),
            "export function createElement(tag: string) { return { tag, props: {} as any, children: [] as any[] }; }\n\
             export function setProp(el: any, k: string, v: any) { el.props[k] = v; }\n\
             export function insert(el: any, v: any) { el.children.push(typeof v === 'function' ? v() : v); }\n\
             export function effect(fn: () => void) { fn(); }\n\
             export function createComponent(fn: any, props: any) { return fn(props); }\n"
                .to_owned(),
        );
        files.insert(
            "/app/App.tsx".to_owned(),
            "const Badge = (props: { label: string }) => <view class=\"badge\">{props.label}</view>;\n\
             export function mount(name: string) { return <Badge label={name} />; }\n"
                .to_owned(),
        );
        let mut alias = std::collections::BTreeMap::new();
        alias.insert("holt/renderer".to_owned(), "/app/renderer.ts".to_owned());

        let req = JsBundleRequest {
            entry: "/app/App.tsx".to_owned(),
            cwd: Some("/app".to_owned()),
            runtime: Some("hermes".to_owned()),
            profile: Some("debug".to_owned()),
            format: Some("esm".to_owned()),
            minify: Some(false),
            sourcemap: Some(false),
            alias: Some(alias),
            files: Some(files),
            memory_only: Some(true),
            jsx: Some("solid".to_owned()),
            jsx_module: Some("holt/renderer".to_owned()),
            jsx_generate: Some("universal".to_owned()),
            optimize_mbt_js: Some(false),
            return_code: Some(true),
            ..Default::default()
        };
        let out = bundle_js(&req).expect("solid tsx universal bundle");
        assert!(out.code.contains("createElement(\"view\")"), "{}", out.code);
        assert!(out.code.contains("createComponent("), "{}", out.code);
        assert!(!out.code.contains("<view"), "JSX must be lowered: {}", out.code);

        // Also test DOM mode (`solid-js/web` template generation)
        let mut dom_files = std::collections::BTreeMap::new();
        dom_files.insert(
            "/app/dom-rt.ts".to_owned(),
            "export function template(html: string) { return () => html; }\n\
             export function insert(el: any, v: any) { return [el, v]; }\n"
                .to_owned(),
        );
        dom_files.insert(
            "/app/DomApp.tsx".to_owned(),
            "export function view(msg: string) { return <div class=\"card\">{msg}</div>; }\n"
                .to_owned(),
        );
        let mut dom_alias = std::collections::BTreeMap::new();
        dom_alias.insert("solid-js/web".to_owned(), "/app/dom-rt.ts".to_owned());
        let dom_req = JsBundleRequest {
            entry: "/app/DomApp.tsx".to_owned(),
            cwd: Some("/app".to_owned()),
            runtime: Some("web".to_owned()),
            profile: Some("debug".to_owned()),
            format: Some("esm".to_owned()),
            minify: Some(false),
            sourcemap: Some(false),
            alias: Some(dom_alias),
            files: Some(dom_files),
            memory_only: Some(true),
            jsx: Some("solid".to_owned()),
            jsx_generate: Some("dom".to_owned()),
            optimize_mbt_js: Some(false),
            return_code: Some(true),
            ..Default::default()
        };
        let dom_out = bundle_js(&dom_req).expect("solid tsx dom bundle");
        assert!(dom_out.code.contains("<div class=card>"), "{}", dom_out.code);
        assert!(dom_out.code.contains("template("), "{}", dom_out.code);
    }

    #[cfg(feature = "ts-ext")]
    #[test]
    fn bundles_in_memory_tsover_and_typegpu() {
        let mut files = std::collections::BTreeMap::new();
        files.insert(
            "/app/tgpu.ts".to_owned(),
            "export default { '~unstable': { fn: (f: any) => f } };\n\
             export function $internal(fn: any, meta: any) { fn.__meta = meta; return fn; }\n"
                .to_owned(),
        );
        files.insert(
            "/app/shader.ts".to_owned(),
            "\"use tsover\";\n\
             export function addVec(a: any, b: any) { return a + b; }\n\
             export const shade = (x: number) => {\n\
               'use gpu';\n\
               return x * 2;\n\
             };\n"
                .to_owned(),
        );
        let mut alias = std::collections::BTreeMap::new();
        alias.insert("typegpu".to_owned(), "/app/tgpu.ts".to_owned());
        let req = JsBundleRequest {
            entry: "/app/shader.ts".to_owned(),
            cwd: Some("/app".to_owned()),
            runtime: Some("web".to_owned()),
            profile: Some("debug".to_owned()),
            format: Some("esm".to_owned()),
            minify: Some(false),
            sourcemap: Some(false),
            alias: Some(alias),
            files: Some(files),
            memory_only: Some(true),
            ext_syntax: Some(true),
            optimize_mbt_js: Some(false),
            return_code: Some(true),
            ..Default::default()
        };
        let out = bundle_js(&req).expect("tsover + typegpu bundle");
        assert!(
            out.code.contains("add") || out.code.contains("tsover"),
            "expected tsover operator rewrite: {}",
            out.code
        );
        assert!(
            out.code.contains("__TYPEGPU_META__") || out.code.contains("ast"),
            "expected TypeGPU metadata wrapping: {}",
            out.code
        );
    }

    #[cfg(feature = "asset-bake")]
    #[test]
    fn bundles_in_memory_svg_asset_bake() {
        let mut files = std::collections::BTreeMap::new();
        files.insert(
            "/app/icon.svg".to_owned(),
            "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"16\" height=\"16\">\
             <rect width=\"16\" height=\"16\" fill=\"#ff0000\"/></svg>"
                .to_owned(),
        );
        files.insert(
            "/app/main.ts".to_owned(),
            "import icon from './icon.svg' with { type: 'image' };\n\
             export function getIcon() { return icon; }\n"
                .to_owned(),
        );
        let req = JsBundleRequest {
            entry: "/app/main.ts".to_owned(),
            cwd: Some("/app".to_owned()),
            runtime: Some("hermes".to_owned()),
            profile: Some("debug".to_owned()),
            format: Some("esm".to_owned()),
            minify: Some(false),
            sourcemap: Some(false),
            files: Some(files),
            memory_only: Some(true),
            assets: Some(true),
            asset_density: Some(2),
            optimize_mbt_js: Some(false),
            return_code: Some(true),
            ..Default::default()
        };
        let out = bundle_js(&req).expect("in-memory svg asset bake bundle");
        assert!(out.code.contains("kind: \"bundled\""), "{}", out.code);
        assert!(out.code.contains("icon.svg"), "{}", out.code);
        assert!(!out.code.contains(" with "), "import attribute must be stripped: {}", out.code);
        assert_eq!(out.assets.len(), 1, "expected 1 baked asset");
        let icon = &out.assets[0];
        assert_eq!(icon.id, "icon.svg");
        assert_eq!(icon.kind, "image");
        assert_eq!(icon.ext, "img");
        assert_eq!(icon.derived_from, "svg@2x");
        assert_eq!(icon.pixels, (32, 32));
        assert!(!icon.bytes.is_empty(), "expected baked IMG payload bytes");
    }

    #[cfg(feature = "css-bundler")]
    #[test]
    fn extracts_and_minifies_css_imported_from_js() {
        let mut files = std::collections::BTreeMap::new();
        files.insert(
            "/app/styles.css".to_owned(),
            "/* widget */\n.box { color: #ffffff; & .inner { padding: 4px; } }\n".to_owned(),
        );
        files.insert(
            "/app/entry.js".to_owned(),
            "import './styles.css';\nexport const ok = 1;\n".to_owned(),
        );
        let req = JsBundleRequest {
            entry: "/app/entry.js".to_owned(),
            cwd: Some("/app".to_owned()),
            runtime: Some("web".to_owned()),
            profile: Some("release".to_owned()),
            format: Some("esm".to_owned()),
            minify: Some(true),
            sourcemap: Some(false),
            files: Some(files),
            memory_only: Some(true),
            css_targets: Some(vec!["chrome >= 90".to_owned()]),
            optimize_mbt_js: Some(false),
            return_code: Some(true),
            ..Default::default()
        };
        let out = bundle_js(&req).expect("css extract bundle");
        let css = out.css.expect("expected css output");
        assert!(!css.contains("/* widget */"), "{css}");
        assert!(css.contains("#fff"), "{css}");
        assert!(css.contains(".box .inner"), "{css}");
    }
}
