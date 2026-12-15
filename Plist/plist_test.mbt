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

///|
test "Plist binary bplist00 encode/decode round-trip, UTF-16 Unicode, dates, and data" {
  let dict : Map[String, @Plist.PlistValue] = {
    "CFBundleDisplayName": PString("Verx 工作室 🎨"),
    "CFBundleIdentifier": PString("com.opraying.verxstudio"),
    "LSRequiresIPhoneOS": PBool(true),
    "BuildNumber": PInt(42L),
    "NegInt": PInt(-123456L),
    "Scale": PReal("2.5"),
    "ReleasedAt": PDate("2026-12-15T12:00:00Z"),
    "RawToken": PData(@Plist.encode_base64(b"\xDE\xAD\xBE\xEF")),
    "UIDeviceFamily": PArray([PInt(1L), PInt(2L)]),
    "UIApplicationSceneManifest": PDict({
      "UIApplicationSupportsMultipleScenes": PBool(false),
    }),
  }
  let bin = @Plist.encode_binary_plist(PDict(dict))
  assert_eq(@Plist.detect_plist_format(bin), Binary)
  let info = @Plist.inspect_binary_plist(bin)
  assert_true(info.object_count > 10)
  let decoded = @Plist.parse_plist_dict_bytes(bin)
  assert_eq(decoded, dict)

  // Auto-detect XML bytes as well
  let xml_str = @Plist.render_plist_dict(dict)
  let xml_bytes = @utf8.encode(xml_str[:])
  assert_eq(@Plist.detect_plist_format(xml_bytes), Xml)
  let decoded_xml = @Plist.parse_plist_dict_bytes(xml_bytes)
  assert_eq(decoded_xml, dict)
}

///|
test "Plist rejects duplicate XML dict keys and malformed bplist00" {
  let dup_xml =
    #|<?xml version="1.0" encoding="UTF-8"?>
    #|<plist version="1.0"><dict><key>A</key><string>1</string><key>A</key><string>2</string></dict></plist>
  let r1 : Result[@Plist.PlistValue, @Plist.PlistError] = Ok(
    @Plist.parse_plist(dup_xml),
  ) catch {
    err => Err(err)
  }
  assert_true(r1 is Err(_))

  let r2 : Result[@Plist.PlistValue, @Plist.PlistError] = Ok(
    @Plist.parse_binary_plist(b"bplist00short"),
  ) catch {
    err => Err(err)
  }
  assert_true(r2 is Err(_))
}

///|
test "Plist parses CMS-wrapped .mobileprovision and validates wildcard bundle IDs" {
  let plist_xml =
    #|<?xml version="1.0" encoding="UTF-8"?>
    #|<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    #|<plist version="1.0"><dict>
    #|  <key>Name</key><string>Verx Dev Profile</string>
    #|  <key>UUID</key><string>11111111-2222-3333-4444-555555555555</string>
    #|  <key>TeamName</key><string>Opraying Inc.</string>
    #|  <key>TeamIdentifier</key><array><string>ABCDE12345</string></array>
    #|  <key>ExpirationDate</key><date>2027-06-01T00:00:00Z</date>
    #|  <key>ProvisionedDevices</key><array><string>00008110-0011223344556677</string></array>
    #|  <key>Entitlements</key><dict>
    #|    <key>application-identifier</key><string>ABCDE12345.com.opraying.*</string>
    #|    <key>get-task-allow</key><true/>
    #|  </dict>
    #|</dict></plist>
  let cms_bytes = b"\x30\x82\x05\x00\x06\x09CMS_HEADER" +
    @utf8.encode(plist_xml[:]) +
    b"\x00\x00CMS_SIGNATURE_TRAILER"
  let prof = @Plist.parse_mobileprovision(cms_bytes)
  assert_eq(prof.name, "Verx Dev Profile")
  assert_eq(prof.team_ids, ["ABCDE12345"])
  assert_eq(prof.app_id_pattern, "ABCDE12345.com.opraying.*")
  assert_eq(prof.provisioned_devices.length(), 1)
  assert_eq(prof.is_app_store(), false)
  assert_eq(prof.matches_bundle_id("com.opraying.verxstudio"), true)
  assert_eq(prof.matches_bundle_id("com.other.app"), false)
  // Wildcard profile application-identifier expands to concrete TEAMID.<bundle_id>
  assert_eq(
    prof.resolved_app_id("com.opraying.verxstudio"),
    "ABCDE12345.com.opraying.verxstudio",
  )
}

///|
test "Plist parses Int64::min_value and rejects 64-bit integer overflow" {
  let min_xml =
    #|<?xml version="1.0" encoding="UTF-8"?>
    #|<plist version="1.0"><dict><key>Min</key><integer>-9223372036854775808</integer><key>Max</key><integer>9223372036854775807</integer></dict></plist>
  let parsed = @Plist.parse_plist_dict(min_xml)
  assert_eq(parsed.get("Min"), Some(@Plist.PInt(-9223372036854775808L)))
  assert_eq(parsed.get("Max"), Some(@Plist.PInt(9223372036854775807L)))

  let overflow_xml =
    #|<?xml version="1.0" encoding="UTF-8"?>
    #|<plist version="1.0"><dict><key>TooBig</key><integer>99999999999999999999</integer></dict></plist>
  let r_over : Result[@Plist.PlistValue, @Plist.PlistError] = Ok(
    @Plist.parse_plist(overflow_xml),
  ) catch {
    err => Err(err)
  }
  assert_true(r_over is Err(_))
}
