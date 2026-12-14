///|
#derive(Debug)
pub(all) struct IconGenerateSpec {
  src_png : String
  ico_path : String?
  icns_path : String?
  android_res_dir : String?
  web_dir : String?
  ios_icon_dir : String?
  msix_icon_dir : String?
  linux_icon_256_path : String?
}

///|
pub fn IconGenerateSpec::new(
  src_png~ : String,
  ico_path~ : String? = None,
  icns_path~ : String? = None,
  android_res_dir~ : String? = None,
  web_dir~ : String? = None,
  ios_icon_dir~ : String? = None,
  msix_icon_dir~ : String? = None,
  linux_icon_256_path~ : String? = None,
) -> IconGenerateSpec {
  {
    src_png,
    ico_path,
    icns_path,
    android_res_dir,
    web_dir,
    ios_icon_dir,
    msix_icon_dir,
    linux_icon_256_path,
  }
}

///|
pub fn generate_icons(spec : IconGenerateSpec) -> Array[String] raise PackError {
  if spec.src_png.is_empty() {
    raise PackError("icon src_png must not be empty")
  }
  let src_exists = @CoreFfi.fs_is_file(spec.src_png) catch {
    err => raise PackError("check icon src_png '\{spec.src_png}': \{err}")
  }
  if !src_exists {
    raise PackError("icon src_png not found: '\{spec.src_png}'")
  }
  let obj : Map[String, Json] = { "src_png": Json::string(spec.src_png) }
  if spec.ico_path is Some(p) && !p.is_empty() {
    obj["ico_path"] = Json::string(p)
  }
  if spec.icns_path is Some(p) && !p.is_empty() {
    obj["icns_path"] = Json::string(p)
  }
  if spec.android_res_dir is Some(p) && !p.is_empty() {
    obj["android_res_dir"] = Json::string(p)
  }
  if spec.web_dir is Some(p) && !p.is_empty() {
    obj["web_dir"] = Json::string(p)
  }
  if spec.ios_icon_dir is Some(p) && !p.is_empty() {
    obj["ios_icon_dir"] = Json::string(p)
  }
  if spec.msix_icon_dir is Some(p) && !p.is_empty() {
    obj["msix_icon_dir"] = Json::string(p)
  }
  if spec.linux_icon_256_path is Some(p) && !p.is_empty() {
    obj["linux_icon_256_path"] = Json::string(p)
  }
  @CoreFfi.icon_generate(Json::object(obj).stringify()) catch {
    err => raise PackError("icon_generate: \{err}")
  }
}
