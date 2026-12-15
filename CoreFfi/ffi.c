#include <moonbit.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#ifdef _WIN32
#include <io.h>
#include <windows.h>
#else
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
extern uint8_t *xtool_xip_extract(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_xwin_install(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_winappsdk_install(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_pe_embed_manifest(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);
extern uint8_t *xtool_ios_devices(const uint8_t *spec_ptr, size_t spec_len, size_t *out_len);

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
