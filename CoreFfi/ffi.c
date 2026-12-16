#include <moonbit.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#ifdef _WIN32
#include <io.h>
#include <process.h>
#include <windows.h>
#else
#include <errno.h>
#include <signal.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#endif

extern const char *xtool_core_version(void);
extern void xtool_core_free(uint8_t *ptr, size_t len);
extern uint8_t *xtool_sha256_file(const uint8_t *path_ptr, size_t path_len, size_t *out_len);
extern uint8_t *xtool_zip_pack(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_deb_pack(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_targz_pack(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_fs_op(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_read_bytes(const uint8_t *path_ptr, size_t path_len, size_t *out_len);
extern uint8_t *xtool_write_bytes(
    const uint8_t *path_ptr,
    size_t path_len,
    const uint8_t *data_ptr,
    size_t data_len,
    size_t *out_len);
extern uint8_t *xtool_exec(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_icon_generate(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_msix_pack(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_rpm_pack(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_appimage_pack(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_apple_sign(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_apple_verify_info(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_apple_notarize(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_macho_lipo(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_pack_dmg(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_pack_pkg(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_xip_extract(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_xwin_install(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_winappsdk_install(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_pe_embed_manifest(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_ios_devices(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_js_capabilities(size_t *out_len);
extern uint8_t *xtool_js_optimize(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_js_bundle(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_css_process(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_crypto_ed25519_keygen(size_t *out_len);
extern uint8_t *xtool_crypto_ed25519_sign(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_crypto_ed25519_verify(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_crypto_p256_keygen(size_t *out_len);
extern uint8_t *xtool_crypto_es256_sign(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_crypto_es256_verify(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_md5_hex(const uint8_t *data_ptr, size_t data_len, size_t *out_len);
extern uint8_t *xtool_sha1_bytes(const uint8_t *data_ptr, size_t data_len, size_t *out_len);
extern uint8_t *xtool_udp_send_to(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_udp_discover_recv(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_http_request(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);

static int validate_slice(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len,
    const uint8_t **out_ptr,
    size_t *out_len) {
  if (buf == NULL || off < 0 || len < 0) {
    return 0;
  }
  int32_t arr_len = Moonbit_array_length(buf);
  if ((uint64_t)off + (uint64_t)len > (uint64_t)arr_len) {
    return 0;
  }
  *out_ptr = (const uint8_t *)buf + (size_t)off;
  *out_len = (size_t)len;
  return 1;
}

static moonbit_bytes_t copy_and_free(uint8_t *res, size_t out_len) {
  if (res == NULL) {
    return moonbit_make_bytes(0, 0);
  }
  if (out_len > (size_t)INT32_MAX) {
    xtool_core_free(res, out_len);
    return moonbit_make_bytes(0, 0);
  }
  moonbit_bytes_t out = moonbit_make_bytes((int32_t)out_len, 0);
  if (out_len > 0) {
    memcpy(out, res, out_len);
  }
  xtool_core_free(res, out_len);
  return out;
}

typedef uint8_t *(*xtool_bytes_fn)(const uint8_t *, size_t, size_t *);

static moonbit_bytes_t call_rust_bytes_fn(
    xtool_bytes_fn fn,
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  const uint8_t *ptr = NULL;
  size_t slice_len = 0;
  if (!validate_slice(buf, off, len, &ptr, &slice_len)) {
    return moonbit_make_bytes(0, 0);
  }
  size_t out_len = 0;
  uint8_t *res = fn(ptr, slice_len, &out_len);
  return copy_and_free(res, out_len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_core_version(void) {
  const char *ver = xtool_core_version();
  if (ver == NULL) {
    return moonbit_make_bytes(0, 0);
  }
  size_t len = strlen(ver);
  if (len > (size_t)INT32_MAX) {
    return moonbit_make_bytes(0, 0);
  }
  moonbit_bytes_t out = moonbit_make_bytes((int32_t)len, 0);
  if (len > 0) {
    memcpy(out, ver, len);
  }
  return out;
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_sha256_file(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_sha256_file, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_zip_pack(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_zip_pack, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_deb_pack(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_deb_pack, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_targz_pack(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_targz_pack, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_fs_op(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_fs_op, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_read_bytes(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_read_bytes, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_write_bytes(
    moonbit_bytes_t path_buf,
    int32_t path_off,
    int32_t path_len,
    moonbit_bytes_t data_buf,
    int32_t data_off,
    int32_t data_len) {
  const uint8_t *p_ptr = NULL;
  size_t p_len = 0;
  const uint8_t *d_ptr = NULL;
  size_t d_len = 0;
  if (!validate_slice(path_buf, path_off, path_len, &p_ptr, &p_len)) {
    return moonbit_make_bytes(0, 0);
  }
  if (!validate_slice(data_buf, data_off, data_len, &d_ptr, &d_len)) {
    return moonbit_make_bytes(0, 0);
  }
  size_t out_len = 0;
  uint8_t *res = xtool_write_bytes(p_ptr, p_len, d_ptr, d_len, &out_len);
  return copy_and_free(res, out_len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_exec(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_exec, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_icon_generate(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_icon_generate, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_msix_pack(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_msix_pack, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_rpm_pack(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_rpm_pack, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_appimage_pack(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_appimage_pack, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_apple_sign(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_apple_sign, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_apple_verify_info(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_apple_verify_info, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_apple_notarize(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_apple_notarize, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_macho_lipo(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_macho_lipo, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_pack_dmg(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_pack_dmg, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_pack_pkg(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_pack_pkg, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_xip_extract(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_xip_extract, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_xwin_install(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_xwin_install, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_winappsdk_install(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_winappsdk_install, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_pe_embed_manifest(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_pe_embed_manifest, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_ios_devices(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_ios_devices, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_js_capabilities(void) {
  size_t out_len = 0;
  uint8_t *res = xtool_js_capabilities(&out_len);
  return copy_and_free(res, out_len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_js_optimize(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_js_optimize, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_js_bundle(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_js_bundle, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_css_process(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_css_process, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_crypto_ed25519_keygen(void) {
  size_t out_len = 0;
  uint8_t *res = xtool_crypto_ed25519_keygen(&out_len);
  return copy_and_free(res, out_len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_crypto_ed25519_sign(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_crypto_ed25519_sign, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_crypto_ed25519_verify(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_crypto_ed25519_verify, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_crypto_p256_keygen(void) {
  size_t out_len = 0;
  uint8_t *res = xtool_crypto_p256_keygen(&out_len);
  return copy_and_free(res, out_len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_crypto_es256_sign(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_crypto_es256_sign, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_crypto_es256_verify(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_crypto_es256_verify, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_md5_hex(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_md5_hex, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_sha1_bytes(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_sha1_bytes, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_udp_send_to(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_udp_send_to, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_udp_discover_recv(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_udp_discover_recv, buf, off, len);
}

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_http_request(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  return call_rust_bytes_fn(xtool_http_request, buf, off, len);
}

MOONBIT_FFI_EXPORT void mbt_xtool_write_stderr(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  const uint8_t *ptr = NULL;
  size_t slice_len = 0;
  if (!validate_slice(buf, off, len, &ptr, &slice_len)) {
    return;
  }
  if (slice_len > 0) {
    (void)fwrite(ptr, 1, slice_len, stderr);
    (void)fflush(stderr);
  }
}

MOONBIT_FFI_EXPORT int32_t mbt_xtool_stderr_is_tty(void) {
#ifdef _WIN32
  return _isatty(2) ? 1 : 0;
#else
  return isatty(2) ? 1 : 0;
#endif
}

MOONBIT_FFI_EXPORT int32_t mbt_xtool_stdout_is_tty(void) {
#ifdef _WIN32
  return _isatty(1) ? 1 : 0;
#else
  return isatty(1) ? 1 : 0;
#endif
}

MOONBIT_FFI_EXPORT int64_t mbt_xtool_monotonic_ms(void) {
#ifdef _WIN32
  return (int64_t)GetTickCount64();
#else
  struct timespec ts;
  if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
    return 0;
  }
  return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
#endif
}

MOONBIT_FFI_EXPORT int64_t mbt_xtool_file_size(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  const uint8_t *ptr = NULL;
  size_t slice_len = 0;
  if (!validate_slice(buf, off, len, &ptr, &slice_len) || slice_len == 0) {
    return -1;
  }
  if (memchr(ptr, '\0', slice_len) != NULL) {
    return -1;
  }
  int64_t out = -1;
#ifdef _WIN32
  if (slice_len > (size_t)INT32_MAX) {
    return -1;
  }
  int wlen = MultiByteToWideChar(
      CP_UTF8, MB_ERR_INVALID_CHARS, (const char *)ptr, (int)slice_len, NULL, 0);
  if (wlen <= 0) {
    return -1;
  }
  wchar_t wstack[512];
  wchar_t *wpath = wstack;
  if ((size_t)wlen + 1 > (sizeof(wstack) / sizeof(wstack[0]))) {
    wpath = (wchar_t *)malloc(((size_t)wlen + 1) * sizeof(wchar_t));
    if (wpath == NULL) {
      return -1;
    }
  }
  if (MultiByteToWideChar(
          CP_UTF8, MB_ERR_INVALID_CHARS, (const char *)ptr, (int)slice_len,
          wpath, wlen) == wlen) {
    wpath[wlen] = L'\0';
    struct _stat64 st;
    if (_wstat64(wpath, &st) == 0 && (st.st_mode & _S_IFREG) != 0) {
      out = (int64_t)st.st_size;
    }
  }
  if (wpath != wstack) {
    free(wpath);
  }
#else
  char stack_buf[1024];
  char *path_c = stack_buf;
  if (slice_len + 1 > sizeof(stack_buf)) {
    path_c = (char *)malloc(slice_len + 1);
    if (path_c == NULL) {
      return -1;
    }
  }
  memcpy(path_c, ptr, slice_len);
  path_c[slice_len] = '\0';
  struct stat st;
  if (stat(path_c, &st) == 0 && S_ISREG(st.st_mode)) {
    out = (int64_t)st.st_size;
  }
  if (path_c != stack_buf) {
    free(path_c);
  }
#endif
  return out;
}

#ifdef _WIN32
static volatile LONG64 g_xtool_unique_seq = 0;
#else
static uint64_t g_xtool_unique_seq = 0;
#endif

MOONBIT_FFI_EXPORT moonbit_bytes_t mbt_xtool_unique_token(void) {
  int64_t ms = mbt_xtool_monotonic_ms();
#ifdef _WIN32
  unsigned long pid = (unsigned long)_getpid();
  unsigned long long seq = (unsigned long long)InterlockedIncrement64(&g_xtool_unique_seq);
#else
  unsigned long pid = (unsigned long)getpid();
  unsigned long long seq = (unsigned long long)__atomic_add_fetch(&g_xtool_unique_seq, 1ULL, __ATOMIC_RELAXED);
#endif
  char buf[96];
  int n = snprintf(buf, sizeof(buf), "%lu-%lld-%llu", pid, (long long)ms, seq);
  if (n <= 0) {
    return moonbit_make_bytes(0, 0);
  }
  if ((size_t)n >= sizeof(buf)) {
    n = (int)(sizeof(buf) - 1);
  }
  moonbit_bytes_t out = moonbit_make_bytes(n, 0);
  memcpy(out, buf, (size_t)n);
  return out;
}

static int check_macho_header(const uint8_t hdr[8], size_t nread) {
  if (nread < 4) {
    return 0;
  }
  // Thin 64/32-bit Mach-O magic (LE/BE)
  if ((hdr[0] == 0xCF && hdr[1] == 0xFA && hdr[2] == 0xED && hdr[3] == 0xFE) ||
      (hdr[0] == 0xFE && hdr[1] == 0xED && hdr[2] == 0xFA && hdr[3] == 0xCF) ||
      (hdr[0] == 0xCE && hdr[1] == 0xFA && hdr[2] == 0xED && hdr[3] == 0xFE) ||
      (hdr[0] == 0xFE && hdr[1] == 0xED && hdr[2] == 0xFA && hdr[3] == 0xCE)) {
    return 1;
  }
  // Universal / Fat Mach-O 64-bit magic (CAFEBABF / BFB AFECA)
  if ((hdr[0] == 0xCA && hdr[1] == 0xFE && hdr[2] == 0xBA && hdr[3] == 0xBF) ||
      (hdr[0] == 0xBF && hdr[1] == 0xBA && hdr[2] == 0xFE && hdr[3] == 0xCA)) {
    return 1;
  }
  // Universal / Fat Mach-O 32-bit magic (CAFEBABE / BEBAFECA): distinguish from Java .class
  if (hdr[0] == 0xCA && hdr[1] == 0xFE && hdr[2] == 0xBA && hdr[3] == 0xBE) {
    if (nread < 8) {
      return 0;
    }
    uint32_t nfat = ((uint32_t)hdr[4] << 24) | ((uint32_t)hdr[5] << 16) |
                    ((uint32_t)hdr[6] << 8) | (uint32_t)hdr[7];
    return (nfat >= 1 && nfat <= 20) ? 1 : 0;
  }
  if (hdr[0] == 0xBE && hdr[1] == 0xBA && hdr[2] == 0xFE && hdr[3] == 0xCA) {
    if (nread < 8) {
      return 0;
    }
    uint32_t nfat = (uint32_t)hdr[4] | ((uint32_t)hdr[5] << 8) |
                    ((uint32_t)hdr[6] << 16) | ((uint32_t)hdr[7] << 24);
    return (nfat >= 1 && nfat <= 20) ? 1 : 0;
  }
  return 0;
}

MOONBIT_FFI_EXPORT int32_t mbt_xtool_is_macho_file(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  const uint8_t *ptr = NULL;
  size_t slice_len = 0;
  if (!validate_slice(buf, off, len, &ptr, &slice_len) || slice_len == 0) {
    return 0;
  }
  if (memchr(ptr, '\0', slice_len) != NULL) {
    return 0;
  }
  uint8_t hdr[8];
  size_t nread = 0;
#ifdef _WIN32
  if (slice_len > (size_t)INT32_MAX) {
    return 0;
  }
  int wlen = MultiByteToWideChar(
      CP_UTF8, MB_ERR_INVALID_CHARS, (const char *)ptr, (int)slice_len, NULL, 0);
  if (wlen <= 0) {
    return 0;
  }
  wchar_t wstack[512];
  wchar_t *wpath = wstack;
  if ((size_t)wlen + 1 > (sizeof(wstack) / sizeof(wstack[0]))) {
    wpath = (wchar_t *)malloc(((size_t)wlen + 1) * sizeof(wchar_t));
    if (wpath == NULL) {
      return 0;
    }
  }
  if (MultiByteToWideChar(
          CP_UTF8, MB_ERR_INVALID_CHARS, (const char *)ptr, (int)slice_len,
          wpath, wlen) == wlen) {
    wpath[wlen] = L'\0';
    FILE *fp = _wfopen(wpath, L"rb");
    if (fp != NULL) {
      nread = fread(hdr, 1, sizeof(hdr), fp);
      fclose(fp);
    }
  }
  if (wpath != wstack) {
    free(wpath);
  }
#else
  char stack_buf[1024];
  char *path_c = stack_buf;
  if (slice_len + 1 > sizeof(stack_buf)) {
    path_c = (char *)malloc(slice_len + 1);
    if (path_c == NULL) {
      return 0;
    }
  }
  memcpy(path_c, ptr, slice_len);
  path_c[slice_len] = '\0';
  struct stat st;
  if (lstat(path_c, &st) == 0 && S_ISREG(st.st_mode)) {
    FILE *fp = fopen(path_c, "rb");
    if (fp != NULL) {
      nread = fread(hdr, 1, sizeof(hdr), fp);
      fclose(fp);
    }
  }
  if (path_c != stack_buf) {
    free(path_c);
  }
#endif
  return check_macho_header(hdr, nread);
}

static int read_u32_le_checked(
    const uint8_t *ptr,
    size_t total,
    size_t *pos,
    uint32_t *out) {
  if (*pos + 4 > total) {
    return 0;
  }
  const uint8_t *p = ptr + *pos;
  *out = (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) |
         ((uint32_t)p[3] << 24);
  *pos += 4;
  return 1;
}

static char *read_cstr_checked(
    const uint8_t *ptr,
    size_t total,
    size_t *pos,
    uint32_t slen) {
  if ((size_t)slen > total - *pos) {
    return NULL;
  }
  const uint8_t *p = ptr + *pos;
  if (slen > 0 && memchr(p, '\0', (size_t)slen) != NULL) {
    return NULL;
  }
  char *s = (char *)malloc((size_t)slen + 1);
  if (s == NULL) {
    return NULL;
  }
  if (slen > 0) {
    memcpy(s, p, (size_t)slen);
  }
  s[slen] = '\0';
  *pos += (size_t)slen;
  return s;
}

#ifdef _WIN32
static wchar_t *utf8_to_wide_alloc(const char *s) {
  if (s == NULL) {
    return NULL;
  }
  int wlen = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, NULL, 0);
  if (wlen <= 0) {
    return NULL;
  }
  wchar_t *w = (wchar_t *)malloc((size_t)wlen * sizeof(wchar_t));
  if (w == NULL) {
    return NULL;
  }
  if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, w, wlen) <= 0) {
    free(w);
    return NULL;
  }
  return w;
}

static int append_win_quoted(
    wchar_t **buf,
    size_t *len,
    size_t *cap,
    const wchar_t *arg) {
  size_t need_extra = wcslen(arg) * 2 + 8;
  if (*len + need_extra > *cap) {
    size_t ncap = (*cap == 0 ? 256 : *cap * 2) + need_extra;
    wchar_t *nb = (wchar_t *)realloc(*buf, ncap * sizeof(wchar_t));
    if (nb == NULL) {
      return 0;
    }
    *buf = nb;
    *cap = ncap;
  }
  if (*len > 0) {
    (*buf)[(*len)++] = L' ';
  }
  int needs_quotes = (*arg == L'\0');
  for (const wchar_t *p = arg; *p != L'\0'; ++p) {
    if (*p == L' ' || *p == L'\t' || *p == L'"') {
      needs_quotes = 1;
      break;
    }
  }
  if (!needs_quotes) {
    size_t alen = wcslen(arg);
    memcpy(*buf + *len, arg, alen * sizeof(wchar_t));
    *len += alen;
    (*buf)[*len] = L'\0';
    return 1;
  }
  (*buf)[(*len)++] = L'"';
  size_t bs = 0;
  for (const wchar_t *p = arg; *p != L'\0'; ++p) {
    if (*p == L'\\') {
      bs++;
    } else if (*p == L'"') {
      for (size_t k = 0; k < bs * 2 + 1; ++k) {
        (*buf)[(*len)++] = L'\\';
      }
      (*buf)[(*len)++] = L'"';
      bs = 0;
    } else {
      for (size_t k = 0; k < bs; ++k) {
        (*buf)[(*len)++] = L'\\';
      }
      bs = 0;
      (*buf)[(*len)++] = *p;
    }
  }
  for (size_t k = 0; k < bs * 2; ++k) {
    (*buf)[(*len)++] = L'\\';
  }
  (*buf)[(*len)++] = L'"';
  (*buf)[*len] = L'\0';
  return 1;
}
#endif

MOONBIT_FFI_EXPORT int64_t mbt_xtool_spawn_bg(
    moonbit_bytes_t buf,
    int32_t off,
    int32_t len) {
  const uint8_t *ptr = NULL;
  size_t total = 0;
  if (!validate_slice(buf, off, len, &ptr, &total)) {
    return -1;
  }
  size_t pos = 0;
  uint32_t n_args = 0;
  uint32_t cwd_len = 0;
  if (!read_u32_le_checked(ptr, total, &pos, &n_args) || n_args == 0 ||
      n_args > 1024) {
    return -1;
  }
  if (!read_u32_le_checked(ptr, total, &pos, &cwd_len)) {
    return -1;
  }
  char *cwd = NULL;
  if (cwd_len > 0) {
    cwd = read_cstr_checked(ptr, total, &pos, cwd_len);
    if (cwd == NULL) {
      return -1;
    }
  }
  char **argv = (char **)calloc((size_t)n_args + 1, sizeof(char *));
  if (argv == NULL) {
    free(cwd);
    return -1;
  }
  for (uint32_t i = 0; i < n_args; ++i) {
    uint32_t alen = 0;
    if (!read_u32_le_checked(ptr, total, &pos, &alen)) {
      for (uint32_t j = 0; j < i; ++j) free(argv[j]);
      free(argv);
      free(cwd);
      return -1;
    }
    argv[i] = read_cstr_checked(ptr, total, &pos, alen);
    if (argv[i] == NULL) {
      for (uint32_t j = 0; j < i; ++j) free(argv[j]);
      free(argv);
      free(cwd);
      return -1;
    }
  }
  argv[n_args] = NULL;

  int64_t out_pid = -1;
#ifdef _WIN32
  wchar_t *cmdline = NULL;
  size_t cmd_len = 0;
  size_t cmd_cap = 0;
  int ok = 1;
  for (uint32_t i = 0; i < n_args; ++i) {
    wchar_t *wa = utf8_to_wide_alloc(argv[i]);
    if (wa == NULL || !append_win_quoted(&cmdline, &cmd_len, &cmd_cap, wa)) {
      free(wa);
      ok = 0;
      break;
    }
    free(wa);
  }
  wchar_t *wcwd = cwd != NULL ? utf8_to_wide_alloc(cwd) : NULL;
  if (ok && (cwd == NULL || wcwd != NULL) && cmdline != NULL) {
    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    ZeroMemory(&si, sizeof(si));
    ZeroMemory(&pi, sizeof(pi));
    si.cb = sizeof(si);
    if (CreateProcessW(
            NULL, cmdline, NULL, NULL, TRUE, CREATE_NEW_PROCESS_GROUP, NULL,
            wcwd, &si, &pi)) {
      out_pid = (int64_t)pi.dwProcessId;
      CloseHandle(pi.hThread);
      CloseHandle(pi.hProcess);
    }
  }
  free(wcwd);
  free(cmdline);
#else
  pid_t pid = fork();
  if (pid == 0) {
    (void)setsid();
    if (cwd != NULL && chdir(cwd) != 0) {
      _exit(127);
    }
    execvp(argv[0], argv);
    _exit(127);
  } else if (pid > 0) {
    out_pid = (int64_t)pid;
  }
#endif

  for (uint32_t i = 0; i < n_args; ++i) {
    free(argv[i]);
  }
  free(argv);
  free(cwd);
  return out_pid;
}

MOONBIT_FFI_EXPORT int32_t mbt_xtool_kill_pid(int64_t pid) {
  if (pid <= 0) {
    return 0;
  }
#ifdef _WIN32
  HANDLE h = OpenProcess(PROCESS_TERMINATE | SYNCHRONIZE, FALSE, (DWORD)pid);
  if (h == NULL) {
    return 0;
  }
  int32_t ok = TerminateProcess(h, 0) ? 1 : 0;
  (void)WaitForSingleObject(h, 500);
  CloseHandle(h);
  return ok;
#else
  pid_t p = (pid_t)pid;
  int st = 0;
  pid_t r = waitpid(p, &st, WNOHANG);
  if (r == p) {
    return 1;
  }
  if (kill(-p, SIGTERM) != 0 && errno == ESRCH) {
    (void)kill(p, SIGTERM);
  }
  for (int i = 0; i < 20; ++i) {
    r = waitpid(p, &st, WNOHANG);
    if (r == p || (r < 0 && errno == ECHILD)) {
      return 1;
    }
    usleep(15000);
  }
  (void)kill(-p, SIGKILL);
  (void)kill(p, SIGKILL);
  (void)waitpid(p, &st, 0);
  return 1;
#endif
}
