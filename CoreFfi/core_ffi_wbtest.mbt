///|
test "c ffi stubs reject out-of-bounds slices without crashing" {
  let buf = b"abc"
  assert_eq(c_xtool_sha256_file(buf, -1, 1).length(), 0)
  assert_eq(c_xtool_sha256_file(buf, 2, 5).length(), 0)
  assert_eq(c_xtool_zip_pack(buf, 0, -1).length(), 0)
  assert_eq(c_xtool_deb_pack(buf, 4, 0).length(), 0)
  assert_eq(c_xtool_write_bytes(buf, 0, 3, buf, 1, 5).length(), 0)
  assert_eq(c_xtool_icon_generate(buf, -1, 1).length(), 0)
  assert_eq(c_xtool_msix_pack(buf, 2, 5).length(), 0)
  assert_eq(c_xtool_rpm_pack(buf, 0, -1).length(), 0)
  assert_eq(c_xtool_appimage_pack(buf, 4, 0).length(), 0)
  assert_eq(c_xtool_apple_sign(buf, -1, 1).length(), 0)
  assert_eq(c_xtool_apple_verify_info(buf, 2, 5).length(), 0)
  assert_eq(c_xtool_xip_extract(buf, 0, -1).length(), 0)
  assert_eq(c_xtool_xwin_install(buf, 4, 0).length(), 0)
  assert_eq(c_xtool_winappsdk_install(buf, -1, 1).length(), 0)
  assert_eq(c_xtool_pe_embed_manifest(buf, 2, 5).length(), 0)
  assert_eq(c_xtool_ios_devices(buf, 2, 5).length(), 0)
}
