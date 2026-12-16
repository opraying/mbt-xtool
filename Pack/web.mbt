///|
#derive(Debug)
pub(all) struct WebPackSpec {
  app_name : String
  slug : String
  js_path : String
  project_dir : String
  wasm_path : String?
  out_dir : String
  title : String
  short_name : String
  theme_color : String
  background_color : String
  icon_png : String?
  assets : Array[(String, String)]
  html_template : String?
  css_files : Array[String]
  css_minify : Bool?
  css_targets : Array[String]
  coop_coep : Bool
  format : String
  js_opts : JsBuildOptions
}

///|
pub fn WebPackSpec::new(
  app_name~ : String,
  js_path~ : String,
  out_dir~ : String,
  project_dir~ : String = ".",
  slug~ : String = "",
  wasm_path~ : String? = None,
  title~ : String = "",
  short_name~ : String = "",
  theme_color~ : String = "#111827",
  background_color~ : String = "#ffffff",
  icon_png~ : String? = None,
  assets~ : Array[(String, String)] = [],
  html_template~ : String? = None,
  css_files~ : Array[String] = [],
  css_minify~ : Bool? = None,
  css_targets~ : Array[String] = [],
  coop_coep~ : Bool = false,
  format~ : String = "dir",
  js_opts~ : JsBuildOptions = JsBuildOptions::default(),
) -> WebPackSpec {
  let resolved_slug = if slug.is_empty() {
    sanitize_slug(app_name)
  } else {
    sanitize_slug(slug)
  }
  let resolved_title = if title.is_empty() { app_name } else { title }
  let resolved_short = if short_name.is_empty() { app_name } else { short_name }
  {
    app_name,
    slug: resolved_slug,
    js_path,
    project_dir,
    wasm_path,
    out_dir,
    title: resolved_title,
    short_name: resolved_short,
    theme_color,
    background_color,
    icon_png,
    assets,
    html_template,
    css_files,
    css_minify,
    css_targets,
    coop_coep,
    format,
    js_opts,
  }
}

///|
fn html_dirname(path : String) -> String {
  let norm = path.replace_all(old="\\", new="/")
  match norm.rev_find("/") {
    Some(idx) if idx > 0 => norm[:idx].to_owned()
    Some(_) => "/"
    None => "."
  }
}

///|
fn is_remote_url(u : String) -> Bool {
  let l = u.trim().to_owned().to_lower()
  l.has_prefix("http://") ||
  l.has_prefix("https://") ||
  l.has_prefix("//") ||
  l.has_prefix("data:")
}

///|
fn resolve_rel_from(base_dir : String, rel : String) -> String {
  let clean = rel.trim().to_owned().replace_all(old="\\", new="/")
  if clean.has_prefix("/") {
    return clean
  }
  let parts : Array[String] = []
  let base_norm = base_dir.replace_all(old="\\", new="/")
  let is_abs = base_norm.has_prefix("/")
  for seg in base_norm.split("/") {
    let s = seg.to_owned()
    if !s.is_empty() && s != "." {
      parts.push(s)
    }
  }
  for seg in clean.split("/") {
    let s = seg.to_owned()
    if s.is_empty() || s == "." {
      continue
    }
    if s == ".." {
      if !parts.is_empty() {
        let _ = parts.pop()
      }
    } else {
      parts.push(s)
    }
  }
  let joined = parts.join("/")
  if is_abs {
    "/\{joined}"
  } else {
    joined
  }
}

///|
fn rename_or_move_file(src : String, dst : String) -> Unit raise PackError {
  @CoreFfi.fs_rename(src, dst) catch {
    _ => {
      @CoreFfi.fs_copy_file(src, dst, mode=420) catch {
        err => raise PackError("copy '\{src}' -> '\{dst}': \{err}")
      }
      @CoreFfi.fs_remove_all(src) catch {
        _ => ()
      }
    }
  }
}

///|
/// Bundles (`@import`), lowers browser targets, and minifies a CSS file into
/// `<out_dir>/<slug>.<tag>.<hash8>.css` via embedded Lightning CSS.
fn emit_processed_css_file(
  abs_css : String,
  out_dir : String,
  slug : String,
  tag : String,
  css_minify : Bool,
  css_targets : Array[String],
  sourcemap : Bool,
  extra_files : Array[String],
) -> String raise PackError {
  let staged_css = join_path(out_dir, ".\{slug}.\{tag}.staged.css")
  let staged_map = join_path(out_dir, ".\{slug}.\{tag}.staged.css.map")
  let req : Map[String, Json] = {
    "input_path": Json::string(abs_css),
    "output_path": Json::string(staged_css),
    "bundle": Json::boolean(true),
    "minify": Json::boolean(css_minify),
    "sourcemap": Json::boolean(sourcemap),
    "error_recovery": Json::boolean(true),
    "return_code": Json::boolean(false),
  }
  if sourcemap {
    req["sourcemap_path"] = Json::string(staged_map)
  }
  if !css_targets.is_empty() {
    req["targets"] = Json::array(css_targets.map(fn(t) { Json::string(t) }))
  }
  let _ = @CoreFfi.css_process(Json::object(req).stringify()) catch {
    err => raise PackError("process CSS '\{abs_css}': \{err}")
  }
  let css_sha = @CoreFfi.sha256_file(staged_css) catch {
    err => raise PackError("sha256 '\{staged_css}': \{err}")
  }
  let css_name = "\{slug}.\{tag}.\{css_sha[0:8].to_owned()}.css"
  let css_dst = join_path(out_dir, css_name)
  rename_or_move_file(staged_css, css_dst)
  extra_files.push(css_dst)
  if sourcemap && (@CoreFfi.fs_is_file(staged_map) catch { _ => false }) {
    let map_dst = "\{css_dst}.map"
    rename_or_move_file(staged_map, map_dst)
    extra_files.push(map_dst)
  }
  css_name
}

///|
/// Minifies inline `<style>...</style>` blocks in an HTML document when `css_minify` is true.
fn minify_inline_styles_in_html(
  html : String,
  css_targets : Array[String],
) -> String {
  let sb = StringBuilder()
  let mut pos = 0
  let lower_html = html.to_lower()
  while pos < html.length() {
    let rest_low = lower_html[pos:].to_owned()
    match rest_low.find("<style") {
      None => {
        sb.write_string(html[pos:].to_owned())
        break
      }
      Some(rel_open) => {
        let open_start = pos + rel_open
        sb.write_string(html[pos:open_start].to_owned())
        let from_open_low = lower_html[open_start:].to_owned()
        match from_open_low.find(">") {
          None => {
            sb.write_string(html[open_start:].to_owned())
            break
          }
          Some(rel_gt) => {
            let body_start = open_start + rel_gt + 1
            let after_open_low = lower_html[body_start:].to_owned()
            match after_open_low.find("</style>") {
              None => {
                sb.write_string(html[open_start:].to_owned())
                break
              }
              Some(rel_close) => {
                let body_end = body_start + rel_close
                let close_end = body_end + 8
                sb.write_string(html[open_start:body_start].to_owned())
                let raw_body = html[body_start:body_end].to_owned()
                let processed_body = if raw_body.trim().is_empty() {
                  raw_body
                } else {
                  let req : Map[String, Json] = {
                    "code": Json::string(raw_body),
                    "bundle": Json::boolean(false),
                    "minify": Json::boolean(true),
                    "error_recovery": Json::boolean(true),
                    "return_code": Json::boolean(true),
                  }
                  if !css_targets.is_empty() {
                    req["targets"] = Json::array(
                      css_targets.map(fn(t) { Json::string(t) }),
                    )
                  }
                  let res = @CoreFfi.css_process(Json::object(req).stringify()) catch {
                    _ => return html
                  }
                  res.code.unwrap_or(raw_body)
                }
                sb.write_string(processed_body)
                sb.write_string(html[body_end:close_end].to_owned())
                pos = close_end
              }
            }
          }
        }
      }
    }
  }
  sb.to_string()
}

///|
/// Rewrites a custom `index.html` template for `mx pack --target web`:
/// - Bundles, transforms, minifies, and content-hashes local relative `.css` `<link>`
///   targets from the template directory into `out_dir` via Lightning CSS.
/// - Minifies inline `<style>` blocks when `css_minify` is true.
/// - Replaces the local `<script ... src="...js"></script>` entry with the
///   bundled, content-hashed JS module `<script{script_type} src="./{hashed_js_name}"></script>`.
/// - Injects `manifest.webmanifest`, extra `[web].css`, `wasm_meta`, and icon links
///   before `</head>` when not already present.
fn render_html_from_template(
  template_path : String,
  out_dir : String,
  slug : String,
  hashed_js_name : String,
  script_type : String,
  wasm_meta : String,
  css_links : String,
  icon_links : String,
  css_minify : Bool,
  css_targets : Array[String],
  sourcemap : Bool,
  css_names : Array[Json],
  extra_files : Array[String],
) -> String raise PackError {
  let raw = @CoreFfi.fs_read_text(template_path) catch {
    err => raise PackError("read web html template '\{template_path}': \{err}")
  }
  let tpl_dir = html_dirname(template_path)
  let mut html = raw

  // 1. Bundle, transform & hash local relative stylesheets referenced via href="...css"
  let css_replacements : Array[(String, String)] = []
  let mut scan_pos = 0
  let mut css_idx = 0
  while scan_pos < html.length() {
    let rest = html[scan_pos:].to_owned()
    match rest.find("href=\"") {
      None => break
      Some(rel_start) => {
        let val_start = scan_pos + rel_start + 6
        let after = html[val_start:].to_owned()
        match after.find("\"") {
          None => break
          Some(rel_end) => {
            let href = after[:rel_end].to_owned()
            let lower_href = href.trim().to_owned().to_lower()
            if lower_href.has_suffix(".css") && !is_remote_url(href) {
              let abs_css = resolve_rel_from(tpl_dir, href)
              if (@CoreFfi.fs_is_file(abs_css) catch { _ => false }) {
                let hashed_css = emit_processed_css_file(
                  abs_css,
                  out_dir,
                  slug,
                  "tpl\{css_idx}",
                  css_minify,
                  css_targets,
                  sourcemap,
                  extra_files,
                )
                css_idx += 1
                css_names.push(Json::string(hashed_css))
                css_replacements.push(
                  ("href=\"\{href}\"", "href=\"./\{hashed_css}\""),
                )
              }
            }
            scan_pos = val_start + rel_end + 1
          }
        }
      }
    }
  }
  for pair in css_replacements {
    html = html.replace_all(old=pair.0, new=pair.1)
  }

  // 1b. Minify inline <style> blocks
  if css_minify {
    html = minify_inline_styles_in_html(html, css_targets)
  }

  // 2. Replace local <script ... src="...js"></script> with the hashed bundle tag
  let replacement_script = "<script\{script_type} src=\"./\{html_escape(hashed_js_name)}\"></script>"
  let mut replaced_script = false
  let mut s_pos = 0
  while s_pos < html.length() {
    let rest = html[s_pos:].to_owned()
    match rest.find("<script") {
      None => break
      Some(tag_off) => {
        let tag_start = s_pos + tag_off
        let from_tag = html[tag_start:].to_owned()
        match from_tag.find("</script>") {
          None => break
          Some(close_off) => {
            let tag_end = tag_start + close_off + 9
            let full_tag = html[tag_start:tag_end].to_owned()
            if full_tag.contains("src=\"") {
              match full_tag.find("src=\"") {
                Some(src_off) => {
                  let after_src = full_tag[src_off + 5:].to_owned()
                  match after_src.find("\"") {
                    Some(q_end) => {
                      let src_val = after_src[:q_end].to_owned()
                      let low_src = src_val.trim().to_owned().to_lower()
                      if (
                          low_src.has_suffix(".js") ||
                          low_src.has_suffix(".mjs")
                        ) &&
                        !is_remote_url(src_val) {
                        html = html[:tag_start].to_owned() +
                          replacement_script +
                          html[tag_end:].to_owned()
                        replaced_script = true
                        break
                      }
                    }
                    None => ()
                  }
                }
                None => ()
              }
            }
            s_pos = tag_end
          }
        }
      }
    }
  }
  if !replaced_script {
    match html.find("</body>") {
      Some(idx) =>
        html = html[:idx].to_owned() +
          "  \{replacement_script}\n" +
          html[idx:].to_owned()
      None => html = html + "\n\{replacement_script}\n"
    }
  }

  // 3. Inject manifest / wasm / extra css / icons before </head> if missing
  let mut head_inject = ""
  if !wasm_meta.is_empty() && !html.contains("name=\"xtool-wasm\"") {
    head_inject = head_inject + wasm_meta
  }
  if !css_links.is_empty() {
    head_inject = head_inject + css_links
  }
  if !icon_links.is_empty() && !html.contains("rel=\"icon\"") {
    head_inject = head_inject + icon_links
  }
  if !html.contains("rel=\"manifest\"") {
    head_inject = head_inject +
      "  <link rel=\"manifest\" href=\"./manifest.webmanifest\" />\n"
  }
  if !head_inject.is_empty() {
    match html.find("</head>") {
      Some(idx) =>
        html = html[:idx].to_owned() + head_inject + html[idx:].to_owned()
      None => ()
    }
  }
  html
}

///|
pub fn pack_web(spec : WebPackSpec) -> PackOutput raise PackError {
  if spec.out_dir.is_empty() {
    raise PackError("web out_dir must not be empty")
  }
  let js_exists = @CoreFfi.fs_is_file(spec.js_path) catch {
    err => raise PackError("check js_path '\{spec.js_path}': \{err}")
  }
  if !js_exists {
    raise PackError("web js_path not found: '\{spec.js_path}'")
  }
  let slug = if spec.slug.is_empty() {
    sanitize_slug(spec.app_name)
  } else {
    sanitize_slug(spec.slug)
  }
  @CoreFfi.fs_mkdir_all(spec.out_dir) catch {
    err => raise PackError("mkdir '\{spec.out_dir}': \{err}")
  }

  // Run embedded Rolldown + Oxc MoonBit-JS pipeline into a temporary staged JS file,
  // then content-hash it into `<slug>.<hash8>.js`.
  let staged_js = join_path(spec.out_dir, ".\{slug}.staged.js")
  let staged_map = join_path(spec.out_dir, ".\{slug}.staged.js.map")
  let web_opts = {
    ..spec.js_opts,
    format: if spec.js_opts.format.is_empty() {
      "esm"
    } else {
      spec.js_opts.format
    },
  }
  let effective_css_minify = spec.css_minify.unwrap_or(
    match web_opts.minify {
      Some(m) => m
      None => web_opts.release
    },
  )
  let (_, emitted_chunks, bundled_css) = run_js_pipeline_web(
    spec.js_path,
    spec.project_dir,
    staged_js,
    Some(staged_map),
    "web",
    web_opts,
    css_minify=Some(effective_css_minify),
    css_targets=spec.css_targets,
  )

  let js_sha = @CoreFfi.sha256_file(staged_js) catch {
    err => raise PackError("sha256 '\{staged_js}': \{err}")
  }
  let hash8 = js_sha[0:8].to_owned()
  let hashed_js_name = "\{slug}.\{hash8}.js"
  let hashed_js_path = join_path(spec.out_dir, hashed_js_name)
  @CoreFfi.fs_rename(staged_js, hashed_js_path) catch {
    _ => {
      @CoreFfi.fs_copy_file(staged_js, hashed_js_path, mode=420) catch {
        err => raise PackError("copy JS bundle: \{err}")
      }
      @CoreFfi.fs_remove_all(staged_js) catch {
        _ => ()
      }
    }
  }

  let extra_files : Array[String] = [hashed_js_path]
  let mut preload_links = ""
  let preload_chunk_names : Array[Json] = []
  let lazy_chunk_names : Array[Json] = []
  let manifest_chunks : Array[Json] = []
  for ch in emitted_chunks {
    let ch_path = match ch.output_path {
      Some(p) if !p.is_empty() => p
      _ => join_path(spec.out_dir, ch.file_name)
    }
    extra_files.push(ch_path)
    let ch_sha = @CoreFfi.sha256_file(ch_path) catch { _ => "" }
    manifest_chunks.push(
      Json::object({
        "file": Json::string(ch.file_name),
        "is_lazy": Json::boolean(ch.is_lazy),
        "sha256": Json::string(ch_sha),
        "bytes": Json::number(ch.bytes.to_double()),
      }),
    )
    if ch.is_lazy {
      lazy_chunk_names.push(Json::string(ch.file_name))
    } else {
      preload_chunk_names.push(Json::string(ch.file_name))
      preload_links = preload_links +
        "  <link rel=\"modulepreload\" href=\"./\{html_escape(ch.file_name)}\" />\n"
    }
  }
  if web_opts.sourcemap &&
    (@CoreFfi.fs_is_file(staged_map) catch { _ => false }) {
    let hashed_map_path = "\{hashed_js_path}.map"
    @CoreFfi.fs_rename(staged_map, hashed_map_path) catch {
      _ => {
        @CoreFfi.fs_copy_file(staged_map, hashed_map_path, mode=420) catch {
          err => raise PackError("copy JS sourcemap: \{err}")
        }
        @CoreFfi.fs_remove_all(staged_map) catch {
          _ => ()
        }
      }
    }
    extra_files.push(hashed_map_path)
  }

  let mut css_links = preload_links
  let css_names : Array[Json] = []
  if bundled_css is Some(b_css) && !b_css.trim().is_empty() {
    let staged_bundle_css = join_path(
      spec.out_dir,
      ".\{slug}.bundle.staged.css",
    )
    @CoreFfi.fs_write_text(staged_bundle_css, b_css, mode=420) catch {
      err => raise PackError("write bundled CSS: \{err}")
    }
    let b_sha = @CoreFfi.sha256_file(staged_bundle_css) catch {
      err => raise PackError("sha256 '\{staged_bundle_css}': \{err}")
    }
    let bundle_css_name = "\{slug}.bundle.\{b_sha[0:8].to_owned()}.css"
    let bundle_css_dst = join_path(spec.out_dir, bundle_css_name)
    rename_or_move_file(staged_bundle_css, bundle_css_dst)
    extra_files.push(bundle_css_dst)
    css_names.push(Json::string(bundle_css_name))
    css_links = css_links +
      "  <link rel=\"stylesheet\" href=\"./\{html_escape(bundle_css_name)}\" />\n"
  }
  for idx, raw_css in spec.css_files {
    let css_src = raw_css.trim().to_owned()
    if css_src.is_empty() {
      continue
    }
    let abs_css = if css_src.has_prefix("/") ||
      (css_src.length() >= 2 && css_src[1] == ':') {
      css_src
    } else {
      join_path(spec.project_dir, css_src)
    }
    if !(@CoreFfi.fs_is_file(abs_css) catch { _ => false }) {
      raise PackError("web css file not found: '\{abs_css}'")
    }
    let css_name = emit_processed_css_file(
      abs_css,
      spec.out_dir,
      slug,
      idx.to_string(),
      effective_css_minify,
      spec.css_targets,
      web_opts.sourcemap,
      extra_files,
    )
    css_names.push(Json::string(css_name))
    css_links = css_links +
      "  <link rel=\"stylesheet\" href=\"./\{html_escape(css_name)}\" />\n"
  }

  let mut wasm_meta = ""
  if spec.wasm_path is Some(wp) && !wp.is_empty() {
    let w_exists = @CoreFfi.fs_is_file(wp) catch { _ => false }
    if !w_exists {
      raise PackError("web wasm_path not found: '\{wp}'")
    }
    let w_sha = @CoreFfi.sha256_file(wp) catch {
      err => raise PackError("sha256 '\{wp}': \{err}")
    }
    let w_hash8 = w_sha[0:8].to_owned()
    let wasm_name = "\{slug}.\{w_hash8}.wasm"
    let hashed_wasm_path = join_path(spec.out_dir, wasm_name)
    @CoreFfi.fs_copy_file(wp, hashed_wasm_path, mode=420) catch {
      err => raise PackError("copy wasm bundle: \{err}")
    }
    extra_files.push(hashed_wasm_path)
    wasm_meta = "  <meta name=\"xtool-wasm\" content=\"./\{html_escape(wasm_name)}\" />\n"
  }

  for pair in spec.assets {
    let (src, raw_rel) = pair
    let rel = validate_rel_path(raw_rel)
    let dst = join_path(spec.out_dir, rel)
    let copied = copy_tree(src, dst)
    for p in copied {
      extra_files.push(p)
    }
  }

  let has_icons = if spec.icon_png is Some(png) && !png.is_empty() {
    let icon_files = generate_icons(
      IconGenerateSpec::new(src_png=png, web_dir=Some(spec.out_dir)),
    )
    for f in icon_files {
      extra_files.push(f)
    }
    true
  } else {
    false
  }

  let manifest_icons : Array[Json] = if has_icons {
    [
      Json::object({
        "src": Json::string("./icon-192.png"),
        "sizes": Json::string("192x192"),
        "type": Json::string("image/png"),
      }),
      Json::object({
        "src": Json::string("./icon-512.png"),
        "sizes": Json::string("512x512"),
        "type": Json::string("image/png"),
      }),
    ]
  } else {
    []
  }

  let manifest_obj = Json::object({
    "name": Json::string(spec.app_name),
    "short_name": Json::string(spec.short_name),
    "start_url": Json::string("./index.html"),
    "display": Json::string("standalone"),
    "theme_color": Json::string(spec.theme_color),
    "background_color": Json::string(spec.background_color),
    "icons": Json::array(manifest_icons),
  })
  let manifest_path = join_path(spec.out_dir, "manifest.webmanifest")
  @CoreFfi.fs_write_text(
    manifest_path,
    manifest_obj.stringify(indent=2) + "\n",
    mode=420,
  ) catch {
    err => raise PackError("write manifest.webmanifest: \{err}")
  }
  extra_files.push(manifest_path)

  if spec.coop_coep {
    let headers_path = join_path(spec.out_dir, "_headers")
    let headers_txt =
      #|/*
      #|  Cross-Origin-Opener-Policy: same-origin
      #|  Cross-Origin-Embedder-Policy: require-corp
      #|
    @CoreFfi.fs_write_text(headers_path, headers_txt, mode=420) catch {
      err => raise PackError("write _headers: \{err}")
    }
    extra_files.push(headers_path)
  }

  let title = html_escape(
    if spec.title.is_empty() {
      spec.app_name
    } else {
      spec.title
    },
  )
  let icon_links = if has_icons {
    "  <link rel=\"icon\" href=\"./favicon.ico\" sizes=\"any\" />\n  <link rel=\"apple-touch-icon\" href=\"./apple-touch-icon.png\" />\n"
  } else {
    ""
  }
  let script_type = if web_opts.format == "iife" || web_opts.format == "script" {
    ""
  } else {
    " type=\"module\""
  }
  let index_html = match spec.html_template {
    Some(tpl) if !tpl.trim().is_empty() =>
      render_html_from_template(
        tpl,
        spec.out_dir,
        slug,
        hashed_js_name,
        script_type,
        wasm_meta,
        css_links,
        icon_links,
        effective_css_minify,
        spec.css_targets,
        web_opts.sourcemap,
        css_names,
        extra_files,
      )
    _ =>
      (
        $|<!doctype html>
        $|<html lang="en">
        $|<head>
        $|  <meta charset="utf-8" />
        $|  <meta name="viewport" content="width=device-width, initial-scale=1" />
        $|  <meta name="theme-color" content="\{html_escape(spec.theme_color)}" />
        $|  <title>\{title}</title>
        $|\{wasm_meta}\{css_links}\{icon_links}  <link rel="manifest" href="./manifest.webmanifest" />
        $|</head>
        $|<body>
        $|  <div id="app"></div>
        $|  <script\{script_type} src="./\{html_escape(hashed_js_name)}"></script>
        $|</body>
        $|</html>
        $|
      )
  }
  let index_path = join_path(spec.out_dir, "index.html")
  @CoreFfi.fs_write_text(index_path, index_html, mode=420) catch {
    err => raise PackError("write index.html: \{err}")
  }

  // Emit `web.manifest.json` after template CSS processing so `css` covers all stylesheets.
  let web_manifest = Json::object({
    "version": Json::number(1.0),
    "format": Json::string(web_opts.format),
    "entry": Json::string(hashed_js_name),
    "entry_sha256": Json::string(js_sha),
    "preload_chunks": Json::array(preload_chunk_names),
    "lazy_chunks": Json::array(lazy_chunk_names),
    "css": Json::array(css_names),
    "chunks": Json::array(manifest_chunks),
  })
  let web_manifest_path = join_path(spec.out_dir, "web.manifest.json")
  @CoreFfi.fs_write_text(
    web_manifest_path,
    web_manifest.stringify(indent=2) + "\n",
    mode=420,
  ) catch {
    err => raise PackError("write web.manifest.json: \{err}")
  }
  extra_files.push(web_manifest_path)

  let fmt = spec.format.trim().to_owned().to_lower()
  if fmt == "zip" {
    let zip_path = "\{spec.out_dir}/\{slug}-web.zip"
    let _ = zip_directory_to(spec.out_dir, zip_path)
    let zip_sha = @CoreFfi.sha256_file(zip_path) catch {
      err => raise PackError("sha256 '\{zip_path}': \{err}")
    }
    return {
      artifact_path: zip_path,
      format: "zip",
      sha256: zip_sha,
      extra_files,
    }
  }

  { artifact_path: index_path, format: "web", sha256: js_sha, extra_files, }
}
