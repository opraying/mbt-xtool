//! Native cryptographic (Ed25519 PEM, P-256/ES256 DER, MD5, SHA-1), compression (gzip),
//! UDP datagram, and HTTPS client FFI entrypoints for `opraying/xtool/CoreFfi`.

use std::collections::BTreeMap;
use std::io::{ErrorKind, Write};
use std::net::{IpAddr, SocketAddr, ToSocketAddrs, UdpSocket};
use std::time::{Duration, Instant};

use base64::engine::general_purpose::STANDARD as B64_STD;
use base64::Engine as _;
use flate2::{Compression, GzBuilder};
use p256::ecdsa::signature::{Signer as _, Verifier as _};
use p256::ecdsa::{DerSignature, SigningKey, VerifyingKey};
use p256::pkcs8::LineEnding;
use p256::pkcs8::{DecodePrivateKey as _, DecodePublicKey as _, EncodePrivateKey as _, EncodePublicKey as _};
use ring::digest;
use ring::rand::{SecureRandom as _, SystemRandom};
use ring::signature::{
    EcdsaKeyPair, Ed25519KeyPair, KeyPair as _, UnparsedPublicKey,
    ECDSA_P256_SHA256_ASN1_SIGNING, ED25519,
};
use serde::{Deserialize, Serialize};

use crate::{ffi_guard, ffi_guard_bin, into_raw_bytes, md5_hex, return_err, return_json, slice_from_raw};

/// RFC 8410 PKCS#8 v1 prefix for a 32-byte Ed25519 private seed.
const ED25519_PKCS8_V1_PREFIX: [u8; 16] = [
    0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20,
];

/// RFC 8410 SubjectPublicKeyInfo prefix for a 32-byte Ed25519 public key.
const ED25519_SPKI_PREFIX: [u8; 12] = [
    0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00,
];

// ---------------------------------------------------------------------------
// Crypto: Ed25519 PEM
// ---------------------------------------------------------------------------

#[derive(Serialize)]
struct PemPairResp {
    ok: bool,
    public_pem: String,
    private_pem: String,
}

#[derive(Deserialize)]
struct SignReq {
    private_pem: String,
    data_base64: String,
}

#[derive(Serialize)]
struct Ed25519SignResp {
    ok: bool,
    signature_base64: String,
}

#[derive(Deserialize)]
struct Ed25519VerifyReq {
    public_pem: String,
    data_base64: String,
    signature_base64: String,
}

#[derive(Serialize)]
struct VerifyResp {
    ok: bool,
    valid: bool,
}

fn generate_ed25519_pem_pair_impl() -> Result<(String, String), String> {
    let rng = SystemRandom::new();
    let mut seed = [0u8; 32];
    rng.fill(&mut seed)
        .map_err(|_| "system CSPRNG failed to generate Ed25519 seed".to_string())?;
    let kp = Ed25519KeyPair::from_seed_unchecked(&seed)
        .map_err(|_| "Ed25519 key derivation failed".to_string())?;
    let pub_bytes = kp.public_key().as_ref();
    if pub_bytes.len() != 32 {
        return Err("unexpected Ed25519 public key length".to_string());
    }

    let mut pkcs8_der = Vec::with_capacity(ED25519_PKCS8_V1_PREFIX.len() + 32);
    pkcs8_der.extend_from_slice(&ED25519_PKCS8_V1_PREFIX);
    pkcs8_der.extend_from_slice(&seed);

    let mut spki_der = Vec::with_capacity(ED25519_SPKI_PREFIX.len() + 32);
    spki_der.extend_from_slice(&ED25519_SPKI_PREFIX);
    spki_der.extend_from_slice(pub_bytes);

    let priv_pem = pem::encode_config(
        &pem::Pem::new("PRIVATE KEY", pkcs8_der),
        pem::EncodeConfig::new().set_line_ending(pem::LineEnding::LF),
    );
    let pub_pem = pem::encode_config(
        &pem::Pem::new("PUBLIC KEY", spki_der),
        pem::EncodeConfig::new().set_line_ending(pem::LineEnding::LF),
    );
    Ok((pub_pem, priv_pem))
}

fn sign_ed25519_pem_base64_impl(private_pem: &str, data: &[u8]) -> Result<String, String> {
    let parsed = pem::parse(private_pem.trim())
        .map_err(|e| format!("invalid Ed25519 private PEM: {e}"))?;
    let kp = Ed25519KeyPair::from_pkcs8_maybe_unchecked(parsed.contents())
        .map_err(|e| format!("invalid Ed25519 PKCS#8 key: {e}"))?;
    let sig = kp.sign(data);
    Ok(B64_STD.encode(sig.as_ref()))
}

fn extract_ed25519_public_key(public_pem: &str) -> Result<[u8; 32], String> {
    let parsed = pem::parse(public_pem.trim())
        .map_err(|e| format!("invalid Ed25519 public PEM: {e}"))?;
    if parsed.tag() != "PUBLIC KEY" {
        return Err(format!("expected PUBLIC KEY PEM, got '{}'", parsed.tag()));
    }
    let der = parsed.contents();
    if der.len() == ED25519_SPKI_PREFIX.len() + 32 && der.starts_with(&ED25519_SPKI_PREFIX) {
        let mut out = [0u8; 32];
        out.copy_from_slice(&der[ED25519_SPKI_PREFIX.len()..]);
        return Ok(out);
    }
    Err("unsupported or malformed Ed25519 SPKI DER".to_string())
}

fn verify_ed25519_pem_base64_impl(public_pem: &str, data: &[u8], sig_b64: &str) -> bool {
    let pub_key = match extract_ed25519_public_key(public_pem) {
        Ok(k) => k,
        Err(_) => return false,
    };
    let sig = match B64_STD.decode(sig_b64.trim()) {
        Ok(s) if s.len() == 64 => s,
        _ => return false,
    };
    UnparsedPublicKey::new(&ED25519, &pub_key)
        .verify(data, &sig)
        .is_ok()
}

/// Generates an ephemeral Ed25519 keypair as `(public_pem, private_pem)` (SPKI + PKCS#8 v1).
#[no_mangle]
pub extern "C" fn xtool_crypto_ed25519_keygen(out_len: *mut usize) -> *mut u8 {
    ffi_guard(out_len, || match generate_ed25519_pem_pair_impl() {
        Ok((public_pem, private_pem)) => return_json(
            &PemPairResp {
                ok: true,
                public_pem,
                private_pem,
            },
            out_len,
        ),
        Err(e) => return_err(&e, out_len),
    })
}

/// Signs raw bytes with an Ed25519 PKCS#8 PEM private key and returns standard Base64 signature.
#[no_mangle]
pub extern "C" fn xtool_crypto_ed25519_sign(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    ffi_guard(out_len, || {
        let raw = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let req: SignReq = match serde_json::from_slice(raw) {
            Ok(r) => r,
            Err(e) => return return_err(&format!("invalid ed25519_sign json: {e}"), out_len),
        };
        let data = match B64_STD.decode(req.data_base64.trim()) {
            Ok(d) => d,
            Err(e) => return return_err(&format!("invalid data_base64: {e}"), out_len),
        };
        match sign_ed25519_pem_base64_impl(&req.private_pem, &data) {
            Ok(signature_base64) => return_json(
                &Ed25519SignResp {
                    ok: true,
                    signature_base64,
                },
                out_len,
            ),
            Err(e) => return_err(&e, out_len),
        }
    })
}

/// Verifies a standard Base64 Ed25519 signature against a SPKI PEM public key.
#[no_mangle]
pub extern "C" fn xtool_crypto_ed25519_verify(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    ffi_guard(out_len, || {
        let raw = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let req: Ed25519VerifyReq = match serde_json::from_slice(raw) {
            Ok(r) => r,
            Err(e) => return return_err(&format!("invalid ed25519_verify json: {e}"), out_len),
        };
        let data = match B64_STD.decode(req.data_base64.trim()) {
            Ok(d) => d,
            Err(_) => return return_json(&VerifyResp { ok: true, valid: false }, out_len),
        };
        let valid = verify_ed25519_pem_base64_impl(&req.public_pem, &data, &req.signature_base64);
        return_json(&VerifyResp { ok: true, valid }, out_len)
    })
}

// ---------------------------------------------------------------------------
// Crypto: ECDSA P-256 (ES256) PEM / ASN.1 DER
// ---------------------------------------------------------------------------

#[derive(Serialize)]
struct Es256SignResp {
    ok: bool,
    signature_der_base64: String,
}

#[derive(Deserialize)]
struct Es256VerifyReq {
    public_pem: String,
    data_base64: String,
    signature_der_base64: String,
}

fn generate_p256_pem_pair_impl() -> Result<(String, String), String> {
    let rng = SystemRandom::new();
    let doc = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, &rng)
        .map_err(|_| "failed to generate P-256 keypair".to_string())?;
    let sk = p256::SecretKey::from_pkcs8_der(doc.as_ref())
        .map_err(|e| format!("failed to parse generated P-256 key: {e}"))?;
    let priv_pem = sk
        .to_pkcs8_pem(LineEnding::LF)
        .map_err(|e| format!("failed to encode P-256 private PEM: {e}"))?
        .to_string();
    let pub_pem = sk
        .public_key()
        .to_public_key_pem(LineEnding::LF)
        .map_err(|e| format!("failed to encode P-256 public PEM: {e}"))?;
    Ok((pub_pem, priv_pem))
}

fn load_p256_signing_key(private_pem: &str) -> Result<SigningKey, String> {
    let trimmed = private_pem.trim();
    if let Ok(sk) = SigningKey::from_pkcs8_pem(trimmed) {
        return Ok(sk);
    }
    if let Ok(secret) = p256::SecretKey::from_sec1_pem(trimmed) {
        return Ok(SigningKey::from(&secret));
    }
    Err("invalid P-256 private key PEM (expected PKCS#8 PRIVATE KEY or SEC1 EC PRIVATE KEY)"
        .to_string())
}

fn sign_es256_pem_der_impl(private_pem: &str, data: &[u8]) -> Result<Vec<u8>, String> {
    let signing_key = load_p256_signing_key(private_pem)?;
    let sig: DerSignature = signing_key.sign(data);
    Ok(sig.as_bytes().to_vec())
}

fn verify_es256_pem_der_impl(public_pem: &str, data: &[u8], der_sig: &[u8]) -> bool {
    let vk = match VerifyingKey::from_public_key_pem(public_pem.trim()) {
        Ok(k) => k,
        Err(_) => return false,
    };
    let sig = match DerSignature::from_bytes(der_sig) {
        Ok(s) => s,
        Err(_) => return false,
    };
    vk.verify(data, &sig).is_ok()
}

/// Generates an ephemeral EC P-256 keypair as `(public_pem, private_pem)` (SPKI + PKCS#8).
#[no_mangle]
pub extern "C" fn xtool_crypto_p256_keygen(out_len: *mut usize) -> *mut u8 {
    ffi_guard(out_len, || match generate_p256_pem_pair_impl() {
        Ok((public_pem, private_pem)) => return_json(
            &PemPairResp {
                ok: true,
                public_pem,
                private_pem,
            },
            out_len,
        ),
        Err(e) => return_err(&e, out_len),
    })
}

/// Signs raw bytes with a P-256 PEM private key (PKCS#8 or SEC1) using SHA-256,
/// returning Base64-encoded ASN.1 DER signature.
#[no_mangle]
pub extern "C" fn xtool_crypto_es256_sign(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    ffi_guard(out_len, || {
        let raw = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let req: SignReq = match serde_json::from_slice(raw) {
            Ok(r) => r,
            Err(e) => return return_err(&format!("invalid es256_sign json: {e}"), out_len),
        };
        let data = match B64_STD.decode(req.data_base64.trim()) {
            Ok(d) => d,
            Err(e) => return return_err(&format!("invalid data_base64: {e}"), out_len),
        };
        match sign_es256_pem_der_impl(&req.private_pem, &data) {
            Ok(der) => return_json(
                &Es256SignResp {
                    ok: true,
                    signature_der_base64: B64_STD.encode(der),
                },
                out_len,
            ),
            Err(e) => return_err(&e, out_len),
        }
    })
}

/// Verifies an ASN.1 DER ECDSA P-256 SHA-256 signature against a SPKI PEM public key.
#[no_mangle]
pub extern "C" fn xtool_crypto_es256_verify(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    ffi_guard(out_len, || {
        let raw = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let req: Es256VerifyReq = match serde_json::from_slice(raw) {
            Ok(r) => r,
            Err(e) => return return_err(&format!("invalid es256_verify json: {e}"), out_len),
        };
        let data = match B64_STD.decode(req.data_base64.trim()) {
            Ok(d) => d,
            Err(_) => return return_json(&VerifyResp { ok: true, valid: false }, out_len),
        };
        let sig = match B64_STD.decode(req.signature_der_base64.trim()) {
            Ok(s) => s,
            Err(_) => return return_json(&VerifyResp { ok: true, valid: false }, out_len),
        };
        let valid = verify_es256_pem_der_impl(&req.public_pem, &data, &sig);
        return_json(&VerifyResp { ok: true, valid }, out_len)
    })
}

// ---------------------------------------------------------------------------
// Hashing (MD5, SHA-1) & Compression (Gzip)
// ---------------------------------------------------------------------------

fn ok_bin(payload: &[u8], out_len: *mut usize) -> *mut u8 {
    let mut v = Vec::with_capacity(1 + payload.len());
    v.push(1u8);
    v.extend_from_slice(payload);
    into_raw_bytes(v, out_len)
}

fn err_bin(msg: &str, out_len: *mut usize) -> *mut u8 {
    let mut v = Vec::with_capacity(1 + msg.len());
    v.push(0u8);
    v.extend_from_slice(msg.as_bytes());
    into_raw_bytes(v, out_len)
}

/// Computes lowercase hex MD5 digest of arbitrary bytes (for `.deb` md5sums and ASC IPA upload).
#[no_mangle]
pub extern "C" fn xtool_md5_hex(
    data_ptr: *const u8,
    data_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    ffi_guard_bin(out_len, || {
        let data = match unsafe { slice_from_raw(data_ptr, data_len) } {
            Ok(b) => b,
            Err(e) => return err_bin(e, out_len),
        };
        let hex = md5_hex(data);
        ok_bin(hex.as_bytes(), out_len)
    })
}

/// Computes raw 20-byte SHA-1 digest of arbitrary bytes (for RFC 6455 `Sec-WebSocket-Accept`).
#[no_mangle]
pub extern "C" fn xtool_sha1_bytes(
    data_ptr: *const u8,
    data_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    ffi_guard_bin(out_len, || {
        let data = match unsafe { slice_from_raw(data_ptr, data_len) } {
            Ok(b) => b,
            Err(e) => return err_bin(e, out_len),
        };
        let d = digest::digest(&digest::SHA1_FOR_LEGACY_USE_ONLY, data);
        ok_bin(d.as_ref(), out_len)
    })
}

/// Deterministically gzip-compresses arbitrary bytes (mtime=0, default compression level).
#[no_mangle]
pub extern "C" fn xtool_gzip_compress(
    data_ptr: *const u8,
    data_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    ffi_guard_bin(out_len, || {
        let data = match unsafe { slice_from_raw(data_ptr, data_len) } {
            Ok(b) => b,
            Err(e) => return err_bin(e, out_len),
        };
        let mut encoder = GzBuilder::new()
            .mtime(0)
            .write(Vec::new(), Compression::default());
        if let Err(e) = encoder.write_all(data) {
            return err_bin(&format!("gzip write failed: {e}"), out_len);
        }
        match encoder.finish() {
            Ok(out) => ok_bin(&out, out_len),
            Err(e) => err_bin(&format!("gzip finish failed: {e}"), out_len),
        }
    })
}

// ---------------------------------------------------------------------------
// UDP helpers (Studio HLGO beacon send & timed discovery receive)
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct UdpSendReq {
    host: String,
    port: u16,
    data_base64: String,
    #[serde(default)]
    broadcast: bool,
}

#[derive(Serialize)]
struct UdpSendResp {
    ok: bool,
    bytes_sent: usize,
}

#[derive(Deserialize)]
struct UdpDiscoverReq {
    port: u16,
    timeout_ms: u64,
    #[serde(default)]
    host: Option<String>,
    #[serde(default)]
    max_packets: Option<usize>,
}

#[derive(Serialize)]
struct UdpPacketResp {
    data_base64: String,
    src_host: String,
    src_port: u16,
}

#[derive(Serialize)]
struct UdpDiscoverResp {
    ok: bool,
    port: u16,
    packets: Vec<UdpPacketResp>,
}

fn udp_send_to_impl(host: &str, port: u16, data: &[u8], broadcast: bool) -> Result<usize, String> {
    let target: SocketAddr = (host, port)
        .to_socket_addrs()
        .map_err(|e| format!("resolve '{host}:{port}': {e}"))?
        .next()
        .ok_or_else(|| format!("no address resolved for '{host}:{port}'"))?;
    let bind_addr = match target.ip() {
        IpAddr::V4(_) => "0.0.0.0:0",
        IpAddr::V6(_) => "[::]:0",
    };
    let sock = UdpSocket::bind(bind_addr).map_err(|e| format!("udp bind '{bind_addr}': {e}"))?;
    if broadcast {
        sock.set_broadcast(true)
            .map_err(|e| format!("udp set_broadcast: {e}"))?;
    }
    sock.send_to(data, target)
        .map_err(|e| format!("udp send_to '{target}': {e}"))
}

fn udp_discover_recv_impl(
    host: &str,
    port: u16,
    timeout_ms: u64,
    max_packets: usize,
) -> Result<(u16, Vec<UdpPacketResp>), String> {
    let sock = UdpSocket::bind((host, port))
        .map_err(|e| format!("udp bind '{host}:{port}': {e}"))?;
    let bound_port = sock
        .local_addr()
        .map_err(|e| format!("udp local_addr: {e}"))?
        .port();
    let deadline = Instant::now() + Duration::from_millis(timeout_ms);
    let mut packets = Vec::new();
    let mut buf = [0u8; 65535];

    while packets.len() < max_packets {
        let now = Instant::now();
        if now >= deadline {
            break;
        }
        let rem = deadline.saturating_duration_since(now);
        sock.set_read_timeout(Some(rem))
            .map_err(|e| format!("udp set_read_timeout: {e}"))?;
        match sock.recv_from(&mut buf) {
            Ok((n, src)) => {
                packets.push(UdpPacketResp {
                    data_base64: B64_STD.encode(&buf[..n]),
                    src_host: src.ip().to_string(),
                    src_port: src.port(),
                });
            }
            Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => {
                break;
            }
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(e) => return Err(format!("udp recv_from: {e}")),
        }
    }
    Ok((bound_port, packets))
}

/// Sends a single UDP datagram to `(host, port)`, optionally enabling `SO_BROADCAST`.
#[no_mangle]
pub extern "C" fn xtool_udp_send_to(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    ffi_guard(out_len, || {
        let raw = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let req: UdpSendReq = match serde_json::from_slice(raw) {
            Ok(r) => r,
            Err(e) => return return_err(&format!("invalid udp_send_to json: {e}"), out_len),
        };
        let data = match B64_STD.decode(req.data_base64.trim()) {
            Ok(d) => d,
            Err(e) => return return_err(&format!("invalid data_base64: {e}"), out_len),
        };
        match udp_send_to_impl(&req.host, req.port, &data, req.broadcast) {
            Ok(bytes_sent) => return_json(&UdpSendResp { ok: true, bytes_sent }, out_len),
            Err(e) => return_err(&e, out_len),
        }
    })
}

/// Binds a UDP socket on `(host, port)` and collects incoming datagrams until `timeout_ms` elapses.
#[no_mangle]
pub extern "C" fn xtool_udp_discover_recv(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    ffi_guard(out_len, || {
        let raw = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let req: UdpDiscoverReq = match serde_json::from_slice(raw) {
            Ok(r) => r,
            Err(e) => return return_err(&format!("invalid udp_discover_recv json: {e}"), out_len),
        };
        let host = req.host.as_deref().unwrap_or("0.0.0.0");
        let max_packets = req.max_packets.unwrap_or(64).clamp(1, 1024);
        match udp_discover_recv_impl(host, req.port, req.timeout_ms, max_packets) {
            Ok((port, packets)) => return_json(&UdpDiscoverResp { ok: true, port, packets }, out_len),
            Err(e) => return_err(&e, out_len),
        }
    })
}

// ---------------------------------------------------------------------------
// Generic HTTP / HTTPS client (reqwest + rustls-tls-native-roots)
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct HttpRequestSpec {
    url: String,
    #[serde(default)]
    method: Option<String>,
    #[serde(default)]
    headers: Option<BTreeMap<String, String>>,
    #[serde(default)]
    body: Option<String>,
    #[serde(default)]
    body_base64: Option<String>,
    #[serde(default)]
    timeout_ms: Option<u64>,
    #[serde(default)]
    return_text: Option<bool>,
}

#[derive(Serialize)]
struct HttpResponseResp {
    ok: bool,
    status: u16,
    headers: BTreeMap<String, String>,
    body: String,
    body_base64: String,
    bytes_len: usize,
}

fn http_request_impl(req: HttpRequestSpec) -> Result<HttpResponseResp, String> {
    let url = req.url.trim();
    if url.is_empty() {
        return Err("http_request: url must not be empty".to_string());
    }
    let method_str = req.method.as_deref().unwrap_or("GET").trim().to_ascii_uppercase();
    let method = reqwest::Method::from_bytes(method_str.as_bytes())
        .map_err(|e| format!("invalid HTTP method '{method_str}': {e}"))?;
    let timeout = Duration::from_millis(req.timeout_ms.unwrap_or(60_000).clamp(100, 600_000));
    let client = reqwest::blocking::Client::builder()
        .timeout(timeout)
        .user_agent(concat!("xtool_core/", env!("CARGO_PKG_VERSION")))
        .build()
        .map_err(|e| format!("http client build failed: {e}"))?;

    let mut builder = client.request(method, url);
    if let Some(headers) = req.headers {
        for (k, v) in headers {
            builder = builder.header(k.as_str(), v.as_str());
        }
    }
    if let Some(b64) = req.body_base64 {
        let bytes = B64_STD
            .decode(b64.trim())
            .map_err(|e| format!("invalid body_base64: {e}"))?;
        builder = builder.body(bytes);
    } else if let Some(text) = req.body {
        builder = builder.body(text);
    }

    let resp = builder
        .send()
        .map_err(|e| format!("http request failed: {e}"))?;
    let status = resp.status().as_u16();
    let mut resp_headers = BTreeMap::new();
    for (name, val) in resp.headers() {
        if let Ok(s) = val.to_str() {
            resp_headers.insert(name.as_str().to_ascii_lowercase(), s.to_string());
        }
    }
    let bytes = resp
        .bytes()
        .map_err(|e| format!("http read body failed: {e}"))?;
    let bytes_len = bytes.len();
    let body_base64 = B64_STD.encode(&bytes);
    let body = if req.return_text.unwrap_or(true) {
        String::from_utf8_lossy(&bytes).into_owned()
    } else {
        String::new()
    };

    Ok(HttpResponseResp {
        ok: true,
        status,
        headers: resp_headers,
        body,
        body_base64,
        bytes_len,
    })
}

/// Executes an HTTP/HTTPS request (`GET`/`POST`/`PUT`/`PATCH`/`DELETE`/`HEAD`) via rustls-backed `reqwest`.
#[no_mangle]
pub extern "C" fn xtool_http_request(
    spec_ptr: *const u8,
    spec_len: usize,
    out_len: *mut usize,
) -> *mut u8 {
    ffi_guard(out_len, || {
        let raw = match unsafe { slice_from_raw(spec_ptr, spec_len) } {
            Ok(b) => b,
            Err(e) => return return_err(e, out_len),
        };
        let req: HttpRequestSpec = match serde_json::from_slice(raw) {
            Ok(r) => r,
            Err(e) => return return_err(&format!("invalid http_request json: {e}"), out_len),
        };
        match http_request_impl(req) {
            Ok(resp) => return_json(&resp, out_len),
            Err(e) => return_err(&e, out_len),
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::read::GzDecoder;
    use std::io::Read as _;
    use std::net::TcpListener;
    use std::thread;

    #[test]
    fn ed25519_pem_keygen_sign_verify_roundtrip() {
        let (pub_pem, priv_pem) = generate_ed25519_pem_pair_impl().expect("keygen");
        assert!(pub_pem.contains("BEGIN PUBLIC KEY"));
        assert!(priv_pem.contains("BEGIN PRIVATE KEY"));

        let payload = b"holt-ota-release-manifest-v1";
        let sig_b64 = sign_ed25519_pem_base64_impl(&priv_pem, payload).expect("sign");
        assert!(verify_ed25519_pem_base64_impl(&pub_pem, payload, &sig_b64));
        assert!(!verify_ed25519_pem_base64_impl(&pub_pem, b"tampered", &sig_b64));
        assert!(!verify_ed25519_pem_base64_impl(&pub_pem, payload, "not-valid-b64!!!"));

        // Ensure ring PKCS#8 v2 keys are also accepted for signing
        let rng = SystemRandom::new();
        let v2_doc = Ed25519KeyPair::generate_pkcs8(&rng).expect("ring v2 keygen");
        let v2_priv_pem = pem::encode(&pem::Pem::new("PRIVATE KEY", v2_doc.as_ref().to_vec()));
        let v2_kp = Ed25519KeyPair::from_pkcs8(v2_doc.as_ref()).expect("kp");
        let mut spki = Vec::from(ED25519_SPKI_PREFIX);
        spki.extend_from_slice(v2_kp.public_key().as_ref());
        let v2_pub_pem = pem::encode(&pem::Pem::new("PUBLIC KEY", spki));
        let v2_sig = sign_ed25519_pem_base64_impl(&v2_priv_pem, payload).expect("sign v2");
        assert!(verify_ed25519_pem_base64_impl(&v2_pub_pem, payload, &v2_sig));
    }

    #[test]
    fn p256_es256_pem_keygen_sign_verify_and_der_format() {
        let (pub_pem, priv_pem) = generate_p256_pem_pair_impl().expect("p256 keygen");
        assert!(pub_pem.contains("BEGIN PUBLIC KEY"));
        assert!(priv_pem.contains("BEGIN PRIVATE KEY"));

        let msg = b"eyJhbGciOiJFUzI1NiJ9.eyJpc3MiOiJ0ZXN0In0";
        let der = sign_es256_pem_der_impl(&priv_pem, msg).expect("es256 sign");
        assert_eq!(der[0], 0x30, "ASN.1 DER SEQUENCE tag expected");
        assert!(verify_es256_pem_der_impl(&pub_pem, msg, &der));
        assert!(!verify_es256_pem_der_impl(&pub_pem, b"tampered", &der));

        // Cross-check with SEC1 EC PRIVATE KEY PEM format as well
        let sk = p256::SecretKey::from_pkcs8_pem(&priv_pem).expect("parse pkcs8");
        let sec1_pem = sk.to_sec1_pem(LineEnding::LF).expect("sec1 pem");
        assert!(sec1_pem.contains("BEGIN EC PRIVATE KEY"));
        let der2 = sign_es256_pem_der_impl(&sec1_pem, msg).expect("sign sec1");
        assert!(verify_es256_pem_der_impl(&pub_pem, msg, &der2));
    }

    #[test]
    fn sha1_md5_and_gzip_vectors() {
        assert_eq!(md5_hex(b"hello"), "5d41402abc4b2a76b9719d911017c592");

        // RFC 6455 Section 1.3 WebSocket Sec-WebSocket-Accept test vector
        let ws_key = "dGhlIHNhbXBsZSBub25jZQ==258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
        let sha1 = digest::digest(&digest::SHA1_FOR_LEGACY_USE_ONLY, ws_key.as_bytes());
        assert_eq!(B64_STD.encode(sha1.as_ref()), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=");

        // Gzip deterministic roundtrip
        let input = b"holt-deb-control-archive-payload";
        let mut enc = GzBuilder::new()
            .mtime(0)
            .write(Vec::new(), Compression::default());
        enc.write_all(input).expect("gz write");
        let gz = enc.finish().expect("gz finish");
        assert_eq!(&gz[..2], &[0x1f, 0x8b]);
        let mut dec = GzDecoder::new(&gz[..]);
        let mut out = Vec::new();
        dec.read_to_end(&mut out).expect("gz read");
        assert_eq!(out, input);
    }

    #[test]
    fn udp_send_and_discover_recv_loopback() {
        let listener = UdpSocket::bind("127.0.0.1:0").expect("bind");
        let port = listener.local_addr().expect("addr").port();
        drop(listener);

        let handle = thread::spawn(move || udp_discover_recv_impl("127.0.0.1", port, 600, 4));
        thread::sleep(Duration::from_millis(40));
        let sent = udp_send_to_impl("127.0.0.1", port, b"HLGO\x01demo", false).expect("send");
        assert_eq!(sent, 9);

        let (bound_port, packets) = handle.join().expect("join").expect("recv");
        assert_eq!(bound_port, port);
        assert_eq!(packets.len(), 1);
        assert_eq!(
            B64_STD.decode(&packets[0].data_base64).expect("b64"),
            b"HLGO\x01demo"
        );
    }

    #[test]
    fn http_request_loopback_post_and_headers() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("tcp bind");
        let addr = listener.local_addr().expect("addr");
        let srv = thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept");
            let mut buf = [0u8; 4096];
            let n = stream.read(&mut buf).expect("read");
            let req_str = String::from_utf8_lossy(&buf[..n]).into_owned();
            assert!(req_str.starts_with("POST /v1/test HTTP/1.1"));
            assert!(req_str.to_ascii_lowercase().contains("x-holt-test: ok"));
            let body = r#"{"accepted":true}"#;
            let resp = format!(
                "HTTP/1.1 201 Created\r\nContent-Type: application/json\r\nX-Reply: pong\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            stream.write_all(resp.as_bytes()).expect("write");
        });

        let mut headers = BTreeMap::new();
        headers.insert("X-Holt-Test".to_string(), "ok".to_string());
        let resp = http_request_impl(HttpRequestSpec {
            url: format!("http://{addr}/v1/test"),
            method: Some("POST".to_string()),
            headers: Some(headers),
            body: Some("hello".to_string()),
            body_base64: None,
            timeout_ms: Some(5000),
            return_text: Some(true),
        })
        .expect("http_request");
        srv.join().expect("srv join");

        assert_eq!(resp.status, 201);
        assert_eq!(resp.body, r#"{"accepted":true}"#);
        assert_eq!(
            B64_STD.decode(&resp.body_base64).expect("b64"),
            br#"{"accepted":true}"#
        );
        assert_eq!(resp.headers.get("x-reply").map(String::as_str), Some("pong"));
    }
}
