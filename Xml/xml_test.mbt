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

///|
test "XML W3C 1.0 conformance: BOM, CR escape, whitespace leaf, duplicate attr, bad refs" {
  // UTF-8 BOM + CRLF normalization + whitespace-only leaf preserved + CR round-trip
  let src = "\u{FEFF}<root>\r\n  <space>   </space>\r\n  <cr>a&#13;b</cr>\r\n  <ml>line1\r\nline2</ml>\r\n</root>\r\n"
  let doc = @Xml.parse_xml(src)
  assert_eq(
    doc.root.first_child("ml").map(fn(e) { e.text_content() }),
    Some("line1\nline2"),
  )
  assert_eq(
    doc.root.first_child("space").map(fn(e) { e.text_content() }),
    Some("   "),
  )
  assert_eq(
    doc.root.first_child("cr").map(fn(e) { e.text_content() }),
    Some("a\rb"),
  )
  let rendered = @Xml.render_xml(doc)
  assert_true(rendered.contains("a&#13;b"))

  // Duplicate attribute rejected
  let dup : Result[@Xml.XmlDoc, @Xml.XmlError] = Ok(
    @Xml.parse_xml("<root a=\"1\" a=\"2\"/>"),
  ) catch {
    err => Err(err)
  }
  assert_true(dup is Err(_))

  // Invalid comment containing -- rejected
  let bad_comment : Result[@Xml.XmlDoc, @Xml.XmlError] = Ok(
    @Xml.parse_xml("<root><!-- a -- b --></root>"),
  ) catch {
    err => Err(err)
  }
  assert_true(bad_comment is Err(_))

  // Invalid numeric char ref &#0; and uppercase &#X41; rejected
  let bad_null : Result[@Xml.XmlDoc, @Xml.XmlError] = Ok(
    @Xml.parse_xml("<root>&#0;</root>"),
  ) catch {
    err => Err(err)
  }
  assert_true(bad_null is Err(_))
  let bad_upper : Result[@Xml.XmlDoc, @Xml.XmlError] = Ok(
    @Xml.parse_xml("<root>&#X41;</root>"),
  ) catch {
    err => Err(err)
  }
  assert_true(bad_upper is Err(_))

  // Trailing garbage after root element rejected
  let trailing : Result[@Xml.XmlDoc, @Xml.XmlError] = Ok(
    @Xml.parse_xml("<root/>garbage"),
  ) catch {
    err => Err(err)
  }
  assert_true(trailing is Err(_))
}
