///|
#derive(Debug)
pub(all) struct WebPackSpec {
  app_name : String
  slug : String
  js_path : String
  wasm_path : String?
  out_dir : String
  title : String
  short_name : String
  theme_color : String
  background_color : String
  icon_png : String?
  assets : Array[(String, String)]
}

///|
pub fn WebPackSpec::new(
  app_name~ : String,
  js_path~ : String,
  out_dir~ : String,
  slug~ : String = "",
  wasm_path~ : String? = None,
  title~ : String = "",
  short_name~ : String = "",
  theme_color~ : String = "#111827",
  background_color~ : String = "#ffffff",
  icon_png~ : String? = None,
  assets~ : Array[(String, String)] = [],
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
    wasm_path,
    out_dir,
    title: resolved_title,
    short_name: resolved_short,
    theme_color,
    background_color,
    icon_png,
    assets,
  }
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

  let js_sha = @CoreFfi.sha256_file(spec.js_path) catch {
    err => raise PackError("sha256 '\{spec.js_path}': \{err}")
  }
  let hash8 = js_sha[0:8].to_owned()
  let hashed_js_name = "\{slug}.\{hash8}.js"
  let hashed_js_path = join_path(spec.out_dir, hashed_js_name)
  @CoreFfi.fs_copy_file(spec.js_path, hashed_js_path, mode=420) catch {
    err => raise PackError("copy JS bundle: \{err}")
  }

  let extra_files : Array[String] = [hashed_js_path]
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
  let index_html =
    $|<!doctype html>
    $|<html lang="en">
    $|<head>
    $|  <meta charset="utf-8" />
    $|  <meta name="viewport" content="width=device-width, initial-scale=1" />
    $|  <meta name="theme-color" content="\{html_escape(spec.theme_color)}" />
    $|  <title>\{title}</title>
    $|\{wasm_meta}\{icon_links}  <link rel="manifest" href="./manifest.webmanifest" />
    $|</head>
    $|<body>
    $|  <div id="app"></div>
    $|  <script type="module" src="./\{html_escape(hashed_js_name)}"></script>
    $|</body>
    $|</html>
    $|
  let index_path = join_path(spec.out_dir, "index.html")
  @CoreFfi.fs_write_text(index_path, index_html, mode=420) catch {
    err => raise PackError("write index.html: \{err}")
  }

  { artifact_path: index_path, format: "web", sha256: js_sha, extra_files, }
}
