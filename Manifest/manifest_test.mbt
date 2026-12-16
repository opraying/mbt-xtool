///|
test "toml parser handles comments, escapes, multiline arrays, inline tables, and [[array_of_tables]]" {
  let src =
    #|# Global comment
    #|title = "Hello \"World\"\nLine2"
    #|raw = 'C:\no\escapes'
    #|num = 1_024
    #|flag = true
    #|tags = [
    #|  "alpha", # inline comment
    #|  'beta',
    #|]
    #|meta = { author = "mbt", version = 2 }
    #|
    #|[nested.sub]
    #|enabled = false
    #|
    #|[[items]]
    #|name = "first"
    #|
    #|[[items]]
    #|name = "second"
    #|
  let root = @Manifest.parse_toml(src)
  assert_eq(root.get("title"), Some(TStr("Hello \"World\"\nLine2")))
  assert_eq(root.get("raw"), Some(TStr("C:\\no\\escapes")))
  assert_eq(root.get("num"), Some(TInt(1024)))
  assert_eq(root.get("flag"), Some(TBool(true)))
  assert_eq(root.get("tags"), Some(TArray([TStr("alpha"), TStr("beta")])))
  match root.get("meta") {
    Some(TTable(m)) => {
      assert_eq(m.get("author"), Some(TStr("mbt")))
      assert_eq(m.get("version"), Some(TInt(2)))
    }
    _ => fail("expected inline table")
  }
  match root.get("nested") {
    Some(TTable(n)) =>
      match n.get("sub") {
        Some(TTable(s)) => assert_eq(s.get("enabled"), Some(TBool(false)))
        _ => fail("expected nested.sub table")
      }
    _ => fail("expected nested table")
  }
  match root.get("items") {
    Some(TArray(arr)) => {
      assert_eq(arr.length(), 2)
      match (arr[0], arr[1]) {
        (TTable(a), TTable(b)) => {
          assert_eq(a.get("name"), Some(TStr("first")))
          assert_eq(b.get("name"), Some(TStr("second")))
        }
        _ => fail("expected table items")
      }
    }
    _ => fail("expected items array of tables")
  }
}

///|
test "parse full native mx.toml and resolve entry packages" {
  let toml =
    #|schema_version = 1
    #|
    #|[app]
    #|name = "Design Studio"
    #|slug = "design-studio"
    #|id = "com.opraying.designstudio"
    #|version = "1.2.3"
    #|build_number = 42
    #|publisher = "Opraying"
    #|copyright = "Copyright 2026 Opraying"
    #|icon = "assets/logo.png"
    #|assets = ["assets", "shaders"]
    #|
    #|[entry]
    #|model = "native"
    #|default = "apps/studio"
    #|macos = "apps/studio_mac"
    #|android = "apps/studio_android"
    #|
    #|[capabilities]
    #|allow = ["network.client", "camera", "fs.user_selected"]
    #|
    #|[capabilities.reasons]
    #|camera = "Scan design reference codes"
    #|
    #|[apple]
    #|team_id = "TEAM123456"
    #|signing = "development"
    #|prebuilt_assets_car = "assets/Assets.car"
    #|
    #|[apple.macos]
    #|min_os = "14.5"
    #|category = "public.app-category.graphics-design"
    #|formats = ["app", "dmg"]
    #|hardened_runtime = true
    #|notarize = true
    #|
    #|[apple.ios]
    #|min_os = "17.2"
    #|devices = ["iphone", "ipad"]
    #|orientations = ["portrait"]
    #|entitlements = { "get-task-allow" = true }
    #|
    #|[android]
    #|application_id = "com.opraying.designstudio.android"
    #|min_sdk = 28
    #|target_sdk = 35
    #|abis = ["arm64-v8a", "x86_64"]
    #|page_size_16kb = true
    #|formats = ["apk", "aab"]
    #|androidx_lockfile = "androidx.lock.json"
    #|jni_stubs = ["stubs/studio.stub"]
    #|
    #|[linux]
    #|min_glibc = "2.28"
    #|formats = ["deb", "tar.gz"]
    #|categories = ["Graphics", "Utility"]
    #|startup_wm_class = "design-studio"
    #|
    #|[windows]
    #|ui_backend = "winui3"
    #|arch = "x86_64"
    #|min_os = "10.0.22621"
    #|dpi_awareness = "per-monitor-v2"
    #|utf8_codepage = true
    #|formats = ["msix", "zip"]
    #|winappsdk = "1.8"
    #|winappsdk_mode = "framework"
    #|winappsdk_profile = "full"
    #|
    #|[web]
    #|formats = ["dir", "zip"]
    #|coop_coep = true
    #|
  let m = @Manifest.parse_manifest(toml)
  assert_eq(m.schema_version, 1)
  assert_eq(m.app.name, "Design Studio")
  assert_eq(m.app.slug, "design-studio")
  assert_eq(m.app.build_number, 42)
  assert_eq(m.app.assets, ["assets", "shaders"])
  assert_eq(m.entry.model, "native")
  assert_eq(@Manifest.resolve_entry_pkg(m, "macos"), Some("apps/studio_mac"))
  assert_eq(
    @Manifest.resolve_entry_pkg(m, "android"),
    Some("apps/studio_android"),
  )
  assert_eq(@Manifest.resolve_entry_pkg(m, "linux"), Some("apps/studio"))
  assert_eq(@Manifest.resolve_entry_pkg(m, "windows"), Some("apps/studio"))
  assert_eq(@Manifest.resolve_entry_pkg(m, "web"), Some("apps/studio"))
  assert_eq(m.apple.team_id, "TEAM123456")
  assert_eq(m.apple.macos.notarize, true)
  assert_eq(m.apple.ios.entitlements.get("get-task-allow"), Some(TBool(true)))
  assert_eq(m.android.page_size_16kb, true)
  assert_eq(m.android.jni_stubs, ["stubs/studio.stub"])
  assert_eq(m.linux.startup_wm_class, "design-studio")
  assert_eq(m.windows.ui_backend, "winui3")
  assert_eq(m.windows.winappsdk, "1.8")
  assert_eq(m.windows.winappsdk_mode, "framework")
  assert_eq(m.windows.winappsdk_profile, "full")
  assert_eq(m.web.coop_coep, true)

  let bad_mode = try {
    ignore(
      @Manifest.parse_manifest(
        "schema_version = 1\n[app]\nname=\"A\"\nid=\"a.b.c\"\n[windows]\nwinappsdk_mode=\"bogus\"\n",
      ),
    )
    false
  } catch {
    @Manifest.ManifestError(msg) => msg.contains("winappsdk_mode")
  }
  assert_true(bad_mode)

  let bad_profile = try {
    ignore(
      @Manifest.parse_manifest(
        "schema_version = 1\n[app]\nname=\"A\"\nid=\"a.b.c\"\n[windows]\nwinappsdk_profile=\"bogus\"\n",
      ),
    )
    false
  } catch {
    @Manifest.ManifestError(msg) => msg.contains("winappsdk_profile")
  }
  assert_true(bad_profile)
}

///|
test "parse holt-guest model manifest" {
  let toml =
    #|schema_version = 1
    #|
    #|[app]
    #|name = "Holt Guest App"
    #|slug = "holt-guest-app"
    #|id = "com.example.holtguest"
    #|
    #|[entry]
    #|model = "holt-guest"
    #|guest = "guest/dist/index.hbc"
    #|shell_prebuilt = "shells/macos-arm64/HoltShell.app"
    #|shell_package = "opraying/holt-shell"
    #|
  let m = @Manifest.parse_manifest(toml)
  assert_eq(m.entry.model, "holt-guest")
  assert_eq(m.entry.guest, Some("guest/dist/index.hbc"))
  assert_eq(m.entry.shell_prebuilt, Some("shells/macos-arm64/HoltShell.app"))
  assert_eq(m.entry.shell_package, Some("opraying/holt-shell"))
  assert_eq(
    @Manifest.resolve_entry_pkg(m, "holt-guest"),
    Some("guest/dist/index.hbc"),
  )
  assert_eq(@Manifest.resolve_entry_pkg(m, "linux"), None)
}

///|
test "strict unknown-key rejection includes Levenshtein suggestion" {
  let bad_app_key =
    #|schema_version = 1
    #|[app]
    #|name = "Demo"
    #|id = "com.demo"
    #|bulid_number = 2
    #|
  let res1 = try {
    let _ = @Manifest.parse_manifest(bad_app_key)
    ""
  } catch {
    ManifestError(msg) => msg
  }
  assert_true(res1.contains("bulid_number"))
  assert_true(res1.contains("did you mean 'build_number'?"))

  let bad_macos_key =
    #|schema_version = 1
    #|[app]
    #|name = "Demo"
    #|id = "com.demo"
    #|[apple.macos]
    #|hardend_runtime = false
    #|
  let res2 = try {
    let _ = @Manifest.parse_manifest(bad_macos_key)
    ""
  } catch {
    ManifestError(msg) => msg
  }
  assert_true(res2.contains("hardend_runtime"))
  assert_true(res2.contains("did you mean 'hardened_runtime'?"))

  let bad_top_key =
    #|schema_version = 1
    #|[app]
    #|name = "Demo"
    #|id = "com.demo"
    #|[capabilites]
    #|allow = []
    #|
  let res3 = try {
    let _ = @Manifest.parse_manifest(bad_top_key)
    ""
  } catch {
    ManifestError(msg) => msg
  }
  assert_true(res3.contains("capabilites"))
  assert_true(res3.contains("did you mean 'capabilities'?"))
}

///|
test "capability mapping covers all 11 caps across 5 targets and rejects unknown caps" {
  let all_caps = [
    "network.client", "fs.user_selected", "camera", "microphone", "recorder", "bluetooth",
    "location", "nfc", "notifications", "secrets", "clipboard",
  ]
  let reasons = {
    "camera": "Take profile photos",
    "location": "Show local weather",
  }
  let mapped = @Manifest.map_capabilities(all_caps, reasons)
  assert_eq(mapped.mbt_cap_names.length(), 11)
  // Apple plist & entitlements
  assert_eq(
    mapped.apple_plist_keys.get("NSCameraUsageDescription"),
    Some("Take profile photos"),
  )
  assert_eq(
    mapped.apple_plist_keys.get("NSLocationWhenInUseUsageDescription"),
    Some("Show local weather"),
  )
  assert_eq(
    mapped.apple_entitlements.get("com.apple.security.network.client"),
    Some(@Plist.PBool(true)),
  )
  assert_eq(
    mapped.apple_entitlements.get(
      "com.apple.security.files.user-selected.read-write",
    ),
    Some(@Plist.PBool(true)),
  )
  assert_eq(
    mapped.apple_entitlements.get("com.apple.security.device.camera"),
    Some(@Plist.PBool(true)),
  )
  assert_eq(
    mapped.apple_entitlements.get(
      "com.apple.developer.nfc.readersession.formats",
    ),
    Some(@Plist.PArray([@Plist.PString("NDEF"), @Plist.PString("TAG")])),
  )
  assert_true(
    mapped.android_optional_features.contains("android.hardware.camera"),
  )
  assert_true(
    mapped.android_permissions.contains("android.permission.FOREGROUND_SERVICE"),
  )
  // Android permissions
  assert_true(
    mapped.android_permissions.contains("android.permission.INTERNET"),
  )
  assert_true(mapped.android_permissions.contains("android.permission.CAMERA"))
  assert_true(
    mapped.android_permissions.contains("android.permission.RECORD_AUDIO"),
  )
  assert_true(
    mapped.android_permissions.contains("android.permission.BLUETOOTH_CONNECT"),
  )
  assert_true(
    mapped.android_permissions.contains(
      "android.permission.ACCESS_FINE_LOCATION",
    ),
  )
  assert_true(mapped.android_permissions.contains("android.permission.NFC"))
  assert_true(
    mapped.android_permissions.contains("android.permission.POST_NOTIFICATIONS"),
  )
  // Windows capabilities (XSD-typed namespaces; no invalid toastNotifications/graphicsCapture)
  assert_true(mapped.windows_capabilities.contains("internetClient"))
  assert_true(mapped.windows_capabilities.contains("uap:documentsLibrary"))
  assert_true(mapped.windows_capabilities.contains("device:webcam"))
  assert_true(mapped.windows_capabilities.contains("device:microphone"))
  assert_true(mapped.windows_capabilities.contains("device:bluetooth"))
  assert_true(mapped.windows_capabilities.contains("device:location"))
  assert_true(mapped.windows_capabilities.contains("device:proximity"))
  assert_false(mapped.windows_capabilities.contains("toastNotifications"))
  assert_false(mapped.windows_capabilities.contains("graphicsCapture"))
  // Linux Flatpak args
  assert_true(mapped.flatpak_args.contains("--share=network"))
  assert_true(
    mapped.flatpak_args.contains("--talk-name=org.freedesktop.portal.Camera"),
  )
  assert_true(
    mapped.flatpak_args.contains("--talk-name=org.freedesktop.portal.Secret"),
  )
  // Unknown capability fails fast with hint
  let err_msg = try {
    let _ = @Manifest.map_capabilities(["camrea"], Map([]))
    ""
  } catch {
    ManifestError(msg) => msg
  }
  assert_true(err_msg.contains("camrea"))
  assert_true(err_msg.contains("camera"))
}

///|
test "default_manifest_toml round-trips through parse_manifest" {
  let toml = @Manifest.default_manifest_toml(
    "My App", "my-app", "com.example.myapp",
  )
  let m = @Manifest.parse_manifest(toml)
  assert_eq(m.schema_version, 1)
  assert_eq(m.app.name, "My App")
  assert_eq(m.app.slug, "my-app")
  assert_eq(m.app.id, "com.example.myapp")
  assert_eq(m.entry.model, "native")
  assert_eq(@Manifest.resolve_entry_pkg(m, "macos"), Some("app"))
  assert_eq(m.capabilities.allow, ["network.client"])
  assert_eq(m.android.page_size_16kb, true)
  assert_eq(m.linux.min_glibc, "2.28")
  assert_eq(m.windows.utf8_codepage, true)
}

///|
async test "load_manifest reads and parses file from disk" {
  let tmp_dir = "scratchpad"
  @fs.mkdir(tmp_dir, recursive=true, allow_existing=true)
  let tmp_path = "scratchpad/test_mbt_app.toml"
  let content = @Manifest.default_manifest_toml(
    "Disk App", "disk-app", "com.example.disk",
  )
  @fs.write_text(tmp_path, content, create_mode=CreateOrTruncate)
  defer (@fs.remove(tmp_path, allow_missing=true) catch { _ => () })
  let m = @Manifest.load_manifest(tmp_path)
  assert_eq(m.app.name, "Disk App")
  assert_eq(m.app.id, "com.example.disk")
}

///|
test "rejects invalid schema_version, entry.model, duplicate keys, and unknown keys in remaining sections" {
  let bad_schema =
    #|schema_version = 2
    #|[app]
    #|name = "Demo"
    #|id = "com.demo"
    #|
  let r1 = try {
    let _ = @Manifest.parse_manifest(bad_schema)
    ""
  } catch {
    ManifestError(msg) => msg
  }
  assert_true(r1.contains("schema_version"))

  let bad_model =
    #|schema_version = 1
    #|[app]
    #|name = "Demo"
    #|id = "com.demo"
    #|[entry]
    #|model = "electron"
    #|
  let r2 = try {
    let _ = @Manifest.parse_manifest(bad_model)
    ""
  } catch {
    ManifestError(msg) => msg
  }
  assert_true(r2.contains("entry.model"))

  let bad_android =
    #|schema_version = 1
    #|[app]
    #|name = "Demo"
    #|id = "com.demo"
    #|[android]
    #|page_size_16k = true
    #|
  let r3 = try {
    let _ = @Manifest.parse_manifest(bad_android)
    ""
  } catch {
    ManifestError(msg) => msg
  }
  assert_true(r3.contains("did you mean 'page_size_16kb'?"))

  let bad_win =
    #|schema_version = 1
    #|[app]
    #|name = "Demo"
    #|id = "com.demo"
    #|[windows]
    #|utf8_codpage = true
    #|
  let r4 = try {
    let _ = @Manifest.parse_manifest(bad_win)
    ""
  } catch {
    ManifestError(msg) => msg
  }
  assert_true(r4.contains("did you mean 'utf8_codepage'?"))

  let dup_key =
    #|schema_version = 1
    #|[app]
    #|name = "Demo"
    #|name = "Demo2"
    #|id = "com.demo"
    #|
  let r5 = try {
    let _ = @Manifest.parse_manifest(dup_key)
    ""
  } catch {
    ManifestError(msg) => msg
  }
  assert_true(r5.contains("Duplicate key"))
}

///|
test "render_mbt_cap_scope generates deterministic sorted MoonBit capability module" {
  let toml_a =
    #|schema_version = 1
    #|[app]
    #|name = "Scope App"
    #|id = "com.opraying.scopeapp"
    #|[capabilities]
    #|allow = ["notifications", "camera", "network.client", "camera"]
    #|[capabilities.reasons]
    #|camera = "Scan QR codes"
    #|
  let toml_b =
    #|schema_version = 1
    #|[app]
    #|name = "Scope App"
    #|id = "com.opraying.scopeapp"
    #|[capabilities]
    #|allow = ["network.client", "notifications", "camera"]
    #|
  let m_a = @Manifest.parse_manifest(toml_a)
  let m_b = @Manifest.parse_manifest(toml_b)
  let rendered_a = @Manifest.render_mbt_cap_scope(m_a)
  let rendered_b = @Manifest.render_mbt_cap_scope(m_b)
  assert_eq(rendered_a, rendered_b)
  let expected =
    #|///|
    #|/// Generated capability scope for `com.opraying.scopeapp`.
    #|
    #|///|
    #|pub let app_id : String = "com.opraying.scopeapp"
    #|
    #|///|
    #|pub let allowed_caps : Array[String] = ["camera", "network.client", "notifications"]
    #|
    #|///|
    #|pub fn is_cap_allowed(cap : String) -> Bool {
    #|  allowed_caps.contains(cap)
    #|}
    #|
  assert_eq(rendered_a, expected)

  let empty_toml =
    #|schema_version = 1
    #|[app]
    #|name = "Empty Caps"
    #|id = "com.opraying.empty"
    #|
  let empty_rendered = @Manifest.render_mbt_cap_scope(
    @Manifest.parse_manifest(empty_toml),
  )
  assert_true(
    empty_rendered.contains("pub let allowed_caps : Array[String] = []"),
  )
}

///|
test "render_mbt_cap_scope propagates invalid capability error" {
  let base = @Manifest.parse_manifest(
    @Manifest.default_manifest_toml("Bad Caps", "bad-caps", "com.opraying.bad"),
  )
  let invalid_allow : @Manifest.AppManifest = {
    ..base,
    capabilities: { allow: ["camrea"], reasons: Map([]), },
  }
  let err_allow = try {
    let _ = @Manifest.render_mbt_cap_scope(invalid_allow)
    ""
  } catch {
    ManifestError(msg) => msg
  }
  assert_true(err_allow.contains("camrea"))
  assert_true(err_allow.contains("camera"))

  let invalid_reason : @Manifest.AppManifest = {
    ..base,
    capabilities: { allow: ["camera"], reasons: { "locaton": "Map view" }, },
  }
  let err_reason = try {
    let _ = @Manifest.render_mbt_cap_scope(invalid_reason)
    ""
  } catch {
    ManifestError(msg) => msg
  }
  assert_true(err_reason.contains("locaton"))
  assert_true(err_reason.contains("location"))
}

///|
test "parse_manifest accepts framework-bootstrap & subsystem and rejects invalid dpi_awareness / orientations" {
  let valid_toml =
    #|schema_version = 1
    #|[app]
    #|name = "WinUI Bootstrap"
    #|id = "dev.opraying.winuibs"
    #|[apple.ios]
    #|orientations = ["portrait", "landscape-left", "landscape-right"]
    #|[windows]
    #|ui_backend = "winui3"
    #|subsystem = "windows"
    #|dpi_awareness = "per-monitor-v2"
    #|winappsdk = "1.8"
    #|winappsdk_mode = "framework-bootstrap"
    #|
  let parsed = @Manifest.parse_manifest(valid_toml)
  assert_eq(parsed.windows.winappsdk_mode, "framework-bootstrap")
  assert_eq(parsed.windows.subsystem, "windows")

  let bad_dpi = try {
    let _ = @Manifest.parse_manifest(
      valid_toml.replace(old="per-monitor-v2", new="bogus-dpi"),
    )
    false
  } catch {
    ManifestError(m) => m.contains("dpi_awareness")
  }
  assert_true(bad_dpi)

  let bad_orient = try {
    let _ = @Manifest.parse_manifest(
      valid_toml.replace(old="landscape-left", new="upside-sideways"),
    )
    false
  } catch {
    ManifestError(m) => m.contains("orientation")
  }
  assert_true(bad_orient)
}

///|
test "parses [js] section and per-runtime JS entries with fallback chain" {
  let toml =
    #|schema_version = 1
    #|[app]
    #|name = "MultiJS"
    #|id = "dev.opraying.multijs"
    #|[entry]
    #|default = "app"
    #|js = "cmd/js"
    #|workerd = "cmd/worker"
    #|hermes = "cmd/hermes"
    #|[web]
    #|formats = ["dir", "zip"]
    #|coop_coep = true
    #|dev_port = 5173
    #|css = ["assets/app.css"]
    #|css_minify = false
    #|css_targets = ["chrome >= 100", "safari >= 15"]
    #|[js]
    #|bundler = true
    #|optimize = true
    #|minify = true
    #|sourcemap = true
    #|blit_checked = false
    #|bigint_const_hoist = true
    #|format = "esm"
    #|external = ["node:fs"]
    #|hermes_bytecode = true
    #|workerd_compat_date = "2026-01-01"
    #|workerd_nodejs_compat = true
    #|workerd_port = 9000
    #|[js.define]
    #|__APP_ENV__ = "\"prod\""
    #|
  let m = @Manifest.parse_manifest(toml)
  assert_eq(@Manifest.resolve_entry_pkg(m, "workerd"), Some("cmd/worker"))
  assert_eq(@Manifest.resolve_entry_pkg(m, "hermes"), Some("cmd/hermes"))
  assert_eq(@Manifest.resolve_entry_pkg(m, "node"), Some("cmd/js"))
  assert_eq(@Manifest.resolve_entry_pkg(m, "bun"), Some("cmd/js"))
  assert_eq(@Manifest.resolve_entry_pkg(m, "web"), Some("cmd/js"))
  assert_eq(m.web.coop_coep, true)
  assert_eq(m.web.dev_port, 5173)
  assert_eq(m.web.css, ["assets/app.css"])
  assert_eq(m.web.css_minify, Some(false))
  assert_eq(m.web.css_targets, ["chrome >= 100", "safari >= 15"])
  assert_eq(m.js.bundler, true)
  assert_eq(m.js.minify, Some(true))
  assert_eq(m.js.sourcemap, true)
  assert_eq(m.js.blit_checked, false)
  assert_eq(m.js.bigint_const_hoist, Some(true))
  assert_eq(m.js.external, ["node:fs"])
  assert_eq(m.js.defines.get("__APP_ENV__"), Some("\"prod\""))
  assert_eq(m.js.workerd_compat_date, "2026-01-01")
  assert_eq(m.js.workerd_port, 9000)
}

///|
test "parse_manifest handles mx.jsonc with $schema, comments, trailing commas, nested plists, and variants" {
  let jsonc =
    #|// Leading comment about mx.jsonc
    #|{
    #|  "$schema": "https://raw.githubusercontent.com/opraying/mbt-xtool/main/schemas/mx.schema.json",
    #|  "schema_version": 1,
    #|  /* block comment with // and "quotes" inside */
    #|  "app": {
    #|    "name": "Studio Demo",
    #|    "slug": "studio-demo",
    #|    "id": "com.opraying.studiodemo",
    #|    "copyright": "Copyright // 2026 /* Demo */",
    #|    "version": "0.3.6",
    #|    "build_number": 5,
    #|    "channel": "direct",
    #|  },
    #|  "entry": {
    #|    "model": "native",
    #|    "macos": "cmd/Macos",
    #|    "windows": "cmd/Windows",
    #|    "web": "cmd/Web",
    #|  },
    #|  "capabilities": {
    #|    "allow": ["network.client",],
    #|    "reasons": {
    #|      "network.client": "Fetch API data /* not a comment */",
    #|    },
    #|  },
    #|  "apple": {
    #|    "signing": "adhoc",
    #|    "ios": {
    #|      "min_os": "17.0",
    #|      "orientations": ["portrait", "landscape-left"],
    #|      "info_plist": {
    #|        "UIStatusBarHidden": true,
    #|        "NSAppTransportSecurity": {
    #|          "NSAllowsArbitraryLoads": true,
    #|        },
    #|      },
    #|    },
    #|  },
    #|  "variant": {
    #|    "nightly": {
    #|      "id_suffix": ".nightly",
    #|      "name_suffix": " Nightly",
    #|      "version_suffix": "-nightly.1",
    #|    },
    #|  },
    #|}
    #|
  let m = @Manifest.parse_manifest(jsonc)
  assert_eq(m.schema_version, 1)
  assert_eq(m.app.name, "Studio Demo")
  assert_eq(m.app.copyright, "Copyright // 2026 /* Demo */")
  assert_eq(m.app.slug, "studio-demo")
  assert_eq(m.app.build_number, 5)
  assert_eq(
    m.capabilities.reasons.get("network.client"),
    Some("Fetch API data /* not a comment */"),
  )
  assert_eq(m.entry.macos, Some("cmd/Macos"))
  assert_eq(m.entry.windows, Some("cmd/Windows"))
  assert_eq(m.entry.web, Some("cmd/Web"))
  match m.apple.ios.info_plist.get("NSAppTransportSecurity") {
    Some(TTable(inner)) =>
      assert_eq(inner.get("NSAllowsArbitraryLoads"), Some(TBool(true)))
    _ => fail("expected NSAppTransportSecurity dict")
  }
  let nightly = m.apply_variant("nightly")
  assert_eq(nightly.app.id, "com.opraying.studiodemo.nightly")
  assert_eq(nightly.app.name, "Studio Demo Nightly")
  assert_eq(nightly.app.version, "0.3.6-nightly.1")

  let default_jsonc = @Manifest.default_manifest_jsonc(
    "HelloApp", "hello-app", "com.opraying.hello",
  )
  let m_def = @Manifest.parse_manifest(default_jsonc)
  assert_eq(m_def.app.name, "HelloApp")
  assert_eq(m_def.app.slug, "hello-app")
  assert_eq(m_def.app.id, "com.opraying.hello")
}

///|
test "jsonc parser reports unknown keys and unterminated block comments cleanly" {
  let unknown_res : Result[@Manifest.AppManifest, Error] = Ok(
    @Manifest.parse_manifest(
      (
        #|{
        #|  "schema_version": 1,
        #|  "app": {
        #|    "name": "Demo",
        #|    "id": "com.opraying.demo",
        #|    "verson": "0.1.0"
        #|  }
        #|}
      ),
    ),
  ) catch {
    e => Err(e)
  }
  match unknown_res {
    Err(err) => assert_true("\{err}".contains("did you mean 'version'?"))
    Ok(_) => fail("expected unknown key error")
  }

  let unterminated_res : Result[@Manifest.AppManifest, Error] = Ok(
    @Manifest.parse_manifest("/* unclosed comment { \"schema_version\": 1 }"),
  ) catch {
    e => Err(e)
  }
  match unterminated_res {
    Err(err) => assert_true("\{err}".contains("Unterminated block comment"))
    Ok(_) => fail("expected unterminated block comment error")
  }

  let dup_res : Result[@Manifest.AppManifest, Error] = Ok(
    @Manifest.parse_manifest(
      (
        #|{
        #|  "schema_version": 1,
        #|  "app": {
        #|    "name": "Demo",
        #|    "id": "com.opraying.demo",
        #|    "id": "com.opraying.dup"
        #|  }
        #|}
      ),
    ),
  ) catch {
    e => Err(e)
  }
  match dup_res {
    Err(err) => assert_true("\{err}".contains("Duplicate key 'id'"))
    Ok(_) => fail("expected duplicate key error")
  }

  let plist_num_m = @Manifest.parse_manifest(
    (
      #|{
      #|  "schema_version": 1,
      #|  "app": { "name": "NumDemo", "id": "com.opraying.numdemo" },
      #|  "apple": {
      #|    "macos": {
      #|      "info_plist": {
      #|        "Ratio": 1.5,
      #|        "BigNum": 5000000000
      #|      }
      #|    }
      #|  }
      #|}
    ),
  )
  let plist_dict = @Manifest.toml_table_to_plist_dict(
    plist_num_m.apple.macos.info_plist,
  )
  assert_eq(plist_dict.get("Ratio"), Some(@Plist.PReal("1.5")))
  assert_eq(plist_dict.get("BigNum"), Some(@Plist.PInt(5000000000L)))

  let bad_win_res : Result[@Manifest.AppManifest, Error] = Ok(
    @Manifest.parse_manifest(
      (
        #|{
        #|  "schema_version": 1,
        #|  "app": { "name": "BadWin", "id": "com.opraying.badwin" },
        #|  "windows": { "ui_backend": "bogus" }
        #|}
      ),
    ),
  ) catch {
    e => Err(e)
  }
  match bad_win_res {
    Err(err) => assert_true("\{err}".contains("windows.ui_backend"))
    Ok(_) => fail("expected windows.ui_backend validation error")
  }
}
