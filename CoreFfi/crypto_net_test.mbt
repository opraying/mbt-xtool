///|
test "Ed25519 PEM keygen, sign, and verify roundtrip" {
  let (pub_pem, priv_pem) = @CoreFfi.generate_ed25519_pem_pair()
  assert_true(pub_pem.contains("BEGIN PUBLIC KEY"))
  assert_true(priv_pem.contains("BEGIN PRIVATE KEY"))

  let payload = b"holt-native-ed25519-payload"
  let sig = @CoreFfi.sign_ed25519_pem_base64(priv_pem, payload)
  assert_true(sig.length() > 40)
  assert_true(@CoreFfi.verify_ed25519_pem_base64(pub_pem, payload, sig))
  assert_false(@CoreFfi.verify_ed25519_pem_base64(pub_pem, b"tampered", sig))
  assert_false(
    @CoreFfi.verify_ed25519_pem_base64(pub_pem, payload, "invalid-sig!!!"),
  )
}

///|
test "P-256 PEM keygen, ES256 DER sign, and verify roundtrip" {
  let (pub_pem, priv_pem) = @CoreFfi.generate_p256_pem_pair()
  assert_true(pub_pem.contains("BEGIN PUBLIC KEY"))
  assert_true(priv_pem.contains("BEGIN PRIVATE KEY"))

  let jwt_input = b"eyJhbGciOiJFUzI1NiJ9.eyJpc3MiOiJ0ZXN0In0"
  let der_sig = @CoreFfi.sign_es256_pem_der(priv_pem, jwt_input)
  assert_true(der_sig.length() >= 64)
  assert_eq(der_sig[0], b'\x30')
  assert_true(@CoreFfi.verify_es256_pem_der(pub_pem, jwt_input, der_sig))
  assert_false(@CoreFfi.verify_es256_pem_der(pub_pem, b"tampered", der_sig))
}

///|
test "md5_hex, sha1_bytes, sha1_base64, and gzip_compress" {
  assert_eq(@CoreFfi.md5_hex(b""), "d41d8cd98f00b204e9800998ecf8427e")
  assert_eq(@CoreFfi.md5_hex(b"hello"), "5d41402abc4b2a76b9719d911017c592")

  let ws_concat = b"dGhlIHNhbXBsZSBub25jZQ==258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
  let sha1 = @CoreFfi.sha1_bytes(ws_concat)
  assert_eq(sha1.length(), 20)
  assert_eq(@CoreFfi.sha1_base64(ws_concat), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")

  let gz1 = @CoreFfi.gzip_compress(b"deterministic gzip payload")
  let gz2 = @CoreFfi.gzip_compress(b"deterministic gzip payload")
  assert_eq(gz1, gz2)
  assert_true(gz1.length() > 10)
  assert_eq(gz1[0], b'\x1f')
  assert_eq(gz1[1], b'\x8b')
  assert_eq(gz1[4], b'\x00')
  assert_eq(gz1[5], b'\x00')
  assert_eq(gz1[6], b'\x00')
  assert_eq(gz1[7], b'\x00')
}

///|
test "udp_send_to and udp_discover_recv on loopback" {
  let empty = @CoreFfi.udp_discover_recv(0, 30, host="127.0.0.1")
  assert_eq(empty.length(), 0)
  let sent = @CoreFfi.udp_send_to("127.0.0.1", 19999, b"HLGO\x01ping")
  assert_eq(sent, 9)
}

///|
test "js_bundle exposes baked assets in JsBundleResult" {
  let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"16\" height=\"16\"><rect width=\"16\" height=\"16\" fill=\"red\"/></svg>"
  let spec = Json::object({
    "entry": Json::string("/app/main.ts"),
    "cwd": Json::string("/app"),
    "runtime": Json::string("hermes"),
    "memory_only": Json::boolean(true),
    "assets": Json::boolean(true),
    "return_code": Json::boolean(true),
    "files": Json::object({
      "/app/main.ts": Json::string(
        "import logo from './logo.svg';\nexport const asset = logo;\n",
      ),
      "/app/logo.svg": Json::string(svg),
    }),
  })
  let res = @CoreFfi.js_bundle(spec.stringify())
  assert_true(res.bytes > 0)
  assert_true(res.assets.length() >= 1)
  let a = res.assets[0]
  assert_true(!a.id.is_empty())
  assert_true(!a.file.is_empty())
  assert_true(a.bytes_len > 0)
  assert_true(a.bytes_base64 is Some(_))
}
