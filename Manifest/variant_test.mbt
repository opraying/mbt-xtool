///|
test "Manifest parses [app].channel and [variant.<name>] overlays" {
  let toml =
    #|schema_version = 1
    #|[app]
    #|name = "Verx Studio"
    #|id = "com.opraying.verxstudio"
    #|version = "1.0.0"
    #|channel = "direct"
    #|[android]
    #|application_id = "com.opraying.verxstudio"
    #|[variant.beta]
    #|id_suffix = ".beta"
    #|name_suffix = " Beta"
    #|version_suffix = "-beta.1"
    #|[variant.store]
    #|channel = "store"
  let base = @Manifest.parse_manifest(toml)
  assert_eq(base.app.channel, "direct")
  assert_eq(base.variants.length(), 2)

  let beta = base.apply_variant("beta")
  assert_eq(beta.app.id, "com.opraying.verxstudio.beta")
  assert_eq(beta.app.name, "Verx Studio Beta")
  assert_eq(beta.app.version, "1.0.0-beta.1")
  assert_eq(beta.android.application_id, "com.opraying.verxstudio.beta")
  assert_eq(beta.app.channel, "direct")

  let store = base.apply_variant("store")
  assert_eq(store.app.channel, "store")
  assert_eq(store.app.id, "com.opraying.verxstudio")

  let missing : Result[@Manifest.AppManifest, @Manifest.ManifestError] = Ok(
    base.apply_variant("unknown"),
  ) catch {
    err => Err(err)
  }
  assert_true(missing is Err(_))

  let bad_toml =
    #|schema_version = 1
    #|[app]
    #|name = "Verx Studio"
    #|id = "com.opraying.verxstudio"
    #|version = "1.0.0"
    #|[variant.evil_name]
    #|name_suffix = "/../escape"
    #|[variant.evil_ver]
    #|version_suffix = "../bad"
  let bad_base = @Manifest.parse_manifest(bad_toml)
  let r_name : Result[@Manifest.AppManifest, @Manifest.ManifestError] = Ok(
    bad_base.apply_variant("evil_name"),
  ) catch {
    err => Err(err)
  }
  assert_true(r_name is Err(_))
  let r_ver : Result[@Manifest.AppManifest, @Manifest.ManifestError] = Ok(
    bad_base.apply_variant("evil_ver"),
  ) catch {
    err => Err(err)
  }
  assert_true(r_ver is Err(_))
}
