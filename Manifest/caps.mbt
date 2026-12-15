///|
/// Capability SSOT mapper: translates `[capabilities]` into `opraying/caps` names
/// and OS-native manifest/entitlement/permission declarations across 5 targets.

///|
#derive(Debug, Eq)
pub(all) struct CapabilityMappings {
  apple_plist_keys : Map[String, String]
  apple_entitlements : Map[String, @Plist.PlistValue]
  android_permissions : Array[String]
  android_optional_features : Array[String]
  windows_capabilities : Array[String]
  flatpak_args : Array[String]
  mbt_cap_names : Array[String]
  missing_reasons : Array[String]
}

///|
let known_capabilities : Array[String] = [
  "network.client", "network.server", "network.local", "fs.user_selected", "camera",
  "microphone", "recorder", "screen_recording", "photos", "bluetooth", "location",
  "nfc", "notifications", "secrets", "clipboard",
]

///|
fn is_known_capability(cap : String) -> Bool {
  for known in known_capabilities {
    if known == cap {
      return true
    }
  }
  false
}

///|
fn push_unique(arr : Array[String], val : String) -> Unit {
  for existing in arr {
    if existing == val {
      return
    }
  }
  arr.push(val)
}

///|
fn reason_or(
  reasons : Map[String, String],
  cap : String,
  fallback : String,
  missing_reasons : Array[String],
) -> String {
  match reasons.get(cap) {
    Some(r) =>
      if r.trim().to_owned().length() > 0 {
        r.trim().to_owned()
      } else {
        push_unique(missing_reasons, cap)
        fallback
      }
    None => {
      push_unique(missing_reasons, cap)
      fallback
    }
  }
}

///|
pub fn map_capabilities(
  allow : Array[String],
  reasons : Map[String, String],
) -> CapabilityMappings raise ManifestError {
  for cap, _ in reasons {
    if !is_known_capability(cap) {
      raise unknown_key_error("capabilities.reasons", cap, known_capabilities)
    }
  }
  let apple_plist_keys : Map[String, String] = Map([])
  let apple_entitlements : Map[String, @Plist.PlistValue] = Map([])
  let android_permissions : Array[String] = []
  let android_optional_features : Array[String] = []
  let windows_capabilities : Array[String] = []
  let flatpak_args : Array[String] = []
  let mbt_cap_names : Array[String] = []
  let missing_reasons : Array[String] = []
  for cap in allow {
    if !is_known_capability(cap) {
      raise match suggest_closest_key(cap, known_capabilities) {
        Some(best) =>
          ManifestError(
            "Unknown capability '\{cap}' in [capabilities].allow; did you mean '\{best}'?",
          )
        None => {
          let allowed = known_capabilities.join(", ")
          ManifestError(
            "Unknown capability '\{cap}' in [capabilities].allow (known: \{allowed})",
          )
        }
      }
    }
    push_unique(mbt_cap_names, cap)
    match cap {
      "network.client" => {
        apple_entitlements["com.apple.security.network.client"] = PBool(true)
        push_unique(android_permissions, "android.permission.INTERNET")
        push_unique(
          android_permissions, "android.permission.ACCESS_NETWORK_STATE",
        )
        push_unique(windows_capabilities, "internetClient")
        push_unique(flatpak_args, "--share=network")
      }
      "network.server" => {
        apple_entitlements["com.apple.security.network.server"] = PBool(true)
        push_unique(android_permissions, "android.permission.INTERNET")
        push_unique(windows_capabilities, "privateNetworkClientServer")
        push_unique(flatpak_args, "--share=network")
      }
      "network.local" => {
        apple_plist_keys["NSLocalNetworkUsageDescription"] = reason_or(
          reasons, "network.local", "This app discovers and connects to devices on your local network.",
          missing_reasons,
        )
        apple_entitlements["com.apple.security.network.client"] = PBool(true)
        push_unique(android_permissions, "android.permission.INTERNET")
        push_unique(android_permissions, "android.permission.ACCESS_WIFI_STATE")
        push_unique(
          android_permissions, "android.permission.CHANGE_WIFI_MULTICAST_STATE",
        )
        push_unique(windows_capabilities, "privateNetworkClientServer")
        push_unique(flatpak_args, "--share=network")
      }
      "fs.user_selected" => {
        apple_entitlements["com.apple.security.files.user-selected.read-write"] = PBool(
          true,
        )
        if reasons.get("fs.user_selected") is Some(desc) &&
          !desc.trim().is_empty() {
          apple_plist_keys["NSDocumentsFolderUsageDescription"] = desc
            .trim()
            .to_owned()
        }
        push_unique(windows_capabilities, "uap:documentsLibrary")
        push_unique(
          flatpak_args, "--talk-name=org.freedesktop.portal.FileChooser",
        )
      }
      "camera" => {
        apple_plist_keys["NSCameraUsageDescription"] = reason_or(
          reasons, "camera", "This app requires access to the camera.", missing_reasons,
        )
        apple_entitlements["com.apple.security.device.camera"] = PBool(true)
        push_unique(android_permissions, "android.permission.CAMERA")
        push_unique(android_optional_features, "android.hardware.camera")
        push_unique(windows_capabilities, "device:webcam")
        push_unique(flatpak_args, "--talk-name=org.freedesktop.portal.Camera")
      }
      "microphone" => {
        apple_plist_keys["NSMicrophoneUsageDescription"] = reason_or(
          reasons, "microphone", "This app requires access to the microphone.", missing_reasons,
        )
        apple_entitlements["com.apple.security.device.audio-input"] = PBool(
          true,
        )
        push_unique(android_permissions, "android.permission.RECORD_AUDIO")
        push_unique(android_optional_features, "android.hardware.microphone")
        push_unique(windows_capabilities, "device:microphone")
        push_unique(flatpak_args, "--socket=pulseaudio")
      }
      "recorder" => {
        apple_plist_keys["NSScreenCaptureUsageDescription"] = reason_or(
          reasons, "recorder", "This app requires screen and audio recording access.",
          missing_reasons,
        )
        apple_entitlements["com.apple.security.device.audio-input"] = PBool(
          true,
        )
        push_unique(android_permissions, "android.permission.RECORD_AUDIO")
        push_unique(
          android_permissions, "android.permission.FOREGROUND_SERVICE",
        )
        push_unique(
          android_permissions, "android.permission.FOREGROUND_SERVICE_MEDIA_PROJECTION",
        )
        push_unique(android_optional_features, "android.hardware.microphone")
        push_unique(
          flatpak_args, "--talk-name=org.freedesktop.portal.ScreenCast",
        )
      }
      "screen_recording" => {
        apple_plist_keys["NSScreenCaptureUsageDescription"] = reason_or(
          reasons, "screen_recording", "This app requires screen recording access.",
          missing_reasons,
        )
        push_unique(
          android_permissions, "android.permission.FOREGROUND_SERVICE",
        )
        push_unique(
          android_permissions, "android.permission.FOREGROUND_SERVICE_MEDIA_PROJECTION",
        )
        push_unique(
          flatpak_args, "--talk-name=org.freedesktop.portal.ScreenCast",
        )
      }
      "photos" => {
        let desc = reason_or(
          reasons, "photos", "This app accesses your photo library.", missing_reasons,
        )
        apple_plist_keys["NSPhotoLibraryUsageDescription"] = desc
        apple_plist_keys["NSPhotoLibraryAddUsageDescription"] = desc
        push_unique(android_permissions, "android.permission.READ_MEDIA_IMAGES")
        push_unique(windows_capabilities, "uap:picturesLibrary")
      }
      "bluetooth" => {
        apple_plist_keys["NSBluetoothAlwaysUsageDescription"] = reason_or(
          reasons, "bluetooth", "This app uses Bluetooth to connect to nearby devices.",
          missing_reasons,
        )
        apple_entitlements["com.apple.security.device.bluetooth"] = PBool(true)
        push_unique(android_permissions, "android.permission.BLUETOOTH_CONNECT")
        push_unique(android_permissions, "android.permission.BLUETOOTH_SCAN")
        push_unique(android_optional_features, "android.hardware.bluetooth")
        push_unique(windows_capabilities, "device:bluetooth")
        push_unique(flatpak_args, "--allow=bluetooth")
      }
      "location" => {
        apple_plist_keys["NSLocationWhenInUseUsageDescription"] = reason_or(
          reasons, "location", "This app uses your location.", missing_reasons,
        )
        apple_entitlements["com.apple.security.personal-information.location"] = PBool(
          true,
        )
        push_unique(
          android_permissions, "android.permission.ACCESS_FINE_LOCATION",
        )
        push_unique(
          android_permissions, "android.permission.ACCESS_COARSE_LOCATION",
        )
        push_unique(android_optional_features, "android.hardware.location.gps")
        push_unique(windows_capabilities, "device:location")
        push_unique(flatpak_args, "--talk-name=org.freedesktop.portal.Location")
      }
      "nfc" => {
        apple_plist_keys["NFCReaderUsageDescription"] = reason_or(
          reasons, "nfc", "This app uses NFC to scan tags.", missing_reasons,
        )
        apple_entitlements["com.apple.developer.nfc.readersession.formats"] = PArray([
            PString("NDEF"),
            PString("TAG"),
          ],
        )
        push_unique(android_permissions, "android.permission.NFC")
        push_unique(android_optional_features, "android.hardware.nfc")
        push_unique(windows_capabilities, "device:proximity")
      }
      "notifications" => {
        push_unique(
          android_permissions, "android.permission.POST_NOTIFICATIONS",
        )
        push_unique(
          flatpak_args, "--talk-name=org.freedesktop.portal.Notification",
        )
      }
      "secrets" =>
        push_unique(flatpak_args, "--talk-name=org.freedesktop.portal.Secret")
      "clipboard" =>
        if reasons.get("clipboard") is Some(desc) && !desc.trim().is_empty() {
          apple_plist_keys["NSPasteboardUsageDescription"] = desc
            .trim()
            .to_owned()
        }
      _ => ()
    }
  }
  {
    apple_plist_keys,
    apple_entitlements,
    android_permissions,
    android_optional_features,
    windows_capabilities,
    flatpak_args,
    mbt_cap_names,
    missing_reasons,
  }
}
