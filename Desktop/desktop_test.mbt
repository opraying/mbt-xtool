///|
test "Desktop .desktop round-trip parse and render" {
  let doc = @Desktop.DesktopFile::new([
    {
      name: "Desktop Entry",
      entries: [
        ("Type", "Application"),
        ("Version", "1.0"),
        ("Name", "O11y Playground"),
        ("Exec", "o11y-playground"),
        ("Categories", "Development;"),
        ("StartupWMClass", "o11y-playground"),
      ],
    },
  ])
  let rendered = @Desktop.render_desktop(doc)
  let reparsed = @Desktop.parse_desktop(rendered)
  assert_eq(reparsed, doc)
  assert_eq(reparsed.get("Desktop Entry", "Exec"), Some("o11y-playground"))
}

///|
test "Desktop tolerates BOM, CRLF, comments, and supports set()" {
  let raw = "\u{FEFF}; comment\r\n# another\r\n[Desktop Entry]\r\nName = Demo App\r\nExec = demo --flag=1\r\n"
  let parsed = @Desktop.parse_desktop(raw)
  assert_eq(parsed.get("Desktop Entry", "Name"), Some("Demo App"))
  assert_eq(parsed.get("Desktop Entry", "Exec"), Some("demo --flag=1"))
  let updated = parsed
    .set("Desktop Entry", "Name", "Updated App")
    .set("Desktop Action Open", "Name", "Open")
  assert_eq(updated.get("Desktop Entry", "Name"), Some("Updated App"))
  assert_eq(updated.get("Desktop Action Open", "Name"), Some("Open"))
}
