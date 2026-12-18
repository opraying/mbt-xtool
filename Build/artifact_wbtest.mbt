///|
test "relative package prefix keeps every nested directory" {
  assert_eq(relative_package_prefix("/work/mod", "/work/mod"), "")
  assert_eq(relative_package_prefix("/work/mod/app", "/work/mod"), "app")
  assert_eq(
    relative_package_prefix("/work/mod/org/team/app", "/work/mod"),
    "org/team/app",
  )
  assert_eq(
    relative_package_prefix("/work/mod/org/./team/../app/", "/work/mod"),
    "org/app",
  )
  assert_eq(
    relative_package_prefix("C:\\\\work\\\\mod\\\\org\\\\app", "C:/work/mod"),
    "org/app",
  )
  assert_eq(relative_package_prefix("/work/other/app", "/work/mod"), "")
  assert_eq(relative_package_prefix("/work/mod-extra/app", "/work/mod"), "")
}

///|
test "select_built_artifact stays inside one module when entry names collide" {
  let left = "/cache/build/example/demo/cmd/Bin/Bin.js"
  let right_folded = "/cache/build/example/sample/cmd/bin/bin.js"
  assert_eq(
    select_built_artifact(
      [left, right_folded],
      "example/demo",
      "cmd/Bin",
      "Bin.js",
    ),
    left,
  )
  assert_eq(
    select_built_artifact(
      [left, right_folded],
      "example/sample",
      "cmd/Bin",
      "Bin.js",
    ),
    right_folded,
  )
  assert_eq(
    select_built_artifact([left], "example/missing", "cmd/Bin", "Bin.js"),
    "",
  )
}

///|
test "select_built_artifact distinguishes nested apps and rejects ambiguity" {
  let alpha = "/cache/build/group/org/team/app/cmd/Bin/Bin.js"
  let beta = "/cache/build/group/org/other/app/cmd/Bin/Bin.js"
  assert_eq(
    select_built_artifact([beta, alpha], "", "org/team/app/cmd/Bin", "Bin.js"),
    alpha,
  )
  assert_eq(
    select_built_artifact(
      [beta, alpha],
      "example/demo",
      "org/team/app/cmd/Bin",
      "Bin.js",
    ),
    "",
  )
  let twin_a = "/cache/a/example/demo/cmd/Bin/Bin.js"
  let twin_b = "/cache/b/example/demo/cmd/Bin/Bin.js"
  assert_eq(
    select_built_artifact([twin_a, twin_b], "example/demo", "cmd/Bin", "Bin.js"),
    "",
  )
}
