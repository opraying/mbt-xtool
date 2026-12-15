//! C ABI entrypoints for the Oxc + Rolldown JS/Web toolchain inside `xtool_core`.

#[cfg(feature = "js-bundler")]
mod bundle;
#[cfg(feature = "js-bundler")]
mod lower_esm;
#[cfg(feature = "js-bundler")]
mod optimize;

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
    oxc_version: &'static str,
    rolldown_version: &'static str,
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
            oxc_version: "0.162.0",
            rolldown_version: "1.5.0",
            runtimes: &["web", "workerd", "node", "bun", "hermes", "tsn"],
            passes: &[
                "blit_memmove",
                "oob_hoist",
                "string_builder_concat",
                "bigint_dead_divzero",
                "bigint_wrap_fold",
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
            oxc_version: "",
            rolldown_version: "",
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

            if let Some(out_path) = &req.output_path {
                if let Err(e) = write_parent_and_file(out_path, &out.code) {
                    return return_err(&format!("js_bundle: {e}"), out_len);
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
                    stats: out.stats,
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
            output_path: None,
            sourcemap_path: None,
            runtime: Some("workerd".into()),
            profile: Some("release".into()),
            format: None,
            platform: None,
            minify: Some(true),
            sourcemap: Some(false),
            external: None,
            define: None,
            conditions: None,
            optimize_mbt_js: Some(true),
            passes: None,
            return_code: Some(true),
        };
        let w_out = bundle_js(&w_req).expect("workerd bundle");
        assert!(w_out.stats.minified);
        assert!(w_out.code.contains("export"), "{}", w_out.code);
        assert!(!w_out.code.contains("unused"), "tree-shaking should drop unused: {}", w_out.code);

        // Hermes Script bundle (no export keywords, IIFE-wrapped)
        let h_req = JsBundleRequest {
            entry: dir.join("entry.js").to_string_lossy().into_owned(),
            cwd: Some(dir.to_string_lossy().into_owned()),
            output_path: None,
            sourcemap_path: None,
            runtime: Some("hermes".into()),
            profile: Some("debug".into()),
            format: None,
            platform: None,
            minify: Some(false),
            sourcemap: Some(false),
            external: None,
            define: None,
            conditions: None,
            optimize_mbt_js: Some(true),
            passes: None,
            return_code: Some(true),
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
}
