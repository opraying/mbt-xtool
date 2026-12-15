///|
#derive(Debug)
pub(all) struct AndroidPackSpec {
  app_name : String
  package_id : String
  version_code : Int32
  version_name : String
  min_sdk : Int32
  target_sdk : Int32
  abi : String
  lib_slug : String
  native_lib_path : String
  extra_native_libs : Array[(String, String)]
  permissions : Array[String]
  optional_features : Array[String]
  theme : String
  activity_name : String
  java_inputs : Array[String]
  dex_paths : Array[String]
  res_dir : String?
  icon_png : String?
  assets_dir : String?
  out_dir : String
  apk_name : String
  keystore_path : String?
  keystore_pass : String
  key_alias : String
  key_pass : String
  keystore_cache_dir : String?
  sdk_root : String?
  build_tools_dir : String?
  aapt2_path : String?
  d8_path : String?
  apksigner_path : String?
  android_jar_path : String?
  keytool_path : String?
}

///|
#derive(Debug)
pub(all) struct AndroidAbiSlice {
  abi : String
  native_lib_path : String
  extra_native_libs : Array[(String, String)]
}

///|
pub fn AndroidAbiSlice::new(
  abi~ : String,
  native_lib_path~ : String,
  extra_native_libs~ : Array[(String, String)] = [],
) -> AndroidAbiSlice {
  { abi, native_lib_path, extra_native_libs, }
}

///|
#derive(Debug)
pub(all) struct AndroidToolchain {
  aapt2 : String
  d8 : String?
  apksigner : String
  android_jar : String
  keytool : String
  zipalign : String?
}

///|
pub fn AndroidPackSpec::new(
  app_name~ : String,
  package_id~ : String,
  lib_slug~ : String,
  native_lib_path~ : String,
  out_dir~ : String,
  version_code~ : Int32 = 1,
  version_name~ : String = "1.0.0",
  min_sdk~ : Int32 = 26,
  target_sdk~ : Int32 = 35,
  abi~ : String = "arm64-v8a",
  extra_native_libs~ : Array[(String, String)] = [],
  permissions~ : Array[String] = [],
  optional_features~ : Array[String] = [],
  theme~ : String = "@android:style/Theme.DeviceDefault.NoActionBar",
  activity_name~ : String = "android.app.NativeActivity",
  java_inputs~ : Array[String] = [],
  dex_paths~ : Array[String] = [],
  res_dir~ : String? = None,
  icon_png~ : String? = None,
  assets_dir~ : String? = None,
  apk_name~ : String = "",
  keystore_path~ : String? = None,
  keystore_pass~ : String = "android",
  key_alias~ : String = "androiddebugkey",
  key_pass~ : String = "android",
  keystore_cache_dir~ : String? = None,
  sdk_root~ : String? = None,
  build_tools_dir~ : String? = None,
  aapt2_path~ : String? = None,
  d8_path~ : String? = None,
  apksigner_path~ : String? = None,
  android_jar_path~ : String? = None,
  keytool_path~ : String? = None,
) -> AndroidPackSpec {
  let clean_slug = sanitize_slug(lib_slug)
  let resolved_apk = if apk_name.is_empty() {
    "\{clean_slug}.apk"
  } else if apk_name.has_suffix(".apk") {
    apk_name
  } else {
    "\{apk_name}.apk"
  }
  {
    app_name,
    package_id,
    version_code,
    version_name,
    min_sdk,
    target_sdk,
    abi,
    lib_slug: clean_slug,
    native_lib_path,
    extra_native_libs,
    permissions,
    optional_features,
    theme,
    activity_name,
    java_inputs,
    dex_paths,
    res_dir,
    icon_png,
    assets_dir,
    out_dir,
    apk_name: resolved_apk,
    keystore_path,
    keystore_pass,
    key_alias,
    key_pass,
    keystore_cache_dir,
    sdk_root,
    build_tools_dir,
    aapt2_path,
    d8_path,
    apksigner_path,
    android_jar_path,
    keytool_path,
  }
}

///|
fn parse_dotted_version(s : String) -> Array[Int32] {
  let out : Array[Int32] = []
  let mut cur = 0
  let mut has_digit = false
  for ch in s {
    if ch >= '0' && ch <= '9' {
      cur = cur * 10 + (ch.to_int() - '0'.to_int())
      has_digit = true
    } else if has_digit {
      out.push(cur)
      cur = 0
      has_digit = false
    }
  }
  if has_digit {
    out.push(cur)
  }
  out
}

///|
fn compare_version_desc(a : String, b : String) -> Int32 {
  let va = parse_dotted_version(a)
  let vb = parse_dotted_version(b)
  let n = if va.length() > vb.length() { va.length() } else { vb.length() }
  for i in 0..<n {
    let xa = if i < va.length() { va[i] } else { 0 }
    let xb = if i < vb.length() { vb[i] } else { 0 }
    if xa != xb {
      return xb - xa
    }
  }
  lex_compare(b, a)
}

///|
fn candidate_sdk_roots(spec : AndroidPackSpec) -> Array[String] {
  let roots : Array[String] = []
  if spec.sdk_root is Some(r) && !r.is_empty() {
    roots.push(r)
  }
  if @env.get_env_var("ANDROID_HOME") is Some(v) && !v.is_empty() {
    roots.push(v)
  }
  if @env.get_env_var("ANDROID_SDK_ROOT") is Some(v) && !v.is_empty() {
    roots.push(v)
  }
  roots.push("/opt/homebrew/share/android-commandlinetools")
  roots.push("/usr/local/share/android-commandlinetools")
  roots.push("/usr/lib/android-sdk")
  if @env.get_env_var("LOCALAPPDATA") is Some(lad) && !lad.is_empty() {
    roots.push(join_path(lad, "Android/Sdk"))
  }
  if @env.get_env_var("USERPROFILE") is Some(up) && !up.is_empty() {
    roots.push(join_path(up, "Android/Sdk"))
  }
  if @env.get_env_var("HOME") is Some(h) && !h.is_empty() {
    roots.push(join_path(h, "Library/Android/sdk"))
    roots.push(join_path(h, "Android/Sdk"))
  }
  roots
}

///|
fn find_build_tools_dir(
  spec : AndroidPackSpec,
  sdk_roots : Array[String],
) -> String? {
  if spec.build_tools_dir is Some(d) && !d.is_empty() {
    if (@CoreFfi.fs_is_dir(d) catch { _ => false }) {
      return Some(d)
    }
  }
  if @env.get_env_var("ANDROID_BUILD_TOOLS") is Some(d) && !d.is_empty() {
    if (@CoreFfi.fs_is_dir(d) catch { _ => false }) {
      return Some(d)
    }
  }
  for root in sdk_roots {
    let bt_parent = join_path(root, "build-tools")
    let has_bt = @CoreFfi.fs_is_dir(bt_parent) catch { _ => false }
    if !has_bt {
      continue
    }
    let versions = @CoreFfi.fs_list_dir(bt_parent) catch { _ => [] }
    versions.sort_by(compare_version_desc)
    for ver in versions {
      let cand = join_path(bt_parent, ver)
      if probe_exec_in_dir(cand, "aapt2") is Some(_) {
        return Some(cand)
      }
    }
  }
  None
}

///|
fn find_android_jar(
  spec : AndroidPackSpec,
  sdk_roots : Array[String],
) -> String? {
  if spec.android_jar_path is Some(p) && !p.is_empty() {
    if (@CoreFfi.fs_is_file(p) catch { _ => false }) {
      return Some(p)
    }
  }
  let target_name = "android-\{spec.target_sdk}"
  for root in sdk_roots {
    let platforms_dir = join_path(root, "platforms")
    if !(@CoreFfi.fs_is_dir(platforms_dir) catch { _ => false }) {
      continue
    }
    let exact = join_path(join_path(platforms_dir, target_name), "android.jar")
    if (@CoreFfi.fs_is_file(exact) catch { _ => false }) {
      return Some(exact)
    }
    let dirs = @CoreFfi.fs_list_dir(platforms_dir) catch { _ => [] }
    dirs.sort_by(compare_version_desc)
    for d in dirs {
      let jar = join_path(join_path(platforms_dir, d), "android.jar")
      if (@CoreFfi.fs_is_file(jar) catch { _ => false }) {
        return Some(jar)
      }
    }
  }
  None
}

///|
fn resolve_tool_path(
  explicit : String?,
  bt_dir : String?,
  name : String,
) -> String? {
  if explicit is Some(p) && !p.is_empty() {
    if (@CoreFfi.fs_is_file(p) catch { _ => false }) {
      return Some(p)
    }
  }
  if bt_dir is Some(d) {
    if probe_exec_in_dir(d, name) is Some(found) {
      return Some(found)
    }
  }
  find_in_path(name)
}

///|
pub fn discover_android_tools(
  spec : AndroidPackSpec,
) -> AndroidToolchain raise PackError {
  let sdk_roots = candidate_sdk_roots(spec)
  let bt_dir = find_build_tools_dir(spec, sdk_roots)
  let aapt2 = match resolve_tool_path(spec.aapt2_path, bt_dir, "aapt2") {
    Some(p) => p
    None =>
      raise PackError(
        "Android 'aapt2' not found (set ANDROID_HOME / sdk_root / aapt2_path)",
      )
  }
  let d8 = resolve_tool_path(spec.d8_path, bt_dir, "d8")
  if !spec.java_inputs.is_empty() && d8 is None {
    raise PackError(
      "Android 'd8' not found (required for Java/Kotlin inputs; set ANDROID_HOME / sdk_root / d8_path)",
    )
  }
  let apksigner = match
    resolve_tool_path(spec.apksigner_path, bt_dir, "apksigner") {
    Some(p) => p
    None =>
      raise PackError(
        "Android 'apksigner' not found (set ANDROID_HOME / sdk_root / apksigner_path)",
      )
  }
  let android_jar = match find_android_jar(spec, sdk_roots) {
    Some(p) => p
    None =>
      raise PackError(
        "Android 'android.jar' not found under ANDROID_HOME/platforms",
      )
  }
  let keytool = match spec.keytool_path {
    Some(p) if !p.is_empty() => p
    _ =>
      match @env.get_env_var("JAVA_HOME") {
        Some(jh) if !jh.is_empty() =>
          match probe_exec_in_dir(join_path(jh, "bin"), "keytool") {
            Some(kt) => kt
            None =>
              match find_in_path("keytool") {
                Some(p) => p
                None => "keytool"
              }
          }
        _ =>
          match find_in_path("keytool") {
            Some(p) => p
            None =>
              if is_windows_host() {
                "keytool.exe"
              } else {
                "/usr/bin/keytool"
              }
          }
      }
  }
  let zipalign = resolve_tool_path(None, bt_dir, "zipalign")
  { aapt2, d8, apksigner, android_jar, keytool, zipalign, }
}

///|
fn build_default_android_activity(
  spec : AndroidPackSpec,
  activity : String,
) -> @Xml.XmlElement {
  let act_attrs : Array[(String, String)] = [
    ("android:name", activity),
    ("android:exported", "true"),
  ]
  if !spec.theme.trim().is_empty() {
    act_attrs.push(("android:theme", spec.theme.trim().to_owned()))
  }
  act_attrs.push(
    (
      "android:configChanges", "orientation|keyboardHidden|keyboard|screenSize|smallestScreenSize|screenLayout|uiMode",
    ),
  )
  let act_children : Array[@Xml.XmlNode] = []
  if !spec.lib_slug.is_empty() {
    act_children.push(
      @Xml.XmlNode::Element(
        @Xml.XmlElement::new("meta-data", attrs=[
          ("android:name", "android.app.lib_name"),
          ("android:value", spec.lib_slug),
        ]),
      ),
    )
  }
  act_children.push(
    @Xml.XmlNode::Element(
      @Xml.XmlElement::new("intent-filter", children=[
        @Xml.XmlNode::Element(
          @Xml.XmlElement::new("action", attrs=[
            ("android:name", "android.intent.action.MAIN"),
          ]),
        ),
        @Xml.XmlNode::Element(
          @Xml.XmlElement::new("category", attrs=[
            ("android:name", "android.intent.category.LAUNCHER"),
          ]),
        ),
      ]),
    ),
  )
  @Xml.XmlElement::new("activity", attrs=act_attrs, children=act_children)
}

///|
fn build_default_android_application(
  spec : AndroidPackSpec,
  activity : String,
  has_code : Bool,
) -> @Xml.XmlElement {
  let has_code_str = if has_code { "true" } else { "false" }
  let has_icon_res = (spec.res_dir is Some(rd) && !rd.is_empty()) ||
    (spec.icon_png is Some(ip) && !ip.is_empty())
  let app_attrs : Array[(String, String)] = [("android:label", spec.app_name)]
  if has_icon_res {
    app_attrs.push(("android:icon", "@mipmap/ic_launcher"))
  }
  app_attrs.push(("android:hasCode", has_code_str))
  app_attrs.push(("android:extractNativeLibs", "false"))
  app_attrs.push(("android:supportsRtl", "true"))
  @Xml.XmlElement::new("application", attrs=app_attrs, children=[
    @Xml.XmlNode::Element(build_default_android_activity(spec, activity)),
  ])
}

///|
fn activity_has_main_launcher(act : @Xml.XmlElement) -> Bool {
  for child in act.child_elements() {
    if child.name != "intent-filter" {
      continue
    }
    let mut has_main = false
    let mut has_launcher = false
    for sub in child.child_elements() {
      if sub.name == "action" &&
        sub.attr("android:name") == Some("android.intent.action.MAIN") {
        has_main = true
      } else if sub.name == "category" &&
        sub.attr("android:name") == Some("android.intent.category.LAUNCHER") {
        has_launcher = true
      }
    }
    if has_main && has_launcher {
      return true
    }
  }
  false
}

///|
fn ensure_activity_lib_name(
  act : @Xml.XmlElement,
  lib_slug : String,
) -> @Xml.XmlElement {
  if lib_slug.is_empty() {
    return act
  }
  let name = act.attr("android:name").unwrap_or("")
  let is_native_host = name == "android.app.NativeActivity" ||
    name == "mbt.runtime.MbtActivity" ||
    activity_has_main_launcher(act)
  if !is_native_host {
    return act
  }
  let new_children : Array[@Xml.XmlNode] = []
  let mut found = false
  for node in act.children {
    match node {
      @Xml.XmlNode::Element(el) if el.name == "meta-data" &&
        el.attr("android:name") == Some("android.app.lib_name") => {
        found = true
        new_children.push(
          @Xml.XmlNode::Element(el.set_attr("android:value", lib_slug)),
        )
      }
      _ => new_children.push(node)
    }
  }
  if !found {
    new_children.push(
      @Xml.XmlNode::Element(
        @Xml.XmlElement::new("meta-data", attrs=[
          ("android:name", "android.app.lib_name"),
          ("android:value", lib_slug),
        ]),
      ),
    )
  }
  { ..act, children: new_children, }
}

///|
/// Merges a user-provided `AndroidManifest.xml` AST with `spec`, preserving
/// custom `<service>`, `<provider>`, `<receiver>`, `<queries>`, `<meta-data>`,
/// and `<intent-filter>` (Deep Link) declarations while reconciling package ID,
/// version, SDK levels, capabilities, icon/label, and 16KB native lib settings.
pub fn merge_android_manifest_xml(
  custom_xml : String,
  spec : AndroidPackSpec,
) -> String raise PackError {
  let doc = @Xml.parse_xml(custom_xml) catch {
    err => raise PackError("Invalid custom AndroidManifest.xml: \{err}")
  }
  if doc.root.name != "manifest" {
    raise PackError(
      "Custom AndroidManifest.xml root element must be <manifest>, got <\{doc.root.name}>",
    )
  }
  let activity = if spec.activity_name.is_empty() {
    "android.app.NativeActivity"
  } else {
    spec.activity_name
  }
  let base_has_code = !spec.java_inputs.is_empty() ||
    !spec.dex_paths.is_empty() ||
    activity != "android.app.NativeActivity"
  let has_icon_res = (spec.res_dir is Some(rd) && !rd.is_empty()) ||
    (spec.icon_png is Some(ip) && !ip.is_empty())

  let mut root = doc.root
  if root.attr("xmlns:android") is None {
    root = root.set_attr(
      "xmlns:android", "http://schemas.android.com/apk/res/android",
    )
  }
  root = root
    .set_attr("package", spec.package_id)
    .set_attr("android:versionCode", "\{spec.version_code}")
    .set_attr("android:versionName", spec.version_name)

  let existing_perms : Array[String] = []
  let existing_feats : Array[String] = []
  let pre_app_nodes : Array[@Xml.XmlNode] = []
  let post_app_nodes : Array[@Xml.XmlNode] = []
  let mut merged_app : @Xml.XmlElement? = None
  let mut saw_uses_sdk = false

  for node in root.children {
    match node {
      @Xml.XmlNode::Element(el) if el.name == "uses-sdk" => {
        saw_uses_sdk = true
        let updated_sdk = el
          .set_attr("android:minSdkVersion", "\{spec.min_sdk}")
          .set_attr("android:targetSdkVersion", "\{spec.target_sdk}")
        if merged_app is None {
          pre_app_nodes.push(@Xml.XmlNode::Element(updated_sdk))
        } else {
          post_app_nodes.push(@Xml.XmlNode::Element(updated_sdk))
        }
      }
      @Xml.XmlNode::Element(el) if el.name == "uses-permission" => {
        if el.attr("android:name") is Some(pname) && !pname.is_empty() {
          existing_perms.push(pname)
        }
        if merged_app is None {
          pre_app_nodes.push(node)
        } else {
          post_app_nodes.push(node)
        }
      }
      @Xml.XmlNode::Element(el) if el.name == "uses-feature" => {
        if el.attr("android:name") is Some(fname) && !fname.is_empty() {
          existing_feats.push(fname)
        }
        if merged_app is None {
          pre_app_nodes.push(node)
        } else {
          post_app_nodes.push(node)
        }
      }
      @Xml.XmlNode::Element(el) if el.name == "application" &&
        merged_app is None => {
        let mut app = el
        match app.attr("android:label") {
          Some(lbl) if !lbl.trim().is_empty() => ()
          _ => app = app.set_attr("android:label", spec.app_name)
        }
        if has_icon_res {
          match app.attr("android:icon") {
            Some(ic) if !ic.trim().is_empty() => ()
            _ => app = app.set_attr("android:icon", "@mipmap/ic_launcher")
          }
        }
        let effective_has_code = base_has_code ||
          app.attr("android:hasCode") == Some("true")
        app = app
          .set_attr(
            "android:hasCode",
            if effective_has_code {
              "true"
            } else {
              "false"
            },
          )
          .set_attr("android:extractNativeLibs", "false")
        let mut has_any_activity = false
        let updated_app_children : Array[@Xml.XmlNode] = []
        for app_child in app.children {
          match app_child {
            @Xml.XmlNode::Element(act_el) if act_el.name == "activity" => {
              has_any_activity = true
              updated_app_children.push(
                @Xml.XmlNode::Element(
                  ensure_activity_lib_name(act_el, spec.lib_slug),
                ),
              )
            }
            _ => updated_app_children.push(app_child)
          }
        }
        if !has_any_activity {
          updated_app_children.push(
            @Xml.XmlNode::Element(
              build_default_android_activity(spec, activity),
            ),
          )
        }
        merged_app = Some({ ..app, children: updated_app_children, })
      }
      _ =>
        if merged_app is None {
          pre_app_nodes.push(node)
        } else {
          post_app_nodes.push(node)
        }
    }
  }

  let final_children : Array[@Xml.XmlNode] = []
  if !saw_uses_sdk {
    final_children.push(
      @Xml.XmlNode::Element(
        @Xml.XmlElement::new("uses-sdk", attrs=[
          ("android:minSdkVersion", "\{spec.min_sdk}"),
          ("android:targetSdkVersion", "\{spec.target_sdk}"),
        ]),
      ),
    )
  }
  for n in pre_app_nodes {
    final_children.push(n)
  }
  for perm in spec.permissions {
    if !existing_perms.contains(perm) {
      existing_perms.push(perm)
      final_children.push(
        @Xml.XmlNode::Element(
          @Xml.XmlElement::new("uses-permission", attrs=[("android:name", perm)]),
        ),
      )
    }
  }
  for feat in spec.optional_features {
    if !existing_feats.contains(feat) {
      existing_feats.push(feat)
      final_children.push(
        @Xml.XmlNode::Element(
          @Xml.XmlElement::new("uses-feature", attrs=[
            ("android:name", feat),
            ("android:required", "false"),
          ]),
        ),
      )
    }
  }
  match merged_app {
    Some(app) => final_children.push(@Xml.XmlNode::Element(app))
    None =>
      final_children.push(
        @Xml.XmlNode::Element(
          build_default_android_application(spec, activity, base_has_code),
        ),
      )
  }
  for n in post_app_nodes {
    final_children.push(n)
  }

  @Xml.render_xml(
    @Xml.XmlDoc::new({ ..root, children: final_children, }),
    indent="    ",
  )
}

///|
pub fn render_android_manifest(spec : AndroidPackSpec) -> String {
  let activity = if spec.activity_name.is_empty() {
    "android.app.NativeActivity"
  } else {
    spec.activity_name
  }
  let has_code = !spec.java_inputs.is_empty() ||
    !spec.dex_paths.is_empty() ||
    activity != "android.app.NativeActivity"
  let manifest_children : Array[@Xml.XmlNode] = [
    @Xml.XmlNode::Element(
      @Xml.XmlElement::new("uses-sdk", attrs=[
        ("android:minSdkVersion", "\{spec.min_sdk}"),
        ("android:targetSdkVersion", "\{spec.target_sdk}"),
      ]),
    ),
  ]
  for perm in spec.permissions {
    manifest_children.push(
      @Xml.XmlNode::Element(
        @Xml.XmlElement::new("uses-permission", attrs=[("android:name", perm)]),
      ),
    )
  }
  for feat in spec.optional_features {
    manifest_children.push(
      @Xml.XmlNode::Element(
        @Xml.XmlElement::new("uses-feature", attrs=[
          ("android:name", feat),
          ("android:required", "false"),
        ]),
      ),
    )
  }
  manifest_children.push(
    @Xml.XmlNode::Element(
      build_default_android_application(spec, activity, has_code),
    ),
  )
  let root = @Xml.XmlElement::new(
    "manifest",
    attrs=[
      ("xmlns:android", "http://schemas.android.com/apk/res/android"),
      ("package", spec.package_id),
      ("android:versionCode", "\{spec.version_code}"),
      ("android:versionName", spec.version_name),
    ],
    children=manifest_children,
  )
  @Xml.render_xml(@Xml.XmlDoc::new(root), indent="    ")
}

///|
fn resolve_keystore(
  spec : AndroidPackSpec,
  keytool : String,
) -> String raise PackError {
  if spec.keystore_path is Some(ks) && !ks.is_empty() {
    let exists = @CoreFfi.fs_is_file(ks) catch { _ => false }
    if !exists {
      raise PackError("keystore not found: '\{ks}'")
    }
    return ks
  }
  let cache_dir = match spec.keystore_cache_dir {
    Some(d) if !d.is_empty() => d
    _ => {
      // Reuse standard Android Studio ~/.android/debug.keystore if it already exists
      for home_env in ["HOME", "USERPROFILE"] {
        match @env.get_env_var(home_env) {
          Some(home) if !home.trim().is_empty() => {
            let std_ks = join_path(
              home.trim().to_owned(),
              ".android/debug.keystore",
            )
            if (@CoreFfi.fs_is_file(std_ks) catch { _ => false }) {
              return std_ks
            }
          }
          _ => ()
        }
      }
      match @env.get_env_var("XDG_CACHE_HOME") {
        Some(xdg) if !xdg.is_empty() => join_path(xdg, "mbt/xtool")
        _ =>
          match @env.get_env_var("HOME") {
            Some(home) if !home.is_empty() =>
              join_path(home, ".cache/mbt/xtool")
            _ =>
              match @env.get_env_var("LOCALAPPDATA") {
                Some(lad) if !lad.is_empty() => join_path(lad, "mbt/xtool")
                _ =>
                  match @env.get_env_var("USERPROFILE") {
                    Some(up) if !up.is_empty() =>
                      join_path(up, ".cache/mbt/xtool")
                    _ => join_path(spec.out_dir, ".xtool-cache")
                  }
              }
          }
      }
    }
  }
  @CoreFfi.fs_mkdir_all(cache_dir) catch {
    err => raise PackError("mkdir keystore cache '\{cache_dir}': \{err}")
  }
  let ks_path = join_path(cache_dir, "debug.keystore")
  if !(@CoreFfi.fs_is_file(ks_path) catch { _ => false }) {
    let ks_tmp = "\{ks_path}.tmp.\{@CoreFfi.unique_token()}"
    let kt_env : Map[String, String] = {
      "XTOOL_KS_PASS": spec.keystore_pass,
      "XTOOL_KEY_PASS": spec.key_pass,
    }
    errdefer (@CoreFfi.fs_remove_all(ks_tmp) catch { _ => () })
    run_checked(
      keytool,
      [
        "-genkeypair",
        "-keystore",
        ks_tmp,
        "-alias",
        spec.key_alias,
        "-keyalg",
        "RSA",
        "-keysize",
        "2048",
        "-validity",
        "10000",
        "-storepass:env",
        "XTOOL_KS_PASS",
        "-keypass:env",
        "XTOOL_KEY_PASS",
        "-dname",
        "CN=Android Debug,O=Android,C=US",
      ],
      env=kt_env,
    )
    |> ignore
    @CoreFfi.fs_rename(ks_tmp, ks_path) catch {
      err => {
        let _ = @CoreFfi.fs_remove_all(ks_tmp) catch { _ => () }
        if !(@CoreFfi.fs_is_file(ks_path) catch { _ => false }) {
          raise PackError("install debug keystore '\{ks_path}': \{err}")
        }
      }
    }
  }
  ks_path
}

///|
fn parse_dex_order(name : String) -> Int32 {
  if name == "classes.dex" {
    return 1
  }
  if name.has_prefix("classes") && name.has_suffix(".dex") {
    let mid = name[7:name.length() - 4].to_owned()
    if !mid.is_empty() {
      let mut n = 0
      let mut ok = true
      for ch in mid {
        if ch >= '0' && ch <= '9' {
          n = n * 10 + (ch.to_int() - '0'.to_int())
        } else {
          ok = false
          break
        }
      }
      if ok {
        return n
      }
    }
  }
  2_000_000_000
}

///|
fn validate_android_abi_slice(
  abi_raw : String,
  native_lib_path : String,
  extra_native_libs : Array[(String, String)],
  activity_name : String,
) -> String raise PackError {
  let abi = validate_filename_segment(
    if abi_raw.trim().is_empty() {
      "arm64-v8a"
    } else {
      abi_raw
    },
    "Android abi",
  )
  let so_exists = @CoreFfi.fs_is_file(native_lib_path) catch { _ => false }
  if !so_exists {
    raise PackError("Android native library not found: '\{native_lib_path}'")
  }
  let expected_machine = if abi == "arm64-v8a" {
    183
  } else if abi == "x86_64" {
    62
  } else {
    0
  }
  let elf_info = @CoreFfi.inspect_elf(native_lib_path) catch {
    err => raise PackError("inspect Android ELF '\{native_lib_path}': \{err}")
  }
  if !elf_info.is_elf {
    raise PackError(
      "Android native library '\{native_lib_path}' is not a valid ELF binary",
    )
  }
  if !elf_info.is_shared {
    raise PackError(
      "Android native library '\{native_lib_path}' must be an ELF shared object (-shared, ET_DYN), not an executable binary",
    )
  }
  if expected_machine != 0 && elf_info.machine != expected_machine {
    raise PackError(
      "Android native library ELF arch mismatch for abi '\{abi}': expected e_machine=\{expected_machine}, got \{elf_info.machine}",
    )
  }
  if activity_name == "android.app.NativeActivity" &&
    !elf_info.has_native_activity_on_create {
    raise PackError(
      "Android NativeActivity requires '\{native_lib_path}' to export ANativeActivity_onCreate",
    )
  }
  for extra_lib in extra_native_libs {
    let (src, raw_name) = extra_lib
    let _ = validate_rel_path(raw_name)
    if !(@CoreFfi.fs_is_file(src) catch { _ => false }) {
      raise PackError("Android extra native library not found: '\{src}'")
    }
    let einfo = @CoreFfi.inspect_elf(src) catch {
      err => raise PackError("inspect Android extra ELF '\{src}': \{err}")
    }
    if !einfo.is_elf || !einfo.is_shared {
      raise PackError(
        "Android extra native library '\{src}' must be a valid ELF shared object (ET_DYN)",
      )
    }
    if expected_machine != 0 && einfo.machine != expected_machine {
      raise PackError(
        "Android extra native library '\{src}' ELF arch mismatch for abi '\{abi}': expected e_machine=\{expected_machine}, got \{einfo.machine}",
      )
    }
  }
  abi
}

///|
fn validate_android_pack_slices(
  spec : AndroidPackSpec,
  extra_abi_slices : Array[AndroidAbiSlice],
) -> (String, Array[AndroidAbiSlice]) raise PackError {
  if spec.package_id.is_empty() {
    raise PackError("Android package_id must not be empty")
  }
  let lib_slug = validate_filename_segment(spec.lib_slug, "Android lib_slug")
  let primary_abi = validate_android_abi_slice(
    spec.abi,
    spec.native_lib_path,
    spec.extra_native_libs,
    spec.activity_name,
  )
  let slices : Array[AndroidAbiSlice] = [
    {
      abi: primary_abi,
      native_lib_path: spec.native_lib_path,
      extra_native_libs: spec.extra_native_libs,
    },
  ]
  let seen_abis : Array[String] = [primary_abi]
  for extra in extra_abi_slices {
    let extra_abi = validate_android_abi_slice(
      extra.abi,
      extra.native_lib_path,
      extra.extra_native_libs,
      spec.activity_name,
    )
    if seen_abis.contains(extra_abi) {
      raise PackError(
        "Duplicate Android ABI slice '\{extra_abi}' in multi-ABI pack",
      )
    }
    seen_abis.push(extra_abi)
    slices.push({
      abi: extra_abi,
      native_lib_path: extra.native_lib_path,
      extra_native_libs: extra.extra_native_libs,
    })
  }
  (lib_slug, slices)
}

///|
pub fn pack_android_apk(spec : AndroidPackSpec) -> PackOutput raise PackError {
  pack_android_apk_with_options(spec)
}

///|
/// Packs and signs a single-ABI or multi-ABI (Fat) Android `.apk` with optional
/// custom `AndroidManifest.xml` XML AST merging.
pub fn pack_android_apk_with_options(
  spec : AndroidPackSpec,
  extra_abi_slices~ : Array[AndroidAbiSlice] = [],
  custom_manifest_xml~ : String? = None,
) -> PackOutput raise PackError {
  let (lib_slug, slices) = validate_android_pack_slices(spec, extra_abi_slices)
  let apk_name = validate_filename_segment(spec.apk_name, "Android apk_name")

  let tools = discover_android_tools(spec)
  @CoreFfi.fs_mkdir_all(spec.out_dir) catch {
    err => raise PackError("mkdir '\{spec.out_dir}': \{err}")
  }

  let stage_dir = join_path(spec.out_dir, ".apk_stage_\{lib_slug}")
  @CoreFfi.fs_remove_all(stage_dir) catch {
    err => raise PackError("clean '\{stage_dir}': \{err}")
  }
  @CoreFfi.fs_mkdir_all(stage_dir) catch {
    err => raise PackError("mkdir '\{stage_dir}': \{err}")
  }

  let resolved_res_dir : String? = match spec.res_dir {
    Some(rd) if !rd.is_empty() => Some(rd)
    _ =>
      if spec.icon_png is Some(png) && !png.is_empty() {
        let gen_res = join_path(stage_dir, "res")
        generate_icons(
          IconGenerateSpec::new(src_png=png, android_res_dir=Some(gen_res)),
        )
        |> ignore
        Some(gen_res)
      } else {
        None
      }
  }
  let effective_spec : AndroidPackSpec = { ..spec, res_dir: resolved_res_dir, }

  let manifest_xml = match custom_manifest_xml {
    Some(raw) if !raw.trim().is_empty() =>
      merge_android_manifest_xml(raw, effective_spec)
    _ => render_android_manifest(effective_spec)
  }
  let manifest_path = join_path(stage_dir, "AndroidManifest.xml")
  @CoreFfi.fs_write_text(manifest_path, manifest_xml, mode=420) catch {
    err => raise PackError("write AndroidManifest.xml: \{err}")
  }

  let base_apk = join_path(stage_dir, "base.apk")
  let link_args : Array[String] = [
    "link",
    "-o",
    base_apk,
    "--manifest",
    manifest_path,
    "-I",
    tools.android_jar,
  ]
  if resolved_res_dir is Some(rd) && !rd.is_empty() {
    let compiled_res = join_path(stage_dir, "compiled_res.zip")
    run_checked(tools.aapt2, ["compile", "--dir", rd, "-o", compiled_res])
    |> ignore
    link_args.push(compiled_res)
  }
  if spec.assets_dir is Some(ad) && !ad.is_empty() {
    link_args.push("-A")
    link_args.push(ad)
  }
  run_checked(tools.aapt2, link_args) |> ignore

  let zip_entries : Array[Json] = []
  let dex_files : Array[String] = []

  if !spec.java_inputs.is_empty() {
    let dex_dir = join_path(stage_dir, "dex")
    @CoreFfi.fs_mkdir_all(dex_dir) catch {
      err => raise PackError("mkdir '\{dex_dir}': \{err}")
    }
    let d8_args : Array[String] = [
      "--lib",
      tools.android_jar,
      "--min-api",
      "\{spec.min_sdk}",
      "--output",
      dex_dir,
    ]
    for inp in spec.java_inputs {
      d8_args.push(inp)
    }
    let d8_bin = match tools.d8 {
      Some(b) => b
      None => raise PackError("Android 'd8' not found for Java/Kotlin inputs")
    }
    run_checked(d8_bin, d8_args) |> ignore
    let dex_names = @CoreFfi.fs_list_dir(dex_dir) catch {
      err => raise PackError("list_dir '\{dex_dir}': \{err}")
    }
    dex_names.sort_by(fn(a, b) {
      let da = parse_dex_order(a)
      let db = parse_dex_order(b)
      if da != db {
        da - db
      } else {
        lex_compare(a, b)
      }
    })
    for name in dex_names {
      if name.has_suffix(".dex") {
        dex_files.push(join_path(dex_dir, name))
      }
    }
  }

  for extra_dex in spec.dex_paths {
    dex_files.push(extra_dex)
  }

  for i, dex_path in dex_files {
    let archive_name = if i == 0 {
      "classes.dex"
    } else {
      "classes\{i + 1}.dex"
    }
    zip_entries.push(
      Json::object({
        "archive_path": Json::string(archive_name),
        "src_path": Json::string(dex_path),
        "mode": Json::number(420.0),
        "store": Json::boolean(false),
        "align": Json::number(0.0),
      }),
    )
  }

  for slice in slices {
    let main_so_name = "lib/\{slice.abi}/lib\{lib_slug}.so"
    zip_entries.push(
      Json::object({
        "archive_path": Json::string(main_so_name),
        "src_path": Json::string(slice.native_lib_path),
        "mode": Json::number(493.0),
        "store": Json::boolean(true),
        "align": Json::number(16384.0),
      }),
    )
    for extra_lib in slice.extra_native_libs {
      let (src, raw_name) = extra_lib
      let lib_name = validate_rel_path(raw_name)
      zip_entries.push(
        Json::object({
          "archive_path": Json::string("lib/\{slice.abi}/\{lib_name}"),
          "src_path": Json::string(src),
          "mode": Json::number(493.0),
          "store": Json::boolean(true),
          "align": Json::number(16384.0),
        }),
      )
    }
  }

  let aligned_apk = join_path(stage_dir, "aligned.apk")
  let zip_spec = Json::object({
    "out_path": Json::string(aligned_apk),
    "merge_zips": Json::array([Json::string(base_apk)]),
    "entries": Json::array(zip_entries),
  })
  let _ = @CoreFfi.zip_pack(zip_spec.stringify()) catch {
    err => raise PackError("zip_pack APK: \{err}")
  }

  let ks_path = resolve_keystore(spec, tools.keytool)
  let final_apk = join_path(spec.out_dir, apk_name)
  let sign_env : Map[String, String] = {
    "XTOOL_KS_PASS": spec.keystore_pass,
    "XTOOL_KEY_PASS": spec.key_pass,
  }
  run_checked(
    tools.apksigner,
    [
      "sign",
      "--min-sdk-version",
      "\{spec.min_sdk}",
      "--ks",
      ks_path,
      "--ks-key-alias",
      spec.key_alias,
      "--ks-pass",
      "env:XTOOL_KS_PASS",
      "--key-pass",
      "env:XTOOL_KEY_PASS",
      "--out",
      final_apk,
      aligned_apk,
    ],
    env=sign_env,
  )
  |> ignore

  @CoreFfi.fs_remove_all(stage_dir) catch {
    _ => ()
  }

  let sha256 = @CoreFfi.sha256_file(final_apk) catch {
    err => raise PackError("sha256 '\{final_apk}': \{err}")
  }
  { artifact_path: final_apk, format: "android-apk", sha256, extra_files: [], }
}
