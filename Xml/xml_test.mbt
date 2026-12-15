///|
test "XML round-trip parse, entities, attributes, comments, and doctype" {
  let src =
    #|<?xml version="1.0" encoding="UTF-8"?>
    #|<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    #|<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="com.opraying.app">
    #|  <!-- sample -->
    #|  <application android:label="A &amp; B &lt;Studio&gt;">
    #|    <meta-data android:name="k" android:value="v&#33;" />
    #|  </application>
    #|</manifest>
    #|
  let doc = @Xml.parse_xml(src)
  assert_true(doc.prolog.contains("version=\"1.0\""))
  assert_true(doc.doctype.contains("PLIST 1.0"))
  assert_eq(doc.root.name, "manifest")
  assert_eq(doc.root.attr("package"), Some("com.opraying.app"))
  guard doc.root.first_child("application") is Some(app) else {
    fail("expected application element")
  }
  assert_eq(app.attr("android:label"), Some("A & B <Studio>"))
  guard app.first_child("meta-data") is Some(meta) else {
    fail("expected meta-data")
  }
  assert_eq(meta.attr("android:value"), Some("v!"))

  let rendered = @Xml.render_xml(doc)
  let reparsed = @Xml.parse_xml(rendered)
  assert_eq(reparsed.root.attr("package"), Some("com.opraying.app"))
  assert_eq(
    reparsed.root
    .first_child("application")
    .bind(fn(a) { a.attr("android:label") }),
    Some("A & B <Studio>"),
  )
}

///|
test "XML rejects mismatched closing tag" {
  let bad = "<root><a></b></root>"
  let res : Result[@Xml.XmlDoc, @Xml.XmlError] = Ok(@Xml.parse_xml(bad)) catch {
    err => Err(err)
  }
  assert_true(res is Err(_))
}
