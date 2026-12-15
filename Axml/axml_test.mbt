///|
test "Axml encode -> parse -> inspect_android_manifest round-trip" {
  let android_ns = "http://schemas.android.com/apk/res/android"
  let strings = [
    android_ns, "android", "manifest", "package", "dev.opraying.demo", "versionCode",
    "versionName", "1.0.0", "uses-sdk", "minSdkVersion", "targetSdkVersion", "uses-permission",
    "name", "android.permission.INTERNET", "application", "supportsRtl", "activity",
    "mbt.runtime.MbtActivity", "intent-filter", "action", "android.intent.action.MAIN",
    "category", "android.intent.category.LAUNCHER",
  ]
  let pool : @Axml.StringPool = { encoding: Utf8, strings, styles: b"", }
  let nodes : Array[@Axml.XmlNode] = [
    // 0: manifest
    {
      line: 1,
      ns: None,
      name: "manifest",
      attributes: [
        {
          ns: None,
          name: "package",
          raw_value: Some("dev.opraying.demo"),
          value_type: String,
          res0: b'\x00',
          raw_data: 4U,
          line: 1,
        },
        {
          ns: Some(android_ns),
          name: "versionCode",
          raw_value: None,
          value_type: IntDec,
          res0: b'\x00',
          raw_data: 1U,
          line: 1,
        },
        {
          ns: Some(android_ns),
          name: "versionName",
          raw_value: Some("1.0.0"),
          value_type: String,
          res0: b'\x00',
          raw_data: 7U,
          line: 1,
        },
      ],
      children: [1, 2, 3],
      parent: None,
      chunk: StartElement,
    },
    // 1: uses-sdk
    {
      line: 2,
      ns: None,
      name: "uses-sdk",
      attributes: [
        {
          ns: Some(android_ns),
          name: "minSdkVersion",
          raw_value: None,
          value_type: IntDec,
          res0: b'\x00',
          raw_data: 26U,
          line: 2,
        },
        {
          ns: Some(android_ns),
          name: "targetSdkVersion",
          raw_value: None,
          value_type: IntDec,
          res0: b'\x00',
          raw_data: 35U,
          line: 2,
        },
      ],
      children: [],
      parent: Some(0),
      chunk: StartElement,
    },
    // 2: uses-permission
    {
      line: 3,
      ns: None,
      name: "uses-permission",
      attributes: [
        {
          ns: Some(android_ns),
          name: "name",
          raw_value: Some("android.permission.INTERNET"),
          value_type: String,
          res0: b'\x00',
          raw_data: 13U,
          line: 3,
        },
      ],
      children: [],
      parent: Some(0),
      chunk: StartElement,
    },
    // 3: application
    {
      line: 4,
      ns: None,
      name: "application",
      attributes: [
        {
          ns: Some(android_ns),
          name: "supportsRtl",
          raw_value: None,
          value_type: IntBoolean,
          res0: b'\x00',
          raw_data: 0xFFFFFFFFU,
          line: 4,
        },
      ],
      children: [4],
      parent: Some(0),
      chunk: StartElement,
    },
    // 4: activity
    {
      line: 5,
      ns: None,
      name: "activity",
      attributes: [
        {
          ns: Some(android_ns),
          name: "name",
          raw_value: Some("mbt.runtime.MbtActivity"),
          value_type: String,
          res0: b'\x00',
          raw_data: 17U,
          line: 5,
        },
      ],
      children: [5],
      parent: Some(3),
      chunk: StartElement,
    },
    // 5: intent-filter
    {
      line: 6,
      ns: None,
      name: "intent-filter",
      attributes: [],
      children: [6, 7],
      parent: Some(4),
      chunk: StartElement,
    },
    // 6: action MAIN
    {
      line: 7,
      ns: None,
      name: "action",
      attributes: [
        {
          ns: Some(android_ns),
          name: "name",
          raw_value: Some("android.intent.action.MAIN"),
          value_type: String,
          res0: b'\x00',
          raw_data: 20U,
          line: 7,
        },
      ],
      children: [],
      parent: Some(5),
      chunk: StartElement,
    },
    // 7: category LAUNCHER
    {
      line: 8,
      ns: None,
      name: "category",
      attributes: [
        {
          ns: Some(android_ns),
          name: "name",
          raw_value: Some("android.intent.category.LAUNCHER"),
          value_type: String,
          res0: b'\x00',
          raw_data: 22U,
          line: 8,
        },
      ],
      children: [],
      parent: Some(5),
      chunk: StartElement,
    },
  ]
  let doc : @Axml.AxmlDoc = { pool, nodes, roots: [0], resource_map: [], }
  let encoded = @Axml.encode(doc)
  let summary = @Axml.inspect_android_manifest(encoded)
  assert_eq(summary.package_id, "dev.opraying.demo")
  assert_eq(summary.version_code, Some(1))
  assert_eq(summary.version_name, "1.0.0")
  assert_eq(summary.min_sdk, Some(26))
  assert_eq(summary.target_sdk, Some(35))
  assert_eq(summary.permissions, ["android.permission.INTERNET"])
  assert_eq(summary.activities, ["mbt.runtime.MbtActivity"])
  assert_eq(summary.has_main_launcher, true)
  assert_eq(summary.supports_rtl, Some(true))
}
