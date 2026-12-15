///|
/// Cross-platform pure-MoonBit Apple `.mobileprovision` / `.provisionprofile`
/// CMS envelope extractor and pre-flight validator (no macOS `security` tool required).

///|
#derive(Eq, Debug)
pub(all) struct ProvisionProfileInfo {
  name : String
  uuid : String
  team_name : String
  team_ids : Array[String]
  app_id_pattern : String
  expiration_date : String
  provisioned_devices : Array[String]
  provisions_all_devices : Bool
  entitlements : Map[String, PlistValue]
}

///|
fn find_bytes_subseq(data : Bytes, needle : Bytes, from : Int32) -> Int32? {
  let n = data.length()
  let m = needle.length()
  if m == 0 || from < 0 || from + m > n {
    return None
  }
  let limit = n - m
  let mut i = from
  while i <= limit {
    let mut matched = true
    for j in 0..<m {
      if data[i + j] != needle[j] {
        matched = false
        break
      }
    }
    if matched {
      return Some(i)
    }
    i += 1
  }
  None
}

///|
/// Extracts the embedded XML Property List from a CMS-signed `.mobileprovision`
/// or `.provisionprofile` file and decodes key profile metadata.
pub fn parse_mobileprovision(
  data : Bytes,
) -> ProvisionProfileInfo raise PlistError {
  let xml_start = match find_bytes_subseq(data, b"<?xml", 0) {
    Some(i) => i
    None =>
      match find_bytes_subseq(data, b"<plist", 0) {
        Some(i) => i
        None =>
          raise PlistError(
            "No embedded XML plist found in provisioning profile CMS payload",
          )
      }
  }
  let end_tag = b"</plist>"
  let end_idx = match find_bytes_subseq(data, end_tag, xml_start) {
    Some(i) => i + end_tag.length()
    None =>
      raise PlistError(
        "Unterminated </plist> inside provisioning profile CMS payload",
      )
  }
  let slice = Bytes::from_array(data[xml_start:end_idx].to_array()[:])
  let dict = parse_plist_dict_bytes(slice)
  let name = match dict.get("Name") {
    Some(PString(s)) => s
    _ => ""
  }
  let uuid = match dict.get("UUID") {
    Some(PString(s)) => s
    _ => ""
  }
  let team_name = match dict.get("TeamName") {
    Some(PString(s)) => s
    _ => ""
  }
  let team_ids : Array[String] = []
  if dict.get("TeamIdentifier") is Some(PArray(items)) {
    for item in items {
      if item is PString(s) {
        team_ids.push(s)
      }
    }
  }
  let expiration_date = match dict.get("ExpirationDate") {
    Some(PDate(s)) => s
    Some(PString(s)) => s
    _ => ""
  }
  let provisioned_devices : Array[String] = []
  if dict.get("ProvisionedDevices") is Some(PArray(items)) {
    for item in items {
      if item is PString(s) {
        provisioned_devices.push(s)
      }
    }
  }
  let provisions_all_devices = match dict.get("ProvisionsAllDevices") {
    Some(PBool(b)) => b
    _ => false
  }
  let entitlements : Map[String, PlistValue] = match dict.get("Entitlements") {
    Some(PDict(m)) => m
    _ => Map([])
  }
  let app_id_pattern = match entitlements.get("application-identifier") {
    Some(PString(s)) => s
    _ =>
      match entitlements.get("com.apple.application-identifier") {
        Some(PString(s)) => s
        _ => ""
      }
  }
  {
    name,
    uuid,
    team_name,
    team_ids,
    app_id_pattern,
    expiration_date,
    provisioned_devices,
    provisions_all_devices,
    entitlements,
  }
}

///|
/// Returns true if `bundle_id` matches the profile's `application-identifier`
/// pattern (stripping the leading `<TEAMID>.` prefix and supporting `*` wildcards).
pub fn ProvisionProfileInfo::matches_bundle_id(
  self : ProvisionProfileInfo,
  bundle_id : String,
) -> Bool {
  let pat_full = self.app_id_pattern.trim().to_owned()
  if pat_full.is_empty() {
    return false
  }
  let pat = match pat_full.find(".") {
    Some(dot) =>
      pat_full.clamped_view(start=dot + 1, end=pat_full.length()).to_owned()
    None => pat_full
  }
  if pat == "*" || pat == bundle_id {
    return true
  }
  if pat.has_suffix(".*") {
    let prefix = pat.clamped_view(start=0, end=pat.length() - 1).to_owned()
    return bundle_id.has_prefix(prefix)
  }
  false
}

///|
/// Expands wildcard `application-identifier` (`TEAMID.*` or `TEAMID.com.foo.*`)
/// to the concrete `TEAMID.<bundle_id>` required by Apple device codesigning.
pub fn ProvisionProfileInfo::resolved_app_id(
  self : ProvisionProfileInfo,
  bundle_id : String,
) -> String {
  let pat_full = self.app_id_pattern.trim().to_owned()
  match pat_full.find(".") {
    Some(dot) => {
      let team = pat_full.clamped_view(start=0, end=dot).to_owned()
      let pat = pat_full
        .clamped_view(start=dot + 1, end=pat_full.length())
        .to_owned()
      if pat.has_suffix("*") && !team.is_empty() {
        "\{team}.\{bundle_id}"
      } else {
        pat_full
      }
    }
    None => pat_full
  }
}

///|
/// Returns true when the profile targets App Store / TestFlight distribution
/// (neither device-list limited nor enterprise `ProvisionsAllDevices`).
pub fn ProvisionProfileInfo::is_app_store(self : ProvisionProfileInfo) -> Bool {
  self.provisioned_devices.is_empty() && !self.provisions_all_devices
}
