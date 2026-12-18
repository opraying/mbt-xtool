///|
/// Shared JS/Web Oxc + Rolldown optimization & bundling options.
#derive(Debug, Eq)
pub(all) struct JsBuildOptions {
  bundler : Bool
  optimize : Bool
  release : Bool
  minify : Bool?
  sourcemap : Bool
  blit_checked : Bool
  bigint_const_hoist : Bool?
  mangle_internal_props : Bool?
  format : String
  external : Array[String]
  aliases : Map[String, String]
  defines : Map[String, String]
  jsx : String
  jsx_module : String
  jsx_generate : String
  node_builtins_external : Bool?
  ext_syntax : Bool?
  assets : Bool
  asset_density : Int32
}

///|
pub fn JsBuildOptions::default(release~ : Bool = false) -> JsBuildOptions {
  {
    bundler: true,
    optimize: true,
    release,
    minify: None,
    sourcemap: false,
    blit_checked: true,
    bigint_const_hoist: None,
    mangle_internal_props: None,
    format: "",
    external: [],
    aliases: Map([]),
    defines: Map([]),
    jsx: "",
    jsx_module: "",
    jsx_generate: "",
    node_builtins_external: None,
    ext_syntax: None,
    assets: false,
    asset_density: 1,
  }
}

///|
pub fn JsBuildOptions::new(
  bundler~ : Bool = true,
  optimize~ : Bool = true,
  release~ : Bool = false,
  minify~ : Bool? = None,
  sourcemap~ : Bool = false,
  blit_checked~ : Bool = true,
  bigint_const_hoist~ : Bool? = None,
  mangle_internal_props~ : Bool? = None,
  format~ : String = "",
  external~ : Array[String] = [],
  aliases~ : Map[String, String] = Map([]),
  defines~ : Map[String, String] = Map([]),
  jsx~ : String = "",
  jsx_module~ : String = "",
  jsx_generate~ : String = "",
  node_builtins_external~ : Bool? = None,
  ext_syntax~ : Bool? = None,
  assets~ : Bool = false,
  asset_density~ : Int32 = 1,
) -> JsBuildOptions {
  {
    bundler,
    optimize,
    release,
    minify,
    sourcemap,
    blit_checked,
    bigint_const_hoist,
    mangle_internal_props,
    format,
    external,
    aliases,
    defines,
    jsx,
    jsx_module,
    jsx_generate,
    node_builtins_external,
    ext_syntax,
    assets,
    asset_density,
  }
}

///|
fn build_passes_json(opts : JsBuildOptions, runtime : String) -> Json {
  let passes : Map[String, Json] = {
    "blit_checked": Json::boolean(opts.blit_checked),
    "sourcemap": Json::boolean(opts.sourcemap),
  }
  if !opts.optimize {
    passes["blit_memmove"] = Json::boolean(false)
    passes["oob_hoist"] = Json::boolean(false)
    passes["bigint_dead_divzero"] = Json::boolean(false)
    passes["bigint_wrap_fold"] = Json::boolean(false)
    passes["bigint_const_hoist"] = Json::boolean(false)
  } else if opts.bigint_const_hoist is Some(hoist) {
    passes["bigint_const_hoist"] = Json::boolean(hoist)
  }
  if opts.minify is Some(m) {
    passes["minify"] = Json::boolean(m)
  }
  if opts.mangle_internal_props is Some(mp) {
    passes["mangle_internal_props"] = Json::boolean(mp)
  }
  if runtime == "hermes" {
    passes["lower_esm_script"] = Json::boolean(true)
  }
  Json::object(passes)
}

///|
/// Internal helper executing the JS/TS pipeline and returning optimization stats,
/// split chunks, and any Rolldown-extracted CSS processed by Lightning CSS.
pub fn run_js_pipeline_web(
  entry_path : String,
  cwd : String,
  out_js_path : String,
  sourcemap_path : String?,
  runtime : String,
  opts : JsBuildOptions,
  css_minify~ : Bool? = None,
  css_targets~ : Array[String] = [],
) -> (@CoreFfi.JsOptimizeStats, Array[@CoreFfi.JsBundleChunk], String?) raise PackError {
  let profile = if opts.release { "release" } else { "debug" }
  if opts.bundler {
    let fields : Map[String, Json] = {
      "entry": Json::string(entry_path),
      "cwd": Json::string(cwd),
      "output_path": Json::string(out_js_path),
      "runtime": Json::string(runtime),
      "profile": Json::string(profile),
      "optimize_mbt_js": Json::boolean(opts.optimize),
      "sourcemap": Json::boolean(opts.sourcemap),
      "passes": build_passes_json(opts, runtime),
      "return_code": Json::boolean(false),
    }
    if sourcemap_path is Some(sp) && opts.sourcemap {
      fields["sourcemap_path"] = Json::string(sp)
    }
    if !opts.format.trim().is_empty() {
      fields["format"] = Json::string(opts.format.trim().to_owned())
    }
    if opts.minify is Some(m) {
      fields["minify"] = Json::boolean(m)
    }
    if css_minify is Some(cm) {
      fields["css_minify"] = Json::boolean(cm)
    }
    if !css_targets.is_empty() {
      fields["css_targets"] = Json::array(
        css_targets.map(fn(s) { Json::string(s) }),
      )
    }
    if !opts.external.is_empty() {
      fields["external"] = Json::array(
        opts.external.map(fn(s) { Json::string(s) }),
      )
    }
    if !opts.aliases.is_empty() {
      let alias_obj : Map[String, Json] = Map([])
      for k, v in opts.aliases {
        alias_obj[k] = Json::string(v)
      }
      fields["alias"] = Json::object(alias_obj)
    }
    if !opts.jsx.trim().is_empty() {
      fields["jsx"] = Json::string(opts.jsx.trim().to_owned())
    }
    if !opts.jsx_module.trim().is_empty() {
      fields["jsx_module"] = Json::string(opts.jsx_module.trim().to_owned())
    }
    if !opts.jsx_generate.trim().is_empty() {
      fields["jsx_generate"] = Json::string(opts.jsx_generate.trim().to_owned())
    }
    if opts.node_builtins_external is Some(nbe) {
      fields["node_builtins_external"] = Json::boolean(nbe)
    }
    if opts.ext_syntax is Some(es) {
      fields["ext_syntax"] = Json::boolean(es)
    }
    if opts.assets {
      fields["assets"] = Json::boolean(true)
      if opts.asset_density > 1 {
        fields["asset_density"] = Json::number(opts.asset_density.to_double())
      }
    }
    if !opts.defines.is_empty() {
      let def_obj : Map[String, Json] = Map([])
      for k, v in opts.defines {
        def_obj[k] = Json::string(v)
      }
      fields["define"] = Json::object(def_obj)
    }
    let res = @CoreFfi.js_bundle(Json::object(fields).stringify()) catch {
      err => raise PackError("js_bundle (\{runtime}): \{err}")
    }
    (res.stats, res.chunks, res.css)
  } else {
    let fields : Map[String, Json] = {
      "input_path": Json::string(entry_path),
      "output_path": Json::string(out_js_path),
      "runtime": Json::string(runtime),
      "profile": Json::string(profile),
      "passes": build_passes_json(opts, runtime),
      "return_code": Json::boolean(false),
    }
    if sourcemap_path is Some(sp) && opts.sourcemap {
      fields["sourcemap_path"] = Json::string(sp)
    }
    let res = @CoreFfi.js_optimize(Json::object(fields).stringify()) catch {
      err => raise PackError("js_optimize (\{runtime}): \{err}")
    }
    (res.stats, [], None)
  }
}

///|
/// Runs the embedded Rolldown + Oxc MoonBit-JS optimization pipeline from `entry_path`
/// to `out_js_path`, returning AST optimization statistics and any emitted split chunks.
pub fn run_js_pipeline_full(
  entry_path : String,
  cwd : String,
  out_js_path : String,
  sourcemap_path : String?,
  runtime : String,
  opts : JsBuildOptions,
) -> (@CoreFfi.JsOptimizeStats, Array[@CoreFfi.JsBundleChunk]) raise PackError {
  let (stats, chunks, _) = run_js_pipeline_web(
    entry_path, cwd, out_js_path, sourcemap_path, runtime, opts,
  )
  (stats, chunks)
}

///|
/// Runs the embedded Rolldown + Oxc MoonBit-JS optimization pipeline from `entry_path`
/// to `out_js_path`, returning AST optimization statistics.
pub fn run_js_pipeline(
  entry_path : String,
  cwd : String,
  out_js_path : String,
  sourcemap_path : String?,
  runtime : String,
  opts : JsBuildOptions,
) -> @CoreFfi.JsOptimizeStats raise PackError {
  let (stats, _) = run_js_pipeline_full(
    entry_path, cwd, out_js_path, sourcemap_path, runtime, opts,
  )
  stats
}

///|
/// Discovers `hermesc` from explicit manifest config, env (`MX_HERMESC`/`HERMESC`),
/// or `PATH`.
pub fn discover_hermesc(explicit~ : String = "") -> String? {
  let exp = explicit.trim().to_owned()
  if !exp.is_empty() && (@CoreFfi.fs_is_file(exp) catch { _ => false }) {
    return Some(exp)
  }
  for env_key in ["MX_HERMESC", "HERMESC"] {
    let v = @env.get_env_var(env_key).unwrap_or("").trim().to_owned()
    if !v.is_empty() && (@CoreFfi.fs_is_file(v) catch { _ => false }) {
      return Some(v)
    }
  }
  find_in_path("hermesc")
}

///|
/// Discovers `hermes` runtime binary from explicit manifest config, env (`MX_HERMES`/`HERMES`),
/// or `PATH`.
pub fn discover_hermes_bin(explicit~ : String = "") -> String? {
  let exp = explicit.trim().to_owned()
  if !exp.is_empty() && (@CoreFfi.fs_is_file(exp) catch { _ => false }) {
    return Some(exp)
  }
  for env_key in ["MX_HERMES", "HERMES"] {
    let v = @env.get_env_var(env_key).unwrap_or("").trim().to_owned()
    if !v.is_empty() && (@CoreFfi.fs_is_file(v) catch { _ => false }) {
      return Some(v)
    }
  }
  find_in_path("hermes")
}

///|
/// Discovers `bun` binary from explicit manifest config, env (`MX_BUN`/`BUN`),
/// or `PATH`.
pub fn discover_bun_bin(explicit~ : String = "") -> String? {
  let exp = explicit.trim().to_owned()
  if !exp.is_empty() && (@CoreFfi.fs_is_file(exp) catch { _ => false }) {
    return Some(exp)
  }
  for env_key in ["MX_BUN", "BUN"] {
    let v = @env.get_env_var(env_key).unwrap_or("").trim().to_owned()
    if !v.is_empty() && (@CoreFfi.fs_is_file(v) catch { _ => false }) {
      return Some(v)
    }
  }
  find_in_path("bun")
}

///|
/// Discovers `tsn` AOT compiler binary from env (`MX_TSN`/`TSN`) or `PATH`.
pub fn discover_tsn_bin() -> String? {
  for env_key in ["MX_TSN", "TSN"] {
    let v = @env.get_env_var(env_key).unwrap_or("").trim().to_owned()
    if !v.is_empty() && (@CoreFfi.fs_is_file(v) catch { _ => false }) {
      return Some(v)
    }
  }
  find_in_path("tsn")
}

///|
/// Specification for packing a non-browser JS runtime target (`workerd`, `node`,
/// `bun`, `hermes`, `tsn`).
#derive(Debug)
pub(all) struct JsRuntimePackSpec {
  app_name : String
  slug : String
  entry_path : String
  entry_wrapper : String?
  project_dir : String
  out_dir : String
  format : String
  js_opts : JsBuildOptions
  assets : Array[(String, String)]
  hermes_bytecode : Bool
  hermesc_bin : String
  bun_bytecode : Bool
  bun_bin : String
  workerd_compat_date : String
  workerd_nodejs_compat : Bool
}

///|
pub fn JsRuntimePackSpec::new(
  app_name~ : String,
  entry_path~ : String,
  project_dir~ : String,
  out_dir~ : String,
  slug~ : String = "",
  entry_wrapper~ : String? = None,
  format~ : String = "",
  js_opts~ : JsBuildOptions = JsBuildOptions::default(),
  assets~ : Array[(String, String)] = [],
  hermes_bytecode~ : Bool = true,
  hermesc_bin~ : String = "",
  bun_bytecode~ : Bool = true,
  bun_bin~ : String = "",
  workerd_compat_date~ : String = "2025-01-01",
  workerd_nodejs_compat~ : Bool = true,
) -> JsRuntimePackSpec {
  let resolved_slug = if slug.is_empty() {
    sanitize_slug(app_name)
  } else {
    sanitize_slug(slug)
  }
  {
    app_name,
    slug: resolved_slug,
    entry_path,
    entry_wrapper,
    project_dir,
    out_dir,
    format,
    js_opts,
    assets,
    hermes_bytecode,
    hermesc_bin,
    bun_bytecode,
    bun_bin,
    workerd_compat_date,
    workerd_nodejs_compat,
  }
}

///|
fn copy_runtime_assets(
  out_dir : String,
  assets : Array[(String, String)],
  extra_files : Array[String],
) -> Unit raise PackError {
  for pair in assets {
    let (src, raw_rel) = pair
    let rel = validate_rel_path(raw_rel)
    let dst = join_path(out_dir, rel)
    let copied = copy_tree(src, dst)
    for p in copied {
      extra_files.push(p)
    }
  }
}

///|
fn zip_directory_to(
  src_dir : String,
  zip_path : String,
) -> String raise PackError {
  let files = walk_dir_files(src_dir)
  let entries : Array[Json] = []
  for pair in files {
    let (rel, abs) = pair
    entries.push(
      Json::object({
        "archive_path": Json::string(rel),
        "src_path": Json::string(abs),
        "mode": Json::number(420.0),
        "store": Json::boolean(false),
        "align": Json::number(0.0),
      }),
    )
  }
  let spec = Json::object({
    "out_path": Json::string(zip_path),
    "entries": Json::array(entries),
  })
  @CoreFfi.zip_pack(spec.stringify()) catch {
    err => raise PackError("zip_pack '\{zip_path}': \{err}")
  }
}

///|
fn walk_dir_files(root : String) -> Array[(String, String)] raise PackError {
  let out : Array[(String, String)] = []
  fn visit(dir : String, prefix : String) -> Unit raise PackError {
    let names = @CoreFfi.fs_list_dir(dir) catch {
      err => raise PackError("list_dir '\{dir}': \{err}")
    }
    names.sort()
    for name in names {
      let abs = join_path(dir, name)
      let rel = if prefix.is_empty() { name } else { "\{prefix}/\{name}" }
      if (@CoreFfi.fs_is_dir(abs) catch { _ => false }) {
        visit(abs, rel)
      } else if (@CoreFfi.fs_is_file(abs) catch { _ => false }) {
        out.push((rel, abs))
      }
    }
  }
  visit(root, "")
  out
}

///|
/// Packs a Cloudflare Workers (`workerd`) single-file ESM bundle + `wrangler.toml`.
pub fn pack_workerd(spec : JsRuntimePackSpec) -> PackOutput raise PackError {
  if spec.out_dir.is_empty() {
    raise PackError("workerd out_dir must not be empty")
  }
  @CoreFfi.fs_mkdir_all(spec.out_dir) catch {
    err => raise PackError("mkdir '\{spec.out_dir}': \{err}")
  }
  let worker_js = join_path(spec.out_dir, "worker.mjs")
  let map_path = join_path(spec.out_dir, "worker.mjs.map")
  let opts = {
    ..spec.js_opts,
    format: if spec.js_opts.format.is_empty() {
      "esm"
    } else {
      spec.js_opts.format
    },
  }
  // If a Cloudflare Worker wrapper (`<entry.workerd>/entry.mjs`) is present,
  // stage it next to the compiled JS. The wrapper must import `./<dir>.js`,
  // where `<dir>` is the entry directory name (`cmd/Bin` -> `./Bin.js`).
  // Rolldown then bundles both into one `worker.mjs`.
  let mut stage_dir : String? = None
  let mut bundle_entry = spec.entry_path
  let mut bundle_cwd = spec.project_dir
  if spec.entry_wrapper is Some(wrap_src) &&
    !wrap_src.trim().is_empty() &&
    wrap_src != spec.entry_path &&
    (@CoreFfi.fs_is_file(wrap_src) catch { _ => false }) {
    let sdir = join_path(spec.out_dir, ".mx_workerd_stage")
    @CoreFfi.fs_remove_all(sdir) catch {
      _ => ()
    }
    @CoreFfi.fs_mkdir_all(sdir) catch {
      err => raise PackError("mkdir workerd stage '\{sdir}': \{err}")
    }
    let staged_wrap = join_path(sdir, "entry.mjs")
    let entry_base = match
      spec.entry_path.replace_all(old="\\", new="/").rev_find("/") {
      Some(idx) => spec.entry_path[idx + 1:].to_owned()
      None => spec.entry_path
    }
    let staged_mod = join_path(sdir, entry_base)
    @CoreFfi.fs_copy_file(wrap_src, staged_wrap, mode=420) catch {
      err => raise PackError("copy workerd wrapper '\{wrap_src}': \{err}")
    }
    @CoreFfi.fs_copy_file(spec.entry_path, staged_mod, mode=420) catch {
      err => raise PackError("copy workerd module '\{spec.entry_path}': \{err}")
    }
    stage_dir = Some(sdir)
    bundle_entry = staged_wrap
    bundle_cwd = sdir
  }
  defer (if stage_dir is Some(sdir) {
    @CoreFfi.fs_remove_all(sdir) catch {
      _ => ()
    }
  })
  let _ = run_js_pipeline(
    bundle_entry,
    bundle_cwd,
    worker_js,
    Some(map_path),
    "workerd",
    opts,
  )
  let extra_files : Array[String] = []
  if opts.sourcemap && (@CoreFfi.fs_is_file(map_path) catch { _ => false }) {
    extra_files.push(map_path)
  }
  let compat_flags = if spec.workerd_nodejs_compat {
    "compatibility_flags = [\"nodejs_compat\"]\n"
  } else {
    ""
  }
  let compat_date = if spec.workerd_compat_date.trim().is_empty() {
    "2025-01-01"
  } else {
    spec.workerd_compat_date.trim().to_owned()
  }
  let wrangler_toml =
    $|name = "\{spec.slug}"
    $|main = "worker.mjs"
    $|compatibility_date = "\{compat_date}"
    $|\{compat_flags}
  let wrangler_path = join_path(spec.out_dir, "wrangler.toml")
  @CoreFfi.fs_write_text(wrangler_path, wrangler_toml, mode=420) catch {
    err => raise PackError("write wrangler.toml: \{err}")
  }
  extra_files.push(wrangler_path)
  copy_runtime_assets(spec.out_dir, spec.assets, extra_files)

  let fmt = spec.format.trim().to_owned().to_lower()
  if fmt == "zip" {
    let zip_path = "\{spec.out_dir}/\{spec.slug}-workerd.zip"
    let _ = zip_directory_to(spec.out_dir, zip_path)
    let sha = @CoreFfi.sha256_file(zip_path) catch {
      err => raise PackError("sha256 '\{zip_path}': \{err}")
    }
    return { artifact_path: zip_path, format: "zip", sha256: sha, extra_files, }
  }
  let sha = @CoreFfi.sha256_file(worker_js) catch {
    err => raise PackError("sha256 '\{worker_js}': \{err}")
  }
  { artifact_path: worker_js, format: "worker", sha256: sha, extra_files, }
}

///|
/// Packs a Node.js ESM or CJS bundle + `package.json`.
pub fn pack_node(spec : JsRuntimePackSpec) -> PackOutput raise PackError {
  if spec.out_dir.is_empty() {
    raise PackError("node out_dir must not be empty")
  }
  @CoreFfi.fs_mkdir_all(spec.out_dir) catch {
    err => raise PackError("mkdir '\{spec.out_dir}': \{err}")
  }
  let fmt = spec.format.trim().to_owned().to_lower()
  let effective_fmt = if fmt == "cjs" || spec.js_opts.format == "cjs" {
    "cjs"
  } else {
    "esm"
  }
  let ext = if effective_fmt == "cjs" { "cjs" } else { "mjs" }
  let out_js = join_path(spec.out_dir, "\{spec.slug}.\{ext}")
  let map_path = "\{out_js}.map"
  let opts = { ..spec.js_opts, format: effective_fmt, }
  let (_, emitted_chunks) = run_js_pipeline_full(
    spec.entry_path,
    spec.project_dir,
    out_js,
    Some(map_path),
    "node",
    opts,
  )
  let extra_files : Array[String] = []
  if opts.sourcemap && (@CoreFfi.fs_is_file(map_path) catch { _ => false }) {
    extra_files.push(map_path)
  }
  for ch in emitted_chunks {
    if ch.output_path is Some(cp) {
      extra_files.push(cp)
    }
  }
  let pkg_type = if effective_fmt == "cjs" { "commonjs" } else { "module" }
  let pkg_json = Json::object({
    "name": Json::string(spec.slug),
    "private": Json::boolean(true),
    "type": Json::string(pkg_type),
    "main": Json::string("\{spec.slug}.\{ext}"),
  })
  let pkg_path = join_path(spec.out_dir, "package.json")
  @CoreFfi.fs_write_text(
    pkg_path,
    pkg_json.stringify(indent=2) + "\n",
    mode=420,
  ) catch {
    err => raise PackError("write package.json: \{err}")
  }
  extra_files.push(pkg_path)
  copy_runtime_assets(spec.out_dir, spec.assets, extra_files)
  let sha = @CoreFfi.sha256_file(out_js) catch {
    err => raise PackError("sha256 '\{out_js}': \{err}")
  }
  { artifact_path: out_js, format: effective_fmt, sha256: sha, extra_files, }
}

///|
/// Compiles a staged JS module to Bun AOT JSC bytecode (`<stem>.js` + `<stem>.js.jsc`)
/// using `bun build --target=bun --bytecode --format=cjs`, preserving sibling lazy chunks
/// and user externals.
fn compile_bun_bytecode(
  bun_bin : String,
  input_path : String,
  out_dir : String,
  externals : Array[String],
  release : Bool,
) -> @CoreFfi.ExecOutput raise PackError {
  let args : Array[String] = [
    "build", "--target=bun", "--bytecode", "--format=cjs",
  ]
  if release {
    args.push("--minify")
  }
  for ext in externals {
    args.push("--external=" + ext)
  }
  args.push(input_path)
  args.push("--outdir")
  args.push(out_dir)
  @CoreFfi.exec(bun_bin, args) catch {
    err => raise PackError("exec bun '\{bun_bin}': \{err}")
  }
}

///|
/// Packs a Bun target: Oxc + Rolldown optimized bundle, compiled by default to
/// Bun AOT JSC bytecode (`<slug>.js` + `<slug>.js.jsc`, plus lazy chunk `.js.jsc`
/// files and `chunks.manifest.json` when split). Falls back to ESM `.mjs` when
/// `-f esm` / `bun_bytecode = false` or `bun` is unavailable.
pub fn pack_bun(spec : JsRuntimePackSpec) -> PackOutput raise PackError {
  if spec.out_dir.is_empty() {
    raise PackError("bun out_dir must not be empty")
  }
  @CoreFfi.fs_mkdir_all(spec.out_dir) catch {
    err => raise PackError("mkdir '\{spec.out_dir}': \{err}")
  }
  let fmt = spec.format.trim().to_owned().to_lower()
  let force_bc = fmt == "bytecode" || fmt == "jsc"
  let want_bc = force_bc || (fmt != "esm" && fmt != "js" && spec.bun_bytecode)
  let opts = {
    ..spec.js_opts,
    format: if spec.js_opts.format.is_empty() {
      "esm"
    } else {
      spec.js_opts.format
    },
  }
  let extra_files : Array[String] = []

  if want_bc {
    match discover_bun_bin(explicit=spec.bun_bin) {
      Some(bun_bin) => {
        let stage_dir = join_path(spec.out_dir, ".mx-bun-stage")
        @CoreFfi.fs_remove_all(stage_dir) catch {
          _ => ()
        }
        @CoreFfi.fs_mkdir_all(stage_dir) catch {
          err => raise PackError("mkdir '\{stage_dir}': \{err}")
        }
        defer (@CoreFfi.fs_remove_all(stage_dir) catch { _ => () })
        let staged_entry = join_path(stage_dir, "\{spec.slug}.mjs")
        let staged_map = "\{staged_entry}.map"
        let (_, emitted_chunks) = run_js_pipeline_full(
          spec.entry_path,
          spec.project_dir,
          staged_entry,
          Some(staged_map),
          "bun",
          opts,
        )
        let entry_exts : Array[String] = []
        for ext in opts.external {
          entry_exts.push(ext)
        }
        for ch in emitted_chunks {
          entry_exts.push("./" + ch.file_name)
        }
        let entry_res = compile_bun_bytecode(
          bun_bin,
          staged_entry,
          spec.out_dir,
          entry_exts,
          spec.js_opts.release,
        )
        if entry_res.exit_code == 0 {
          let out_cjs = join_path(spec.out_dir, "\{spec.slug}.js")
          let out_jsc = "\{out_cjs}.jsc"
          if (@CoreFfi.fs_is_file(out_jsc) catch { _ => false }) {
            extra_files.push(out_jsc)
          }
          if !emitted_chunks.is_empty() {
            let manifest_chunks : Array[Json] = []
            for ch in emitted_chunks {
              if ch.output_path is Some(chunk_stage_path) {
                let chunk_exts : Array[String] = []
                for ext in opts.external {
                  chunk_exts.push(ext)
                }
                for other in emitted_chunks {
                  if other.file_name != ch.file_name {
                    chunk_exts.push("./" + other.file_name)
                  }
                }
                let c_res = compile_bun_bytecode(
                  bun_bin,
                  chunk_stage_path,
                  spec.out_dir,
                  chunk_exts,
                  spec.js_opts.release,
                )
                if c_res.exit_code != 0 {
                  raise PackError(
                    "bun build --bytecode chunk '\{ch.file_name}' failed (exit \{c_res.exit_code}): \{c_res.stderr.trim()}",
                  )
                }
                let chunk_out_js = join_path(spec.out_dir, ch.file_name)
                let chunk_out_jsc = "\{chunk_out_js}.jsc"
                extra_files.push(chunk_out_js)
                if (@CoreFfi.fs_is_file(chunk_out_jsc) catch { _ => false }) {
                  extra_files.push(chunk_out_jsc)
                }
                let c_sha = @CoreFfi.sha256_file(chunk_out_js) catch {
                  err => raise PackError("sha256 '\{chunk_out_js}': \{err}")
                }
                let c_bytes = (@CoreFfi.fs_read_bytes(chunk_out_js) catch {
                  _ => b""
                }).length()
                let bc_bytes = (@CoreFfi.fs_read_bytes(chunk_out_jsc) catch {
                  _ => b""
                }).length()
                manifest_chunks.push(
                  Json::object({
                    "file": Json::string(ch.file_name),
                    "bytecode": Json::string("\{ch.file_name}.jsc"),
                    "is_lazy": Json::boolean(ch.is_lazy),
                    "sha256": Json::string(c_sha),
                    "bytes": Json::number(c_bytes.to_double()),
                    "bytecode_bytes": Json::number(bc_bytes.to_double()),
                  }),
                )
              }
            }
            let entry_sha = @CoreFfi.sha256_file(out_cjs) catch {
              err => raise PackError("sha256 '\{out_cjs}': \{err}")
            }
            let manifest_json = Json::object({
              "version": Json::number(1.0),
              "format": Json::string("bun-bytecode"),
              "entry": Json::string("\{spec.slug}.js"),
              "entry_bytecode": Json::string("\{spec.slug}.js.jsc"),
              "entry_sha256": Json::string(entry_sha),
              "chunks": Json::array(manifest_chunks),
            })
            let manifest_path = join_path(spec.out_dir, "chunks.manifest.json")
            @CoreFfi.fs_write_text(
              manifest_path,
              manifest_json.stringify(indent=2) + "\n",
              mode=420,
            ) catch {
              err => raise PackError("write chunks.manifest.json: \{err}")
            }
            extra_files.push(manifest_path)
            copy_runtime_assets(spec.out_dir, spec.assets, extra_files)
            return {
              artifact_path: out_cjs,
              format: "bytecode",
              sha256: entry_sha,
              extra_files,
            }
          }
          copy_runtime_assets(spec.out_dir, spec.assets, extra_files)
          let sha = @CoreFfi.sha256_file(out_cjs) catch {
            err => raise PackError("sha256 '\{out_cjs}': \{err}")
          }
          return {
            artifact_path: out_cjs,
            format: "bytecode",
            sha256: sha,
            extra_files,
          }
        } else if force_bc {
          raise PackError(
            "bun build --bytecode failed (exit \{entry_res.exit_code}): \{entry_res.stderr.trim()}",
          )
        }
        // Automatic fallback to ESM (e.g. when user entry uses top-level `await`)
        let out_js = join_path(spec.out_dir, "\{spec.slug}.mjs")
        @CoreFfi.fs_copy_file(staged_entry, out_js) catch {
          err => raise PackError("copy fallback bun esm '\{out_js}': \{err}")
        }
        if opts.sourcemap &&
          (@CoreFfi.fs_is_file(staged_map) catch { _ => false }) {
          let dst_map = "\{out_js}.map"
          @CoreFfi.fs_copy_file(staged_map, dst_map) catch {
            err => raise PackError("copy bun map '\{dst_map}': \{err}")
          }
          extra_files.push(dst_map)
        }
        for ch in emitted_chunks {
          if ch.output_path is Some(cp) {
            let dst = join_path(spec.out_dir, ch.file_name)
            @CoreFfi.fs_copy_file(cp, dst) catch {
              err => raise PackError("copy bun chunk '\{dst}': \{err}")
            }
            extra_files.push(dst)
          }
        }
        copy_runtime_assets(spec.out_dir, spec.assets, extra_files)
        let sha = @CoreFfi.sha256_file(out_js) catch {
          err => raise PackError("sha256 '\{out_js}': \{err}")
        }
        return {
          artifact_path: out_js,
          format: "esm",
          sha256: sha,
          extra_files,
        }
      }
      None =>
        if force_bc {
          raise PackError(
            "bun not found (required for -f bytecode); set [js].bun_bin, MX_BUN, or add bun to PATH",
          )
        }
    }
  }

  let out_js = join_path(spec.out_dir, "\{spec.slug}.mjs")
  let map_path = "\{out_js}.map"
  let (_, emitted_chunks) = run_js_pipeline_full(
    spec.entry_path,
    spec.project_dir,
    out_js,
    Some(map_path),
    "bun",
    opts,
  )
  if opts.sourcemap && (@CoreFfi.fs_is_file(map_path) catch { _ => false }) {
    extra_files.push(map_path)
  }
  for ch in emitted_chunks {
    if ch.output_path is Some(cp) {
      extra_files.push(cp)
    }
  }
  copy_runtime_assets(spec.out_dir, spec.assets, extra_files)
  let sha = @CoreFfi.sha256_file(out_js) catch {
    err => raise PackError("sha256 '\{out_js}': \{err}")
  }
  { artifact_path: out_js, format: "esm", sha256: sha, extra_files, }
}

///|
/// Packs a Hermes target: Oxc MBT-JS optimized + ESM-lowered IIFE `.jsbundle`,
/// plus optional `hermesc -O -emit-binary` `.hbc` bytecode compilation.
pub fn pack_hermes(spec : JsRuntimePackSpec) -> PackOutput raise PackError {
  if spec.out_dir.is_empty() {
    raise PackError("hermes out_dir must not be empty")
  }
  @CoreFfi.fs_mkdir_all(spec.out_dir) catch {
    err => raise PackError("mkdir '\{spec.out_dir}': \{err}")
  }
  let jsbundle_path = join_path(spec.out_dir, "\{spec.slug}.jsbundle")
  let map_path = "\{jsbundle_path}.map"
  let opts = { ..spec.js_opts, format: "script", }
  let (_, emitted_chunks) = run_js_pipeline_full(
    spec.entry_path,
    spec.project_dir,
    jsbundle_path,
    Some(map_path),
    "hermes",
    opts,
  )
  let extra_files : Array[String] = []
  if opts.sourcemap && (@CoreFfi.fs_is_file(map_path) catch { _ => false }) {
    extra_files.push(map_path)
  }
  copy_runtime_assets(spec.out_dir, spec.assets, extra_files)

  let fmt = spec.format.trim().to_owned().to_lower()
  let want_hbc = fmt == "hbc" || (fmt != "jsbundle" && spec.hermes_bytecode)
  if want_hbc {
    match discover_hermesc(explicit=spec.hermesc_bin) {
      Some(hermesc) => {
        let hbc_path = join_path(spec.out_dir, "\{spec.slug}.hbc")
        let args : Array[String] = if spec.js_opts.release {
          ["-O", "-emit-binary", "-out", hbc_path, jsbundle_path]
        } else {
          ["-emit-binary", "-out", hbc_path, jsbundle_path]
        }
        let exec_res = @CoreFfi.exec(hermesc, args) catch {
          err => raise PackError("exec hermesc '\{hermesc}': \{err}")
        }
        if exec_res.exit_code != 0 {
          raise PackError(
            "hermesc failed (exit \{exec_res.exit_code}): \{exec_res.stderr.trim()}",
          )
        }
        extra_files.push(jsbundle_path)
        let sha = @CoreFfi.sha256_file(hbc_path) catch {
          err => raise PackError("sha256 '\{hbc_path}': \{err}")
        }
        if !emitted_chunks.is_empty() {
          let manifest_chunks : Array[Json] = []
          for ch in emitted_chunks {
            if ch.output_path is Some(chunk_js_path) {
              extra_files.push(chunk_js_path)
              let chunk_hbc_name = if ch.file_name.has_suffix(".jsbundle") {
                ch.file_name[:ch.file_name.length() - 9].to_owned() + ".hbc"
              } else {
                ch.file_name + ".hbc"
              }
              let chunk_hbc_path = join_path(spec.out_dir, chunk_hbc_name)
              let c_args : Array[String] = if spec.js_opts.release {
                ["-O", "-emit-binary", "-out", chunk_hbc_path, chunk_js_path]
              } else {
                ["-emit-binary", "-out", chunk_hbc_path, chunk_js_path]
              }
              let c_res = @CoreFfi.exec(hermesc, c_args) catch {
                err =>
                  raise PackError(
                    "exec hermesc chunk '\{chunk_js_path}': \{err}",
                  )
              }
              if c_res.exit_code != 0 {
                raise PackError(
                  "hermesc chunk '\{ch.file_name}' failed (exit \{c_res.exit_code}): \{c_res.stderr.trim()}",
                )
              }
              extra_files.push(chunk_hbc_path)
              let c_sha = @CoreFfi.sha256_file(chunk_hbc_path) catch {
                err => raise PackError("sha256 '\{chunk_hbc_path}': \{err}")
              }
              let c_bytes = (@CoreFfi.fs_read_bytes(chunk_hbc_path) catch {
                _ => b""
              }).length()
              manifest_chunks.push(
                Json::object({
                  "file": Json::string(chunk_hbc_name),
                  "is_lazy": Json::boolean(ch.is_lazy),
                  "sha256": Json::string(c_sha),
                  "bytes": Json::number(c_bytes.to_double()),
                }),
              )
            }
          }
          let manifest_json = Json::object({
            "version": Json::number(1.0),
            "format": Json::string("hbc"),
            "entry": Json::string("\{spec.slug}.hbc"),
            "entry_sha256": Json::string(sha),
            "chunks": Json::array(manifest_chunks),
          })
          let manifest_path = join_path(spec.out_dir, "chunks.manifest.json")
          @CoreFfi.fs_write_text(
            manifest_path,
            manifest_json.stringify(indent=2) + "\n",
            mode=420,
          ) catch {
            err => raise PackError("write chunks.manifest.json: \{err}")
          }
          extra_files.push(manifest_path)
        }
        return {
          artifact_path: hbc_path,
          format: "hbc",
          sha256: sha,
          extra_files,
        }
      }
      None =>
        if fmt == "hbc" {
          raise PackError(
            "hermesc not found (required for -f hbc); set [js].hermesc, MX_HERMESC, or add hermesc to PATH",
          )
        }
    }
  }
  let sha = @CoreFfi.sha256_file(jsbundle_path) catch {
    err => raise PackError("sha256 '\{jsbundle_path}': \{err}")
  }
  if !emitted_chunks.is_empty() {
    let manifest_chunks : Array[Json] = []
    for ch in emitted_chunks {
      if ch.output_path is Some(chunk_js_path) {
        extra_files.push(chunk_js_path)
        let c_sha = @CoreFfi.sha256_file(chunk_js_path) catch {
          err => raise PackError("sha256 '\{chunk_js_path}': \{err}")
        }
        manifest_chunks.push(
          Json::object({
            "file": Json::string(ch.file_name),
            "is_lazy": Json::boolean(ch.is_lazy),
            "sha256": Json::string(c_sha),
            "bytes": Json::number(ch.bytes.to_double()),
          }),
        )
      }
    }
    let manifest_json = Json::object({
      "version": Json::number(1.0),
      "format": Json::string("jsbundle"),
      "entry": Json::string("\{spec.slug}.jsbundle"),
      "entry_sha256": Json::string(sha),
      "chunks": Json::array(manifest_chunks),
    })
    let manifest_path = join_path(spec.out_dir, "chunks.manifest.json")
    @CoreFfi.fs_write_text(
      manifest_path,
      manifest_json.stringify(indent=2) + "\n",
      mode=420,
    ) catch {
      err => raise PackError("write chunks.manifest.json: \{err}")
    }
    extra_files.push(manifest_path)
  }
  {
    artifact_path: jsbundle_path,
    format: "jsbundle",
    sha256: sha,
    extra_files,
  }
}

///|
/// Packs a `tsn` ahead-of-time native target (best suited for direct `.ts` entries).
pub fn pack_tsn(spec : JsRuntimePackSpec) -> PackOutput raise PackError {
  if spec.out_dir.is_empty() {
    raise PackError("tsn out_dir must not be empty")
  }
  @CoreFfi.fs_mkdir_all(spec.out_dir) catch {
    err => raise PackError("mkdir '\{spec.out_dir}': \{err}")
  }
  guard discover_tsn_bin() is Some(tsn_bin) else {
    raise PackError("tsn compiler not found; set MX_TSN or install tsn on PATH")
  }
  let out_bin = join_path(spec.out_dir, spec.slug)
  let args : Array[String] = ["build"]
  if spec.js_opts.release {
    args.push("--release")
    args.push("--strip")
  }
  args.push(spec.entry_path)
  args.push("-o")
  args.push(out_bin)
  let exec_res = @CoreFfi.exec(tsn_bin, args, cwd=spec.project_dir) catch {
    err => raise PackError("exec tsn '\{tsn_bin}': \{err}")
  }
  if exec_res.exit_code != 0 {
    let detail = (exec_res.stderr + "\n" + exec_res.stdout).trim().to_owned()
    raise PackError("tsn build failed (exit \{exec_res.exit_code}): \{detail}")
  }
  let extra_files : Array[String] = []
  copy_runtime_assets(spec.out_dir, spec.assets, extra_files)
  let sha = @CoreFfi.sha256_file(out_bin) catch {
    err => raise PackError("sha256 '\{out_bin}': \{err}")
  }
  { artifact_path: out_bin, format: "bin", sha256: sha, extra_files, }
}
