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
