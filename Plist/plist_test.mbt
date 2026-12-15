///|
test "Plist round-trip parse, nested UIApplicationSceneManifest, and deep merge" {
  let base : Map[String, @Plist.PlistValue] = {
    "CFBundleIdentifier": PString("com.opraying.verxstudio"),
    "LSRequiresIPhoneOS": PBool(true),
    "UIDeviceFamily": PArray([PInt(1L), PInt(2L)]),
    "UIApplicationSceneManifest": PDict({
      "UIApplicationSupportsMultipleScenes": PBool(false),
      "UISceneConfigurations": PDict({
        "UIWindowSceneSessionRoleApplication": PArray([
          PDict({
            "UISceneConfigurationName": PString("Default Configuration"),
            "UISceneDelegateClassName": PString("VerxStudioIOSSceneDelegate"),
          }),
        ]),
      }),
    }),
    "NSAppTransportSecurity": PDict({ "NSAllowsLocalNetworking": PBool(true) }),
  }
  let xml = @Plist.render_plist_dict(base)
  assert_true(xml.contains("<!DOCTYPE plist"))
  assert_true(xml.contains("VerxStudioIOSSceneDelegate"))
  let parsed = @Plist.parse_plist_dict(xml)
  assert_eq(parsed, base)

  let overlay : Map[String, @Plist.PlistValue] = {
    "NSAppTransportSecurity": PDict({ "NSAllowsArbitraryLoads": PBool(true) }),
    "UIStatusBarHidden": PBool(true),
  }
  let merged = @Plist.merge_plist_dict(parsed, overlay)
  match merged.get("NSAppTransportSecurity") {
    Some(PDict(ats)) => {
      assert_eq(ats.get("NSAllowsLocalNetworking"), Some(PBool(true)))
      assert_eq(ats.get("NSAllowsArbitraryLoads"), Some(PBool(true)))
    }
    _ => fail("expected merged NSAppTransportSecurity dict")
  }
  assert_eq(merged.get("UIStatusBarHidden"), Some(PBool(true)))
}

///|
test "Plist supports Apple array entitlements (NFC formats)" {
  let ent : Map[String, @Plist.PlistValue] = {
    "com.apple.developer.nfc.readersession.formats": PArray([
      PString("NDEF"),
      PString("TAG"),
    ]),
    "com.apple.security.device.audio-input": PBool(true),
  }
  let xml = @Plist.render_plist_dict(ent)
  let reparsed = @Plist.parse_plist_dict(xml)
  assert_eq(reparsed, ent)
}
