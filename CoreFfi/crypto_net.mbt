///|
/// Native cryptographic (Ed25519 PEM, P-256/ES256 DER, MD5, SHA-1), compression (gzip),
/// UDP datagram, and HTTPS client bindings over `libxtool_core.a`.

///|
extern "C" fn c_xtool_crypto_ed25519_keygen() -> Bytes = "mbt_xtool_crypto_ed25519_keygen"

///|
#borrow(buf)
extern "C" fn c_xtool_crypto_ed25519_sign(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_crypto_ed25519_sign"

///|
#borrow(buf)
extern "C" fn c_xtool_crypto_ed25519_verify(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_crypto_ed25519_verify"

///|
extern "C" fn c_xtool_crypto_p256_keygen() -> Bytes = "mbt_xtool_crypto_p256_keygen"

///|
#borrow(buf)
extern "C" fn c_xtool_crypto_es256_sign(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_crypto_es256_sign"

///|
#borrow(buf)
extern "C" fn c_xtool_crypto_es256_verify(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_crypto_es256_verify"

///|
#borrow(buf)
extern "C" fn c_xtool_md5_hex(buf : Bytes, off : Int32, len : Int32) -> Bytes = "mbt_xtool_md5_hex"

///|
#borrow(buf)
extern "C" fn c_xtool_sha1_bytes(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_sha1_bytes"

///|
#borrow(buf)
extern "C" fn c_xtool_gzip_compress(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_gzip_compress"

///|
#borrow(buf)
extern "C" fn c_xtool_udp_send_to(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_udp_send_to"

///|
#borrow(buf)
extern "C" fn c_xtool_udp_discover_recv(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_udp_discover_recv"

///|
#borrow(buf)
extern "C" fn c_xtool_http_request(
  buf : Bytes,
  off : Int32,
  len : Int32,
) -> Bytes = "mbt_xtool_http_request"

///|
let b64_alphabet : Bytes = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

///|
fn b64_encode(data : Bytes) -> String {
  let n = data.length()
  if n == 0 {
    return ""
  }
  let out = StringBuilder(capacity=(n + 2) / 3 * 4)
  let mut i = 0
  while i < n {
    let b0 = data[i].to_int()
    let b1 = if i + 1 < n { data[i + 1].to_int() } else { 0 }
    let b2 = if i + 2 < n { data[i + 2].to_int() } else { 0 }
    let triple = (b0 << 16) | (b1 << 8) | b2
    out.write_char(
      b64_alphabet[(triple >> 18) & 0x3f].to_int().unsafe_to_char(),
    )
    out.write_char(
      b64_alphabet[(triple >> 12) & 0x3f].to_int().unsafe_to_char(),
    )
    if i + 1 < n {
      out.write_char(
        b64_alphabet[(triple >> 6) & 0x3f].to_int().unsafe_to_char(),
      )
    } else {
      out.write_char('=')
    }
    if i + 2 < n {
      out.write_char(b64_alphabet[triple & 0x3f].to_int().unsafe_to_char())
    } else {
      out.write_char('=')
    }
    i += 3
  }
  out.to_string()
}

///|
fn b64_val(ch : Int32) -> Int32 {
  if ch >= 65 && ch <= 90 {
    ch - 65
  } else if ch >= 97 && ch <= 122 {
    ch - 97 + 26
  } else if ch >= 48 && ch <= 57 {
    ch - 48 + 52
  } else if ch == 43 {
    62
  } else if ch == 47 {
    63
  } else {
    -1
  }
}

///|
fn b64_decode(raw : String) -> Bytes raise CoreError {
  let bytes = @utf8.encode(raw)
  let out : Array[Byte] = []
  let mut acc = 0
  let mut bits = 0
  let mut pad = 0
  for i in 0..<bytes.length() {
    let b = bytes[i].to_int()
    if b == 32 || b == 10 || b == 13 || b == 9 {
      continue
    }
    if b == 61 {
      pad += 1
      continue
    }
    if pad > 0 {
      raise CoreError("invalid base64 padding")
    }
    let v = b64_val(b)
    if v < 0 {
      raise CoreError("invalid base64 character")
    }
    acc = (acc << 6) | v
    bits += 6
    if bits >= 8 {
      bits -= 8
      out.push(((acc >> bits) & 0xff).to_byte())
    }
  }
  if pad > 2 {
    raise CoreError("invalid base64 padding count")
  }
  Bytes::from_array(out[:])
}

///|
fn parse_noarg_json_resp(
  resp : Bytes,
  label : String,
) -> Map[String, Json] raise CoreError {
  if resp.length() == 0 {
    raise CoreError("empty response from \{label}")
  }
  let text = @utf8.decode_lossy(resp[:])
  let parsed = @json.parse(text) catch {
    err => raise CoreError("invalid JSON from \{label}: \{err}")
  }
  guard parsed is Object(obj) else {
    raise CoreError("expected JSON object from \{label}")
  }
  guard obj.get("ok") is Some(True) else {
    let err_msg = match obj.get("error") {
      Some(String(s)) => s
      _ => "unknown \{label} error"
    }
    raise CoreError(err_msg)
  }
  obj
}

///|
fn call_bin_ffi(
  f : (Bytes, Int32, Int32) -> Bytes,
  data : Bytes,
  label : String,
) -> Bytes raise CoreError {
  let v = data[:]
  let resp = f(v.data(), v.start_offset(), v.length())
  if resp.length() == 0 {
    raise CoreError("empty response from \{label}")
  }
  if resp[0] == b'\x01' {
    resp[1:].to_owned()
  } else {
    raise CoreError(@utf8.decode_lossy(resp[1:]))
  }
}

///|
/// Generates an ephemeral Ed25519 PEM keypair `(public_pem, private_pem)` (SPKI + PKCS#8 v1).
pub fn generate_ed25519_pem_pair() -> (String, String) raise CoreError {
  let obj = parse_noarg_json_resp(
    c_xtool_crypto_ed25519_keygen(),
    "xtool_crypto_ed25519_keygen",
  )
  (get_string_field(obj, "public_pem"), get_string_field(obj, "private_pem"))
}

///|
/// Signs raw bytes with an Ed25519 PKCS#8 PEM private key and returns a standard Base64 signature.
pub fn sign_ed25519_pem_base64(
  pem : String,
  data : Bytes,
) -> String raise CoreError {
  let req = Json::object({
    "private_pem": Json::string(pem),
    "data_base64": Json::string(b64_encode(data)),
  })
  let obj = call_json_ffi(c_xtool_crypto_ed25519_sign, req.stringify())
  get_string_field(obj, "signature_base64")
}

///|
/// Verifies an Ed25519 standard Base64 signature against a SPKI PEM public key.
pub fn verify_ed25519_pem_base64(
  pub_pem : String,
  data : Bytes,
  sig_b64 : String,
) -> Bool {
  let req = Json::object({
    "public_pem": Json::string(pub_pem),
    "data_base64": Json::string(b64_encode(data)),
    "signature_base64": Json::string(sig_b64),
  })
  let obj = call_json_ffi(c_xtool_crypto_ed25519_verify, req.stringify()) catch {
    _ => return false
  }
  get_bool_field(obj, "valid") catch {
    _ => false
  }
}

///|
/// Generates an ephemeral EC P-256 PEM keypair `(public_pem, private_pem)` (SPKI + PKCS#8).
pub fn generate_p256_pem_pair() -> (String, String) raise CoreError {
  let obj = parse_noarg_json_resp(
    c_xtool_crypto_p256_keygen(),
    "xtool_crypto_p256_keygen",
  )
  (get_string_field(obj, "public_pem"), get_string_field(obj, "private_pem"))
}

///|
/// Signs raw bytes with a P-256 PEM private key (PKCS#8 or SEC1) using SHA-256,
/// returning the ASN.1 DER ECDSA signature.
pub fn sign_es256_pem_der(pem : String, data : Bytes) -> Bytes raise CoreError {
  let req = Json::object({
    "private_pem": Json::string(pem),
    "data_base64": Json::string(b64_encode(data)),
  })
  let obj = call_json_ffi(c_xtool_crypto_es256_sign, req.stringify())
  b64_decode(get_string_field(obj, "signature_der_base64"))
}

///|
/// Verifies an ASN.1 DER ECDSA P-256 SHA-256 signature against a SPKI PEM public key.
pub fn verify_es256_pem_der(
  pub_pem : String,
  data : Bytes,
  der_sig : Bytes,
) -> Bool {
  let req = Json::object({
    "public_pem": Json::string(pub_pem),
    "data_base64": Json::string(b64_encode(data)),
    "signature_der_base64": Json::string(b64_encode(der_sig)),
  })
  let obj = call_json_ffi(c_xtool_crypto_es256_verify, req.stringify()) catch {
    _ => return false
  }
  get_bool_field(obj, "valid") catch {
    _ => false
  }
}

///|
/// Computes lowercase hex MD5 digest of `data` (used for `.deb` md5sums & ASC IPA upload commits).
pub fn md5_hex(data : Bytes) -> String raise CoreError {
  let raw = call_bin_ffi(c_xtool_md5_hex, data, "xtool_md5_hex")
  @utf8.decode_lossy(raw[:])
}

///|
/// Computes raw 20-byte SHA-1 digest of `data` (used for RFC 6455 `Sec-WebSocket-Accept`).
pub fn sha1_bytes(data : Bytes) -> Bytes raise CoreError {
  call_bin_ffi(c_xtool_sha1_bytes, data, "xtool_sha1_bytes")
}

///|
/// Computes standard Base64 SHA-1 digest of `data` (RFC 6455 `Sec-WebSocket-Accept`).
pub fn sha1_base64(data : Bytes) -> String raise CoreError {
  b64_encode(sha1_bytes(data))
}

///|
/// Deterministically gzip-compresses `data` (mtime=0).
pub fn gzip_compress(data : Bytes) -> Bytes raise CoreError {
  call_bin_ffi(c_xtool_gzip_compress, data, "xtool_gzip_compress")
}

///|
#derive(Debug, Eq)
pub(all) struct UdpPacket {
  data : Bytes
  src_host : String
  src_port : Int32
}

///|
/// Sends a UDP datagram to `(host, port)`, optionally enabling `SO_BROADCAST`.
pub fn udp_send_to(
  host : String,
  port : Int32,
  data : Bytes,
  broadcast~ : Bool = false,
) -> Int32 raise CoreError {
  let req = Json::object({
    "host": Json::string(host),
    "port": Json::number(port.to_double()),
    "data_base64": Json::string(b64_encode(data)),
    "broadcast": Json::boolean(broadcast),
  })
  let obj = call_json_ffi(c_xtool_udp_send_to, req.stringify())
  get_int_field(obj, "bytes_sent")
}

///|
/// Binds a UDP socket on `(host, port)` and collects incoming datagrams until `timeout_ms` elapses.
pub fn udp_discover_recv(
  port : Int32,
  timeout_ms : Int32,
  host~ : String = "0.0.0.0",
  max_packets~ : Int32 = 64,
) -> Array[UdpPacket] raise CoreError {
  let req = Json::object({
    "host": Json::string(host),
    "port": Json::number(port.to_double()),
    "timeout_ms": Json::number(timeout_ms.to_double()),
    "max_packets": Json::number(max_packets.to_double()),
  })
  let obj = call_json_ffi(c_xtool_udp_discover_recv, req.stringify())
  let out : Array[UdpPacket] = []
  if obj.get("packets") is Some(Array(items)) {
    for item in items {
      if item is Object(p) {
        let data_b64 = get_string_field(p, "data_base64")
        out.push({
          data: b64_decode(data_b64),
          src_host: get_string_field(p, "src_host"),
          src_port: get_int_field(p, "src_port"),
        })
      }
    }
  }
  out
}

///|
#derive(Debug, Eq)
pub(all) struct HttpResponse {
  status : Int32
  headers : Map[String, String]
  body : String
  body_base64 : String
  bytes_len : Int32
}

///|
/// Decodes `body_base64` into exact raw response bytes.
pub fn HttpResponse::body_bytes(self : HttpResponse) -> Bytes raise CoreError {
  b64_decode(self.body_base64)
}

///|
/// Executes an HTTP/HTTPS request from a JSON spec (`{url, method?, headers?, body?, body_base64?, timeout_ms?, return_text?}`).
pub fn http_request(spec_json : String) -> HttpResponse raise CoreError {
  let obj = call_json_ffi(c_xtool_http_request, spec_json)
  let headers : Map[String, String] = Map([])
  if obj.get("headers") is Some(Object(hm)) {
    for k, v in hm {
      if v is String(s) {
        headers[k] = s
      }
    }
  }
  {
    status: get_int_field(obj, "status"),
    headers,
    body: get_opt_string_field(obj, "body").unwrap_or(""),
    body_base64: get_opt_string_field(obj, "body_base64").unwrap_or(""),
    bytes_len: get_int_field(obj, "bytes_len"),
  }
}

///|
/// Typed convenience wrapper over `http_request` supporting custom headers and UTF-8 or raw binary bodies.
pub fn http_send(
  url : String,
  method_~ : String = "GET",
  headers? : Map[String, String],
  body? : String,
  body_bytes? : Bytes,
  timeout_ms~ : Int32 = 60000,
) -> HttpResponse raise CoreError {
  let fields : Map[String, Json] = {
    "url": Json::string(url),
    "method": Json::string(method_),
    "timeout_ms": Json::number(timeout_ms.to_double()),
  }
  if headers is Some(hm) {
    let h_obj : Map[String, Json] = Map([])
    for k, v in hm {
      h_obj[k] = Json::string(v)
    }
    fields["headers"] = Json::object(h_obj)
  }
  if body_bytes is Some(raw) {
    fields["body_base64"] = Json::string(b64_encode(raw))
  } else if body is Some(text) {
    fields["body"] = Json::string(text)
  }
  http_request(Json::object(fields).stringify())
}
