///|
test "scan_watch_snapshot ignores build dirs and diff_snapshots detects add/modify/remove" {
  let base = "scratchpad/dev_snapshot_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all("\{base}/src")
  @CoreFfi.fs_mkdir_all("\{base}/guest")
  @CoreFfi.fs_mkdir_all("\{base}/_build")
  @CoreFfi.fs_mkdir_all("\{base}/.git")
  @CoreFfi.fs_mkdir_all("\{base}/node_modules")
  @CoreFfi.fs_mkdir_all("\{base}/dist")
  @CoreFfi.fs_mkdir_all("\{base}/target")
  @CoreFfi.fs_mkdir_all("\{base}/.mooncakes")
  @CoreFfi.fs_mkdir_all("\{base}/.build")
  @CoreFfi.fs_mkdir_all("\{base}/.cache")
  @CoreFfi.fs_mkdir_all("\{base}/scratchpad")

  @CoreFfi.fs_write_text("\{base}/mx.toml", "schema_version = 1\n")
  @CoreFfi.fs_write_text("\{base}/src/main.mbt", "fn main { () }\n")
  @CoreFfi.fs_write_text("\{base}/guest/index.ts", "export const x = 1\n")
  // Ignored dirs
  @CoreFfi.fs_write_text("\{base}/_build/out.o", "ignored")
  @CoreFfi.fs_write_text("\{base}/.git/HEAD", "ignored")
  @CoreFfi.fs_write_text("\{base}/node_modules/pkg.js", "ignored")
  @CoreFfi.fs_write_text("\{base}/dist/app.zip", "ignored")
  @CoreFfi.fs_write_text("\{base}/target/lib.a", "ignored")
  @CoreFfi.fs_write_text("\{base}/.mooncakes/mod.mbt", "ignored")
  @CoreFfi.fs_write_text("\{base}/.build/x", "ignored")
  @CoreFfi.fs_write_text("\{base}/.cache/y", "ignored")
  @CoreFfi.fs_write_text("\{base}/scratchpad/tmp.txt", "ignored")

  let snap1 = @Dev.scan_watch_snapshot(base)
  assert_eq(snap1.files.length(), 3)
  assert_true(snap1.files.get("mx.toml") is Some(_))
  assert_true(snap1.files.get("src/main.mbt") is Some(_))
  assert_true(snap1.files.get("guest/index.ts") is Some(_))
  assert_eq(@Dev.diff_snapshots(snap1, snap1), [])
  assert_eq(@Dev.WatchSnapshot::from_json(snap1.to_json()), Some(snap1))

  // Modify guest/index.ts, add src/helper.mbt, remove mx.toml
  @CoreFfi.fs_write_text("\{base}/guest/index.ts", "export const x = 2\n")
  @CoreFfi.fs_write_text("\{base}/src/helper.mbt", "fn helper() -> Int { 1 }\n")
  @CoreFfi.fs_remove_all("\{base}/mx.toml")

  let snap2 = @Dev.scan_watch_snapshot(base)
  let diff = @Dev.diff_snapshots(snap1, snap2)
  assert_eq(diff, ["guest/index.ts", "mx.toml", "src/helper.mbt"])

  @CoreFfi.fs_remove_all(base)
}

///|
test "classify_change handles all four DevChangeKind variants" {
  assert_eq(@Dev.classify_change([]), @Dev.DevChangeKind::NoChange)

  assert_eq(
    @Dev.classify_change(["mx.jsonc"]),
    @Dev.DevChangeKind::ManifestChanged,
  )
  assert_eq(
    @Dev.classify_change(["mx.toml"]),
    @Dev.DevChangeKind::ManifestChanged,
  )
  assert_eq(
    @Dev.classify_change(["guest/app.ts", "src/moon.pkg"]),
    @Dev.DevChangeKind::ManifestChanged,
  )
  assert_eq(
    @Dev.classify_change(["moon.mod"]),
    @Dev.DevChangeKind::ManifestChanged,
  )

  assert_eq(
    @Dev.classify_change([
      "src/app.ts", "src/view.tsx", "src/mod.js", "src/comp.jsx", "styles/main.css",
      "public/index.html", "package.json", "dist/app.hbc", "dist/main.jsbundle",
    ]),
    @Dev.DevChangeKind::GuestOnly,
  )

  assert_eq(
    @Dev.classify_change(["src/main.mbt"]),
    @Dev.DevChangeKind::NativeRebuild,
  )
  assert_eq(
    @Dev.classify_change(["guest/app.ts", "native/bridge.c"]),
    @Dev.DevChangeKind::NativeRebuild,
  )

  let evt_json = @Dev.format_dev_change_json(
    ["guest/app.ts"],
    @Dev.DevChangeKind::GuestOnly,
  )
  assert_true(@json.valid(evt_json))
  assert_true(evt_json.contains("guest_only"))
}

///|
async test "run_dev_loop detects file change within max_cycles=1 in scratchpad" {
  let base = "scratchpad/dev_loop_test"
  @CoreFfi.fs_remove_all(base)
  @CoreFfi.fs_mkdir_all(base)
  @CoreFfi.fs_write_text("\{base}/app.ts", "export const v = 1\n")

  let observed : Array[(Array[String], @Dev.DevChangeKind)] = []
  @async.with_task_group(group => {
    group.spawn_bg(() => {
      @async.sleep(25)
      @CoreFfi.fs_write_text("\{base}/app.ts", "export const v = 2\n")
    })
    @Dev.run_dev_loop(base, poll_ms=80, max_cycles=1, (paths, kind) => {
      observed.push((paths, kind))
    })
  })

  assert_eq(observed.length(), 1)
  assert_eq(observed[0].0, ["app.ts"])
  assert_eq(observed[0].1, @Dev.DevChangeKind::GuestOnly)

  @CoreFfi.fs_remove_all(base)
}
