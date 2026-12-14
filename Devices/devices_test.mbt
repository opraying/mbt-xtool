///|
test "parse_adb_devices_output parses connected, emulator, offline, unauthorized rows" {
  let sample =
    #|* daemon not running; starting now at tcp:5037
    #|* daemon started successfully
    #|List of devices attached
    #|emulator-5554          device product:sdk_gphone64_arm64 model:sdk_gphone64_arm64 device:emu64a transport_id:1
    #|0A1B2C3D4E             device usb:1-1 product:oriole model:Pixel_6 device:oriole transport_id:2
    #|192.168.1.50:5555      offline transport_id:3
    #|ABC123                 unauthorized usb:1-2 transport_id:4
    #|
  let parsed = @Devices.parse_adb_devices_output(sample)
  assert_eq(parsed.length(), 4)

  assert_eq(parsed[0].id, "emulator-5554")
  assert_eq(parsed[0].name, "sdk gphone64 arm64")
  assert_eq(parsed[0].platform, "android")
  assert_eq(parsed[0].kind, "emulator")
  assert_eq(parsed[0].state, "ready")
  assert_eq(parsed[0].arch, "arm64")

  assert_eq(parsed[1].id, "0A1B2C3D4E")
  assert_eq(parsed[1].name, "Pixel 6")
  assert_eq(parsed[1].kind, "device")
  assert_eq(parsed[1].state, "ready")

  assert_eq(parsed[2].id, "192.168.1.50:5555")
  assert_eq(parsed[2].state, "offline")

  assert_eq(parsed[3].id, "ABC123")
  assert_eq(parsed[3].state, "unauthorized")
}

///|
test "parse_simctl_devices_json parses booted simulators and skips unavailable" {
  let sample =
    #|{
    #|  "devices" : {
    #|    "com.apple.CoreSimulator.SimRuntime.iOS-27-2" : [
    #|      {
    #|        "udid" : "D72F6F8A-5BEB-46C4-B558-D13797A247EA",
    #|        "isAvailable" : true,
    #|        "state" : "Booted",
    #|        "name" : "iPhone 18 Pro"
    #|      },
    #|      {
    #|        "udid" : "DEAD-BEEF",
    #|        "isAvailable" : false,
    #|        "state" : "Shutdown",
    #|        "name" : "Broken Sim"
    #|      }
    #|    ],
    #|    "com.apple.CoreSimulator.SimRuntime.xrOS-27-2" : [
    #|      {
    #|        "udid" : "VISION-001",
    #|        "isAvailable" : true,
    #|        "state" : "Booted",
    #|        "name" : "Apple Vision Pro"
    #|      }
    #|    ]
    #|  }
    #|}
  let parsed = @Devices.parse_simctl_devices_json(sample)
  assert_eq(parsed.length(), 2)
  assert_eq(parsed[0].id, "D72F6F8A-5BEB-46C4-B558-D13797A247EA")
  assert_eq(parsed[0].name, "iPhone 18 Pro")
  assert_eq(parsed[0].platform, "ios")
  assert_eq(parsed[0].kind, "simulator")
  assert_eq(parsed[0].state, "booted")

  assert_eq(parsed[1].id, "VISION-001")
  assert_eq(parsed[1].platform, "visionos")
  assert_eq(@Devices.parse_simctl_devices_json("not json"), [])
}

///|
test "parse_devicectl_output parses physical devices and skips simulated/unavailable" {
  let sample =
    #|Name                           Hostname   Identifier                                    State                Model                                            Reality
    #|----------------------------   --------   -------------------------------------------   ------------------   ----------------------------------------------   ---------
    #|Kee X                                     00008101-001958EC3E9A001E (UDID)              available (paired)   iPhone 12 Pro Max (iPhone13,4)                   physical
    #|iPhone 18 Pro                             D72F6F8A-5BEB-46C4-B558-D13797A247EA (UDID)   connected            iPhone 18 Pro (iPhone19,2)                       simulated
    #|Offline Phone                             00008140-000A61AE3403801C (UDID)              unavailable          iPhone17,3                                       physical
    #|
  let parsed = @Devices.parse_devicectl_output(sample)
  assert_eq(parsed.length(), 1)
  assert_eq(parsed[0].id, "00008101-001958EC3E9A001E")
  assert_eq(parsed[0].name, "Kee X")
  assert_eq(parsed[0].platform, "ios")
  assert_eq(parsed[0].kind, "device")
  assert_eq(parsed[0].state, "paired")
  assert_eq(parsed[0].arch, "arm64")
}

///|
test "format_devices_text and format_devices_json" {
  let devs : Array[@Devices.DeviceInfo] = [
    {
      id: "macos-arm64",
      name: "Local macOS (arm64)",
      platform: "macos",
      kind: "desktop",
      state: "ready",
      arch: "arm64",
    },
    {
      id: "web",
      name: "Web Browser (WASM/JS)",
      platform: "web",
      kind: "web",
      state: "ready",
      arch: "wasm32",
    },
  ]
  let text = @Devices.format_devices_text(devs)
  assert_true(text.contains("mbt-xtool devices (2)"))
  assert_true(text.contains("[ready] macos-arm64 (desktop, macos/arm64)"))
  assert_true(text.contains("[ready] web (web, web/wasm32)"))

  let json_str = @Devices.format_devices_json(devs)
  assert_true(@json.valid(json_str))
  match @json.parse(json_str) {
    Object(root) => {
      assert_eq(root.get("count"), Some(Json::number(2.0)))
      match root.get("devices") {
        Some(Array(arr)) => assert_eq(arr.length(), 2)
        _ => fail("expected devices array")
      }
    }
    _ => fail("expected JSON object")
  }
}

///|
async test "list_devices returns desktop host and web target" {
  let devs = @Devices.list_devices()
  assert_true(devs.length() >= 2)
  let mut has_desktop = false
  let mut has_web = false
  for d in devs {
    if d.kind == "desktop" && d.state == "ready" {
      has_desktop = true
    }
    if d.id == "web" && d.kind == "web" && d.state == "ready" {
      has_web = true
    }
  }
  assert_true(has_desktop)
  assert_true(has_web)
}
