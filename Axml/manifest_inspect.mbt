///|
/// High-level Android binary `AndroidManifest.xml` inspector built on top of `Axml`.
/// Enables `mx check` to audit compiled `.apk` manifests in pure MoonBit without `aapt2`.

///|
pub impl Show for AxmlError with fn output(self, logger) {
  logger.write_string(self.to_repr().to_string())
}

///|
#derive(Eq, Debug)
pub(all) struct AndroidManifestSummary {
  package_id : String
  version_code : Int32?
  version_name : String
  min_sdk : Int32?
  target_sdk : Int32?
  permissions : Array[String]
  activities : Array[String]
  has_main_launcher : Bool
  supports_rtl : Bool?
}

///|
fn attr_text(doc : AxmlDoc, table : ResTable?, attr : XmlAttribute) -> String {
  match table {
    Some(t) => resolve_attr_value(doc, t, attr).text
    None =>
      match attr.raw_value {
        Some(s) => s
        None =>
          match attr.value_type {
            String =>
              doc.string_at(attr.raw_data.reinterpret_as_int()) catch {
                _ => ""
              }
            IntDec => attr.raw_data.reinterpret_as_int().to_string()
            IntHex => "0x\{attr.raw_data}"
            IntBoolean => if attr.raw_data != 0U { "true" } else { "false" }
            _ => ""
          }
      }
  }
}

///|
fn attr_int(attr : XmlAttribute) -> Int32? {
  match attr.value_type {
    IntDec | IntHex => Some(attr.raw_data.reinterpret_as_int())
    _ => None
  }
}

///|
fn attr_bool(attr : XmlAttribute) -> Bool? {
  match attr.value_type {
    IntBoolean => Some(attr.raw_data != 0U)
    IntDec => Some(attr.raw_data != 0U)
    _ => None
  }
}

///|
fn find_attr(node : XmlNode, name : String) -> XmlAttribute? {
  for a in node.attributes {
    if a.name == name {
      return Some(a)
    }
  }
  None
}

///|
fn activity_is_main_launcher(
  doc : AxmlDoc,
  table : ResTable?,
  act_node : XmlNode,
) -> Bool {
  for cid in act_node.children {
    if cid < 0 || cid >= doc.nodes.length() {
      continue
    }
    let child = doc.nodes[cid]
    if child.name != "intent-filter" {
      continue
    }
    let mut has_main = false
    let mut has_launcher = false
    for gcid in child.children {
      if gcid < 0 || gcid >= doc.nodes.length() {
        continue
      }
      let gc = doc.nodes[gcid]
      if gc.name == "action" {
        if find_attr(gc, "name") is Some(a) &&
          attr_text(doc, table, a) == "android.intent.action.MAIN" {
          has_main = true
        }
      } else if gc.name == "category" {
        if find_attr(gc, "name") is Some(a) &&
          attr_text(doc, table, a) == "android.intent.category.LAUNCHER" {
          has_launcher = true
        }
      }
    }
    if has_main && has_launcher {
      return true
    }
  }
  false
}

///|
/// Decodes a compiled binary `AndroidManifest.xml` (and optional `resources.arsc`)
/// into a structured `AndroidManifestSummary`.
pub fn inspect_android_manifest(
  axml_bytes : Bytes,
  arsc_bytes~ : Bytes? = None,
) -> AndroidManifestSummary raise AxmlError {
  let doc = parse(axml_bytes)
  let table : ResTable? = match arsc_bytes {
    Some(b) => Some(parse_arsc(b)) catch { _ => None }
    None => None
  }
  let mut package_id = ""
  let mut version_code : Int32? = None
  let mut version_name = ""
  let mut min_sdk : Int32? = None
  let mut target_sdk : Int32? = None
  let permissions : Array[String] = []
  let activities : Array[String] = []
  let mut has_main_launcher = false
  let mut supports_rtl : Bool? = None

  for node in doc.nodes {
    match node.name {
      "manifest" => {
        if find_attr(node, "package") is Some(a) {
          package_id = attr_text(doc, table, a)
        }
        if find_attr(node, "versionCode") is Some(a) {
          version_code = attr_int(a)
        }
        if find_attr(node, "versionName") is Some(a) {
          version_name = attr_text(doc, table, a)
        }
      }
      "uses-sdk" => {
        if find_attr(node, "minSdkVersion") is Some(a) {
          min_sdk = attr_int(a)
        }
        if find_attr(node, "targetSdkVersion") is Some(a) {
          target_sdk = attr_int(a)
        }
      }
      "uses-permission" =>
        if find_attr(node, "name") is Some(a) {
          let p = attr_text(doc, table, a)
          if !p.is_empty() {
            permissions.push(p)
          }
        }
      "application" =>
        if find_attr(node, "supportsRtl") is Some(a) {
          supports_rtl = attr_bool(a)
        }
      "activity" => {
        if find_attr(node, "name") is Some(a) {
          let act = attr_text(doc, table, a)
          if !act.is_empty() {
            activities.push(act)
          }
        }
        if activity_is_main_launcher(doc, table, node) {
          has_main_launcher = true
        }
      }
      _ => ()
    }
  }
  {
    package_id,
    version_code,
    version_name,
    min_sdk,
    target_sdk,
    permissions,
    activities,
    has_main_launcher,
    supports_rtl,
  }
}
